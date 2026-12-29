//! Decode the JSON subset of Effect Schema. The schema and each direct
//! result own independent storage. The lazy adapter uses a caller's arena.
const std = @import("std");
/// Use the same Effect types as Request.decodeUnknownEffect when composing plans.
pub const effect = @import("effect");
const z = @import("zod");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Text = []const u8;
const Json = std.json.Value;

pub const Literal = z.Literal;
pub const Segment = z.Segment;
pub const Options = z.Options;
pub const DecodeError = z.Error;

pub const Field = struct {
    key: Text,
    schema: *const Schema,
    /// Both optional and optionalKey allow omission on JSON input.
    /// Explicit null still needs a nullable schema.
    presence: enum { required, optional, optional_key } = .required,
};

const max_safe_int = 9_007_199_254_740_991;

/// Fields must be in JavaScript enumeration order. Structs must have
/// at least one declared field. Empty Struct has different semantics.
pub const Schema = union(enum) {
    string,
    non_empty_string,
    /// Inclusive bounds in JavaScript UTF-16 code units.
    string_length: struct { min: usize = 0, max: usize = std.math.maxInt(usize) },
    number,
    /// Effect's Int accepts only JavaScript safe integers.
    int,
    bounded_int: struct { min: i64 = -max_safe_int, max: i64 = max_safe_int },
    boolean,
    nil,
    unknown,
    literal: Literal,
    literals: []const Text,
    array: *const Schema,
    record: *const Schema,
    nullable: *const Schema,
    structure: []const Field,
    /// Members are structs with distinct, required string literals at key.
    tagged_union: struct { key: Text = "_tag", members: []const Schema },
};

pub const CompileError = error{
    OutOfMemory,
    EmptyStruct,
    EmptyLiterals,
    DuplicateKey,
    InvalidUtf8,
    InvalidNumber,
    InvalidBounds,
    InvalidTaggedUnion,
    SchemaLimit,
};

pub const Outcome = union(enum) {
    success: Json,
    /// The first issue's path, from the root to the invalid value.
    /// An empty slice indicates the root itself.
    failure: []const Segment,
};

pub const Result = struct {
    outcome: Outcome,
    storage: z.Result,

    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.* = undefined;
    }
};

pub const Decoder = struct {
    storage: Arena,
    root: *const z.Schema,
    tagged: Tagged,

    /// Compile once for repeated calls. Names, literals and field lists
    /// are copied, so no part of the declaration needs to outlive init.
    pub fn init(allocator: Allocator, schema: *const Schema) CompileError!Decoder {
        var storage = Arena.init(allocator);
        errdefer storage.deinit();
        var compiler = Compiler{ .a = storage.allocator() };
        const root = try compiler.compile(schema, 0);
        return .{ .storage = storage, .root = root, .tagged = compiler.tagged };
    }

    pub fn deinit(self: *Decoder) void {
        self.storage.deinit();
        self.* = undefined;
    }

    /// A successful call returns an owned result even on schema rejection.
    /// Invalid JSON and resource limits go through the Zig error channel.
    pub fn decodeJson(self: *const Decoder, allocator: Allocator, source: Text, options: Options) DecodeError!Result {
        var storage = try z.safeParse(allocator, self.root, source, options);
        errdefer storage.deinit();
        return .{ .storage = storage, .outcome = switch (storage.outcome) {
            .success => |data| .{ .success = data },
            .failure => |issue| .{ .failure = try self.firstIssue(allocator, source, issue.path) },
        } };
    }

    // Zod reports the deepest problem. Effect first selects a union member
    // by its required literals. A rejected candidate fails at the union.
    // The parser exposes no input on rejection, so only this diagnostic
    // case needs a second, short-lived view of the unprojected JSON.
    fn firstIssue(self: *const Decoder, allocator: Allocator, source: Text, path: []const Segment) DecodeError![]const Segment {
        if (self.tagged.count() == 0 or path.len == 0) return path;
        var scratch = Arena.init(allocator);
        defer scratch.deinit();
        var input = std.json.parseFromSliceLeaky(Json, scratch.allocator(), source, .{
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        var node = self.root;
        for (path, 0..) |part, i| {
            // An unrecognized tag fails at the union itself in Effect.
            // A selected member keeps its own nested diagnostic path.
            while (true) switch (node.*) {
                .nullable => |inner| node = inner,
                .discriminated => |group| node = group.select(input) orelse return path[0..i],
                else => break,
            };
            if (self.tagged.contains(node) and !selected(node.object.fields, input)) return path[0..i];

            // A missing field or an invalid array item is the last
            // segment. Its parent has already passed candidate selection.
            if (i + 1 == path.len) break;
            node = switch (node.*) {
                .object => |o| for (o.fields) |field| {
                    if (std.mem.eql(u8, part.key, field.name)) break field.schema;
                } else unreachable,
                .record => |entry| entry,
                .array => |array| array.item,
                else => unreachable,
            };
            input = switch (part) {
                .key => |key| input.object.get(key).?,
                .index => |index| input.array.items[index],
            };
        }
        return path;
    }
};

const Tagged = std.AutoHashMapUnmanaged(*const z.Schema, void);

fn isTag(field: z.Field) bool {
    return !field.optional and field.schema.* == .literal;
}

// One tag must match. Other tags may be missing but cannot disagree.
fn selected(fields: []const z.Field, input: Json) bool {
    var matched = false;
    for (fields) |field| {
        if (!isTag(field)) continue;
        const value = input.object.get(field.name) orelse continue;
        const same = switch (field.schema.literal) {
            .string => |s| value == .string and std.mem.eql(u8, value.string, s),
            .boolean => |b| value == .bool and value.bool == b,
            .nil => value == .null,
            .number => |n| switch (value) {
                .integer => |i| n == @as(f64, @floatFromInt(i)),
                .float => |f| n == f,
                else => false,
            },
        };
        if (!same) return false;
        matched = true;
    }
    return matched;
}

pub const Failure = union(enum) {
    issue: []const Segment,
    decode: DecodeError,
};

/// A request borrows every field. Each run reads source anew. The arena
/// owns every run's data and issue paths until it is reset or destroyed.
pub const Request = struct {
    decoder: *const Decoder,
    source: Text,
    arena: *Arena,
    options: Options = .{},

    pub fn decodeUnknownEffect(self: *const Request) effect.Effect(Json, Failure) {
        return effect.Effect(Json, Failure).sync(self, evaluate);
    }

    fn evaluate(self: *const Request) effect.Exit(Json, Failure) {
        // All backing storage, including the result's own arena, belongs
        // to the caller's region. No finalizer is needed for JSON values.
        const decoded = self.decoder.decodeJson(self.arena.allocator(), self.source, self.options) catch |err|
            return .{ .failure = .{ .decode = err } };
        return switch (decoded.outcome) {
            .success => |data| .{ .success = data },
            .failure => |path| .{ .failure = .{ .issue = path } },
        };
    }
};

const Compiler = struct {
    a: Allocator,
    remaining: usize = 100_000,
    tagged: Tagged = .empty,

    fn markUnion(self: *Compiler, node: *const z.Schema) CompileError!void {
        if (node.* != .object) return;
        for (node.object.fields) |field| {
            if (isTag(field)) return self.tagged.put(self.a, node, {});
        }
    }

    fn copy(self: *Compiler, text: Text) CompileError!Text {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        return self.a.dupe(u8, text);
    }

    fn compile(self: *Compiler, schema: *const Schema, depth: usize) CompileError!*const z.Schema {
        if (depth > 128 or self.remaining == 0) return error.SchemaLimit;
        self.remaining -= 1;
        const node = try self.a.create(z.Schema);
        node.* = switch (schema.*) {
            .string => .{ .string = .{} },
            .non_empty_string => .{ .string = .{ .min = 1 } },
            .string_length => |bounds| blk: {
                if (bounds.min > bounds.max) return error.InvalidBounds;
                break :blk .{ .string = .{
                    .min = bounds.min,
                    .max = bounds.max,
                    .string_unit = .utf16,
                } };
            },
            .number => .{ .number = .{} },
            .int => .{ .number = .{ .integer = true } },
            .bounded_int => |bounds| blk: {
                if (bounds.min > bounds.max or bounds.min < -max_safe_int or bounds.max > max_safe_int)
                    return error.InvalidBounds;
                break :blk .{ .number = .{
                    .integer = true,
                    .min = @floatFromInt(bounds.min),
                    .max = @floatFromInt(bounds.max),
                } };
            },
            .boolean => .boolean,
            .nil => .nil,
            .unknown => .unknown,
            .literal => |literal| .{ .literal = switch (literal) {
                .string => |str| .{ .string = try self.copy(str) },
                .number => |n| if (std.math.isFinite(n)) literal else return error.InvalidNumber,
                else => literal,
            } },
            .literals => |keys| blk: {
                if (keys.len == 0) return error.EmptyLiterals;
                if (keys.len > self.remaining) return error.SchemaLimit;
                self.remaining -= keys.len;
                const values = try self.a.alloc(Text, keys.len);
                for (keys, values) |key, *value| value.* = try self.copy(key);
                break :blk .{ .enumeration = values };
            },
            .array => |item| .{ .array = .{ .item = try self.compile(item, depth + 1) } },
            .record => |item| .{ .record = try self.compile(item, depth + 1) },
            .nullable => |item| .{ .nullable = try self.compile(item, depth + 1) },
            .tagged_union => |group| blk: {
                if (group.members.len < 2) return error.InvalidTaggedUnion;
                if (group.members.len > self.remaining) return error.SchemaLimit;
                const key = try self.copy(group.key);
                const members = try self.a.alloc(*const z.Schema, group.members.len);
                var tags: std.StringHashMapUnmanaged(void) = .empty;
                for (group.members, members) |*member, *dest| {
                    if (member.* != .structure) return error.InvalidTaggedUnion;
                    dest.* = try self.compile(member, depth + 1);
                    const label = z.Discriminated.tag(key, dest.*) orelse return error.InvalidTaggedUnion;
                    if ((try tags.getOrPut(self.a, label)).found_existing) return error.InvalidTaggedUnion;
                    // Extra required literals change Effect candidate selection.
                    for (dest.*.object.fields) |field| {
                        if (isTag(field) and !std.mem.eql(u8, field.name, key)) return error.InvalidTaggedUnion;
                    }
                }
                try self.tagged.put(self.a, node, {});
                break :blk .{ .discriminated = .{ .key = key, .members = members } };
            },
            .structure => |fields| blk: {
                if (fields.len == 0) return error.EmptyStruct;
                if (fields.len > self.remaining) return error.SchemaLimit;
                const compiled = try self.a.alloc(z.Field, fields.len);
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                for (fields, compiled) |field, *out| {
                    if ((try seen.getOrPut(self.a, field.key)).found_existing) return error.DuplicateKey;
                    out.* = .{
                        .name = try self.copy(field.key),
                        .schema = try self.compile(field.schema, depth + 1),
                        .optional = field.presence != .required,
                    };
                    if (field.presence == .optional) try self.markUnion(out.schema);
                }
                break :blk .{ .object = .{ .fields = compiled } };
            },
        };
        if (node.* == .nullable) try self.markUnion(node.nullable);
        return node;
    }
};

test {
    _ = @import("tests.zig");
}

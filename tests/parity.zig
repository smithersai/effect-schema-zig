//! Test-only adapter for the schema manifest and request file in parity.mjs.
const std = @import("std");
const s = @import("effect_schema");
const Json = std.json.Value;
const Text = []const u8;

const Batch = struct {
    schemas: Json,
    cases: []const struct { name: Json, source: Json },
};

const primitives = std.StaticStringMap(s.Schema).initComptime(.{
    .{ "string", .string },
    .{ "number", .number },
    .{ "int", .int },
    .{ "nonempty", .non_empty_string },
    .{ "shortText", s.Schema{ .string_length = .{ .min = 1, .max = 1 } } },
    .{ "ordinal", s.Schema{ .bounded_int = .{ .min = 0 } } },
    .{ "percentage", s.Schema{ .bounded_int = .{ .min = 0, .max = 100 } } },
    .{ "boolean", .boolean },
    .{ "null", .nil },
    .{ "unknown", .unknown },
    .{ "json", .unknown },
});

const FixtureError = error{
    OutOfMemory,
    InvalidSchema,
    UnknownPrimitive,
    UnknownSchemaTag,
    InvalidLiteral,
    InvalidField,
};

fn descriptor(arena: std.mem.Allocator, spec: Json) FixtureError!*const s.Schema {
    const schema = try arena.create(s.Schema);
    if (spec == .string) {
        schema.* = primitives.get(spec.string) orelse return error.UnknownPrimitive;
        return schema;
    }
    if (spec != .object or spec.object.count() != 1) return error.InvalidSchema;
    if (spec.object.get("literal")) |value| {
        schema.* = .{ .literal = switch (value) {
            .string => |v| .{ .string = v },
            .bool => |v| .{ .boolean = v },
            .integer => |v| .{ .number = @floatFromInt(v) },
            .float => |v| .{ .number = v },
            .null => .nil,
            else => return error.InvalidLiteral,
        } };
    } else if (spec.object.get("literals")) |list| {
        if (list != .array or list.array.items.len == 0) return error.InvalidLiteral;
        const strings = try arena.alloc(Text, list.array.items.len);
        for (strings, list.array.items) |*dest, item| {
            if (item != .string) return error.InvalidLiteral;
            dest.* = item.string;
        }
        schema.* = .{ .literals = strings };
    } else if (spec.object.get("taggedUnion")) |list| {
        if (list != .array) return error.InvalidSchema;
        const members = try arena.alloc(s.Schema, list.array.items.len);
        for (members, list.array.items) |*dest, item| dest.* = (try descriptor(arena, item)).*;
        schema.* = .{ .tagged_union = .{ .members = members } };
    } else if (spec.object.get("array")) |child| {
        schema.* = .{ .array = try descriptor(arena, child) };
    } else if (spec.object.get("record")) |child| {
        schema.* = .{ .record = try descriptor(arena, child) };
    } else if (spec.object.get("nullable")) |child| {
        schema.* = .{ .nullable = try descriptor(arena, child) };
    } else if (spec.object.get("struct")) |list| {
        if (list != .array or list.array.items.len == 0) return error.InvalidSchema;
        const fields = try arena.alloc(s.Field, list.array.items.len);
        for (fields, list.array.items) |*field, item| {
            if (item != .object) return error.InvalidField;
            const key = item.object.get("key") orelse return error.InvalidField;
            const child = item.object.get("schema") orelse return error.InvalidField;
            const optional = item.object.get("optional");
            const key_only = item.object.get("optionalKey");
            if (optional != null and key_only != null) return error.InvalidField;
            const size: usize = if (optional == null and key_only == null) 2 else 3;
            if (key != .string or item.object.count() != size) return error.InvalidField;
            if (optional) |v| if (v != .bool) return error.InvalidField;
            if (key_only) |v| if (v != .bool) return error.InvalidField;
            field.* = .{
                .key = key.string,
                .schema = try descriptor(arena, child),
                .presence = if (optional != null and optional.?.bool)
                    .optional
                else if (key_only != null and key_only.?.bool)
                    .optional_key
                else
                    .required,
            };
        }
        schema.* = .{ .structure = fields };
    } else return error.UnknownSchemaTag;
    return schema;
}

// The oracle expects path elements as plain JSON strings and integers.
const Path = struct {
    segments: []const s.Segment,

    pub fn jsonStringify(self: Path, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        for (self.segments) |segment| switch (segment) {
            .key => |key| try writer.write(key),
            .index => |index| try writer.write(index),
        };
        try writer.endArray();
    }
};

const Input = struct {
    pub const Service = *const s.Request;
};

fn decode(_: void, request: *const s.Request) s.effect.Effect(Json, s.Failure) {
    return request.decodeUnknownEffect();
}

fn respond(w: *std.Io.Writer, outcome: s.Outcome) !void {
    switch (outcome) {
        .success => |data| try std.json.Stringify.value(.{ .ok = true, .data = data }, .{}, w),
        .failure => |path| try std.json.Stringify.value(.{ .ok = false, .path = Path{ .segments = path } }, .{}, w),
    }
    try w.writeByte('\n');
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const via_service = args.len == 3 and std.mem.eql(u8, args[2], "--via-service");
    if ((args.len != 2 and !via_service) or !std.Io.Dir.path.isAbsolute(args[1])) return error.ExpectedRequestPath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(32 << 20));
    const batch = try std.json.parseFromSliceLeaky(Batch, arena, bytes, .{});
    if (batch.schemas != .object) return error.InvalidManifest;
    const schemas = batch.schemas.object;

    // The manifest's index also addresses the decoder for nonadjacent cases.
    const decoders = try arena.alloc(s.Decoder, schemas.count());
    var initialized: usize = 0;
    defer for (decoders[0..initialized]) |*decoder| decoder.deinit();
    for (decoders, schemas.values()) |*decoder, spec| {
        var scratch = std.heap.ArenaAllocator.init(init.gpa);
        defer scratch.deinit();
        decoder.* = try s.Decoder.init(init.gpa, try descriptor(scratch.allocator(), spec));
        initialized += 1;
    }

    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &output.interface;
    const plan = s.effect.service(Input, s.Failure).flatMap({}, decode);
    for (batch.cases) |row| {
        if (row.name != .string or row.source != .string) return error.InvalidCase;
        const index = schemas.getIndex(row.name.string) orelse return error.UnknownSchemaName;
        if (via_service) {
            var scratch = std.heap.ArenaAllocator.init(init.gpa);
            defer scratch.deinit();
            const input: s.Request = .{ .decoder = &decoders[index], .arena = &scratch, .source = row.source.string };
            const exit = plan.provideService(Input, &input).run();
            try respond(w, switch (exit) {
                .success => |data| .{ .success = data },
                .failure => |failure| switch (failure) {
                    .issue => |path| .{ .failure = path },
                    .decode => |err| return err,
                },
                .defect, .interrupted => return error.UnexpectedExit,
            });
        } else {
            var result = try decoders[index].decodeJson(init.gpa, row.source.string, .{});
            defer result.deinit();
            try respond(w, result.outcome);
        }
    }
    try w.flush();
}

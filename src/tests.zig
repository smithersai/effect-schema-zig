const std = @import("std");
const s = @import("root.zig");
const t = std.testing;
const a = t.allocator;
const row: s.Schema = .{ .structure = &.{
    .{ .key = "name", .schema = &.string },
    .{ .key = "state", .schema = &.{ .literals = &.{ "open", "done" } } },
    .{ .key = "score", .schema = &.{ .nullable = &.number }, .presence = .optional },
} };
const rows: s.Schema = .{ .array = &row };

fn success(schema: *const s.Schema, input: []const u8, expected: []const u8) !void {
    var decoder = try s.Decoder.init(a, schema);
    defer decoder.deinit();
    var result = try decoder.decodeJson(a, input, .{});
    defer result.deinit();
    const bytes = try std.json.Stringify.valueAlloc(a, result.outcome.success, .{});
    defer a.free(bytes);
    try t.expectEqualStrings(expected, bytes);
}

test "a struct strips extra fields and emits declared order" {
    try success(&row,
        \\{"state":"done","other":"skip","name":"é"}
    ,
        \\{"name":"é","state":"done"}
    );
}

test "null, omission and a present zero produce distinct results" {
    const source =
        \\[{"name":"a","state":"open","score":null},{"name":"b","state":"done"},{"name":"c","state":"open","score":0}]
    ;
    try success(&rows, source, source);
}

test "a failed nested selection owns its complete first path" {
    var result = blk: {
        var decoder = try s.Decoder.init(a, &.{ .record = &rows });
        defer decoder.deinit();
        break :blk try decoder.decodeJson(a,
            \\{"runs":[{"name":"ok","state":"done"},{"name":"x","state":"oops","score":false}]}
        , .{});
    };
    defer result.deinit();
    try t.expectEqualDeep(@as([]const s.Segment, &.{ .{ .key = "runs" }, .{ .index = 1 }, .{ .key = "state" } }), result.outcome.failure);
}

test "record keys follow JavaScript index order" {
    var decoder = try s.Decoder.init(a, &.{ .record = &.boolean });
    defer decoder.deinit();
    var result = try decoder.decodeJson(a,
        \\{"01":null,"10":null,"2":7}
    , .{});
    defer result.deinit();
    try t.expectEqualStrings("2", result.outcome.failure[0].key);
}

test "required unknown needs a key even though null is valid" {
    const spec: s.Schema = .{ .structure = &.{.{ .key = "data", .schema = &.unknown }} };
    try success(&spec, "{\"data\":null}", "{\"data\":null}");
    var decoder = try s.Decoder.init(a, &spec);
    defer decoder.deinit();
    var result = try decoder.decodeJson(a, "{}", .{});
    defer result.deinit();
    try t.expectEqualStrings("data", result.outcome.failure[0].key);
}

test "compiled field names and string literals do not borrow the declaration" {
    var key = "k".*;
    var text = "v".*;
    var decoder = try s.Decoder.init(a, &.{ .structure = &.{.{
        .key = &key,
        .schema = &.{ .literal = .{ .string = &text } },
    }} });
    defer decoder.deinit();
    key[0] = 'x';
    text[0] = 'y';
    var input = "{\"k\":\"v\"}".*;
    var result = try decoder.decodeJson(a, &input, .{});
    defer result.deinit();
    @memset(&input, 0);
    try t.expectEqualStrings("v", result.outcome.success.object.get("k").?.string);
}

test "literal equality respects the JSON tag" {
    try success(&.{ .literal = .{ .number = -1.25 } }, "-1.25", "-1.25");
    try success(&.{ .literal = .{ .boolean = false } }, "false", "false");
    try success(&.{ .literal = .nil }, "null", "null");
    try success(&.nil, "null", "null");
    var decoder = try s.Decoder.init(a, &.{ .literal = .{ .number = 0 } });
    defer decoder.deinit();
    var result = try decoder.decodeJson(a, "false", .{});
    defer result.deinit();
    try t.expectEqual(0, result.outcome.failure.len);
}

test "invalid declarations fail before decoding" {
    try t.expectError(error.EmptyStruct, s.Decoder.init(a, &.{ .structure = &.{} }));
    try t.expectError(error.EmptyLiterals, s.Decoder.init(a, &.{ .literals = &.{} }));
    try t.expectError(error.InvalidUtf8, s.Decoder.init(a, &.{ .literals = &.{"\xff"} }));
    try t.expectError(error.InvalidNumber, s.Decoder.init(a, &.{ .literal = .{ .number = std.math.inf(f64) } }));
    const field: s.Field = .{ .key = "name", .schema = &.string };
    try t.expectError(error.DuplicateKey, s.Decoder.init(a, &.{ .structure = &.{ field, field } }));
    var cycle: s.Schema = .unknown;
    cycle = .{ .array = &cycle };
    try t.expectError(error.SchemaLimit, s.Decoder.init(a, &cycle));
}

test "malformed documents and resource limits are distinct from rejected values" {
    var decoder = try s.Decoder.init(a, &rows);
    defer decoder.deinit();
    try t.expectError(error.InvalidJson, decoder.decodeJson(a, "[", .{}));
    try t.expectError(error.VisitLimit, decoder.decodeJson(a, "[{}]", .{ .max_visits = 1 }));
    try t.expectError(error.DepthLimit, decoder.decodeJson(a, "[{}]", .{ .max_depth = 0 }));
}

test "effects read on each run and earlier outputs remain valid in their arena" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var decoder = try s.Decoder.init(a, &.{ .array = &.number });
    defer decoder.deinit();
    var request: s.Request = .{ .decoder = &decoder, .arena = &arena, .source = "bad" };
    const plan = request.decodeUnknownEffect();
    request.source = "[42]";
    const ok = plan.run();
    request.source = "[0,null]";
    const failed = plan.run();
    request.source = "}";
    try t.expectEqual(error.InvalidJson, plan.run().failure.decode);
    try t.expectEqual(1, failed.failure.issue[0].index);
    try t.expectEqual(42, ok.success.array.items[0].integer);
}

fn allocate(allocator: std.mem.Allocator) !void {
    var decoder = try s.Decoder.init(allocator, &rows);
    defer decoder.deinit();
    for ([_][]const u8{ "[{}]", "[{\"name\":\"a\",\"state\":\"open\"}]" }) |input| {
        var result = try decoder.decodeJson(allocator, input, .{});
        defer result.deinit();
    }
}

test "compilation, rejected values and successful values unwind allocation failures" {
    try t.checkAllAllocationFailures(a, allocate, .{});
}

const tagged: s.Schema = .{ .structure = &.{
    .{ .key = "label", .schema = &.string },
    .{ .key = "ok", .schema = &.{ .literal = .{ .boolean = true } } },
    .{ .key = "state", .schema = &.{ .literal = .{ .string = "ready" } } },
} };

fn issue(schema: *const s.Schema, input: []const u8, expected: []const s.Segment) !void {
    var decoder = try s.Decoder.init(a, schema);
    defer decoder.deinit();
    var result = try decoder.decodeJson(a, input, .{});
    defer result.deinit();
    try t.expectEqualDeep(expected, result.outcome.failure);
}

test "a nullable struct needs one matching tag and no contradictory tags" {
    const entries: s.Schema = .{ .record = &.{ .array = &.{ .nullable = &tagged } } };
    const path = [_]s.Segment{ .{ .key = "a.b" }, .{ .index = 1 }, .{ .key = "label" } };
    try issue(&entries,
        \\{"a.b":[null,{"label":"x","ok":1}]}
    , path[0..2]);
    try issue(&entries,
        \\{"a.b":[null,{"ok":true,"state":"wrong"}]}
    , path[0..2]);
    try issue(&entries,
        \\{"a.b":[null,{}]}
    , path[0..2]);
    try issue(&entries,
        \\{"a.b":[null,{"ok":false,"ok":true}]}
    , &path);
    try issue(&entries,
        \\{"a.b":[null,{"state":"ready"}]}
    , &path);
}

test "optionalKey skips the union selection performed by optional" {
    const optional: s.Schema = .{ .structure = &.{.{ .key = "row", .schema = &tagged, .presence = .optional }} };
    const key_only: s.Schema = .{ .structure = &.{.{ .key = "row", .schema = &tagged, .presence = .optional_key }} };
    const input =
        \\{"row":{"ok":false}}
    ;
    const path = [_]s.Segment{ .{ .key = "row" }, .{ .key = "label" } };
    try issue(&optional, input, path[0..1]);
    try issue(&key_only, input, &path);
    try success(&optional, "{}", "{}");
    try success(&key_only, "{}", "{}");
}

test "only required single literals select a candidate" {
    const schema: s.Schema = .{ .nullable = &.{ .structure = &.{
        .{ .key = "first", .schema = &.string },
        .{ .key = "id", .schema = &.{ .literal = .{ .number = 2 } } },
        .{ .key = "note", .schema = &.{ .literal = .nil } },
        .{ .key = "extra", .schema = &.{ .literal = .nil }, .presence = .optional },
    } } };
    const first: []const s.Segment = &.{.{ .key = "first" }};
    try issue(&schema, "{\"id\":2}", first);
    try issue(&schema, "{\"id\":2.0,\"extra\":false}", first);
    try issue(&schema, "{\"note\":null}", first);
    try issue(&schema, "{\"id\":\"2\"}", &.{});
    try issue(&schema, "{\"id\":2,\"note\":false}", &.{});
    try issue(&schema, "{\"extra\":null}", &.{});
}

fn allocateTagged(allocator: std.mem.Allocator) !void {
    var decoder = try s.Decoder.init(allocator, &.{ .nullable = &tagged });
    defer decoder.deinit();
    var result = try decoder.decodeJson(allocator, "{\"ok\":true}", .{});
    defer result.deinit();
    try t.expectEqualStrings("label", result.outcome.failure[0].key);
}

test "candidate selection releases scratch storage on allocation failure" {
    try t.checkAllAllocationFailures(a, allocateTagged, .{});
}

test "integers respect safe endpoints, inclusive ranges and fractional input" {
    try success(&.int, "-9007199254740991", "-9007199254740991");
    try success(&.int, "9007199254740991", "9007199254740991");
    const percent: s.Schema = .{ .bounded_int = .{ .min = 0, .max = 100 } };
    try success(&percent, "0", "0");
    try success(&percent, "100", "100");
    var decoder = try s.Decoder.init(a, &percent);
    defer decoder.deinit();
    for ([_][]const u8{ "-1", "101", "0.5", "\"0\"", "null" }) |input| {
        var result = try decoder.decodeJson(a, input, .{});
        defer result.deinit();
        try t.expectEqual(0, result.outcome.failure.len);
    }
}

test "checkpoint strings preserve whitespace and count UTF-16 units" {
    try success(&.non_empty_string, "\" \"", "\" \"");
    const two: s.Schema = .{ .string_length = .{ .min = 2, .max = 2 } };
    try success(&two, "\"🚀\"", "\"🚀\"");
    try success(&two, "\"e\\u0301\"", "\"é\"");
    const handle: s.Schema = .{ .structure = &.{.{ .key = "checkpoint", .schema = &two }} };
    var decoder = try s.Decoder.init(a, &.{ .array = &handle });
    defer decoder.deinit();
    for ([_][]const u8{ "é", "🚀a", "" }) |text| {
        const input = try std.fmt.allocPrint(a, "[{{\"checkpoint\":\"ab\"}},{{\"checkpoint\":\"{s}\"}}]", .{text});
        defer a.free(input);
        var result = try decoder.decodeJson(a, input, .{});
        defer result.deinit();
        try t.expectEqualDeep(@as([]const s.Segment, &.{ .{ .index = 1 }, .{ .key = "checkpoint" } }), result.outcome.failure);
    }
}

test "inverted and unsafe bounds fail during compilation" {
    try t.expectError(error.InvalidBounds, s.Decoder.init(a, &.{ .string_length = .{ .min = 2, .max = 1 } }));
    try t.expectError(error.InvalidBounds, s.Decoder.init(a, &.{ .bounded_int = .{ .min = 2, .max = 1 } }));
    try t.expectError(error.InvalidBounds, s.Decoder.init(a, &.{ .bounded_int = .{ .min = -9007199254740992 } }));
    try t.expectError(error.InvalidBounds, s.Decoder.init(a, &.{ .bounded_int = .{ .max = 9007199254740992 } }));
}

const opened: s.Schema = .{ .structure = &.{
    .{ .key = "_tag", .schema = &.{ .literal = .{ .string = "open" } } },
    .{ .key = "name", .schema = &.non_empty_string },
} };
const closed: s.Schema = .{ .structure = &.{
    .{ .key = "_tag", .schema = &.{ .literal = .{ .string = "close" } } },
    .{ .key = "code", .schema = &.int },
} };
const event: s.Schema = .{ .tagged_union = .{ .members = &.{ opened, closed } } };

test "tagged unions preserve member projection and nested issue paths" {
    try success(&event,
        \\{"code":2,"extra":true,"_tag":"close"}
    ,
        \\{"_tag":"close","code":2}
    );
    const maybe: s.Schema = .{ .nullable = &event };
    const list: s.Schema = .{ .array = &maybe };
    const envelope: s.Schema = .{ .structure = &.{.{ .key = "items", .schema = &list, .presence = .optional }} };
    try success(&envelope, "{}", "{}");
    var decoder = try s.Decoder.init(a, &envelope);
    defer decoder.deinit();
    for ([_][]const u8{ "{}", "{\"_tag\":\"other\"}", "{\"_tag\":2}", "{\"_tag\":\"open\",\"name\":\"\"}" }, 0..) |item, i| {
        const source = try std.fmt.allocPrint(a, "{{\"items\":[null,{s}]}}", .{item});
        defer a.free(source);
        var result = try decoder.decodeJson(a, source, .{});
        defer result.deinit();
        const path = result.outcome.failure;
        try t.expectEqual(@as(usize, if (i == 3) 3 else 2), path.len);
        try t.expectEqualStrings("items", path[0].key);
        try t.expectEqual(1, path[1].index);
        if (i == 3) try t.expectEqualStrings("name", path[2].key);
    }
}

test "compilation rejects ambiguous tags, non-objects and additional required literals" {
    try t.expectError(error.InvalidTaggedUnion, s.Decoder.init(a, &.{ .tagged_union = .{ .members = &.{opened} } }));
    for ([_]s.Schema{ opened, .number, row, tagged }) |other| {
        try t.expectError(error.InvalidTaggedUnion, s.Decoder.init(a, &.{ .tagged_union = .{ .members = &.{ opened, other } } }));
    }
    const extra: s.Schema = .{ .structure = &.{
        .{ .key = "_tag", .schema = &.{ .literal = .{ .string = "other" } } },
        .{ .key = "ok", .schema = &.{ .literal = .{ .boolean = true } } },
    } };
    try t.expectError(error.InvalidTaggedUnion, s.Decoder.init(a, &.{ .tagged_union = .{ .members = &.{ opened, extra } } }));
}

fn allocateUnion(allocator: std.mem.Allocator) !void {
    var decoder = try s.Decoder.init(allocator, &event);
    defer decoder.deinit();
    var result = try decoder.decodeJson(allocator, "{\"_tag\":\"unknown\"}", .{});
    defer result.deinit();
    try t.expectEqual(0, result.outcome.failure.len);
}

test "selecting a union member and rejecting unknown tags releases allocations" {
    try t.checkAllAllocationFailures(a, allocateUnion, .{});
}

test "custom discriminators are copied and must be required" {
    var key = [_]u8{ 't', 'y', 'p', 'e' };
    const read: s.Schema = .{ .structure = &.{
        .{ .key = "type", .schema = &.{ .literal = .{ .string = "read" } } },
        .{ .key = "path", .schema = &.string },
    } };
    var field: s.Field = .{ .key = "type", .schema = &.{ .literal = .{ .string = "stop" } } };
    const stop: s.Schema = .{ .structure = (&field)[0..1] };
    const schema: s.Schema = .{ .tagged_union = .{ .key = &key, .members = &.{ read, stop } } };
    var decoder = try s.Decoder.init(a, &schema);
    defer decoder.deinit();
    field.presence = .optional_key;
    try t.expectError(error.InvalidTaggedUnion, s.Decoder.init(a, &schema));
    key[0] = 0xff;
    try t.expectError(error.InvalidUtf8, s.Decoder.init(a, &schema));
    var result = try decoder.decodeJson(a, "{\"type\":\"read\"}", .{});
    defer result.deinit();
    try t.expectEqual(1, result.outcome.failure.len);
    try t.expectEqualStrings("path", result.outcome.failure[0].key);
}

test "tagged union compilation checks the schema budget before reading members" {
    const members = try a.alloc(s.Schema, 100000);
    defer a.free(members);
    try t.expectError(error.SchemaLimit, s.Decoder.init(a, &.{ .tagged_union = .{ .members = members } }));
}

test "one service plan decodes multiple requests and preserves the issue from a different arena" {
    const Input = struct {
        pub const Service = *const s.Request;

        fn read(_: void, request: *const s.Request) s.effect.Effect(std.json.Value, s.Failure) {
            return request.decodeUnknownEffect();
        }
    };
    var numbers = try s.Decoder.init(a, &.{ .array = &.int });
    defer numbers.deinit();
    var flag = try s.Decoder.init(a, &.boolean);
    defer flag.deinit();
    var first = std.heap.ArenaAllocator.init(a);
    defer first.deinit();
    const bad: s.Request = .{ .arena = &first, .decoder = &numbers, .source = "[1,false]" };
    const plan = s.effect.service(Input, s.Failure).flatMap({}, Input.read);
    const path = plan.provideService(Input, &bad).run().failure.issue;
    {
        var second = std.heap.ArenaAllocator.init(a);
        defer second.deinit();
        var other: s.Request = .{ .arena = &second, .decoder = &flag, .source = "true" };
        const bound = plan.provideService(Input, &other);
        try t.expect(bound.run().success.bool);
        other.source = "{";
        try t.expectEqual(error.InvalidJson, bound.run().failure.decode);
    }
    try t.expect(plan.run() == .defect);
    try t.expectEqual(1, path.len);
    try t.expectEqual(1, path[0].index);
}

test "scoped decoding reports each outcome without taking ownership of the arena" {
    const fx = s.effect;
    const Observer = struct {
        count: u8 = 0,
        last: ?fx.ScopeExit = null,

        fn note(self: *@This(), tag: fx.ScopeExit) void {
            self.count += 1;
            self.last = tag;
        }
    };
    var observer: Observer = .{};
    var decoder = try s.Decoder.init(a, &.string);
    defer decoder.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var input: s.Request = .{ .decoder = &decoder, .source = "\"ok\"", .arena = &arena };
    const notify = fx.addFinalizer(s.Failure, &observer, Observer.note);
    const plan = fx.scoped(1, notify.andThen(input.decodeUnknownEffect()));
    const first = plan.run();
    try t.expectEqual(fx.ScopeExit.success, observer.last.?);
    try t.expectEqualStrings("ok", first.success.string);

    input.source = "42";
    try t.expect(plan.run().failure == .issue);
    try t.expectEqual(fx.ScopeExit.failure, observer.last.?);
    try t.expectEqual(2, observer.count);
    try t.expectEqualStrings("ok", first.success.string);
}

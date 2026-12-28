const std = @import("std");
const schema = @import("effect_schema");

const task: schema.Schema = .{ .structure = &.{
    .{ .key = "name", .schema = &.string },
    .{ .key = "done", .schema = &.boolean, .presence = .optional },
} };

pub fn main(init: std.process.Init) !void {
    var decoder = try schema.Decoder.init(init.gpa, &.{ .array = &task });
    defer decoder.deinit();
    var result = try decoder.decodeJson(init.gpa,
        \\[{"name":"build","extra":42},{"name":"check","done":true}]
    , .{});
    defer result.deinit();

    switch (result.outcome) {
        .success => |items| for (items.array.items) |item| {
            const name = item.object.get("name").?.string;
            const done = if (item.object.get("done")) |v| v.bool else false;
            std.debug.print("{s} {s}\n", .{ if (done) "done" else "todo", name });
        },
        .failure => return error.InvalidTask,
    }
}

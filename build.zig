const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lib = b.addModule("effect_schema", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const opts = .{ .target = target, .optimize = optimize };
    lib.addImport("zod", b.dependency("zod", opts).module("zod"));
    lib.addImport("effect", b.dependency("effect", opts).module("effect"));
    const tests = b.addTest(.{ .root_module = lib });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    const demo = b.addExecutable(.{
        .name = "effect-schema-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "effect_schema", .module = lib }},
        }),
    });
    b.installArtifact(demo);
    b.step("example", "Decode a list of tasks").dependOn(&b.addRunArtifact(demo).step);

    const runner = b.addExecutable(.{
        .name = "effect-schema-batch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parity.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "effect_schema", .module = lib }},
        }),
    });
    const compare = b.addSystemCommand(&.{ "node", "tests/parity.mjs" });
    compare.addArtifactArg(runner);
    b.step("parity", "Compare with Effect Schema 4.1.1").dependOn(&compare.step);
}

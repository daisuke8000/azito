const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const azito = b.dependency("azito", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "people",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "azito", .module = azito.module("azito") }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    // A small database that comes with azito.
    run.addFileArg(azito.path("test/fixtures/reserved-0.db"));
    b.step("run", "Print the people in the sample database").dependOn(&run.step);
}

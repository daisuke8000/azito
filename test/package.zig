//! Tests of the rules for the package.

const std = @import("std");
const manifest = @import("build.zig.zon");

test "build.zig.zon has no dependencies" {
    const names = comptime std.meta.fieldNames(@TypeOf(manifest.dependencies));
    for (names) |name| std.debug.print("unexpected dependency: {s}\n", .{name});
    try std.testing.expectEqual(0, names.len);
}

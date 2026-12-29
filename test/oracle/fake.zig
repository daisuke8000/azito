//! Fake versions of sqlite3 for the tests, which run some sh code before the real one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sqlite3 = @import("sqlite3.zig").Sqlite3;
const Workspace = @import("workspace.zig").Workspace;

/// Makes a fake sqlite3 that runs `prologue` before the real one. `prologue` is sh code, and `$*` has all the arguments.
pub fn create(arena: Allocator, space: Workspace, real: Sqlite3, prologue: []const u8) !Sqlite3 {
    const text = try std.fmt.allocPrint(arena, "#!/bin/sh\n{s}\nexec \"$REAL\" \"$@\"\n", .{prologue});
    const with_real = try std.mem.replaceOwned(u8, arena, text, "$REAL", real.path);
    try space.dir.writeFile(space.io, .{
        .sub_path = "fake",
        .data = with_real,
        .flags = .{ .permissions = .executable_file },
    });
    return .{ .source = "fake", .path = try space.dir.realPathFileAlloc(space.io, "fake", arena) };
}

/// Makes a fake sqlite3 that reserves 12 bytes by default and cannot go lower, like the one from Apple.
pub fn createReserving12(arena: Allocator, space: Workspace, real: Sqlite3) !Sqlite3 {
    // Once set, the reserve cannot be made smaller. `.filectrl` writes the value to stdout, so throw that away.
    try space.dir.writeFile(space.io, .{
        .sub_path = "fake.init",
        .data = ".output /dev/null\n.filectrl reserve_bytes 12\n.output\n",
    });
    // Replaces `-init /dev/null`. The child runs inside `space`.
    return create(arena, space, real,
        \\for arg do
        \\  shift
        \\  if [ "$arg" = /dev/null ]; then arg=fake.init; fi
        \\  set -- "$@" "$arg"
        \\done
    );
}

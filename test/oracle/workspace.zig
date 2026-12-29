//! A temporary folder for each test.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const parent_path = ".zig-cache/tmp";

pub const Workspace = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
};

/// Makes a new temporary folder and calls `function(workspace, args...)`.
/// Deletes the folder if that succeeds. If it fails, keeps the folder and prints where it is to stderr.
pub fn run(gpa: Allocator, io: Io, comptime function: anytype, args: anytype) !void {
    var message: Io.Writer.Allocating = .init(gpa);
    defer message.deinit();
    defer if (message.written().len > 0) std.debug.print("{s}", .{message.written()});
    return runReporting(gpa, io, &message.writer, function, args);
}

/// Like `run`, but writes the place of the kept folder to `log`.
pub fn runReporting(gpa: Allocator, io: Io, log: *Io.Writer, comptime function: anytype, args: anytype) !void {
    var random: [12]u8 = undefined;
    io.random(&random);
    const relative: []const u8 = parent_path ++ "/azito-oracle-" ++ std.fmt.bytesToHex(random, .lower);
    const name = relative[parent_path.len + 1 ..];

    var parent = try Io.Dir.cwd().createDirPathOpen(io, parent_path, .{});
    defer parent.close(io);
    try parent.createDir(io, name, .default_dir);

    runInside(gpa, io, parent, name, function, args) catch |err| {
        // If the absolute path cannot be found, do not hide the original error. Show the path from the root of the repository instead.
        const path = parent.realPathFileAlloc(io, name, gpa) catch null;
        defer if (path) |p| gpa.free(p);
        try log.print("failed with {t}; files are kept in {s}\n", .{ err, path orelse relative });
        return err;
    };
}

/// Calls `function` with `name` inside `parent`, and deletes `name` if that succeeds.
fn runInside(gpa: Allocator, io: Io, parent: Io.Dir, name: []const u8, comptime function: anytype, args: anytype) !void {
    {
        var dir = try parent.openDir(io, name, .{});
        defer dir.close(io);
        const workspace: Workspace = .{ .gpa = gpa, .io = io, .dir = dir };
        try @call(.auto, function, .{workspace} ++ args);
    }
    try parent.deleteTree(io, name);
}

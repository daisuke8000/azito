//! A tool that runs one command while it holds a write lock on a byte range of a file.
//! The tests use it to lock a single one of the ranges, which the real sqlite3 cannot be made to do.
//!
//! Usage: `lockhold FILE START:LEN COMMAND...`
//! Ranges are written as for `lockprobe`. It waits for the command and exits with the same code.
//! If it cannot take the lock, it exits with 1 without running the command.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const Range = @import("lockprobe.zig").Range;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) std.process.fatal("usage: lockhold FILE START:LEN COMMAND...", .{});

    const file = Io.Dir.cwd().openFile(init.io, args[1], .{ .mode = .read_write }) catch |err|
        std.process.fatal("cannot open {s}: {t}", .{ args[1], err });
    defer file.close(init.io);
    const range = Range.parse(args[2]) catch |err| std.process.fatal("bad range {s}: {t}", .{ args[2], err });

    const F = posix.F;
    var flock = std.mem.zeroes(posix.Flock);
    flock.type = F.WRLCK;
    flock.whence = posix.SEEK.SET;
    flock.start = range.start;
    flock.len = range.len;
    const result = switch (builtin.os.tag) {
        .linux => std.os.linux.errno(std.os.linux.fcntl(file.handle, F.SETLK, @intFromPtr(&flock))),
        .macos => posix.errno(std.c.fcntl(file.handle, F.SETLK, &flock)),
        else => @compileError("lockhold supports only Linux and macOS"),
    };
    if (result != .SUCCESS) std.process.fatal("cannot lock {s}: {t}", .{ args[2], result });

    // The child does not inherit the lock, so this process keeps holding it until the command ends.
    var command = try std.process.spawn(init.io, .{ .argv = args[3..] });
    return switch (try command.wait(init.io)) {
        .exited => |code| code,
        else => 1,
    };
}

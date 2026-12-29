//! A tool that shows whether other processes hold locks on byte ranges of a file.
//!
//! Usage: `lockprobe FILE START:LEN...`
//! Numbers are decimal, or hexadecimal with `0x`. As in `fcntl`, a length of 0 means no end.
//!
//! Prints one line per range to stdout: the given range on the left, then the full range of the lock it found and its owner.
//!
//!     0x40000000:1 none
//!     0x40000002:510 read 0x40000002:510 pid 1234
//!
//! `F_GETLK` reports only one of the locks that overlap the range. To see them all, split the range into several arguments.
//! A process cannot see its own locks, so run this as a separate process, not inside the one that holds the lock.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const Range = struct {
    start: u63,
    len: u63,

    pub fn parse(text: []const u8) !Range {
        const start, const len = std.mem.cutScalar(u8, text, ':') orelse return error.InvalidRange;
        return .{
            .start = try std.fmt.parseInt(u63, start, 0),
            .len = try std.fmt.parseInt(u63, len, 0),
        };
    }

    pub fn format(self: Range, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("0x{x}:{d}", .{ self.start, self.len });
    }
};

const Lock = struct {
    kind: enum { read, write },
    range: Range,
    pid: posix.pid_t,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) std.process.fatal("usage: lockprobe FILE START:LEN...", .{});

    const file = Io.Dir.cwd().openFile(init.io, args[1], .{}) catch |err|
        std.process.fatal("cannot open {s}: {t}", .{ args[1], err });
    defer file.close(init.io);

    var buffer: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    for (args[2..]) |arg| {
        const range = Range.parse(arg) catch |err| std.process.fatal("bad range {s}: {t}", .{ arg, err });
        const found = probe(file.handle, range) catch |err| std.process.fatal("cannot probe {s}: {t}", .{ arg, err });
        if (found) |lock| {
            try stdout.interface.print("{f} {t} {f} pid {d}\n", .{ range, lock.kind, lock.range, lock.pid });
        } else {
            try stdout.interface.print("{f} none\n", .{range});
        }
    }
    try stdout.interface.flush();
}

/// Returns one lock of another process that overlaps `range`, or null.
fn probe(fd: posix.fd_t, range: Range) !?Lock {
    const F = posix.F;
    var flock = std.mem.zeroes(posix.Flock);
    // A write lock conflicts with both read and write locks, so this finds either kind.
    flock.type = F.WRLCK;
    flock.whence = posix.SEEK.SET;
    flock.start = range.start;
    flock.len = range.len;
    while (true) switch (getLock(fd, &flock)) {
        .SUCCESS => break,
        .INTR => continue,
        .INVAL, .OVERFLOW => return error.InvalidRange,
        else => |err| return posix.unexpectedErrno(err),
    };
    return .{
        .kind = switch (flock.type) {
            F.UNLCK => return null,
            F.RDLCK => .read,
            F.WRLCK => .write,
            else => return error.UnexpectedLockType,
        },
        .range = .{
            .start = std.math.cast(u63, flock.start) orelse return error.UnexpectedLockRange,
            .len = std.math.cast(u63, flock.len) orelse return error.UnexpectedLockRange,
        },
        .pid = flock.pid,
    };
}

fn getLock(fd: posix.fd_t, flock: *posix.Flock) posix.E {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            return linux.errno(linux.fcntl(fd, linux.F.GETLK, @intFromPtr(flock)));
        },
        .macos => return posix.errno(std.c.fcntl(fd, std.c.F.GETLK, flock)),
        else => @compileError("lockprobe supports only Linux and macOS"),
    }
}

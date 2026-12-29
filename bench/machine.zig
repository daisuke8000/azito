//! Reads from the Linux `/proc` what machine the benchmark ran on.
//! The results file is published, so it must not contain the machine name or folder paths.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// Files in `/proc` report a size of 0, so read them in order until the end.
pub fn readProc(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(gpa, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}

/// The value of a `name: value` line. Returns the first match.
pub fn field(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// The number of bytes in a value of the form `123 kB`, as found in `/proc/self/status` and `/proc/meminfo`.
pub fn sizeField(text: []const u8, name: []const u8) !u64 {
    const value = field(text, name) orelse return error.MissingField;
    const digits = std.mem.cutSuffix(u8, value, " kB") orelse return error.UnexpectedUnit;
    return try std.fmt.parseInt(u64, digits, 10) * 1024;
}

/// Writes the name of the CPU. Linux on ARM does not tell it, so there this writes the implementer and part numbers.
pub fn writeCpu(cpuinfo: []const u8, out: *Io.Writer) Io.Writer.Error!void {
    if (field(cpuinfo, "model name")) |name| return out.writeAll(name);
    const implementer = field(cpuinfo, "CPU implementer") orelse return out.writeAll("unknown model");
    try out.print("implementer {s}, part {s}", .{ implementer, field(cpuinfo, "CPU part") orelse "unknown" });
}

/// Only the numeric part of the kernel version. What follows can contain a name chosen by whoever built it.
pub fn kernelVersion(release: []const u8) []const u8 {
    const end = std.mem.indexOfNone(u8, release, "0123456789.") orelse release.len;
    return release[0..end];
}

/// Finds in `/proc/self/mountinfo` the type of the filesystem that holds the absolute path `path`.
pub fn filesystemType(mountinfo: []const u8, path: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var longest: usize = 0;
    var lines = std.mem.splitScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        // The order is: ID, parent ID, device, root inside the filesystem, mount point, ..., `-`, type, ...
        const separator = std.mem.indexOf(u8, line, " - ") orelse continue;
        var before = std.mem.tokenizeScalar(u8, line[0..separator], ' ');
        for (0..4) |_| _ = before.next();
        const mounted_on = before.next() orelse continue;
        var after = std.mem.tokenizeScalar(u8, line[separator + 3 ..], ' ');
        const kind = after.next() orelse continue;
        const len = coveredLen(mounted_on, path) orelse continue;
        // When several are mounted at the same place, the last one is visible.
        if (found == null or len >= longest) {
            found = kind;
            longest = len;
        }
    }
    return found;
}

/// If `path` is inside `mounted_on`, returns the length that they share.
/// Spaces and some other characters in `mounted_on` are written as three octal digits, like `\040`.
fn coveredLen(mounted_on: []const u8, path: []const u8) ?usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < mounted_on.len) : (len += 1) {
        var byte = mounted_on[i];
        i += 1;
        if (byte == '\\' and mounted_on.len - i >= 3) {
            byte = std.fmt.parseInt(u8, mounted_on[i..][0..3], 8) catch return null;
            i += 3;
        }
        if (len == path.len or path[len] != byte) return null;
    }
    const whole = len == path.len or path[len] == '/' or (len > 0 and path[len - 1] == '/');
    return if (whole) len else null;
}

test "bench: sizes are read from the lines of proc" {
    const status = "Name:\tx VmHWM: 5 kB\nVmHWM:\t    1776 kB\nVmRSS:\t 16 kB\nThreads:\t1\n";
    try testing.expectEqual(1776 * 1024, try sizeField(status, "VmHWM"));
    try testing.expectEqual(16 * 1024, try sizeField(status, "VmRSS"));
    try testing.expectError(error.UnexpectedUnit, sizeField(status, "Threads"));
    try testing.expectError(error.MissingField, sizeField(status, "VmPeak"));
}

test "bench: the CPU is named, or numbered where Linux gives no name" {
    for ([_][2][]const u8{
        .{ "processor\t: 0\nmodel name\t: Some CPU @ 2GHz\n", "Some CPU @ 2GHz" },
        .{ "processor\t: 0\nCPU implementer\t: 0x41\nCPU part\t: 0xd0c\n", "implementer 0x41, part 0xd0c" },
        .{ "", "unknown model" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeCpu(case[0], &out.writer);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

test "bench: only the numbers of the kernel version are kept" {
    try testing.expectEqualStrings("6.1.0", kernelVersion("6.1.0-custom.15-arm64"));
    try testing.expectEqualStrings("6.1.0", kernelVersion("6.1.0"));
    try testing.expectEqualStrings("", kernelVersion("custom"));
}

test "bench: the filesystem is the one mounted closest to the path" {
    const mountinfo =
        \\1 0 0:1 / / rw,relatime - overlay overlay rw,lowerdir=/a
        \\2 1 0:2 / /work rw master:1 - ext4 /dev/a rw
        \\3 1 0:3 / /work/my\040files rw - xfs /dev/b rw
        \\4 1 0:4 / /over rw - ext4 /dev/c rw
        \\5 1 0:5 / /over rw - tmpfs tmpfs rw
        \\
    ;
    for ([_][2][]const u8{
        .{ "/", "overlay" },
        .{ "/workshop", "overlay" },
        .{ "/work", "ext4" },
        .{ "/work/a", "ext4" },
        .{ "/work/my files/a", "xfs" },
        .{ "/over/a", "tmpfs" },
    }) |case| try testing.expectEqualStrings(case[1], filesystemType(mountinfo, case[0]).?);
    try testing.expectEqual(null, filesystemType("", "/"));
}

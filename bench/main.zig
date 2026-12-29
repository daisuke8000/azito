//! The program behind `zig build bench -- NAME`, which measures speed.

const std = @import("std");
const Io = std.Io;
const measurement = @import("measurement.zig");
const read = @import("read.zig");

pub const std_options: std.Options = .{ .log_level = .info };

/// `build.zig` passes how libsqlite3 was chosen and where it is, followed by the arguments that the user typed.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], read.child_command)) {
        var buffer: [1024]u8 = undefined;
        var stdout: Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
        try read.runMeasurement(init.io, args[2..], &stdout.interface);
        try stdout.interface.flush();
        return 0;
    }
    if (args.len == 4 and std.mem.eql(u8, args[3], "read")) {
        const source = std.meta.stringToEnum(measurement.LibrarySource, args[1]) orelse return error.InvalidArguments;
        try read.run(init.gpa, init.io, source, args[2]);
        return 0;
    }
    std.log.err("usage: zig build bench -- read", .{});
    return 2;
}

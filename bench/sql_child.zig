//! The program that `sql.zig` runs as a child process for every answer and measurement.
//!
//! It is not part of the program in `main.zig`, because the compiler builds a function that is used in more places
//! differently. With the SQL code in the same program, the read benchmark was about 15% slower at reading the whole table.

const std = @import("std");
const sql = @import("sql.zig");

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    try sql.runMeasurement(init.io, args[@min(1, args.len)..], &stdout.interface);
    try stdout.interface.flush();
}

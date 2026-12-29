const std = @import("std");
const Io = std.Io;
const cli = @import("cli.zig");

/// The entry point of the `azito` command. The work is done in `cli.run`.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buffer: [64 * 1024]u8 = undefined;
    var log_buffer: [1024]u8 = undefined;
    // Always write at the current position, so that output an earlier command wrote (with `>>`, for
    // example) is not overwritten.
    var stdout: Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buffer);
    var stderr: Io.File.Writer = .initStreaming(.stderr(), init.io, &log_buffer);
    const context: cli.Context = .{
        .gpa = init.gpa,
        .io = init.io,
        .dir = .cwd(),
        .out = &stdout.interface,
        .log = &stderr.interface,
    };
    return cli.run(context, args[@min(args.len, 1)..]) catch |err| switch (err) {
        error.WriteFailed => {
            // If stderr cannot be written either, the exit code alone reports the failure.
            if (stdout.err) |cause| stderr.interface.print("azito: cannot write the output: {t}\n", .{cause}) catch {};
            stderr.interface.flush() catch {};
            return cli.exit_failure;
        },
    };
}

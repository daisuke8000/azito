//! Checks before the oracle tests that every sqlite3 to be used has the features they need, and prints a table to stderr.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite3 = @import("sqlite3.zig");
const workspace = @import("workspace.zig");

pub fn main(init: std.process.Init) !void {
    report(init.gpa, init.arena.allocator(), init.io, init.minimal.environ, .stderr()) catch |err| switch (err) {
        error.Sqlite3NotFound, error.MissingFeature => std.process.exit(1), // What is missing has already been printed.
        else => |e| return e,
    };
}

/// Checks every sqlite3 to be used and writes the tables to `file`. Whatever error it ends with, it first writes the table so far and where the kept folder is.
pub fn report(gpa: Allocator, arena: Allocator, io: Io, environ: std.process.Environ, file: Io.File) !void {
    var buffer: [4096]u8 = undefined;
    var writer: Io.File.Writer = .initStreaming(file, io, &buffer);
    const log = &writer.interface;

    const result = check(gpa, arena, io, environ, log);
    try log.flush();
    return result;
}

fn check(gpa: Allocator, arena: Allocator, io: Io, environ: std.process.Environ, log: *Io.Writer) !void {
    const found = try sqlite3.find(arena, io, environ, log);
    var failed = false;
    // Even if the first one lacks something, go on to print the table of the second.
    for (found) |candidate| {
        workspace.runReporting(gpa, io, log, checkOne, .{ arena, candidate, log }) catch |err| switch (err) {
            error.MissingFeature => failed = true,
            else => |e| return e,
        };
    }
    if (failed) return error.MissingFeature;
}

fn checkOne(space: workspace.Workspace, arena: Allocator, candidate: sqlite3.Sqlite3, log: *Io.Writer) !void {
    return sqlite3.checkFeatures(arena, space, candidate, log);
}

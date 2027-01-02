//! Measures the read speed of azito and SQLite, and writes it to `RESULTS.md`.
//!
//! Runs itself again as a child process for every pair of scene and engine, so that their memory use does not mix.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const harness = @import("harness.zig");
const measurement = @import("measurement.zig");
const report = @import("report.zig");
const sqlite = @import("sqlite.zig");
const conditions = measurement.conditions;
const Digest = measurement.Digest;
const Engine = measurement.Engine;
const Result = measurement.Result;
const Scene = measurement.Scene;

/// Makes the file to read, measures every scene and writes the results.
/// `library` is the path of the libsqlite3 that was linked.
pub fn run(gpa: Allocator, io: Io, source: measurement.LibrarySource, library: []const u8) !void {
    // The child processes run the same program in the same environment, so they load the same library.
    try sqlite.checkLibrary(io, library);

    const program = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(program);
    const file: harness.TestFile = try .create(gpa, io, .only_t);
    defer file.delete(gpa, io);

    var results: report.Results = undefined;
    for (std.enums.values(Scene)) |scene| {
        var pair: std.enums.EnumArray(Engine, Result) = undefined;
        for (std.enums.values(Engine)) |engine| {
            std.log.info("measuring {t} with {t}", .{ scene, engine });
            try file.readIntoPageCache(io);
            pair.set(engine, try harness.runChild(Result, gpa, io, program, &.{ child_command, @tagName(engine), @tagName(scene), file.path }));
        }
        try checkSame(scene, pair.get(.azito), pair.get(.sqlite));
        results.set(scene, pair);
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try report.write(&text.writer, try file.environment(arena.allocator(), io, source), results);
    try harness.writeResults(gpa, io, .read, text.written());
}

/// Checks that both read the same rows in the same order and got the same values.
fn checkSame(scene: Scene, a: Result, b: Result) !void {
    const expected = conditions.repeatCount(scene) * conditions.rowsPerRepeat(scene);
    if (a.rows == expected and b.rows == expected and a.digest == b.digest) return;
    std.log.err("{t}: azito read {d} rows ({x}), SQLite read {d} rows ({x}), expected {d} rows", .{ scene, a.rows, a.digest, b.rows, b.digest, expected });
    return error.DifferentRows;
}

/// The first argument when this runs as a child process. Not meant for users.
pub const child_command = "measure-read";

/// `args` are the engine, the scene and the path of the file. Writes the result to `out` as JSON.
pub fn runMeasurement(io: Io, args: []const [:0]const u8, out: *Io.Writer) !void {
    if (args.len != 3) return error.InvalidArguments;
    const engine = std.meta.stringToEnum(Engine, args[0]) orelse return error.InvalidArguments;
    const scene = std.meta.stringToEnum(Scene, args[1]) orelse return error.InvalidArguments;
    const result = switch (engine) {
        .azito => try measure(@import("azito.zig").Reader, io, scene, args[2]),
        .sqlite => try measure(sqlite.Reader, io, scene, args[2]),
    };
    try std.json.Stringify.value(result, .{}, out);
}

/// Measures one scene. `Reader` is the one from `azito.zig` or `sqlite.zig`.
fn measure(comptime Reader: type, io: Io, scene: Scene, path: [:0]const u8) !Result {
    // Touch all the memory of the measuring side before starting, so that it is not counted as memory of the reader.
    const gpa = std.heap.page_allocator;
    const times = try gpa.alloc(u64, conditions.repeatCount(scene));
    defer gpa.free(times);
    @memset(times, 1);
    const rowids = try gpa.alloc(i64, if (scene == .lookup) times.len else 0);
    defer gpa.free(rowids);
    harness.fillKeys(rowids, conditions.row_count);

    var digest: Digest = .{};
    var rows: u64 = 0;
    const start_bytes = try harness.resetPeakMemory(io);
    {
        var reader: Reader = undefined;
        try reader.open(io, path);
        try reader.checkSettings();
        switch (scene) {
            .scan => for (times) |*time| {
                const start = harness.now(io);
                rows += try reader.scan(&digest);
                time.* = harness.now(io) - start;
            },
            .lookup => {
                try reader.beginLookups();
                // The end of one repeat is the start of the next, so that the clock is read less often.
                var start = harness.now(io);
                for (times, rowids) |*time, rowid| {
                    try reader.lookup(rowid, &digest);
                    const end = harness.now(io);
                    time.* = end - start;
                    start = end;
                }
                rows = times.len;
                try reader.endLookups();
            },
            .open => {},
        }
        try reader.close();
    }
    if (scene == .open) for (times) |*time| {
        var reader: Reader = undefined;
        const start = harness.now(io);
        try reader.open(io, path);
        try reader.readFirst(&digest);
        time.* = harness.now(io) - start;
        try reader.close();
        rows += 1;
    };
    const peak_bytes = try harness.peakMemory(io);
    return .init(times, rows, digest, start_bytes, peak_bytes);
}

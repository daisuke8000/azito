//! Measures the speed of the same SQL statements in azito and SQLite, and writes it to `RESULTS.md`.
//!
//! Runs the program of `sql_child.zig` for every pair of query and engine, so that their memory use does not mix.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const harness = @import("harness.zig");
const measurement = @import("measurement.zig");
const queries = @import("queries.zig");
const report = @import("report.zig");
const sqlite = @import("sqlite.zig");
const Answer = queries.Answer;
const Digest = measurement.Digest;
const Engine = measurement.Engine;
const Query = queries.Query;
const Result = measurement.Result;

/// Makes the file to read, compares the answers to every query, measures them and writes the results.
/// `library` is the path of the libsqlite3 that was linked. `child` is the path of the program of `sql_child.zig`.
pub fn run(gpa: Allocator, io: Io, source: measurement.LibrarySource, library: []const u8, child: []const u8) !void {
    // The child processes are linked in the same way and run in the same environment, so they load the same library.
    try sqlite.checkLibrary(io, library);
    const file: harness.TestFile = try .create(gpa, io, .t_and_u);
    defer file.delete(gpa, io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const environment = try file.environment(arena.allocator(), io, source);
    try queries.checkRange(environment.file_bytes);
    const results = try queries.measureAll(ChildRunner{ .program = child, .gpa = gpa, .io = io, .file = file });

    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try report.writeSql(&text.writer, environment, results);
    try harness.writeResults(gpa, io, .sql, text.written());
}

/// Runs each query in a child process.
const ChildRunner = struct {
    program: []const u8,
    gpa: Allocator,
    io: Io,
    file: harness.TestFile,

    pub fn answer(self: ChildRunner, engine: Engine, query: Query) !Answer {
        std.log.info("answering {t} with {t}", .{ query, engine });
        return harness.runChild(Answer, self.gpa, self.io, self.program, &.{ "answer", @tagName(engine), @tagName(query), self.file.path });
    }

    pub fn measure(self: ChildRunner, engine: Engine, query: Query) !Result {
        std.log.info("measuring {t} with {t}", .{ query, engine });
        try self.file.readIntoPageCache(self.io);
        return harness.runChild(Result, self.gpa, self.io, self.program, &.{ "measure", @tagName(engine), @tagName(query), self.file.path });
    }

    pub fn explain(_: ChildRunner, query: Query, a: Answer, b: Answer) void {
        std.log.err("{t}: azito answered {d} rows ({x}), SQLite answered {d} rows ({x}); nothing was measured", .{ query, a.rows, a.digest, b.rows, b.digest });
    }
};

/// What the child process does. `args` are `answer` or `measure`, the engine, the query and the path of the file. Writes the result to `out` as JSON.
pub fn runMeasurement(io: Io, args: []const [:0]const u8, out: *Io.Writer) !void {
    if (args.len != 4) return error.InvalidArguments;
    const task = std.meta.stringToEnum(enum { answer, measure }, args[0]) orelse return error.InvalidArguments;
    const engine = std.meta.stringToEnum(Engine, args[1]) orelse return error.InvalidArguments;
    const query = std.meta.stringToEnum(Query, args[2]) orelse return error.InvalidArguments;
    switch (engine) {
        inline else => |chosen| {
            const Runner = switch (chosen) {
                .azito => @import("azito.zig").Runner,
                .sqlite => sqlite.Runner,
            };
            switch (task) {
                .answer => try std.json.Stringify.value(try answerOnce(Runner, io, query, args[3]), .{}, out),
                .measure => try std.json.Stringify.value(try measure(Runner, io, query, args[3]), .{}, out),
            }
        },
    }
}

/// Runs `query` once, or for a lookup once with each key. `Runner` is the one from `azito.zig` or `sqlite.zig`.
fn answerOnce(comptime Runner: type, io: Io, query: Query, path: [:0]const u8) !Answer {
    const gpa = std.heap.page_allocator;
    var runner: Runner = undefined;
    try runner.open(io, path, query.sql());
    try runner.checkSettings();
    var digest: Digest = .{};
    var rows: u64 = 0;
    if (query.highestKey()) |highest| {
        const keys = try gpa.alloc(i64, query.repeatCount());
        defer gpa.free(keys);
        harness.fillKeys(keys, highest);
        for (keys) |key| {
            try runner.bind(key);
            rows += try runner.run(&digest);
        }
    } else rows = try runner.run(&digest);
    try runner.close();
    return .{ .rows = rows, .digest = digest.state };
}

/// Measures one query. `Runner` is the one from `azito.zig` or `sqlite.zig`.
fn measure(comptime Runner: type, io: Io, query: Query, path: [:0]const u8) !Result {
    // Touch all the memory of the measuring side before starting, so that it is not counted as memory of the engine.
    const gpa = std.heap.page_allocator;
    const times = try gpa.alloc(u64, query.repeatCount());
    defer gpa.free(times);
    @memset(times, 1);
    const keys = try gpa.alloc(i64, if (query.highestKey() != null) times.len else 0);
    defer gpa.free(keys);
    if (query.highestKey()) |highest| harness.fillKeys(keys, highest);

    var digest: Digest = .{};
    const start_bytes = try harness.resetPeakMemory(io);
    var runner: Runner = undefined;
    try runner.open(io, path, query.sql());
    try runner.checkSettings();
    if (query.highestKey() != null) {
        // The end of one repeat is the start of the next, so that the clock is read less often.
        var start = harness.now(io);
        for (times, keys) |*time, key| {
            try runner.bind(key);
            _ = try runner.run(&digest);
            const end = harness.now(io);
            time.* = end - start;
            start = end;
        }
    } else for (times) |*time| {
        const start = harness.now(io);
        _ = try runner.run(&digest);
        time.* = harness.now(io) - start;
    }
    try runner.close();
    const peak_bytes = try harness.peakMemory(io);
    return .init(times, times.len * query.rowsPerRepeat(), digest, start_bytes, peak_bytes);
}

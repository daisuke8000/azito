//! Measures the read speed of azito and SQLite, and writes it to `RESULTS.md`.
//!
//! Runs itself again as a child process for every pair of scene and engine, so that their memory use does not mix.

const std = @import("std");
const builtin = @import("builtin");
const azito = @import("azito");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const machine = @import("machine.zig");
const measurement = @import("measurement.zig");
const report = @import("report.zig");
const sqlite = @import("sqlite.zig");
const conditions = measurement.conditions;
const Digest = measurement.Digest;
const Engine = measurement.Engine;
const Result = measurement.Result;
const Scene = measurement.Scene;

/// `zig build` runs this in the root of the repository.
const results_path = "bench/RESULTS.md";
const parent_path = ".zig-cache/tmp";

/// Makes the file to read, measures every scene and writes the results.
/// `library` is the path of the libsqlite3 that was linked.
pub fn run(gpa: Allocator, io: Io, source: measurement.LibrarySource, library: []const u8) !void {
    // The child processes run the same program in the same environment, so they load the same library.
    try sqlite.checkLibrary(io, library);

    var random: [12]u8 = undefined;
    io.random(&random);
    const name: []const u8 = "azito-bench-" ++ std.fmt.bytesToHex(random, .lower);
    var parent = try Io.Dir.cwd().createDirPathOpen(io, parent_path, .{});
    defer parent.close(io);
    try parent.createDir(io, name, .default_dir);
    defer parent.deleteTree(io, name) catch |err| std.log.warn("cannot delete {s}/{s}: {t}", .{ parent_path, name, err });
    const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}/read.db", .{ parent_path, name }, 0);
    defer gpa.free(path);

    std.log.info("making a file with {d} rows", .{conditions.row_count});
    try sqlite.createFile(path);
    {
        // Keep leftover writes from running during the measurements.
        const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.sync(io);
    }

    var results: report.Results = undefined;
    for (std.enums.values(Scene)) |scene| {
        var pair: std.enums.EnumArray(Engine, Result) = undefined;
        for (std.enums.values(Engine)) |engine| {
            std.log.info("measuring {t} with {t}", .{ scene, engine });
            try readIntoPageCache(io, path);
            pair.set(engine, try runChild(gpa, io, engine, scene, path));
        }
        try checkSame(scene, pair.get(.azito), pair.get(.sqlite));
        results.set(scene, pair);
    }

    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try writeReport(gpa, io, path, source, results, &text.writer);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = results_path, .data = text.written() });
    std.log.info("wrote {s}", .{results_path});
}

/// Checks that both read the same rows in the same order and got the same values.
fn checkSame(scene: Scene, a: Result, b: Result) !void {
    const expected = conditions.repeatCount(scene) * conditions.rowsPerRepeat(scene);
    if (a.rows == expected and b.rows == expected and a.digest == b.digest) return;
    std.log.err("{t}: azito read {d} rows ({x}), SQLite read {d} rows ({x}), expected {d} rows", .{ scene, a.rows, a.digest, b.rows, b.digest, expected });
    return error.DifferentRows;
}

/// Reads the whole file to bring it into the cache of the OS.
fn readIntoPageCache(io: Io, path: []const u8) !void {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const len = try file.readPositionalAll(io, &buffer, offset);
        if (len == 0) return;
        offset += len;
    }
}

fn runChild(gpa: Allocator, io: Io, engine: Engine, scene: Scene, path: []const u8) !Result {
    const program = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(program);
    var child = try std.process.spawn(io, .{
        .argv = &.{ program, child_command, @tagName(engine), @tagName(scene), path },
        .stdin = .ignore,
        .stdout = .pipe,
    });
    defer child.kill(io);
    var reader = child.stdout.?.readerStreaming(io, &.{});
    const output = try reader.interface.allocRemaining(gpa, .limited(64 * 1024));
    defer gpa.free(output);
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) {
        std.log.err("measuring {t} with {t} failed: {any}", .{ scene, engine, term });
        return error.ChildFailed;
    }
    const parsed = try std.json.parseFromSlice(Result, gpa, output, .{});
    defer parsed.deinit();
    return parsed.value;
}

fn writeReport(gpa: Allocator, io: Io, path: []const u8, source: measurement.LibrarySource, results: report.Results, out: *Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cpu: Io.Writer.Allocating = .init(arena);
    try machine.writeCpu(try machine.readProc(arena, io, "/proc/cpuinfo"), &cpu.writer);
    const real_path = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    const mountinfo = try machine.readProc(arena, io, "/proc/self/mountinfo");
    const system = std.posix.uname();
    try report.write(out, .{
        .os = std.mem.sliceTo(&system.sysname, 0),
        .kernel = machine.kernelVersion(std.mem.sliceTo(&system.release, 0)),
        .arch = @tagName(builtin.cpu.arch),
        .cpu = cpu.written(),
        .cpu_count = try std.Thread.getCpuCount(),
        .memory_bytes = try machine.sizeField(try machine.readProc(arena, io, "/proc/meminfo"), "MemTotal"),
        .memory_page_size = std.heap.pageSize(),
        .filesystem = machine.filesystemType(mountinfo, real_path) orelse return error.UnknownFilesystem,
        .file_bytes = (try Io.Dir.cwd().statFile(io, path, .{})).size,
        .sqlite_version = sqlite.version(),
        .sqlite_source = source,
        .azito_version = azito.version,
        .optimize = @tagName(builtin.mode),
    }, results);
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
    var prng: std.Random.DefaultPrng = .init(1);
    for (rowids) |*rowid| rowid.* = prng.random().intRangeAtMost(i64, 1, conditions.row_count);

    var digest: Digest = .{};
    var rows: u64 = 0;
    const start_bytes = try resetPeakMemory(io);
    {
        var reader: Reader = undefined;
        try reader.open(io, path);
        try reader.checkSettings();
        switch (scene) {
            .scan => for (times) |*time| {
                const start = now(io);
                rows += try reader.scan(&digest);
                time.* = now(io) - start;
            },
            .lookup => {
                try reader.beginLookups();
                // The end of one repeat is the start of the next, so that the clock is read less often.
                var start = now(io);
                for (times, rowids) |*time, rowid| {
                    try reader.lookup(rowid, &digest);
                    const end = now(io);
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
        const start = now(io);
        try reader.open(io, path);
        try reader.readFirst(&digest);
        time.* = now(io) - start;
        try reader.close();
        rows += 1;
    };
    const peak_bytes = try readMemory(io, "VmHWM");

    var total: u64 = 0;
    for (times) |time| total += time;
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    return .{
        .rows = rows,
        .digest = digest.state,
        .total_ns = total,
        .p50_ns = measurement.percentile(times, 50),
        .p99_ns = measurement.percentile(times, 99),
        .start_bytes = start_bytes,
        .peak_bytes = peak_bytes,
    };
}

fn now(io: Io) u64 {
    return @intCast(Io.Clock.awake.now(io).nanoseconds);
}

/// Resets the peak memory to the current amount, and returns the current amount.
/// Without the reset, the peak would include memory that the process used at startup and has already given back.
fn resetPeakMemory(io: Io) !u64 {
    const file = try Io.Dir.cwd().openFile(io, "/proc/self/clear_refs", .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, "5");
    return readMemory(io, "VmRSS");
}

fn readMemory(io: Io, name: []const u8) !u64 {
    var buffer: [16 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    return machine.sizeField(try machine.readProc(fixed.allocator(), io, "/proc/self/status"), name);
}

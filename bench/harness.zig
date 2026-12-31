//! What the benchmarks share: the file to read, the child processes, and the clock and memory of a process.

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

/// `zig build` runs this in the root of the repository.
const results_path = "bench/RESULTS.md";
const parent_path = ".zig-cache/tmp";

/// A new file to measure, in a folder of its own.
pub const TestFile = struct {
    parent: Io.Dir,
    folder: [folder_len]u8,
    path: [:0]const u8,

    const prefix = "azito-bench-";
    const random_len = 12;
    const folder_len = prefix.len + 2 * random_len;

    /// Makes the file with SQLite. Call `delete` when done with it.
    pub fn create(gpa: Allocator, io: Io) !TestFile {
        var random: [random_len]u8 = undefined;
        io.random(&random);
        const folder = prefix.* ++ std.fmt.bytesToHex(random, .lower);
        var parent = try Io.Dir.cwd().createDirPathOpen(io, parent_path, .{});
        errdefer parent.close(io);
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}/read.db", .{ parent_path, folder }, 0);
        errdefer gpa.free(path);
        try parent.createDir(io, &folder, .default_dir);
        const self: TestFile = .{ .parent = parent, .folder = folder, .path = path };
        errdefer self.deleteFolder(io);

        std.log.info("making a file with {d} rows", .{conditions.row_count});
        try sqlite.createFile(path);
        // Keep leftover writes from running during the measurements.
        const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.sync(io);
        return self;
    }

    pub fn delete(self: TestFile, gpa: Allocator, io: Io) void {
        self.deleteFolder(io);
        gpa.free(self.path);
        self.parent.close(io);
    }

    fn deleteFolder(self: TestFile, io: Io) void {
        self.parent.deleteTree(io, &self.folder) catch |err| std.log.warn("cannot delete {s}/{s}: {t}", .{ parent_path, self.folder, err });
    }

    /// Reads the whole file to bring it into the cache of the OS.
    pub fn readIntoPageCache(self: TestFile, io: Io) !void {
        const file = try Io.Dir.cwd().openFile(io, self.path, .{});
        defer file.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const len = try file.readPositionalAll(io, &buffer, offset);
            if (len == 0) return;
            offset += len;
        }
    }

    /// Describes the machine, the file and both engines. The result is owned by `arena`.
    pub fn environment(self: TestFile, arena: Allocator, io: Io, source: measurement.LibrarySource) !report.Environment {
        var cpu: Io.Writer.Allocating = .init(arena);
        try machine.writeCpu(try machine.readProc(arena, io, "/proc/cpuinfo"), &cpu.writer);
        const real_path = try Io.Dir.cwd().realPathFileAlloc(io, self.path, arena);
        const mountinfo = try machine.readProc(arena, io, "/proc/self/mountinfo");
        const system = std.posix.uname();
        return .{
            .os = try arena.dupe(u8, std.mem.sliceTo(&system.sysname, 0)),
            .kernel = try arena.dupe(u8, machine.kernelVersion(std.mem.sliceTo(&system.release, 0))),
            .arch = @tagName(builtin.cpu.arch),
            .cpu = cpu.written(),
            .cpu_count = try std.Thread.getCpuCount(),
            .memory_bytes = try machine.sizeField(try machine.readProc(arena, io, "/proc/meminfo"), "MemTotal"),
            .memory_page_size = std.heap.pageSize(),
            .filesystem = machine.filesystemType(mountinfo, real_path) orelse return error.UnknownFilesystem,
            .file_bytes = (try Io.Dir.cwd().statFile(io, self.path, .{})).size,
            .sqlite_version = sqlite.version(),
            .sqlite_source = source,
            .azito_version = azito.version,
            .optimize = @tagName(builtin.mode),
        };
    }
};

/// Runs `program` with `arguments`, and returns the `T` that it writes to its standard output as JSON.
/// `T` must not contain pointers.
pub fn runChild(comptime T: type, gpa: Allocator, io: Io, program: []const u8, arguments: []const []const u8) !T {
    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{program}, arguments });
    defer gpa.free(argv);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
    });
    defer child.kill(io);
    var reader = child.stdout.?.readerStreaming(io, &.{});
    const output = try reader.interface.allocRemaining(gpa, .limited(64 * 1024));
    defer gpa.free(output);
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) {
        std.log.err("the child process failed: {any}", .{term});
        return error.ChildFailed;
    }
    const parsed = try std.json.parseFromSlice(T, gpa, output, .{});
    defer parsed.deinit();
    return parsed.value;
}

/// Puts `text` in the place of `part` in the results file. The other parts stay as they are.
pub fn writeResults(gpa: Allocator, io: Io, part: report.Part, text: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const old = cwd.readFileAlloc(io, results_path, gpa, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try gpa.dupe(u8, ""),
        else => |e| return e,
    };
    defer gpa.free(old);
    var all: Io.Writer.Allocating = .init(gpa);
    defer all.deinit();
    try report.replacePart(&all.writer, old, part, text);
    try cwd.writeFile(io, .{ .sub_path = results_path, .data = all.written() });
    std.log.info("wrote {s}", .{results_path});
}

/// Random rowids of the test file. They are the same on every call.
pub fn fillRowids(rowids: []i64) void {
    var prng: std.Random.DefaultPrng = .init(1);
    for (rowids) |*rowid| rowid.* = prng.random().intRangeAtMost(i64, 1, conditions.row_count);
}

/// The nanoseconds of a clock that only goes forward.
pub fn now(io: Io) u64 {
    return @intCast(Io.Clock.awake.now(io).nanoseconds);
}

/// Resets the peak memory to the current amount, and returns the current amount.
/// Without the reset, the peak would include memory that the process used at startup and has already given back.
pub fn resetPeakMemory(io: Io) !u64 {
    const file = try Io.Dir.cwd().openFile(io, "/proc/self/clear_refs", .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, "5");
    return readMemory(io, "VmRSS");
}

/// The highest memory use of this process since `resetPeakMemory`.
pub fn peakMemory(io: Io) !u64 {
    return readMemory(io, "VmHWM");
}

fn readMemory(io: Io, name: []const u8) !u64 {
    var buffer: [16 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    return machine.sizeField(try machine.readProc(fixed.allocator(), io, "/proc/self/status"), name);
}

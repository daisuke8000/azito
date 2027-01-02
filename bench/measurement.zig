//! The form of the measurements and the calculations on them. Uses neither libsqlite3 nor azito.

const std = @import("std");
const testing = std.testing;

pub const Engine = enum { azito, sqlite };

pub const Scene = enum {
    /// Read the table from start to end. One repeat reads every row once.
    scan,
    /// Look up one row by a random rowid.
    lookup,
    /// Open the file and read the first row.
    open,
};

/// How the measured libsqlite3 was chosen.
pub const LibrarySource = enum {
    /// Found in the system folders.
    system,
    /// Given by the user with `-Dlibsqlite3`.
    given,
};

/// The tables of the file to measure. The SQL benchmark has both, and the read benchmark only `t`.
pub const tables = struct {
    /// It has one column for each kind of value. It has no index, because that could change how the statements on it are answered.
    pub const t = "t(id INTEGER PRIMARY KEY, n INTEGER, r REAL, s TEXT, b BLOB)";
    /// `a`, `b`, and `c` each have every number from 1 to `conditions.indexed_row_count` once, in an order of their own.
    pub const u = "u(id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER, s TEXT)";
    /// The only index.
    pub const u_index = "u(a)";
};

/// Which of `tables` a file has.
pub const TableSet = enum { only_t, t_and_u };

/// The conditions that are the same everywhere in the benchmark.
pub const conditions = struct {
    pub const row_count = 1_000_000;
    /// The rows of the table with an index. Fewer, so that the slowest join does not take most of the time.
    pub const indexed_row_count = 100_000;
    /// Enough repeats that p99 is not simply the slowest one.
    pub const scan_count = 100;
    pub const lookup_count = 100_000;
    pub const open_count = 10_000;
    pub const page_size = 4096;
    /// A negative `cache_size` in SQLite is a size in KiB.
    pub const cache_kib = 2000;
    /// The same size, counted the way azito does.
    pub const cache_pages = cache_kib * 1024 / page_size;

    pub fn repeatCount(scene: Scene) usize {
        return switch (scene) {
            .scan => scan_count,
            .lookup => lookup_count,
            .open => open_count,
        };
    }

    /// How many rows one repeat reads.
    pub fn rowsPerRepeat(scene: Scene) u64 {
        return switch (scene) {
            .scan => row_count,
            .lookup, .open => 1,
        };
    }
};

/// The result of measuring one scene. The child process that measured it passes it to the parent as JSON.
pub const Result = struct {
    /// The total number of rows read.
    rows: u64,
    /// A number made from every value read. Reading the same data gives the same number.
    digest: u64,
    /// The total of the measured times.
    total_ns: u64,
    p50_ns: u64,
    p99_ns: u64,
    /// The memory of the process before the reader is opened.
    start_bytes: u64,
    /// The highest memory use of the process until the measuring ends.
    peak_bytes: u64,

    /// `times` has the time of each repeat. This sorts it.
    pub fn init(times: []u64, rows: u64, digest: Digest, start_bytes: u64, peak_bytes: u64) Result {
        var total: u64 = 0;
        for (times) |time| total += time;
        std.mem.sort(u64, times, {}, std.sort.asc(u64));
        return .{
            .rows = rows,
            .digest = digest.state,
            .total_ns = total,
            .p50_ns = percentile(times, 50),
            .p99_ns = percentile(times, 99),
            .start_bytes = start_bytes,
            .peak_bytes = peak_bytes,
        };
    }

    /// Rows per second. Where one repeat reads one row, this is also repeats per second.
    pub fn rowsPerSecond(self: Result) f64 {
        return @as(f64, @floatFromInt(self.rows)) * std.time.ns_per_s / @as(f64, @floatFromInt(self.total_ns));
    }
};

/// The `percent`th percentile of `sorted`, which is in ascending order. Returns one of the measured values, without interpolating.
pub fn percentile(sorted: []const u64, percent: u64) u64 {
    std.debug.assert(sorted.len > 0 and percent > 0 and percent <= 100);
    const rank = (sorted.len * percent + 99) / 100; // Rounded up. Counts from 1.
    return sorted[rank - 1];
}

/// Combines the values read, and their order, into one number. It uses every value, so no reader can skip the work of reading.
/// Both engines go through the same calculation, so it adds the same time to both.
pub const Digest = struct {
    state: u64 = 0,

    const Kind = enum(u64) { null = 1, integer, real, text, blob };

    pub fn addNull(self: *Digest) void {
        self.mix(.null, 0);
    }

    pub fn addInteger(self: *Digest, value: i64) void {
        self.mix(.integer, @bitCast(value));
    }

    pub fn addReal(self: *Digest, value: f64) void {
        self.mix(.real, @bitCast(value));
    }

    pub fn addText(self: *Digest, bytes: []const u8) void {
        self.mix(.text, std.hash.Wyhash.hash(0, bytes));
    }

    pub fn addBlob(self: *Digest, bytes: []const u8) void {
        self.mix(.blob, std.hash.Wyhash.hash(0, bytes));
    }

    inline fn mix(self: *Digest, kind: Kind, value: u64) void {
        const mixed = (self.state ^ value) *% 0x9e37_79b9_7f4a_7c15 +% @backingInt(kind);
        self.state = std.math.rotl(u64, mixed, 29);
    }
};

test "bench: percentiles are measured values" {
    var hundred: [100]u64 = undefined;
    for (&hundred, 1..) |*value, i| value.* = i;
    try testing.expectEqual(50, percentile(&hundred, 50));
    try testing.expectEqual(99, percentile(&hundred, 99));
    try testing.expectEqual(100, percentile(&hundred, 100));
    try testing.expectEqual(2, percentile(&.{ 1, 2, 9 }, 50));
    try testing.expectEqual(9, percentile(&.{ 1, 2, 9 }, 99));
    for ([_]u64{ 1, 50, 99, 100 }) |percent| try testing.expectEqual(7, percentile(&.{7}, percent));
}

test "bench: the digest sees the kind, the value and the order" {
    var seen: [8]Digest = @splat(.{});
    seen[0].addNull();
    seen[1].addInteger(1);
    seen[2].addReal(@bitCast(@as(u64, 1)));
    seen[3].addText("a");
    seen[4].addBlob("a");
    seen[5].addText("b");
    seen[6].addInteger(1);
    seen[6].addInteger(2);
    seen[7].addInteger(2);
    seen[7].addInteger(1);
    for (seen, 0..) |a, i| {
        for (seen[i + 1 ..]) |b| try testing.expect(a.state != b.state);
    }
}

test "bench: the rate counts rows and not repeats" {
    const result: Result = .{
        .rows = 3_000,
        .digest = 0,
        .total_ns = 2 * std.time.ns_per_s,
        .p50_ns = 0,
        .p99_ns = 0,
        .start_bytes = 0,
        .peak_bytes = 0,
    };
    try testing.expectEqual(1_500, result.rowsPerSecond());
}

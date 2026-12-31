//! Turns the measurements into Markdown for people to read.

const std = @import("std");
const Io = std.Io;
const measurement = @import("measurement.zig");
const queries = @import("queries.zig");
const conditions = measurement.conditions;
const Engine = measurement.Engine;
const Query = queries.Query;
const Result = measurement.Result;
const Scene = measurement.Scene;
const testing = std.testing;

/// The conditions of the measurement that are not known until it runs.
pub const Environment = struct {
    os: []const u8,
    kernel: []const u8,
    arch: []const u8,
    cpu: []const u8,
    cpu_count: usize,
    memory_bytes: u64,
    /// A memory page of the OS. The memory of a process grows in steps of this size.
    memory_page_size: usize,
    filesystem: []const u8,
    file_bytes: u64,
    sqlite_version: []const u8,
    sqlite_source: measurement.LibrarySource,
    azito_version: []const u8,
    /// The optimization mode that azito and the benchmark were built with.
    optimize: []const u8,
};

pub const Results = std.enums.EnumArray(Scene, std.enums.EnumArray(Engine, Result));

/// The parts of the results file, in the order in which they are in it. Each benchmark writes one.
pub const Part = enum {
    read,
    sql,

    /// The first line of the part. No other line of the file is the same.
    fn heading(self: Part) []const u8 {
        return switch (self) {
            .read => "# Read benchmark\n",
            .sql => "# SQL benchmark\n",
        };
    }
};

/// Writes `file`, the text of a results file, with `text` in the place of `part`. `text` starts with the heading of `part`.
pub fn replacePart(out: *Io.Writer, file: []const u8, part: Part, text: []const u8) Io.Writer.Error!void {
    std.debug.assert(std.mem.startsWith(u8, text, part.heading()));
    const sql_start = findLine(file, Part.sql.heading()) orelse file.len;
    const read_part = if (part == .read) text else file[0..sql_start];
    const sql_part = if (part == .sql) text else file[sql_start..];
    const before = std.mem.trimEnd(u8, read_part, "\n");
    if (before.len > 0) try out.print("{s}\n", .{before});
    if (before.len > 0 and sql_part.len > 0) try out.writeByte('\n');
    try out.writeAll(sql_part);
}

/// Where `line`, which ends with a line break, starts in `text`.
fn findLine(text: []const u8, line: []const u8) ?usize {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, text, start, line)) |found| : (start = found + 1) {
        if (found == 0 or text[found - 1] == '\n') return found;
    }
    return null;
}

/// Writes the part of the read benchmark.
pub fn write(out: *Io.Writer, environment: Environment, results: Results) Io.Writer.Error!void {
    try out.writeAll(comptime Part.read.heading() ++
        \\
        \\Written by `zig build bench -- read`. Run it again instead of editing this part.
        \\
        \\These numbers are a starting point, not a contest. azito does not use its SQL here: it walks the table through its own cursor, while SQLite also runs a prepared statement. The two do not do the same amount of work, so the table does not say which one is faster at the same job.
        \\
        \\## Results
        \\
        \\
    );
    for (std.enums.values(Scene)) |scene| {
        try out.print("### {s}\n\n", .{sceneTitle(scene)});
        try writeSceneNote(out, scene);
        try out.writeAll("\n");
        try writeTable(out, rateTitle(scene), results.get(scene));
        try out.writeAll("\n");
    }
    try writeConditions(out, environment);
    try out.writeAll("\n## How it is measured\n\n" ++ file_note ++ read_notes ++ process_notes);
}

/// Writes the part of the SQL benchmark.
pub fn writeSql(out: *Io.Writer, environment: Environment, results: queries.Results) Io.Writer.Error!void {
    try out.writeAll(comptime Part.sql.heading() ++
        \\
        \\Written by `zig build bench -- sql`. Run it again instead of editing this part.
        \\
        \\Both engines run the same statements on the same file, so these numbers show where azito is slower or faster at the same job. They are for choosing what to make faster next.
        \\
        \\## Results
        \\
        \\
    );
    for (std.enums.values(Query)) |query| {
        try out.print("### {s}\n\n```sql\n{s}\n```\n\n", .{ queryTitle(query), query.sql() });
        try writeGrouped(out, query.repeatCount());
        switch (query) {
            .all, .filter, .aggregate, .group => {
                try out.writeAll(" runs over ");
                try writeGrouped(out, query.rowsPerRepeat());
                try out.writeAll(" rows. p50 and p99 are the time of one whole run.\n");
            },
            .lookup => try out.writeAll(" runs, with the same rowids in the same order for both. p50 and p99 are the time of one run, which includes setting the value of `?1` and reading the clock once.\n"),
        }
        try out.writeAll("\n");
        try writeTable(out, switch (query) {
            .all, .filter, .aggregate, .group => "Table rows per second",
            .lookup => "Lookups per second",
        }, results.get(query));
        try out.writeAll("\n");
    }
    try writeConditions(out, environment);
    try out.writeAll("\n## How it is measured\n\n" ++ file_note ++ sql_notes ++ process_notes);
}

fn queryTitle(query: Query) []const u8 {
    return switch (query) {
        .all => "Read every row",
        .filter => "Read the rows that a condition keeps",
        .aggregate => "Make one row from all rows",
        .group => "Make one row from each group",
        .lookup => "Look up one row by its rowid",
    };
}

fn writeTable(out: *Io.Writer, rate_title: []const u8, pair: std.enums.EnumArray(Engine, Result)) Io.Writer.Error!void {
    try out.print(
        \\| | {s} | p50 | p99 | Peak memory | Peak memory above start |
        \\|---|---:|---:|---:|---:|---:|
        \\
    , .{rate_title});
    for (std.enums.values(Engine)) |engine| {
        const result = pair.get(engine);
        try out.print("| {s} | ", .{engineTitle(engine)});
        try writeGrouped(out, @round(result.rowsPerSecond()));
        for ([_]u64{ result.p50_ns, result.p99_ns }) |ns| {
            try out.writeAll(" | ");
            try writeDuration(out, ns);
        }
        for ([_]u64{ result.peak_bytes, result.peak_bytes -| result.start_bytes }) |bytes| {
            try out.writeAll(" | ");
            try writeSize(out, bytes);
        }
        try out.writeAll(" |\n");
    }
}

fn sceneTitle(scene: Scene) []const u8 {
    return switch (scene) {
        .scan => "Read the whole table",
        .lookup => "Look up one row by a random rowid",
        .open => "Open the file and read the first row",
    };
}

fn rateTitle(scene: Scene) []const u8 {
    return switch (scene) {
        .scan => "Rows per second",
        .lookup => "Lookups per second",
        .open => "Opens per second",
    };
}

fn engineTitle(engine: Engine) []const u8 {
    return switch (engine) {
        .azito => "azito",
        .sqlite => "SQLite",
    };
}

fn writeSceneNote(out: *Io.Writer, scene: Scene) Io.Writer.Error!void {
    try writeGrouped(out, conditions.repeatCount(scene));
    switch (scene) {
        .scan => {
            try out.writeAll(" passes over ");
            try writeGrouped(out, conditions.row_count);
            try out.writeAll(" rows in rowid order. p50 and p99 are the time of one whole pass. Each pass takes the shared lock and gives it back.\n");
        },
        .lookup => try out.writeAll(" lookups, with the same rowids in the same order for both. p50 and p99 are the time of one lookup. One shared lock is held over all of them: one cursor in azito, one transaction in SQLite. Each time includes reading the clock once.\n"),
        .open => try out.writeAll(" opens, each with a new connection. p50 and p99 are the time from opening to having used the first row. For SQLite this includes preparing the statement. Closing is not measured.\n"),
    }
}

/// What the parts have in common, at the start of the list.
const file_note =
    \\* Both read the same file, made by SQLite before the first measurement. The table is `t(id INTEGER PRIMARY KEY, n INTEGER, r REAL, s TEXT, b BLOB)`, with 8 to 40 bytes in `s` and 16 bytes in `b`.
    \\
;

/// What is true only for the read benchmark.
const read_notes =
    \\* Both read every column of every row and mix the values into a checksum with the same code. The benchmark fails if the checksums or the row counts differ.
    \\* The SQLite settings above and the page size are read back from the connection before measuring, and the benchmark fails if one of them is different. They are the defaults of SQLite, so no time goes into setting them.
    \\* Statements are prepared once and reused, except when opening the file is what is measured.
    \\
;

/// What is true only for the SQL benchmark.
const sql_notes =
    \\* Both read every value of every row of the answer and mix them into a checksum with the same code. Before anything is measured, both answer every statement once, and the benchmark fails if the checksums or the row counts differ. It also fails if the checksums differ after measuring.
    \\* The SQLite settings above and the page size are read back from the connection before measuring, and the benchmark fails if one of them is different. They are the defaults of SQLite.
    \\* Each statement is a scene of its own. It is prepared once, before measuring, and run again for every repeat. Each run takes the shared lock and gives it back, in both. There is no transaction around the lookups.
    \\* For the `GROUP BY`, SQLite sorts the rows, and puts what does not fit in its cache in a temporary file, which Peak memory does not show. azito keeps only the groups, in memory.
    \\
;

/// What the parts have in common, at the end of the list.
const process_notes =
    \\* Each engine runs each scene in a process of its own, so their memory does not mix. Peak memory is the largest resident size of that process (`VmHWM`), including the program itself and the pages of shared libraries it touched. The start is the resident size just before the engine opens the file.
    \\* Peak memory above start is not only what the engine allocates. It also includes the pages of library code that are touched for the first time after the file is opened.
    \\* In the lookup scene, Peak memory includes about 1.6 MB of arrays that belong to the benchmark itself: the rowids to look up and the measured times. They are filled before the start, so they are not in Peak memory above start.
    \\* Each engine runs each scene only once, azito first and then SQLite. The numbers do not show how much they change from run to run, or whether the order matters.
    \\* The file is in the page cache of the system before each process starts, so the numbers do not include reading from the disk.
    \\* The rate is the number of rows divided by the sum of the measured times.
    \\
;

fn writeConditions(out: *Io.Writer, environment: Environment) Io.Writer.Error!void {
    try out.print(
        \\## Conditions
        \\
        \\| | |
        \\|---|---|
        \\| Machine | {s}, {d} CPUs ({s}),
    , .{ environment.arch, environment.cpu_count, environment.cpu });
    try out.writeAll(" ");
    try writeSize(out, environment.memory_bytes);
    try out.print(" of memory |\n| System | {s} {s}, memory pages of ", .{ environment.os, environment.kernel });
    try writeSize(out, environment.memory_page_size);
    try out.print(" |\n| Filesystem | {s} |\n| File size | ", .{environment.filesystem});
    try writeSize(out, environment.file_bytes);
    try out.writeAll(" (");
    try writeGrouped(out, environment.file_bytes);
    try out.writeAll(" bytes), ");
    try writeGrouped(out, conditions.row_count);
    try out.print(
        \\ rows |
        \\| Page size | {d} bytes |
        \\| Page cache | azito: {d} pages ({d} KiB). SQLite: `cache_size` = -{d} ({d} KiB, which also covers what it keeps next to each page) |
        \\| azito | {s}, built with `{s}`, `std.heap.smp_allocator` |
        \\| SQLite | {s}, {s} |
        \\| SQLite settings | `journal_mode` = delete, `locking_mode` = normal (file locks on), `mmap_size` = 0, opened read-only without the mutex for threads |
        \\
    , .{
        conditions.page_size,
        conditions.cache_pages,
        conditions.cache_kib,
        conditions.cache_kib,
        conditions.cache_kib,
        environment.azito_version,
        environment.optimize,
        environment.sqlite_version,
        // The results are published, so do not include the path of a library that the user gave.
        switch (environment.sqlite_source) {
            .system => "the shared library found in the system folders",
            .given => "a shared library given with `-Dlibsqlite3`",
        },
    });
}

/// Writes a comma between every three digits.
fn writeGrouped(out: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const integer: u64 = switch (@typeInfo(@TypeOf(value))) {
        .float => @intFromFloat(value),
        else => value,
    };
    var buffer: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{integer}) catch unreachable; // A 64-bit number has at most 20 digits.
    for (digits, 0..) |digit, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.writeByte(',');
        try out.writeByte(digit);
    }
}

fn writeDuration(out: *Io.Writer, ns: u64) Io.Writer.Error!void {
    const value: f64 = @floatFromInt(ns);
    if (ns < std.time.ns_per_us) return out.print("{d} ns", .{ns});
    if (ns < std.time.ns_per_ms) return out.print("{d:.2} µs", .{value / std.time.ns_per_us});
    return out.print("{d:.2} ms", .{value / std.time.ns_per_ms});
}

fn writeSize(out: *Io.Writer, bytes: u64) Io.Writer.Error!void {
    const value: f64 = @floatFromInt(bytes);
    if (bytes < 1024 * 1024) return out.print("{d} KiB", .{bytes / 1024});
    if (bytes < 1024 * 1024 * 1024) return out.print("{d:.1} MiB", .{value / (1024 * 1024)});
    return out.print("{d:.1} GiB", .{value / (1024 * 1024 * 1024)});
}

fn expectWritten(expected: []const u8, function: anytype, value: u64) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try function(&out.writer, value);
    try testing.expectEqualStrings(expected, out.written());
}

fn writeGroupedInteger(out: *Io.Writer, value: u64) Io.Writer.Error!void {
    return writeGrouped(out, value);
}

test "bench: numbers are written with units" {
    try expectWritten("0", writeGroupedInteger, 0);
    try expectWritten("999", writeGroupedInteger, 999);
    try expectWritten("1,000", writeGroupedInteger, 1000);
    try expectWritten("12,345,678", writeGroupedInteger, 12_345_678);
    try expectWritten("18,446,744,073,709,551,615", writeGroupedInteger, std.math.maxInt(u64));
    try expectWritten("999 ns", writeDuration, 999);
    try expectWritten("1.50 µs", writeDuration, 1500);
    try expectWritten("2.25 ms", writeDuration, 2_250_000);
    try expectWritten("1500.00 ms", writeDuration, 1_500_000_000);
    try expectWritten("16 KiB", writeSize, 16 * 1024);
    try expectWritten("1.5 MiB", writeSize, 1536 * 1024);
    try expectWritten("4.0 GiB", writeSize, 4 << 30);
}

const test_environment: Environment = .{
    .os = "Linux",
    .kernel = "6.1.0",
    .arch = "aarch64",
    .cpu = "Some CPU",
    .cpu_count = 2,
    .memory_bytes = 4 << 30,
    .memory_page_size = 16 * 1024,
    .filesystem = "testfs",
    .file_bytes = 2 << 20,
    .sqlite_version = "3.0.1",
    .sqlite_source = .system,
    .azito_version = "0.0.0",
    .optimize = "fast",
};

test "bench: the SQL report has every statement with the time and memory of both engines" {
    var results: queries.Results = undefined;
    for (std.enums.values(Query), 1..) |query, i| {
        var pair: queries.Pair = undefined;
        for (std.enums.values(Engine), 1..) |engine, j| pair.set(engine, .{
            .rows = 1000 * i * j,
            .digest = 0,
            .total_ns = std.time.ns_per_s,
            .p50_ns = 100 * i + j,
            .p99_ns = 200 * i + j,
            .start_bytes = 1 << 20,
            .peak_bytes = (1 << 20) + (j << 15),
        });
        results.set(query, pair);
    }
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSql(&out.writer, test_environment, results);
    var rest: []const u8 = out.written();
    // In this order, so that each table is known to belong to its statement.
    for ([_][]const u8{
        "# SQL benchmark\n",
        "```sql\nSELECT * FROM t\n```\n\n100 runs over 1,000,000 rows.",
        "| | Table rows per second | p50 | p99 | Peak memory | Peak memory above start |\n",
        "| azito | 1,000 | 101 ns | 201 ns | 1.0 MiB | 32 KiB |\n| SQLite | 2,000 | 102 ns | 202 ns | 1.1 MiB | 64 KiB |\n",
        "```sql\nSELECT * FROM t WHERE r < 0.1\n```\n",
        "| azito | 2,000 | 201 ns | 401 ns | 1.0 MiB | 32 KiB |\n| SQLite | 4,000 | 202 ns | 402 ns | 1.1 MiB | 64 KiB |\n",
        "```sql\nSELECT count(*), sum(n), min(r), max(r) FROM t\n```\n",
        "| azito | 3,000 | 301 ns | 601 ns | 1.0 MiB | 32 KiB |\n| SQLite | 6,000 | 302 ns | 602 ns | 1.1 MiB | 64 KiB |\n",
        " GROUP BY n % 100 ORDER BY n % 100\n```\n",
        "| azito | 4,000 | 401 ns | 801 ns | 1.0 MiB | 32 KiB |\n| SQLite | 8,000 | 402 ns | 802 ns | 1.1 MiB | 64 KiB |\n",
        "```sql\nSELECT * FROM t WHERE id = ?1\n```\n\n100,000 runs",
        "| | Lookups per second | p50 |",
        "| azito | 5,000 | 501 ns | 1.00 µs | 1.0 MiB | 32 KiB |\n| SQLite | 10,000 | 502 ns | 1.00 µs | 1.1 MiB | 64 KiB |\n",
        "## Conditions\n",
        "| System | Linux 6.1.0, memory pages of 16 KiB |\n",
        "## How it is measured\n",
    }) |expected| {
        errdefer std.debug.print("missing: {s}\n", .{expected});
        const start = std.mem.indexOf(u8, rest, expected) orelse return error.MissingText;
        rest = rest[start + expected.len ..];
    }
}

test "bench: writing one part of the results keeps the other" {
    const old_read = "# Read benchmark\n\nSee `# SQL benchmark`, # SQL benchmark\nold\n";
    const old_sql = "# SQL benchmark\n\nold\n";
    const new_read = "# Read benchmark\n\nnew\n";
    const new_sql = "# SQL benchmark\n\nnew\n";
    for ([_]struct { []const u8, Part, []const u8, []const u8 }{
        .{ "", .read, new_read, new_read },
        .{ "", .sql, new_sql, new_sql },
        .{ old_read, .read, new_read, new_read },
        .{ old_sql, .sql, new_sql, new_sql },
        .{ old_read, .sql, new_sql, old_read ++ "\n" ++ new_sql },
        .{ old_sql, .read, new_read, new_read ++ "\n" ++ old_sql },
        .{ old_read ++ "\n" ++ old_sql, .read, new_read, new_read ++ "\n" ++ old_sql },
        .{ old_read ++ "\n" ++ old_sql, .sql, new_sql, old_read ++ "\n" ++ new_sql },
    }) |case| {
        const file, const part, const text, const expected = case;
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try replacePart(&out.writer, file, part, text);
        try testing.expectEqualStrings(expected, out.written());
    }
}

test "bench: the report has every scene, both engines and the conditions" {
    const environment: Environment = .{
        .os = "Linux",
        .kernel = "6.1.0",
        .arch = "aarch64",
        .cpu = "Some CPU",
        .cpu_count = 2,
        .memory_bytes = 4 << 30,
        .memory_page_size = 16 * 1024,
        .filesystem = "testfs",
        .file_bytes = 2 << 20,
        .sqlite_version = "3.0.1",
        .sqlite_source = .system,
        .azito_version = "0.0.0",
        .optimize = "fast",
    };
    var results: Results = undefined;
    for (std.enums.values(Scene), 1..) |scene, i| {
        var pair: std.enums.EnumArray(Engine, Result) = undefined;
        for (std.enums.values(Engine), 1..) |engine, j| pair.set(engine, .{
            .rows = 1000 * i * j,
            .digest = 0,
            .total_ns = std.time.ns_per_s,
            .p50_ns = 100 * i + j,
            .p99_ns = 200 * i + j,
            .start_bytes = 1 << 20,
            .peak_bytes = (1 << 20) + (j << 15),
        });
        results.set(scene, pair);
    }
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, environment, results);
    for ([_][]const u8{
        "a starting point, not a contest",
        "| azito | 1,000 | 101 ns | 201 ns | 1.0 MiB | 32 KiB |\n| SQLite | 2,000 | 102 ns | 202 ns | 1.1 MiB | 64 KiB |\n",
        "| azito | 2,000 | 201 ns | 401 ns |",
        "| SQLite | 6,000 | 302 ns | 602 ns |",
        "| Machine | aarch64, 2 CPUs (Some CPU), 4.0 GiB of memory |\n",
        "| System | Linux 6.1.0, memory pages of 16 KiB |\n",
        "| Filesystem | testfs |\n",
        "| File size | 2.0 MiB (2,097,152 bytes), 1,000,000 rows |\n",
        "| Page size | 4096 bytes |\n",
        "azito: 500 pages (2000 KiB). SQLite: `cache_size` = -2000 (2000 KiB,",
    }) |expected| {
        errdefer std.debug.print("missing: {s}\n", .{expected});
        try testing.expect(std.mem.indexOf(u8, out.written(), expected) != null);
    }
}

test "bench: the report names a library from the system only when it is one" {
    for ([_]measurement.LibrarySource{ .system, .given }, [_][]const u8{
        "| SQLite | 3.0.1, the shared library found in the system folders |\n",
        "| SQLite | 3.0.1, a shared library given with `-Dlibsqlite3` |\n",
    }) |source, expected| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeConditions(&out.writer, .{
            .os = "",
            .kernel = "",
            .arch = "",
            .cpu = "",
            .cpu_count = 1,
            .memory_bytes = 0,
            .memory_page_size = 0,
            .filesystem = "",
            .file_bytes = 0,
            .sqlite_version = "3.0.1",
            .sqlite_source = source,
            .azito_version = "",
            .optimize = "",
        });
        try testing.expect(std.mem.indexOf(u8, out.written(), expected) != null);
        try testing.expectEqual(source == .system, std.mem.indexOf(u8, out.written(), "system folders") != null);
    }
}

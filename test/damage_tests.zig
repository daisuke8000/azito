//! Tests with damaged fixtures and with injected failures. In both cases azito must not crash, must end within a fixed number of steps, and must leave nothing borrowed.
//!
//! The damage depends only on the name of the fixture and the round number, so it is always the same.
//! The number of damaged copies per fixture is small by default. Raise it with, for example, `zig build test-crash -Ddamage-rounds=1000`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const cli = @import("cli");
const options = @import("options");
const fixtures_tests = @import("oracle/fixtures_tests.zig");
const workspace = @import("oracle/workspace.zig");
const Workspace = workspace.Workspace;
const FaultStorage = azito.FaultStorage;
const Storage = azito.Storage;

const min_page_size = 512;
/// The maximum depth of a tree, plus one overflow page. With a small cache, reading the same page again shows up in the number of reads.
const cache_pages = azito.cursor.max_depth + 1;

/// What to try on a file.
const Work = enum {
    /// Open the file, and read every row of each readable table from the front and from the back.
    read,
    check,
    /// Open the file, and run statements on each readable table.
    query,
};

/// The most steps that one action may take. It depends on the file size, not on how the file is damaged.
/// An action is opening, walking from one end to the other, seeking a rowid, or checking.
const Limits = struct {
    /// Reads from `Storage`.
    reads: u64,
    /// Rows moved over.
    rows: u64,

    fn init(work: Work, file_size: usize) Limits {
        // There are never more pages than this, even if a damaged header changes the page size.
        const pages = std.math.divCeil(u64, file_size, min_page_size) catch unreachable;
        const rounded_size = pages * min_page_size;
        return .{
            .reads = switch (work) {
                // A walk visits no more leaves than there are pages, and borrows at most 20 pages for each.
                // All overflowing payloads together are no larger than the file, and each is longer than 90 bytes, so the remaining 10 are enough for them.
                .read => 30 * pages + 1,
                // Every page is read at most twice, and the pointer map once for each page number found.
                // A 2-byte cell pointer gives at most two page numbers, so all of this together is no more than the number of bytes in the file.
                .check => rounded_size + 1,
                // A statement reads the header, and maybe the list of tables again. Then it walks to the end once, and reads the
                // overflow pages of a row once for the conditions or the ORDER BY, and once more for the columns. With a GROUP BY, that is
                // once each for its terms, the functions, and the columns.
                .query => 40 * pages + 2,
            },
            // Each row uses 2 bytes for its cell pointer, and a walk visits no more leaves than there are pages.
            .rows = rounded_size,
        };
    }
};

/// The steps of one run.
const Steps = struct {
    limits: Limits,
    /// If set, reads start to fail once an action goes over its limit of reads.
    guard: ?*FaultStorage = null,
    /// How many rows were read.
    rows: u64 = 0,
    /// How many problems the check found.
    problems: usize = 0,
    /// How many times azito answered that something is corrupt or unsupported.
    refusals: u64 = 0,

    /// Starts counting reads again for the next action.
    fn begin(self: *Steps) void {
        if (self.guard) |guard| guard.fault.n = guard.count + self.limits.reads + 1;
    }
};

/// Injected failures and failures of the test itself. Errors that say the file is damaged are not in here.
const WorkError = error{ InputOutput, OutOfMemory, TooManyRows, UnexpectedError, WrongProblem };

fn perform(work: Work, gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    return switch (work) {
        .read => readTables(gpa, file, steps),
        .check => checkFile(gpa, file, steps),
        .query => queryTables(gpa, file, steps),
    };
}

/// Counts an error that a damaged file is allowed to give, and returns any other as it is.
fn refuse(steps: *Steps, err: anyerror) WorkError!void {
    switch (err) {
        error.NotADatabase, error.Corrupt, error.Unsupported, error.NoSuchTable => steps.refusals += 1,
        error.InputOutput => return error.InputOutput,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.debug.print("unexpected error: {t}\n", .{err});
            return error.UnexpectedError;
        },
    }
}

fn readTables(gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    steps.begin();
    const db = azito.Database.open(gpa, file, .{ .cache_pages = cache_pages }) catch |err| return refuse(steps, err);
    defer db.close();
    for (db.entries() catch |err| return refuse(steps, err)) |entry| {
        if (entry.object != .table) continue;
        const table = db.table(entry.name) catch |err| {
            try refuse(steps, err);
            continue;
        };
        var cursor = table.cursor() catch |err| return refuse(steps, err);
        defer cursor.deinit();
        try walk(gpa, &cursor, .forward, steps);
        if (table.definition.without_rowid) continue;
        try walk(gpa, &cursor, .backward, steps);
        for ([_]i64{ std.math.minInt(i64), 0, 7, 300, std.math.maxInt(i64) }) |rowid| {
            steps.begin();
            _ = cursor.seek(rowid) catch |err| try refuse(steps, err);
        }
    }
}

/// Walks from one end to the other. Skips rows that cannot be read, and ends when the cursor cannot move.
fn walk(gpa: Allocator, cursor: *azito.database.Cursor, direction: enum { forward, backward }, steps: *Steps) WorkError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var rows: u64 = 0;
    steps.begin();
    while (true) : (rows += 1) {
        const moved = switch (direction) {
            .forward => if (rows == 0) cursor.first() else cursor.next(),
            .backward => if (rows == 0) cursor.last() else cursor.previous(),
        };
        if (!(moved catch |err| return refuse(steps, err))) return;
        if (rows == steps.limits.rows) return error.TooManyRows;
        const values = cursor.readRow() catch |err| {
            try refuse(steps, err);
            continue;
        };
        steps.rows += 1;
        _ = arena.reset(.{ .retain_with_limit = 64 * 1024 }); // Usable even if it could not keep the memory.
        for (values) |value| switch (value) {
            .text => |text| _ = try text.toUtf8(arena.allocator()),
            .real => |real| _ = try azito.real_text.format(arena.allocator(), real),
            .null, .integer, .blob => {},
        };
    }
}

fn queryTables(gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    steps.begin();
    const db = azito.Database.open(gpa, file, .{ .cache_pages = cache_pages }) catch |err| return refuse(steps, err);
    defer db.close();
    for (db.entries() catch |err| return refuse(steps, err)) |entry| {
        if (entry.object != .table) continue;
        const table = db.table(entry.name) catch |err| {
            try refuse(steps, err);
            continue;
        };
        // To reach the last column, the content before it has to be passed.
        const columns = table.columns();
        for ([_][]const u8{
            "SELECT * FROM \"{t}\"",
            "SELECT 1 FROM \"{t}\"",
            "SELECT \"{a}\" || 'x', length(\"{z}\") FROM \"{t}\" WHERE \"{z}\" IS NOT NULL AND \"{a}\" <> 7",
            "SELECT \"{z}\" FROM \"{t}\" ORDER BY length(\"{z}\"), \"{a}\" DESC LIMIT 5",
            "SELECT DISTINCT \"{z}\", \"{a}\" FROM \"{t}\"",
            "SELECT \"{a}\", max(\"{z}\"), count(DISTINCT \"{a}\"), sum(\"{z}\") FROM \"{t}\"",
            // Only a few groups, because a test tries every single allocation.
            "SELECT \"{a}\", max(\"{z}\"), count(*) FROM \"{t}\" GROUP BY typeof(\"{z}\") HAVING count(*) > 0 ORDER BY \"{a}\"",
            "SELECT \"{z}\", count(\"{a}\") FROM \"{t}\" GROUP BY rowid LIMIT 3",
            "SELECT \"{z}\", max(rowid) FROM \"{t}\"",
            "SELECT \"{z}\" FROM \"{t}\" WHERE rowid IN (1, 7, 40) OR rowid > 300",
            "SELECT rowid FROM \"{t}\" WHERE rowid BETWEEN 2 AND 300 ORDER BY rowid DESC",
        }) |form| {
            if (table.definition.without_rowid and std.mem.find(u8, form, "rowid") != null) continue;
            var sql: []const u8 = try gpa.dupe(u8, form);
            defer gpa.free(sql);
            for ([_][]const u8{ "{t}", "{a}", "{z}" }, [_][]const u8{ entry.name, columns[0].name, columns[columns.len - 1].name }) |mark, name| {
                const replaced = try std.mem.replaceOwned(u8, gpa, sql, mark, name);
                gpa.free(sql);
                sql = replaced;
            }
            steps.begin();
            // Damaged names can be anything, so any refusal of the text is fine.
            var rows = db.query(sql) catch |err| switch (err) {
                error.OutOfMemory, error.InputOutput => |e| return e,
                else => {
                    // Text in UTF-16 is refused in a sound file too.
                    const encoding = if (db.contents) |contents| contents.header.text_encoding orelse .utf8 else .utf8;
                    if (encoding == .utf8) steps.refusals += 1;
                    continue;
                },
            };
            defer rows.deinit();
            try countRows(&rows, steps);
        }
        if (!table.definition.without_rowid) try runPrepared(gpa, db, entry.name, steps);
    }
}

/// Runs one statement on `table`, which has rowids, with several values.
fn runPrepared(gpa: Allocator, db: *azito.Database, table: []const u8, steps: *Steps) WorkError!void {
    const sql = try std.fmt.allocPrint(gpa, "SELECT *, :low FROM \"{s}\" WHERE rowid >= :low LIMIT ?", .{table});
    defer gpa.free(sql);
    steps.begin();
    // The text of the statement was refused above too, if it cannot be read.
    const statement = db.prepare(sql) catch |err| switch (err) {
        error.OutOfMemory, error.InputOutput => |e| return e,
        else => return,
    };
    defer statement.deinit();
    for ([_]i64{ 1, 40, 300 }) |low| {
        statement.bindName(":low", .{ .integer = low }) catch |err| return refuse(steps, err);
        statement.bind(2, .{ .integer = 50 }) catch |err| return refuse(steps, err);
        steps.begin();
        var rows = statement.query() catch |err| {
            try refuse(steps, err);
            continue;
        };
        defer rows.deinit();
        try countRows(&rows, steps);
    }
}

fn countRows(rows: *azito.query.Rows, steps: *Steps) WorkError!void {
    var count: u64 = 0;
    while (rows.next() catch |err| last: {
        try refuse(steps, err);
        break :last null;
    }) |_| : (count += 1) {
        if (count == steps.limits.rows) return error.TooManyRows;
        steps.rows += 1;
    }
}

fn checkFile(gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    steps.begin();
    var report: azito.read_start.Report = .{};
    const problems = azito.check.check(gpa, file, &report) catch |err| return refuse(steps, err);
    defer gpa.free(problems);
    const max_page = steps.limits.rows / min_page_size;
    for (problems) |problem| if (problem.page == 0 or problem.page > max_page) return error.WrongProblem;
    steps.problems = problems.len;
}

/// A file held in memory.
const Sample = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: azito.MemStorage,
    raw: Storage,
    size: usize,

    fn init(self: *Sample, bytes: []const u8) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.raw = try self.mem.open();
        errdefer self.raw.close();
        try self.raw.writeAt(bytes, 0);
        self.size = bytes.len;
    }

    fn deinit(self: *Sample) void {
        self.raw.close();
        self.mem.deinit();
    }

    const Usage = struct {
        steps: Steps,
        reads: u64,
        allocations: usize,
        /// The total length of the allocations, including those already freed.
        allocated_bytes: usize,
    };

    /// Runs without injected failures. A read over the limit fails with `error.InputOutput`.
    fn measure(self: *Sample, work: Work) !Usage {
        // `Steps.begin` moves this to just past the limit.
        var fault: FaultStorage = .init(testing.allocator, .{ .n = 1, .options = .{ .op = .read, .mode = .persistent } });
        var steps: Steps = .{ .limits = .init(work, self.size), .guard = &fault };
        const file = try fault.wrap(try self.mem.open());
        defer file.close();
        var counting: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
        try perform(work, counting.allocator(), file, &steps);
        try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
        return .{ .steps = steps, .reads = fault.count, .allocations = counting.alloc_index, .allocated_bytes = counting.allocated_bytes };
    }

    /// Makes only the `n`th read fail, counting from 1.
    fn expectReadFailure(self: *Sample, work: Work, n: u64) !void {
        errdefer std.debug.print("{t}: read {d} fails\n", .{ work, n });
        var steps: Steps = .{ .limits = .init(work, self.size) };
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try self.mem.open());
        defer file.close();
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        try testing.expectError(error.InputOutput, perform(work, counting.allocator(), file, &steps));
        try testing.expectEqual(1, fault.injected);
        try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
    }

    /// Makes allocations fail from number `index` on, counting from 0. Returns true if that gives `error.OutOfMemory`.
    /// `ArenaAllocator.reset` can go on unchanged when it fails to merge the memory it keeps. In that case, checks that the result is the same as `expected` and returns false.
    fn failAllocation(self: *Sample, work: Work, index: usize, expected: Steps) !bool {
        errdefer std.debug.print("{t}: allocation {d} fails\n", .{ work, index });
        var steps: Steps = .{ .limits = .init(work, self.size) };
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        const result = perform(work, failing.allocator(), self.raw, &steps);
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (result) |_| {
            try testing.expectEqual(expected.rows, steps.rows);
            try testing.expectEqual(expected.refusals, steps.refusals);
            try testing.expectEqual(expected.problems, steps.problems);
            return false;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            return true;
        }
    }
};

/// Damages `bytes` one to four times, and returns the part that is left.
fn damage(random: std.Random, bytes: []u8) []u8 {
    const page_size: usize = switch (std.mem.readInt(u16, bytes[16..18], .big)) {
        1 => 65536,
        else => |size| size,
    };
    const page_count: u32 = @intCast(bytes.len / page_size);
    var len = bytes.len;
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        const page = bytes[random.uintLessThan(usize, page_count) * page_size ..][0..page_size];
        // On the first page, this hits either the file header or the header of the tree page.
        const start: usize = if (page.ptr == bytes.ptr and random.boolean()) 100 else 0;
        switch (random.enumValue(enum { byte, bit, head, reference, share, copy, fill, cut })) {
            .byte => bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8),
            .bit => bytes[random.uintLessThan(usize, bytes.len)] ^= @as(u8, 1) << random.int(u3),
            // The page type, the counts and the cell pointers.
            .head => page[start + random.uintLessThan(usize, 24)] = if (random.boolean()) random.uintAtMost(u8, 13) else random.int(u8),
            // Page numbers, at the places of a right child, the next overflow page or a freelist entry.
            .reference => {
                const number = switch (random.uintLessThan(u8, 8)) {
                    0 => 0,
                    1 => random.int(u32),
                    else => random.intRangeAtMost(u32, 1, page_count + 1),
                };
                std.mem.writeInt(u32, page[start + random.uintLessThan(usize, 6) * 4 ..][0..4], number, .big);
            },
            .share => shareCells(random, page, if (page.ptr == bytes.ptr) 100 else 0),
            // Two pages now point to the same children or the same content.
            .copy => {
                const source = bytes[random.uintLessThan(usize, page_count) * page_size ..][0..page_size];
                if (source.ptr != page.ptr) @memcpy(page, source);
            },
            .fill => {
                const from = random.uintLessThan(usize, page_size);
                @memset(page[from..][0..random.uintAtMost(usize, page_size - from)], if (random.boolean()) 0 else 0xff);
            },
            .cut => if (random.uintLessThan(u8, 4) == 0) {
                len = random.uintAtMost(usize, bytes.len);
            },
        }
    }
    return bytes[0..len];
}

/// If this is a tree page, points every cell pointer to one of its cells, so that the same child or the same long payload is used many times.
fn shareCells(random: std.Random, page: []u8, start: usize) void {
    const pointers_offset = start + @as(usize, switch (page[start]) {
        2, 5 => 12,
        10, 13 => 8,
        else => return,
    });
    const cell_count = std.mem.readInt(u16, page[start + 3 ..][0..2], .big);
    if (cell_count == 0 or cell_count > (page.len - pointers_offset) / 2) return;
    const pointers = page[pointers_offset..][0 .. @as(usize, cell_count) * 2];
    const chosen = pointers[random.uintLessThan(usize, cell_count) * 2 ..][0..2].*;
    for (0..cell_count) |i| pointers[i * 2 ..][0..2].* = chosen;
}

/// A copy of `sound`, the contents of the fixture `name`, with the damage of round `round`. Seeds `prng` for that round.
fn damagedCopy(arena: Allocator, sound: []const u8, prng: *std.Random.DefaultPrng, name: []const u8, round: usize) ![]u8 {
    prng.* = .init(std.hash.Wyhash.hash(round, name));
    return damage(prng.random(), try arena.dupe(u8, sound));
}

test "damage: broken fixtures end within the limits, and a failure on the way is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var round_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer round_arena.deinit();
    var rows: u64 = 0;
    var refusals: u64 = 0;
    var broken: usize = 0;
    for (try fixtures_tests.listFixtures(arena_state.allocator())) |fixture| {
        const sound = try fixture.read(arena_state.allocator(), "db");
        for (0..options.damage_rounds) |round| {
            errdefer std.debug.print("{s}.db, round {d}\n", .{ fixture.name, round });
            _ = round_arena.reset(.retain_capacity);
            var prng: std.Random.DefaultPrng = undefined;
            const bytes = try damagedCopy(round_arena.allocator(), sound, &prng, fixture.name, round);
            var sample: Sample = undefined;
            try sample.init(bytes);
            defer sample.deinit();
            for (std.enums.values(Work)) |work| {
                errdefer std.debug.print("{t}\n", .{work});
                const usage = try sample.measure(work);
                rows += usage.steps.rows;
                refusals += usage.steps.refusals;
                broken += @intFromBool(usage.steps.problems > 0);
                if (usage.reads > 0) try sample.expectReadFailure(work, prng.random().intRangeAtMost(u64, 1, usage.reads));
                if (usage.allocations > 0) {
                    _ = try sample.failAllocation(work, prng.random().uintLessThan(usize, usage.allocations), usage.steps);
                }
            }
        }
    }
    // Do not pass by damaging nothing or reading nothing.
    try testing.expect(rows > 0);
    try testing.expect(refusals > 0);
    try testing.expect(broken > options.damage_rounds);
}

test "damage: every single failure of a read or an allocation on a sound fixture is reported without a leak" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (try fixtures_tests.listFixtures(arena_state.allocator())) |fixture| {
        errdefer std.debug.print("{s}.db\n", .{fixture.name});
        var sample: Sample = undefined;
        try sample.init(try fixture.read(arena_state.allocator(), "db"));
        defer sample.deinit();
        for (std.enums.values(Work)) |work| {
            const usage = try sample.measure(work);
            try testing.expectEqual(0, usage.steps.refusals);
            try testing.expectEqual(0, usage.steps.problems);
            for (0..usage.reads) |i| try sample.expectReadFailure(work, i + 1);
            for (0..usage.allocations) |index| try testing.expect(try sample.failAllocation(work, index, usage.steps));
        }
    }
}

/// A file whose `sqlite_schema` has leaves full of long rows that share their bytes. Every row ends at the end of its page.
const SharedRows = struct {
    /// The leaves are the pages from 2 on, and the roots come after them.
    leaf_count: u32,
    /// The number of cells in each leaf.
    cell_count: u32,
    /// Whether every cell pointer of every leaf leads to a row with the same root.
    /// If not, each row starts inside the statement of the previous one and has a root of its own.
    same_root: bool,

    const page_size = 4096;
    /// The offset of the first row in a leaf.
    const first_row = 512;
    /// The part of a row that differs between rows. The rest of the statement is a comment.
    const row_start_len = 16 + sql_start.len;
    const sql_start = "CREATE TABLE t(a)--";

    fn pageCount(self: SharedRows) u32 {
        return 1 + self.leaf_count + if (self.same_root) 1 else self.leaf_count * self.cell_count;
    }

    fn build(self: SharedRows, arena: Allocator) ![]u8 {
        const bytes = try arena.alloc(u8, self.pageCount() * page_size);
        @memset(bytes, 0);
        @memcpy(bytes[0..24], "SQLite format 3\x00\x10\x00\x01\x01\x00\x40\x20\x20");
        std.mem.writeInt(u32, bytes[28..32], self.pageCount(), .big);
        bytes[47] = 4; // The schema format.
        bytes[59] = 1; // UTF-8.

        // Page 1 is an interior page with every leaf as a child.
        const top = bytes[0..page_size];
        const content = page_size - 5 * (self.leaf_count - 1);
        writeTreeHead(top[100..], 5, self.leaf_count - 1, content);
        std.mem.writeInt(u32, top[108..112], self.leaf_count + 1, .big);
        for (0..self.leaf_count - 1) |i| {
            const offset = content + 5 * i;
            std.mem.writeInt(u16, top[112 + 2 * i ..][0..2], @intCast(offset), .big);
            std.mem.writeInt(u32, top[offset..][0..4], @intCast(2 + i), .big);
            top[offset + 4] = @intCast(1 + i);
        }

        for (0..self.leaf_count) |i| {
            const leaf = bytes[(1 + i) * page_size ..][0..page_size];
            writeTreeHead(leaf, 13, self.cell_count, first_row);
            @memset(leaf[first_row..], ' ');
            for (0..self.cell_count) |j| {
                const nth = if (self.same_root) 0 else i * self.cell_count + j;
                const offset = first_row + if (self.same_root) 0 else j * row_start_len;
                std.mem.writeInt(u16, leaf[8 + 2 * j ..][0..2], @intCast(offset), .big);
                const rowid = if (self.same_root) 1 + i else 1 + nth;
                writeRowStart(leaf[offset..], @intCast(rowid), @intCast(2 + self.leaf_count + nth));
            }
        }
        // The roots are empty tables.
        for (1 + self.leaf_count..self.pageCount()) |i| writeTreeHead(bytes[i * page_size ..], 13, 0, page_size);
        return bytes;
    }

    fn writeTreeHead(bytes: []u8, kind: u8, cell_count: u32, content: u32) void {
        bytes[0] = kind;
        std.mem.writeInt(u16, bytes[3..5], @intCast(cell_count), .big);
        std.mem.writeInt(u16, bytes[5..7], @intCast(content), .big);
    }

    /// Writes the start of a table row that fills `cell`.
    fn writeRowStart(cell: []u8, rowid: u7, root: u7) void {
        const payload_len = cell.len - 3;
        const sql_len = cell.len - 16;
        cell[0..16].* = varint(payload_len) ++ [_]u8{ rowid, 7, 13 + 2 * 5, 0, 0, 1 } ++ varint(13 + 2 * sql_len) ++ "table".* ++ [_]u8{root};
        @memcpy(cell[16..][0..sql_start.len], sql_start);
    }

    /// Always 2 bytes, so that the start of every row has the same length.
    fn varint(value: usize) [2]u8 {
        return .{ @intCast(0x80 | value >> 7), @intCast(value & 0x7f) };
    }
};

test "damage: check parses statements in steps that fit the file size, even if rows share their bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]SharedRows{
        .{ .leaf_count = 1, .cell_count = 250, .same_root = true },
        .{ .leaf_count = 40, .cell_count = 250, .same_root = true },
        .{ .leaf_count = 1, .cell_count = 100, .same_root = false },
    }) |shape| {
        errdefer std.debug.print("{any}\n", .{shape});
        const bytes = try shape.build(arena);
        var sample: Sample = undefined;
        try sample.init(bytes);
        defer sample.deinit();

        var expected: std.ArrayList(azito.check.Problem) = .empty;
        for (0..shape.leaf_count) |i| {
            const page: u32 = @intCast(2 + i);
            try expected.append(arena, .{ .kind = .block_overlap, .page = page });
            if (shape.same_root) try expected.append(arena, .{ .kind = .rowid_order, .page = page });
        }
        if (shape.same_root) try expected.append(arena, .{ .kind = .used_twice, .page = shape.leaf_count + 2 });
        var report: azito.read_start.Report = .{};
        const problems = try azito.check.check(testing.allocator, sample.raw, &report);
        defer testing.allocator.free(problems);
        try testing.expectEqualSlices(azito.check.Problem, expected.items, problems);

        // A statement is copied before it is parsed, so the bytes allocated are never fewer than the bytes parsed.
        // The rest is for the pages and for the lists of cells and problems.
        const usage = try sample.measure(.check);
        errdefer std.debug.print("{d} bytes allocated for a file of {d} bytes\n", .{ usage.allocated_bytes, bytes.len });
        try testing.expect(usage.allocated_bytes <= 4 * bytes.len);
    }
}

test "damage: the commands end with an exit code on broken fixtures" {
    try workspace.run(testing.allocator, testing.io, runCommands, .{});
}

fn runCommands(space: Workspace) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var round_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer round_arena.deinit();
    var seen: [3]usize = @splat(0);
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        const sound = try fixture.read(arena, "db");
        const tables = try tableNames(arena, sound);
        for (0..options.damage_rounds) |round| {
            errdefer std.debug.print("{s}.db, round {d}\n", .{ fixture.name, round });
            _ = round_arena.reset(.retain_capacity);
            var prng: std.Random.DefaultPrng = undefined;
            const bytes = try damagedCopy(round_arena.allocator(), sound, &prng, fixture.name, round);
            try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = bytes });
            seen[try runCommand(space, &.{ "tables", "broken.db" })] += 1;
            seen[try runCommand(space, &.{ "check", "broken.db" })] += 1;
            const table = tables[prng.random().uintLessThan(usize, tables.len)];
            for ([_][]const []const u8{ &.{ "dump", "broken.db", table }, &.{ "dump", "--canonical", "broken.db", table } }) |args| {
                seen[try runCommand(space, args)] += 1;
            }
        }
    }
    for (seen) |count| try testing.expect(count > 0);
}

/// Runs the command and returns its exit code. It explains itself only if it could not finish.
fn runCommand(space: Workspace, args: []const []const u8) !u8 {
    errdefer std.debug.print("azito {s}\n", .{args[0]});
    var out: Io.Writer.Discarding = .init(&.{});
    var log_buffer: [1024]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);
    const code = try cli.run(.{ .gpa = testing.allocator, .io = space.io, .dir = space.dir, .out = &out.writer, .log = &log }, args);
    try testing.expect(code <= cli.exit_failure);
    try testing.expect(code != cli.exit_problems or std.mem.eql(u8, args[0], "check"));
    try testing.expectEqual(code == cli.exit_failure, log.buffered().len > 0);
    return code;
}

fn tableNames(arena: Allocator, bytes: []const u8) ![]const []const u8 {
    var sample: Sample = undefined;
    try sample.init(bytes);
    defer sample.deinit();
    const db: *azito.Database = try .open(testing.allocator, sample.raw, .{});
    defer db.close();
    var names: std.ArrayList([]const u8) = .empty;
    for (try db.entries()) |entry| if (entry.object == .table) try names.append(arena, try arena.dupe(u8, entry.name));
    return names.items;
}

const Split = enum { complete, refused };

/// Splits `source` to its end or to the first unreadable part. Every step must move forward and stay inside `source`.
fn splitTokens(arena: Allocator, source: []const u8) !Split {
    errdefer std.debug.print("source: {X}\n", .{source});
    // Copy to the exact length, so that no readable bytes are left after the end.
    var tokenizer: azito.sql_token.Tokenizer = .{ .source = try arena.dupe(u8, source) };
    var end: usize = 0;
    while (tokenizer.next()) |maybe_token| {
        const token = maybe_token orelse {
            try testing.expectEqual(source.len, tokenizer.index);
            return .complete;
        };
        try testing.expect(token.start >= end and token.end > token.start and token.end <= source.len);
        end = token.end;
        const text = source[token.start..token.end];
        for ([_]bool{ false, true }) |negative| {
            if (token.tag == .number) _ = azito.sql_token.readNumber(arena, text, negative) catch |err| switch (err) {
                error.Unreadable, error.HexTooBig => {},
                error.OutOfMemory => |e| return e,
            };
        }
        if (token.tag == .variable) _ = azito.sql_token.variableNumber(text) catch |err| switch (err) {
            error.VariableOutOfRange => {},
        };
    } else |err| switch (err) {
        error.Unreadable => {
            const span = tokenizer.unreadable.?;
            try testing.expect(span.start >= end and span.end > span.start and span.end <= source.len);
            return .refused;
        },
    }
}

test "damage: any bytes split into tokens or are refused at a place inside them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var counts: std.EnumArray(Split, usize) = .initFill(0);
    // Every pair of bytes.
    for (0..0x10000) |pair| {
        _ = arena.reset(.retain_capacity);
        counts.getPtr(try splitTokens(arena.allocator(), &.{ @intCast(pair >> 8), @intCast(pair & 0xff) })).* += 1;
    }
    // Longer ones, mostly of the characters that start or end something.
    const common = "\"'`[]()-->>/**/<=!|$@#:::?0011_xXeE.+a \n\x0b;\xef\xbb\xbf";
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    for (0..100_000) |_| {
        _ = arena.reset(.retain_capacity);
        var buffer: [40]u8 = undefined;
        const source = buffer[0..random.uintAtMost(usize, buffer.len)];
        for (source) |*byte| byte.* = if (random.uintLessThan(u8, 16) == 0) random.int(u8) else common[random.uintLessThan(usize, common.len)];
        counts.getPtr(try splitTokens(arena.allocator(), source)).* += 1;
    }
    for (counts.values) |count| try testing.expect(count > 1000);
}

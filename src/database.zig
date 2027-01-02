//! The API for other programs. Opens a file for reading only, and reads the rows of tables with the
//! same values as `SELECT *` in sqlite3, or the answers to `SELECT` statements with
//! `Database.query` and `Database.prepare`. All of the following holds for each of them.
//!
//! The shared lock is held only during a read. In that time other connections can read the file but
//! not rewrite it. A file in WAL mode can be rewritten even under the shared lock, so the exclusive
//! lock is held instead. In that time other connections can neither open nor read it. The exclusive
//! lock cannot be placed on a file without write permission. Such a file is read under the shared
//! lock, and `Database.mayRaceWithWal` becomes true.
//!
//! Content rewritten between reads is noticed from the header values the next time the lock is
//! taken, and the new content is read. In WAL mode the header values do not always change, so pages
//! are read again every time the lock is taken. If the schema or the page size has changed, the
//! list of tables is read again too. A table chosen before that is refused with
//! `error.SchemaChanged`, so choose it again. A `Statement` finds its table again by itself.
//!
//! Journals are not rolled back, and the WAL is not read. Whether either one still holds content
//! that is needed is checked every time the lock is taken, and such a file is refused with
//! `error.HotJournal` or `error.WalMode`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Budget = @import("evaluate.zig").Budget;
const Column = @import("create_table.zig").Column;
const CombinedRun = @import("compound.zig").Run;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Fixture = @import("database_fixture.zig").Fixture;
const Found = @import("cursor.zig").Found;
const Header = @import("header.zig").Header;
const header_reader = @import("header.zig");
const IndexCursor = @import("index_cursor.zig").IndexCursor;
const max_length = @import("functions.zig").max_length;
const missingValue = @import("default_value.zig").missingValue;
const Pager = @import("pager.zig").Pager;
const PagerError = @import("pager.zig").Error;
const Plan = @import("query.zig").Plan;
const PrepareError = @import("query.zig").PrepareError;
const read_start = @import("read_start.zig");
const readStatement = @import("query.zig").read;
const record = @import("record.zig");
const Rows = @import("query.zig").Rows;
const Scan = @import("scan.zig").Scan;
const schema_reader = @import("schema.zig");
const Select = @import("sql_select.zig").Select;
const PlanRows = @import("query.zig").PlanRows;
const SelectRows = @import("query.zig").SelectRows;
const Subquery = @import("subquery.zig").Subquery;
const SubqueryRun = @import("subquery.zig").Run;
const Storage = @import("storage.zig").Storage;
const TableCursor = @import("cursor.zig").Cursor;
const text = @import("text.zig");
const TextEncoding = @import("header.zig").TextEncoding;
const tree_fixture = @import("tree_fixture.zig");
const testing = std.testing;

/// A database opened for reading only. Must not be used from several threads at once.
///
/// Do not read a file through `OsStorage` while libsqlite3 has it open in the same process. That
/// drops the locks of libsqlite3 and can lose data. See `OsStorage`.
///
/// A row that is older than a column added with `ALTER TABLE` gets the default of that column, with
/// the same value as in sqlite3 3.55. Versions up to 3.54 give different text for some defaults,
/// such as a decimal number in a TEXT column.
pub const Database = struct {
    gpa: Allocator,
    file: Storage,
    cache_pages: usize,
    max_held: usize,
    /// null for a file of size 0.
    contents: ?Contents = null,
    /// Every list that was read. The last one is the current list. There is none if the file had
    /// size 0 when it was opened. Lists and tables that were handed out point into these, so old
    /// ones are kept until `close` too.
    schemas: std.ArrayList(schema_reader.Schema) = .empty,
    /// The number of cursors not yet passed to `deinit`. The lock is held while there is at least
    /// one.
    cursor_count: usize = 0,
    /// What was learned the last time the lock was taken.
    last_report: read_start.Report = .{},

    const Contents = struct {
        /// The header from when `pager` and the current list were read.
        header: Header,
        pager: Pager,
    };

    /// What can be chosen when opening.
    pub const Options = struct {
        /// The maximum number of pages kept in memory. At least 1. A cursor that points to a row
        /// keeps as many pages borrowed as the tree is deep (20 at most), and one more while it
        /// reads a large row. A statement has a cursor for each table that it joins. If there is not
        /// enough room, moving or reading gives `error.CacheFull`. A statement uses an index only if
        /// there is room for its pages too.
        cache_pages: usize = 256,
        /// The most bytes that the values of a running statement take at any one time, before it is refused with
        /// `error.TooBig`: those that are computed for a row, and those that an `ORDER BY`, `DISTINCT`, `GROUP BY`, or
        /// aggregate function keeps. If it keeps some, each value that it reads from the table adds to this. The rows of a joined table that no index finds are kept
        /// too, but only as long as there is room for them, so they are never the reason for `error.TooBig`. The rowids
        /// that it finds with an index do not count. They take less than 64 bytes for each page of the file, or 256 KiB if that is more. For a `WITHOUT ROWID`
        /// table, these are primary keys, which take about four times as much at most.
        max_held: usize = @import("evaluate.zig").max_held,
        /// If given, what was learned while opening is written here, even on failure. Not used
        /// after `open` returns. When opening fails, `mayRaceWithWal` cannot be asked, so this is
        /// where to find out that a race with the WAL may be the reason.
        report: ?*read_start.Report = null,
    };

    /// The errors of opening.
    pub const OpenError = read_start.Error || schema_reader.Error;

    /// The errors of creating a cursor.
    pub const CursorError = OpenError || error{
        /// Another connection changed the schema after the table was chosen. Choose it again with
        /// `table` to read it.
        SchemaChanged,
    };

    /// The errors of choosing a table.
    pub const TableError = OpenError || error{
        /// There is no table with that name. This is also given for the name of a view or an index.
        NoSuchTable,
        /// A virtual table, a table with generated columns, or a table whose statement cannot be
        /// read. The content bytes can be read with lower-level parts such as `cursor`.
        Unsupported,
        /// The root page number of the table cannot belong to a table.
        Corrupt,
    };

    /// The errors of starting a statement.
    pub const QueryError = OpenError || PrepareError;

    /// Opens `file`. A file of size 0 becomes a database without tables. Nothing is written to
    /// `file`. The caller closes `file` after `close`. Locks are taken and released on `file`, so
    /// do not pass it to another `Database` or to `check` until `close`. While another connection
    /// is rewriting the file, returns `error.Busy` without waiting. For a file in WAL mode,
    /// `error.Busy` is returned while anyone holds a lock, including other handles in the same
    /// process.
    pub fn open(gpa: Allocator, file: Storage, options: Options) OpenError!*Database {
        if (options.report) |report| report.* = .{};
        const self = try gpa.create(Database);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .file = file, .cache_pages = options.cache_pages, .max_held = options.max_held };
        errdefer self.schemas.deinit(gpa);
        defer if (options.report) |report| {
            report.* = self.last_report;
        };
        try self.acquire();
        self.release();
        return self;
    }

    /// Takes the lock and catches up with the current content of the file. While there is a cursor,
    /// does nothing: the lock is already held, and the content must not be replaced in the middle
    /// of a read. Call `release` when done. On failure, no lock is left.
    fn acquire(self: *Database) OpenError!void {
        if (self.cursor_count > 0) return;
        // This is kept on failure too. A race during the read may be why the file looked broken.
        const found = try read_start.begin(self.file, &self.last_report);
        errdefer self.release();
        const salvaged = found orelse return self.refresh(null);
        if (!salvaged.page_count_fits) return error.Corrupt;
        try self.refresh(salvaged.header);
    }

    /// Whether the exclusive lock could not be taken although the file was in WAL mode, the last
    /// time reading started. This happens with a file without write permission. If true, what was
    /// read since then may mix old and new pages, and errors such as `error.Corrupt` may come from
    /// that too. It does not change while there is a cursor. It is updated by opening, getting the
    /// list, choosing a table, starting a statement, or creating the first cursor.
    pub fn mayRaceWithWal(self: *const Database) bool {
        return self.last_report.may_race_with_wal;
    }

    /// Releases the lock if no cursor is left. The content that was read is correct even if the
    /// release fails, so that is not an error. A remaining lock is dropped when `file` is closed.
    fn release(self: *Database) void {
        if (self.cursor_count == 0) self.file.unlock(.none) catch {};
    }

    /// If the current header `found` differs from the one at the previous read, discards the old
    /// pages and, if needed, reads the list again. On failure, the header in `contents` stays as it
    /// was, so the next call notices the change again.
    fn refresh(self: *Database, found: ?Header) OpenError!void {
        std.debug.assert(self.cursor_count == 0);
        const header = found orelse {
            const contents = if (self.contents) |*contents| contents else return;
            try self.schemas.append(self.gpa, .{ .arena = .init(self.gpa), .entries = &.{} });
            contents.pager.deinit();
            self.contents = null;
            return;
        };
        if (self.contents) |*contents| {
            const old = contents.header;
            // Outside WAL mode, every rewrite changes `change_counter`.
            if (!header.usesWal() and std.meta.eql(header, old)) return;
            // Anything that changes the list or a root page, such as creating or dropping a table
            // or `VACUUM`, changes `schema_cookie`.
            if (header.schema_cookie == old.schema_cookie and
                header.page_size == old.page_size and
                header.reserved == old.reserved and
                header.text_encoding == old.text_encoding)
            {
                contents.pager.forget(header.page_count);
                contents.header = header;
                return;
            }
            // Make room first, so that together with the new cache `cache_pages` is not exceeded.
            contents.pager.forget(old.page_count);
        }
        try self.schemas.ensureUnusedCapacity(self.gpa, 1);
        var pager: Pager = .init(self.gpa, self.file, header, self.cache_pages);
        errdefer pager.deinit();
        const schema = try schema_reader.read(self.gpa, &pager, header);
        if (self.contents) |*contents| contents.pager.deinit();
        self.contents = .{ .header = header, .pager = pager };
        self.schemas.appendAssumeCapacity(schema);
    }

    /// Frees all memory. Call `deinit` on every cursor and statement first. Lists, tables, and column names
    /// cannot be used from here on either.
    pub fn close(self: *Database) void {
        std.debug.assert(self.cursor_count == 0);
        if (self.contents) |*contents| contents.pager.deinit();
        for (self.schemas.items) |schema| schema.deinit();
        self.schemas.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Returns the list of tables, indexes, views, and triggers, in the order they are stored in
    /// `sqlite_schema`. It gives the kind, the name, the table it belongs to, the root page, and
    /// the statement that created it. `sqlite_schema` itself is not included. The list is as of
    /// this call and does not include later changes; call this again to see them. Lists returned
    /// earlier can also be used until `close`, so memory grows by one list each time the schema
    /// changes. While another connection is rewriting the file, returns `error.Busy` without
    /// waiting.
    pub fn entries(self: *Database) OpenError![]const Entry {
        try self.acquire();
        defer self.release();
        return self.currentEntries();
    }

    fn currentEntries(self: *const Database) []const Entry {
        return if (self.schemas.getLastOrNull()) |schema| schema.entries else &.{};
    }

    /// Chooses a table by name. As in sqlite3, the case of ASCII letters is ignored, but not that
    /// of other characters. `name` is UTF-8. As with `entries`, the list is as of this call.
    pub fn table(self: *Database, name: []const u8) TableError!Table {
        for (try self.entries()) |*entry| {
            if (entry.object == .table and std.ascii.eqlIgnoreCase(entry.name, name)) return self.choose(entry);
        }
        return error.NoSuchTable;
    }

    /// `entry` is a table in the current list.
    fn choose(self: *Database, entry: *const Entry) error{ Unsupported, Corrupt }!Table {
        const definition = switch (entry.object.table) {
            .definition => |*definition| definition,
            .virtual, .unreadable => return error.Unsupported,
        };
        if (definition.hasGenerated()) return error.Unsupported;
        // Page 1 is always the root of `sqlite_schema`. A number that is too large is refused by the
        // cursor.
        if (entry.root_page < 2) return error.Corrupt;
        return .{ .database = self, .entry = entry, .definition = definition, .schema_count = self.schemas.items.len };
    }

    /// Starts the only statement in `sql`, which is a `SELECT` on any number of tables. `query.zig`
    /// tells what is not supported. `sql` is UTF-8 and is not needed after this. Call `Rows.deinit`
    /// when done with the rows. Until then, the lock is held as by a cursor. The list of tables and
    /// their content are as of this call, and if another connection is rewriting the file, this
    /// returns `error.Busy` without waiting. If the text in the file is UTF-16, every statement is
    /// refused with `error.Unsupported`. Every variable is NULL; use `prepare` to give them values.
    pub fn query(self: *Database, sql: []const u8) QueryError!Rows {
        try self.acquire();
        // This does nothing once there is a cursor.
        defer self.release();
        const statement: *Statement = try .init(self, sql);
        errdefer statement.deinit();
        var rows = try statement.start();
        rows.owns_statement = true;
        return rows;
    }

    /// Reads the only statement in `sql`, so that it can run many times with other values for its variables. It
    /// refuses the same statements as `query`. `sql` is UTF-8 and is not needed after this. Call `Statement.deinit`
    /// when done with it. No lock is held until it runs.
    pub fn prepare(self: *Database, sql: []const u8) QueryError!*Statement {
        try self.acquire();
        defer self.release();
        return .init(self, sql);
    }

    /// A file whose encoding is not set yet has no text.
    fn textEncoding(self: *const Database) TextEncoding {
        const contents = self.contents orelse return .utf8;
        return contents.header.text_encoding orelse .utf8;
    }
};

/// A `SELECT` statement that was read once and can run many times. `Database.prepare` makes it.
///
/// A variable is `?`, `?1`, or `:name`. It stands for one value, wherever an expression can be. As in sqlite3, `?1` has
/// the number that is written, from 1 to 32766. A `?` and the first use of a `:name` have the number after the highest
/// one before them. Every use of the same `:name` is the same variable. `@name` and `$name` are not supported.
///
/// A value stays until another one is set, also after the statement ran. A variable without a value is NULL.
pub const Statement = struct {
    database: *Database,
    /// Owns `select`.
    arena: std.heap.ArenaAllocator,
    select: Select,
    /// The value of each variable, in the order of the numbers. The text and blobs are owned by `database.gpa`. All
    /// text is UTF-8. `plan` points to these.
    values: []record.Value,
    /// The one that reads the tables in the written order.
    plan: Plan,
    /// What the current run holds. Set each time it starts.
    budget: Budget,
    /// The length of `Database.schemas` when `plan` was made. If the current length differs, the list has been read
    /// again.
    schema_count: usize,
    /// Whether there is a `Rows` of it that was not passed to `deinit` yet.
    is_running: bool = false,

    /// The errors of setting a value.
    pub const BindError = Allocator.Error || error{
        /// The statement has no variable with that number or name.
        UnknownVariable,
        /// The text or blob is longer than 1,000,000,000 bytes, the default limit of sqlite3.
        TooBig,
        /// There is a `Rows` of the statement. Call `Rows.deinit` first.
        StatementRunning,
    };

    /// The errors of running the statement. The ones of `Database.query` can come up because the tables changed.
    pub const RunError = Database.QueryError || error{
        /// There is a `Rows` of the statement. Call `Rows.deinit` first.
        StatementRunning,
    };

    /// Call it with the lock held.
    fn init(database: *Database, sql: []const u8) Database.QueryError!*Statement {
        if (database.textEncoding() != .utf8) return error.Unsupported;
        const gpa = database.gpa;
        const self = try gpa.create(Statement);
        errdefer gpa.destroy(self);
        self.* = .{
            .database = database,
            .arena = .init(gpa),
            .select = undefined,
            .values = undefined,
            .plan = undefined,
            .budget = undefined,
            .schema_count = database.schemas.items.len,
        };
        errdefer self.arena.deinit();
        self.select = try readStatement(self.arena.allocator(), sql);
        self.values = try gpa.alloc(record.Value, self.select.variables.count);
        errdefer gpa.free(self.values);
        @memset(self.values, .null);
        self.plan = try .init(gpa, &self.select, database.currentEntries(), self.values);
        return self;
    }

    /// Frees all memory. Call `Rows.deinit` first, and this before `Database.close`.
    pub fn deinit(self: *Statement) void {
        std.debug.assert(!self.is_running);
        const gpa = self.database.gpa;
        self.plan.deinit();
        for (self.values) |value| freeValue(gpa, value);
        gpa.free(self.values);
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Sets the value of the variable with this number. The first is 1. `value` is copied. As in sqlite3, NaN
    /// becomes NULL, and a number below the highest one can be set even if no variable has it. If this fails, the variable keeps its value.
    pub fn bind(self: *Statement, number: usize, value: Value) BindError!void {
        if (self.is_running) return error.StatementRunning;
        if (number < 1 or number > self.values.len) return error.UnknownVariable;
        const gpa = self.database.gpa;
        const copy: record.Value = switch (value) {
            .null => .null,
            .integer => |integer| .{ .integer = integer },
            .real => |real| if (std.math.isNan(real)) .null else .{ .real = real },
            .text => |given| text: {
                if (given.bytes.len > max_length) return error.TooBig;
                const bytes = try given.toUtf8(gpa);
                errdefer gpa.free(bytes);
                // It can get longer when it is converted.
                if (bytes.len > max_length) return error.TooBig;
                break :text .{ .text = bytes };
            },
            .blob => |bytes| if (bytes.len > max_length) return error.TooBig else .{ .blob = try gpa.dupe(u8, bytes) },
        };
        const slot = &self.values[number - 1];
        freeValue(gpa, slot.*);
        slot.* = copy;
    }

    /// Sets the value of the variable with this name, which starts with a `:`. Upper and lower case differ. Otherwise
    /// the same as `bind`.
    pub fn bindName(self: *Statement, name: []const u8, value: Value) BindError!void {
        return self.bind(self.select.variables.find(name) orelse return error.UnknownVariable, value);
    }

    /// Runs the statement with the current values. Like `Database.query`, this holds the lock until `Rows.deinit`, and
    /// the tables and their content are as of this call. If the schema has changed since the last time, the names in
    /// the statement are looked up again first, so a `*` gives the new columns. If that fails, the statement can still
    /// run after the schema has changed back. It can run only once at a time.
    pub fn query(self: *Statement) RunError!Rows {
        if (self.is_running) return error.StatementRunning;
        try self.database.acquire();
        // This does nothing once there is a cursor.
        defer self.database.release();
        // There can be more memory than the last time. If the schema has changed, `start` makes another plan anyway.
        if (self.plan.canImprove() and self.schema_count == self.database.schemas.items.len) {
            if (Plan.init(self.database.gpa, &self.select, self.database.currentEntries(), self.values)) |plan| {
                self.plan.deinit();
                self.plan = plan;
            } else |err| switch (err) {
                // The plan that is there still gives the same rows.
                error.OutOfMemory => {},
                else => |e| return e,
            }
        }
        return self.start();
    }

    /// Call it with the lock held, and only if the statement is not running.
    fn start(self: *Statement) Database.QueryError!Rows {
        const database = self.database;
        const gpa = database.gpa;
        if (database.textEncoding() != .utf8) return error.Unsupported;
        if (self.schema_count != database.schemas.items.len) {
            const plan: Plan = try .init(gpa, &self.select, database.currentEntries(), self.values);
            self.plan.deinit();
            self.plan = plan;
            self.schema_count = database.schemas.items.len;
        }
        self.budget = .{ .gpa = gpa, .max = database.max_held };
        const row = try gpa.alloc(Value, self.plan.columns.len);
        errdefer gpa.free(row);
        const all = try self.startAll();
        self.is_running = true;
        return .{ .statement = self, .owns_statement = false, .all = all, .row = row };
    }

    /// What gives the rows of each `SELECT` in a `FROM`, by `Subquery.index`. null for one that is not read, or that the one around it has taken already.
    const InnerRuns = []?*SubqueryRun;

    /// Opens the cursors of the whole statement, which hold the lock. Nothing is read yet.
    fn startAll(self: *Statement) Database.QueryError!PlanRows {
        const gpa = self.database.gpa;
        const inner: []const *Subquery = if (self.plan.subqueries) |all| all.list.items else &.{};
        const runs = try gpa.alloc(?*SubqueryRun, inner.len);
        defer gpa.free(runs);
        @memset(runs, null);
        errdefer for (runs) |run| if (run) |one| one.deinit();
        // Each one comes after those inside of it, so this does not have to call itself.
        for (inner, runs) |one, *run| if (one.plan) |plan| {
            var rows = try self.startPlan(plan, runs, true);
            errdefer rows.deinit();
            run.* = try .create(gpa, one, rows, &self.budget);
        };
        return self.startPlan(&self.plan, runs, false);
    }

    /// `is_inner` tells whether `plan` is that of a `SELECT` in a `FROM`.
    fn startPlan(self: *Statement, plan: *Plan, runs: InnerRuns, is_inner: bool) Database.QueryError!PlanRows {
        const keeps_rows = if (plan.combination) |combination| combination.keepsRows() else false;
        var all: PlanRows = .{ .first = try self.startSelect(plan, runs, keeps_rows, is_inner), .combined = null };
        errdefer all.deinit();
        if (plan.combination) |combination| {
            const run: *CombinedRun = try .create(self.database.gpa, combination, &self.budget, is_inner);
            all.combined = run;
            for (combination.parts) |*part| run.addPart(try self.startSelect(&part.plan, runs, keeps_rows, is_inner));
            run.join(&all.first);
        }
        return all;
    }

    fn startSelect(self: *Statement, plan: *Plan, runs: InnerRuns, is_kept: bool, is_inner: bool) Database.QueryError!SelectRows {
        const preferred = plan.preferred();
        var source: Scan = try .init(self.database.gpa, &preferred.source, preferred.keepsRows() or is_kept);
        errdefer source.deinit();
        for (preferred.source.tables) |*from| {
            const inner = from.subquery orelse {
                source.addOrigin(.{ .cursor = (try self.database.choose(from.entry)).startCursor() });
                continue;
            };
            source.addOrigin(.{ .subquery = runs[inner.index].? });
            runs[inner.index] = null;
        }
        var rows: SelectRows = .init(plan, source, &self.budget, is_kept);
        rows.is_inner = is_inner;
        return rows;
    }

    fn freeValue(gpa: Allocator, value: record.Value) void {
        switch (value) {
            .text, .blob => |bytes| gpa.free(bytes),
            .null, .integer, .real => {},
        }
    }
};

/// A chosen table. It may be copied. Its name and columns can be used until `Database.close`. After
/// another connection changes the schema, no cursor can be created from it, so choose the table
/// again with `Database.table`.
pub const Table = struct {
    database: *Database,
    entry: *const Entry,
    definition: *const Definition,
    /// The length of `Database.schemas` when the table was chosen. If the current length differs,
    /// the list has been read again.
    schema_count: usize,

    /// The name as created, with its original case.
    pub fn name(self: Table) []const u8 {
        return self.entry.name;
    }

    /// The columns in the order of `SELECT *`. The values from `Cursor.readRow` are in this order
    /// too.
    pub fn columns(self: Table) []const Column {
        return self.definition.columns;
    }

    /// Creates a cursor on this table. Call `Cursor.deinit` when done with it. Until then, other
    /// connections cannot rewrite the file, and in WAL mode they cannot read it either. If one is
    /// rewriting the file at the time of this call, returns `error.Busy` without waiting. If there
    /// are no other cursors, changes made since the last read become visible. If the schema of any
    /// table has changed since this table was chosen, returns `error.SchemaChanged`.
    pub fn cursor(self: Table) Database.CursorError!Cursor {
        const database = self.database;
        try database.acquire();
        errdefer database.release();
        if (self.schema_count != database.schemas.items.len) return error.SchemaChanged;
        return self.startCursor();
    }

    /// Call it with the lock held, and only if the list has not been read again since.
    fn startCursor(self: Table) Cursor {
        const database = self.database;
        const contents = &database.contents.?; // The list of a file of size 0 has no tables.
        database.cursor_count += 1;
        const usable_size = contents.header.usableSize();
        const root = self.entry.root_page;
        return .{
            .table = self,
            .arena = .init(database.gpa),
            .tree = if (self.definition.without_rowid)
                .{ .keys = .init(&contents.pager, usable_size, root) }
            else
                .{ .rows = .init(&contents.pager, usable_size, root) },
        };
    }
};

/// Points to one row of a table. A new cursor points to no row.
///
/// Rows are in rowid order in an ordinary table, and in primary key order in a `WITHOUT ROWID`
/// table. On a `WITHOUT ROWID` table, only `first` and `next` can move the cursor. The other moves
/// give `error.Unsupported`.
pub const Cursor = struct {
    table: Table,
    tree: Tree,
    /// Owns the values of the current row.
    arena: std.heap.ArenaAllocator,

    const Tree = union(enum) {
        rows: TableCursor,
        /// A `WITHOUT ROWID` table is stored in a tree of the same form as an index.
        keys: IndexCursor,
    };

    /// The maximum amount of memory kept for the next row, so that the memory of a large row is not
    /// held after it has been read.
    const retained_size = 64 * 1024;

    /// The errors of moving and of reading rows. A broken file gives `error.Corrupt`.
    pub const Error = PagerError || error{
        /// A move that is not possible on a `WITHOUT ROWID` table, or a value missing from the row
        /// whose default is an expression.
        Unsupported,
    };

    /// Returns the borrowed pages and the memory. The last cursor also releases the lock. Call it
    /// before `Database.close`.
    pub fn deinit(self: *Cursor) void {
        switch (self.tree) {
            inline else => |*tree| tree.deinit(),
        }
        self.arena.deinit();
        const database = self.table.database;
        database.cursor_count -= 1;
        database.release();
        self.* = undefined;
    }

    /// Moves to the first row. Returns false if there are no rows.
    pub fn first(self: *Cursor) Error!bool {
        return switch (self.tree) {
            inline else => |*tree| tree.first(),
        };
    }

    /// Moves to the last row. Returns false if there are no rows.
    pub fn last(self: *Cursor) Error!bool {
        return switch (self.tree) {
            .rows => |*tree| tree.last(),
            .keys => error.Unsupported,
        };
    }

    /// Moves to the next row. Past the end, returns false and the cursor points to no row. If it
    /// already points to no row, returns false without moving.
    pub fn next(self: *Cursor) Error!bool {
        return switch (self.tree) {
            inline else => |*tree| tree.next(),
        };
    }

    /// Moves to the previous row. Otherwise the same as `next`.
    pub fn previous(self: *Cursor) Error!bool {
        return switch (self.tree) {
            .rows => |*tree| tree.previous(),
            .keys => error.Unsupported,
        };
    }

    /// Moves to the row with the smallest rowid that is `wanted` or larger. The result tells
    /// whether that exact row exists.
    pub fn seek(self: *Cursor, wanted: i64) Error!Found {
        return switch (self.tree) {
            .rows => |*tree| tree.seek(wanted),
            .keys => error.Unsupported,
        };
    }

    /// The rowid of the current row. null for a `WITHOUT ROWID` table. Can be called only while the
    /// cursor points to a row.
    pub fn rowid(self: *const Cursor) ?i64 {
        return switch (self.tree) {
            .rows => |*tree| tree.currentRowid(),
            .keys => null,
        };
    }

    /// Returns the values of the current row in the order of `Table.columns`. Can be called only
    /// while the cursor points to a row. The result can be used until the cursor moves, `readRow`
    /// is called again, or `deinit` is called.
    pub fn readRow(self: *Cursor) Error![]const Value {
        _ = self.arena.reset(.{ .retain_with_limit = retained_size }); // It can still be used even if nothing could be retained.
        const arena = self.arena.allocator();
        const definition = self.table.definition;
        const encoding = self.table.database.textEncoding();

        const content = switch (self.tree) {
            inline else => |*tree| try tree.readContent(arena), // `arena` frees everything together, so `deinit` is not needed.
        };
        const stored = try arena.alloc(?record.Value, definition.columns.len);
        @memset(stored, null);
        var reader: record.Reader = try .init(content.bytes);
        for (definition.record_columns) |index| {
            const value = try reader.next() orelse break;
            // When the primary key of a `WITHOUT ROWID` table stores the same column twice with
            // different collations, use the first one.
            if (stored[index] == null) stored[index] = value;
        }

        const values = try arena.alloc(Value, definition.columns.len);
        for (values, stored, definition.columns, 0..) |*value, found, column, i| {
            if (definition.rowid_alias == i) {
                value.* = .{ .integer = self.rowid().? }; // Only tables with rowids have an alias.
            } else if (found) |bytes| {
                value.* = .fromRecord(convertStored(bytes, column), encoding);
            } else {
                const missing = try encode(arena, try missingValue(arena, column), encoding);
                value.* = .fromRecord(convertStored(missing, column), encoding);
            }
        }
        return values;
    }

    /// Turns a value as it is stored in a row into the one that `column` has. To save space, sqlite3
    /// stores a real number in a REAL column as an integer when the two are equal.
    pub fn convertStored(value: record.Value, column: Column) record.Value {
        return if (value == .integer and column.affinity == .real) .{ .real = @floatFromInt(value.integer) } else value;
    }

    /// Converts UTF-8 text to the encoding of the file.
    fn encode(arena: Allocator, value: record.Value, encoding: TextEncoding) Allocator.Error!record.Value {
        return switch (value) {
            .text => |bytes| .{ .text = switch (encoding) {
                .utf8 => bytes,
                .utf16le => try text.utf8ToUtf16(arena, bytes, .little),
                .utf16be => try text.utf8ToUtf16(arena, bytes, .big),
            } },
            .null, .integer, .real, .blob => value,
        };
    }
};

/// One value of a row, the same as `SELECT *` returns.
pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: Text,
    blob: []const u8,

    /// `encoding` is that of text.
    pub fn fromRecord(value: record.Value, encoding: TextEncoding) Value {
        return switch (value) {
            .text => |bytes| .{ .text = .{ .bytes = bytes, .encoding = encoding } },
            inline .null, .integer, .real, .blob => |content, tag| @unionInit(Value, @tagName(tag), content),
        };
    }
};

/// A text value.
pub const Text = struct {
    /// Bytes in this encoding. In a value that was read, it is that of the file.
    bytes: []const u8,
    encoding: TextEncoding = .utf8,

    /// Returns the text converted to UTF-8. The caller frees the returned bytes with `gpa`.
    /// Unpaired surrogates in UTF-16 become U+FFFD. Text that is already UTF-8 is copied as it is,
    /// without checking that it is valid.
    pub fn toUtf8(self: Text, gpa: Allocator) Allocator.Error![]u8 {
        return text.toUtf8(gpa, self.bytes, self.encoding);
    }
};

test "database: an empty file has no tables" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try testing.expectEqual(0, (try db.entries()).len);
    try testing.expectError(error.NoSuchTable, db.table("t"));
    try testing.expectEqual(0, try fixture.file.size());
}

test "database: rows are read with the values of SELECT *" {
    var fixture: Fixture = undefined;
    // The first row holds NULL, the integer 7, the integer 2, and the text `x`. The second row has
    // only the first two values.
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, n, r REAL, s DEFAULT 'd')",
        .node = .{ .rows = &.{ "\x05\x00\x01\x01\x0f\x07\x02x", "\x03\x00\x01\x08" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const table = try db.table("T");
    try testing.expectEqualStrings("t", table.name());
    try testing.expectEqual(4, table.columns().len);
    var cursor = try table.cursor();
    defer cursor.deinit();

    try testing.expect(try cursor.first());
    try testing.expectEqual(1, cursor.rowid());
    try testing.expectEqualDeep(&[_]Value{
        .{ .integer = 1 }, .{ .integer = 7 }, .{ .real = 2 }, .{ .text = .{ .bytes = "x", .encoding = .utf8 } },
    }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{
        .{ .integer = 2 }, .{ .integer = 8 }, .null, .{ .text = .{ .bytes = "d", .encoding = .utf8 } },
    }, try cursor.readRow());
    try testing.expect(!try cursor.next());
}

test "database: tables that cannot be read right are refused by name" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a, b AS (a))" },
        .{ .sql = "CREATE TABLE u(a, b AS (a) STORED)" },
        .{ .sql = "CREATE VIRTUAL TABLE v USING m" },
        .{ .sql = "CREATE TABLE w(a" },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try testing.expectEqual(4, (try db.entries()).len);
    for ([_][]const u8{ "t", "u", "v", "w" }) |name| try testing.expectError(error.Unsupported, db.table(name));
    try testing.expectError(error.NoSuchTable, db.table("x"));
    try testing.expectError(error.NoSuchTable, db.table(""));
}

test "database: a tree of the wrong kind or a broken row is corrupt" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .index_leaf },
        .{ .sql = "CREATE TABLE u(a PRIMARY KEY) WITHOUT ROWID" },
        .{ .sql = "CREATE TABLE v(a)", .node = .{ .rows = &.{"\x02\x0f"} } },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_][]const u8{ "t", "u" }) |name| {
        var cursor = try (try db.table(name)).cursor();
        defer cursor.deinit();
        try testing.expectError(error.Corrupt, cursor.first());
    }
    var cursor = try (try db.table("v")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectError(error.Corrupt, cursor.readRow());
}

test "database: a row with bytes left after its last value is corrupt" {
    var fixture: Fixture = undefined;
    // As many values as columns, fewer values, and no values.
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b)",
        .node = .{ .rows = &.{ "\x03\x01\x01\x05\x06\x07", "\x02\x01\x05\x06", "\x01\x05" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    for (0..3) |i| {
        errdefer std.debug.print("row {d}\n", .{i});
        for (0..2) |_| try testing.expectError(error.Corrupt, cursor.readRow());
        try testing.expectEqual(i < 2, try cursor.next());
    }
}

test "database: a row may have fewer or more values than the table has columns" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b DEFAULT 4)",
        .node = .{ .rows = &.{ "\x01", "\x02\x01\x05", "\x04\x01\x01\x01\x05\x06\x07" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectEqualDeep(&[_]Value{ .null, .{ .integer = 4 } }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 5 }, .{ .integer = 4 } }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 5 }, .{ .integer = 6 } }, try cursor.readRow());
    try testing.expect(!try cursor.next());
}

test "database: an old row without a value for an expression default is refused, and other rows are read" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b DEFAULT CURRENT_TIME)",
        .node = .{ .rows = &.{ "\x02\x09", "\x03\x09\x08" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectError(error.Unsupported, cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 1 }, .{ .integer = 0 } }, try cursor.readRow());
}

test "database: a table without a rowid only moves forward" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, k PRIMARY KEY) WITHOUT ROWID",
        .node = .{ .index_items = &.{ "\x03\x01\x09\x05", "\x03\x01\x08\x06" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectEqual(null, cursor.rowid());
    try testing.expectError(error.Unsupported, cursor.last());
    try testing.expectError(error.Unsupported, cursor.previous());
    try testing.expectError(error.Unsupported, cursor.seek(0));
    // Even after a refused move, the cursor still points to the same row.
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 1 }, .{ .integer = 5 } }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 0 }, .{ .integer = 6 } }, try cursor.readRow());
    try testing.expect(!try cursor.next());
}

/// Opens the database and reads every row.
fn readEverything(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    var count: usize = 0;
    var found = try cursor.first();
    while (found) : (found = try cursor.next()) count += (try cursor.readRow()).len;
    try testing.expectEqual(4, count);
}

const failure_source: Fixture.TableSource = .{
    .sql = "CREATE TABLE t(a, b TEXT DEFAULT 1.5)",
    .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } },
};

test "database: failed reads and running out of memory are reported without a leak" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{failure_source});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readEverything, .{fixture.file});
    // Each of these reads fails once: the header, page 1, the header when choosing the table, the
    // header when creating the cursor, and page 2.
    for (1..7) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        const result = readEverything(testing.allocator, file);
        if (n < 6) try testing.expectError(error.InputOutput, result) else try result;
    }
}

test "database: reading never writes to the file" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{failure_source});
    defer fixture.deinit();
    for ([_]FaultStorage.Op{ .write, .sync, .truncate, .delete }) |op| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = 1, .options = .{ .op = op, .mode = .persistent } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try readEverything(testing.allocator, file);
        try testing.expectEqual(0, fault.count);
    }
}

/// Adds 1 to the 4-byte number at `offset` in the header of `file`.
fn bumpHeader(file: Storage, offset: u64) !void {
    var bytes: [4]u8 = undefined;
    try testing.expectEqual(bytes.len, try file.readAt(&bytes, offset));
    std.mem.writeInt(u32, &bytes, std.mem.readInt(u32, &bytes, .big) + 1, .big);
    try file.writeAt(&bytes, offset);
}

const change_counter_offset = 24;
const schema_cookie_offset = 40;

test "database: a new cursor sees rows changed after the last cursor was closed" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x08"} } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const table = try db.table("t");
    // The second round checks that the file is read without using the pages kept in the cache.
    for ([_][]const []const u8{ &.{"\x02\x08"}, &.{ "\x02\x09", "\x02\x08" } }, 0..) |rows, round| {
        if (round > 0) {
            var bytes: [tree_fixture.test_page_size]u8 = @splat(0);
            tree_fixture.writeNode(&bytes, 0, .{ .rows = rows });
            try fixture.file.writeAt(&bytes, bytes.len);
            try bumpHeader(fixture.file, change_counter_offset);
        }
        var cursor = try table.cursor();
        defer cursor.deinit();
        var count: usize = 0;
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            const expected: i64 = if (std.mem.eql(u8, rows[count], "\x02\x09")) 1 else 0;
            try testing.expectEqualDeep(&[_]Value{.{ .integer = expected }}, try cursor.readRow());
            count += 1;
        }
        try testing.expectEqual(rows.len, count);
    }
}

test "database: a cursor is refused after the tables changed, and other failures to look do not last" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{failure_source});
    defer fixture.deinit();
    // After one read of the header, one of page 1, and one of the header when choosing the table,
    // the read when creating the cursor fails.
    var fault: FaultStorage = .init(testing.allocator, .{ .n = 4, .options = .{ .op = .read } });
    const file = try fault.wrap(try fixture.mem.open());
    defer file.close();
    const db: *Database = try .open(testing.allocator, file, .{});
    defer db.close();
    const table = try db.table("t");
    try testing.expectError(error.InputOutput, table.cursor());
    {
        var cursor = try table.cursor();
        defer cursor.deinit();
        try testing.expect(try cursor.first());
    }
    try bumpHeader(fixture.file, schema_cookie_offset);
    for (0..2) |_| try testing.expectError(error.SchemaChanged, table.cursor());
    try fixture.file.truncate(0);
    try testing.expectError(error.SchemaChanged, table.cursor());
}

/// Copies `source` to `target`, making the length the same too.
fn copyFile(source: Storage, target: Storage) !void {
    const bytes = try testing.allocator.alloc(u8, @intCast(try source.size()));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(bytes.len, try source.readAt(bytes, 0));
    try target.truncate(bytes.len);
    try target.writeAt(bytes, 0);
}

/// Checks the names in the list. `expected` is those one-letter names joined in order.
fn expectNames(expected: []const u8, entries: []const Entry) !void {
    try testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |name, entry| try testing.expectEqualStrings(&.{name}, entry.name);
}

const one_table = [_]Fixture.TableSource{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x08"} } }};
const two_tables = [_]Fixture.TableSource{
    .{ .sql = "CREATE TABLE t(b, c)", .node = .{ .rows = &.{ "\x03\x09\x08", "\x03\x08\x09" } } },
    .{ .sql = "CREATE TABLE u(a)" },
};

test "database: the list of tables is read again after it changed, and what was given before stays usable" {
    var fixture: Fixture = undefined;
    try fixture.init(&one_table);
    defer fixture.deinit();
    var changed: Fixture = undefined;
    try changed.init(&two_tables);
    defer changed.deinit();
    try bumpHeader(changed.file, schema_cookie_offset);

    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const old_entries = try db.entries();
    const old_table = try db.table("t");
    try testing.expectError(error.NoSuchTable, db.table("u"));
    try copyFile(changed.file, fixture.file);
    _ = try db.table("u");
    try expectNames("tu", try db.entries());

    // Until it is chosen again, the old table cannot be read, even after the list has been read
    // again.
    try testing.expectError(error.SchemaChanged, old_table.cursor());
    try expectNames("t", old_entries);
    try testing.expectEqualStrings("a", old_table.columns()[0].name);
    const table = try db.table("t");
    try testing.expectEqualStrings("b", table.columns()[0].name);
    var cursor = try table.cursor();
    defer cursor.deinit();
    // The old table is refused even while there is a cursor.
    try testing.expectError(error.SchemaChanged, old_table.cursor());
    try testing.expect(try cursor.first());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 1 }, .{ .integer = 0 } }, try cursor.readRow());
}

test "database: a file that becomes empty loses its tables, and one that is filled gets them" {
    var filled: Fixture = undefined;
    try filled.init(&one_table);
    defer filled.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for (0..2) |_| {
        for (0..2) |_| try expectNames("", try db.entries());
        try testing.expectError(error.NoSuchTable, db.table("t"));
        try copyFile(filled.file, fixture.file);
        try expectNames("t", try db.entries());
        const table = try db.table("t");
        {
            var cursor = try table.cursor();
            defer cursor.deinit();
            try testing.expect(try cursor.first());
        }
        try fixture.file.truncate(0);
        try testing.expectError(error.SchemaChanged, table.cursor());
    }
}

/// Replaces the content from `one_table` to `two_tables` while the database is open, and reads it.
/// If reading it again fails, tries once more. Checks that no old list is returned after the
/// failure, and then returns that failure.
fn readReplaced(gpa: Allocator, file: Storage, old: Storage, new: Storage) !void {
    try copyFile(old, file);
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    try expectNames("t", try db.entries());
    try copyFile(new, file);
    if (db.entries()) |entries| return expectNames("tu", entries) else |err| {
        if (db.entries()) |entries| try expectNames("tu", entries) else |again| try testing.expectEqual(err, again);
        return err;
    }
}

test "database: a failure while the list is read again does not bring the old list back" {
    var old: Fixture = undefined;
    try old.init(&one_table);
    defer old.deinit();
    var new: Fixture = undefined;
    try new.init(&two_tables);
    defer new.deinit();
    try bumpHeader(new.file, schema_cookie_offset);
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readReplaced, .{ fixture.file, old.file, new.file });
    // Each of these reads fails once: 2 when opening, 1 of the header when getting the list, and 2
    // when reading again, of the header and page 1.
    for (1..7) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        const result = readReplaced(testing.allocator, file, old.file, new.file);
        if (n < 6) try testing.expectError(error.InputOutput, result) else try result;
    }
}

/// Checks the first column of all rows that `statement` gives now.
fn expectColumn(expected: []const Value, statement: *Statement) !void {
    var rows = try statement.query();
    defer rows.deinit();
    for (expected) |value| try testing.expectEqualDeep(value, (try rows.next() orelse return error.TooFewRows)[0]);
    try testing.expectEqual(null, try rows.next());
}

test "database: a statement runs again with the values that its variables have then" {
    var fixture: Fixture = undefined;
    // 1, 0, and 7.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08", "\x02\x01\x07" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const seven: Value = .{ .integer = 7 };

    const statement = try db.prepare("SELECT a FROM t WHERE a > :low OR rowid = ?2");
    defer statement.deinit();
    // Without values, both are NULL.
    try expectColumn(&.{}, statement);
    try statement.bindName(":low", .{ .real = 0.5 });
    // A value stays after the statement ran.
    for (0..2) |_| try expectColumn(&.{ one, seven }, statement);
    try statement.bind(1, one);
    try expectColumn(&.{seven}, statement);
    try statement.bind(2, .{ .text = .{ .bytes = "2" } });
    try expectColumn(&.{ .{ .integer = 0 }, seven }, statement);
    try statement.bind(1, .null);
    try expectColumn(&.{.{ .integer = 0 }}, statement);

    // A range of rowids and a limit are computed again too, and a run that stops early leaves nothing behind.
    const range = try db.prepare("SELECT a FROM t WHERE rowid >= ? LIMIT ?");
    defer range.deinit();
    for ([_]struct { i64, i64, []const Value }{ .{ 2, 9, &.{ .{ .integer = 0 }, seven } }, .{ 1, 1, &.{one} }, .{ 3, 1, &.{seven} }, .{ 1, 0, &.{} }, .{ 4, 1, &.{} } }) |case| {
        try range.bind(1, .{ .integer = case[0] });
        try range.bind(2, .{ .integer = case[1] });
        {
            var rows = try range.query();
            defer rows.deinit();
            _ = try rows.next();
        }
        try expectColumn(case[2], range);
    }
}

test "database: a variable takes a copy of a value of any type" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const statement = try db.prepare("SELECT ?");
    defer statement.deinit();
    for ([_]Value{
        .{ .integer = std.math.minInt(i64) }, .{ .real = -0.0 }, .{ .real = std.math.inf(f64) }, .{ .text = .{ .bytes = "" } },
        .{ .text = .{ .bytes = "a\x00列\xff" } },
        .{ .blob = "\x00\xff" },              .{ .blob = "" },   .null,
    }) |value| {
        try statement.bind(1, value);
        try expectColumn(&.{value}, statement);
    }
    // As in sqlite3, there is no such number as NaN.
    try statement.bind(1, .{ .real = std.math.nan(f64) });
    try expectColumn(&.{.null}, statement);

    var bytes = "abc".*;
    try statement.bind(1, .{ .text = .{ .bytes = &bytes } });
    bytes[0] = 'x';
    try expectColumn(&.{.{ .text = .{ .bytes = "abc" } }}, statement);
    try statement.bind(1, .{ .text = .{ .bytes = "\x00a\x52\x17", .encoding = .utf16be } });
    try expectColumn(&.{.{ .text = .{ .bytes = "a列" } }}, statement);

    // Only the length is looked at, never the bytes. The value from before stays.
    const start: [*]const u8 = "";
    const too_long = start[0 .. max_length + 1];
    try testing.expectError(error.TooBig, statement.bind(1, .{ .blob = too_long }));
    try testing.expectError(error.TooBig, statement.bind(1, .{ .text = .{ .bytes = too_long } }));
    try expectColumn(&.{.{ .text = .{ .bytes = "a列" } }}, statement);
}

test "database: only a variable of the statement takes a value" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const statement = try db.prepare("SELECT ?3, :name, 'x :text' AS \":alias\" -- :comment");
    defer statement.deinit();
    for ([_]usize{ 0, 5, std.math.maxInt(usize) }) |number| try testing.expectError(error.UnknownVariable, statement.bind(number, one));
    for ([_][]const u8{ "", ":", "name", ":nam", ":names", ":NAME", "@name", "$name", "?3", ":text", ":alias", ":comment" }) |name| {
        try testing.expectError(error.UnknownVariable, statement.bindName(name, one));
    }
    try expectColumn(&.{.null}, statement);
    // As in sqlite3, the numbers below the highest one can be set.
    for ([_]usize{ 1, 2, 3, 4 }) |number| try statement.bind(number, .{ .integer = @intCast(number) });
    try expectColumn(&.{.{ .integer = 3 }}, statement);
    try statement.bindName(":name", one);

    const without = try db.prepare("SELECT 1");
    defer without.deinit();
    for ([_]usize{ 0, 1 }) |number| try testing.expectError(error.UnknownVariable, without.bind(number, one));
    try testing.expectError(error.UnknownVariable, without.bindName(":name", one));

    for ([_][]const u8{ "SELECT @name", "SELECT $name", "SELECT #name" }) |sql| {
        try testing.expectError(error.Unsupported, db.prepare(sql));
        try testing.expectError(error.Unsupported, db.query(sql));
    }
    for ([_][]const u8{ "SELECT ?0", "SELECT ?32767", "SELECT ?32766, ?" }) |sql| try testing.expectError(error.VariableOutOfRange, db.prepare(sql));
}

test "database: a statement cannot change or run again before its rows are closed" {
    var fixture: Fixture = undefined;
    try fixture.init(&one_table);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const statement = try db.prepare("SELECT a + :b FROM t");
    defer statement.deinit();
    try statement.bind(1, .{ .integer = 5 });
    {
        var rows = try statement.query();
        defer rows.deinit();
        try testing.expectError(error.StatementRunning, statement.query());
        try testing.expectError(error.StatementRunning, statement.bind(1, .null));
        try testing.expectError(error.StatementRunning, statement.bindName(":b", .null));
        try testing.expectEqualDeep(Value{ .integer = 5 }, (try rows.next()).?[0]);
        // Another statement can run at the same time.
        const other = try db.prepare("SELECT a FROM t");
        defer other.deinit();
        try expectColumn(&.{.{ .integer = 0 }}, other);
    }
    try statement.bind(1, .{ .integer = 6 });
    try expectColumn(&.{.{ .integer = 6 }}, statement);
}

test "database: a statement looks up its names again after the tables changed" {
    var fixture: Fixture = undefined;
    try fixture.init(&one_table);
    defer fixture.deinit();
    var changed: Fixture = undefined;
    try changed.init(&two_tables);
    defer changed.deinit();
    try bumpHeader(changed.file, schema_cookie_offset);
    var original: Fixture = undefined;
    try original.init(&one_table);
    defer original.deinit();

    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const all = try db.prepare("SELECT *, ?1 FROM t WHERE rowid = :id");
    defer all.deinit();
    const by_name = try db.prepare("SELECT a FROM t WHERE a = ?");
    defer by_name.deinit();
    try all.bind(1, .{ .text = .{ .bytes = "x" } });
    try all.bindName(":id", .{ .integer = 1 });
    try by_name.bind(1, .{ .integer = 0 });
    const x: Value = .{ .text = .{ .bytes = "x" } };
    const one: Value = .{ .integer = 1 };
    const zero: Value = .{ .integer = 0 };
    for (0..2) |_| {
        for ([_]Storage{ original.file, changed.file }, [_][]const Value{ &.{ zero, x }, &.{ one, zero, x } }, 0..) |source, row, i| {
            try copyFile(source, fixture.file);
            var rows = try all.query();
            defer rows.deinit();
            try testing.expectEqual(row.len, rows.columnCount());
            try testing.expectEqualDeep(@as(?[]const Value, row), try rows.next());
            try testing.expectEqual(null, try rows.next());
            // The new table has no column `a`.
            if (i == 0) try expectColumn(&.{zero}, by_name) else for (0..2) |_| try testing.expectError(error.UnknownColumn, by_name.query());
        }
        try fixture.file.truncate(0);
        for ([_]*Statement{ all, by_name }) |statement| try testing.expectError(error.UnknownTable, statement.query());
    }
}

/// Runs a statement before and after the tables changed.
fn runPrepared(gpa: Allocator, file: Storage, old: Storage, new: Storage) !void {
    try copyFile(old, file);
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    const statement = try db.prepare("SELECT ?1 || :b, * FROM t WHERE rowid IN (1, ?3 || '') AND ?1 IS NOT NULL ORDER BY -rowid");
    defer statement.deinit();
    for ([_]struct { Storage, []const u8, []const u8 }{ .{ old, "a", "ab" }, .{ new, "long", "longb" } }) |case| {
        try copyFile(case[0], file);
        try statement.bind(1, .{ .text = .{ .bytes = case[1] } });
        try statement.bindName(":b", .{ .text = .{ .bytes = "\x00b", .encoding = .utf16be } });
        try statement.bind(3, .{ .blob = "9" });
        var rows = try statement.query();
        defer rows.deinit();
        try testing.expectEqualStrings(case[2], (try rows.next()).?[0].text.bytes);
        try testing.expectEqual(null, try rows.next());
    }
}

test "database: failures while a statement is prepared, changed, and run are reported without a leak" {
    var old: Fixture = undefined;
    try old.init(&one_table);
    defer old.deinit();
    var new: Fixture = undefined;
    try new.init(&two_tables);
    defer new.deinit();
    try bumpHeader(new.file, schema_cookie_offset);
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, runPrepared, .{ fixture.file, old.file, new.file });
    // Each of these reads fails once: 2 when opening, the header when preparing, the header and page 2 of the first run,
    // and the header twice, page 1, and page 2 of the second.
    var failure_count: usize = 0;
    while (true) : (failure_count += 1) {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = failure_count + 1, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        runPrepared(testing.allocator, file, old.file, new.file) catch |err| {
            try testing.expectEqual(error.InputOutput, err);
            continue;
        };
        break;
    }
    try testing.expectEqual(8, failure_count);
}

fn refuseExclusive(_: *anyopaque, level: Storage.LockLevel) Storage.Error!void {
    if (level == .exclusive) return error.AccessDenied;
}

test "database: a WAL file that cannot be locked is marked, even when it cannot be opened or read again" {
    var fixture: Fixture = undefined;
    try fixture.init(&one_table);
    defer fixture.deinit();
    var file = fixture.file;
    var vtable = file.vtable.*;
    vtable.lock = refuseExclusive;
    file.vtable = &vtable;
    const schema_page_kind = header_reader.len;
    var kind: [1]u8 = undefined;
    try testing.expectEqual(1, try file.readAt(&kind, schema_page_kind));

    for ([_]u8{ 1, 2 }) |version| {
        try file.writeAt(&.{ version, version }, 18);
        var report: read_start.Report = .{ .may_race_with_wal = version == 1 };
        const db: *Database = try .open(testing.allocator, file, .{ .report = &report });
        defer db.close();
        try testing.expectEqual(version == 2, report.may_race_with_wal);
        try testing.expectEqual(version == 2, db.mayRaceWithWal());

        try file.writeAt(&.{0}, schema_page_kind);
        try bumpHeader(file, schema_cookie_offset);
        report = .{ .may_race_with_wal = version == 1 };
        try testing.expectError(error.Corrupt, Database.open(testing.allocator, file, .{ .report = &report }));
        try testing.expectEqual(version == 2, report.may_race_with_wal);
        try testing.expectError(error.Corrupt, db.entries());
        try testing.expectEqual(version == 2, db.mayRaceWithWal());
        try file.writeAt(&kind, schema_page_kind);
    }
}

//! Makes the file to measure and reads it, with libsqlite3. `Reader` and `Runner` have the same interfaces as the ones in `azito.zig`.

const std = @import("std");
const measurement = @import("measurement.zig");
const conditions = measurement.conditions;
const Digest = measurement.Digest;
const tables = measurement.tables;

/// Only what is used, copied here so that this builds on machines without `sqlite3.h`. SQLite promises never to change any of it.
const c = struct {
    const Db = opaque {};
    const Statement = opaque {};

    const ok = 0;
    const row = 100;
    const done = 101;

    const open_readonly = 0x1;
    const open_readwrite = 0x2;
    const open_create = 0x4;
    const open_nomutex = 0x8000;

    const type_integer = 1;
    const type_float = 2;
    const type_text = 3;
    const type_blob = 4;
    const type_null = 5;

    /// From `dlfcn.h` in glibc and musl.
    const SymbolInfo = extern struct {
        file_name: ?[*:0]const u8,
        file_base: ?*anyopaque,
        symbol_name: ?[*:0]const u8,
        symbol_address: ?*anyopaque,
    };
    extern fn dladdr(address: *const anyopaque, info: *SymbolInfo) c_int;

    extern fn sqlite3_libversion() [*:0]const u8;
    extern fn sqlite3_open_v2(path: [*:0]const u8, db: *?*Db, flags: c_int, vfs: ?[*:0]const u8) c_int;
    extern fn sqlite3_close(db: ?*Db) c_int;
    extern fn sqlite3_errmsg(db: ?*Db) [*:0]const u8;
    extern fn sqlite3_db_mutex(db: *Db) ?*anyopaque;
    extern fn sqlite3_exec(db: *Db, sql: [*:0]const u8, callback: ?*const anyopaque, context: ?*anyopaque, message: ?*[*:0]u8) c_int;
    extern fn sqlite3_prepare_v2(db: *Db, sql: [*]const u8, len: c_int, statement: *?*Statement, tail: ?*[*]const u8) c_int;
    extern fn sqlite3_finalize(statement: ?*Statement) c_int;
    extern fn sqlite3_step(statement: *Statement) c_int;
    extern fn sqlite3_reset(statement: *Statement) c_int;
    extern fn sqlite3_bind_int64(statement: *Statement, index: c_int, value: i64) c_int;
    extern fn sqlite3_bind_double(statement: *Statement, index: c_int, value: f64) c_int;
    // A null last argument is a promise that the bytes do not change until the statement is done with them.
    extern fn sqlite3_bind_text(statement: *Statement, index: c_int, bytes: [*]const u8, len: c_int, destructor: ?*const anyopaque) c_int;
    extern fn sqlite3_bind_blob(statement: *Statement, index: c_int, bytes: [*]const u8, len: c_int, destructor: ?*const anyopaque) c_int;
    extern fn sqlite3_column_count(statement: *Statement) c_int;
    extern fn sqlite3_column_type(statement: *Statement, index: c_int) c_int;
    extern fn sqlite3_column_int64(statement: *Statement, index: c_int) i64;
    extern fn sqlite3_column_double(statement: *Statement, index: c_int) f64;
    extern fn sqlite3_column_text(statement: *Statement, index: c_int) ?[*]const u8;
    extern fn sqlite3_column_blob(statement: *Statement, index: c_int) ?[*]const u8;
    extern fn sqlite3_column_bytes(statement: *Statement, index: c_int) c_int;
};

/// The version that the linked library reports.
pub fn version() []const u8 {
    return std.mem.span(c.sqlite3_libversion());
}

/// Checks that the library that was loaded is the file `expected`.
/// At run time the library is looked up only by name, so it can be a different one from the one that was linked.
pub fn checkLibrary(io: std.Io, expected: []const u8) !void {
    var info: c.SymbolInfo = undefined;
    if (c.dladdr(&c.sqlite3_libversion, &info) == 0) return error.UnknownLibrary;
    const loaded = std.mem.span(info.file_name orelse return error.UnknownLibrary);
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    const a = buffers[0][0..try cwd.realPathFile(io, loaded, &buffers[0])];
    const b = buffers[1][0..try cwd.realPathFile(io, expected, &buffers[1])];
    if (std.mem.eql(u8, a, b)) return;
    std.log.err("bench was linked with {s}, but {s} was loaded; the file must have the name that the library calls itself (usually libsqlite3.so.0), and LD_LIBRARY_PATH must not point elsewhere", .{ b, a });
    return error.DifferentLibrary;
}

const Connection = struct {
    db: *c.Db,

    fn open(path: [:0]const u8, flags: c_int) !Connection {
        var db: ?*c.Db = null;
        if (c.sqlite3_open_v2(path, &db, flags, null) != c.ok) {
            std.log.err("sqlite3: cannot open the file: {s}", .{c.sqlite3_errmsg(db)});
            _ = c.sqlite3_close(db); // Even a connection that failed to open leaks memory unless it is closed.
            return error.Sqlite;
        }
        return .{ .db = db.? };
    }

    fn close(self: Connection) !void {
        try self.check(c.sqlite3_close(self.db));
    }

    fn check(self: Connection, code: c_int) !void {
        if (code != c.ok) return self.fail();
    }

    fn fail(self: Connection) error{Sqlite} {
        std.log.err("sqlite3: {s}", .{c.sqlite3_errmsg(self.db)});
        return error.Sqlite;
    }

    fn execute(self: Connection, sql: [:0]const u8) !void {
        try self.check(c.sqlite3_exec(self.db, sql, null, null, null));
    }

    fn prepare(self: Connection, sql: []const u8) !*c.Statement {
        var statement: ?*c.Statement = null;
        try self.check(c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &statement, null));
        return statement.?;
    }

    /// Returns true if there is another row.
    fn step(self: Connection, statement: *c.Statement) !bool {
        return switch (c.sqlite3_step(statement)) {
            c.row => true,
            c.done => false,
            else => self.fail(),
        };
    }

    /// Checks that `PRAGMA name` answers `expected`.
    fn expectPragma(self: Connection, comptime name: []const u8, expected: []const u8) !void {
        const statement = try self.prepare("PRAGMA " ++ name);
        defer _ = c.sqlite3_finalize(statement); // `step` has already reported any failure.
        const found = if (try self.step(statement)) columnBytes(statement, 0, c.sqlite3_column_text(statement, 0)) else "nothing";
        if (std.mem.eql(u8, found, expected)) return;
        std.log.err("sqlite3: {s} is {s}, but the benchmark needs {s}", .{ name, found, expected });
        return error.UnexpectedSetting;
    }

    /// Reads the settings back, and checks that they are the conditions that the results file states.
    fn checkSettings(connection: Connection) !void {
        try connection.expectPragma("page_size", std.fmt.comptimePrint("{d}", .{conditions.page_size}));
        try connection.expectPragma("cache_size", std.fmt.comptimePrint("-{d}", .{conditions.cache_kib}));
        try connection.expectPragma("journal_mode", "delete");
        try connection.expectPragma("locking_mode", "normal");
        try connection.expectPragma("mmap_size", "0");
        if (c.sqlite3_db_mutex(connection.db) != null) return error.UnexpectedSetting;
    }
};

/// `pointer` is what `sqlite3_column_text` or `sqlite3_column_blob` returned for the same column. The length must be asked for after that call.
/// A blob of length 0 gives null.
fn columnBytes(statement: *c.Statement, index: c_int, pointer: ?[*]const u8) []const u8 {
    const bytes = pointer orelse return "";
    return bytes[0..@intCast(c.sqlite3_column_bytes(statement, index))];
}

/// Makes the file to measure. Its contents are always the same.
pub fn createFile(gpa: std.mem.Allocator, path: [:0]const u8, set: measurement.TableSet) !void {
    const connection: Connection = try .open(path, c.open_readwrite | c.open_create | c.open_nomutex);
    errdefer _ = c.sqlite3_close(connection.db); // Report the original error.
    try connection.execute(std.fmt.comptimePrint("PRAGMA page_size = {d}", .{conditions.page_size}));
    // A half-made file is never used, so do not wait for writes to reach the disk.
    try connection.execute("PRAGMA synchronous = OFF");
    try connection.execute("BEGIN; CREATE TABLE " ++ tables.t);
    {
        const insert = try connection.prepare("INSERT INTO t VALUES (?1, ?2, ?3, ?4, ?5)");
        defer _ = c.sqlite3_finalize(insert); // `step` has already reported any failure.
        var prng: std.Random.DefaultPrng = .init(0);
        const random = prng.random();
        var text_buffer: [40]u8 = undefined;
        var blob: [16]u8 = undefined;
        for (1..conditions.row_count + 1) |rowid| {
            const text = randomText(random, &text_buffer);
            random.bytes(&blob);
            try connection.check(c.sqlite3_bind_int64(insert, 1, @intCast(rowid)));
            try connection.check(c.sqlite3_bind_int64(insert, 2, random.int(i32)));
            try connection.check(c.sqlite3_bind_double(insert, 3, random.float(f64)));
            try connection.check(c.sqlite3_bind_text(insert, 4, text.ptr, @intCast(text.len), null));
            try connection.check(c.sqlite3_bind_blob(insert, 5, &blob, blob.len, null));
            if (try connection.step(insert)) return error.Sqlite;
            try connection.check(c.sqlite3_reset(insert));
        }
    }
    if (set == .t_and_u) try addIndexedTable(gpa, connection);
    try connection.execute("COMMIT");
    try connection.close();
}

/// Adds the table `u` and its index.
fn addIndexedTable(gpa: std.mem.Allocator, connection: Connection) !void {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    var columns: [3][]i64 = undefined;
    const numbers = try gpa.alloc(i64, columns.len * conditions.indexed_row_count);
    defer gpa.free(numbers);
    for (&columns, 0..) |*column, i| {
        column.* = numbers[i * conditions.indexed_row_count ..][0..conditions.indexed_row_count];
        for (column.*, 1..) |*number, n| number.* = @intCast(n);
        random.shuffle(i64, column.*);
    }

    try connection.execute("CREATE TABLE " ++ tables.u);
    {
        const insert = try connection.prepare("INSERT INTO u VALUES (?1, ?2, ?3, ?4, ?5)");
        defer _ = c.sqlite3_finalize(insert); // `step` has already reported any failure.
        var text_buffer: [40]u8 = undefined;
        for (0..conditions.indexed_row_count) |i| {
            const text = randomText(random, &text_buffer);
            try connection.check(c.sqlite3_bind_int64(insert, 1, @intCast(i + 1)));
            for (columns, 2..) |column, index| try connection.check(c.sqlite3_bind_int64(insert, @intCast(index), column[i]));
            try connection.check(c.sqlite3_bind_text(insert, 5, text.ptr, @intCast(text.len), null));
            if (try connection.step(insert)) return error.Sqlite;
            try connection.check(c.sqlite3_reset(insert));
        }
    }
    try connection.execute("CREATE INDEX u_a ON " ++ tables.u_index);
}

/// Fills the start of `buffer` with 8 or more letters.
fn randomText(random: std.Random, buffer: []u8) []const u8 {
    const text = buffer[0..random.intRangeAtMost(usize, 8, buffer.len)];
    for (text) |*byte| byte.* = random.intRangeAtMost(u8, 'a', 'z');
    return text;
}

/// Every setting stays at the SQLite default. Statements that change settings would add to the time of opening.
fn openReadOnly(path: [:0]const u8) !Connection {
    // azito can be used from only one thread, so SQLite does not get a mutex for threads either.
    return .open(path, c.open_readonly | c.open_nomutex);
}

fn addRow(statement: *c.Statement, digest: *Digest) void {
    var index: c_int = 0;
    const count = c.sqlite3_column_count(statement);
    while (index < count) : (index += 1) switch (c.sqlite3_column_type(statement, index)) {
        c.type_null => digest.addNull(),
        c.type_integer => digest.addInteger(c.sqlite3_column_int64(statement, index)),
        c.type_float => digest.addReal(c.sqlite3_column_double(statement, index)),
        c.type_text => digest.addText(columnBytes(statement, index, c.sqlite3_column_text(statement, index))),
        c.type_blob => digest.addBlob(columnBytes(statement, index, c.sqlite3_column_blob(statement, index))),
        else => unreachable, // These five are the only types.
    };
}

/// A read-only connection and one prepared statement.
pub const Runner = struct {
    connection: Connection,
    statement: *c.Statement,

    pub fn open(self: *Runner, _: std.Io, path: [:0]const u8, sql: []const u8) !void {
        self.connection = try openReadOnly(path);
        errdefer _ = c.sqlite3_close(self.connection.db); // Report the original error.
        self.statement = try self.connection.prepare(sql);
    }

    pub fn close(self: *Runner) !void {
        _ = c.sqlite3_finalize(self.statement); // `step` has already reported any failure.
        try self.connection.close();
    }

    pub fn checkSettings(self: *Runner) !void {
        try self.connection.checkSettings();
    }

    /// Sets the only variable of the statement.
    pub fn bind(self: *Runner, value: i64) !void {
        try self.connection.check(c.sqlite3_bind_int64(self.statement, 1, value));
    }

    /// Runs the statement to its last row and returns how many there are. Holds the lock only during the call.
    pub fn run(self: *Runner, digest: *Digest) !u64 {
        var count: u64 = 0;
        while (try self.connection.step(self.statement)) : (count += 1) addRow(self.statement, digest);
        try self.connection.check(c.sqlite3_reset(self.statement));
        return count;
    }
};

/// A read-only connection and its prepared statements.
pub const Reader = struct {
    connection: Connection,
    all: *c.Statement,
    /// Set only from `beginLookups` to `endLookups`.
    one: ?*c.Statement,

    pub fn open(self: *Reader, _: std.Io, path: [:0]const u8) !void {
        self.connection = try openReadOnly(path);
        errdefer _ = c.sqlite3_close(self.connection.db); // Report the original error.
        self.all = try self.connection.prepare("SELECT * FROM t");
        self.one = null;
    }

    pub fn close(self: *Reader) !void {
        _ = c.sqlite3_finalize(self.one); // `step` has already reported any failure. With null this does nothing.
        _ = c.sqlite3_finalize(self.all);
        try self.connection.close();
    }

    pub fn checkSettings(self: *Reader) !void {
        try self.connection.checkSettings();
    }

    /// Reads the first row. Holds the lock until `close`.
    pub fn readFirst(self: *Reader, digest: *Digest) !void {
        if (!try self.connection.step(self.all)) return error.MissingRow;
        addRow(self.all, digest);
    }

    /// Reads all rows in rowid order and returns how many there are. Holds the lock only during the call.
    pub fn scan(self: *Reader, digest: *Digest) !u64 {
        var count: u64 = 0;
        while (try self.connection.step(self.all)) : (count += 1) addRow(self.all, digest);
        try self.connection.check(c.sqlite3_reset(self.all));
        return count;
    }

    /// The lock is taken when the first row is looked up, and held until `endLookups`.
    pub fn beginLookups(self: *Reader) !void {
        self.one = try self.connection.prepare("SELECT * FROM t WHERE id = ?1");
        try self.connection.execute("BEGIN");
    }

    pub fn lookup(self: *Reader, rowid: i64, digest: *Digest) !void {
        const statement = self.one.?;
        try self.connection.check(c.sqlite3_bind_int64(statement, 1, rowid));
        if (!try self.connection.step(statement)) return error.MissingRow;
        addRow(statement, digest);
        try self.connection.check(c.sqlite3_reset(statement));
    }

    pub fn endLookups(self: *Reader) !void {
        try self.connection.execute("COMMIT");
        _ = c.sqlite3_finalize(self.one); // `step` has already reported any failure.
        self.one = null;
    }
};

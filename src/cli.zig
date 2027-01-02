//! The body of the `azito` command. Reads the arguments, and writes the answer to `out` and the
//! reason for a failure to `log`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const azito = @import("azito");
const Kind = azito.check.Kind;
const Storage = azito.Storage;
const Value = azito.database.Value;
const testing = std.testing;

/// The exit code when `azito check` finds problems.
pub const exit_problems = 1;
/// The exit code for bad arguments, or when the command could not finish.
pub const exit_failure = 2;

const help =
    \\Read SQLite database files.
    \\
    \\usage:
    \\  azito tables <file>                    list the tables
    \\  azito dump [--canonical] <file> <table>
    \\                                         print the rows of a table
    \\  azito query <file> "<SQL>"             print the answer to a SELECT statement
    \\  azito check <file>                     look for damage in the file
    \\  azito --help
    \\  azito --version
    \\
    \\tables
    \\  One table name per line, in the order the tables are stored. Tables that
    \\  dump cannot read yet are listed too.
    \\
    \\dump
    \\  One row per line, with the values of SELECT * separated by tabs. Rows are
    \\  in rowid order, or in primary key order for a WITHOUT ROWID table.
    \\    NULL      \N
    \\    integer   -12
    \\    real      1.5
    \\    text      the text itself, escaped as below
    \\    blob      x'00FF'
    \\  Some tables cannot be read yet, such as virtual tables, tables with
    \\  generated columns, and tables with rows older than a column that ALTER TABLE
    \\  added with an expression as its default.
    \\
    \\dump --canonical
    \\  The same rows, but every value shows its type. Rows with the same values
    \\  give the same bytes, whatever the text encoding or layout of the file is.
    \\    NULL      null
    \\    integer   integer:-12
    \\    real      real:3FF8000000000000 (the IEEE 754 bits, most significant first)
    \\    text      text:the text itself, escaped as below
    \\    blob      blob:00FF
    \\
    \\query
    \\  One row per line, with the values in the same form as dump without
    \\  --canonical. The SQL is one SELECT statement:
    \\    azito query my.db "SELECT name, age + 1 FROM people WHERE age > 18"
    \\  count, sum, total, avg, min, max and group_concat make one row from all the
    \\  rows, or one from each group of a GROUP BY. Several tables can be
    \\  joined with a comma, JOIN, CROSS JOIN, LEFT JOIN, RIGHT JOIN, FULL JOIN and
    \\  NATURAL JOIN, with ON or USING. UNION ALL, UNION, INTERSECT and EXCEPT
    \\  combine the rows of several SELECTs. A SELECT in parentheses can stand in the
    \\  FROM like a table. Joins in parentheses and subqueries anywhere else are not
    \\  supported yet. Neither are some other functions, the tables that dump cannot
    \\  read, and files whose text is UTF-16.
    \\  A variable, such as ?1 or :name, is NULL.
    \\  If a value cannot be computed, the rows before it are printed and the command
    \\  fails. ORDER BY keeps the rows in memory before the first one is printed,
    \\  unless it has the order of the rowids. DISTINCT keeps every different row in
    \\  memory, and gives the first of those that are the same. UNION, INTERSECT and
    \\  EXCEPT keep such rows too, and print the first one only when all are found.
    \\  GROUP BY keeps what is known of each group in memory.
    \\
    \\escapes
    \\  Names and text are printed as UTF-8. A backslash is \\, a tab is \t, a line
    \\  feed is \n and a carriage return is \r. Any other ASCII control character,
    \\  and any byte that is not valid UTF-8, is \x and two hex digits. An unpaired
    \\  UTF-16 surrogate becomes U+FFFD.
    \\
    \\check
    \\  One problem per line, in page order, as "page <number>: <kind>: <meaning>".
    \\  Nothing is printed when no problem is found.
    \\  It looks at how pages are used, the layout inside tree pages, the order of
    \\  rowids and the depth of the trees. It does not look at the values in rows, the
    \\  order of index keys, or whether indexes match their tables, so a file without
    \\  problems here can still have rows that dump cannot read.
    \\
    \\exit status
    \\  0  success
    \\  1  check found problems
    \\  2  wrong usage or SQL, or the command could not finish; the reason is on
    \\     stderr
    \\
    \\A shared lock is held while the file is read. Other programs can still read it
    \\but cannot commit changes to it. Changes that are not committed yet are not
    \\shown, and if a program has already begun to put them in the file, the command
    \\fails without waiting.
    \\
    \\A file in WAL mode is read only while no other program has it open. It is locked
    \\completely until the command ends, so other programs cannot even read it. That
    \\takes permission to write to the file, although nothing is written. Without it,
    \\other programs can change the file while it is read, and then dump and query can
    \\print wrong rows and check can report damage that is not there. A warning on
    \\stderr tells when this is possible.
    \\
    \\A file whose latest changes are still in its -wal or -journal file is refused.
    \\
;

const usage =
    \\usage: azito tables <file>
    \\       azito dump [--canonical] <file> <table>
    \\       azito query <file> "<SQL>"
    \\       azito check <file>
    \\       azito --help | --version
    \\
;

/// How the command talks to the outside.
pub const Context = struct {
    gpa: Allocator,
    io: Io,
    /// The directory that file names are relative to.
    dir: Io.Dir,
    /// Where the answer is written.
    out: *Io.Writer,
    /// Where the reason for a failure is written.
    log: *Io.Writer,
};

const Form = enum { plain, canonical };

/// The arguments without the name of the command itself.
const Command = union(enum) {
    help,
    version,
    tables: struct { path: []const u8 },
    dump: struct { path: []const u8, table: []const u8, form: Form },
    query: struct { path: []const u8, sql: []const u8 },
    check: struct { path: []const u8 },

    /// null if they do not match the usage.
    fn parse(args: []const []const u8) ?Command {
        if (args.len == 0) return null;
        const name = args[0];
        const rest = args[1..];
        if (std.mem.eql(u8, name, "--help") and rest.len == 0) return .help;
        if (std.mem.eql(u8, name, "--version") and rest.len == 0) return .version;
        if (std.mem.eql(u8, name, "tables") and rest.len == 1) return .{ .tables = .{ .path = rest[0] } };
        if (std.mem.eql(u8, name, "check") and rest.len == 1) return .{ .check = .{ .path = rest[0] } };
        if (std.mem.eql(u8, name, "query") and rest.len == 2) return .{ .query = .{ .path = rest[0], .sql = rest[1] } };
        if (std.mem.eql(u8, name, "dump")) {
            const is_canonical = rest.len > 0 and std.mem.eql(u8, rest[0], "--canonical");
            const operands = rest[@intFromBool(is_canonical)..];
            if (operands.len != 2) return null;
            return .{ .dump = .{ .path = operands[0], .table = operands[1], .form = if (is_canonical) .canonical else .plain } };
        }
        return null;
    }
};

/// Runs one command and returns its exit code. `args` does not include the name `azito` itself.
/// `error.WriteFailed` means that `out` or `log` could not be written.
pub fn run(context: Context, args: []const []const u8) Io.Writer.Error!u8 {
    const code = try runCommand(context, args);
    try context.out.flush();
    try context.log.flush();
    return code;
}

fn runCommand(context: Context, args: []const []const u8) Io.Writer.Error!u8 {
    const command = Command.parse(args) orelse {
        try context.log.writeAll(usage);
        return exit_failure;
    };
    const path = switch (command) {
        .help => {
            try context.out.writeAll(help);
            return 0;
        },
        .version => {
            try context.out.print("azito {s}\n", .{azito.version});
            return 0;
        },
        inline .tables, .dump, .query, .check => |operands| operands.path,
    };
    var unread_sibling: ?[]const u8 = null;
    const result = runOnFile(context, command, path, &unread_sibling);
    return finish(context, path, result, unread_sibling);
}

/// Writes the reason if the command could not finish. Returns the exit code.
fn finish(context: Context, path: []const u8, result: Error!u8, unread_sibling: ?[]const u8) Io.Writer.Error!u8 {
    return result catch |err| switch (err) {
        error.WriteFailed => |e| return e,
        else => |e| {
            // Output the rows written so far before the reason.
            try context.out.flush();
            try context.log.writeAll("azito: ");
            try writeEscaped(context.log, path);
            if (unread_sibling) |suffix| try context.log.print(": cannot open or read its {s} file", .{suffix});
            try context.log.print(": {s}\n", .{explain(e)});
            return exit_failure;
        },
    };
}

/// Everything that can happen when reading a file.
const Error = azito.Database.OpenError || azito.Database.TableError || azito.Database.CursorError ||
    azito.database.Cursor.Error || azito.Database.QueryError || azito.query.Rows.Error || Io.Writer.Error || error{
    WalInUse,
    /// `error.Unsupported` for a statement. The statement can be the reason too, not only the file.
    UnsupportedStatement,
};

/// If the command ends because a sibling file could not be read, puts its suffix in
/// `unread_sibling`.
fn runOnFile(context: Context, command: Command, path: []const u8, unread_sibling: *?[]const u8) Error!u8 {
    // This only reads, so the clock and random numbers are not used.
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(context.gpa, context.io, context.dir, path, clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();
    return readFile(context, command, file, unread_sibling);
}

/// Takes the lock only once and holds it from the check of the sibling files to the end of reading
/// the main file. If it were released in between, the main file could be read after being rewritten
/// since the check.
fn readFile(context: Context, command: Command, opened: Storage, unread_sibling: *?[]const u8) Error!u8 {
    try opened.lock(.shared);
    // The content that was read is correct even if the release fails. A remaining lock is dropped
    // when `opened` is closed.
    defer opened.unlock(.none) catch {};
    var report: azito.read_start.Report = .{};
    const result = readLocked(context, command, opened, &report);
    unread_sibling.* = report.unread_sibling;
    // Because of a race, the command may even fail to read a file that is not broken, so warn
    // however it ended.
    if (report.may_race_with_wal) {
        try context.out.flush();
        try context.log.writeAll("azito: ");
        switch (command) {
            .help, .version => unreachable, // Handled earlier.
            inline .tables, .dump, .query, .check => |operands| try writeEscaped(context.log, operands.path),
        }
        try context.log.writeAll(": warning: the file is in WAL mode and cannot be opened for writing, so it was not locked; the output is wrong if another program changed the file meanwhile\n");
    }
    return result;
}

/// Checks the sibling files and then writes the answer. Call with the shared lock held.
fn readLocked(context: Context, command: Command, opened: Storage, report: *azito.read_start.Report) Error!u8 {
    try refuseUnfinished(opened, report);
    // In WAL mode, this raises the lock to exclusive.
    _ = azito.read_start.settle(opened, report) catch |err| switch (err) {
        // The code below reads the same header and reports this in the form of each command.
        error.NotADatabase, error.Corrupt => {},
        else => |e| return e,
    };

    // `Database` and the checker also take and release locks and check the sibling files
    // themselves. Both are already done here, so pass a handle that does nothing for locks and
    // reports no sibling files.
    var vtable = opened.vtable.*;
    vtable.lock = keepLock;
    vtable.unlock = keepLock;
    vtable.openSibling = hideSibling;
    const file: Storage = .{ .ptr = opened.ptr, .vtable = &vtable };
    if (command == .check) return printProblems(context, file);
    const db: *azito.Database = try .open(context.gpa, file, .{});
    defer db.close();
    switch (command) {
        .tables => for (try db.entries()) |entry| {
            if (entry.object != .table) continue;
            try writeEscaped(context.out, entry.name);
            try context.out.writeByte('\n');
        },
        .dump => |operands| try printRows(context, try db.table(operands.table), operands.form),
        .query => |operands| printAnswer(context, db, operands.sql) catch |err| return switch (err) {
            error.Unsupported => error.UnsupportedStatement,
            else => |e| e,
        },
        .help, .version, .check => unreachable, // Handled earlier.
    }
    return 0;
}

fn keepLock(_: *anyopaque, _: Storage.LockLevel) Storage.Error!void {}

fn hideSibling(_: *anyopaque, _: []const u8, _: Storage.OpenOptions) Storage.Error!Storage {
    return error.FileNotFound;
}

/// The last bit gives the byte order of the checksums, so it is cleared for the comparison.
const wal_magic = 0x377f0682;
const wal_header_len = 32;

/// Refuses a file whose committed content may differ from what the main file alone gives. Call with
/// the shared lock held. If a sibling file cannot be read, puts its suffix in `report`.
fn refuseUnfinished(file: Storage, report: *azito.read_start.Report) Error!void {
    try azito.read_start.refuseHotJournal(file, report);
    var bytes: [wal_header_len + 1]u8 = undefined;
    const wal = try readWalHead(file, &bytes, report);
    // If there is only a header, nothing has been written yet.
    if (wal.len > wal_header_len and std.mem.readInt(u32, wal[0..4], .big) & ~@as(u32, 1) == wal_magic) return error.WalInUse;
}

/// Reads the start of `-wal`. Returns an empty slice if there is no such file.
fn readWalHead(file: Storage, buffer: []u8, report: *azito.read_start.Report) Storage.Error![]const u8 {
    errdefer report.unread_sibling = "-wal";
    const wal = file.openSibling("-wal", .{}) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => |e| return e,
    };
    defer wal.close();
    return buffer[0..try wal.readAt(buffer, 0)];
}

fn printRows(context: Context, table: azito.database.Table, form: Form) Error!void {
    var cursor = try table.cursor();
    defer cursor.deinit();
    var arena: std.heap.ArenaAllocator = .init(context.gpa);
    defer arena.deinit();
    var found = try cursor.first();
    while (found) : (found = try cursor.next()) try writeRow(&arena, context.out, try cursor.readRow(), form);
}

fn printAnswer(context: Context, db: *azito.Database, sql: []const u8) Error!void {
    var rows = try db.query(sql);
    defer rows.deinit();
    var arena: std.heap.ArenaAllocator = .init(context.gpa);
    defer arena.deinit();
    while (try rows.next()) |row| try writeRow(&arena, context.out, row, .plain);
}

/// Resets `arena` for each value.
fn writeRow(arena: *std.heap.ArenaAllocator, out: *Io.Writer, row: []const Value, form: Form) (Allocator.Error || Io.Writer.Error)!void {
    for (row, 0..) |value, i| {
        if (i > 0) try out.writeByte('\t');
        _ = arena.reset(.{ .retain_with_limit = 64 * 1024 }); // It can still be used even if nothing could be retained.
        try writeValue(arena.allocator(), out, value, form);
    }
    try out.writeByte('\n');
}

fn writeValue(arena: Allocator, out: *Io.Writer, value: Value, form: Form) (Allocator.Error || Io.Writer.Error)!void {
    switch (form) {
        .plain => switch (value) {
            .null => try out.writeAll("\\N"),
            .integer => |integer| try out.print("{d}", .{integer}),
            .real => |real| try out.writeAll(try azito.real_text.format(arena, real)),
            .text => |text| try writeEscaped(out, try text.toUtf8(arena)),
            .blob => |bytes| try out.print("x'{X}'", .{bytes}),
        },
        .canonical => switch (value) {
            .null => try out.writeAll("null"),
            .integer => |integer| try out.print("integer:{d}", .{integer}),
            .real => |real| try out.print("real:{X:0>16}", .{@as(u64, @bitCast(real))}),
            .text => |text| {
                try out.writeAll("text:");
                try writeEscaped(out, try text.toUtf8(arena));
            },
            .blob => |bytes| try out.print("blob:{X}", .{bytes}),
        },
    }
}

/// Writes text without newlines or tabs that can be converted back. The form is described in
/// `help`.
fn writeEscaped(out: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    var start: usize = 0; // The start of the part not written yet.
    var i: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (byte >= 0x80) {
            if (validLen(bytes[i..])) |len| {
                i += len;
                continue;
            }
        } else if (!std.ascii.isControl(byte) and byte != '\\') {
            i += 1;
            continue;
        }
        try out.writeAll(bytes[start..i]);
        switch (byte) {
            '\\' => try out.writeAll("\\\\"),
            '\t' => try out.writeAll("\\t"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            else => try out.print("\\x{X:0>2}", .{byte}),
        }
        i += 1;
        start = i;
    }
    try out.writeAll(bytes[start..]);
}

/// The length in UTF-8 of the first character. null if the bytes do not start with a valid
/// character.
fn validLen(bytes: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (len > bytes.len) return null;
    _ = std.unicode.utf8Decode(bytes[0..len]) catch return null;
    return len;
}

fn printProblems(context: Context, file: Storage) Error!u8 {
    // `file` does nothing for locks, so a possible race cannot be noticed here. `readFile` reports
    // the one from when it took the lock.
    var report: azito.read_start.Report = .{};
    const problems = try azito.check.check(context.gpa, file, &report);
    defer context.gpa.free(problems);
    for (problems) |problem| {
        try context.out.print("page {d}: {t}: {s}\n", .{ problem.page, problem.kind, meaning(problem.kind) });
    }
    return if (problems.len == 0) 0 else exit_problems;
}

fn meaning(kind: Kind) []const u8 {
    return switch (kind) {
        .header => "the file header cannot be read, so nothing else was checked",
        .page_count => "the header counts more pages than the file has",
        .truncated => "the file ends before the end of this page",
        .bad_reference => "this page refers to a page that cannot be used",
        .used_twice => "this page is used from more than one place",
        .unused => "nothing uses this page",
        .tree_page => "part of this tree page cannot be read, or the page must not be where it is in its tree",
        .schema_row => "a schema row on this page has no readable root page",
        .overflow_length => "the overflow chain does not end here as the payload length says",
        .freelist_trunk => "this freelist trunk counts more leaves than fit in a page",
        .freelist_count => "the header's count of free pages is wrong",
        .pointer_map => "the pointer map entry of this page does not match its use",
        .block_overlap => "cells or free blocks overlap in this page",
        .fragment_count => "the count of fragmented free bytes in this page is wrong",
        .fragment_limit => "this page has more than 60 fragmented free bytes",
        .freeblock_order => "the free blocks of this page are out of order or too close",
        .rowid_order => "the rowids of this page are out of order or out of range",
        .leaf_depth => "the leaves below this page are at different depths",
    };
}

fn explain(err: Error) []const u8 {
    return switch (err) {
        error.WriteFailed => unreachable, // The caller handles this earlier.
        error.FileNotFound => "no such file",
        error.IsDir => "is a directory",
        error.AccessDenied => "permission denied",
        error.InputOutput => "input/output error",
        error.OutOfMemory => "out of memory",
        error.NotADatabase => "not an SQLite database",
        error.Corrupt => "the database is damaged; azito check may show where",
        error.Unsupported => "this file or table uses a feature that azito cannot read yet",
        error.UnsupportedStatement => "azito cannot answer this statement yet; azito --help tells what is not supported",
        error.Syntax => "syntax error in the SQL",
        error.Unreadable => "the SQL has a quote that is not closed, or a character or number that cannot be read",
        error.NotOneStatement => "the SQL must be exactly one statement",
        error.TooDeep => "the expressions in the SQL are nested too deeply",
        error.StatementTooLong => "the SQL is longer than 1000000 bytes",
        error.StatementTooLarge => "the SQL is too large with every name of a column of the answer replaced by its expression",
        error.TooManyColumns => "the answer, the ORDER BY, or the GROUP BY has more than 2000 columns",
        error.TooManySelects => "the SQL combines more than 500 SELECTs",
        error.ColumnCountMismatch => "the SELECTs that are combined do not all have the same number of columns",
        error.UnmatchedOrderTerm => "a term of the ORDER BY is not a column of any of the SELECTs that are combined",
        error.TooManyAggregates => "the SQL has too many aggregate functions",
        error.VariableOutOfRange => "the variables in the SQL can only have the numbers from 1 to 32766",
        error.NoSuchTable, error.UnknownTable => "no such table",
        error.UnknownColumn => "no such column",
        error.AmbiguousColumn => "more than one table has a column with this name",
        error.UnknownJoinColumn => "a column after USING is not in the tables on both sides",
        error.TableNotJoinedYet => "an ON uses a table that comes after it",
        error.TooManyTables => "the SQL has more than 64 tables",
        error.UnknownFunction => "no such function",
        error.UnknownIndex => "no such index",
        error.UnknownCollation => "no such collation",
        error.MissingTable => "SELECT * needs a table after FROM",
        error.MisusedAlias, error.MisusedAggregate => "an aggregate function is used where there can be none",
        error.MisusedHaving => "HAVING needs a GROUP BY, or an aggregate function in the answer",
        error.OutOfRange => "a number in ORDER BY or GROUP BY is not that of a column of the answer",
        error.WrongArgumentCount => "a function has the wrong number of arguments",
        error.HexTooBig => "a hexadecimal number in the SQL does not fit in 64 bits",
        error.DatatypeMismatch => "the value of LIMIT or OFFSET is not an integer",
        error.IntegerOverflow => "the result of a function does not fit in a 64-bit integer",
        error.TooBig => "a computed text or blob, or all that has to be kept in memory for the answer, is too big",
        error.PatternTooLong => "a LIKE or GLOB pattern is too long",
        error.InvalidEscape => "the text after ESCAPE must be a single character",
        error.HotJournal => "an unfinished write is left in the -journal file; open the database with sqlite3 and read from it to undo the write, for example with PRAGMA schema_version",
        error.WalMode => "another program has the file open in WAL mode, or its -wal file is not empty; close that program, or run PRAGMA wal_checkpoint(TRUNCATE) with sqlite3 first",
        error.WalInUse => "changes are left in the -wal file; run PRAGMA wal_checkpoint(TRUNCATE) with sqlite3 first",
        error.SchemaChanged => "another program changed the tables while the file was read; try again",
        error.Busy => "another program is writing to the file; try again later",
        error.UnsupportedFilesystem => "the file is on an AFP, SMB or WebDAV volume, where azito cannot rely on file locks; copy it to a local disk",
        error.NoSpaceLeft, error.FileTooBig, error.InvalidSuffix, error.CacheFull => |e| @errorName(e),
    };
}

test "cli: arguments that do not fit the usage are refused" {
    for ([_][]const []const u8{
        &.{},
        &.{"rows"},
        &.{""},
        &.{ "--version", "x" },
        &.{ "--help", "x" },
        &.{"tables"},
        &.{ "tables", "a.db", "t" },
        &.{"dump"},
        &.{ "dump", "a.db" },
        &.{ "dump", "--canonical", "a.db" },
        &.{ "dump", "a.db", "t", "--canonical" },
        &.{"check"},
        &.{ "check", "a.db", "b.db" },
    }) |args| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        const context: Context = .{ .gpa = testing.allocator, .io = testing.io, .dir = .cwd(), .out = &out.writer, .log = &log.writer };
        try testing.expectEqual(exit_failure, try run(context, args));
        try testing.expectEqualStrings("", out.written());
        try testing.expectEqualStrings(usage, log.written());
    }
}

test "cli: query takes a file and one text of SQL" {
    for ([_][]const []const u8{
        &.{"query"},
        &.{ "query", "a.db" },
        &.{ "query", "a.db", "SELECT", "1" },
        &.{ "query", "--canonical", "a.db", "SELECT 1" },
    }) |args| try testing.expectEqual(null, Command.parse(args));
    const command = Command.parse(&.{ "query", "a.db", "SELECT 1" }).?;
    try testing.expectEqualStrings("a.db", command.query.path);
    try testing.expectEqualStrings("SELECT 1", command.query.sql);
}

/// Checks that `value` written in `form` gives the text `expected`.
fn expectValue(expected: []const u8, value: Value, form: Form) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try writeValue(arena.allocator(), &out.writer, value, form);
    try testing.expectEqualStrings(expected, out.written());
}

test "cli: every type of value has its form" {
    for ([_]struct { Value, []const u8, []const u8 }{
        .{ .null, "\\N", "null" },
        .{ .{ .integer = std.math.minInt(i64) }, "-9223372036854775808", "integer:-9223372036854775808" },
        .{ .{ .real = 1 }, "1.0", "real:3FF0000000000000" },
        .{ .{ .real = -std.math.inf(f64) }, "-Inf", "real:FFF0000000000000" },
        .{ .{ .real = std.math.floatTrueMin(f64) }, "4.9406564584124654e-324", "real:0000000000000001" },
        .{ .{ .blob = "" }, "x''", "blob:" },
        .{ .{ .blob = "\x00\n\xff" }, "x'000AFF'", "blob:000AFF" },
        .{ .{ .text = .{ .bytes = "", .encoding = .utf8 } }, "", "text:" },
        // Text that looks the same as the mark for NULL can still be told apart.
        .{ .{ .text = .{ .bytes = "\\N", .encoding = .utf8 } }, "\\\\N", "text:\\\\N" },
    }) |case| {
        try expectValue(case[1], case[0], .plain);
        try expectValue(case[2], case[0], .canonical);
    }
}

test "cli: the same text gives the same bytes in every encoding" {
    for ([_]Value{
        .{ .text = .{ .bytes = "a\t\u{8868}", .encoding = .utf8 } },
        .{ .text = .{ .bytes = "a\x00\t\x00\x68\x88", .encoding = .utf16le } },
        .{ .text = .{ .bytes = "\x00a\x00\t\x88\x68", .encoding = .utf16be } },
    }) |value| {
        try expectValue("a\\t\u{8868}", value, .plain);
        try expectValue("text:a\\t\u{8868}", value, .canonical);
    }
}

test "cli: text always stays on one line and keeps broken bytes" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "a\tb\nc\rd\\e", "a\\tb\\nc\\rd\\\\e" },
        .{ "\x00\x1b[31m\x7f", "\\x00\\x1B[31m\\x7F" },
        .{ "\u{80}\u{7ff}\u{800}\u{ffff}\u{10000}\u{10ffff}", "\u{80}\u{7ff}\u{800}\u{ffff}\u{10000}\u{10ffff}" },
        // A lone continuation byte, a character cut short, an overlong form, a surrogate, and a
        // value out of range.
        .{ "\x80a", "\\x80a" },
        .{ "\u{3042}\xe3\x81", "\u{3042}\\xE3\\x81" },
        .{ "\xc0\x80", "\\xC0\\x80" },
        .{ "\xed\xa0\x80", "\\xED\\xA0\\x80" },
        .{ "\xf5\x80\x80\x80", "\\xF5\\x80\\x80\\x80" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeEscaped(&out.writer, case[0]);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

test "cli: output that cannot be written is an error" {
    var buffer: [16]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    const context: Context = .{ .gpa = testing.allocator, .io = testing.io, .dir = .cwd(), .out = &out, .log = &log.writer };
    try testing.expectError(error.WriteFailed, run(context, &.{ "dump", "test/fixtures/reserved-0.db", "values" }));
}

/// A fixture in memory that records the order in which the command uses the handle. Only one can be
/// used at a time.
const Watched = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: azito.MemStorage,
    raw: Storage,
    vtable: Storage.VTable,

    const Event = enum { lock, unlock, journal, wal, reserved, read };

    var inner: *const Storage.VTable = undefined;
    /// The same event several times in a row is recorded once.
    var events: std.ArrayList(Event) = undefined;
    /// Whether to answer that another connection holds the RESERVED lock.
    var is_reserved: bool = undefined;
    /// The answer when the exclusive lock is requested.
    var exclusive_answer: Storage.Error!void = undefined;
    /// The suffix of the sibling file that cannot be opened.
    var denied_sibling: ?[]const u8 = undefined;
    /// What happens to the connection that was writing when the RESERVED lock is checked.
    var writer: enum {
        stays,
        /// It stopped writing and deleted its journal.
        rolls_back,
        /// It stopped writing, and right away another connection started to write with a new
        /// journal.
        hands_over,
    } = undefined;

    fn init(self: *Watched) !void {
        const bytes = try Io.Dir.cwd().readFileAlloc(testing.io, "test/fixtures/reserved-0.db", testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(bytes);
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.raw = try self.mem.open();
        errdefer self.raw.close();
        try self.raw.writeAt(bytes, 0);
        inner = self.raw.vtable;
        self.vtable = inner.*;
        self.vtable.lock = lock;
        self.vtable.unlock = unlock;
        self.vtable.isReserved = isReserved;
        self.vtable.openSibling = openSibling;
        self.vtable.readAt = readAt;
        events = .empty;
        is_reserved = false;
        exclusive_answer = {};
        denied_sibling = null;
        writer = .stays;
    }

    fn deinit(self: *Watched) void {
        events.deinit(testing.allocator);
        self.raw.close();
        self.mem.deinit();
    }

    /// Creates a journal that starts with the magic, the record count, and a random number that
    /// changes with every write.
    fn writeJournal(file: Storage, nonce: *const [4]u8) Storage.Error!void {
        const journal = try file.openSibling("-journal", .{ .create = true });
        defer journal.close();
        try journal.writeAt("\xd9\xd5\x05\xf9\x20\xa1\x63\xd7\xff\xff\xff\xff", 0);
        try journal.writeAt(nonce, 12);
    }

    /// Runs a command, checks that the events equal `expected`, and returns its answer.
    fn expectEvents(self: *Watched, args: []const []const u8, expected: []const Event) !Error!u8 {
        var out: Io.Writer.Discarding = .init(&.{});
        var log: Io.Writer.Discarding = .init(&.{});
        const context: Context = .{ .gpa = testing.allocator, .io = testing.io, .dir = .cwd(), .out = &out.writer, .log = &log.writer };
        var unread_sibling: ?[]const u8 = null;
        events.clearRetainingCapacity();
        const result = readFile(context, Command.parse(args).?, .{ .ptr = self.raw.ptr, .vtable = &self.vtable }, &unread_sibling);
        try testing.expectEqualSlices(Event, expected, events.items);
        return result;
    }

    /// Runs a command on a file named `db` and checks the exit code and stderr.
    fn expectLog(self: *Watched, args: []const []const u8, code: u8, expected: []const u8) !void {
        errdefer std.debug.print("{s}\n", .{args[0]});
        var out: Io.Writer.Discarding = .init(&.{});
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        const context: Context = .{ .gpa = testing.allocator, .io = testing.io, .dir = .cwd(), .out = &out.writer, .log = &log.writer };
        var unread_sibling: ?[]const u8 = null;
        const result = readFile(context, Command.parse(args).?, .{ .ptr = self.raw.ptr, .vtable = &self.vtable }, &unread_sibling);
        try testing.expectEqual(code, try finish(context, "db", result, unread_sibling));
        try testing.expectEqualStrings(expected, log.written());
    }

    fn add(event: Event) Storage.Error!void {
        if (events.getLastOrNull() != event) try events.append(testing.allocator, event);
    }

    fn lock(ptr: *anyopaque, level: Storage.LockLevel) Storage.Error!void {
        try add(.lock);
        if (level == .exclusive) try exclusive_answer;
        return inner.lock(ptr, level);
    }

    fn unlock(ptr: *anyopaque, level: Storage.LockLevel) Storage.Error!void {
        try add(.unlock);
        return inner.unlock(ptr, level);
    }

    fn isReserved(ptr: *anyopaque) Storage.Error!bool {
        try add(.reserved);
        if (writer != .stays) try inner.deleteSibling(ptr, "-journal");
        if (writer == .hands_over) try writeJournal(.{ .ptr = ptr, .vtable = inner }, "new!");
        return is_reserved;
    }

    fn openSibling(ptr: *anyopaque, suffix: []const u8, options: Storage.OpenOptions) Storage.Error!Storage {
        try add(if (std.mem.eql(u8, suffix, "-journal")) .journal else .wal);
        if (denied_sibling) |denied| if (std.mem.eql(u8, suffix, denied)) return error.AccessDenied;
        return inner.openSibling(ptr, suffix, options);
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Storage.Error!usize {
        try add(.read);
        return inner.readAt(ptr, buffer, offset);
    }
};

test "cli: every command looks for unfinished writes and reads the file under one lock" {
    var watched: Watched = undefined;
    try watched.init();
    defer watched.deinit();
    for ([_][]const []const u8{ &.{ "tables", "db" }, &.{ "dump", "db", "people" }, &.{ "check", "db" } }) |args| {
        errdefer std.debug.print("{s}\n", .{args[0]});
        try testing.expectEqual(0, try try watched.expectEvents(args, &.{ .lock, .journal, .wal, .read, .unlock }));
    }
}

test "cli: a journal means a readable file while its writer is there, and an unfinished write after that" {
    var watched: Watched = undefined;
    try watched.init();
    defer watched.deinit();
    const args = [_][]const u8{ "dump", "db", "people" };
    try Watched.writeJournal(watched.raw, "old!");
    Watched.is_reserved = true;
    try testing.expectEqual(0, try try watched.expectEvents(&args, &.{ .lock, .journal, .reserved, .wal, .read, .unlock }));
    Watched.is_reserved = false;
    try testing.expectError(error.HotJournal, try watched.expectEvents(&args, &.{ .lock, .journal, .reserved, .journal, .unlock }));
    // During the check, another connection took over and started to write. The second look sees its
    // half-written journal.
    Watched.writer = .hands_over;
    try testing.expectError(error.Busy, try watched.expectEvents(&args, &.{ .lock, .journal, .reserved, .journal, .unlock }));
    // During the check, the connection that stopped writing cleaned up its journal.
    Watched.writer = .rolls_back;
    try testing.expectEqual(0, try try watched.expectEvents(&args, &.{ .lock, .journal, .reserved, .journal, .wal, .read, .unlock }));
}

test "cli: a WAL file read without the exclusive lock is warned about, however the command ends" {
    var watched: Watched = undefined;
    try watched.init();
    defer watched.deinit();
    try watched.raw.writeAt(&.{ 2, 2 }, 18);
    const warning = "azito: db: warning: the file is in WAL mode and cannot be opened for writing, so it was not locked; the output is wrong if another program changed the file meanwhile\n";
    const damaged = "azito: db: the database is damaged; azito check may show where\n";
    const tables = [_][]const u8{ "tables", "db" };
    const dump = [_][]const u8{ "dump", "db", "empty" };
    const check = [_][]const u8{ "check", "db" };
    for ([_]struct { Storage.Error!void, []const u8 }{ .{ {}, "" }, .{ error.AccessDenied, warning } }) |case| {
        Watched.exclusive_answer = case[0];
        for ([_][]const []const u8{ &tables, &dump, &check }) |args| try watched.expectLog(args, 0, case[1]);
    }
    try watched.expectLog(&.{ "dump", "db", "none" }, exit_failure, warning ++ "azito: db: no such table\n");

    // The page kind of the root of the table `empty`.
    try watched.raw.writeAt(&.{0}, 3 * 4096);
    try watched.expectLog(&dump, exit_failure, warning ++ damaged);
    try watched.expectLog(&check, exit_problems, warning);
    // The page kind of the page with the list.
    try watched.raw.writeAt(&.{0}, azito.header.len);
    try watched.expectLog(&tables, exit_failure, warning ++ damaged);
}

test "cli: a neighbor that may not be opened is named, whichever it is" {
    var watched: Watched = undefined;
    try watched.init();
    defer watched.deinit();
    try watched.raw.writeAt(&.{ 2, 2 }, 18);
    inline for (.{ "-journal", "-wal", "-shm" }) |suffix| {
        Watched.denied_sibling = suffix;
        for ([_][]const []const u8{ &.{ "tables", "db" }, &.{ "dump", "db", "empty" }, &.{ "check", "db" } }) |args| {
            try watched.expectLog(args, exit_failure, "azito: db: cannot open or read its " ++ suffix ++ " file: permission denied\n");
        }
    }
}

test "cli: query looks for unfinished writes and reads the file under one lock" {
    var watched: Watched = undefined;
    try watched.init();
    defer watched.deinit();
    for ([_][]const u8{ "SELECT * FROM people", "SELECT 1" }) |sql| {
        try testing.expectEqual(0, try try watched.expectEvents(&.{ "query", "db", sql }, &.{ .lock, .journal, .wal, .read, .unlock }));
    }
    try testing.expectError(error.Syntax, try watched.expectEvents(&.{ "query", "db", "SELECT" }, &.{ .lock, .journal, .wal, .read, .unlock }));
    try Watched.writeJournal(watched.raw, "old!");
    try testing.expectError(error.HotJournal, try watched.expectEvents(&.{ "query", "db", "SELECT 1" }, &.{ .lock, .journal, .reserved, .journal, .unlock }));
}

test "cli: query warns about a WAL file read without the exclusive lock, however it ends" {
    var watched: Watched = undefined;
    try watched.init();
    defer watched.deinit();
    try watched.raw.writeAt(&.{ 2, 2 }, 18);
    Watched.exclusive_answer = error.AccessDenied;
    const warning = "azito: db: warning: the file is in WAL mode and cannot be opened for writing, so it was not locked; the output is wrong if another program changed the file meanwhile\n";
    try watched.expectLog(&.{ "query", "db", "SELECT * FROM people" }, 0, warning);
    try watched.expectLog(&.{ "query", "db", "SELECT nope FROM people" }, exit_failure, warning ++ "azito: db: no such column\n");
}

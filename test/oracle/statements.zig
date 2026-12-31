//! Runs a list of SQL statements in one sqlite3 process, and returns the answer of each statement.
//!
//! The statements go in on standard input, because sqlite3 stops at the first refusal when it gets them as arguments.
//! After each statement, sqlite3 writes a mark to stdout and to stderr. The marks divide the rows and the messages by statement.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dump = @import("dump.zig");
const Sqlite3 = @import("sqlite3.zig").Sqlite3;
const Workspace = @import("workspace.zig").Workspace;
const writeValue = @import("compare_tests.zig").writeValue;

pub const Statement = struct {
    /// The SQL without a `;` at the end.
    sql: []const u8,
    /// How many columns each row has. Only `SELECT`, `VALUES`, and a `WITH` that leads to one of them can have rows.
    /// Zero is for a statement without rows, such as `CREATE TABLE`. Its SQL may contain `;`, so it can also be several statements.
    columns: usize,
    /// The values of its variables. Any other variable is NULL.
    parameters: []const Parameter = &.{},
};

pub const Parameter = struct {
    /// The name of the variable, or `?` and its number if it has none.
    name: []const u8,
    value: @import("azito").record.Value,
};

pub const Value = union(enum) {
    null,
    integer: i64,
    /// The bits of the IEEE 754 number, so that 0.0 and -0.0 differ when compared.
    real: u64,
    /// Bytes in the encoding of the database.
    text: []const u8,
    blob: []const u8,
};

pub const Answer = struct {
    /// The rows that came out, in order. A statement can be refused after some rows.
    rows: []const []const Value,
    /// The message of sqlite3 if it refused the statement. It can quote the SQL that `writeQuery` puts around the statement.
    refusal: ?[]const u8,
};

/// The name of the common table expression that holds the rows of a statement.
const wrapper = "azito_answer";
/// The line that ends each statement. The number of the statement follows.
const mark = "azito-end-of-statement-";

/// Runs `statements` in order on `database`, in one process and on one connection. Returns one answer for each statement.
///
/// A refusal by sqlite3 is an answer, not an error. It is an error if a statement cannot be passed on unchanged, if it has
/// another number of columns than it says, or if the output cannot be divided. Then the reason is written to `log`.
///
/// The value of a column is evaluated more than once, so the answer of something like `random()` has no meaning.
pub fn run(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, statements: []const Statement, log: *Io.Writer) ![]const Answer {
    const input = "statements.sql";
    var script: Io.Writer.Allocating = .init(arena);
    // `Sqlite3.run` asks sqlite3 to stop at the first refusal.
    try script.writer.writeAll(".bail off\n");
    const forms = try arena.alloc(Form, statements.len);
    var has_parameters = false;
    var had_parameters = false;
    for (statements, forms, 0..) |statement, *form, i| {
        form.* = chooseForm(statement) catch |err| {
            try log.print("statement {d} cannot be passed to sqlite3 ({t}): {s}\n", .{ i, err, statement.sql });
            return err;
        };
        if (has_parameters) try script.writer.writeAll(".parameter clear\n");
        has_parameters = statement.parameters.len > 0;
        had_parameters = had_parameters or has_parameters;
        // `.parameter set` would take some of the text for options.
        if (has_parameters) try script.writer.writeAll(".parameter init\n");
        for (statement.parameters) |parameter| {
            try script.writer.print("INSERT INTO temp.sqlite_parameters VALUES ('{s}', ", .{parameter.name});
            try writeValue(&script.writer, parameter.value);
            try script.writer.writeAll(");\n");
        }
        switch (form.*) {
            .query => try writeQuery(arena, &script.writer, statement),
            .as_is => try script.writer.print("{s}\n;\n", .{statement.sql}),
            .file => {
                const name = try std.fmt.allocPrint(arena, "statement-{d}.sql", .{i});
                try workspace.dir.writeFile(workspace.io, .{ .sub_path = name, .data = statement.sql });
                try script.writer.print(".read {s}\n", .{name});
            },
        }
        try script.writer.print(".print {0s}{1d}\n.output stderr\n.print {0s}{1d}\n.output\n", .{ mark, i });
    }
    try workspace.dir.writeFile(workspace.io, .{ .sub_path = input, .data = script.written() });

    const result = sqlite3.run(workspace, database, &.{}, .{ .stdin = input }) catch |err| {
        try log.print("cannot run sqlite3 on {s}: {t}\n", .{ database, err });
        return err;
    };
    defer result.deinit(workspace.gpa);

    var stdout: []const u8 = try arena.dupe(u8, result.stdout);
    var stderr: []const u8 = try arena.dupe(u8, result.stderr);
    const answers = try arena.alloc(Answer, statements.len);
    var refused = false;
    for (answers, statements, forms, 0..) |*answer, statement, form, i| {
        const rows = takeUntilMark(&stdout, i);
        const message = takeUntilMark(&stderr, i);
        if (rows == null or message == null) {
            try log.print("sqlite3 ({f}) did not reach the end of statement {d}: {s}\n{s}{s}\n", .{ result.term, i, statement.sql, stdout, stderr });
            return error.MissingMark;
        }
        // This refusal is about the SQL that `writeQuery` added, not about the statement.
        if (std.mem.find(u8, message.?, "table " ++ wrapper ++ " has ") != null) {
            try log.print("statement {d} does not have {d} columns: {s}\n{s}", .{ i, statement.columns, statement.sql, message.? });
            return error.WrongColumnCount;
        }
        // Without the SQL of `writeQuery`, a row is not in the form that `parseRows` reads, even if it looks like it.
        const columns = if (form == .query) statement.columns else 0;
        answer.* = .{
            .rows = parseRows(arena, rows.?, columns) catch |err| {
                try log.print("cannot read the rows of statement {d}: {s}\n{s}", .{ i, statement.sql, rows.? });
                return err;
            },
            .refusal = if (message.?.len == 0) null else std.mem.trimEnd(u8, message.?, "\n"),
        };
        refused = refused or answer.refusal != null;
    }
    // sqlite3 ends with 1 if it refused anything. Any other failure belongs to no statement.
    const expected: std.process.Child.Term = .{ .exited = @intFromBool(refused) };
    // After a `.parameter` that worked, some versions end with 1 too.
    const is_expected = std.meta.eql(expected, result.term) or (had_parameters and std.meta.eql(std.process.Child.Term{ .exited = 1 }, result.term));
    if (stdout.len > 0 or stderr.len > 0 or !is_expected) {
        try log.print("sqlite3 failed after the last statement ({f}): {s}{s}\n", .{ result.term, stdout, stderr });
        return error.Sqlite3Failed;
    }
    return answers;
}

/// How a statement is written to standard input.
const Form = enum {
    /// Inside the SQL of `writeQuery`.
    query,
    /// Without any SQL around it. If rows come out anyway, `parseRows` fails.
    as_is,
    /// In a file of its own, without any SQL around it. An open quote would take in all the statements after it, but it ends with the file.
    file,
};

/// Finds where quotes and comments end, and whether the statement is a query. Everything else about the SQL is left to sqlite3.
fn chooseForm(statement: Statement) !Form {
    const sql = statement.sql;
    // When sqlite3 reads a line, it stops at a NUL, and drops the CR of a CRLF.
    if (std.mem.findScalar(u8, sql, 0) != null) return error.NulInSql;
    if (std.mem.find(u8, sql, "\r\n") != null) return error.CrlfInSql;

    // The word that says what the statement does. It is empty if the SQL does not start with a word.
    var verb: ?[]const u8 = null;
    var after_parentheses = false;
    var depth: usize = 0;
    var balanced = true;
    var open_quote = false;
    var i: usize = 0;
    while (i < sql.len) {
        const rest = sql[i..];
        // Depending on its version, sqlite3 can take such a line as a `;`, unless it is inside a quote or a comment.
        if (i == 0 or sql[i - 1] == '\n') {
            const line = std.mem.trim(u8, rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len], &std.ascii.whitespace);
            if (std.mem.eql(u8, line, "/") or std.ascii.eqlIgnoreCase(line, "go")) return error.TerminatorLineInSql;
        }
        if (std.mem.startsWith(u8, rest, "--")) {
            i += std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "/*")) {
            // sqlite3 allows this, but the comment would take in all the statements after it.
            const len = std.mem.find(u8, rest[2..], "*/") orelse return error.OpenComment;
            i += 2 + len + 2;
            continue;
        }
        if (std.mem.findScalar(u8, " \t\n\r\x0c", rest[0]) != null) {
            i += 1;
            continue;
        }
        const word = rest[0..wordLen(rest)];
        // After `WITH`, the verb is the word that follows the parentheses of the last common table expression.
        const follows_with = after_parentheses and std.ascii.eqlIgnoreCase(verb.?, "WITH") and !std.ascii.eqlIgnoreCase(word, "AS");
        if (verb == null or (follows_with and word.len > 0)) verb = word;
        after_parentheses = false;
        if (word.len > 0) {
            i += word.len;
            continue;
        }
        i += 1;
        switch (rest[0]) {
            '\'', '"', '`', '[' => |quote| {
                const len = std.mem.findScalar(u8, rest[1..], if (quote == '[') ']' else quote) orelse {
                    open_quote = true;
                    break;
                };
                i += len + 1;
            },
            '(' => depth += 1,
            ')' => if (depth == 0) {
                balanced = false;
            } else {
                depth -= 1;
                after_parentheses = depth == 0;
            },
            // Inside other SQL this would be a syntax error, which would look like a refusal.
            ';' => if (statement.columns > 0) return error.SemicolonInQuery,
            else => {},
        }
    }

    // With unbalanced parentheses, a statement could reach out of the SQL around it. sqlite3 refuses it as it is.
    if (!open_quote and balanced and depth == 0 and statement.columns > 0) {
        // Around anything else, such as a `WITH` that leads to `INSERT`, the SQL of `writeQuery` would be a syntax error.
        for ([_][]const u8{ "SELECT", "VALUES" }) |keyword| {
            if (std.ascii.eqlIgnoreCase(verb orelse "", keyword)) return .query;
        }
    }
    // sqlite3 runs such a line as a dot-command, or skips it, if no SQL comes before it.
    var lines = std.mem.splitScalar(u8, sql, '\n');
    while (lines.next()) |line| {
        if (line.len > 0 and (line[0] == '.' or line[0] == '#')) return error.DotCommandInSql;
    }
    return if (open_quote) .file else .as_is;
}

/// The length of the name, keyword or number at the start of `text`. Zero if there is none.
fn wordLen(text: []const u8) usize {
    for (text, 0..) |byte, i| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '$', 0x80...0xff => {},
        else => return i,
    };
    return text.len;
}

/// Writes SQL that runs a query and turns each value into the form of `dump.writeValueSql`.
/// The rows still come out one by one, so those before a refusal are not lost.
fn writeQuery(arena: Allocator, writer: *Io.Writer, statement: Statement) !void {
    try writer.writeAll("WITH " ++ wrapper ++ "(");
    for (0..statement.columns) |i| try writer.print("{s}c{d}", .{ if (i == 0) "" else ", ", i });
    // The newline before the `)` ends a comment at the end of the statement.
    try writer.print(") AS (\n{s}\n)\nSELECT ", .{statement.sql});
    for (0..statement.columns) |i| {
        if (i > 0) try writer.writeAll(", ");
        try dump.writeValueSql(writer, try std.fmt.allocPrint(arena, "c{d}", .{i}));
    }
    try writer.writeAll("\nFROM " ++ wrapper ++ "\n;\n");
}

/// Takes the text before the mark of statement `index`, and the mark. Returns null if the next mark is not that one.
fn takeUntilMark(rest: *[]const u8, index: usize) ?[]const u8 {
    const text = rest.*;
    const start = std.mem.find(u8, text, mark) orelse return null;
    const number = text[start + mark.len ..];
    const end = std.mem.findScalar(u8, number, '\n') orelse return null;
    if ((std.fmt.parseInt(usize, number[0..end], 10) catch return null) != index) return null;
    rest.* = number[end + 1 ..];
    return text[0..start];
}

fn parseRows(arena: Allocator, text: []const u8, columns: usize) ![]const []const Value {
    var rows: std.ArrayList([]const Value) = .empty;
    var rest = text;
    while (rest.len > 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse return error.UnexpectedOutput;
        const row = try arena.alloc(Value, columns);
        var fields = std.mem.splitScalar(u8, rest[0..end], '|');
        for (row) |*value| value.* = try parseValue(arena, fields.next() orelse return error.UnexpectedOutput);
        // With no columns, even an empty line is a row that should not be there.
        if (columns == 0 or fields.next() != null) return error.UnexpectedOutput;
        try rows.append(arena, row);
        rest = rest[end + 1 ..];
    }
    return rows.items;
}

/// Reads a value in the form of `dump.writeValueSql`.
fn parseValue(arena: Allocator, field: []const u8) !Value {
    if (std.mem.eql(u8, field, "null")) return .null;
    const colon = std.mem.findScalar(u8, field, ':') orelse return error.UnexpectedOutput;
    const content = field[colon + 1 ..];
    const kind = std.meta.stringToEnum(std.meta.Tag(Value), field[0..colon]) orelse return error.UnexpectedOutput;
    switch (kind) {
        .null => return error.UnexpectedOutput,
        .integer => return .{ .integer = std.fmt.parseInt(i64, content, 10) catch return error.UnexpectedOutput },
        .real => {
            if (content.len != 16) return error.UnexpectedOutput;
            return .{ .real = std.fmt.parseInt(u64, content, 16) catch return error.UnexpectedOutput };
        },
        .text => return .{ .text = try parseHex(arena, content) },
        .blob => return .{ .blob = try parseHex(arena, content) },
    }
}

fn parseHex(arena: Allocator, digits: []const u8) ![]const u8 {
    if (digits.len % 2 != 0) return error.UnexpectedOutput;
    const bytes = try arena.alloc(u8, digits.len / 2);
    return std.fmt.hexToBytes(bytes, digits) catch error.UnexpectedOutput;
}

//! Makes `CREATE TABLE` and `CREATE INDEX` statements, written in many ways, from a seed number. They test the parts that read SQL statements.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The ways of writing that appear.
pub const Style = enum {
    quoted_name,
    comment,
    constraint,
    type_name,
    integer_primary_key,
    without_rowid,
    strict,
    autoincrement,
    default,
    generated,
    collate,
    special_index,
};

/// The ways of writing in more detail.
pub const Form = enum {
    name_double_quote,
    name_single_quote,
    name_backtick,
    name_bracket,
    comment_line,
    comment_block,
    not_null,
    unique,
    check,
    /// `FOREIGN KEY` as a table constraint.
    foreign_key,
    /// `REFERENCES` as a column constraint.
    references,
    primary_key,
    type_integer,
    type_text,
    type_blob,
    type_real,
    type_numeric,
    /// `INTEGER PRIMARY KEY` as a column constraint, with or without `ASC`.
    integer_primary_key,
    /// `INTEGER PRIMARY KEY DESC` as a column constraint.
    integer_primary_key_desc,
    /// `INT PRIMARY KEY` as a column constraint, with or without a sort order.
    int_primary_key,
    /// `PRIMARY KEY` as a table constraint on a single `INTEGER` column, with or without a sort order.
    integer_table_primary_key,
    without_rowid,
    strict,
    autoincrement,
    default,
    generated,
    collate,
    partial_index,
    expression_index,

    pub fn style(self: Form) Style {
        return switch (self) {
            .name_double_quote, .name_single_quote, .name_backtick, .name_bracket => .quoted_name,
            .comment_line, .comment_block => .comment,
            .not_null, .unique, .check, .foreign_key, .references, .primary_key => .constraint,
            .type_integer, .type_text, .type_blob, .type_real, .type_numeric => .type_name,
            .integer_primary_key, .integer_primary_key_desc, .int_primary_key, .integer_table_primary_key => .integer_primary_key,
            .without_rowid => .without_rowid,
            .strict => .strict,
            .autoincrement => .autoincrement,
            .default => .default,
            .generated => .generated,
            .collate => .collate,
            .partial_index, .expression_index => .special_index,
        };
    }
};

pub const Statement = struct {
    /// Has no `;` at the end.
    sql: []const u8,
    /// The ways of writing that appear in this statement.
    forms: std.EnumSet(Form),
};

/// Makes `count` statements from `seed`. An index is on a table from an earlier statement, so run them in order on an empty database.
/// The same arguments always give the same statements. `arena` owns the result.
pub fn generate(arena: Allocator, seed: u64, count: usize) Allocator.Error![]const Statement {
    var prng: std.Random.DefaultPrng = .init(seed);
    var tables: std.ArrayList(Table) = .empty;
    const statements = try arena.alloc(Statement, count);
    for (statements, 1..) |*statement, number| {
        var builder: Builder = .{ .arena = arena, .random = prng.random() };
        if (tables.items.len == 0 or builder.chance(65)) {
            try tables.append(arena, try builder.createTable(number, tables.items));
        } else {
            try builder.createIndex(number, builder.pick(Table, tables.items));
        }
        statement.* = .{ .sql = builder.out.items, .forms = builder.forms };
    }
    return statements;
}

pub const TypeName = struct {
    /// The tokens, separated by spaces.
    text: []const u8,
    form: Form,
};

pub const type_names = [_]TypeName{
    .{ .text = "INTEGER", .form = .type_integer },
    .{ .text = "INT", .form = .type_integer },
    .{ .text = "BIGINT", .form = .type_integer },
    .{ .text = "UNSIGNED BIG INT", .form = .type_integer },
    // The INT inside POINT takes precedence.
    .{ .text = "FLOATING POINT", .form = .type_integer },
    .{ .text = "TEXT", .form = .type_text },
    .{ .text = "CLOB", .form = .type_text },
    .{ .text = "VARCHAR ( 255 )", .form = .type_text },
    .{ .text = "NATIVE CHARACTER ( 70 )", .form = .type_text },
    .{ .text = "BLOB", .form = .type_blob },
    .{ .text = "BLOB ( 16 )", .form = .type_blob },
    .{ .text = "REAL", .form = .type_real },
    .{ .text = "FLOAT", .form = .type_real },
    .{ .text = "DOUBLE PRECISION", .form = .type_real },
    .{ .text = "NUMERIC", .form = .type_numeric },
    .{ .text = "DECIMAL ( 10 , -5 )", .form = .type_numeric },
    .{ .text = "BOOLEAN", .form = .type_numeric },
    .{ .text = "DATETIME", .form = .type_numeric },
    .{ .text = "STRING", .form = .type_numeric },
};

/// The types that a `STRICT` table can use. `ANY` is also allowed.
const strict_type_names = [_]TypeName{
    .{ .text = "INTEGER", .form = .type_integer },
    .{ .text = "INT", .form = .type_integer },
    .{ .text = "TEXT", .form = .type_text },
    .{ .text = "BLOB", .form = .type_blob },
    .{ .text = "REAL", .form = .type_real },
};

/// Used with a number at the end.
const name_stems = [_][]const u8{
    "a",
    "Name",
    "_under_score",
    "列",
    "with space ",
    "it's ",
    "dou\"ble",
    "back`t",
    "brack[",
    "semi;",
    "paren)(",
    "comma,",
    "/* not comment */",
    "-- not comment ",
    "dot.",
    "new\nline",
    // Words that would set a mark. Inside text, they are not constraints.
    "CHECK (a) REFERENCES t ",
    "x) STRICT, WITHOUT ROWID ",
    "strict",
    "generated",
    "virtual",
};

/// Words that can be names only when quoted. The columns take them in turn, so none repeats within a table.
const keyword_names = [_][]const u8{ "select", "TABLE", "order", "primary", "Check", "constraint", "123", "", "FOREIGN", "references", "AS", "GENERATED" };

// These also go into the middle of type names. sqlite3 picks the affinity from the text of the type including its comments, so leave out letters such as INT and CHAR.
const comment_texts = [_][]const u8{
    "",
    "note",
    "it's; a \"note",
    "),(",
    "注釈",
    "[`",
    "CHECK (a) REFERENCES u(a)",
    "GENERATED ALWAYS AS (1) STORED ),(",
    ") STRICT",
};

/// `?` is replaced by the name of a column. Tokens are separated by spaces.
const expressions = [_][]const u8{
    "? > 0",
    "? IS NOT NULL",
    "length ( ? ) < 10",
    "? IN ( 1 , 2 , 3 )",
    "? NOT BETWEEN -1 AND 9.5e3",
    "( ? + 1 ) * 2",
    "abs ( ? )",
    "? || 'x),('",
    "? = 'it''s;'",
    "? <> 'CHECK(a)REFERENCES'",
    "? <> x'00ff'",
    "CASE WHEN ? > 0 THEN 'yes' ELSE NULL END",
    "coalesce ( ? , ? , '--' )",
    "CAST ( ? AS VARCHAR ( 10 ) )",
    "NOT ( ? = 1 OR ? = 2 )",
};

/// `DEFAULT` values without parentheses. Each is a single token, so it appears in the statement just as it is written here.
pub const default_literals = [_][]const u8{
    "0",               "-5",      "+7",           "1.5",          "-.5e-3",            "0x1F",         "9223372036854775807",
    "NULL",            "TRUE",    "false",        "'text'",       "''",                "'it''s, (a)'", "'-- not /* comment'",
    "x''",             "X'0aFF'", "CURRENT_TIME", "current_date", "CURRENT_TIMESTAMP", "bare_word",    "'CHECK (a) REFERENCES u AS (1) STRICT'",
    "\"quoted word\"",
};

const default_expressions = [_][]const u8{ "1 + 2", "( ( -1 ) )", "'a' || 'b)'", "abs ( -3 )", "random ( )", "NULL" };

const Table = struct {
    name: []const u8,
    columns: []const []const u8,
};

const PrimaryKey = enum {
    none,
    integer,
    integer_desc,
    int,
    integer_table,
    /// A column constraint on a column of another type.
    other,
    /// A table constraint on the first one or two columns. It does not choose the type, so it can also be on a single `INTEGER` column.
    composite,
};

const ColumnConstraint = enum { primary_key, not_null, unique, check, references, default, collate, generated };

const Builder = struct {
    arena: Allocator,
    random: std.Random,
    out: std.ArrayList(u8) = .empty,
    forms: std.EnumSet(Form) = .empty,

    /// Only one is used in each table. sqlite3 refuses two `UNIQUE` constraints on the same column that differ in this.
    conflict: []const u8 = "ABORT",
    strict: bool = false,
    without_rowid: bool = false,

    fn createTable(self: *Builder, number: usize, earlier: []const Table) !Table {
        self.conflict = self.pick([]const u8, &.{ "ROLLBACK", "ABORT", "FAIL", "IGNORE", "REPLACE" });
        self.strict = self.chance(20);
        self.without_rowid = self.chance(20);
        const primary_key: PrimaryKey = if (self.without_rowid)
            self.pick(PrimaryKey, std.enums.values(PrimaryKey)[1..])
        else
            self.pick(PrimaryKey, std.enums.values(PrimaryKey));

        const names = try self.arena.alloc([]const u8, 2 + self.below(5));
        const first_keyword = self.below(keyword_names.len);
        for (names, 0..) |*name, i| {
            name.* = if (self.chance(15)) keyword_names[(first_keyword + i) % keyword_names.len] else try self.newName(i);
        }
        const table: Table = .{ .name = try self.newName(number), .columns = names };

        try self.words("CREATE TABLE");
        try self.writeNewName(table.name);
        try self.token("(");
        // A generated column cannot be a primary key, and there must be at least one ordinary column, so put it at the end.
        const stored = if (self.chance(25)) names.len - 1 else names.len;
        const key_column = self.below(@intCast(stored));
        const types = try self.arena.alloc([]const u8, names.len);
        for (names, 0..) |name, i| {
            if (i > 0) try self.token(",");
            try self.writeNewName(name);
            const key: PrimaryKey = if (i == key_column) primary_key else .none;
            types[i] = try self.columnDefinition(table, earlier, key, if (i < stored) null else names[0..stored]);
        }
        try self.tableConstraints(table, earlier, names[0..stored], types[0..stored], key_column, primary_key);
        try self.token(")");
        try self.tableOptions();
        return table;
    }

    /// Writes the type and the constraints. With `generated_from`, makes it a generated column that is computed from those columns.
    /// Returns the name of the type that was written, or an empty string if there is none.
    fn columnDefinition(self: *Builder, table: Table, earlier: []const Table, key: PrimaryKey, generated_from: ?[]const []const u8) ![]const u8 {
        const column_type = switch (key) {
            .integer, .integer_desc, .integer_table => try self.writeType(.{ .text = "INTEGER", .form = .type_integer }),
            .int => try self.writeType(.{ .text = "INT", .form = .type_integer }),
            .none, .other, .composite => try self.typeName(),
        };

        var constraints: std.ArrayList(ColumnConstraint) = .empty;
        switch (key) {
            .integer, .integer_desc, .int, .other => try constraints.append(self.arena, .primary_key),
            .none, .integer_table, .composite => {},
        }
        if (self.chance(25)) try constraints.append(self.arena, .not_null);
        if (self.chance(12)) try constraints.append(self.arena, .unique);
        if (self.chance(12)) try constraints.append(self.arena, .check);
        if (self.chance(10)) try constraints.append(self.arena, .references);
        if (self.chance(15)) try constraints.append(self.arena, .collate);
        if (generated_from != null) {
            try constraints.append(self.arena, .generated);
        } else if (self.chance(25)) {
            try constraints.append(self.arena, .default);
        }
        // Fix the type of the index, so that the order does not depend on the word size of the machine.
        self.random.shuffleWithIndex(ColumnConstraint, constraints.items, u32);

        for (constraints.items, 0..) |constraint, i| {
            // sqlite3 reads a GENERATED ALWAYS right after the type as part of the type name, and then removes it.
            // If there is a comment before or between the words, whether it stays in the type depends on the version, so separate them only with spaces.
            const after_type = i == 0;
            if (!(constraint == .generated and after_type)) try self.constraintName(15);
            switch (constraint) {
                .primary_key => {
                    try self.words("PRIMARY KEY");
                    self.forms.insert(.primary_key);
                    const descending = switch (key) {
                        .integer => blk: {
                            if (self.chance(25)) try self.words("ASC");
                            break :blk false;
                        },
                        .integer_desc => blk: {
                            try self.words("DESC");
                            break :blk true;
                        },
                        .int, .other => try self.sortOrder(),
                        .none, .integer_table, .composite => unreachable,
                    };
                    // .other can also choose INTEGER or INT, so decide by the type that was written.
                    if (std.mem.eql(u8, column_type, "INTEGER")) {
                        self.forms.insert(if (descending) .integer_primary_key_desc else .integer_primary_key);
                    } else if (std.mem.eql(u8, column_type, "INT")) {
                        self.forms.insert(.int_primary_key);
                    }
                    try self.onConflict();
                    if (key == .integer) try self.autoincrement();
                },
                .not_null => {
                    try self.words("NOT NULL");
                    self.forms.insert(.not_null);
                    try self.onConflict();
                },
                .unique => {
                    try self.words("UNIQUE");
                    self.forms.insert(.unique);
                    try self.onConflict();
                },
                .check => try self.check(table.columns),
                .references => {
                    self.forms.insert(.references);
                    try self.references(table, earlier, 1);
                },
                .default => try self.defaultValue(),
                .collate => try self.collate(),
                .generated => {
                    if (self.chance(60)) {
                        if (after_type) {
                            try self.out.appendSlice(self.arena, " GENERATED ALWAYS");
                        } else {
                            try self.words("GENERATED ALWAYS");
                        }
                    }
                    try self.words("AS");
                    try self.token("(");
                    try self.expression(generated_from.?);
                    try self.token(")");
                    if (self.chance(60)) try self.words(self.pick([]const u8, &.{ "STORED", "VIRTUAL" }));
                    self.forms.insert(.generated);
                },
            }
        }
        return column_type;
    }

    fn typeName(self: *Builder) ![]const u8 {
        if (self.strict and self.chance(15)) {
            try self.words("ANY");
            return "ANY";
        }
        if (!self.strict and self.chance(10)) return "";
        return self.writeType(self.pick(TypeName, if (self.strict) &strict_type_names else &type_names));
    }

    fn writeType(self: *Builder, type_name: TypeName) ![]const u8 {
        try self.words(type_name.text);
        self.forms.insert(type_name.form);
        return type_name.text;
    }

    fn tableConstraints(
        self: *Builder,
        table: Table,
        earlier: []const Table,
        stored: []const []const u8,
        types: []const []const u8,
        key_column: usize,
        primary_key: PrimaryKey,
    ) !void {
        if (primary_key == .integer_table or primary_key == .composite) {
            try self.token(",");
            try self.constraintName(30);
            try self.words("PRIMARY KEY");
            self.forms.insert(.primary_key);
            try self.token("(");
            if (primary_key == .integer_table) {
                self.forms.insert(.integer_table_primary_key);
                try self.writeName(stored[key_column]);
                _ = try self.sortOrder();
                try self.autoincrement();
            } else {
                // If there is only one column besides the generated ones, the primary key has only one column too.
                if (stored.len == 1 and std.mem.eql(u8, types[0], "INTEGER")) self.forms.insert(.integer_table_primary_key);
                try self.indexedColumns(stored[0..@min(stored.len, 2)]);
            }
            try self.token(")");
            try self.onConflict();
        }
        if (self.chance(15)) {
            try self.token(",");
            try self.constraintName(30);
            try self.words("UNIQUE");
            self.forms.insert(.unique);
            try self.token("(");
            try self.indexedColumns(table.columns[self.below(@intCast(table.columns.len))..]);
            try self.token(")");
            try self.onConflict();
        }
        if (self.chance(15)) {
            try self.token(",");
            try self.constraintName(30);
            try self.check(table.columns);
        }
        if (self.chance(15)) {
            try self.token(",");
            try self.constraintName(30);
            try self.words("FOREIGN KEY");
            self.forms.insert(.foreign_key);
            const columns = stored[0..@min(stored.len, 1 + self.below(2))];
            try self.nameList(columns);
            try self.references(table, earlier, columns.len);
        }
    }

    fn tableOptions(self: *Builder) !void {
        const strict_first = self.chance(50);
        if (self.strict and strict_first) try self.words("STRICT");
        if (self.without_rowid) {
            if (self.strict and strict_first) try self.token(",");
            try self.words("WITHOUT ROWID");
            self.forms.insert(.without_rowid);
            if (self.strict and !strict_first) try self.token(",");
        }
        if (self.strict and !strict_first) try self.words("STRICT");
        if (self.strict) self.forms.insert(.strict);
    }

    fn createIndex(self: *Builder, number: usize, table: Table) !void {
        try self.words("CREATE");
        if (self.chance(25)) try self.words("UNIQUE");
        try self.words("INDEX");
        try self.writeNewName(try self.newName(number));
        try self.words("ON");
        try self.writeName(table.name);
        try self.token("(");
        const with_expression = self.chance(40);
        const with_columns = !with_expression or self.chance(50);
        if (with_columns) try self.indexedColumns(table.columns[self.below(@intCast(table.columns.len))..]);
        if (with_expression) {
            if (with_columns) try self.token(",");
            try self.expression(table.columns);
            _ = try self.sortOrder();
            self.forms.insert(.expression_index);
        }
        try self.token(")");
        if (self.chance(40)) {
            try self.words("WHERE");
            try self.expression(table.columns);
            self.forms.insert(.partial_index);
        }
    }

    fn indexedColumns(self: *Builder, columns: []const []const u8) !void {
        for (columns, 0..) |column, i| {
            if (i > 0) try self.token(",");
            try self.writeName(column);
            if (self.chance(15)) try self.collate();
            _ = try self.sortOrder();
        }
    }

    fn constraintName(self: *Builder, percent: u32) !void {
        if (!self.chance(percent)) return;
        try self.words("CONSTRAINT");
        try self.writeNewName(try self.newName(self.below(100)));
    }

    /// Returns true if it wrote `DESC`.
    fn sortOrder(self: *Builder) !bool {
        if (!self.chance(30)) return false;
        const descending = self.chance(50);
        try self.words(if (descending) "DESC" else "ASC");
        return descending;
    }

    fn onConflict(self: *Builder) !void {
        if (!self.chance(15)) return;
        try self.words("ON CONFLICT");
        try self.words(self.conflict);
    }

    fn autoincrement(self: *Builder) !void {
        if (self.without_rowid or !self.chance(40)) return;
        try self.words("AUTOINCREMENT");
        self.forms.insert(.autoincrement);
    }

    fn collate(self: *Builder) !void {
        try self.words("COLLATE");
        const collation = self.pick([]const u8, &.{ "BINARY", "NOCASE", "RTRIM" });
        if (self.chance(20)) try self.writeName(collation) else try self.words(collation);
        self.forms.insert(.collate);
    }

    fn check(self: *Builder, columns: []const []const u8) !void {
        try self.words("CHECK");
        try self.token("(");
        try self.expression(columns);
        try self.token(")");
        self.forms.insert(.check);
    }

    fn defaultValue(self: *Builder) !void {
        try self.words("DEFAULT");
        if (self.chance(75)) {
            try self.token(self.pick([]const u8, &default_literals));
        } else {
            try self.token("(");
            try self.template(self.pick([]const u8, &default_expressions), &.{});
            try self.token(")");
        }
        self.forms.insert(.default);
    }

    /// Refers to a table from an earlier statement, or to the table itself.
    fn references(self: *Builder, table: Table, earlier: []const Table, column_count: usize) !void {
        const parent = if (earlier.len == 0 or self.chance(20)) table else self.pick(Table, earlier);
        try self.words("REFERENCES");
        try self.writeName(parent.name);
        if (self.chance(70)) try self.nameList(parent.columns[0..column_count]);
        if (self.chance(15)) try self.words("MATCH FULL");
        for ([_][]const u8{ "ON DELETE", "ON UPDATE" }) |event| {
            if (!self.chance(30)) continue;
            try self.words(event);
            try self.words(self.pick([]const u8, &.{ "SET NULL", "SET DEFAULT", "CASCADE", "RESTRICT", "NO ACTION" }));
        }
        if (self.chance(25)) {
            if (self.chance(30)) try self.words("NOT");
            try self.words("DEFERRABLE");
            if (self.chance(60)) try self.words(self.pick([]const u8, &.{ "INITIALLY DEFERRED", "INITIALLY IMMEDIATE" }));
        }
    }

    fn nameList(self: *Builder, names: []const []const u8) !void {
        try self.token("(");
        for (names, 0..) |item, i| {
            if (i > 0) try self.token(",");
            try self.writeName(item);
        }
        try self.token(")");
    }

    fn expression(self: *Builder, columns: []const []const u8) !void {
        try self.template(self.pick([]const u8, &expressions), columns);
    }

    fn template(self: *Builder, text: []const u8, columns: []const []const u8) !void {
        var parts = std.mem.splitScalar(u8, text, ' ');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "?")) try self.writeName(self.pick([]const u8, columns)) else try self.token(part);
        }
    }

    fn newName(self: *Builder, number: usize) ![]const u8 {
        // Half of the names are plain ones, so that there are enough names without quotes.
        const stem = if (self.chance(50)) "c" else self.pick([]const u8, &name_stems);
        return std.fmt.allocPrint(self.arena, "{s}{d}", .{ stem, number });
    }

    /// Writes a name where it is being given. Here `'` quotes also work.
    fn writeNewName(self: *Builder, value: []const u8) !void {
        if (!self.chance(10)) return self.writeName(value);
        self.forms.insert(.name_single_quote);
        try self.quoted(value, '\'');
    }

    /// Writes a name that was given earlier. Does not use `'` quotes, because in an expression they make a string.
    fn writeName(self: *Builder, value: []const u8) !void {
        if (isBareName(value) and self.chance(70)) return self.token(value);
        const form = self.pick(Form, &.{ .name_double_quote, .name_backtick, .name_bracket });
        // `]` cannot be written inside square brackets, but no name made here contains it.
        self.forms.insert(form);
        switch (form) {
            .name_double_quote => try self.quoted(value, '"'),
            .name_backtick => try self.quoted(value, '`'),
            .name_bracket => try self.token(try std.fmt.allocPrint(self.arena, "[{s}]", .{value})),
            else => unreachable,
        }
    }

    fn quoted(self: *Builder, value: []const u8, quote: u8) !void {
        var text: std.ArrayList(u8) = .empty;
        try text.append(self.arena, quote);
        for (value) |byte| {
            if (byte == quote) try text.append(self.arena, quote);
            try text.append(self.arena, byte);
        }
        try text.append(self.arena, quote);
        try self.token(text.items);
    }

    /// Writes words separated by spaces, mixing upper and lower case.
    fn words(self: *Builder, text: []const u8) !void {
        var parts = std.mem.splitScalar(u8, text, ' ');
        while (parts.next()) |part| {
            const word = try self.arena.dupe(u8, part);
            const case = self.below(10);
            for (word, 0..) |*byte, i| {
                if (case < 3 or (case == 3 and i % 2 == 1)) byte.* = std.ascii.toLower(byte.*);
            }
            try self.token(word);
        }
    }

    /// Writes one token, with a gap after the token before it.
    fn token(self: *Builder, text: []const u8) !void {
        const items = self.out.items;
        const required = items.len > 0 and !isPunctuation(items[items.len - 1]) and !isPunctuation(text[0]);
        try self.gap(required);
        try self.out.appendSlice(self.arena, text);
    }

    fn gap(self: *Builder, required: bool) !void {
        const text = self.pick([]const u8, &comment_texts);
        switch (self.below(100)) {
            0 => {
                try self.out.print(self.arena, " --{s} /*\n", .{text});
                self.forms.insert(.comment_line);
            },
            1 => {
                try self.out.print(self.arena, "/*{s} --\n*/", .{text});
                self.forms.insert(.comment_block);
            },
            2 => {
                try self.out.print(self.arena, " /*{s}*/ ", .{text});
                self.forms.insert(.comment_block);
            },
            3...6 => try self.out.appendSlice(self.arena, "\n  "),
            7 => try self.out.appendSlice(self.arena, "\t"),
            8 => try self.out.appendSlice(self.arena, "\r\n"),
            else => if (required or (self.out.items.len > 0 and self.chance(30))) try self.out.append(self.arena, ' '),
        }
    }

    // Draw random numbers as u32, so that the same seed gives the same statements whatever the word size of the machine.
    fn below(self: *Builder, limit: u32) u32 {
        return self.random.uintLessThan(u32, limit);
    }

    fn chance(self: *Builder, percent: u32) bool {
        return self.below(100) < percent;
    }

    fn pick(self: *Builder, comptime T: type, items: []const T) T {
        return items[self.below(@intCast(items.len))];
    }
};

fn isPunctuation(byte: u8) bool {
    return byte == '(' or byte == ')' or byte == ',';
}

fn isBareName(value: []const u8) bool {
    for (keyword_names) |keyword| if (std.mem.eql(u8, value, keyword)) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte < 0x80) return false;
    }
    return !std.ascii.isDigit(value[0]);
}

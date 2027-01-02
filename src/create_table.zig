//! Takes from a `CREATE TABLE` statement what is needed to read its rows correctly, and which indexes
//! sqlite3 makes for it.
//!
//! Constraints are split following the grammar of sqlite3. The content of expressions is skipped by
//! matching parentheses. Not every statement that follows the grammar but is refused by sqlite3
//! (such as `WITHOUT ROWID` without a primary key) is refused here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Tag = @import("sql_token.zig").Tag;
const Token = @import("sql_token.zig").Token;
const Tokenizer = @import("sql_token.zig").Tokenizer;
const isWordByte = @import("sql_token.zig").isWordByte;
const readNumber = @import("sql_token.zig").readNumber;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The type affinity. It decides which type a value is converted to when it is stored.
pub const Affinity = enum {
    integer,
    text,
    blob,
    real,
    numeric,

    /// Decides from the declared type. The only exception is `ANY` in a `STRICT` table, which
    /// becomes `blob` instead.
    pub fn ofType(declared_type: ?[]const u8) Affinity {
        const text = declared_type orelse return .blob;
        const rules = [_]struct { Affinity, []const []const u8 }{
            .{ .integer, &.{"INT"} },
            .{ .text, &.{ "CHAR", "CLOB", "TEXT" } },
            .{ .blob, &.{"BLOB"} },
            .{ .real, &.{ "REAL", "FLOA", "DOUB" } },
        };
        for (rules) |rule| {
            for (rule[1]) |part| if (std.ascii.findIgnoreCase(text, part) != null) return rule[0];
        }
        return .numeric;
    }
};

/// One column of a table.
pub const Column = struct {
    name: []const u8,
    /// The declared type, with the same text as in `PRAGMA table_xinfo`. null if none is written,
    /// and empty if it is written as `""`.
    declared_type: ?[]const u8,
    affinity: Affinity,
    /// Whether a comparison sees that the column has the affinity `blob` rather than none. That is so for every column of a table, but not for one of a `SELECT` that is only an expression.
    has_affinity: bool = true,
    /// The name in the last `COLLATE` of the column, as it is written. Upper and lower case mean the
    /// same. Whether there is such a collation is not checked.
    collation: []const u8 = "BINARY",
    /// Whether NULL is refused. Besides columns declared `NOT NULL`, this is the case for primary
    /// key columns of a `WITHOUT ROWID` or `STRICT` table, unless the column is an alias of the
    /// rowid.
    not_null: bool = false,
    /// null if there is no `DEFAULT`.
    default: ?Default = null,
    /// The sign and digits of the `DEFAULT` when it is an integer that does not fit in 64 bits, and
    /// null otherwise. The value becomes a real number, but for a TEXT column that was added to the
    /// table later, sqlite3 uses this text as the default.
    default_digits: ?[]const u8 = null,
    generated: Generated = .no,
};

/// Whether the `DEFAULT` is a fixed value or an expression.
pub const Default = union(enum) {
    /// The value before it is converted by the affinity of the column. Text is UTF-8.
    value: Value,
    /// A value that is known only by computing it. Anything in parentheses counts as this, even if
    /// there is just one number inside. So do `CURRENT_TIME` and its relatives, and hexadecimal
    /// numbers that do not fit in 64 bits.
    expression,
};

/// Whether the column is generated.
pub const Generated = enum {
    no,
    /// Computed when read. It is not in the content of the row.
    virtual,
    /// The computed value is in the content of the row.
    stored,
};

/// The definition of a table. Columns are referred to by their index in `columns`.
pub const Definition = struct {
    /// The columns in the order they are written.
    columns: []const Column,
    /// The primary key columns in the order they are written. Empty if there is no primary key. The
    /// same column may appear more than once. In a `WITHOUT ROWID` table, only repeats with the
    /// same collation are removed, as in sqlite3.
    primary_key: []const usize,
    /// The column that is an alias of the rowid. It is stored as NULL in the content of the row,
    /// and its value is in the rowid.
    rowid_alias: ?usize,
    /// The columns of the values in the content of a row, from its start. Ordinary tables use the
    /// order in which the columns are written, and `WITHOUT ROWID` tables put the primary key
    /// columns first. Columns computed when read are not included.
    record_columns: []const usize,
    without_rowid: bool,
    autoincrement: bool,
    strict: bool,
    has_check: bool,
    /// Whether there is a `FOREIGN KEY` or `REFERENCES`.
    has_foreign_key: bool,

    /// Whether there are generated columns.
    pub fn hasGenerated(self: Definition) bool {
        for (self.columns) |column| if (column.generated != .no) return true;
        return false;
    }
};

/// One of the values that an item of an index holds.
pub const IndexColumn = struct {
    source: Source,
    /// The name of the collation, as it is written. Upper and lower case mean the same. Whether there
    /// is such a collation is not checked.
    collation: []const u8 = "BINARY",
    is_descending: bool = false,

    /// Where the value comes from.
    pub const Source = union(enum) {
        /// An index in `Definition.columns`.
        column: usize,
        rowid,
        /// Something that has to be computed from the row.
        expression,
    };
};

/// An index that sqlite3 makes by itself for a `PRIMARY KEY` or `UNIQUE`.
pub const AutomaticIndex = struct {
    /// The columns that are written in the constraint. In the primary key of a `WITHOUT ROWID` table,
    /// repeats with the same collation are removed.
    key: []const IndexColumn,
    is_primary_key: bool,
};

/// What `parseWithIndexes` returns.
pub const Parsed = struct {
    definition: Definition,
    /// The index at position `i` is called `sqlite_autoindex_NAME_N`, where `N` is `i + 1`. The order
    /// is that of sqlite3, and the primary key of a `WITHOUT ROWID` table is one of them. null if
    /// they are not known, because sqlite3 would refuse one of the constraints.
    automatic_indexes: ?[]const AutomaticIndex,
};

/// Returns the definition of the table. Returns null for a statement that cannot be split into
/// tokens or does not follow the grammar of `CREATE TABLE name(...)`. A statement for a virtual
/// table gives null too, because it has no columns. `sql` is UTF-8. The result is owned by `arena`
/// and also points into `sql`.
pub fn parse(arena: Allocator, sql: []const u8) Allocator.Error!?Definition {
    const parsed = try parseWithIndexes(arena, sql) orelse return null;
    return parsed.definition;
}

/// The same as `parse`, and also returns the indexes that sqlite3 makes for the constraints.
pub fn parseWithIndexes(arena: Allocator, sql: []const u8) Allocator.Error!?Parsed {
    var parser: Parser = .init(arena, sql);
    return parser.table() catch |err| switch (err) {
        error.Unreadable => null,
        error.OutOfMemory => |e| return e,
    };
}

/// Finds the columns of a table by name.
pub const ColumnNames = struct {
    /// The keys are in lower case.
    indexes: std.StringHashMapUnmanaged(usize),

    /// The result is owned by `arena`.
    pub fn init(arena: Allocator, columns: []const Column) Allocator.Error!ColumnNames {
        var indexes: std.StringHashMapUnmanaged(usize) = .empty;
        for (columns, 0..) |column, i| {
            const found = try indexes.getOrPut(arena, try std.ascii.allocLowerString(arena, column.name));
            if (!found.found_existing) found.value_ptr.* = i;
        }
        return .{ .indexes = indexes };
    }

    /// The index of the first column with this name, ignoring the case of ASCII letters. Uses `arena`
    /// only for the search.
    pub fn find(self: ColumnNames, arena: Allocator, name: []const u8) Allocator.Error!?usize {
        return self.indexes.get(try std.ascii.allocLowerString(arena, name));
    }
};

/// Whether the statement starts with `CREATE VIRTUAL TABLE`. The rest is not looked at.
pub fn isVirtual(sql: []const u8) bool {
    var parser: Parser = .init(.failing, sql); // This only compares words, so nothing is allocated.
    parser.expectWords(&.{ "CREATE", "VIRTUAL", "TABLE" }) catch return false;
    return true;
}

/// Words that cannot be used unquoted somewhere in a name or type. All other words can be used
/// anywhere.
pub const Keyword = enum {
    /// Starts both a column constraint and a table constraint.
    constraint,
    column_constraint,
    table_constraint,
    /// Can be used in a name but not in a type.
    name_only,
    reserved,
};

/// Every `Keyword`, found by its text in either case.
pub const keywords = std.static_string_map.StaticStringMapWithEql(Keyword, std.static_string_map.eqlAsciiIgnoreCase).initComptime(blk: {
    const groups = [_]struct { Keyword, []const []const u8 }{
        .{ .constraint, &.{ "CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK" } },
        .{ .column_constraint, &.{ "AS", "COLLATE", "DEFAULT", "DEFERRABLE", "NOT", "NULL", "REFERENCES" } },
        .{ .table_constraint, &.{"FOREIGN"} },
        .{ .name_only, &.{ "CROSS", "FULL", "INDEXED", "INNER", "LEFT", "NATURAL", "OUTER", "RIGHT" } },
        .{ .reserved, &.{
            "ADD",       "AUTOINCREMENT", "ALL",    "ALTER",  "AND",    "BETWEEN", "CASE",        "COMMIT",  "CREATE", "DELETE", "DISTINCT",
            "DROP",      "ELSE",          "ESCAPE", "EXCEPT", "EXISTS", "FROM",    "GROUP",       "HAVING",  "IN",     "INDEX",  "INSERT",
            "INTERSECT", "INTO",          "IS",     "ISNULL", "JOIN",   "LIMIT",   "NOTHING",     "NOTNULL", "ON",     "OR",     "ORDER",
            "RETURNING", "SELECT",        "SET",    "TABLE",  "THEN",   "TO",      "TRANSACTION", "UNION",   "UPDATE", "USING",  "VALUES",
            "WHEN",      "WHERE",
        } },
    };
    var pairs: []const struct { []const u8, Keyword } = &.{};
    for (groups) |group| {
        for (group[1]) |text| pairs = pairs ++ .{.{ text, group[0] }};
    }
    break :blk pairs;
});

/// The types that sqlite3 remembers by number and always returns in upper case.
const standard_types = [_][]const u8{ "ANY", "BLOB", "INT", "INTEGER", "REAL", "TEXT" };

/// The characters that start a quote.
const quotes = "\"'`[";

/// One term of a `PRIMARY KEY` or `UNIQUE`.
const KeyTerm = struct {
    column_name: []const u8,
    /// The collation written in the term. If there is none, the collation of the column applies.
    collation: ?[]const u8 = null,
    is_descending: bool = false,
};

/// A `PRIMARY KEY` or `UNIQUE`.
const KeyConstraint = struct {
    terms: []const KeyTerm,
    is_primary_key: bool,
};

/// Finds what the terms of keys stand for. Columns and collations are looked up in hash maps, and
/// names are not copied for each term, so that time and memory stay proportional to the length of the
/// statement even for a long one in a broken file.
const KeyResolver = struct {
    arena: Allocator,
    names: ColumnNames,
    /// The number of each collation, by its name in lower case. The name is converted to a number only
    /// once for each place it is written.
    collations: std.StringHashMapUnmanaged(usize),
    /// The collation of each column.
    column_collations: []usize,

    /// Two terms with the same part are repeats.
    const Part = struct { column: usize, collation: usize };

    fn init(arena: Allocator, columns: []const Column) Allocator.Error!KeyResolver {
        var self: KeyResolver = .{
            .arena = arena,
            .names = try .init(arena, columns),
            .collations = .empty,
            .column_collations = try arena.alloc(usize, columns.len),
        };
        for (self.column_collations, columns) |*number, column| number.* = try self.collationNumber(column.collation);
        return self;
    }

    /// Returns null if there is no such column.
    fn find(self: *KeyResolver, term: KeyTerm) Allocator.Error!?Part {
        const column = try self.names.find(self.arena, term.column_name) orelse return null;
        return .{
            .column = column,
            .collation = if (term.collation) |text| try self.collationNumber(text) else self.column_collations[column],
        };
    }

    /// Names that differ only in case get the same number.
    fn collationNumber(self: *KeyResolver, text: []const u8) Allocator.Error!usize {
        const next = self.collations.count();
        const found = try self.collations.getOrPut(self.arena, try std.ascii.allocLowerString(self.arena, text));
        if (!found.found_existing) found.value_ptr.* = next;
        return found.value_ptr.*;
    }
};

const Parser = struct {
    arena: Allocator,
    tokenizer: Tokenizer,
    /// The next token to read. null at the end of the statement.
    current: ?Token,

    columns: std.ArrayList(Column) = .empty,
    /// Details that are not exposed, in the same order as `columns`.
    details: std.ArrayList(Detail) = .empty,
    /// null if there is no primary key.
    key: ?[]const KeyTerm = null,
    /// Whether this is a `PRIMARY KEY DESC` written directly on a column.
    key_is_descending_column: bool = false,
    /// The primary key and every `UNIQUE`, in the order they are written.
    key_constraints: std.ArrayList(KeyConstraint) = .empty,
    /// Whether there is a `UNIQUE` on something other than columns, which sqlite3 refuses.
    has_unreadable_unique: bool = false,
    without_rowid: bool = false,
    autoincrement: bool = false,
    strict: bool = false,
    has_check: bool = false,
    has_foreign_key: bool = false,

    const Detail = struct {
        is_integer: bool,
    };

    const Error = Allocator.Error || error{Unreadable};

    fn init(arena: Allocator, sql: []const u8) Parser {
        // sqlite3 reads only up to the first NUL.
        const source = sql[0 .. std.mem.findScalar(u8, sql, 0) orelse sql.len];
        return .{ .arena = arena, .tokenizer = .{ .source = source }, .current = null };
    }

    /// Reads the words in `expected` in order, starting from the first token of the statement.
    fn expectWords(self: *Parser, expected: []const []const u8) error{Unreadable}!void {
        try self.advance();
        for (expected) |word| try self.expectWord(word);
    }

    fn table(self: *Parser) Error!Parsed {
        try self.expectWords(&.{ "CREATE", "TABLE" });
        _ = try self.name();
        try self.expect(.left_paren);
        while (true) {
            try self.columnDefinition();
            if (self.isTag(.right_paren)) break;
            try self.expect(.comma);
            // Once the table constraints start, there are no more columns.
            if (self.startsTableConstraint()) {
                try self.tableConstraints();
                break;
            }
        }
        try self.expect(.right_paren);
        try self.tableOptions();
        return self.finish();
    }

    /// Fills in what is known only after the whole statement has been read.
    fn finish(self: *Parser) Error!Parsed {
        const columns = self.columns.items;
        var resolver: KeyResolver = try .init(self.arena, columns);
        const primary_key = try self.resolveKey(&resolver);
        // Only such a key can be the rowid.
        const is_integer_key = if (self.key) |terms|
            terms.len == 1 and self.details.items[primary_key[0]].is_integer and !self.key_is_descending_column
        else
            false;
        const rowid_alias: ?usize = if (is_integer_key and !self.without_rowid) primary_key[0] else null;
        if (self.without_rowid or self.strict) {
            for (primary_key) |index| if (index != rowid_alias) {
                columns[index].not_null = true;
            };
        }
        if (self.strict) {
            for (columns) |*column| {
                // ANY in a `STRICT` table does not convert values.
                if (std.mem.eql(u8, column.declared_type orelse continue, "ANY")) column.affinity = .blob;
            }
        }
        return .{
            .definition = .{
                .columns = columns,
                .primary_key = primary_key,
                .rowid_alias = rowid_alias,
                .record_columns = try self.recordColumns(primary_key),
                .without_rowid = self.without_rowid,
                .autoincrement = self.autoincrement,
                .strict = self.strict,
                .has_check = self.has_check,
                .has_foreign_key = self.has_foreign_key,
            },
            .automatic_indexes = try self.automaticIndexes(&resolver, is_integer_key),
        };
    }

    /// Converts the terms of the primary key to column indexes.
    fn resolveKey(self: *Parser, resolver: *KeyResolver) Error![]const usize {
        const terms = self.key orelse return &.{};
        var seen: std.AutoHashMapUnmanaged(KeyResolver.Part, void) = .empty;
        var primary_key: std.ArrayList(usize) = .empty;
        for (terms) |term| {
            const part = try resolver.find(term) orelse return error.Unreadable;
            // With a different collation, it is a separate term, and the column is stored twice in the
            // content of the row.
            if (self.without_rowid and (try seen.getOrPut(self.arena, part)).found_existing) continue;
            try primary_key.append(self.arena, part.column);
        }
        return primary_key.items;
    }

    /// `Parsed.automatic_indexes`. `is_integer_key` is whether the primary key would be the rowid in a
    /// table that has one.
    fn automaticIndexes(self: *Parser, resolver: *KeyResolver, is_integer_key: bool) Allocator.Error!?[]const AutomaticIndex {
        // Without a rowid, there must be a primary key.
        if (self.has_unreadable_unique or (self.without_rowid and self.key == null)) return null;
        var constraints: std.ArrayList(KeyConstraint) = .empty;
        for (self.key_constraints.items) |constraint| {
            if (!(constraint.is_primary_key and is_integer_key)) try constraints.append(self.arena, constraint);
        }
        if (is_integer_key and self.without_rowid) {
            // sqlite3 makes this index only when it finds that there is no rowid, after all the others.
            // By then it has forgotten the collation that is written in the key.
            var term = self.key.?[0];
            term.collation = null;
            try constraints.append(self.arena, .{ .terms = try self.arena.dupe(KeyTerm, &.{term}), .is_primary_key = true });
        }

        var indexes: std.ArrayList(AutomaticIndex) = .empty;
        // What the keys of `indexes` stand for.
        var all_parts: std.ArrayList([]const KeyResolver.Part) = .empty;
        // The keys are the bytes of the parts.
        var positions: std.StringHashMapUnmanaged(usize) = .empty;
        for (constraints.items) |constraint| {
            const parts = try self.arena.alloc(KeyResolver.Part, constraint.terms.len);
            for (parts, constraint.terms) |*part, term| part.* = try resolver.find(term) orelse return null;
            const position = try positions.getOrPut(self.arena, std.mem.sliceAsBytes(parts));
            if (position.found_existing) {
                // The same columns and collations need only one index. The sort order does not count, and
                // stays as in the first constraint.
                if (constraint.is_primary_key) indexes.items[position.value_ptr.*].is_primary_key = true;
                continue;
            }
            position.value_ptr.* = indexes.items.len;
            const key = try self.arena.alloc(IndexColumn, parts.len);
            for (key, parts, constraint.terms) |*column, part, term| column.* = .{
                .source = .{ .column = part.column },
                .collation = term.collation orelse self.columns.items[part.column].collation,
                .is_descending = term.is_descending,
            };
            try indexes.append(self.arena, .{ .key = key, .is_primary_key = constraint.is_primary_key });
            try all_parts.append(self.arena, parts);
        }
        if (self.without_rowid) {
            for (indexes.items, all_parts.items) |*index, parts| {
                if (index.is_primary_key) index.key = try self.withoutRepeats(index.key, parts);
            }
        }
        return indexes.items;
    }

    /// Removes the columns that come again with the same collation. `parts` is what each one stands for.
    fn withoutRepeats(self: *Parser, key: []const IndexColumn, parts: []const KeyResolver.Part) Allocator.Error![]const IndexColumn {
        var seen: std.AutoHashMapUnmanaged(KeyResolver.Part, void) = .empty;
        var kept: std.ArrayList(IndexColumn) = .empty;
        for (key, parts) |column, part| {
            if (!(try seen.getOrPut(self.arena, part)).found_existing) try kept.append(self.arena, column);
        }
        return kept.items;
    }

    fn recordColumns(self: *Parser, primary_key: []const usize) Allocator.Error![]const usize {
        const placed = try self.arena.alloc(bool, self.columns.items.len);
        @memset(placed, false);
        var record_columns: std.ArrayList(usize) = .empty;
        if (self.without_rowid) {
            try record_columns.appendSlice(self.arena, primary_key);
            for (primary_key) |index| placed[index] = true;
        }
        for (self.columns.items, placed, 0..) |column, is_placed, i| {
            if (!is_placed and column.generated != .virtual) try record_columns.append(self.arena, i);
        }
        return record_columns.items;
    }

    fn columnDefinition(self: *Parser) Error!void {
        const column_name = try self.name();
        const column_type = try self.declaredType();
        try self.columns.append(self.arena, .{
            .name = column_name,
            .declared_type = column_type.text,
            .affinity = .ofType(column_type.text),
        });
        try self.details.append(self.arena, .{ .is_integer = column_type.is_integer });
        const column = &self.columns.items[self.columns.items.len - 1];
        while (!self.isTag(.comma) and !self.isTag(.right_paren)) try self.columnConstraint(column);
    }

    fn columnConstraint(self: *Parser, column: *Column) Error!void {
        if (try self.takeWord("CONSTRAINT")) {
            _ = try self.name();
        } else if (try self.takeWord("PRIMARY")) {
            try self.expectWord("KEY");
            const descending = try self.sortOrder();
            try self.skipOnConflict();
            if (try self.takeWord("AUTOINCREMENT")) self.autoincrement = true;
            try self.setKey(try self.arena.dupe(KeyTerm, &.{.{ .column_name = column.name, .is_descending = descending }}));
            self.key_is_descending_column = descending;
        } else if (try self.takeWord("NOT")) {
            if (try self.takeWord("NULL")) {
                column.not_null = true;
                try self.skipOnConflict();
            } else {
                try self.expectWord("DEFERRABLE");
                try self.skipInitially();
            }
        } else if (try self.takeWord("NULL")) {
            try self.skipOnConflict();
        } else if (try self.takeWord("UNIQUE")) {
            try self.skipOnConflict();
            const terms = try self.arena.dupe(KeyTerm, &.{.{ .column_name = column.name }});
            try self.key_constraints.append(self.arena, .{ .terms = terms, .is_primary_key = false });
        } else if (try self.takeWord("CHECK")) {
            try self.skipParenthesized();
            self.has_check = true;
        } else if (try self.takeWord("DEFAULT")) {
            column.default_digits = null;
            column.default = try self.defaultValue(&column.default_digits);
        } else if (try self.takeWord("COLLATE")) {
            column.collation = try self.name();
        } else if (try self.takeWord("REFERENCES")) {
            try self.references();
        } else if (try self.takeWord("DEFERRABLE")) {
            try self.skipInitially();
        } else {
            if (try self.takeWord("GENERATED")) try self.expectWord("ALWAYS");
            try self.expectWord("AS");
            try self.skipParenthesized();
            column.generated = if (try self.takeWord("STORED")) .stored else .virtual;
            if (column.generated == .virtual) _ = try self.takeWord("VIRTUAL");
        }
    }

    fn startsTableConstraint(self: *const Parser) bool {
        return switch (self.keyword() orelse return false) {
            .constraint, .table_constraint => true,
            .column_constraint, .name_only, .reserved => false,
        };
    }

    /// Reads up to the `)` that closes the table. The `,` between constraints may be left out.
    fn tableConstraints(self: *Parser) Error!void {
        while (true) {
            try self.tableConstraint();
            if (self.isTag(.right_paren)) return;
            if (self.isTag(.comma)) try self.advance();
        }
    }

    fn tableConstraint(self: *Parser) Error!void {
        if (try self.takeWord("CONSTRAINT")) {
            _ = try self.name();
        } else if (try self.takeWord("PRIMARY")) {
            try self.expectWord("KEY");
            const terms = try self.keyTerms();
            if (try self.takeWord("AUTOINCREMENT")) self.autoincrement = true;
            try self.expect(.right_paren);
            try self.setKey(terms);
            try self.skipOnConflict();
        } else if (try self.takeWord("UNIQUE")) {
            try self.uniqueConstraint();
            try self.skipOnConflict();
        } else if (try self.takeWord("CHECK")) {
            try self.skipParenthesized();
            try self.skipOnConflict();
            self.has_check = true;
        } else {
            try self.expectWord("FOREIGN");
            try self.expectWord("KEY");
            try self.skipParenthesized();
            try self.expectWord("REFERENCES");
            try self.references();
            const negated = try self.takeWord("NOT");
            if (try self.takeWord("DEFERRABLE")) try self.skipInitially() else if (negated) return error.Unreadable;
        }
    }

    /// What follows the `UNIQUE` of a table constraint. If it is not a list of columns, the table can
    /// still be read, but not which indexes it has.
    fn uniqueConstraint(self: *Parser) Error!void {
        const tokenizer = self.tokenizer;
        const current = self.current;
        const terms = self.uniqueTerms() catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Unreadable => {
                self.tokenizer = tokenizer;
                self.current = current;
                self.has_unreadable_unique = true;
                return self.skipParenthesized();
            },
        };
        try self.key_constraints.append(self.arena, .{ .terms = terms, .is_primary_key = false });
    }

    fn uniqueTerms(self: *Parser) Error![]const KeyTerm {
        const terms = try self.keyTerms();
        try self.expect(.right_paren);
        return terms;
    }

    /// The `(` of a `PRIMARY KEY` or `UNIQUE` table constraint and the terms after it.
    fn keyTerms(self: *Parser) Error![]const KeyTerm {
        var terms: std.ArrayList(KeyTerm) = .empty;
        try self.expect(.left_paren);
        while (true) {
            try terms.append(self.arena, try self.keyTerm());
            if (!self.isTag(.comma)) return terms.items;
            try self.advance();
        }
    }

    /// A column name, a collation, and a sort order. sqlite3 also accepts extra parentheses, as in
    /// `((a) COLLATE b)`.
    fn keyTerm(self: *Parser) Error!KeyTerm {
        var depth: usize = 0;
        while (self.isTag(.left_paren)) : (try self.advance()) depth += 1;
        var term: KeyTerm = .{ .column_name = try self.name() };
        while (true) {
            if (depth > 0 and self.isTag(.right_paren)) {
                try self.advance();
                depth -= 1;
            } else if (try self.takeWord("COLLATE")) {
                term.collation = try self.name();
            } else break;
        }
        if (depth > 0) return error.Unreadable;
        term.is_descending = try self.sortOrder();
        return term;
    }

    fn setKey(self: *Parser, terms: []const KeyTerm) Error!void {
        if (self.key != null) return error.Unreadable; // There can be only one primary key.
        self.key = terms;
        try self.key_constraints.append(self.arena, .{ .terms = terms, .is_primary_key = true });
    }

    /// Returns true for `DESC`.
    fn sortOrder(self: *Parser) error{Unreadable}!bool {
        if (try self.takeWord("ASC")) return false;
        return self.takeWord("DESC");
    }

    /// Reads what follows `DEFAULT`. For an integer that does not fit in 64 bits, puts its text in
    /// `digits`.
    fn defaultValue(self: *Parser, digits: *?[]const u8) Error!Default {
        if (self.isTag(.left_paren)) {
            try self.skipParenthesized();
            return .expression;
        }
        const negative = self.isTag(.minus);
        const signed = negative or self.isTag(.plus);
        if (signed) try self.advance();
        const token = self.current orelse return error.Unreadable;
        const text = self.slice(token);
        const default: Default = switch (token.tag) {
            .number => if (readNumber(self.arena, text, negative)) |number| blk: {
                digits.* = number.wide_digits;
                break :blk .{ .value = number.value };
            } else |err| switch (err) {
                // Even in sqlite3, its value depends on how it is read.
                error.HexTooBig => .expression,
                error.Unreadable, error.OutOfMemory => |e| return e,
            },
            .quoted => .{ .value = .{ .text = try dequote(self.arena, text) } },
            .word => try self.defaultWord(text),
            .blob => .{ .value = .{ .blob = try blobValue(self.arena, text) } },
            else => return error.Unreadable,
        };
        try self.advance();
        // sqlite3 also accepts a sign in front of something that is not a number, and computes the
        // value.
        return if (signed and token.tag != .number) .expression else default;
    }

    /// A `DEFAULT` that is an unquoted word. An unknown word becomes text.
    fn defaultWord(self: *const Parser, text: []const u8) error{Unreadable}!Default {
        if (self.isWord("NULL")) return .{ .value = .null };
        if (self.isWord("TRUE")) return .{ .value = .{ .integer = 1 } };
        if (self.isWord("FALSE")) return .{ .value = .{ .integer = 0 } };
        for ([_][]const u8{ "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP" }) |word| if (self.isWord(word)) return .expression;
        if (self.keyword()) |word| if (word != .name_only) return error.Unreadable;
        return .{ .value = .{ .text = text } };
    }

    /// What follows `REFERENCES`: the other table, and the actions on delete and update.
    fn references(self: *Parser) Error!void {
        self.has_foreign_key = true;
        _ = try self.name();
        if (self.isTag(.left_paren)) try self.skipParenthesized();
        while (true) {
            if (try self.takeWord("MATCH")) {
                _ = try self.name();
            } else if (try self.takeWord("ON")) {
                try self.skipWord(); // DELETE, UPDATE, or INSERT.
                // SET NULL, SET DEFAULT, and NO ACTION are two words.
                const has_two_words = self.isWord("SET") or self.isWord("NO");
                try self.skipWord();
                if (has_two_words) try self.skipWord();
            } else return;
        }
    }

    fn skipInitially(self: *Parser) error{Unreadable}!void {
        if (try self.takeWord("INITIALLY")) try self.skipWord();
    }

    fn skipOnConflict(self: *Parser) error{Unreadable}!void {
        if (!try self.takeWord("ON")) return;
        try self.expectWord("CONFLICT");
        try self.skipWord();
    }

    /// Reads the list of `WITHOUT ROWID` and `STRICT` after the table, up to the end of the
    /// statement.
    fn tableOptions(self: *Parser) error{Unreadable}!void {
        // sqlite3 allows nothing before the first `,`.
        if (!self.isTag(.comma)) {
            if (self.isAtEnd()) return;
            try self.tableOption();
        }
        while (!self.isAtEnd()) {
            try self.expect(.comma);
            try self.tableOption();
        }
    }

    fn tableOption(self: *Parser) error{Unreadable}!void {
        if (try self.takeWord("WITHOUT")) {
            try self.expectWord("ROWID");
            self.without_rowid = true;
        } else {
            try self.expectWord("STRICT");
            self.strict = true;
        }
    }

    fn name(self: *Parser) Error![]const u8 {
        const token = self.current orelse return error.Unreadable;
        switch (token.tag) {
            .quoted => {},
            .word => if (self.keyword()) |word| if (word != .name_only) return error.Unreadable,
            else => return error.Unreadable,
        }
        try self.advance();
        return dequote(self.arena, self.slice(token));
    }

    /// Reads the name of a type and, if present, the `(10)` or `(10, -5)` after it. Comments and
    /// whitespace in between become part of the type text.
    fn declaredType(self: *Parser) Error!Type {
        const start = (self.current orelse return error.Unreadable).start;
        // Where the type ends when 0, 1, or 2 words are dropped. null if nothing is left after
        // dropping them.
        var ends: [3]?usize = @splat(null);
        var ends_generated = false;
        var ends_generated_always = false;
        while (self.isTypeWord()) {
            ends[2] = ends[1];
            ends[1] = ends[0];
            ends[0] = self.current.?.end;
            ends_generated_always = ends_generated and self.isWord("ALWAYS");
            ends_generated = self.isWord("GENERATED");
            try self.advance();
        }
        var end = ends[0] orelse return .none;
        if (self.isTag(.left_paren)) {
            end = try self.typeArguments();
        } else if (ends_generated_always) {
            // This is the start of a generated column constraint, not a type.
            end = ends[2] orelse return .none;
        }
        return normalizeType(self.arena, self.tokenizer.source[start..end]);
    }

    /// Returns the position just past the closing `)`.
    fn typeArguments(self: *Parser) Error!usize {
        try self.expect(.left_paren);
        try self.signedNumber();
        if (self.isTag(.comma)) {
            try self.advance();
            try self.signedNumber();
        }
        const end = (self.current orelse return error.Unreadable).end;
        try self.expect(.right_paren);
        return end;
    }

    fn signedNumber(self: *Parser) Error!void {
        if (self.isTag(.plus) or self.isTag(.minus)) try self.advance();
        try self.expect(.number);
    }

    /// Skips something in parentheses, up to the closing `)`.
    fn skipParenthesized(self: *Parser) error{Unreadable}!void {
        try self.expect(.left_paren);
        var depth: usize = 1;
        while (depth > 0) : (try self.advance()) {
            const token = self.current orelse return error.Unreadable;
            switch (token.tag) {
                .left_paren => depth += 1,
                .right_paren => depth -= 1,
                .semicolon => return error.Unreadable,
                else => {},
            }
        }
    }

    fn isAtEnd(self: *const Parser) bool {
        return self.current == null or self.isTag(.semicolon);
    }

    /// Reads the mark of a variable, such as `:`, as a token of its own, and its name or number as
    /// the next one. sqlite3 stores no statement with a variable in it, so this matters only for
    /// broken files: parentheses in a name count when matching parentheses.
    fn advance(self: *Parser) error{Unreadable}!void {
        const tokenizer = &self.tokenizer;
        tokenizer.skipBlank();
        const start = tokenizer.index;
        const rest = tokenizer.source[start..];
        if (rest.len > 0) switch (rest[0]) {
            '?', '$', '@', '#', ':' => {
                if (rest[0] != '?' and !isWordByte(if (rest.len > 1) rest[1] else null)) return error.Unreadable;
                tokenizer.index += 1;
                self.current = .{ .tag = .variable, .start = start, .end = tokenizer.index };
                return;
            },
            else => {},
        };
        self.current = try tokenizer.next();
    }

    fn expect(self: *Parser, tag: Tag) error{Unreadable}!void {
        if (!self.isTag(tag)) return error.Unreadable;
        try self.advance();
    }

    /// If the next token is the word `text`, reads it and returns true.
    fn takeWord(self: *Parser, text: []const u8) error{Unreadable}!bool {
        if (!self.isWord(text)) return false;
        try self.advance();
        return true;
    }

    fn expectWord(self: *Parser, text: []const u8) error{Unreadable}!void {
        if (!try self.takeWord(text)) return error.Unreadable;
    }

    /// Skips one word without looking at which one it is.
    fn skipWord(self: *Parser) error{Unreadable}!void {
        try self.expect(.word);
    }

    fn slice(self: *const Parser, token: Token) []const u8 {
        return self.tokenizer.source[token.start..token.end];
    }

    fn isTag(self: *const Parser, tag: Tag) bool {
        return if (self.current) |token| token.tag == tag else false;
    }

    /// Whether the current token is the unquoted word `text`, ignoring case.
    fn isWord(self: *const Parser, text: []const u8) bool {
        return self.isTag(.word) and std.ascii.eqlIgnoreCase(self.slice(self.current.?), text);
    }

    fn isTypeWord(self: *const Parser) bool {
        return self.isTag(.quoted) or (self.isTag(.word) and self.keyword() == null);
    }

    fn keyword(self: *const Parser) ?Keyword {
        return if (self.isTag(.word)) keywords.get(self.slice(self.current.?)) else null;
    }
};

const Type = struct {
    /// null if no type is written.
    text: ?[]const u8,
    /// Whether this is an `INTEGER` that sqlite3 accepts as an alias of the rowid.
    is_integer: bool,

    const none: Type = .{ .text = null, .is_integer = false };
};

/// Converts the text of a type to the form that sqlite3 remembers.
fn normalizeType(arena: Allocator, raw: []const u8) Allocator.Error!Type {
    var text = raw;
    if (raw.len >= 3) {
        // If there is no opening quote character in between, sqlite3 removes both ends without
        // checking that the last character is a quote. `[int] foo` becomes `int] fo`.
        if (isQuote(raw[0]) and std.mem.findAny(u8, raw[1 .. raw.len - 1], quotes) == null) text = raw[1 .. raw.len - 1];
        for (standard_types) |standard| {
            if (std.ascii.eqlIgnoreCase(text, standard)) return .{ .text = standard, .is_integer = std.mem.eql(u8, standard, "INTEGER") };
        }
    }
    // `"INTEGER" [x]` becomes the text `INTEGER` here, but does not count as the standard type.
    return .{ .text = try dequote(arena, text), .is_integer = false };
}

/// The content of a token of the form `x'00'`.
pub fn blobValue(arena: Allocator, raw: []const u8) (Allocator.Error || error{Unreadable})![]const u8 {
    const hex = raw[2 .. raw.len - 1];
    return std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex) catch return error.Unreadable;
}

/// Returns the content of the first quoted part and drops everything after it. If the text does not
/// start with a quote, returns it as it is.
pub fn dequote(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0 or !isQuote(text[0])) return text;
    const close: u8 = if (text[0] == '[') ']' else text[0];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == close) {
            // Two in a row are one character of the content.
            if (i + 1 >= text.len or text[i + 1] != close) break;
            i += 1;
        }
        try out.append(arena, text[i]);
    }
    return out.toOwnedSlice(arena);
}

fn isQuote(byte: u8) bool {
    return std.mem.findScalar(u8, quotes, byte) != null;
}

/// Compares only the names, types, and affinities of the columns.
fn expectColumns(expected: []const Column, sql: []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const actual = try parse(arena.allocator(), sql) orelse return error.Unreadable;
    try testing.expectEqual(expected.len, actual.columns.len);
    for (expected, actual.columns) |want, column| {
        try testing.expectEqualDeep(want, Column{ .name = column.name, .declared_type = column.declared_type, .affinity = column.affinity });
    }
}

/// The type and affinity in a table where the type of the column under test is written as `source`.
fn expectType(declared_type: ?[]const u8, affinity: Affinity, source: []const u8) !void {
    const sql = try std.fmt.allocPrint(testing.allocator, "CREATE TABLE t(c {s}, z)", .{source});
    defer testing.allocator.free(sql);
    try expectColumns(&.{
        .{ .name = "c", .declared_type = declared_type, .affinity = affinity },
        .{ .name = "z", .declared_type = null, .affinity = .blob },
    }, sql);
}

test "create_table: names and types are read past constraints and comments" {
    try expectColumns(&.{
        .{ .name = "id", .declared_type = "INTEGER", .affinity = .integer },
        .{ .name = "a,\"b", .declared_type = "VARCHAR(10)", .affinity = .text },
        .{ .name = "c]", .declared_type = null, .affinity = .blob },
        .{ .name = "d`", .declared_type = "DECIMAL ( 10 , -5 )", .affinity = .numeric },
        .{ .name = "it's", .declared_type = "DOUBLE\n PRECISION", .affinity = .real },
        .{ .name = "left", .declared_type = null, .affinity = .blob },
    },
        \\create table "t(" ( -- ),(
        \\ id integer PRIMARY KEY AUTOINCREMENT, "a,""b" VARCHAR(10) DEFAULT '),(' CHECK (id IN (1, 2)),
        \\ "c]" /* INT, */, `d``` DECIMAL ( 10 , -5 ) NOT NULL, 'it''s' DOUBLE
        \\ PRECISION, left REFERENCES u(a, b),
        \\ CONSTRAINT k UNIQUE (id, left), CHECK (id > 0) FOREIGN KEY (id) REFERENCES u
        \\) WITHOUT ROWID;
    );
    try expectColumns(&.{.{ .name = "[", .declared_type = null, .affinity = .blob }}, "CREATE TABLE []([[])");
}

test "create_table: a declared type is kept as sqlite3 keeps it" {
    try expectType(null, .blob, "");
    // Standard types become upper case. Other types stay as written, including comments.
    try expectType("TEXT", .text, "tExt");
    try expectType("ANY", .numeric, "any");
    try expectType("int /* CHAR */ x", .integer, "int /* CHAR */ x /* y */");
    try expectType("varchar /**/ ( +3 )", .text, "varchar /**/ ( +3 ) NOT NULL");
    // Quotes are removed, and what follows them is dropped.
    try expectType("INTEGER", .integer, "\"integer\"");
    try expectType("my\" type", .numeric, "\"my\"\" type\" (3)");
    try expectType("a", .numeric, "`a` [int]");
    try expectType("", .numeric, "''");
    try expectType("int] fo", .integer, "[int] foo");
}

test "create_table: GENERATED ALWAYS is not a part of the type" {
    try expectType(null, .blob, "GENERATED ALWAYS AS (1)");
    try expectType("INT", .integer, "INT /*a*/ generated /*b*/ always AS (1, ')') STORED");
    try expectType("VARCHAR(3)", .text, "VARCHAR(3) GENERATED ALWAYS AS (1)");
    try expectType("x", .numeric, "x AS (1)");
    try expectType("x generated", .numeric, "x generated AS (1)");
    try expectType("x \"generated\" always", .numeric, "x \"generated\" always");
    try expectType("generated always x", .numeric, "generated always x");
}

test "create_table: where sqlite3 versions disagree on GENERATED ALWAYS, 3.55 is followed" {
    // Up to 3.54, sqlite3 looked only at the text to remove a final ALWAYS and GENERATED, and left
    // comments in the type.
    try expectType("xgenerated always", .numeric, "xgenerated always");
    try expectType("long type name always", .numeric, "long type name always");
    try expectType("x [generated] always", .numeric, "x [generated] always");
    try expectType("floating POINT", .integer, "floating POINT /* a */ GENERATED ALWAYS AS (1)");
    try expectType("x", .numeric, "x GENERATED --a\n ALWAYS AS (1)");
}

test "create_table: the affinity rules are tried from the top" {
    for ([_]struct { []const u8, Affinity }{
        .{ "charint", .integer },
        .{ "FLOATING POINT", .integer },
        .{ "BLOBTEXT", .text },
        .{ "xclobx", .text },
        .{ "REALBLOB", .blob },
        .{ "Double", .real },
        .{ "float", .real },
        .{ "REA", .numeric },
        .{ "", .numeric },
    }) |case| {
        errdefer std.debug.print("type: {s}\n", .{case[0]});
        try testing.expectEqual(case[1], Affinity.ofType(case[0]));
    }
    try testing.expectEqual(.blob, Affinity.ofType(null));
}

test "create_table: ANY keeps values as they are only in a STRICT table" {
    const columns = [_]Column{
        .{ .name = "a", .declared_type = "ANY", .affinity = .blob },
        .{ .name = "b", .declared_type = "INT", .affinity = .integer },
    };
    try expectColumns(&columns, "CREATE TABLE t(a any, b int) strict");
    try expectColumns(&columns, "CREATE TABLE t(a any, b int) WITHOUT ROWID, STRICT");
    try expectColumns(&.{.{ .name = "a", .declared_type = "ANY", .affinity = .numeric }}, "CREATE TABLE t(a ANY) WITHOUT ROWID");
}

test "create_table: other statements are unreadable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "",
        "CREATE",
        "CREATE TABLE",
        "CREATE TABLE t",
        "CREATE TABLE t(",
        "CREATE TABLE t()",
        "CREATE TABLE t(a",
        "CREATE TABLE t(a,",
        "CREATE TABLE t(a,)",
        "CREATE TABLE t(a INT CHECK (a)",
        "CREATE TABLE t(a \"INT)",
        "CREATE TABLE t(a [INT)",
        "CREATE TABLE t(a INT) ^",
        "CREATE TABLE t(a INT(x))",
        "CREATE TABLE t(a INT(1, 2, 3))",
        "CREATE TABLE t(a (3))",
        "CREATE TABLE t(a INT(3) INT)",
        "CREATE TABLE t(a INT SELECT)",
        "CREATE TABLE t(select)",
        "CREATE TABLE t(a, CHECK (a);)",
        "CREATE TABLE t(a\x00)",
        "CREATE TABLE t AS SELECT 1",
        "CREATE VIEW t(a) AS SELECT 1",
        "CREATE VIRTUAL TABLE t USING m(a)",
    }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectEqual(null, try parse(arena.allocator(), sql));
    }
    // Nothing after the NUL that follows the statement is read.
    try testing.expectEqual(1, (try parse(arena.allocator(), "CREATE TABLE t(a)\x00^")).?.columns.len);
}

test "create_table: only CREATE VIRTUAL TABLE makes a virtual table" {
    try testing.expect(isVirtual("create /* x */ Virtual TABLE t USING m(\"a)"));
    for ([_][]const u8{ "", "CREATE VIRTUAL", "CREATE TABLE virtual(a)", "CREATE \"VIRTUAL\" TABLE t", "CREATE VIEW v AS SELECT 1", "\"" }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expect(!isVirtual(sql));
    }
}

const every_part = "CREATE TABLE \"t\"\"\"([a] \"b\"\"\" (1, -2) DEFAULT x'00', c INT GENERATED ALWAYS AS (1.5e3 != a) /* x */, CHECK (a)) STRICT -- y";

test "create_table: any bytes give columns or nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    var readable: usize = 0;
    const rounds = 50_000;
    for (0..rounds) |_| {
        _ = arena.reset(.retain_capacity);
        var buffer: [every_part.len]u8 = every_part.*;
        const from = if (random.boolean()) 0 else random.uintLessThan(usize, buffer.len);
        for (0..random.uintAtMost(usize, 3)) |_| {
            // Mostly use characters that appear in the statement, to break up pairs of parentheses
            // and quotes.
            buffer[random.uintLessThan(usize, buffer.len)] = if (random.boolean()) every_part[random.uintLessThan(usize, every_part.len)] else random.int(u8);
        }
        // Copy to the exact length, so that no readable bytes are left after the end.
        const sql = try arena.allocator().dupe(u8, buffer[from..random.intRangeAtMost(usize, from, buffer.len)]);
        const definition = try parse(arena.allocator(), sql) orelse continue;
        try testing.expect(definition.columns.len > 0);
        readable += 1;
    }
    try testing.expect(readable > 100);
    try testing.expect(readable < rounds - 100);
}

test "create_table: variables in skipped expressions are matched up by their characters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { bool, []const u8 }{
        .{ true, "? = ?1 OR :a = @b OR #c = $d" },
        .{ true, "$a(b)" },
        .{ true, "$a(b c)" },
        .{ true, "$$a" },
        .{ true, "a > 1__0" },
        .{ false, "$a(()" },
        .{ false, "$a::b" },
        .{ false, "$::a" },
        .{ false, "?1a" },
        .{ false, ": a" },
        .{ false, "a ! b" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[1]});
        const sql = try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t(a CHECK ({s}), b)", .{case[1]});
        try testing.expectEqual(case[0], try parse(arena.allocator(), sql) != null);
    }
}

test "create_table: running out of memory is reported" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            try testing.expect(try parse(arena.allocator(), every_part) != null);
        }
    }.run, .{});
}

fn expectDefinition(expected: Definition, sql: []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(expected, try parse(arena.allocator(), sql) orelse return error.Unreadable);
}

const plain: Definition = .{
    .columns = &.{},
    .primary_key = &.{},
    .rowid_alias = null,
    .record_columns = &.{},
    .without_rowid = false,
    .autoincrement = false,
    .strict = false,
    .has_check = false,
    .has_foreign_key = false,
};

test "create_table: every part of a definition is read" {
    var expected = plain;
    expected.columns = &.{
        .{ .name = "a", .declared_type = "INTEGER", .affinity = .integer },
        .{ .name = "b", .declared_type = "TEXT", .affinity = .text, .not_null = true, .default = .{ .value = .{ .text = "x" } } },
        .{ .name = "c", .declared_type = null, .affinity = .blob, .generated = .virtual },
        .{ .name = "d", .declared_type = null, .affinity = .blob, .generated = .stored },
        .{ .name = "e", .declared_type = null, .affinity = .blob, .default = .expression },
    };
    expected.primary_key = &.{0};
    expected.rowid_alias = 0;
    expected.record_columns = &.{ 0, 1, 3, 4 };
    expected.autoincrement = true;
    expected.has_check = true;
    expected.has_foreign_key = true;
    try expectDefinition(expected,
        \\CREATE TABLE t(a INTEGER PRIMARY KEY ON CONFLICT FAIL AUTOINCREMENT,
        \\ b TEXT NOT NULL ON CONFLICT IGNORE CHECK (b) DEFAULT 'x' REFERENCES u(x) MATCH FULL ON DELETE SET DEFAULT ON UPDATE NO ACTION,
        \\ c AS (a), d GENERATED ALWAYS AS (b) STORED, e DEFAULT (1 + 2))
    );

    expected = plain;
    expected.columns = &.{
        .{ .name = "a", .declared_type = "INT", .affinity = .integer },
        .{ .name = "b", .declared_type = "INTEGER", .affinity = .integer, .not_null = true },
        .{ .name = "c", .declared_type = "ANY", .affinity = .blob, .not_null = true },
    };
    expected.primary_key = &.{ 2, 1 };
    expected.record_columns = &.{ 2, 1, 0 };
    expected.without_rowid = true;
    expected.strict = true;
    try expectDefinition(expected, "CREATE TABLE t(a INT, b INTEGER, c ANY, PRIMARY KEY(C DESC, 'b', \"c\")) STRICT, WITHOUT ROWID");
}

test "create_table: only one INTEGER primary key of a rowid table is the rowid" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { ?usize, []const u8 }{
        .{ 0, "a INTEGER PRIMARY KEY)" },
        .{ 0, "a \"integer\" PRIMARY KEY ASC)" },
        .{ 1, "b, a INTEGER, PRIMARY KEY(a DESC))" },
        .{ 1, "b, a INTEGER, CONSTRAINT k PRIMARY KEY(((A) COLLATE x) DESC AUTOINCREMENT) ON CONFLICT ABORT) STRICT" },
        .{ null, "a INTEGER)" },
        .{ null, "a INTEGER PRIMARY KEY DESC)" },
        .{ null, "a INT PRIMARY KEY)" },
        .{ null, "a BIGINT, PRIMARY KEY(a))" },
        .{ null, "a INTEGER(4) PRIMARY KEY)" },
        .{ null, "a \"INTEGER\" [x] PRIMARY KEY)" },
        .{ null, "a INTEGER, b, PRIMARY KEY(a, b))" },
        .{ null, "a INTEGER, PRIMARY KEY(a, a))" },
        .{ null, "a INTEGER PRIMARY KEY) WITHOUT ROWID" },
    }) |case| {
        errdefer std.debug.print("definition: {s}\n", .{case[1]});
        const sql = try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t({s}", .{case[1]});
        try testing.expectEqual(case[0], (try parse(arena.allocator(), sql)).?.rowid_alias);
    }
}

test "create_table: repeated key columns are dropped only without a rowid and with the same collation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { key: []const usize, record: []const usize, sql: []const u8 }{
        .{ .key = &.{ 1, 1, 0 }, .record = &.{ 0, 1, 2 }, .sql = "a, b, c, PRIMARY KEY(b, b, a))" },
        .{ .key = &.{ 1, 0 }, .record = &.{ 1, 0, 2 }, .sql = "a, b, c, PRIMARY KEY(b, B COLLATE binary, a, b)) WITHOUT ROWID" },
        .{ .key = &.{ 1, 1, 0 }, .record = &.{ 1, 1, 0, 2 }, .sql = "a, b, c, PRIMARY KEY(b, b COLLATE nocase, a)) WITHOUT ROWID" },
        .{ .key = &.{1}, .record = &.{ 1, 0 }, .sql = "a, b COLLATE rtrim COLLATE \"NoCase\", v AS (a), PRIMARY KEY(b, b COLLATE nocase)) WITHOUT ROWID" },
        .{ .key = &.{}, .record = &.{ 0, 2 }, .sql = "a, v AS (a) VIRTUAL, c)" },
    }) |case| {
        errdefer std.debug.print("definition: {s}\n", .{case.sql});
        const definition = (try parse(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t({s}", .{case.sql}))).?;
        try testing.expectEqualSlices(usize, case.key, definition.primary_key);
        try testing.expectEqualSlices(usize, case.record, definition.record_columns);
    }
}

test "create_table: the last COLLATE of a column is its collation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "BINARY", "" },
        .{ "NoCase", "TEXT COLLATE NoCase NOT NULL" },
        .{ "nocase", "COLLATE rtrim DEFAULT 'COLLATE x' COLLATE \"nocase\"" },
        .{ "BINARY", "DEFAULT ('a' COLLATE nocase) CHECK (c = 'a' COLLATE nocase)" },
    }) |case| {
        errdefer std.debug.print("column: {s}\n", .{case[1]});
        // A collation in the primary key belongs only to the key.
        const sql = try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t(c {s}, z COLLATE x, PRIMARY KEY(c COLLATE y))", .{case[1]});
        const columns = (try parse(arena.allocator(), sql)).?.columns;
        try testing.expectEqualStrings(case[0], columns[0].collation);
        try testing.expectEqualStrings("x", columns[1].collation);
    }
}

test "create_table: a DEFAULT is a value or only marked as an expression" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, ?Default }{
        .{ "", null },
        .{ "DEFAULT NULL", .{ .value = .null } },
        .{ "DEFAULT 1 DEFAULT 2", .{ .value = .{ .integer = 2 } } },
        .{ "DEFAULT + /* x */ 007", .{ .value = .{ .integer = 7 } } },
        .{ "DEFAULT -9223372036854775808", .{ .value = .{ .integer = std.math.minInt(i64) } } },
        .{ "DEFAULT 9223372036854775808", .{ .value = .{ .real = 0x1p63 } } },
        .{ "DEFAULT -1_0.2_5E+1", .{ .value = .{ .real = -102.5 } } },
        .{ "DEFAULT .5", .{ .value = .{ .real = 0.5 } } },
        .{ "DEFAULT 1e999", .{ .value = .{ .real = std.math.inf(f64) } } },
        .{ "DEFAULT -0x1_F", .{ .value = .{ .integer = -31 } } },
        .{ "DEFAULT 0X0ffffffffffffffff", .{ .value = .{ .integer = -1 } } },
        .{ "DEFAULT 0x10000000000000000", .expression },
        .{ "DEFAULT -0x8000000000000000", .expression },
        .{ "DEFAULT true NOT NULL", .{ .value = .{ .integer = 1 } } },
        .{ "DEFAULT False", .{ .value = .{ .integer = 0 } } },
        .{ "DEFAULT 'TRUE'", .{ .value = .{ .text = "TRUE" } } },
        .{ "DEFAULT 'it''s'", .{ .value = .{ .text = "it's" } } },
        .{ "DEFAULT bare", .{ .value = .{ .text = "bare" } } },
        .{ "DEFAULT [current_time]", .{ .value = .{ .text = "current_time" } } },
        .{ "DEFAULT X'0aFF'", .{ .value = .{ .blob = "\x0a\xff" } } },
        .{ "DEFAULT x''", .{ .value = .{ .blob = "" } } },
        .{ "DEFAULT current_TIME", .expression },
        .{ "DEFAULT CURRENT_DATE", .expression },
        .{ "DEFAULT CURRENT_TIMESTAMP", .expression },
        .{ "DEFAULT (5)", .expression },
        .{ "DEFAULT -'5'", .expression },
        .{ "DEFAULT -NULL", .expression },
        .{ "REFERENCES u ON DELETE SET DEFAULT ON UPDATE SET NULL", null },
    }) |case| {
        errdefer std.debug.print("column: {s}\n", .{case[0]});
        const sql = try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t(c {s}, z)", .{case[0]});
        try testing.expectEqualDeep(case[1], (try parse(arena.allocator(), sql)).?.columns[0].default);
    }
}

test "create_table: the words of a mark in names, strings and comments do not set it" {
    const words = "CHECK (a) REFERENCES u FOREIGN KEY GENERATED ALWAYS AS (1) STRICT WITHOUT ROWID AUTOINCREMENT";
    const sql = "CREATE TABLE \"" ++ words ++ "\"(strict /* " ++ words ++ " */, \"" ++ words ++ "\" [" ++ words ++ "], generated DEFAULT '" ++ words ++
        "' -- " ++ words ++ "\n, virtual CONSTRAINT strict DEFAULT generated, UNIQUE (strict)) -- STRICT";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const definition = (try parse(arena.allocator(), sql)).?;
    try testing.expectEqual(4, definition.columns.len);
    try testing.expect(!definition.hasGenerated());
    var marks = definition;
    marks.columns = &.{};
    marks.record_columns = &.{};
    try testing.expectEqualDeep(plain, marks);
}

test "create_table: broken constraints and options are unreadable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "a PRIMARY)",
        "a PRIMARY KEY PRIMARY KEY)",
        "a PRIMARY KEY, PRIMARY KEY(a))",
        "a, PRIMARY KEY(b))",
        "a, PRIMARY KEY())",
        "a, PRIMARY KEY((a))",
        "a, PRIMARY KEY(a))) STRICT",
        "a, PRIMARY KEY(a + 1))",
        "a NOT)",
        "a DEFAULT)",
        "a DEFAULT -)",
        "a DEFAULT - -5)",
        "a DEFAULT *)",
        "a DEFAULT SELECT)",
        "a DEFAULT 1_)",
        "a DEFAULT 1__0)",
        "a DEFAULT 1_.5)",
        "a DEFAULT (1)",
        "a DEFAULT (1;2))",
        "a REFERENCES)",
        "a REFERENCES u ON)",
        "a REFERENCES u ON DELETE SET)",
        "a NOT NULL GENERATED AS (1))",
        "a INT(3) GENERATED ALWAYS)",
        "a AS 1)",
        "a UNIQUE,)",
        "a, UNIQUE (a),)",
        "a, UNIQUE)",
        "a, FOREIGN KEY (a))",
        "a, FOREIGN KEY (a) REFERENCES u NOT)",
        "a) STRICT STRICT",
        "a) STRICT,",
        "a) WITHOUT",
        "a) \"STRICT\"",
    }) |rest| {
        errdefer std.debug.print("definition: {s}\n", .{rest});
        try testing.expectEqual(null, try parse(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t({s}", .{rest})));
    }
}

const every_constraint = "CREATE TABLE t(a INTEGER PRIMARY KEY DESC DEFAULT -1_0.5e3, b DEFAULT 0x1F COLLATE c REFERENCES u(x) ON DELETE SET NULL NOT DEFERRABLE, " ++
    "c AS (a) STORED, d DEFAULT 'x' NOT NULL, CONSTRAINT k CHECK (a), FOREIGN KEY (b) REFERENCES u, UNIQUE (b)) STRICT, WITHOUT ROWID";
const every_key = "CREATE TABLE t(a INTEGER, b COLLATE c, c AS (a), PRIMARY KEY(((b)) COLLATE d DESC, a, \"B\", 'a')) WITHOUT ROWID, STRICT";

test "create_table: the parts of any readable definition agree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for ([_][]const u8{ every_constraint, every_key }) |source| {
        var readable: usize = 0;
        const rounds = 20_000;
        for (0..rounds) |_| {
            _ = arena.reset(.retain_capacity);
            const sql = try arena.allocator().dupe(u8, source);
            for (0..random.uintAtMost(usize, 4)) |_| sql[random.uintLessThan(usize, sql.len)] = source[random.uintLessThan(usize, source.len)];
            errdefer std.debug.print("sql: {s}\n", .{sql});
            const definition = try parse(arena.allocator(), sql) orelse continue;
            readable += 1;
            for (definition.primary_key) |index| try testing.expect(index < definition.columns.len);
            if (definition.rowid_alias) |index| try testing.expectEqualSlices(usize, &.{index}, definition.primary_key);
            for (definition.columns, 0..) |column, i| {
                const is_key = definition.without_rowid and std.mem.findScalar(usize, definition.primary_key, i) != null;
                const is_stored = std.mem.findScalar(usize, definition.record_columns, i) != null;
                try testing.expectEqual(is_key or column.generated != .virtual, is_stored);
            }
        }
        try testing.expect(readable > 1000);
        try testing.expect(readable < rounds - 1000);
    }
}

test "create_table: running out of memory in constraints is reported" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            for ([_][]const u8{ every_constraint, every_key }) |sql| {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                try testing.expect(try parse(arena.allocator(), sql) != null);
            }
        }
    }.run, .{});
}

test "create_table: a long collation and many key terms need memory only in line with the statement" {
    const gpa = testing.allocator;
    const collation: [20_000]u8 = @splat('X');
    const same_collation: [collation.len]u8 = @splat('x');
    const term_count = 20_000;
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(gpa);
    try sql.print(gpa, "CREATE TABLE t(a COLLATE {s}, b, PRIMARY KEY(b", .{&collation});
    for (0..term_count) |_| try sql.appendSlice(gpa, ",a");
    // The same name as the column's collation is a repeat, and a different name is a separate term.
    try sql.print(gpa, ", a COLLATE {s}, a COLLATE y)) WITHOUT ROWID", .{&same_collation});

    // Copying the collation name for each term would take more than 400 MB.
    const buffer = try gpa.alloc(u8, 16 * 1024 * 1024);
    defer gpa.free(buffer);
    var limited: std.heap.FixedBufferAllocator = .init(buffer);
    const definition = (try parse(limited.allocator(), sql.items)).?;
    try testing.expectEqualSlices(usize, &.{ 1, 0, 0 }, definition.primary_key);
    try testing.expectEqualSlices(usize, &.{ 1, 0, 0 }, definition.record_columns);
}

/// Writes the indexes as `b DESC, a NOCASE; c`, with a `*` after the primary key.
fn formatIndexes(arena: Allocator, parsed: Parsed) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parsed.automatic_indexes orelse return "unknown", 0..) |index, i| {
        if (i > 0) try out.appendSlice(arena, "; ");
        for (index.key, 0..) |column, j| {
            if (j > 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, parsed.definition.columns[column.source.column].name);
            if (!std.mem.eql(u8, column.collation, "BINARY")) try out.print(arena, " {s}", .{column.collation});
            if (column.is_descending) try out.appendSlice(arena, " DESC");
        }
        if (index.is_primary_key) try out.append(arena, '*');
    }
    return out.items;
}

test "create_table: the automatic indexes are numbered and ordered as in sqlite3" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "", "a, b)" },
        .{ "", "a INTEGER PRIMARY KEY, b)" },
        .{ "a", "a INTEGER PRIMARY KEY UNIQUE, b)" },
        .{ "a DESC*; b", "a INTEGER PRIMARY KEY DESC, b UNIQUE)" },
        .{ "b; c NOCASE; c BINARY_, b DESC", "a INTEGER PRIMARY KEY, b UNIQUE, c UNIQUE COLLATE NOCASE, UNIQUE(c), UNIQUE(c COLLATE BINARY_, b DESC))" },
        // The collation of the column is the last one, even if it is written after the constraint.
        .{ "a y; a x", "a UNIQUE COLLATE x UNIQUE COLLATE y, UNIQUE(a), UNIQUE(a COLLATE x))" },
        // Repeats are left out whatever their sort order is. The first one decides.
        .{ "a*; b, a", "a UNIQUE PRIMARY KEY DESC, b, UNIQUE(b, a), UNIQUE(b DESC, a), UNIQUE('A'))" },
        .{ "a DESC*", "a INT, UNIQUE(a DESC), PRIMARY KEY(a))" },
        .{ "b, b, a*; b, a", "a, b, PRIMARY KEY(b, b, a), UNIQUE(b, a))" },
        // Without a rowid.
        .{ "c; b DESC, a*", "a, b, c UNIQUE, PRIMARY KEY(b DESC, a)) WITHOUT ROWID" },
        .{ "a, b DESC, a x*; a, b; b, b", "a, b, PRIMARY KEY(a, a, b DESC, a COLLATE x), UNIQUE(a, b), UNIQUE(b, b)) WITHOUT ROWID" },
        .{ "b; a*", "a INTEGER PRIMARY KEY, b UNIQUE) WITHOUT ROWID" },
        .{ "a DESC*; b", "a INTEGER PRIMARY KEY DESC, b UNIQUE) WITHOUT ROWID" },
        .{ "b; b, a x; a x DESC*", "a INTEGER COLLATE x, b UNIQUE, PRIMARY KEY(a COLLATE y DESC), UNIQUE(b, a)) WITHOUT ROWID" },
        .{ "a*", "a INTEGER, UNIQUE(a), PRIMARY KEY(a DESC)) WITHOUT ROWID" },
        // sqlite3 refuses these, so there is no telling.
        .{ "unknown", "a UNIQUE, UNIQUE(a + 1))" },
        .{ "unknown", "a UNIQUE, UNIQUE(b))" },
        .{ "unknown", "a UNIQUE, UNIQUE())" },
        .{ "unknown", "a UNIQUE) WITHOUT ROWID" },
    }) |case| {
        errdefer std.debug.print("definition: {s}\n", .{case[1]});
        const sql = try std.fmt.allocPrint(arena.allocator(), "CREATE TABLE t({s}", .{case[1]});
        const parsed = (try parseWithIndexes(arena.allocator(), sql)).?;
        try testing.expectEqualStrings(case[0], try formatIndexes(arena.allocator(), parsed));
    }
}

test "create_table: many constraints need memory only in line with the statement" {
    const gpa = testing.allocator;
    const collation: [20_000]u8 = @splat('X');
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(gpa);
    try sql.print(gpa, "CREATE TABLE t(a COLLATE {s}, b, PRIMARY KEY(b", .{&collation});
    for (0..10_000) |_| try sql.appendSlice(gpa, ",a");
    try sql.append(gpa, ')');
    for (0..10_000) |_| try sql.appendSlice(gpa, ",UNIQUE(a,b)");
    try sql.appendSlice(gpa, ") WITHOUT ROWID");

    const buffer = try gpa.alloc(u8, 32 * 1024 * 1024);
    defer gpa.free(buffer);
    var limited: std.heap.FixedBufferAllocator = .init(buffer);
    const indexes = (try parseWithIndexes(limited.allocator(), sql.items)).?.automatic_indexes.?;
    try testing.expectEqual(2, indexes.len);
    for (indexes) |index| try testing.expectEqual(2, index.key.len);
}

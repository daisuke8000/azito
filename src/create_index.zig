//! Takes from a `CREATE INDEX` statement what is needed to know the order of its items.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dequote = @import("create_table.zig").dequote;
const Error = @import("sql_expression.zig").Error;
const Expression = @import("sql_expression.zig").Expression;
const Tokens = @import("sql_expression.zig").Parser;
const testing = std.testing;

/// What a `CREATE INDEX` statement says.
pub const Statement = struct {
    table_name: []const u8,
    /// In the order they are written.
    terms: []const Term,
    /// Whether there is a `WHERE`, so that some rows are not in the index. What follows it is not read.
    is_partial: bool,
};

/// One term in the parentheses of a `CREATE INDEX`.
pub const Term = struct {
    /// null if it is an expression. If the table has no column with this name, sqlite3 can take it as
    /// a constant.
    column_name: ?[]const u8,
    /// The name in the `COLLATE` around the whole term. null if there is none.
    collation: ?[]const u8,
    is_descending: bool,
};

/// Returns null for a statement that does not follow the grammar of `CREATE INDEX name ON table(...)`,
/// which is the form that sqlite3 stores, or that has an expression that is not supported. Whether
/// sqlite3 would refuse one of the expressions is not checked. `sql` is UTF-8. The result is owned by
/// `arena` and also points into `sql`.
pub fn parse(arena: Allocator, sql: []const u8) Allocator.Error!?Statement {
    // sqlite3 reads only up to the first NUL.
    const source = sql[0 .. std.mem.findScalar(u8, sql, 0) orelse sql.len];
    var tokens: Tokens = .{ .arena = arena, .tokenizer = .{ .source = source } };
    return statement(&tokens) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unreadable, error.Syntax, error.TooDeep, error.VariableOutOfRange, error.Unsupported => null,
    };
}

fn statement(tokens: *Tokens) Error!Statement {
    tokens.advance();
    try tokens.expectWord("CREATE");
    _ = tokens.takeWord("UNIQUE");
    try tokens.expectWord("INDEX");
    _ = try takeName(tokens);
    try tokens.expectWord("ON");
    const table_name = try takeName(tokens);
    try tokens.expect(.left_paren);
    var terms: std.ArrayList(Term) = .empty;
    while (true) {
        try terms.append(tokens.arena, try readTerm(tokens));
        if (!tokens.takeTag(.comma)) break;
    }
    try tokens.expect(.right_paren);
    const is_partial = tokens.takeWord("WHERE");
    if (!is_partial and !tokens.isTag(.semicolon) and !tokens.isAtEnd()) return error.Syntax;
    return .{ .table_name = table_name, .terms = terms.items, .is_partial = is_partial };
}

fn takeName(tokens: *Tokens) Error![]const u8 {
    if (!tokens.isAtName()) return error.Syntax;
    const name = try dequote(tokens.arena, tokens.slice(tokens.current.?));
    tokens.advance();
    return name;
}

fn readTerm(tokens: *Tokens) Error!Term {
    const whole = (try tokens.read()).expression;
    const is_descending = tokens.takeWord("DESC");
    if (!is_descending) _ = tokens.takeWord("ASC");

    var operand = whole;
    var collate_count: usize = 0;
    while (operand == .collate) : (collate_count += 1) operand = operand.collate.operand.*;
    return .{
        .column_name = switch (operand) {
            .name => |name| if (name.table == null) name.column.text else null,
            // sqlite3 takes text as a name, but not if it is below more than one `COLLATE`.
            .text => |text| if (collate_count <= 1) text else null,
            else => null,
        },
        .collation = if (whole == .collate) whole.collate.collation else null,
        .is_descending = is_descending,
    };
}

test "create_index: terms are columns or expressions, with a collation and a sort order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { ?[]const u8, ?[]const u8, bool, []const u8 }{
        .{ "a", null, false, "a" },
        .{ "a", null, false, "a ASC" },
        .{ "a", null, true, "((a)) desc" },
        .{ "a b", "x", true, "\"a b\" COLLATE x DESC" },
        .{ "a", "y", false, "((a) COLLATE x) COLLATE [y]" },
        .{ "a", "x", false, "('a') COLLATE x" },
        .{ null, "y", false, "'a' COLLATE x COLLATE y" },
        .{ null, null, false, "+a" },
        .{ null, null, true, "a || 'x' COLLATE y DESC" },
        .{ null, "y", false, "(a || 'x') COLLATE y" },
        .{ null, "y", false, "-a COLLATE y" },
        .{ null, null, false, "abs(a, b)" },
        .{ null, null, false, "t.a" },
        .{ null, null, false, "1" },
        .{ null, null, false, "NULL" },
    }) |case| {
        errdefer std.debug.print("term: {s}\n", .{case[3]});
        const sql = try std.fmt.allocPrint(arena.allocator(), "CREATE INDEX i ON t({s}, z)", .{case[3]});
        const read = (try parse(arena.allocator(), sql)).?;
        try testing.expectEqualDeep(Statement{
            .table_name = "t",
            .terms = &.{
                .{ .column_name = case[0], .collation = case[1], .is_descending = case[2] },
                .{ .column_name = "z", .collation = null, .is_descending = false },
            },
            .is_partial = false,
        }, read);
    }
}

test "create_index: the table and a WHERE are found past names and comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "t", false, "CREATE INDEX \"i ON u(\" /* ON v( */ ON t(a) -- WHERE" },
        .{ "it's", false, "create unique index i on 'it''s'(a);" },
        .{ "t", true, "CREATE INDEX i ON [t](a) WHERE a > 0" },
        .{ "t", true, "CREATE INDEX i ON t(a) WHERE ^" },
        .{ "t", false, "CREATE INDEX i ON t(a)\x00 WHERE a" },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[2]});
        const read = (try parse(arena.allocator(), case[2])).?;
        try testing.expectEqualStrings(case[0], read.table_name);
        try testing.expectEqual(case[1], read.is_partial);
        try testing.expectEqual(1, read.terms.len);
    }
}

test "create_index: other statements are unreadable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "",
        "CREATE",
        "CREATE TABLE t(a)",
        "CREATE INDEX i",
        "CREATE INDEX i ON t",
        "CREATE INDEX i ON t(",
        "CREATE INDEX i ON t()",
        "CREATE INDEX i ON t(a",
        "CREATE INDEX i ON t(a,)",
        "CREATE INDEX i ON t(a b)",
        "CREATE INDEX i ON t(a DESC ASC)",
        "CREATE INDEX i ON t(a NULLS FIRST)",
        "CREATE INDEX i ON t(a) b",
        "CREATE INDEX i ON t(a) ^",
        "CREATE INDEX i ON t(\"a)",
        "CREATE INDEX i ON t((SELECT 1))",
        "CREATE INDEX select ON t(a)",
    }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectEqual(null, try parse(arena.allocator(), sql));
    }
}

test "create_index: any bytes give terms or nothing, and running out of memory is reported" {
    const every_part = "CREATE UNIQUE INDEX \"i\" ON [t](a COLLATE x DESC, (b + 1) COLLATE y, abs(c), 'd' ASC) WHERE a > 0";
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            try testing.expectEqual(4, (try parse(arena.allocator(), every_part)).?.terms.len);
        }
    }.run, .{});

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    var readable: usize = 0;
    const rounds = 20_000;
    for (0..rounds) |_| {
        _ = arena.reset(.retain_capacity);
        const sql = try arena.allocator().dupe(u8, every_part[0..random.intRangeAtMost(usize, every_part.len / 2, every_part.len)]);
        for (0..random.uintAtMost(usize, 3)) |_| {
            sql[random.uintLessThan(usize, sql.len)] = if (random.boolean()) every_part[random.uintLessThan(usize, every_part.len)] else random.int(u8);
        }
        const read = try parse(arena.allocator(), sql) orelse continue;
        try testing.expect(read.terms.len > 0);
        readable += 1;
    }
    try testing.expect(readable > 100);
    try testing.expect(readable < rounds - 100);
}

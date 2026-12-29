//! Reads an SQL expression into a tree, with the same grammar and precedence as sqlite3 3.55, and
//! writes a tree back as text.
//!
//! No value is computed, and no name is looked up. These are refused with `error.Unsupported`:
//! subqueries, row values, `CASE`, `BETWEEN`, `IN`, `RAISE`, `CURRENT_TIME` and its relatives,
//! variables, and `FILTER`, `OVER` and `ORDER BY` in a function call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const blobValue = @import("create_table.zig").blobValue;
const dequote = @import("create_table.zig").dequote;
const keywords = @import("create_table.zig").keywords;
const readNumber = @import("sql_token.zig").readNumber;
const Tag = @import("sql_token.zig").Tag;
const Token = @import("sql_token.zig").Token;
const Tokenizer = @import("sql_token.zig").Tokenizer;
const testing = std.testing;

/// The largest depth of a tree. A constant or a name has a depth of 1, and every operator, function,
/// `CAST` and `COLLATE` adds 1 to its deepest operand. Parentheses add nothing. This is the default
/// limit of sqlite3. sqlite3 also refuses parentheses that are thousands deep, but here they are read.
pub const max_depth = 1000;

/// The errors of reading an expression.
pub const Error = Allocator.Error || error{
    /// The text cannot be split into tokens, or a number has a `_` in a wrong place.
    Unreadable,
    /// The tokens do not follow the grammar, or something is left after the expression.
    Syntax,
    /// The tree would be deeper than `max_depth`.
    TooDeep,
    /// The expression uses something that is not read yet.
    Unsupported,
};

/// A name, without its quotes.
pub const Identifier = struct {
    text: []const u8,
    quote: Quote = .none,

    /// How the name was quoted. This can change what the name means.
    pub const Quote = enum {
        /// If there is no such column, `true` and `false` are constants.
        none,
        /// `"a"`. If there is no such column, sqlite3 can take it as text.
        double,
        /// `` `a` ``, `[a]`, or `'a'`. It is always a name.
        other,
    };
};

/// A name that is used as a value.
pub const Name = struct {
    /// The database. There is one only if there is a table too.
    schema: ?Identifier = null,
    table: ?Identifier = null,
    column: Identifier,
};

/// An operator with one operand.
pub const UnaryOperator = enum {
    not,
    negate,
    /// Changes no value, but the result is not a column any more.
    plus,
    bit_not,
    /// `ISNULL`
    is_null,
    /// `NOTNULL` or `NOT NULL`.
    not_null,
};

/// An operator with two operands.
pub const BinaryOperator = enum {
    @"or",
    @"and",
    equal,
    not_equal,
    /// `IS` or `IS NOT DISTINCT FROM`.
    is,
    /// `IS NOT` or `IS DISTINCT FROM`.
    is_not,
    less,
    less_equal,
    greater,
    greater_equal,
    bit_and,
    bit_or,
    shift_left,
    shift_right,
    add,
    subtract,
    multiply,
    divide,
    remainder,
    concat,
    /// `->`
    arrow,
    /// `->>`
    long_arrow,

    fn ofTag(tag: Tag) ?BinaryOperator {
        return switch (tag) {
            .equal => .equal,
            .not_equal => .not_equal,
            .less => .less,
            .less_equal => .less_equal,
            .greater => .greater,
            .greater_equal => .greater_equal,
            .ampersand => .bit_and,
            .pipe => .bit_or,
            .shift_left => .shift_left,
            .shift_right => .shift_right,
            .plus => .add,
            .minus => .subtract,
            .star => .multiply,
            .slash => .divide,
            .percent => .remainder,
            .concat => .concat,
            .arrow => .arrow,
            .long_arrow => .long_arrow,
            else => null,
        };
    }

    fn precedence(self: BinaryOperator) Precedence {
        return switch (self) {
            .@"or" => .@"or",
            .@"and" => .@"and",
            .equal, .not_equal, .is, .is_not => .equality,
            .less, .less_equal, .greater, .greater_equal => .comparison,
            .bit_and, .bit_or, .shift_left, .shift_right => .bitwise,
            .add, .subtract => .additive,
            .multiply, .divide, .remainder => .multiplicative,
            .concat, .arrow, .long_arrow => .concat,
        };
    }

    fn symbol(self: BinaryOperator) []const u8 {
        return switch (self) {
            .@"or" => "OR",
            .@"and" => "AND",
            .equal => "=",
            .not_equal => "<>",
            .is => "IS",
            .is_not => "IS NOT",
            .less => "<",
            .less_equal => "<=",
            .greater => ">",
            .greater_equal => ">=",
            .bit_and => "&",
            .bit_or => "|",
            .shift_left => "<<",
            .shift_right => ">>",
            .add => "+",
            .subtract => "-",
            .multiply => "*",
            .divide => "/",
            .remainder => "%",
            .concat => "||",
            .arrow => "->",
            .long_arrow => "->>",
        };
    }
};

/// An operator that compares a value with a pattern.
pub const MatchOperator = enum {
    like,
    glob,
    regexp,
    match,

    fn symbol(self: MatchOperator) []const u8 {
        return switch (self) {
            .like => "LIKE",
            .glob => "GLOB",
            .regexp => "REGEXP",
            .match => "MATCH",
        };
    }
};

/// One node of the tree, with everything below it. `parse` makes no tree deeper than `max_depth`, so
/// it is safe to walk one by recursion.
pub const Expression = union(enum) {
    null,
    /// The text of the number, without a sign. Whether 9223372036854775808 is an integer, and
    /// whether a hexadecimal number is too big, depends on a `negate` right above it, so
    /// `sql_token.readNumber` has to read it together with that.
    number: []const u8,
    text: []const u8,
    blob: []const u8,
    name: Name,
    unary: Unary,
    binary: Binary,
    match: Match,
    collate: Collate,
    cast: Cast,
    call: Call,

    /// An operator and its operand.
    pub const Unary = struct {
        operator: UnaryOperator,
        operand: *const Expression,
    };

    /// An operator and its operands.
    pub const Binary = struct {
        operator: BinaryOperator,
        left: *const Expression,
        right: *const Expression,
    };

    /// `value LIKE pattern ESCAPE escape`. `NOT LIKE` is a `not` above it.
    pub const Match = struct {
        operator: MatchOperator,
        value: *const Expression,
        pattern: *const Expression,
        /// null if there is no `ESCAPE`.
        escape: ?*const Expression,
    };

    /// `operand COLLATE collation`
    pub const Collate = struct {
        operand: *const Expression,
        collation: []const u8,
    };

    /// `CAST(operand AS type_name)`
    pub const Cast = struct {
        operand: *const Expression,
        /// `Affinity.ofType` tells what to convert to. Empty if no type is written.
        type_name: []const u8,
    };

    /// A function call. Whether there is such a function, and whether it takes these arguments, is not
    /// checked.
    pub const Call = struct {
        name: Identifier,
        arguments: []const Expression = &.{},
        /// Whether there is a `*` in place of the arguments.
        has_star: bool = false,
        /// Whether there is a `DISTINCT` before the arguments.
        is_distinct: bool = false,
    };

    /// Writes SQL that reads back as the same tree, whatever the precedence is, because every
    /// operator is in parentheses with its operands.
    pub fn format(self: *const Expression, out: *Io.Writer) Io.Writer.Error!void {
        switch (self.*) {
            .null => try out.writeAll("NULL"),
            .number => |digits| try out.writeAll(digits),
            .text => |text| try writeQuoted(out, '\'', text),
            .blob => |bytes| try out.print("X'{X}'", .{bytes}),
            .name => |name| {
                for ([_]?Identifier{ name.schema, name.table }) |part| {
                    try writeIdentifier(out, part orelse continue);
                    try out.writeByte('.');
                }
                try writeIdentifier(out, name.column);
            },
            .unary => |unary| switch (unary.operator) {
                .not => try out.print("(NOT {f})", .{unary.operand}),
                .negate => try out.print("(-{f})", .{unary.operand}),
                .plus => try out.print("(+{f})", .{unary.operand}),
                .bit_not => try out.print("(~{f})", .{unary.operand}),
                .is_null => try out.print("({f} ISNULL)", .{unary.operand}),
                .not_null => try out.print("({f} NOTNULL)", .{unary.operand}),
            },
            .binary => |binary| try out.print("({f} {s} {f})", .{ binary.left, binary.operator.symbol(), binary.right }),
            .match => |match| {
                try out.print("({f} {s} {f}", .{ match.value, match.operator.symbol(), match.pattern });
                if (match.escape) |escape| try out.print(" ESCAPE {f}", .{escape});
                try out.writeByte(')');
            },
            .collate => |collate| {
                try out.print("({f} COLLATE ", .{collate.operand});
                try writeQuoted(out, '"', collate.collation);
                try out.writeByte(')');
            },
            .cast => |cast| {
                try out.print("CAST({f} AS ", .{cast.operand});
                try writeQuoted(out, '"', cast.type_name);
                try out.writeByte(')');
            },
            .call => |call| {
                try writeIdentifier(out, call.name);
                try out.writeByte('(');
                if (call.is_distinct) try out.writeAll("DISTINCT ");
                if (call.has_star) try out.writeByte('*');
                for (call.arguments, 0..) |*argument, i| {
                    if (i > 0) try out.writeAll(", ");
                    try argument.format(out);
                }
                try out.writeByte(')');
            },
        }
    }
};

fn writeIdentifier(out: *Io.Writer, identifier: Identifier) Io.Writer.Error!void {
    switch (identifier.quote) {
        .none => try out.writeAll(identifier.text),
        .double => try writeQuoted(out, '"', identifier.text),
        .other => try writeQuoted(out, '`', identifier.text),
    }
}

fn writeQuoted(out: *Io.Writer, quote: u8, text: []const u8) Io.Writer.Error!void {
    try out.writeByte(quote);
    for (text) |byte| {
        if (byte == quote) try out.writeByte(quote);
        try out.writeByte(byte);
    }
    try out.writeByte(quote);
}

/// Reads `source`, which must hold one expression and nothing else. As in sqlite3, it ends at the
/// first NUL. The result is owned by `arena` and also points into `source`.
pub fn parse(arena: Allocator, source: []const u8) Error!Expression {
    const end = std.mem.findScalar(u8, source, 0) orelse source.len;
    var parser: Parser = .{ .arena = arena, .tokenizer = .{ .source = source[0..end] } };
    return parser.read();
}

/// How strongly operators bind, from the weakest. Those of the same strength group from the left.
const Precedence = enum {
    @"or",
    @"and",
    not,
    /// Also `LIKE` and its relatives, `ISNULL`, and `NOTNULL`.
    equality,
    comparison,
    bitwise,
    additive,
    multiplicative,
    concat,
    collate,
    /// `-`, `+` and `~` before an operand.
    sign,

    const weakest: Precedence = .@"or";
};

/// Something that was read, but whose last operand is not complete yet.
const Pending = union(enum) {
    unary: UnaryOperator,
    binary: BinaryOperator,
    match: struct { operator: MatchOperator, is_negated: bool, has_escape: bool = false },
    /// The rest are opened by a `(`, and only its `)` completes them.
    parenthesis,
    cast,
    call: struct {
        name: Identifier,
        is_distinct: bool,
        /// The index in `Parser.operands` of the first argument.
        first_argument: usize,
    },

    /// Returns null if this is opened by a `(`.
    fn precedence(self: Pending) ?Precedence {
        return switch (self) {
            .unary => |operator| if (operator == .not) .not else .sign,
            .binary => |operator| operator.precedence(),
            .match => .equality,
            .parenthesis, .cast, .call => null,
        };
    }
};

/// Keeps what is not complete in lists instead of calling itself, so that no input can use up the
/// stack, however deep its parentheses are.
const Parser = struct {
    arena: Allocator,
    tokenizer: Tokenizer,
    /// The next token to read. null at the end.
    current: ?Token = null,
    /// The operands that are complete, but not yet part of a larger one.
    operands: std.ArrayList(Operand) = .empty,
    pending: std.ArrayList(Pending) = .empty,

    const Operand = struct {
        expression: Expression,
        depth: usize,
    };

    fn read(self: *Parser) Error!Expression {
        try self.advance();
        while (true) {
            while (!try self.startOperand()) {}
            while (self.current) |token| {
                if (try self.continueOperand(token)) break;
            } else {
                try self.complete(.weakest);
                // Something is left only if a `(` has no `)`.
                if (self.pending.items.len > 0) return error.Syntax;
                return self.operands.items[0].expression;
            }
        }
    }

    /// Reads a constant, a name, or something that comes before an operand. Returns whether an
    /// operand is complete now.
    fn startOperand(self: *Parser) Error!bool {
        const token = self.current orelse return error.Syntax;
        const text = self.slice(token);
        try self.advance();
        switch (token.tag) {
            .left_paren => {
                for ([_][]const u8{ "SELECT", "VALUES", "WITH" }) |word| if (self.isWord(word)) return error.Unsupported;
                return self.expectOperand(.parenthesis);
            },
            .minus => return self.expectOperand(.{ .unary = .negate }),
            .plus => return self.expectOperand(.{ .unary = .plus }),
            .tilde => return self.expectOperand(.{ .unary = .bit_not }),
            .number => {
                _ = readNumber(self.arena, text, false) catch |err| switch (err) {
                    // Whoever computes the value finds this again.
                    error.HexTooBig => {},
                    error.Unreadable, error.OutOfMemory => |e| return e,
                };
                try self.push(.{ .number = text }, 0);
            },
            .blob => try self.push(.{ .blob = try blobValue(self.arena, text) }, 0),
            .quoted => {
                if (text[0] != '\'' or self.isTag(.dot)) return self.nameOrCall(text);
                try self.push(.{ .text = try dequote(self.arena, text) }, 0);
            },
            .word => return self.startWord(text),
            .variable => return error.Unsupported,
            else => return error.Syntax,
        }
        return true;
    }

    /// `startOperand` for `text`, an unquoted word that was just read.
    fn startWord(self: *Parser, text: []const u8) Error!bool {
        if (std.ascii.eqlIgnoreCase(text, "NOT")) return self.expectOperand(.{ .unary = .not });
        if (std.ascii.eqlIgnoreCase(text, "NULL")) {
            try self.push(.null, 0);
            return true;
        }
        // These two are names only where nothing but a name can be, as after a dot.
        if (std.ascii.eqlIgnoreCase(text, "CAST")) {
            try self.expect(.left_paren);
            return self.expectOperand(.cast);
        }
        if (std.ascii.eqlIgnoreCase(text, "RAISE")) return if (self.isTag(.left_paren)) error.Unsupported else error.Syntax;
        for ([_][]const u8{ "CASE", "EXISTS", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP" }) |word| {
            if (std.ascii.eqlIgnoreCase(text, word)) return error.Unsupported;
        }
        if (!isName(text)) return error.Syntax;
        return self.nameOrCall(text);
    }

    /// Reads the rest of a name or a call that starts with the name `text`.
    fn nameOrCall(self: *Parser, text: []const u8) Error!bool {
        var last = try self.identifier(text);
        if (self.isTag(.left_paren)) return self.startCall(last);
        var name: Name = .{ .column = last };
        while (name.schema == null and self.isTag(.dot)) {
            try self.advance();
            const token = self.current orelse return error.Syntax;
            const part = self.slice(token);
            if (token.tag != .quoted and !(token.tag == .word and isName(part))) return error.Syntax;
            last = try self.identifier(part);
            name = .{ .schema = name.table, .table = name.column, .column = last };
            try self.advance();
        }
        try self.push(.{ .name = name }, 0);
        return true;
    }

    fn startCall(self: *Parser, name: Identifier) Error!bool {
        try self.expect(.left_paren);
        if (self.isTag(.star)) {
            try self.advance();
            try self.expect(.right_paren);
            try self.pushCall(.{ .name = name, .has_star = true }, 0);
            return true;
        }
        const is_distinct = try self.takeWord("DISTINCT");
        // `ALL` is what happens without it too.
        if (!is_distinct) _ = try self.takeWord("ALL");
        if (self.isTag(.right_paren)) {
            try self.advance();
            try self.pushCall(.{ .name = name, .is_distinct = is_distinct }, 0);
            return true;
        }
        return self.expectOperand(.{ .call = .{
            .name = name,
            .is_distinct = is_distinct,
            .first_argument = self.operands.items.len,
        } });
    }

    /// Reads what follows a complete operand, starting with `token`, the current one. Returns
    /// whether another operand must follow.
    fn continueOperand(self: *Parser, token: Token) Error!bool {
        switch (token.tag) {
            .word => return self.continueWord(),
            .right_paren => {
                try self.advance();
                try self.complete(.weakest);
                switch (self.pending.pop() orelse return error.Syntax) {
                    .parenthesis => {},
                    .call => |call| {
                        const arguments = self.operands.items[call.first_argument..];
                        const expressions = try self.arena.alloc(Expression, arguments.len);
                        var depth: usize = 0;
                        for (expressions, arguments) |*expression, argument| {
                            expression.* = argument.expression;
                            depth = @max(depth, argument.depth);
                        }
                        self.operands.shrinkRetainingCapacity(call.first_argument);
                        try self.pushCall(.{ .name = call.name, .arguments = expressions, .is_distinct = call.is_distinct }, depth);
                    },
                    // There is no `AS`.
                    .cast => return error.Syntax,
                    .unary, .binary, .match => unreachable, // `complete` removed them.
                }
                return false;
            },
            .comma => {
                try self.complete(.weakest);
                switch (self.pending.getLastOrNull() orelse return error.Syntax) {
                    .call => {},
                    // A row value.
                    .parenthesis => return error.Unsupported,
                    .cast => return error.Syntax,
                    .unary, .binary, .match => unreachable, // `complete` removed them.
                }
                try self.advance();
                return true;
            },
            else => {
                const operator = BinaryOperator.ofTag(token.tag) orelse return error.Syntax;
                try self.advance();
                return self.infix(.{ .binary = operator });
            },
        }
    }

    /// `continueOperand` for an unquoted word.
    fn continueWord(self: *Parser) Error!bool {
        if (try self.takeWord("AND")) return self.infix(.{ .binary = .@"and" });
        if (try self.takeWord("OR")) return self.infix(.{ .binary = .@"or" });
        if (try self.takeWord("IS")) {
            var is_negated = try self.takeWord("NOT");
            if (try self.takeWord("DISTINCT")) {
                try self.expectWord("FROM");
                is_negated = !is_negated;
            }
            return self.infix(.{ .binary = if (is_negated) .is_not else .is });
        }
        if (try self.takeWord("ISNULL")) return self.postfix(.is_null);
        if (try self.takeWord("NOTNULL")) return self.postfix(.not_null);
        if (try self.takeWord("COLLATE")) return self.collation();
        if (try self.takeWord("ESCAPE")) return self.escape();
        if (try self.takeWord("AS")) return self.castType();
        if (self.isWord("ORDER")) {
            try self.complete(.weakest);
            const outer = self.pending.getLastOrNull() orelse return error.Syntax;
            return if (outer == .call) error.Unsupported else error.Syntax;
        }

        const is_negated = try self.takeWord("NOT");
        if (is_negated and try self.takeWord("NULL")) return self.postfix(.not_null);
        for (std.enums.values(MatchOperator)) |operator| {
            if (try self.takeWord(operator.symbol())) return self.infix(.{ .match = .{ .operator = operator, .is_negated = is_negated } });
        }
        return if (self.isWord("BETWEEN") or self.isWord("IN")) error.Unsupported else error.Syntax;
    }

    /// Reads what follows `COLLATE`.
    fn collation(self: *Parser) Error!bool {
        const token = self.current orelse return error.Syntax;
        if (!self.isPlainName(token)) return error.Syntax;
        const name = try dequote(self.arena, self.slice(token));
        try self.advance();
        try self.complete(.collate);
        const operand = self.pop();
        try self.push(.{ .collate = .{ .operand = try self.node(operand), .collation = name } }, operand.depth);
        return false;
    }

    /// Finds the pattern that an `ESCAPE` belongs to. No operator between the two can go on with an
    /// `ESCAPE`, so all of them are complete, even those that bind weaker.
    fn escape(self: *Parser) Error!bool {
        while (self.pending.items.len > 0) {
            const last = &self.pending.items[self.pending.items.len - 1];
            if (last.* == .match and !last.match.has_escape) {
                last.match.has_escape = true;
                return true;
            }
            if (last.precedence() == null) break;
            try self.completeLast();
        }
        return error.Syntax;
    }

    /// Reads what follows the `AS` of a `CAST`, up to the `)`.
    fn castType(self: *Parser) Error!bool {
        try self.complete(.weakest);
        const outer = self.pending.pop() orelse return error.Syntax;
        if (outer != .cast) return error.Syntax;
        const type_name = try self.typeName();
        try self.expect(.right_paren);
        const operand = self.pop();
        try self.push(.{ .cast = .{ .operand = try self.node(operand), .type_name = type_name } }, operand.depth);
        return false;
    }

    /// Any number of words, and then one or two numbers in parentheses. As in sqlite3, comments
    /// between them are part of the name, and a name that starts with a quote ends with it.
    fn typeName(self: *Parser) Error![]const u8 {
        const start = (self.current orelse return error.Syntax).start;
        var end = start;
        while (self.current) |token| {
            if (!self.isPlainName(token)) break;
            end = token.end;
            try self.advance();
        }
        if (end == start) return "";
        if (self.isTag(.left_paren)) {
            try self.advance();
            try self.signedNumber();
            if (self.isTag(.comma)) {
                try self.advance();
                try self.signedNumber();
            }
            end = (self.current orelse return error.Syntax).end;
            try self.expect(.right_paren);
        }
        return dequote(self.arena, self.tokenizer.source[start..end]);
    }

    fn signedNumber(self: *Parser) Error!void {
        if (self.isTag(.plus) or self.isTag(.minus)) try self.advance();
        try self.expect(.number);
    }

    fn expectOperand(self: *Parser, pending: Pending) Allocator.Error!bool {
        try self.pending.append(self.arena, pending);
        return false;
    }

    /// An operator between two operands.
    fn infix(self: *Parser, pending: Pending) Error!bool {
        try self.complete(pending.precedence().?);
        try self.pending.append(self.arena, pending);
        return true;
    }

    /// An operator after its only operand.
    fn postfix(self: *Parser, operator: UnaryOperator) Error!bool {
        try self.complete(.equality);
        try self.pushUnary(operator);
        return false;
    }

    /// Completes the operators that take the operand just read for themselves, because what follows
    /// it binds only as strongly as `next`.
    fn complete(self: *Parser, next: Precedence) Error!void {
        while (self.pending.getLastOrNull()) |last| {
            const precedence = last.precedence() orelse return;
            if (@backingInt(precedence) < @backingInt(next)) return;
            try self.completeLast();
        }
    }

    /// Completes the last pending operator with the last operands.
    fn completeLast(self: *Parser) Error!void {
        switch (self.pending.pop().?) {
            .unary => |operator| try self.pushUnary(operator),
            .binary => |operator| {
                const right = self.pop();
                const left = self.pop();
                try self.push(.{ .binary = .{
                    .operator = operator,
                    .left = try self.node(left),
                    .right = try self.node(right),
                } }, @max(left.depth, right.depth));
            },
            .match => |match| {
                const escape_operand: ?Operand = if (match.has_escape) self.pop() else null;
                const pattern = self.pop();
                const value = self.pop();
                var depth = @max(value.depth, pattern.depth);
                if (escape_operand) |operand| depth = @max(depth, operand.depth);
                try self.push(.{ .match = .{
                    .operator = match.operator,
                    .value = try self.node(value),
                    .pattern = try self.node(pattern),
                    .escape = if (escape_operand) |operand| try self.node(operand) else null,
                } }, depth);
                if (match.is_negated) try self.pushUnary(.not);
            },
            .parenthesis, .cast, .call => unreachable, // Only a `)` completes these.
        }
    }

    /// Puts `operator` above the last operand.
    fn pushUnary(self: *Parser, operator: UnaryOperator) Error!void {
        const operand = self.pop();
        if ((operator == .negate or operator == .plus) and operand.expression == .unary and operand.expression.unary.operator == .plus) {
            // sqlite3 drops a `+` right below another sign. This decides the value of
            // `- +9223372036854775808`, and keeps a long row of `+` from being too deep.
            var expression = operand.expression;
            expression.unary.operator = operator;
            return self.operands.append(self.arena, .{ .expression = expression, .depth = operand.depth });
        }
        try self.push(.{ .unary = .{ .operator = operator, .operand = try self.node(operand) } }, operand.depth);
    }

    fn pushCall(self: *Parser, call: Expression.Call, depth_below: usize) Error!void {
        for ([_][]const u8{ "FILTER", "OVER" }) |word| if (self.isWord(word)) return error.Unsupported;
        try self.push(.{ .call = call }, depth_below);
    }

    /// Adds a complete operand. `depth_below` is the depth of the deepest one inside it.
    fn push(self: *Parser, expression: Expression, depth_below: usize) Error!void {
        if (depth_below >= max_depth) return error.TooDeep;
        try self.operands.append(self.arena, .{ .expression = expression, .depth = depth_below + 1 });
    }

    /// Every pending operator has its operands in the list, so there is always one here.
    fn pop(self: *Parser) Operand {
        return self.operands.pop().?;
    }

    fn node(self: *Parser, operand: Operand) Allocator.Error!*const Expression {
        const created = try self.arena.create(Expression);
        created.* = operand.expression;
        return created;
    }

    fn identifier(self: *Parser, raw: []const u8) Allocator.Error!Identifier {
        return .{ .text = try dequote(self.arena, raw), .quote = switch (raw[0]) {
            '"' => .double,
            '\'', '`', '[' => .other,
            else => .none,
        } };
    }

    /// Whether the unquoted word `text` can be the name of a column, table, or function.
    fn isName(text: []const u8) bool {
        return (keywords.get(text) orelse return true) == .name_only;
    }

    /// Whether `token` can be the name of a collation or a part of a type.
    fn isPlainName(self: *const Parser, token: Token) bool {
        return token.tag == .quoted or (token.tag == .word and keywords.get(self.slice(token)) == null);
    }

    fn advance(self: *Parser) error{Unreadable}!void {
        self.current = try self.tokenizer.next();
    }

    fn expect(self: *Parser, tag: Tag) error{ Unreadable, Syntax }!void {
        if (!self.isTag(tag)) return error.Syntax;
        try self.advance();
    }

    /// If the next token is the word `text`, reads it and returns true.
    fn takeWord(self: *Parser, text: []const u8) error{Unreadable}!bool {
        if (!self.isWord(text)) return false;
        try self.advance();
        return true;
    }

    fn expectWord(self: *Parser, text: []const u8) error{ Unreadable, Syntax }!void {
        if (!try self.takeWord(text)) return error.Syntax;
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
};

/// Checks the tree of `source` by its text, and that the text reads back as the same tree.
fn expectTree(expected: []const u8, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source[0..@min(source.len, 200)]});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const expression = try parse(arena.allocator(), source);
    const written = try std.fmt.allocPrint(arena.allocator(), "{f}", .{&expression});
    try testing.expectEqualStrings(expected, written);
    try testing.expectEqualDeep(expression, try parse(arena.allocator(), written));
}

fn expectRefusal(expected: Error, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source[0..@min(source.len, 200)]});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(expected, parse(arena.allocator(), source));
}

test "sql_expression: operators group as in sqlite3" {
    for ([_][2][]const u8{
        .{ "NOT 1 = 2", "(NOT (1 = 2))" },
        .{ "1 = 2 < 3", "(1 = (2 < 3))" },
        .{ "-1 || 2", "((-1) || 2)" },
        .{ "1 + 2 || 3", "(1 + (2 || 3))" },
        .{ "2 * 3 || 4", "(2 * (3 || 4))" },
        .{ "- 'a' || 'b'", "((-'a') || 'b')" },
        .{ "NOT 0 + 1", "(NOT (0 + 1))" },
        .{ "1 OR 2 AND 3 OR 4", "((1 OR (2 AND 3)) OR 4)" },
        .{ "NOT 1 AND NOT NOT 2", "((NOT 1) AND (NOT (NOT 2)))" },
        .{ "1 - 2 - 3 * 4 / 5 % 6", "((1 - 2) - (((3 * 4) / 5) % 6))" },
        .{ "1 & 2 | 3 << 4 >> 5 + 6", "((((1 & 2) | 3) << 4) >> (5 + 6))" },
        .{ "1 < 2 <= 3 > 4 >= 5 & 6", "((((1 < 2) <= 3) > 4) >= (5 & 6))" },
        .{ "1 == 2 != 3 <> 4", "(((1 = 2) <> 3) <> 4)" },
        .{ "1 -> 2 ->> 3 || 4", "(((1 -> 2) ->> 3) || 4)" },
        .{ "(1 + 2) * ((3))", "((1 + 2) * 3)" },
        // An operator before its operand ends only where a weaker one follows, even inside a stronger one.
        .{ "1 * NOT 2 = 3 AND 4", "((1 * (NOT (2 = 3))) AND 4)" },
        .{ "- NOT 1 + 2", "(-(NOT (1 + 2)))" },
        .{ "~ - 1 * 2", "((~(-1)) * 2)" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: words that work as operators" {
    for ([_][2][]const u8{
        .{ "1 IS 2 is not 3", "((1 IS 2) IS NOT 3)" },
        .{ "1 IS NOT 2 = 3", "((1 IS NOT 2) = 3)" },
        .{ "1 IS (NOT 2)", "(1 IS (NOT 2))" },
        .{ "1 IS DISTINCT FROM 2 IS NOT DISTINCT FROM 3", "((1 IS NOT 2) IS 3)" },
        .{ "1 IS NOT NULL", "(1 IS NOT NULL)" },
        .{ "1 = 2 ISNULL", "((1 = 2) ISNULL)" },
        .{ "1 < 2 NOTNULL NOT NULL", "(((1 < 2) NOTNULL) NOTNULL)" },
        .{ "NOT 1 NOT NULL", "(NOT (1 NOTNULL))" },
        .{ "1 AND 2 NOT NULL", "(1 AND (2 NOTNULL))" },
        .{ "1 LIKE 2 || 3 = 4", "((1 LIKE (2 || 3)) = 4)" },
        .{ "NOT 1 NOT GLOB 2 regexp 3 MATCH 4", "(NOT (((NOT (1 GLOB 2)) REGEXP 3) MATCH 4))" },
        .{ "1 LIKE 2 < 3 ESCAPE 4 < 5 = 6", "((1 LIKE (2 < 3) ESCAPE (4 < 5)) = 6)" },
        .{ "1 LIKE NOT 2 = 3 ESCAPE 4", "(1 LIKE (NOT (2 = 3)) ESCAPE 4)" },
        .{ "1 LIKE 2 LIKE 3 ESCAPE 4", "((1 LIKE 2) LIKE 3 ESCAPE 4)" },
        .{ "- 1 COLLATE a || 2 COLLATE 'b\"c' COLLATE \"D\"", "(((-1) COLLATE \"a\") || ((2 COLLATE \"b\"\"c\") COLLATE \"D\"))" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: constants and names" {
    for ([_][2][]const u8{
        .{ "null", "NULL" },
        .{ "1_0.5E+3", "1_0.5E+3" },
        .{ "0x1f", "0x1f" },
        .{ "-9223372036854775808", "(-9223372036854775808)" },
        // Too big, but that is found only when the value is computed.
        .{ "0x10000000000000000", "0x10000000000000000" },
        .{ "'it''s \"'", "'it''s \"'" },
        .{ "x'00fF' || X''", "(X'00FF' || X'')" },
        .{ "a", "a" },
        .{ "true = \"true\" = [true]", "((true = \"true\") = `true`)" },
        .{ "a . \"b\"\"\" . `c``d`", "a.\"b\"\"\".`c``d`" },
        .{ "'a'.'b'", "`a`.`b`" },
        .{ "left + like + indexed + x.cast", "(((left + like) + indexed) + x.cast)" },
        .{ "列/* ( */+1 -- end", "(列 + 1)" },
        .{ "1\x00 +", "1" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: function calls and CAST" {
    for ([_][2][]const u8{
        .{ "f()", "f()" },
        .{ "count(*) + 1", "(count(*) + 1)" },
        .{ "count(DISTINCT a) + f(ALL 1, 2)", "(count(DISTINCT a) + f(1, 2))" },
        .{ "\"length\"('a')", "\"length\"('a')" },
        .{ "- [f] (1 = 2, g(3, (4)), NOT 5) COLLATE x", "((-`f`((1 = 2), g(3, 4), (NOT 5))) COLLATE \"x\")" },
        .{ "like(1, 2) LIKE replace(3)", "(like(1, 2) LIKE replace(3))" },
        .{ "\"cast\"(1)", "\"cast\"(1)" },
        .{ "cast(1 OR 2 AS text) || 3", "(CAST((1 OR 2) AS \"text\") || 3)" },
        .{ "CAST(1 AS)", "CAST(1 AS \"\")" },
        .{ "CAST(1 AS VARCHAR /* a */ x (+1, -2.5) )", "CAST(1 AS \"VARCHAR /* a */ x (+1, -2.5)\")" },
        .{ "CAST(1 AS \"a\"\"b\" INT)", "CAST(1 AS \"a\"\"b\")" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: a sign right above a plus replaces it" {
    for ([_][2][]const u8{
        .{ "+ +1", "(+1)" },
        .{ "- + (+1)", "(-1)" },
        .{ "+ -1", "(+(-1))" },
        .{ "~ +1", "(~(+1))" },
        .{ "- (+1 COLLATE a)", "(-((+1) COLLATE \"a\"))" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: what does not follow the grammar is refused" {
    for ([_][]const u8{
        "",                "-- 1",        "1 2",                 "1;",                         "+",               "1 +",            "* 1",
        "(",               "()",          "(1",                  "1)",                         "1, 2",            "a.",             "a.1",
        "a.b.c.d",         "a.*",         "a.f(1)",              "null.a",                     "'f'(1)",          "1(2)",           "f(",
        "f(1",             "f(1,)",       "f(,1)",               "f(1 2)",                     "f(DISTINCT *)",   "f(SELECT 1)",    "f(1 AS INT)",
        "cast",            "CAST(1)",     "CAST(1, 2)",          "CAST(1 AS INT",              "CAST(1 AS NOT)",  "CAST(1 AS (1))", "CAST(1 AS INT())",
        "CAST(1 AS INT(a", "CAST(1 AS",   "1 AS INT",            "(1 AS INT)",                 "CAST(1 AS left)", "raise",          "select",
        "1 COLLATE",       "1 COLLATE 1", "1 COLLATE not",       "1 COLLATE left",             "1 COLLATE a.b",   "1 ESCAPE 2",     "1 LIKE 2 = 3 ESCAPE 4",
        "1 LIKE",          "(1 LIKE 2",   "1 LIKE (2 ESCAPE 3)", "1 LIKE 2 ESCAPE 3 ESCAPE 4", "1 GLOB 2 ESCAPE", "1 NOT 2",        "1 NOT",
        "1 NOT ISNULL",    "1 IS",        "1 IS DISTINCT 2",     "1 IS NOT DISTINCT",          "1 ISNULL 2",      "1 ORDER BY 2",   "(1 ORDER BY 2)",
    }) |source| try expectRefusal(error.Syntax, source);
    for ([_][]const u8{ "'a", "1 ^ 2", "12ab", "1__0", "f(1, 1_)", "1 + x'0'", "1 ! 2" }) |source| try expectRefusal(error.Unreadable, source);
}

test "sql_expression: what is not read yet is refused as such" {
    for ([_][]const u8{
        "(SELECT 1)",            "1 + (values (1))",         "(WITH a AS (SELECT 1) SELECT 2)", "(1, 2)",        "((1, 2) = (3, 4))",
        "EXISTS (SELECT 1)",     "NOT EXISTS (SELECT 1)",    "1 IN (2)",                        "1 NOT IN (2)",  "1 BETWEEN 2 AND 3",
        "1 NOT BETWEEN 2 AND 3", "CASE 1 WHEN 2 THEN 3 END", "RAISE(IGNORE)",                   "current_time",  "?1",
        ":a",                    "f(1 ORDER BY 2)",          "f(1) FILTER (WHERE 1)",           "f(*) over (x)", "f() OVER w",
    }) |source| try expectRefusal(error.Unsupported, source);
}

test "sql_expression: only trees deeper than the limit are refused" {
    const gpa = testing.allocator;
    // Each of them adds 1 to the depth every time.
    for ([_]struct { []const u8, []const u8 }{
        .{ "", "+1" },
        .{ "NOT ", "" },
        .{ "- ", "" },
        .{ "~", "" },
        .{ "1=(", ")" },
        .{ "f(1, ", ", 2)" },
        .{ "CAST(", " AS INT)" },
        .{ "", " COLLATE a" },
        .{ "", " ISNULL" },
        .{ "", " AND 1" },
        .{ "", " LIKE 1 ESCAPE 2" },
        .{ "1 LIKE 2 ESCAPE (", ")" },
    }) |case| {
        for ([_]usize{ max_depth - 1, max_depth }) |count| {
            const source = try repeated(gpa, case[0], case[1], count);
            defer gpa.free(source);
            errdefer std.debug.print("{d} times: {s}1{s}\n", .{ count, case[0], case[1] });
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const result = parse(arena.allocator(), source);
            if (count == max_depth) {
                try testing.expectError(error.TooDeep, result);
                continue;
            }
            const expression = try result;
            const written = try std.fmt.allocPrint(arena.allocator(), "{f}", .{&expression});
            const again = try parse(arena.allocator(), written);
            try testing.expectEqualStrings(written, try std.fmt.allocPrint(arena.allocator(), "{f}", .{&again}));
        }
    }
    // `NOT LIKE` is two operators.
    for ([_]struct { usize, bool }{ .{ 499, true }, .{ 500, false } }) |case| {
        const source = try repeated(gpa, "", " NOT LIKE 1", case[0]);
        defer gpa.free(source);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (case[1]) _ = try parse(arena.allocator(), source) else try testing.expectError(error.TooDeep, parse(arena.allocator(), source));
    }
}

test "sql_expression: long input that makes no deep tree is read without using up the stack" {
    const gpa = testing.allocator;
    for ([_]struct { []const u8, []const u8, usize, []const u8 }{
        .{ "(", ")", 1001, "1" },
        .{ "(", ")", 200_000, "1" },
        .{ "+ ", "", 200_000, "(+1)" },
    }) |case| {
        const source = try repeated(gpa, case[0], case[1], case[2]);
        defer gpa.free(source);
        try expectTree(case[3], source);
    }
    for ([_]struct { []const u8, Error }{
        .{ "(", error.Syntax },
        .{ "f(", error.Syntax },
        .{ "CAST(", error.Syntax },
        .{ "- ", error.TooDeep },
    }) |case| {
        const source = try repeated(gpa, case[0], "", 200_000);
        defer gpa.free(source);
        try expectRefusal(case[1], source);
    }
}

/// `1` with `before` and `after` around it `count` times.
fn repeated(gpa: Allocator, before: []const u8, after: []const u8, count: usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..count) |_| try out.appendSlice(gpa, before);
    try out.append(gpa, '1');
    for (0..count) |_| try out.appendSlice(gpa, after);
    return out.toOwnedSlice(gpa);
}

test "sql_expression: running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            // A small arena grows often, and each growth is a place to fail.
            const expression = try parse(arena.allocator(),
                \\NOT (a."b""c" + -1.5 * x'00' COLLATE "d""e") IS NOT 'it''s' LIKE 1 ESCAPE '\' OR
                \\ f(DISTINCT 1, g(*), CAST(~2 AS "my""type")) NOT GLOB (((((((((3 ISNULL)))))))))
            );
            try testing.expect(expression == .binary);
        }
    }.run, .{});
    // Without an arena in between, every single allocation of the parser fails once.
    var buffer: [64 * 1024]u8 = undefined;
    var count: usize = 0;
    while (true) : (count += 1) {
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = count });
        const result = parse(failing.allocator(), "f(\"a\"\"b\", 1 + x'00', 2 LIKE '3' ESCAPE 4) COLLATE \"c\" AND CAST(-5 AS \"d\")");
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 20);
}

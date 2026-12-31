//! Reads an SQL expression into a tree, with the same grammar and precedence as sqlite3 3.55, and
//! writes a tree back as text.
//!
//! No value is computed, and no name is looked up. These are refused with `error.Unsupported`:
//! subqueries, row values, `IN` with a table, `MATCH`, `REGEXP`, `RAISE`, `CURRENT_TIME` and its
//! relatives, variables of the forms `@name`, `#name`, and `$name`, and `FILTER`, `OVER` and `ORDER BY` in a
//! function call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const blobValue = @import("create_table.zig").blobValue;
const dequote = @import("create_table.zig").dequote;
const keywords = @import("create_table.zig").keywords;
const readNumber = @import("sql_token.zig").readNumber;
const Span = @import("sql_token.zig").Span;
const Tag = @import("sql_token.zig").Tag;
const Token = @import("sql_token.zig").Token;
const Tokenizer = @import("sql_token.zig").Tokenizer;
const variableNumber = @import("sql_token.zig").variableNumber;
const testing = std.testing;

/// The largest depth of a tree. A constant or a name has a depth of 1, and every operator, function,
/// `CASE`, `CAST` and `COLLATE` adds 1 to its deepest operand. Parentheses add nothing. This is the
/// default limit of sqlite3. sqlite3 also refuses parentheses that are thousands deep, but here they
/// are read. For `IN`, sqlite3 counts 1 more if a constant is alone in the list, and nothing below an
/// empty list unless there is a function.
pub const max_depth = 1000;

/// The highest number of a variable. This is the default limit of sqlite3.
pub const max_variable = 32766;

/// The errors of reading an expression.
pub const Error = Allocator.Error || error{
    /// The text cannot be split into tokens, or a number has a `_` in a wrong place.
    Unreadable,
    /// The tokens do not follow the grammar, or something is left after the expression.
    Syntax,
    /// The tree would be deeper than `max_depth`.
    TooDeep,
    /// The number of a variable would be 0 or higher than `max_variable`.
    VariableOutOfRange,
    /// The expression uses something that is not read yet.
    Unsupported,
};

/// The variables of a text. A `?1` has the number that is written. A `?` and the first use of a `:name` have the one
/// after the highest number before them, and every other use of that `:name` has the same number.
pub const Variables = struct {
    /// The highest number. There can be numbers below it that no variable has.
    count: u32 = 0,
    named: []const Named = &.{},

    /// A variable of the form `:name`.
    pub const Named = struct {
        /// With the `:`.
        name: []const u8,
        number: u32,
    };

    /// The number of the variable with this name, which starts with a `:`. Upper and lower case differ.
    pub fn find(self: Variables, name: []const u8) ?u32 {
        for (self.named) |named| if (std.mem.eql(u8, named.name, name)) return named.number;
        return null;
    }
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

    /// Writes the name as SQL, with quotes where there were some.
    pub fn format(self: Name, out: *Io.Writer) Io.Writer.Error!void {
        for ([_]?Identifier{ self.schema, self.table }) |part| {
            try writeIdentifier(out, part orelse continue);
            try out.writeByte('.');
        }
        try writeIdentifier(out, self.column);
    }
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

    fn symbol(self: MatchOperator) []const u8 {
        return switch (self) {
            .like => "LIKE",
            .glob => "GLOB",
        };
    }
};

/// The expression as it is written. `parse` makes no tree deeper than `max_depth`, so it is safe to
/// walk one by recursion.
pub const Expression = Tree(Name);

/// One node of a tree, with everything below it. `Leaf` is what a name is in this tree. It has a
/// `format` that writes it as SQL.
pub fn Tree(comptime Leaf: type) type {
    return union(enum) {
        null,
        /// The text of the number, without a sign. Whether 9223372036854775808 is an integer, and
        /// whether a hexadecimal number is too big, depends on a `negate` right above it, so
        /// `sql_token.readNumber` has to read it together with that.
        number: []const u8,
        text: []const u8,
        blob: []const u8,
        name: Leaf,
        /// The number of a variable. `Variables` tells how a variable gets it.
        variable: u32,
        unary: Unary,
        binary: Binary,
        match: Match,
        between: Between,
        in: In,
        case: Case,
        collate: Collate,
        cast: Cast,
        call: Call,

        /// An operator and its operand.
        pub const Unary = struct {
            operator: UnaryOperator,
            operand: *const Self,
        };

        /// An operator and its operands.
        pub const Binary = struct {
            operator: BinaryOperator,
            left: *const Self,
            right: *const Self,
        };

        /// `value LIKE pattern ESCAPE escape`. `NOT LIKE` is a `not` above it.
        pub const Match = struct {
            operator: MatchOperator,
            value: *const Self,
            pattern: *const Self,
            /// null if there is no `ESCAPE`.
            escape: ?*const Self,
        };

        /// `value BETWEEN lower AND upper`. `NOT BETWEEN` is a `not` above it.
        pub const Between = struct {
            value: *const Self,
            lower: *const Self,
            upper: *const Self,
        };

        /// `value IN (items)`. `NOT IN` is a `not` above it.
        pub const In = struct {
            value: *const Self,
            /// If there are none, the result is 0 even if `value` is NULL. sqlite3 then does not compute
            /// `value`, and does not even look up its names unless there is a function in it.
            items: []const Self,
        };

        /// `CASE operand WHEN when THEN then ELSE otherwise END`
        pub const Case = struct {
            /// null if a `WHEN` follows the `CASE` directly. Each `when` is then a condition, not a value to
            /// compare with.
            operand: ?*const Self,
            /// There is at least one.
            branches: []const Branch,
            /// null if there is no `ELSE`. The result is then NULL if no branch is taken.
            otherwise: ?*const Self,

            /// `WHEN when THEN then`
            pub const Branch = struct {
                when: Self,
                then: Self,
            };
        };

        /// `operand COLLATE collation`
        pub const Collate = struct {
            operand: *const Self,
            collation: []const u8,
        };

        /// `CAST(operand AS type_name)`
        pub const Cast = struct {
            operand: *const Self,
            /// `Affinity.ofType` tells what to convert to. Empty if no type is written.
            type_name: []const u8,
        };

        /// A function call. Whether there is such a function, and whether it takes these arguments, is not
        /// checked.
        pub const Call = struct {
            name: Identifier,
            arguments: []const Self = &.{},
            /// Whether there is a `*` in place of the arguments.
            has_star: bool = false,
            /// Whether there is a `DISTINCT` before the arguments.
            is_distinct: bool = false,
        };

        /// Writes SQL that reads back as the same tree, whatever the precedence is, because every
        /// operator is in parentheses with its operands. A variable is written with its number, even if it
        /// had a name.
        pub fn format(self: *const Self, out: *Io.Writer) Io.Writer.Error!void {
            switch (self.*) {
                .null => try out.writeAll("NULL"),
                .number => |digits| try out.writeAll(digits),
                .text => |text| try writeQuoted(out, '\'', text),
                .blob => |bytes| try out.print("X'{X}'", .{bytes}),
                .name => |name| try name.format(out),
                .variable => |number| try out.print("?{d}", .{number}),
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
                .between => |between| try out.print("({f} BETWEEN {f} AND {f})", .{ between.value, between.lower, between.upper }),
                .in => |in| {
                    try out.print("({f} IN (", .{in.value});
                    try writeList(out, in.items);
                    try out.writeAll("))");
                },
                .case => |case| {
                    try out.writeAll("CASE");
                    if (case.operand) |operand| try out.print(" {f}", .{operand});
                    for (case.branches) |*branch| try out.print(" WHEN {f} THEN {f}", .{ &branch.when, &branch.then });
                    if (case.otherwise) |otherwise| try out.print(" ELSE {f}", .{otherwise});
                    try out.writeAll(" END");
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
                    try writeList(out, call.arguments);
                    try out.writeByte(')');
                },
            }
        }

        fn writeList(out: *Io.Writer, items: []const Self) Io.Writer.Error!void {
            for (items, 0..) |*item, i| {
                if (i > 0) try out.writeAll(", ");
                try item.format(out);
            }
        }

        const Self = @This();
    };
}

fn writeIdentifier(out: *Io.Writer, identifier: Identifier) Io.Writer.Error!void {
    switch (identifier.quote) {
        .none => try out.writeAll(identifier.text),
        .double => try writeQuoted(out, '"', identifier.text),
        .other => try writeQuoted(out, '`', identifier.text),
    }
}

/// Writes `text` between two `quote`, so that it reads back as the same text.
pub fn writeQuoted(out: *Io.Writer, quote: u8, text: []const u8) Io.Writer.Error!void {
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
    parser.advance();
    const operand = parser.read() catch |err| return parser.refine(err);
    if (!parser.isAtEnd()) return parser.refine(error.Syntax);
    return operand.expression;
}

/// How strongly operators bind, from the weakest. Those of the same strength group from the left.
const Precedence = enum {
    @"or",
    @"and",
    not,
    /// Also `LIKE`, `GLOB`, `BETWEEN`, `IN`, `ISNULL`, and `NOTNULL`.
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
    /// Until its `AND` is read, this is like something opened by a `(`: every operator belongs to the
    /// operand in between.
    between: struct { is_negated: bool, has_and: bool = false },
    /// Only its `END` completes this.
    case: struct {
        /// What was read last, so the operand that comes next belongs to it.
        part: enum { case, when, then, @"else" },
        has_operand: bool,
        /// The index in `Parser.operands` of the first operand.
        first_operand: usize,
    },
    /// The rest are opened by a `(`, and only its `)` completes them.
    parenthesis,
    cast,
    call: struct {
        name: Identifier,
        is_distinct: bool,
        /// The index in `Parser.operands` of the first argument.
        first_argument: usize,
    },
    in: struct {
        is_negated: bool,
        /// The index in `Parser.operands` of the first item. The value is right before it.
        first_item: usize,
    },

    /// Returns null if this ends only at a certain token, whatever operators come before that.
    fn precedence(self: Pending) ?Precedence {
        return switch (self) {
            .unary => |operator| if (operator == .not) .not else .sign,
            .binary => |operator| operator.precedence(),
            .match => .equality,
            .between => |between| if (between.has_and) .equality else null,
            .case, .parenthesis, .cast, .call, .in => null,
        };
    }
};

/// The words that go on with an expression after a complete operand, wherever the expression is.
const operator_words = std.static_string_map.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{"AND"},     .{"OR"},     .{"NOT"},  .{"IS"},   .{"ISNULL"}, .{"NOTNULL"}, .{"BETWEEN"},
    .{"COLLATE"}, .{"ESCAPE"}, .{"LIKE"}, .{"GLOB"}, .{"IN"},     .{"MATCH"},   .{"REGEXP"},
});

/// Reads the expressions inside a longer text, such as a statement, token by token. Whoever reads the
/// text around them uses the same tokens.
///
/// Keeps what is not complete in lists instead of calling itself, so that no input can use up the
/// stack, however deep its parentheses are.
pub const Parser = struct {
    arena: Allocator,
    tokenizer: Tokenizer,
    /// The next token to read. null before the first `advance` and at the end. It is also null where the
    /// text cannot be split into tokens, and `refine` tells the two apart. So a mistake in the tokens
    /// before that place is found first, as in sqlite3.
    current: ?Token = null,
    /// The kind of the token before `current`.
    previous: ?Tag = null,
    /// The token that `error.Syntax` or `error.Unreadable` is about, if it is not `current`.
    refused: ?Token = null,
    /// The operands that are complete, but not yet part of a larger one.
    operands: std.ArrayList(Operand) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    /// The highest number of a variable so far.
    variable_count: u32 = 0,
    named_variables: std.ArrayList(Variables.Named) = .empty,
    /// The numbers of `named_variables`, because a long text can use many names many times.
    numbers_by_name: std.StringHashMapUnmanaged(u32) = .empty,

    /// An expression and the depth of its tree.
    pub const Operand = struct {
        expression: Expression,
        depth: usize,
    };

    /// Reads one expression that starts at `current`. The first token that cannot be a part of it is
    /// `current` then. Pass an error on to `refine`.
    pub fn read(self: *Parser) Error!Operand {
        while (true) {
            while (!try self.startOperand()) {}
            while (true) {
                if (!self.isAtOperator()) {
                    try self.complete(.weakest);
                    if (self.pending.items.len == 0) return self.pop();
                }
                // At the end, a `(` has no `)`, a `BETWEEN` no `AND`, or a `CASE` no `END`.
                const token = self.current orelse return error.Syntax;
                if (try self.continueOperand(token)) break;
            }
        }
    }

    /// The reason to give for `err`: it is not the grammar if the tokens end at a place that cannot be
    /// split.
    pub fn refine(self: *const Parser, err: Error) Error {
        const is_unreadable = err == error.Syntax and self.refused == null and self.current == null and !self.isAtEnd();
        return if (is_unreadable) error.Unreadable else err;
    }

    /// The part of the source that `error.Syntax` or `error.Unreadable` is about. It is empty and at the
    /// end if something is missing there.
    pub fn refusedSpan(self: *const Parser) Span {
        if (self.refused orelse self.current) |token| return .{ .start = token.start, .end = token.end };
        const end = self.tokenizer.source.len;
        return self.tokenizer.unreadable orelse .{ .start = end, .end = end };
    }

    /// Whether every token was read.
    pub fn isAtEnd(self: *const Parser) bool {
        return self.current == null and self.tokenizer.unreadable == null;
    }

    /// Whether the current token goes on with the expression before it, wherever that is.
    fn isAtOperator(self: *const Parser) bool {
        const token = self.current orelse return false;
        return if (token.tag == .word) operator_words.has(self.slice(token)) else BinaryOperator.ofTag(token.tag) != null;
    }

    /// Gives `error.Syntax` about `token` and not about the current one.
    pub fn refuse(self: *Parser, token: Token) error{Syntax} {
        self.refused = token;
        return error.Syntax;
    }

    /// Reads a constant, a name, or something that comes before an operand. Returns whether an
    /// operand is complete now.
    fn startOperand(self: *Parser) Error!bool {
        const token = self.current orelse return error.Syntax;
        if (self.isAtWindowClause()) return error.Syntax;
        const text = self.slice(token);
        self.advance();
        switch (token.tag) {
            .left_paren => {
                if (self.isSubquery()) return error.Unsupported;
                return self.expectOperand(.parenthesis);
            },
            .minus => return self.expectOperand(.{ .unary = .negate }),
            .plus => return self.expectOperand(.{ .unary = .plus }),
            .tilde => return self.expectOperand(.{ .unary = .bit_not }),
            .number => {
                _ = readNumber(self.arena, text, false) catch |err| switch (err) {
                    // Whoever computes the value finds this again.
                    error.HexTooBig => {},
                    error.Unreadable => |e| {
                        self.refused = token;
                        return e;
                    },
                    error.OutOfMemory => |e| return e,
                };
                try self.push(.{ .number = text }, 0);
            },
            .blob => try self.push(.{ .blob = try blobValue(self.arena, text) }, 0),
            .quoted => {
                if (text[0] != '\'' or self.isTag(.dot)) return self.nameOrCall(text);
                try self.push(.{ .text = try dequote(self.arena, text) }, 0);
            },
            .word => return self.startWord(token),
            .variable => try self.push(.{ .variable = try self.variable(text) }, 0),
            else => return self.refuse(token),
        }
        return true;
    }

    /// Returns the number of the variable `text`.
    fn variable(self: *Parser, text: []const u8) Error!u32 {
        const is_named = switch (text[0]) {
            '?' => false,
            ':' => true,
            else => return error.Unsupported,
        };
        if (is_named) if (self.numbers_by_name.get(text)) |known| return known;
        const number = try variableNumber(text) orelse self.variable_count + 1;
        if (number > max_variable) return error.VariableOutOfRange;
        if (is_named) {
            try self.named_variables.append(self.arena, .{ .name = text, .number = number });
            try self.numbers_by_name.put(self.arena, text, number);
        }
        self.variable_count = @max(self.variable_count, number);
        return number;
    }

    /// Those that were read so far.
    pub fn variables(self: *const Parser) Variables {
        return .{ .count = self.variable_count, .named = self.named_variables.items };
    }

    /// `startOperand` for `token`, an unquoted word that was just read.
    fn startWord(self: *Parser, token: Token) Error!bool {
        const text = self.slice(token);
        if (std.ascii.eqlIgnoreCase(text, "NOT")) return self.expectOperand(.{ .unary = .not });
        if (std.ascii.eqlIgnoreCase(text, "NULL")) {
            try self.push(.null, 0);
            return true;
        }
        if (std.ascii.eqlIgnoreCase(text, "CASE")) {
            const has_operand = !self.takeWord("WHEN");
            return self.expectOperand(.{ .case = .{
                .part = if (has_operand) .case else .when,
                .has_operand = has_operand,
                .first_operand = self.operands.items.len,
            } });
        }
        // These two are names only where nothing but a name can be, as after a dot.
        if (std.ascii.eqlIgnoreCase(text, "CAST")) {
            try self.expect(.left_paren);
            return self.expectOperand(.cast);
        }
        if (std.ascii.eqlIgnoreCase(text, "RAISE")) return if (self.isTag(.left_paren)) error.Unsupported else error.Syntax;
        for ([_][]const u8{ "EXISTS", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP" }) |word| {
            if (std.ascii.eqlIgnoreCase(text, word)) return error.Unsupported;
        }
        if (!isName(text)) return self.refuse(token);
        return self.nameOrCall(text);
    }

    /// Reads the rest of a name or a call that starts with the name `text`.
    fn nameOrCall(self: *Parser, text: []const u8) Error!bool {
        var last = try self.identifier(text);
        if (self.isTag(.left_paren)) return self.startCall(last);
        var name: Name = .{ .column = last };
        while (name.schema == null and self.isTag(.dot)) {
            self.advance();
            if (!self.isAtName()) return error.Syntax;
            last = try self.identifier(self.slice(self.current.?));
            name = .{ .schema = name.table, .table = name.column, .column = last };
            self.advance();
        }
        try self.push(.{ .name = name }, 0);
        return true;
    }

    fn startCall(self: *Parser, name: Identifier) Error!bool {
        try self.expect(.left_paren);
        if (self.isTag(.star)) {
            self.advance();
            try self.expect(.right_paren);
            try self.pushCall(.{ .name = name, .has_star = true }, 0);
            return true;
        }
        const is_distinct = self.takeWord("DISTINCT");
        // `ALL` is what happens without it too.
        if (!is_distinct) _ = self.takeWord("ALL");
        if (self.isTag(.right_paren)) {
            self.advance();
            try self.pushCall(.{ .name = name, .is_distinct = is_distinct }, 0);
            return true;
        }
        // This can be there without any arguments.
        if (self.isWord("ORDER")) return error.Unsupported;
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
            .word => return self.continueWord(token),
            .right_paren => {
                self.advance();
                try self.complete(.weakest);
                switch (self.pending.pop() orelse return self.refuse(token)) {
                    .parenthesis => {},
                    .call => |call| {
                        const depth = self.depthFrom(call.first_argument);
                        const arguments = try self.popFrom(call.first_argument);
                        try self.pushCall(.{ .name = call.name, .arguments = arguments, .is_distinct = call.is_distinct }, depth);
                    },
                    .in => |in| try self.pushIn(in.first_item, in.is_negated),
                    // There is no `AS`, `AND`, or `END`.
                    .cast, .between, .case => return self.refuse(token),
                    .unary, .binary, .match => unreachable, // `complete` removed them.
                }
                return false;
            },
            .comma => {
                try self.complete(.weakest);
                switch (self.pending.getLastOrNull() orelse return error.Syntax) {
                    .call, .in => {},
                    // A row value.
                    .parenthesis => return error.Unsupported,
                    .cast, .between, .case => return error.Syntax,
                    .unary, .binary, .match => unreachable, // `complete` removed them.
                }
                self.advance();
                return true;
            },
            else => {
                const operator = BinaryOperator.ofTag(token.tag) orelse return error.Syntax;
                self.advance();
                return self.infix(.{ .binary = operator });
            },
        }
    }

    /// `continueOperand` for `token`, an unquoted word.
    fn continueWord(self: *Parser, token: Token) Error!bool {
        if (self.takeWord("AND")) return self.andOperand();
        if (self.takeWord("OR")) return self.infix(.{ .binary = .@"or" });
        if (self.takeWord("IS")) {
            var is_negated = self.takeWord("NOT");
            if (self.takeWord("DISTINCT")) {
                try self.expectWord("FROM");
                is_negated = !is_negated;
            }
            return self.infix(.{ .binary = if (is_negated) .is_not else .is });
        }
        if (self.takeWord("ISNULL")) return self.postfix(.is_null);
        if (self.takeWord("NOTNULL")) return self.postfix(.not_null);
        if (self.takeWord("COLLATE")) return self.collation();
        if (self.takeWord("ESCAPE")) return self.escape(token);
        if (self.takeWord("AS")) return self.castType(token);
        if (self.takeWord("WHEN")) return self.casePart(token, .when);
        if (self.takeWord("THEN")) return self.casePart(token, .then);
        if (self.takeWord("ELSE")) return self.casePart(token, .@"else");
        if (self.takeWord("END")) return self.endCase(token);
        if (self.isWord("ORDER")) {
            try self.complete(.weakest);
            const outer = self.pending.getLastOrNull() orelse return error.Syntax;
            return if (outer == .call) error.Unsupported else error.Syntax;
        }

        const is_negated = self.takeWord("NOT");
        if (is_negated and self.takeWord("NULL")) return self.postfix(.not_null);
        for (std.enums.values(MatchOperator)) |operator| {
            if (self.takeWord(operator.symbol())) return self.infix(.{ .match = .{ .operator = operator, .is_negated = is_negated } });
        }
        if (self.takeWord("BETWEEN")) {
            try self.complete(.equality);
            try self.pending.append(self.arena, .{ .between = .{ .is_negated = is_negated } });
            return true;
        }
        if (self.takeWord("IN")) return self.startIn(is_negated);
        return if (self.isWord("MATCH") or self.isWord("REGEXP")) error.Unsupported else error.Syntax;
    }

    /// Reads what follows an `AND`, which belongs to a `BETWEEN` if one still waits for it. As in
    /// sqlite3, it does not if there is an `OR` in between: `1 BETWEEN 0 OR 1 AND 2` is not complete.
    fn andOperand(self: *Parser) Error!bool {
        try self.complete(.@"and");
        if (self.lastPending()) |last| if (last.* == .between) {
            // `complete` removed it if it already had its `AND`.
            last.between.has_and = true;
            return true;
        };
        return self.infix(.{ .binary = .@"and" });
    }

    /// Reads what follows `IN`.
    fn startIn(self: *Parser, is_negated: bool) Error!bool {
        try self.complete(.equality);
        const token = self.current orelse return error.Syntax;
        if (token.tag != .left_paren) {
            // The name of a table.
            return if (self.isAtName()) error.Unsupported else error.Syntax;
        }
        self.advance();
        if (self.isSubquery()) return error.Unsupported;
        const first_item = self.operands.items.len;
        if (self.isTag(.right_paren)) {
            self.advance();
            try self.pushIn(first_item, is_negated);
            return false;
        }
        try self.pending.append(self.arena, .{ .in = .{ .is_negated = is_negated, .first_item = first_item } });
        return true;
    }

    /// Reads what follows `token`, a `WHEN`, `THEN`, or `ELSE`. The first `WHEN` is not read here if it
    /// follows the `CASE` directly.
    fn casePart(self: *Parser, token: Token, part: @FieldType(@FieldType(Pending, "case"), "part")) Error!bool {
        try self.complete(.weakest);
        const outer = self.lastPending() orelse return self.refuse(token);
        if (outer.* != .case) return self.refuse(token);
        const last = outer.case.part;
        const can_follow = switch (part) {
            .case => unreachable, // This starts a new one.
            .when => last == .case or last == .then,
            .then => last == .when,
            .@"else" => last == .then,
        };
        if (!can_follow) return self.refuse(token);
        outer.case.part = part;
        return true;
    }

    /// Completes a `CASE` whose `END` was just read as `token`.
    fn endCase(self: *Parser, token: Token) Error!bool {
        try self.complete(.weakest);
        const outer = self.pending.pop() orelse return self.refuse(token);
        if (outer != .case) return self.refuse(token);
        const case = outer.case;
        if (case.part != .then and case.part != .@"else") return self.refuse(token);

        const depth = self.depthFrom(case.first_operand);
        const otherwise = if (case.part == .@"else") try self.node(self.pop()) else null;
        const operands = self.operands.items[case.first_operand..];
        const pairs = operands[@intFromBool(case.has_operand)..];
        const branches = try self.arena.alloc(Expression.Case.Branch, pairs.len / 2);
        for (branches, 0..) |*branch, i| {
            branch.* = .{ .when = pairs[2 * i].expression, .then = pairs[2 * i + 1].expression };
        }
        const operand = if (case.has_operand) try self.node(operands[0]) else null;
        self.operands.shrinkRetainingCapacity(case.first_operand);
        try self.push(.{ .case = .{ .operand = operand, .branches = branches, .otherwise = otherwise } }, depth);
        return false;
    }

    /// Reads what follows `COLLATE`.
    fn collation(self: *Parser) Error!bool {
        if (!self.isAtPlainName()) return error.Syntax;
        const name = try dequote(self.arena, self.slice(self.current.?));
        self.advance();
        try self.complete(.collate);
        const operand = self.pop();
        try self.push(.{ .collate = .{ .operand = try self.node(operand), .collation = name } }, operand.depth);
        return false;
    }

    /// Finds the pattern that an `ESCAPE`, just read as `token`, belongs to. No operator between the two can go on with an
    /// `ESCAPE`, so all of them are complete, even those that bind weaker.
    fn escape(self: *Parser, token: Token) Error!bool {
        while (self.lastPending()) |last| {
            if (last.* == .match and !last.match.has_escape) {
                last.match.has_escape = true;
                return true;
            }
            if (last.precedence() == null) break;
            try self.completeLast();
        }
        return self.refuse(token);
    }

    /// Reads what follows the `AS` of a `CAST`, just read as `token`, up to the `)`.
    fn castType(self: *Parser, token: Token) Error!bool {
        try self.complete(.weakest);
        const outer = self.pending.pop() orelse return self.refuse(token);
        if (outer != .cast) return self.refuse(token);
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
            if (!self.isAtPlainName()) break;
            end = token.end;
            self.advance();
        }
        if (end == start) return "";
        if (self.isTag(.left_paren)) {
            self.advance();
            try self.signedNumber();
            if (self.isTag(.comma)) {
                self.advance();
                try self.signedNumber();
            }
            end = (self.current orelse return error.Syntax).end;
            try self.expect(.right_paren);
        }
        return dequote(self.arena, self.tokenizer.source[start..end]);
    }

    fn signedNumber(self: *Parser) Error!void {
        if (self.isTag(.plus) or self.isTag(.minus)) self.advance();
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
            .between => |between| {
                const upper = self.pop();
                const lower = self.pop();
                const value = self.pop();
                try self.push(.{ .between = .{
                    .value = try self.node(value),
                    .lower = try self.node(lower),
                    .upper = try self.node(upper),
                } }, @max(value.depth, lower.depth, upper.depth));
                if (between.is_negated) try self.pushUnary(.not);
            },
            .case, .parenthesis, .cast, .call, .in => unreachable, // Only an `END` or a `)` completes these.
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
        if (self.isAtFilterOrOver()) return error.Unsupported;
        try self.push(.{ .call = call }, depth_below);
    }

    /// Makes an `IN` of the operands from `first_item` on, and the one before them.
    fn pushIn(self: *Parser, first_item: usize, is_negated: bool) Error!void {
        const depth = self.depthFrom(first_item - 1);
        const items = try self.popFrom(first_item);
        const value = self.pop();
        try self.push(.{ .in = .{ .value = try self.node(value), .items = items } }, depth);
        if (is_negated) try self.pushUnary(.not);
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

    /// Removes the operands from the index `first` on, and returns them in order.
    fn popFrom(self: *Parser, first: usize) Allocator.Error![]const Expression {
        const operands = self.operands.items[first..];
        const expressions = try self.arena.alloc(Expression, operands.len);
        for (expressions, operands) |*expression, operand| expression.* = operand.expression;
        self.operands.shrinkRetainingCapacity(first);
        return expressions;
    }

    /// The depth of the deepest operand from the index `first` on.
    fn depthFrom(self: *const Parser, first: usize) usize {
        var depth: usize = 0;
        for (self.operands.items[first..]) |operand| depth = @max(depth, operand.depth);
        return depth;
    }

    /// The pointer is valid until something is added to `pending`.
    fn lastPending(self: *Parser) ?*Pending {
        const items = self.pending.items;
        return if (items.len > 0) &items[items.len - 1] else null;
    }

    fn node(self: *Parser, operand: Operand) Allocator.Error!*const Expression {
        const created = try self.arena.create(Expression);
        created.* = operand.expression;
        return created;
    }

    fn identifier(self: *Parser, raw: []const u8) Allocator.Error!Identifier {
        return .{
            .text = try dequote(self.arena, raw),
            .quote = switch (raw[0]) {
                '"' => .double,
                '\'', '`', '[' => .other,
                // After a `(`, an unquoted `WITH` starts a subquery, so `Expression.format` has to write this
                // name in quotes. They do not change what it means.
                else => if (std.ascii.eqlIgnoreCase(raw, "WITH")) .other else .none,
            },
        };
    }

    /// Whether the unquoted word `text` can be the name of a column, table, or function.
    fn isName(text: []const u8) bool {
        return (keywords.get(text) orelse return true) == .name_only;
    }

    /// Whether the current token can be a name in a place where only a name can be.
    pub fn isAtName(self: *const Parser) bool {
        const token = self.current orelse return false;
        return token.tag == .quoted or (token.tag == .word and isName(self.slice(token)) and !self.isAtWindowClause());
    }

    /// Whether the current token can be the name of a collation or a part of a type. Only such a name
    /// can also follow something without an `AS` in between.
    pub fn isAtPlainName(self: *const Parser) bool {
        const token = self.current orelse return false;
        return token.tag == .quoted or (token.tag == .word and keywords.get(self.slice(token)) == null and !self.isAtWindowClause());
    }

    /// Whether the current word is a `FILTER` or `OVER` that goes on with a function call. As in sqlite3,
    /// the tokens around it decide that, and it is a name anywhere else.
    pub fn isAtFilterOrOver(self: *const Parser) bool {
        const is_over = self.isWord("OVER");
        if (self.previous != .right_paren or !(is_over or self.isWord("FILTER"))) return false;
        const next = self.peek(1) orelse return false;
        return next.tag == .left_paren or (is_over and self.isWindowName(next));
    }

    /// Whether the current word is a `WINDOW` that sqlite3 takes as the start of the clause, because the
    /// name of a window and an `AS` follow it. It is a name anywhere else.
    pub fn isAtWindowClause(self: *const Parser) bool {
        if (!self.isWord("WINDOW")) return false;
        const name = self.peek(1) orelse return false;
        const after = self.peek(2) orelse return false;
        return self.isWindowName(name) and after.tag == .word and std.ascii.eqlIgnoreCase(self.slice(after), "AS");
    }

    /// Whether sqlite3 takes `token` as the name of a window when it looks ahead.
    fn isWindowName(self: *const Parser, token: Token) bool {
        if (token.tag == .quoted) return true;
        return token.tag == .word and isName(self.slice(token)) and !std.ascii.eqlIgnoreCase(self.slice(token), "INDEXED");
    }

    /// The token `distance` after the current one, or null if the tokens end before it.
    pub fn peek(self: *const Parser, distance: usize) ?Token {
        var ahead = self.tokenizer;
        var token = self.current;
        for (0..distance) |_| token = ahead.next() catch null;
        return token;
    }

    /// Moves on to the next token.
    pub fn advance(self: *Parser) void {
        self.previous = if (self.current) |token| token.tag else null;
        // `Tokenizer.unreadable` remembers the error.
        self.current = self.tokenizer.next() catch null;
    }

    /// If the current token is a `tag`, reads it and returns true.
    pub fn takeTag(self: *Parser, tag: Tag) bool {
        if (!self.isTag(tag)) return false;
        self.advance();
        return true;
    }

    /// Reads a `tag`, which must be the current token.
    pub fn expect(self: *Parser, tag: Tag) error{Syntax}!void {
        if (!self.takeTag(tag)) return error.Syntax;
    }

    /// If the current token is the word `text`, reads it and returns true.
    pub fn takeWord(self: *Parser, text: []const u8) bool {
        if (!self.isWord(text)) return false;
        self.advance();
        return true;
    }

    /// Reads the word `text`, which must be the current token.
    pub fn expectWord(self: *Parser, text: []const u8) error{Syntax}!void {
        if (!self.takeWord(text)) return error.Syntax;
    }

    /// The text of `token`.
    pub fn slice(self: *const Parser, token: Token) []const u8 {
        return self.tokenizer.source[token.start..token.end];
    }

    /// Whether the current token is a `tag`.
    pub fn isTag(self: *const Parser, tag: Tag) bool {
        return if (self.current) |token| token.tag == tag else false;
    }

    /// Whether a subquery starts at the current token, which follows a `(`.
    pub fn isSubquery(self: *const Parser) bool {
        return self.isWord("SELECT") or self.isWord("VALUES") or self.isWord("WITH");
    }

    /// Whether the current token is the unquoted word `text`, ignoring case.
    pub fn isWord(self: *const Parser, text: []const u8) bool {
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
        .{ "NOT 1 NOT GLOB 2 like 3 GLOB 4", "(NOT (((NOT (1 GLOB 2)) LIKE 3) GLOB 4))" },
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

test "sql_expression: a variable has the number after the highest one, or that of its name" {
    for ([_][2][]const u8{
        .{ "? + ?", "(?1 + ?2)" },
        .{ "?007 = ?", "(?7 = ?8)" },
        .{ "f(?3, ?1, ?)", "f(?3, ?1, ?4)" },
        .{ "f(:a, ?, :b, :a, ?1, :A)", "f(?1, ?2, ?3, ?1, ?1, ?4)" },
        .{ "? IN (:a::b, :a(b), ?5, :a)", "(?1 IN (?2, ?3, ?5, ?6))" },
        .{ "-?1 COLLATE x", "((-?1) COLLATE \"x\")" },
        .{ "?32766", "?32766" },
    }) |case| try expectTree(case[1], case[0]);
    for ([_][]const u8{ "?0", "?32767", "?4294967296", "f(?32766, ?)", "f(?32766, :a)" }) |source| try expectRefusal(error.VariableOutOfRange, source);
    for ([_][]const u8{ "@a", "$a", "#a", "1 + $a::b(c)" }) |source| try expectRefusal(error.Unsupported, source);
    for ([_][]const u8{ "? ?", "?1 :a", "? 1" }) |source| try expectRefusal(error.Syntax, source);
}

test "sql_expression: a name that would start a subquery is written in quotes" {
    for ([_][2][]const u8{
        .{ "with + 1", "(`with` + 1)" },
        .{ "With.a = x.with", "(`With`.a = x.`with`)" },
        .{ "- with(1)", "(-`with`(1))" },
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
        "(SELECT 1)",        "1 + (values (1))",      "(WITH a AS (SELECT 1) SELECT 2)", "(1, 2)",                "((1, 2) = (3, 4))",
        "EXISTS (SELECT 1)", "NOT EXISTS (SELECT 1)", "RAISE(IGNORE)",                   "current_time",          "@a",
        "$a",                "f(1 ORDER BY 2)",       "f(ORDER BY 2)",                   "f(1) FILTER (WHERE 1)", "f(*) over (x)",
        "f() OVER w",
    }) |source| try expectRefusal(error.Unsupported, source);
}

test "sql_expression: BETWEEN takes the first AND" {
    for ([_][2][]const u8{
        .{ "1 BETWEEN 0 AND 2 AND 0", "((1 BETWEEN 0 AND 2) AND 0)" },
        .{ "2 between 1 and 3 between 0 and 1", "((2 BETWEEN 1 AND 3) BETWEEN 0 AND 1)" },
        .{ "1 NOT BETWEEN 2 AND 3 = 4", "((NOT (1 BETWEEN 2 AND 3)) = 4)" },
        .{ "NOT 1 = 2 BETWEEN 3 AND 4 OR 5", "((NOT ((1 = 2) BETWEEN 3 AND 4)) OR 5)" },
        .{ "1 < 2 BETWEEN 3 < 4 AND 5 < 6", "((1 < 2) BETWEEN (3 < 4) AND (5 < 6))" },
        // Before the `AND`, no operator ends the operand, not even one that binds as strongly.
        .{ "1 BETWEEN 2 = 3 AND 4", "(1 BETWEEN (2 = 3) AND 4)" },
        .{ "1 BETWEEN NOT 2 AND NOT 3 = 4 AND 5", "((1 BETWEEN (NOT 2) AND (NOT (3 = 4))) AND 5)" },
        .{ "1 BETWEEN 2 BETWEEN 3 AND 4 AND 5", "(1 BETWEEN (2 BETWEEN 3 AND 4) AND 5)" },
        .{ "1 BETWEEN 2 AND NOT 3 BETWEEN 4 AND 5 AND 6", "((1 BETWEEN 2 AND (NOT (3 BETWEEN 4 AND 5))) AND 6)" },
        .{ "1 BETWEEN (2 AND 3) AND 4", "(1 BETWEEN (2 AND 3) AND 4)" },
        .{ "1 LIKE NOT 2 BETWEEN 3 AND 4 ESCAPE 5", "(1 LIKE (NOT (2 BETWEEN 3 AND 4)) ESCAPE 5)" },
        .{ "1 BETWEEN 2 LIKE 3 ESCAPE 4 AND 5", "(1 BETWEEN (2 LIKE 3 ESCAPE 4) AND 5)" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: IN with a list" {
    for ([_][2][]const u8{
        .{ "1 IN ()", "(1 IN ())" },
        .{ "1 NOT IN ( ) IS 2", "((NOT (1 IN ())) IS 2)" },
        .{ "1 in (NULL)", "(1 IN (NULL))" },
        .{ "NOT 2 NOT IN (1, a OR 3, (4))", "(NOT (NOT (2 IN (1, (a OR 3), 4))))" },
        .{ "1 = 2 IN (3) = 4", "(((1 = 2) IN (3)) = 4)" },
        .{ "1 < 2 IN (3) IN (4) AND 5", "((((1 < 2) IN (3)) IN (4)) AND 5)" },
        .{ "- 1 IN (2 IN (3, 4), f(5, 6))", "((-1) IN ((2 IN (3, 4)), f(5, 6)))" },
        .{ "1 IN (2 BETWEEN 3 AND 4, 5)", "(1 IN ((2 BETWEEN 3 AND 4), 5))" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: CASE" {
    for ([_][2][]const u8{
        .{ "CASE 1 WHEN 2 THEN 3 END", "CASE 1 WHEN 2 THEN 3 END" },
        .{ "case when 1 then 2 else 3 end", "CASE WHEN 1 THEN 2 ELSE 3 END" },
        .{ "CASE 1 WHEN 2 THEN 3 WHEN 4 THEN 5 ELSE 6 END", "CASE 1 WHEN 2 THEN 3 WHEN 4 THEN 5 ELSE 6 END" },
        .{ "- CASE 1 OR 2 WHEN 3 AND 4 THEN NOT 5 ELSE 6 = 7 END + 8", "((-CASE (1 OR 2) WHEN (3 AND 4) THEN (NOT 5) ELSE (6 = 7) END) + 8)" },
        .{ "CASE CASE WHEN 1 THEN 2 END WHEN 3 THEN CASE 4 WHEN 5 THEN 6 END END", "CASE CASE WHEN 1 THEN 2 END WHEN 3 THEN CASE 4 WHEN 5 THEN 6 END END" },
        // The `AND` inside belongs to no `BETWEEN` outside.
        .{ "1 BETWEEN CASE WHEN 2 AND 3 THEN 4 END AND 5", "(1 BETWEEN CASE WHEN (2 AND 3) THEN 4 END AND 5)" },
        // `END` is a name where an operand must be.
        .{ "CASE end WHEN end THEN end ELSE end END", "CASE end WHEN end THEN end ELSE end END" },
        .{ "f(CASE WHEN 1 THEN 2 END, 3)", "f(CASE WHEN 1 THEN 2 END, 3)" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_expression: BETWEEN, IN and CASE that do not follow the grammar are refused" {
    for ([_][]const u8{
        "1 BETWEEN",                     "1 BETWEEN 2",                          "1 BETWEEN 2 AND",                             "(1 BETWEEN 2) AND 3",
        "f(1 BETWEEN 2, 3)",             "1 BETWEEN 0 OR 1 AND 2",               "1 BETWEEN 0 OR 1 AND 2 AND 3",                "1 NOT NOT BETWEEN 2 AND 3",
        "1 LIKE 2 BETWEEN 3 ESCAPE 4",   "CAST(1 BETWEEN 2 AS INT)",             "f(1 BETWEEN 2 ORDER BY 3)",                   "BETWEEN 1 AND 2",
        "1 IN",                          "1 IN 2",                               "1 IN x'00'",                                  "1 IN not",
        "1 IN (",                        "1 IN (2",                              "1 IN (2,)",                                   "1 IN (,2)",
        "1 IN (3) + ",                   "1 IN (2 3)",                           "1 IN (DISTINCT 2)",                           "1 IN (2 ORDER BY 3)",
        "1 IN (2) (3)",                  "1 IN (2 AS INT)",                      "IN (1)",                                      "1 IN (2 ESCAPE 3)",
        "1 LIKE 2 IN (3 ESCAPE 4)",      "CASE",                                 "CASE END",                                    "CASE 1 END",
        "CASE WHEN 1 END",               "CASE WHEN THEN 1 END",                 "CASE WHEN 1 THEN 2",                          "CASE WHEN 1 ELSE 2 END",
        "CASE 1 ELSE 2 END",             "CASE 1 THEN 2 END",                    "CASE WHEN 1 THEN 2 ELSE 3",                   "CASE WHEN 1 THEN 2 THEN 3 END",
        "CASE WHEN 1 WHEN 2 THEN 3 END", "CASE WHEN 1 THEN 2 ELSE 3 ELSE 4 END", "CASE WHEN 1 THEN 2 ELSE 3 WHEN 4 THEN 5 END", "CASE 1, 2 WHEN 3 THEN 4 END",
        "(CASE WHEN 1 THEN 2)",          "CASE (WHEN 1 THEN 2 END)",             "CASE WHEN (1 THEN 2) END",                    "CASE WHEN 1 BETWEEN 2 THEN 3 END",
        "CASE WHEN 1 THEN 2 END END",    "1 WHEN 2",                             "1 THEN 2",                                    "1 ELSE 2",
        "1 END",                         "(1 END)",
    }) |source| try expectRefusal(error.Syntax, source);
}

test "sql_expression: forms of IN and operators that are not read yet are refused as such" {
    for ([_][]const u8{
        "1 IN (SELECT 2)", "1 NOT IN (VALUES (2))", "1 IN (WITH a AS (SELECT 1) SELECT 2)", "1 IN (2, (SELECT 3))", "1 IN ((2, 3))",
        "1 IN t",          "1 NOT IN main.t",       "1 IN \"t\"",                           "1 IN 't'",             "1 IN f(2)",
        "'a' MATCH 'a'",   "'a' NOT MATCH 'a'",     "'a' regexp 'a'",                       "'a' NOT REGEXP 'a'",
    }) |source| try expectRefusal(error.Unsupported, source);
}

test "sql_expression: BETWEEN, IN and CASE count for the depth of the tree" {
    const gpa = testing.allocator;
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "", " BETWEEN 0 AND 1", 999 },
        .{ "1 BETWEEN ", " AND 1", 999 },
        .{ "1 BETWEEN 0 AND (", ")", 999 },
        .{ "", " IN ()", 999 },
        .{ "", " IN (1, 2)", 999 },
        .{ "1 IN (2, ", ")", 999 },
        .{ "CASE ", " WHEN 1 THEN 2 END", 999 },
        .{ "CASE WHEN ", " THEN 2 END", 999 },
        .{ "CASE WHEN 1 THEN ", " END", 999 },
        .{ "CASE WHEN 1 THEN 2 ELSE ", " END", 999 },
        // With a `NOT`, each is two operators.
        .{ "", " NOT BETWEEN 0 AND 1", 499 },
        .{ "", " NOT IN (1, 2)", 499 },
    }) |case| {
        errdefer std.debug.print("{s}1{s}\n", .{ case[0], case[1] });
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const expression = try parse(arena.allocator(), try repeated(arena.allocator(), case[0], case[1], case[2]));
        const written = try std.fmt.allocPrint(arena.allocator(), "{f}", .{&expression});
        const again = try parse(arena.allocator(), written);
        try testing.expectEqualStrings(written, try std.fmt.allocPrint(arena.allocator(), "{f}", .{&again}));
        try testing.expectError(error.TooDeep, parse(arena.allocator(), try repeated(arena.allocator(), case[0], case[1], case[2] + 1)));
    }
    // What is never closed uses up no stack either.
    for ([_][]const u8{ "1 BETWEEN ", "1 IN (", "CASE ", "CASE WHEN 1 THEN " }) |before| {
        const source = try repeated(gpa, before, "", 200_000);
        defer gpa.free(source);
        try expectRefusal(error.Syntax, source);
    }
}

test "sql_expression: running out of memory in BETWEEN, IN and CASE is reported" {
    var buffer: [64 * 1024]u8 = undefined;
    var count: usize = 0;
    while (true) : (count += 1) {
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = count });
        const result = parse(failing.allocator(), "CASE 1 NOT BETWEEN 2 AND 3 WHEN 4 NOT IN (5, 6) THEN 7 IN () ELSE 8 END");
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 10);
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

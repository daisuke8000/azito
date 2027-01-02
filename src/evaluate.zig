//! Computes an expression from the values of one row, with the answers of sqlite3 3.55.
//!
//! This has two steps. `Preparer` turns the tree of `resolve` into an `Expression` once, and `evaluate`
//! computes that for each row. An `Expression` knows a column only by its place in the row, so nothing
//! here knows where a row comes from. The values of one row can come from several tables.
//!
//! All text is UTF-8, and so are the bytes of blobs that are read as text.
//!
//! What is not needed is not computed, and then it cannot be refused either. sqlite3 is not lazy
//! everywhere, and this follows it:
//!
//! * `CASE` computes only the branch that it takes, and no `WHEN` after that one.
//! * Where only the truth matters, as in `WHERE` and in a `CASE` without an operand, `AND`, `OR`, and
//!   `BETWEEN` stop as soon as they are decided. Where their value is used, they compute both sides.
//! * `AND` with a side that is written as 0 or `false`, and `OR` with one that is written as another
//!   number or `true`, compute nothing. A variable is not written as a number, whatever its value is.
//! * `IN` stops at the first match, but a list of more than two constants is always computed.
//! * In the `ON` of a `LEFT`, `RIGHT`, or `FULL JOIN`, `AND` and `OR` with such a side are like any other, and `x IN ()` is `0 AND x`. An alias there stands
//!   for an expression from outside of the `ON`, so this does not hold for what is in it.
//! * `coalesce` and `ifnull` stop at the first argument that is not NULL. Other functions compute all.
//!
//! Two rare cases still differ from sqlite3:
//!
//! * sqlite3 computes a constant with a function below a `COLLATE`, as in `1 + (abs(-1) COLLATE nocase)`,
//!   before the first row, even if it is in a branch that is not taken. Here it is computed, and can be
//!   refused, only when it is needed.
//! * `x NOT IN ()` has the same tree as `NOT (x IN ())`. sqlite3 takes only the first as a written 1 in an
//!   `OR`. Here neither is, so the other side of the `OR` is computed and can be refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const Affinity = @import("create_table.zig").Affinity;
const aggregate = @import("aggregate.zig");
const arithmetic = @import("arithmetic.zig");
const compare = @import("compare.zig");
const Collation = compare.Collation;
const convert = @import("convert.zig");
const Definition = @import("create_table.zig").Definition;
const functions = @import("functions.zig");
const like = @import("like.zig");
const MatchOperator = @import("sql_expression.zig").MatchOperator;
const UnaryOperator = @import("sql_expression.zig").UnaryOperator;
const readNumber = @import("sql_token.zig").readNumber;
const resolve = @import("resolve.zig");
const Resolved = resolve.Expression;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The reasons to refuse an expression before any row is known. sqlite3 refuses it even if there are no
/// rows. Of several mistakes in one expression, sqlite3 can name another one.
pub const PrepareError = Allocator.Error || functions.FindError || error{
    /// A hexadecimal number does not fit in 64 bits.
    HexTooBig,
    /// A comparison needs a collation that does not exist.
    UnknownCollation,
    /// There are more than `max_aggregates` different calls of aggregate functions.
    TooManyAggregates,
    /// There is an aggregate function where there can be none.
    MisusedAggregate,
    /// There is a function that only sqlite3 has, `->`, or `->>`.
    Unsupported,
};

/// The most different calls of aggregate functions in a statement. With its default limits, sqlite3 lets one more of them
/// through than columns.
pub const max_aggregates = resolve.max_columns + 1;

/// The reasons to refuse an expression for the values of a row. `error.TooBig` also stands for more than `Budget.max`.
pub const Error = functions.CallError || like.Error;

/// What a value of a row is.
pub const Source = union(enum) {
    column: resolve.Reference.Column,
    /// The rowid of the table with this index in `Query.tables`.
    rowid: usize,
    /// The result of an aggregate function, by its index in `Aggregates.calls`.
    aggregate: usize,
    /// The value of a term of the `GROUP BY`, by its index in there.
    key: usize,

    /// The index in `Query.tables` of the table that the value is read from. null if it is computed.
    pub fn table(self: Source) ?usize {
        return switch (self) {
            .column => |column| column.table,
            .rowid => |index| index,
            .aggregate, .key => null,
        };
    }
};

/// A call of an aggregate function, which is computed from many rows.
pub const Aggregate = struct {
    function: aggregate.Function,
    /// Computed for each row. Empty if there are none, as in `count(*)`.
    arguments: []const Expression,
    /// Whether equal values count only once. Then there is one argument.
    is_distinct: bool,
    /// For `min`, `max`, and a `DISTINCT`, which compare the values.
    collation: Collation,
    /// What this was made from.
    resolved: *const Resolved.Call,
};

/// Some of the kinds of values that an expression can have. Nobody asks about NULL and blobs.
pub const Kinds = struct {
    number: bool = false,
    text: bool = false,

    const anything: Kinds = .{ .number = true, .text = true };

    /// Adds those of `other`.
    pub fn include(self: *Kinds, other: Kinds) void {
        self.* = self.with(other);
    }

    fn with(self: Kinds, other: Kinds) Kinds {
        return .{ .number = self.number or other.number, .text = self.text or other.text };
    }
};

/// The calls of aggregate functions in the expressions of a statement. sqlite3 computes all of them, even if the value of
/// one turns out not to matter. Calls that are the same are here only once.
pub const Aggregates = struct {
    /// Prepares the arguments, so that they can be computed from a row of the table.
    arguments: *Preparer,
    /// In the order in which sqlite3 computes them.
    calls: std.ArrayList(Aggregate) = .empty,
    /// Why sqlite3 refuses an argument. This counts even if the value of the function does not matter.
    refusal: ?PrepareError = null,
};

/// An expression that can be computed. `Preparer` makes it.
pub const Expression = union(enum) {
    constant: Value,
    /// Where the value of a variable is. It can be another one each time the expression is computed.
    variable: *const Value,
    /// The place of the value in the row.
    column: usize,
    arithmetic_unary: ArithmeticUnary,
    arithmetic_binary: ArithmeticBinary,
    cast: Cast,
    not: *const Expression,
    logic: Logic,
    null_test: NullTest,
    truth_test: TruthTest,
    comparison: Compared,
    between: Between,
    in: In,
    case: Case,
    match: Match,
    call: Call,
    /// `coalesce(arguments)` or `ifnull(arguments)`.
    first_not_null: []const Expression,

    /// `operator operand`
    pub const ArithmeticUnary = struct { operator: arithmetic.Unary, operand: *const Expression };

    /// `left operator right`
    pub const ArithmeticBinary = struct { operator: arithmetic.Binary, left: *const Expression, right: *const Expression };

    /// `CAST(operand AS type)`, where `target` is the affinity of the type.
    pub const Cast = struct { operand: *const Expression, target: Affinity };

    /// `operand ISNULL`, or with `is_negated`, `operand NOTNULL`.
    pub const NullTest = struct { operand: *const Expression, is_negated: bool };

    /// `left operator right`
    pub const Compared = struct { operator: Comparison, rule: Rule, left: *const Expression, right: *const Expression };

    /// A function call with as many arguments as the function takes. All of them are computed.
    pub const Call = struct {
        function: *const functions.Function,
        arguments: []const Expression,
        /// Matters only if the function compares its arguments.
        collation: Collation,
    };

    /// `left AND right` or `left OR right`
    pub const Logic = struct {
        operator: enum { @"and", @"or" },
        left: *const Expression,
        right: *const Expression,
    };

    /// `operand IS wanted`, or with `is_negated`, `operand IS NOT wanted`. It is never NULL.
    pub const TruthTest = struct { operand: *const Expression, wanted: bool, is_negated: bool };

    /// `value BETWEEN lower AND upper`. The two comparisons can have different rules.
    pub const Between = struct {
        value: *const Expression,
        lower: *const Expression,
        lower_rule: Rule,
        upper: *const Expression,
        upper_rule: Rule,
    };

    /// `value IN (items)`. There is at least one item.
    pub const In = struct {
        value: *const Expression,
        items: []const Expression,
        rule: Rule,
        /// Whether all items are computed first, even if an earlier one matches.
        computes_all: bool,
    };

    /// A `CASE` with or without an operand.
    pub const Case = struct {
        /// Without an operand, each `when` is a condition.
        operand: ?*const Expression,
        branches: []const Branch,
        otherwise: ?*const Expression,

        /// `WHEN when THEN then`. `rule` is used only if there is an operand.
        pub const Branch = struct { when: Expression, rule: Rule, then: Expression };
    };

    /// `value LIKE pattern ESCAPE escape` or `value GLOB pattern`. Only `LIKE` has an escape.
    pub const Match = struct {
        operator: MatchOperator,
        value: *const Expression,
        pattern: *const Expression,
        escape: ?*const Expression,
    };
};

/// The operators that compare two values.
pub const Comparison = enum {
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    /// `IS`, for which NULL is equal to NULL.
    is,
    is_not,
};

/// How to compare two values.
pub const Rule = struct {
    conversion: Conversion = .none,
    collation: Collation = .binary,

    /// What is done with both values before they are compared.
    pub const Conversion = enum {
        none,
        /// Text that is all number becomes that number.
        numeric,
        /// If one is text, a number on the other side becomes text.
        text,

        /// For an expression that is compared with others by its own rule only, as in `IN`.
        fn ofOne(affinity: ?Affinity) Conversion {
            return switch (affinity orelse return .none) {
                .integer, .real, .numeric => .numeric,
                .text => .text,
                .blob => .none,
            };
        }

        /// null means that the side is neither a column nor a `CAST`. That is not the same as `.blob`,
        /// the affinity of a column without a type.
        fn ofTwo(left: ?Affinity, right: ?Affinity) Conversion {
            const a: Conversion = .ofOne(left);
            const b: Conversion = .ofOne(right);
            if (a == .numeric or b == .numeric) return .numeric;
            if (left != null and right != null) return .none;
            return if (left == null) b else a;
        }
    };
};

/// Whether a value counts as true. null means NULL. Text and blobs count as the number at their start.
pub fn truth(value: Value) ?bool {
    return switch (value) {
        .null => null,
        .integer => |integer| integer != 0,
        .real => |real| if (std.math.isNan(real)) null else real != 0,
        .text, .blob => convert.toReal(value) != 0,
    };
}

/// The answer of `a operator b`. null means NULL. `arena` holds text that is made from numbers.
pub fn compareValues(arena: Allocator, operator: Comparison, a: Value, b: Value, rule: Rule) Allocator.Error!?bool {
    if (operator != .is and operator != .is_not and (compare.isNull(a) or compare.isNull(b))) return null;
    const order = try orderBy(arena, a, b, rule);
    return switch (operator) {
        .equal, .is => order == .eq,
        .not_equal, .is_not => order != .eq,
        .less => order == .lt,
        .less_equal => order != .gt,
        .greater => order == .gt,
        .greater_equal => order != .lt,
    };
}

fn orderBy(arena: Allocator, a: Value, b: Value, rule: Rule) Allocator.Error!Order {
    const target: Affinity = switch (rule.conversion) {
        .none => return compare.order(a, b, rule.collation),
        .numeric => .numeric,
        .text => if (a == .text or b == .text) .text else return compare.order(a, b, rule.collation),
    };
    return compare.order(try convert.applyAffinity(arena, a, target), try convert.applyAffinity(arena, b, target), rule.collation);
}

fn ofTruth(value: ?bool) Value {
    return .{ .integer = @intFromBool(value orelse return .null) };
}

/// The most bytes that the values of a running statement take at any one time, unless `Budget.max` is another number. So a
/// statement cannot use up the memory by asking for many long texts, or for a copy of one in every row. It is the length of the
/// longest single value.
pub const max_held = functions.max_length;

/// Counts the bytes that a running statement holds: the values that are computed for the current row, and everything that is
/// kept from one row to the next. Values that are only read for the current row do not count.
pub const Budget = struct {
    gpa: Allocator,
    max: usize = max_held,
    total: usize = 0,
    /// Whether an allocation failed because of `max`.
    is_full: bool = false,

    /// For what is kept from one row to the next. Fails if there would be more than `max`. `explain` tells this from a lack of
    /// memory. `self` may not be moved while it is used.
    pub fn allocator(self: *Budget) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Makes room for `len` more bytes.
    pub fn allow(self: *Budget, len: usize) void {
        self.max +|= len;
    }

    /// The reason to give for `err`.
    pub fn explain(self: *Budget, err: anytype) (@TypeOf(err) || error{TooBig}) {
        defer self.is_full = false;
        return if (err == error.OutOfMemory and self.is_full) error.TooBig else err;
    }

    fn hasRoom(self: *Budget, len: usize) bool {
        // `max` can go back to what it was before some rows were read, while what was kept of them is still there.
        if (len <= self.max -| self.total) return true;
        self.is_full = true;
        return false;
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        if (!self.hasRoom(len)) return null;
        const bytes = self.gpa.rawAlloc(len, alignment, return_address) orelse return null;
        self.total += len;
        return bytes;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        if (!self.hasRoom(new_len -| memory.len)) return false;
        if (!self.gpa.rawResize(memory, alignment, new_len, return_address)) return false;
        self.total = self.total - memory.len + new_len;
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        if (!self.hasRoom(new_len -| memory.len)) return null;
        const bytes = self.gpa.rawRemap(memory, alignment, new_len, return_address) orelse return null;
        self.total = self.total - memory.len + new_len;
        return bytes;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        self.gpa.rawFree(memory, alignment, return_address);
        self.total -= memory.len;
    }
};

/// What is kept in a `Budget` beside something else that counts there too, so that the two can be told apart.
pub const Share = struct {
    budget: *Budget,
    /// How many bytes of `budget` this has.
    held: usize = 0,

    /// Like `Budget.allocator`. `self` may not be moved while it is used.
    pub fn allocator(self: *Share) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *Share = @ptrCast(@alignCast(ptr));
        const bytes = Budget.alloc(self.budget, len, alignment, return_address) orelse return null;
        self.held += len;
        return bytes;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *Share = @ptrCast(@alignCast(ptr));
        if (!Budget.resize(self.budget, memory, alignment, new_len, return_address)) return false;
        self.held = self.held - memory.len + new_len;
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *Share = @ptrCast(@alignCast(ptr));
        const bytes = Budget.remap(self.budget, memory, alignment, new_len, return_address) orelse return null;
        self.held = self.held - memory.len + new_len;
        return bytes;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *Share = @ptrCast(@alignCast(ptr));
        Budget.free(self.budget, memory, alignment, return_address);
        self.held -= memory.len;
    }
};

/// Holds the values that are computed for one row.
///
/// What an operator needs from its operands goes into an `inner` one, which is freed once the result is there. So the memory for a
/// long text is not needed once for each level of a deep expression, or for each item of a list.
pub const Memory = struct {
    arena: std.heap.ArenaAllocator,
    budget: *Budget,
    /// How many bytes of `budget` this has.
    held: usize = 0,

    /// Nothing is allocated yet. `budget` has to stay where it is until `deinit`.
    pub fn init(budget: *Budget) Memory {
        return .{ .arena = .init(budget.gpa), .budget = budget };
    }

    /// Memory that ends before `self` does.
    pub fn inner(self: *const Memory) Memory {
        return .init(self.budget);
    }

    /// Frees everything.
    pub fn deinit(self: *Memory) void {
        self.budget.total -= self.held;
        self.arena.deinit();
        self.* = undefined;
    }

    /// Forgets all values.
    pub fn reset(self: *Memory, mode: std.heap.ArenaAllocator.ResetMode) void {
        self.budget.total -= self.held;
        self.held = 0;
        _ = self.arena.reset(mode); // It can still be used even if nothing could be retained.
    }

    /// For what does not count, such as the values that are read from a row.
    pub fn uncounted(self: *Memory) Allocator {
        return self.arena.allocator();
    }

    /// Fails if there is no room in `budget`. `Budget.explain` tells this from a lack of memory.
    fn allocator(self: *Memory) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn count(self: *Memory, len: usize) void {
        self.held += len;
        self.budget.total += len;
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ptr));
        if (!self.budget.hasRoom(len)) return null;
        const bytes = self.arena.allocator().rawAlloc(len, alignment, return_address) orelse return null;
        self.count(len);
        return bytes;
    }

    /// What an arena gets back can often not be used again, so it still counts.
    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *Memory = @ptrCast(@alignCast(ptr));
        const added = new_len -| memory.len;
        if (!self.budget.hasRoom(added)) return false;
        if (!self.arena.allocator().rawResize(memory, alignment, new_len, return_address)) return false;
        self.count(added);
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        return if (resize(ptr, memory, alignment, new_len, return_address)) memory.ptr else null;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *Memory = @ptrCast(@alignCast(ptr));
        self.arena.allocator().rawFree(memory, alignment, return_address);
    }
};

/// Computes `expression`. `row` has the value of each of `Preparer.columns`, as a reader of the table gets
/// it: an integer that is stored in a REAL column has to be a real number already. The result points into
/// `expression`, `row`, `memory`, the value of a variable, or static memory. If there is no room in the budget of `memory`, this
/// returns `error.TooBig`.
pub fn evaluate(memory: *Memory, expression: *const Expression, row: []const Value) Error!Value {
    const evaluator: Evaluator = .{ .memory = memory, .row = row };
    return evaluator.value(expression) catch |err| memory.budget.explain(err);
}

/// Whether a `WHERE` with this condition keeps the row. NULL counts as false. Nothing stays in `memory`.
///
/// sqlite3 takes the conditions between the outer `AND`s apart. It computes those without a column once,
/// before the first row, so they can be refused even if another condition is false.
pub fn isTrue(memory: *Memory, condition: *const Expression, row: []const Value) Error!bool {
    const evaluator: Evaluator = .{ .memory = memory, .row = row };
    return evaluator.holds(condition, false) catch |err| memory.budget.explain(err);
}

const Evaluator = struct {
    /// Where the result goes.
    memory: *Memory,
    row: []const Value,

    /// Each kind has a function of its own, and those are given pointers. A tree can be deep and this calls
    /// itself, so it must not need much of the stack. Each function puts nothing but its result into `memory`, apart from
    /// numbers as text.
    fn value(self: *const Evaluator, expression: *const Expression) Error!Value {
        switch (expression.*) {
            .constant => |*constant| return constant.*,
            .variable => |variable| return variable.*,
            .column => |place| return self.row[place],
            .arithmetic_unary => |*unary| return self.unaryValue(unary),
            .arithmetic_binary => |*binary| return self.binaryValue(binary),
            .cast => |*cast| return self.castValue(cast),
            .not => |operand| return self.notValue(operand),
            .logic => |*logic| return self.logicValue(logic),
            .null_test => |*null_test| return self.nullTestValue(null_test),
            .truth_test => |*truth_test| return self.truthTestValue(truth_test),
            .comparison => |*comparison| return self.comparisonValue(comparison),
            .between => |*between| return self.betweenValue(between),
            .in => |*in| return self.inValue(in),
            .case => |*case| return self.caseValue(case),
            .match => |*match| return self.matchValue(match),
            .call => |*call| return self.callValue(call),
            .first_not_null => |arguments| return self.firstNotNull(arguments),
        }
    }

    /// The same row, for operands whose values are not needed for longer than `memory`.
    fn within(self: *const Evaluator, memory: *Memory) Evaluator {
        return .{ .memory = memory, .row = self.row };
    }

    /// Returns `result`, which was made from `operands`, so that it can be used after they are freed. `expressions` are what they
    /// were computed from.
    fn keep(self: *const Evaluator, result: Value, operands: []const Value, expressions: []const Expression) Error!Value {
        var kept = result;
        switch (kept) {
            .null, .integer, .real => {},
            .text, .blob => |*bytes| for (operands, expressions) |operand, *expression| {
                if (!isStored(expression) and pointsInto(bytes.*, operand)) {
                    bytes.* = try self.memory.allocator().dupe(u8, bytes.*);
                    break;
                }
            },
        }
        return kept;
    }

    /// Whether the value is there without computing anything, so that it is not freed with the operands.
    fn isStored(expression: *const Expression) bool {
        return switch (expression.*) {
            .constant, .variable, .column => true,
            else => false,
        };
    }

    fn pointsInto(bytes: []const u8, operand: Value) bool {
        const all = switch (operand) {
            .null, .integer, .real => return false,
            .text, .blob => |all| all,
        };
        const start = @intFromPtr(bytes.ptr);
        return start >= @intFromPtr(all.ptr) and start <= @intFromPtr(all.ptr) + all.len;
    }

    fn unaryValue(self: *const Evaluator, unary: *const Expression.ArithmeticUnary) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        return arithmetic.unary(unary.operator, try self.within(&memory).value(unary.operand));
    }

    fn binaryValue(self: *const Evaluator, binary: *const Expression.ArithmeticBinary) Error!Value {
        if (binary.operator == .concat and (isJoin(binary.left) or isJoin(binary.right))) return self.joinedValue(binary);
        var memory = self.memory.inner();
        defer memory.deinit();
        const operands = self.within(&memory);
        const left = try operands.value(binary.left);
        const right = try operands.value(binary.right);
        return arithmetic.binary(self.memory.allocator(), binary.operator, left, right, arithmetic.default_max_len);
    }

    fn isJoin(expression: *const Expression) bool {
        return expression.* == .arithmetic_binary and expression.arithmetic_binary.operator == .concat;
    }

    /// Joins all texts of a tree of `||` at once. With one text for each `||`, the time for a deep tree would grow with the square of
    /// its depth.
    fn joinedValue(self: *const Evaluator, binary: *const Expression.ArithmeticBinary) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        var texts: std.ArrayList([]const u8) = .empty;
        _ = try self.within(&memory).addJoined(&texts, binary) orelse return .null;
        return .{ .text = try std.mem.concat(self.memory.allocator(), u8, texts.items) };
    }

    /// Adds the texts that `binary`, a `||`, joins. Returns the length of all of them, or null if the result is NULL. Refuses what
    /// is too long at the same `||` as if each of them made a text.
    fn addJoined(self: *const Evaluator, texts: *std.ArrayList([]const u8), binary: *const Expression.ArithmeticBinary) Error!?usize {
        const left = try self.addOperand(texts, binary.left);
        const right = try self.addOperand(texts, binary.right);
        return try arithmetic.joinedLen(left orelse return null, right orelse return null, arithmetic.default_max_len);
    }

    fn addOperand(self: *const Evaluator, texts: *std.ArrayList([]const u8), operand: *const Expression) Error!?usize {
        if (isJoin(operand)) return self.addJoined(texts, &operand.arithmetic_binary);
        return self.addText(texts, try self.value(operand));
    }

    fn addText(self: *const Evaluator, texts: *std.ArrayList([]const u8), operand: Value) Error!?usize {
        if (compare.isNull(operand)) return null;
        const text = try arithmetic.textOf(self.memory.allocator(), operand);
        try texts.append(self.memory.allocator(), text);
        return text.len;
    }

    fn castValue(self: *const Evaluator, cast: *const Expression.Cast) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operand = try self.within(&memory).value(cast.operand);
        const result = try convert.cast(self.memory.allocator(), operand, cast.target);
        return self.keep(result, &.{operand}, cast.operand[0..1]);
    }

    /// The truth of the value. Nothing stays in `memory`.
    fn truthOf(self: *const Evaluator, expression: *const Expression) Error!?bool {
        var memory = self.memory.inner();
        defer memory.deinit();
        return truth(try self.within(&memory).value(expression));
    }

    fn notValue(self: *const Evaluator, operand: *const Expression) Error!Value {
        return ofTruth(!(try self.truthOf(operand) orelse return .null));
    }

    fn nullTestValue(self: *const Evaluator, null_test: *const Expression.NullTest) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        return ofTruth(compare.isNull(try self.within(&memory).value(null_test.operand)) != null_test.is_negated);
    }

    fn truthTestValue(self: *const Evaluator, truth_test: *const Expression.TruthTest) Error!Value {
        const is_wanted = try self.truthOf(truth_test.operand) == truth_test.wanted;
        return ofTruth(is_wanted != truth_test.is_negated);
    }

    fn comparisonValue(self: *const Evaluator, comparison: *const Expression.Compared) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operands = self.within(&memory);
        const left = try operands.value(comparison.left);
        const right = try operands.value(comparison.right);
        return ofTruth(try compareValues(memory.allocator(), comparison.operator, left, right, comparison.rule));
    }

    fn callValue(self: *const Evaluator, call: *const Expression.Call) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        // Most calls have only a few, and then nothing has to be allocated for them.
        var few: [3]Value = undefined;
        const arguments = if (call.arguments.len <= few.len) few[0..call.arguments.len] else try memory.allocator().alloc(Value, call.arguments.len);
        const operands = self.within(&memory);
        for (arguments, call.arguments) |*argument, *expression| argument.* = try operands.value(expression);
        const result = try call.function.call(self.memory.allocator(), arguments, call.collation);
        return self.keep(result, arguments, call.arguments);
    }

    fn firstNotNull(self: *const Evaluator, arguments: []const Expression) Error!Value {
        for (arguments) |*argument| {
            const result = try self.value(argument);
            if (!compare.isNull(result)) return result;
        }
        return .null;
    }

    /// Computes both sides, even if the first decides.
    fn logicValue(self: *const Evaluator, logic: *const Expression.Logic) Error!Value {
        const left = try self.truthOf(logic.left);
        const right = try self.truthOf(logic.right);
        return ofTruth(switch (logic.operator) {
            .@"and" => both(left, right),
            .@"or" => either(left, right),
        });
    }

    fn betweenValue(self: *const Evaluator, between: *const Expression.Between) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operand = try self.within(&memory).value(between.value);
        const is_above = try self.compareWith(.greater_equal, &operand, between.lower, between.lower_rule);
        const is_below = try self.compareWith(.less_equal, &operand, between.upper, between.upper_rule);
        return ofTruth(both(is_above, is_below));
    }

    /// The answer of `left operator right`. Nothing stays in `memory`.
    fn compareWith(self: *const Evaluator, operator: Comparison, left: *const Value, right: *const Expression, rule: Rule) Error!?bool {
        var memory = self.memory.inner();
        defer memory.deinit();
        return compareValues(memory.allocator(), operator, left.*, try self.within(&memory).value(right), rule);
    }

    fn inValue(self: *const Evaluator, in: *const Expression.In) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operand = self.within(&memory).value(in.value) catch |err| {
            // sqlite3 computes the items first, so if one of them is refused too, that counts.
            if (in.computes_all and err != error.OutOfMemory) for (in.items) |*item| {
                _ = try self.isItem(in, &.null, item);
            };
            return err;
        };
        var result: ?bool = false;
        for (in.items) |*item| {
            result = either(result, try self.isItem(in, &operand, item));
            if (result == true and !in.computes_all) break;
        }
        return ofTruth(result);
    }

    /// Whether `operand` is equal to one item. If sqlite3 computes all items first, it puts them into a table, and then only these are converted. The
    /// operand mostly has its type already. But in a column that a `FULL JOIN` makes of several, it can be a value of a table with another type.
    fn isItem(self: *const Evaluator, in: *const Expression.In, operand: *const Value, item: *const Expression) Error!?bool {
        if (!in.computes_all) return self.compareWith(.equal, operand, item, in.rule);
        var memory = self.memory.inner();
        defer memory.deinit();
        const found = try self.within(&memory).value(item);
        const converted = switch (in.rule.conversion) {
            .none => found,
            .numeric => try convert.applyAffinity(memory.allocator(), found, .numeric),
            .text => try convert.applyAffinity(memory.allocator(), found, .text),
        };
        return compareValues(memory.allocator(), .equal, operand.*, converted, .{ .collation = in.rule.collation });
    }

    fn caseValue(self: *const Evaluator, case: *const Expression.Case) Error!Value {
        return if (try self.chosen(case)) |result| self.value(result) else .null;
    }

    /// The expression for the result, or null if it is NULL. Nothing stays in `memory`.
    fn chosen(self: *const Evaluator, case: *const Expression.Case) Error!?*const Expression {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operand = if (case.operand) |operand| try self.within(&memory).value(operand) else null;
        for (case.branches) |*branch| {
            const is_taken = if (operand) |*wanted|
                try self.compareWith(.equal, wanted, &branch.when, branch.rule) == true
            else
                try self.holds(&branch.when, false);
            if (is_taken) return &branch.then;
        }
        return case.otherwise;
    }

    fn matchValue(self: *const Evaluator, match: *const Expression.Match) Error!Value {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operands = self.within(&memory);
        // For sqlite3, this is a function whose first argument is the pattern.
        const pattern = try operands.value(match.pattern);
        const operand = try operands.value(match.value);
        return ofTruth(switch (match.operator) {
            .like => try like.like(memory.allocator(), operand, pattern, if (match.escape) |escape| try operands.value(escape) else null),
            .glob => try like.glob(memory.allocator(), operand, pattern),
        });
    }

    /// Whether the condition is true, or if it is NULL, `null_holds`. Gives the same as the truth of
    /// `value`, but stops as soon as the answer is known. Nothing stays in `memory`.
    fn holds(self: *const Evaluator, condition: *const Expression, null_holds: bool) Error!bool {
        switch (condition.*) {
            .not => |operand| return !try self.holds(operand, !null_holds),
            .logic => |*logic| {
                const left = try self.holds(logic.left, null_holds);
                // The left side decides if it is false for `AND`, or true for `OR`.
                if (left != (logic.operator == .@"and")) return left;
                return self.holds(logic.right, null_holds);
            },
            .truth_test => |*truth_test| {
                // NULL is neither true nor false, so it holds only for `IS NOT`.
                const is_true = try self.holds(truth_test.operand, !truth_test.wanted);
                return (is_true == truth_test.wanted) != truth_test.is_negated;
            },
            .between => |*between| return self.betweenHolds(between, null_holds),
            else => return self.valueHolds(condition, null_holds),
        }
    }

    fn betweenHolds(self: *const Evaluator, between: *const Expression.Between, null_holds: bool) Error!bool {
        var memory = self.memory.inner();
        defer memory.deinit();
        const operand = try self.within(&memory).value(between.value);
        if (!(try self.compareWith(.greater_equal, &operand, between.lower, between.lower_rule) orelse null_holds)) return false;
        return try self.compareWith(.less_equal, &operand, between.upper, between.upper_rule) orelse null_holds;
    }

    fn valueHolds(self: *const Evaluator, condition: *const Expression, null_holds: bool) Error!bool {
        return try self.truthOf(condition) orelse null_holds;
    }
};

/// `a AND b`, where null means NULL.
fn both(a: ?bool, b: ?bool) ?bool {
    if (a == false or b == false) return false;
    return if (a == null or b == null) null else true;
}

/// `a OR b`, where null means NULL.
fn either(a: ?bool, b: ?bool) ?bool {
    if (a == true or b == true) return true;
    return if (a == null or b == null) null else false;
}

/// The value of the word `true` or `false`, if the expression is one with at most a `COLLATE` around it. An
/// alias can stand for the word, but not for one with a `COLLATE`.
pub fn writtenTruth(resolved: *const Resolved) ?bool {
    var inner = resolved;
    while (inner.* == .collate) inner = inner.collate.operand;
    inner = resolve.withoutAlias(inner);
    return if (inner.* == .name and inner.name == .boolean) inner.name.boolean else null;
}

/// Turns the expressions of a statement into ones that can be computed from the same row.
pub const Preparer = struct {
    /// Owns the expressions. They also point into the trees that they were made from.
    arena: Allocator,
    /// The tables that the names were found in, in the order of `Query.tables`. Empty if there is no `FROM`.
    definitions: []const *const Definition = &.{},
    /// The value of each variable, in the order of the numbers. The expressions point to these. There have to be as
    /// many as the highest number of a variable.
    variables: []const Value = &.{},
    /// What a row has to hold for `evaluate`, in order. Each `prepare` adds what it needs.
    columns: std.ArrayList(Source) = .empty,
    /// If given, the place of each value that an expression needs is added here, also if it is in `columns` already.
    uses: ?*std.ArrayList(usize) = null,
    /// Where to add the calls of aggregate functions. null if there can be none.
    aggregates: ?*Aggregates = null,
    /// Whether the expression belongs to a `LEFT`, `RIGHT`, or `FULL JOIN`. Then sqlite3 uses no truth that is known without computing anything.
    is_outer_join: bool = false,
    /// sqlite3 looks for all functions first, and the message is about the last one that it did not find.
    function_error: ?functions.FindError = null,

    /// Prepares one expression.
    pub fn prepare(self: *Preparer, resolved: *const Resolved) PrepareError!Expression {
        self.function_error = null;
        const prepared = try self.part(resolved);
        if (self.function_error) |err| return err;
        if (prepared.refusal) |err| return err;
        return prepared.expression;
    }

    /// One of the conditions between the outer `AND`s of a `WHERE`.
    pub const Condition = struct {
        expression: Expression,
        /// Whether sqlite3 computes it only once, before the first row, because no column matters to it.
        is_constant: bool,
    };

    /// Prepares one of the conditions between the outer `AND`s of a `WHERE`.
    pub fn prepareCondition(self: *Preparer, resolved: *const Resolved) PrepareError!Condition {
        self.function_error = null;
        const prepared = try self.part(resolved);
        if (self.function_error) |err| return err;
        // Here sqlite3 makes the code for the parts of an answer that is known to be false.
        if (prepared.known_truth == false) if (prepared.unused_refusal) |err| return err;
        if (prepared.refusal) |err| return err;
        return .{ .expression = prepared.expression, .is_constant = prepared.is_constant or prepared.known_truth != null };
    }

    /// One term of an `ORDER BY`, or one column of a `DISTINCT`.
    pub const Term = struct {
        expression: Expression,
        /// For comparing the values of two rows.
        collation: Collation,
    };

    /// Prepares one of the conditions that belong to a `LEFT`, `RIGHT`, or `FULL JOIN`. It is computed for each row of the table on the right
    /// side, even if no column matters to it.
    pub fn prepareOuterJoinCondition(self: *Preparer, resolved: *const Resolved) PrepareError!Expression {
        self.is_outer_join = true;
        defer self.is_outer_join = false;
        return self.prepare(resolved);
    }

    /// Prepares one term of an `ORDER BY`, or one column of a `DISTINCT`. sqlite3 does not make the code for a
    /// term that changes nothing, and then it does not notice a number that is too big. For such a term,
    /// `is_computed` is false. A column is always computed.
    pub fn prepareTerm(self: *Preparer, resolved: *const Resolved, is_computed: bool) PrepareError!Term {
        self.function_error = null;
        const prepared = try self.part(resolved);
        if (self.function_error) |err| return err;
        // sqlite3 looks for the collation of every term before it makes the code for any of them.
        const refusal = prepared.refusal;
        prepared.refusal = null;
        const collation = prepared.collationWith(null, prepared);
        if (prepared.refusal) |err| return err;
        // sqlite3 does not see that a term without a column changes nothing, so it notices an aggregate function in there.
        // The error is compared without its optional. Zig 0.17.1 can take two different optional errors for the same one in a debug
        // build for x86_64.
        const is_misused = if (refusal) |err| err == error.MisusedAggregate else false;
        const is_noticed = is_misused and prepared.is_constant and self.definitions.len > 0;
        if (refusal) |err| if (is_computed or is_noticed) return err;
        return .{ .expression = prepared.expression, .collation = collation };
    }

    /// What a column of the result has on its own, whatever its value is.
    pub const Traits = struct {
        /// The name of its collation. null if it has none, as a constant or the rowid. Nobody has looked yet whether there is such a collation.
        collation: ?[]const u8 = null,
        /// null if it is not a column of a table or a `CAST`, with at most a `COLLATE` around it.
        affinity: ?Affinity = null,
    };

    /// Nobody has looked yet whether the column can be computed.
    pub fn traitsOf(self: *Preparer, resolved: *const Resolved) Allocator.Error!Traits {
        const prepared = self.part(resolved) catch |err| return switch (err) {
            error.OutOfMemory => |e| e,
            // Whoever prepares the column finds this too.
            else => .{},
        };
        return .{ .collation = prepared.collations.name(), .affinity = prepared.affinity };
    }

    /// What sqlite3 takes for possible about the value. It does not look at the values of constants, and says of every function that it can give anything.
    pub fn kindsOf(self: *Preparer, resolved: *const Resolved) Allocator.Error!Kinds {
        var kinds: Kinds = .{};
        var inner = resolved;
        while (true) switch (inner.*) {
            .collate => |*collate| inner = collate.operand,
            .unary => |*unary| {
                if (unary.operator != .plus) return kinds.with(.{ .number = true });
                inner = unary.operand;
            },
            .name => |reference| switch (reference) {
                .alias => |expression| inner = expression,
                .boolean => return kinds.with(.{ .number = true }),
                // It is a `coalesce`.
                .merged => return kinds.with(.anything),
                .column, .rowid, .derived => break,
            },
            .cast => break,
            .case => |*case| {
                for (case.branches) |*branch| kinds.include(try self.kindsOf(&branch.then));
                inner = case.otherwise orelse return kinds;
            },
            .binary => |*binary| return kinds.with(if (binary.operator == .concat) .{ .text = true } else .{ .number = true }),
            .variable, .call, .match => return kinds.with(.anything),
            .text => return kinds.with(.{ .text = true }),
            .null, .blob => return kinds,
            .number, .between, .in => return kinds.with(.{ .number = true }),
        };
        return kinds.with(switch ((try self.traitsOf(inner)).affinity orelse .blob) {
            .integer, .real, .numeric => .{ .number = true },
            .text => .{ .text = true },
            .blob => .anything,
        });
    }

    /// What an operator needs to know about its operand.
    const Part = struct {
        expression: Expression,
        /// null if it is not that of a column or a `CAST`.
        affinity: ?Affinity = null,
        collations: Collations = .{},
        /// Whether there is no column in it.
        is_constant: bool,
        /// Whether sqlite3 knows without computing anything that this is not NULL.
        is_literal: bool = false,
        /// The truth if `AND` and `OR` know it without computing anything.
        known_truth: ?bool = null,
        /// Why sqlite3 refuses this when it gets to the code for it. It never does if the value turns out not to matter.
        refusal: ?Refusal = null,
        /// The `refusal` that there would be if the operands of a known truth mattered.
        unused_refusal: ?Refusal = null,

        const Refusal = error{ HexTooBig, UnknownCollation, MisusedAggregate };

        /// Adds what an operator takes over from one of its operands. What sqlite3 is told last is what it reports.
        fn include(self: *Part, operand: *const Part) void {
            self.collations.include(operand.collations);
            self.is_constant = self.is_constant and operand.is_constant;
            self.refusal = operand.refusal orelse self.refusal;
        }

        /// The collation for a comparison of `self`, the left side, with `right`, if there is one. If there is
        /// no such collation, `result` is refused.
        fn collationWith(self: *const Part, right: ?*const Part, result: *Part) Collation {
            const others: Collations = if (right) |other| other.collations else .{};
            const name = self.collations.written() orelse others.written() orelse self.collations.column orelse others.column orelse return .binary;
            return Collation.parse(name) catch |err| {
                result.refusal = err;
                return .binary;
            };
        }

        fn ruleWith(self: *const Part, right: *const Part, result: *Part) Rule {
            return .{ .conversion = .ofTwo(self.affinity, right.affinity), .collation = self.collationWith(right, result) };
        }
    };

    /// The names of collations that an expression has.
    const Collations = struct {
        /// The first one after a `COLLATE` anywhere inside the expression.
        first: ?[]const u8 = null,
        /// Whether `first` counts. sqlite3 looks for the word `COLLATE` before it replaces the aliases, so in
        /// `z || ''`, it does not see one that is only in the expression that `z` stands for. But if it sees one
        /// anywhere, as in `z || ('' COLLATE rtrim)`, it takes the first, and that can be the one in `z`.
        is_seen: bool = false,
        /// Whether the expression is an alias. Then what is around it does not see a `COLLATE` in there.
        is_alias: bool = false,
        /// That of the column, if the expression is one with at most a `+` or a `CAST` around it. The rowid has none.
        /// An alias for something with a `COLLATE` counts as a column here.
        column: ?[]const u8 = null,

        /// The one after a `COLLATE`. It counts more than that of a column on either side of a comparison.
        fn written(self: Collations) ?[]const u8 {
            return if (self.is_seen) self.first else null;
        }

        /// The one for the expression alone.
        fn name(self: Collations) ?[]const u8 {
            return self.written() orelse self.column;
        }

        /// Adds those of the next operand of an operator.
        fn include(self: *Collations, operand: Collations) void {
            const found = operand.written() orelse return;
            self.first = self.first orelse found;
            self.is_seen = self.is_seen or !operand.is_alias;
        }
    };

    /// The result is in the arena and not on the stack, because a tree can be deep and this calls itself.
    /// For the same reason, the functions that this calls leave all the work after the operands to others.
    fn part(self: *Preparer, resolved: *const Resolved) PrepareError!*Part {
        switch (resolved.*) {
            .null => return self.combine(.{ .constant = .null }, &.{}),
            .number => |digits| return self.number(digits, false),
            .text => |text| return self.literal(.{ .text = text }),
            .blob => |bytes| return self.literal(.{ .blob = bytes }),
            .name => |reference| return self.referencePart(reference),
            // As for sqlite3, no column is in it, but whether it is NULL is not known.
            .variable => |index| return self.combine(.{ .variable = &self.variables[index - 1] }, &.{}),
            .unary => |*unary| return self.unaryPart(unary),
            .binary => |*binary| return self.binaryPart(binary),
            .match => |*match| return self.matchPart(match),
            .between => |*between| return self.betweenPart(between),
            .in => |*in| return self.inPart(in),
            .case => |*case| return self.casePart(case),
            .collate => |*collate| return self.collated(try self.part(collate.operand), collate.collation),
            .cast => |*cast| return self.casted(try self.part(cast.operand), .ofType(cast.type_name)),
            .call => |*call| return self.callPart(call),
        }
    }

    /// An operator with these operands.
    fn combine(self: *Preparer, expression: Expression, operands: []const *const Part) Allocator.Error!*Part {
        const result = try self.arena.create(Part);
        result.* = .{ .expression = expression, .is_constant = true };
        for (operands) |operand| result.include(operand);
        return result;
    }

    fn literal(self: *Preparer, value: Value) Allocator.Error!*Part {
        const result = try self.combine(.{ .constant = value }, &.{});
        result.is_literal = true;
        return result;
    }

    /// Something whose truth needs no operand, so sqlite3 makes no code for them.
    fn known(self: *Preparer, answer: bool, operands: []const *const Part) Allocator.Error!*Part {
        const result = try self.combine(.{ .constant = ofTruth(answer) }, operands);
        result.known_truth = answer;
        result.unused_refusal = result.refusal;
        result.refusal = null;
        return result;
    }

    fn number(self: *Preparer, digits: []const u8, is_negative: bool) PrepareError!*Part {
        const value = if (readNumber(self.arena, digits, is_negative)) |read| read.value else |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The parser refused a number with a `_` in a wrong place.
            error.Unreadable => unreachable,
            error.HexTooBig => |e| {
                const refused = try self.literal(.null);
                refused.refusal = e;
                return refused;
            },
        };
        const result = try self.literal(value);
        // sqlite3 marks only these numbers when it reads them.
        const is_marked = !is_negative and value == .integer and value.integer >= 0 and value.integer <= std.math.maxInt(i32);
        if (is_marked and std.mem.findScalar(u8, digits, '_') == null) result.known_truth = value.integer != 0;
        return result;
    }

    fn referencePart(self: *Preparer, reference: resolve.Reference) PrepareError!*Part {
        const source: Source = switch (reference) {
            .boolean => |value| return self.known(value, &.{}),
            .column => |column| .{ .column = column },
            .rowid => |table| .{ .rowid = table },
            .merged => |references| return self.mergedPart(references),
            .derived => |derived| return self.derivedPart(derived),
            .alias => |expression| {
                const was_outer_join = self.is_outer_join;
                self.is_outer_join = false;
                defer self.is_outer_join = was_outer_join;
                const result = try self.part(expression);
                result.collations.is_alias = true;
                return result;
            },
        };
        const result = try self.combine(.{ .column = try self.placeOf(source) }, &.{});
        result.is_constant = false;
        result.affinity = .integer;
        if (source == .column) {
            const column = &self.definitions[source.column.table].columns[source.column.index];
            result.affinity = if (column.has_affinity) column.affinity else null;
            result.collations.column = column.collation;
        }
        return result;
    }

    /// This is computed like the expression, but everything around it sees only a column, and not what is written in there.
    fn derivedPart(self: *Preparer, derived: *const resolve.Reference.Derived) PrepareError!*Part {
        const was_outer_join = self.is_outer_join;
        self.is_outer_join = false;
        defer self.is_outer_join = was_outer_join;
        const operand = try self.part(derived.expression);
        const result = try self.combine(operand.expression, &.{operand});
        result.affinity = derived.affinity;
        result.collations = .{ .column = derived.collation };
        if (derived.presence) |*presence| try self.addPresence(result, presence);
        return result;
    }

    /// Makes the value NULL if there is no row.
    fn addPresence(self: *Preparer, part_of_column: *Part, presence: *const resolve.Reference.Derived.Presence) PrepareError!void {
        const row = try self.referencePart(presence.reference);
        const branches = try self.arena.alloc(Expression.Case.Branch, 1);
        branches[0] = .{
            .when = .{ .null_test = .{ .operand = &row.expression, .is_negated = true } },
            .rule = .{ .conversion = .none, .collation = .binary },
            .then = part_of_column.expression,
        };
        part_of_column.expression = .{ .case = .{ .operand = null, .branches = branches, .otherwise = null } };
        part_of_column.is_constant = false;
    }

    /// As in sqlite3, this is a `coalesce` with the affinity and the collation of its first argument.
    fn mergedPart(self: *Preparer, references: []const resolve.Reference) PrepareError!*Part {
        const columns = try self.arena.alloc(*const Part, references.len);
        for (columns, references) |*column, reference| column.* = try self.referencePart(reference);
        const result = try self.combine(.{ .first_not_null = try self.expressionsOf(columns) }, columns);
        result.affinity = columns[0].affinity;
        result.collations.column = columns[0].collations.column;
        return result;
    }

    /// The place of the value in the row. Adds it if it is not there yet.
    pub fn placeOf(self: *Preparer, source: Source) Allocator.Error!usize {
        const place = for (self.columns.items, 0..) |other, i| {
            if (std.meta.eql(source, other)) break i;
        } else self.columns.items.len;
        if (place == self.columns.items.len) try self.columns.append(self.arena, source);
        if (self.uses) |uses| try uses.append(self.arena, place);
        return place;
    }

    fn collated(self: *Preparer, operand: *const Part, collation: []const u8) PrepareError!*Part {
        const result = try self.combine(operand.expression, &.{operand});
        result.affinity = operand.affinity;
        result.collations = .{ .first = collation, .is_seen = true };
        return result;
    }

    fn casted(self: *Preparer, operand: *const Part, target: Affinity) PrepareError!*Part {
        const result = try self.combine(.{ .cast = .{ .operand = &operand.expression, .target = target } }, &.{operand});
        result.affinity = target;
        result.collations.column = operand.collations.name();
        return result;
    }

    fn unaryPart(self: *Preparer, unary: *const Resolved.Unary) PrepareError!*Part {
        const operand = resolve.withoutAlias(unary.operand);
        if (unary.operator == .negate and operand.* == .number) return self.number(operand.number, true);
        return self.applyUnary(unary.operator, try self.part(unary.operand));
    }

    fn applyUnary(self: *Preparer, operator: UnaryOperator, operand: *const Part) PrepareError!*Part {
        switch (operator) {
            .plus => {
                const result = try self.combine(operand.expression, &.{operand});
                result.collations.column = operand.collations.name();
                result.is_literal = operand.is_literal;
                return result;
            },
            .negate => {
                const result = try self.combine(.{ .arithmetic_unary = .{ .operator = .minus, .operand = &operand.expression } }, &.{operand});
                result.is_literal = operand.is_literal;
                return result;
            },
            .bit_not => return self.combine(.{ .arithmetic_unary = .{ .operator = .bit_not, .operand = &operand.expression } }, &.{operand}),
            .not => return self.combine(.{ .not = &operand.expression }, &.{operand}),
            .is_null, .not_null => return self.nullTest(operand, operator == .not_null),
        }
    }

    fn nullTest(self: *Preparer, operand: *const Part, is_negated: bool) PrepareError!*Part {
        if (operand.is_literal) {
            const result = try self.known(is_negated, &.{});
            result.is_literal = true;
            return result;
        }
        return self.combine(.{ .null_test = .{ .operand = &operand.expression, .is_negated = is_negated } }, &.{operand});
    }

    fn binaryPart(self: *Preparer, binary: *const Resolved.Binary) PrepareError!*Part {
        const left = try self.part(binary.left);
        const right = try self.part(binary.right);
        return self.applyBinary(binary, left, right);
    }

    fn applyBinary(self: *Preparer, binary: *const Resolved.Binary, left: *const Part, right: *const Part) PrepareError!*Part {
        const operator: arithmetic.Binary = switch (binary.operator) {
            .@"and" => return self.logic(.@"and", left, right),
            .@"or" => return self.logic(.@"or", left, right),
            .equal => return self.comparison(.equal, left, right),
            .not_equal => return self.comparison(.not_equal, left, right),
            .is, .is_not => {
                const is_negated = binary.operator == .is_not;
                if (binary.right.* == .null) return self.nullTest(left, is_negated);
                const wanted = writtenTruth(binary.right) orelse return self.comparison(if (is_negated) .is_not else .is, left, right);
                return self.combine(.{ .truth_test = .{ .operand = &left.expression, .wanted = wanted, .is_negated = is_negated } }, &.{ left, right });
            },
            .less => return self.comparison(.less, left, right),
            .less_equal => return self.comparison(.less_equal, left, right),
            .greater => return self.comparison(.greater, left, right),
            .greater_equal => return self.comparison(.greater_equal, left, right),
            .bit_and => .bit_and,
            .bit_or => .bit_or,
            .shift_left => .shift_left,
            .shift_right => .shift_right,
            .add => .add,
            .subtract => .subtract,
            .multiply => .multiply,
            .divide => .divide,
            .remainder => .remainder,
            .concat => .concat,
            .arrow, .long_arrow => return error.Unsupported,
        };
        return self.combine(.{ .arithmetic_binary = .{ .operator = operator, .left = &left.expression, .right = &right.expression } }, &.{ left, right });
    }

    fn logic(self: *Preparer, operator: @FieldType(Expression.Logic, "operator"), left: *const Part, right: *const Part) PrepareError!*Part {
        const known_truth = switch (operator) {
            .@"and" => both(left.known_truth, right.known_truth),
            .@"or" => either(left.known_truth, right.known_truth),
        };
        if (!self.is_outer_join) if (known_truth) |answer| return self.known(answer, &.{ left, right });
        return self.combine(.{ .logic = .{ .operator = operator, .left = &left.expression, .right = &right.expression } }, &.{ left, right });
    }

    fn comparison(self: *Preparer, operator: Comparison, left: *const Part, right: *const Part) PrepareError!*Part {
        const result = try self.combine(.{ .comparison = .{
            .operator = operator,
            .rule = .{},
            .left = &left.expression,
            .right = &right.expression,
        } }, &.{ left, right });
        result.expression.comparison.rule = left.ruleWith(right, result);
        return result;
    }

    fn matchPart(self: *Preparer, match: *const Resolved.Match) PrepareError!*Part {
        if (match.operator == .glob and match.escape != null) self.function_error = error.WrongArgumentCount;
        const pattern = try self.part(match.pattern);
        const value = try self.part(match.value);
        const escape = if (match.escape) |escape| try self.part(escape) else null;
        return self.applyMatch(match.operator, value, pattern, escape);
    }

    fn applyMatch(self: *Preparer, operator: MatchOperator, value: *const Part, pattern: *const Part, escape: ?*const Part) PrepareError!*Part {
        const result = try self.combine(.{ .match = .{
            .operator = operator,
            .value = &value.expression,
            .pattern = &pattern.expression,
            .escape = if (escape) |given| &given.expression else null,
        } }, &.{ pattern, value });
        if (escape) |given| result.include(given);
        return result;
    }

    fn betweenPart(self: *Preparer, between: *const Resolved.Between) PrepareError!*Part {
        const value = try self.part(between.value);
        const lower = try self.part(between.lower);
        const upper = try self.part(between.upper);
        return self.applyBetween(value, lower, upper);
    }

    fn applyBetween(self: *Preparer, value: *const Part, lower: *const Part, upper: *const Part) PrepareError!*Part {
        const result = try self.combine(.{ .between = .{
            .value = &value.expression,
            .lower = &lower.expression,
            .lower_rule = .{},
            .upper = &upper.expression,
            .upper_rule = .{},
        } }, &.{ value, lower, upper });
        result.expression.between.lower_rule = value.ruleWith(lower, result);
        result.expression.between.upper_rule = value.ruleWith(upper, result);
        return result;
    }

    fn inPart(self: *Preparer, in: *const Resolved.In) PrepareError!*Part {
        const value = try self.part(in.value);
        return self.applyIn(value, try self.parts(in.items));
    }

    fn applyIn(self: *Preparer, value: *const Part, items: []const *const Part) PrepareError!*Part {
        if (items.len == 0) return if (self.is_outer_join)
            self.combine(.{ .logic = .{ .operator = .@"and", .left = &.{ .constant = .{ .integer = 0 } }, .right = &value.expression } }, &.{value})
        else
            self.known(false, &.{value});
        const all = try self.combine(.{ .constant = .null }, items);
        const result = try self.combine(.{
            .in = .{
                .value = &value.expression,
                .items = try self.expressionsOf(items),
                // Only the left side counts, even for a `COLLATE`.
                .rule = .{ .conversion = .ofOne(value.affinity) },
                .computes_all = items.len > 2 and all.is_constant,
            },
        }, &.{ value, all });
        result.expression.in.rule.collation = value.collationWith(null, result);
        return result;
    }

    fn casePart(self: *Preparer, case: *const Resolved.Case) PrepareError!*Part {
        const operand = if (case.operand) |operand| try self.part(operand) else null;
        const pairs = try self.arena.alloc([2]*const Part, case.branches.len);
        for (pairs, case.branches) |*pair, *branch| {
            pair[0] = try self.part(&branch.when);
            pair[1] = try self.part(&branch.then);
        }
        const otherwise = if (case.otherwise) |otherwise| try self.part(otherwise) else null;
        return self.applyCase(operand, pairs, otherwise);
    }

    fn applyCase(self: *Preparer, operand: ?*const Part, pairs: []const [2]*const Part, otherwise: ?*const Part) PrepareError!*Part {
        const branches = try self.arena.alloc(Expression.Case.Branch, pairs.len);
        const result = try self.combine(.{ .case = .{
            .operand = if (operand) |value| &value.expression else null,
            .branches = branches,
            .otherwise = if (otherwise) |value| &value.expression else null,
        } }, &.{});
        if (operand) |value| result.include(value);
        for (branches, pairs) |*branch, pair| {
            const when, const then = pair;
            result.include(when);
            const rule: Rule = if (operand) |value| value.ruleWith(when, result) else .{};
            result.include(then);
            branch.* = .{ .when = when.expression, .rule = rule, .then = then.expression };
        }
        if (otherwise) |value| result.include(value);
        return result;
    }

    fn callPart(self: *Preparer, call: *const Resolved.Call) PrepareError!*Part {
        // `DISTINCT` changes nothing for a function that is not an aggregate one.
        if (resolve.isAggregate(call.name.text, call.arguments.len)) {
            return self.aggregatePart(aggregate.Function.find(call.name.text) orelse return error.Unsupported, call);
        }
        if (functions.isMissing(call.name.text)) return error.Unsupported;
        const function = functions.find(call.name.text, call.arguments.len) catch |err| {
            self.function_error = err;
            return self.combine(.{ .constant = .null }, try self.parts(call.arguments));
        };
        return self.applyCall(function, try self.parts(call.arguments));
    }

    /// For what is around it, the result is a value without a type. But a `COLLATE` in the argument counts, as in any call.
    fn aggregatePart(self: *Preparer, function: aggregate.Function, call: *const Resolved.Call) PrepareError!*Part {
        const aggregates = self.aggregates orelse {
            const misused = try self.combine(.{ .constant = .null }, try self.parts(call.arguments));
            misused.refusal = error.MisusedAggregate;
            return misused;
        };
        const preparer = aggregates.arguments;
        preparer.function_error = null;
        const arguments = try preparer.parts(call.arguments);
        self.function_error = preparer.function_error orelse self.function_error;

        const holder = try self.combine(.{ .constant = .null }, arguments);
        const collation = if (call.is_distinct or function.isExtreme()) collationOf(arguments, holder) else .binary;
        aggregates.refusal = holder.refusal orelse aggregates.refusal;
        // sqlite3 looks at this only after it has found all names and functions.
        if (call.is_distinct and call.arguments.len != 1) aggregates.refusal = error.WrongArgumentCount;
        const index = for (aggregates.calls.items, 0..) |*other, i| {
            if (resolve.areSameCalls(call, other.resolved)) break i;
        } else aggregates.calls.items.len;
        if (index == aggregates.calls.items.len) {
            if (index == max_aggregates) return error.TooManyAggregates;
            try aggregates.calls.append(self.arena, .{
                .function = function,
                .arguments = try self.expressionsOf(arguments),
                .is_distinct = call.is_distinct,
                .collation = collation,
                .resolved = call,
            });
        }
        const result = try self.combine(.{ .column = try self.placeOf(.{ .aggregate = index }) }, arguments);
        result.is_constant = false;
        result.refusal = null;
        return result;
    }

    fn applyCall(self: *Preparer, function: *const functions.Function, arguments: []const *const Part) PrepareError!*Part {
        const expressions = try self.expressionsOf(arguments);
        if (function.run == .first_not_null) return self.combine(.{ .first_not_null = expressions }, arguments);
        const result = try self.combine(.{ .call = .{ .function = function, .arguments = expressions, .collation = .binary } }, arguments);
        if (function.run == .comparing) result.expression.call.collation = collationOf(arguments, result);
        return result;
    }

    /// The collation for a function that compares these arguments. That of the first argument that has one
    /// counts. Unlike in a comparison, one after a `COLLATE` does not count more than that of a column.
    fn collationOf(arguments: []const *const Part, result: *Part) Collation {
        var unknown: ?Part.Refusal = null;
        const collation: Collation = for (arguments) |argument| {
            const name = argument.collations.name() orelse continue;
            // After one that does not exist, sqlite3 goes on to the next argument.
            break Collation.parse(name) catch |err| {
                unknown = err;
                continue;
            };
        } else .binary;
        // sqlite3 looks for the collation before it makes the code for the arguments.
        result.refusal = result.refusal orelse unknown;
        return collation;
    }

    fn parts(self: *Preparer, resolved: []const Resolved) PrepareError![]const *const Part {
        const results = try self.arena.alloc(*const Part, resolved.len);
        for (results, resolved) |*result, *one| result.* = try self.part(one);
        return results;
    }

    fn expressionsOf(self: *Preparer, operands: []const *const Part) Allocator.Error![]const Expression {
        const results = try self.arena.alloc(Expression, operands.len);
        for (results, operands) |*result, operand| result.* = operand.expression;
        return results;
    }
};

const test_table = "CREATE TABLE t(k INTEGER PRIMARY KEY, i INT, s TEXT, x, c TEXT COLLATE NOCASE, r REAL, e COLLATE nope)";

/// The values of the row in `test_table`.
fn testValue(source: Source) Value {
    return switch (source) {
        .rowid => .{ .integer = 7 },
        .column => |column| ([_]Value{ .null, .{ .integer = 1 }, .{ .text = "1" }, .{ .integer = 1 }, .{ .text = "abc" }, .{ .real = 1 }, .null })[column.index],
        .aggregate, .key => unreachable, // Only a statement with groups has these.
    };
}

const Purpose = enum { value, condition };

fn evaluateSource(arena: Allocator, source: []const u8, purpose: Purpose) !Value {
    const definition = (try @import("create_table.zig").parse(arena, test_table)).?;
    const entry: @import("schema.zig").Entry = .{
        .object = .{ .table = .{ .definition = definition } },
        .name = "t",
        .table_name = "t",
        .root_page = 2,
        .sql = test_table,
    };
    var reader: @import("sql_select.zig").Reader = .init(arena, try std.mem.concat(arena, u8, &.{ "SELECT ", source, " FROM t" }));
    const select = (try reader.next()).?;
    const query = try resolve.resolve(arena, &select, &.{entry});
    var preparer: Preparer = .{ .arena = arena, .definitions = &.{query.tables[0].definition} };
    const expression = try preparer.prepare(&query.columns[0].expression);
    const row = try arena.alloc(Value, preparer.columns.items.len);
    for (row, preparer.columns.items) |*value, column| value.* = testValue(column);
    // The arena frees it.
    const budget = try arena.create(Budget);
    budget.* = .{ .gpa = arena };
    const memory = try arena.create(Memory);
    memory.* = .init(budget);
    return switch (purpose) {
        .value => evaluate(memory, &expression, row),
        .condition => ofTruth(try isTrue(memory, &expression, row)),
    };
}

fn expectValue(expected: Value, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(expected, try evaluateSource(arena.allocator(), source, .value));
}

fn expectTruths(expected: ?bool, sources: []const []const u8) !void {
    for (sources) |source| try expectValue(ofTruth(expected), source);
}

fn expectRefused(expected: (PrepareError || Error), purpose: Purpose, sources: []const []const u8) !void {
    for (sources) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(expected, evaluateSource(arena.allocator(), source, purpose));
    }
}

/// `abs` of the smallest integer, which is refused when it is computed.
const failing = "abs(-9223372036854775808)";

test "evaluate: a side with a type converts the other side" {
    try expectTruths(true, &.{ "i = '1'", "CAST(i AS INT) = '1'", "s = 1", "k = '7'", "r = '1.0'", "i = s", "1 = s", "+s = i", "'1' = CAST(1 AS TEXT)" });
    // A column without a type is not the same as an expression that has none.
    try expectTruths(false, &.{ "i + 0 = '1'", "x = '1'", "x = s", "1 = '1'", "+i = '1'", "s = x + 0.0" });
    try expectTruths(true, &.{ "i IN ('1')", "s IN (1)", "i BETWEEN '0' AND '2'", "CASE i WHEN '1' THEN 1 END" });
    // Only the left side of an `IN` counts.
    try expectTruths(false, &.{ "1 IN (s)", "'1' IN (i, 2)", "x IN ('1')" });
}

test "evaluate: the first COLLATE counts, and then the left column" {
    try expectTruths(true, &.{
        "c = 'ABC'",                               "'ABC' = c",                       "+c = 'ABC'",                                                   "CAST(c AS TEXT) = 'ABC'",
        "c IN ('ABC')",                            "CASE c WHEN 'ABC' THEN 1 END",    "'ABC' BETWEEN c AND c",                                        "('a' COLLATE nocase || '') = 'A'",
        "'a' COLLATE nocase = 'A' COLLATE binary", "upper('a' COLLATE nocase) = 'a'", "s || CASE WHEN 1 THEN 'a' ELSE 'b' COLLATE nocase END = '1A'",
    });
    try expectTruths(false, &.{ "c || '' = 'ABC'", "c = 'ABC' COLLATE BINARY", "s = 'x' OR 'ABC' IN (c)", "'a' IN ('A' COLLATE nocase, 'b')", "c COLLATE binary = 'ABC'" });
    // The rowid has no collation, so that of the right side counts.
    try expectTruths(true, &.{ "CAST(k AS TEXT) = '7 ' COLLATE rtrim", "CAST(rowid AS TEXT) <> c" });
}

test "evaluate: NULL is neither true nor false" {
    try expectTruths(false, &.{ "NULL AND 0", "0 AND NULL", "NULL IN ()", "NULL IS TRUE", "NULL IS 0", "NULL IS FALSE", "NULL BETWEEN 1 AND 2 AND 0", "2 BETWEEN NULL AND 1" });
    try expectTruths(true, &.{ "NULL OR 1", "1 OR NULL", "NULL IS NULL", "NULL IS NOT TRUE", "NULL IS NOT 1", "NULL NOT IN ()", "1 IN (NULL, 1)", "NOT (2 BETWEEN NULL AND 1)" });
    try expectTruths(null, &.{ "NULL AND 1", "NULL OR 0", "NOT NULL", "NULL = NULL", "NULL <> 1", "1 IN (NULL, 2)", "NULL IN (1, 2)", "1 IN (2, 3, NULL)", "2 BETWEEN NULL AND 3", "NULL LIKE 'a'" });
    try expectTruths(null, &.{ "CASE WHEN 0 THEN 1 END", "CASE NULL WHEN NULL THEN 1 END" });
}

test "evaluate: text and blobs are as true as the number at their start" {
    try expectTruths(true, &.{ "'1x' AND 1", "'0.1' OR 0", "x'31' AND 1", "NOT 'abc'", "'inf' AND 1", "'2' IS TRUE", "0.0 IS FALSE", "2 IS (TRUE COLLATE nocase)", "'abc' IS NOT TRUE" });
    try expectTruths(false, &.{ "'abc' AND 1", "'' OR 0", "NOT '1x'", "2 IS (1 = 1)", "'a' IS (0 = 1)" });
    const nan: Value = .{ .real = std.math.nan(f64) };
    try testing.expectEqual(null, truth(nan));
    try testing.expectEqual(null, try compareValues(testing.failing_allocator, .equal, nan, nan, .{}));
    try testing.expectEqual(true, try compareValues(testing.failing_allocator, .is, nan, .null, .{}));
}

test "evaluate: constants, operators, and functions have the values of sqlite3" {
    for ([_]struct { []const u8, Value }{
        .{ "typeof(-'1')", .{ .text = "integer" } },
        .{ "typeof(+'1')", .{ .text = "text" } },
        .{ "-9223372036854775808", .{ .integer = std.math.minInt(i64) } },
        .{ "9223372036854775808", .{ .real = 0x1p63 } },
        .{ "- -9223372036854775808", .{ .real = 0x1p63 } },
        .{ "-0.0", .{ .real = -0.0 } },
        .{ "-(0.0 COLLATE nocase)", .{ .real = 0.0 } },
        .{ "0xffffffffffffffff", .{ .integer = -1 } },
        .{ "true + 1", .{ .integer = 2 } },
        .{ "k || s || c", .{ .text = "71abc" } },
        .{ "~i << 2", .{ .integer = -8 } },
        .{ "CAST(c || 1 AS BLOB)", .{ .blob = "abc1" } },
        .{ "substr(c, 2, 1)", .{ .text = "b" } },
        .{ "abs(DISTINCT -2)", .{ .integer = 2 } },
        .{ "CASE '1' WHEN 1 THEN 'a' WHEN '1' THEN 'b' END", .{ .text = "b" } },
        .{ "CASE WHEN 0 THEN 'a' WHEN '1x' THEN 'b' ELSE 'c' END", .{ .text = "b" } },
        .{ "'a_' LIKE 'A!_' ESCAPE '!'", .{ .integer = 1 } },
        .{ "'a' GLOB 'A'", .{ .integer = 0 } },
    }) |case| try expectValue(case[1], case[0]);
}

test "evaluate: what is not needed is not computed" {
    for ([_]struct { []const u8, i64 }{
        .{ "CASE WHEN 1 THEN 5 ELSE " ++ failing ++ " END", 5 },
        .{ "CASE WHEN 0 THEN " ++ failing ++ " WHEN 1 THEN 5 WHEN " ++ failing ++ " THEN 6 END", 5 },
        .{ "CASE 1 WHEN 1 THEN 5 WHEN " ++ failing ++ " THEN 6 END", 5 },
        .{ "1 IN (1, " ++ failing ++ ")", 1 },
        .{ "1 IN (2, i, " ++ failing ++ ")", 1 },
        .{ failing ++ " IN ()", 0 },
        .{ failing ++ " AND 0", 0 },
        .{ failing ++ " AND false AND x", 0 },
        .{ failing ++ " OR (1 AND true)", 1 },
        .{ failing ++ " OR 'a' NOTNULL", 1 },
        .{ "0x10000000000000000 OR 1", 1 },
        .{ "0x10000000000000000 ISNULL", 0 },
        .{ "CASE WHEN i = 2 AND " ++ failing ++ " THEN 5 ELSE 6 END", 6 },
        .{ "CASE WHEN NULL AND " ++ failing ++ " THEN 5 ELSE 6 END", 6 },
        .{ "CASE WHEN 0.5 OR " ++ failing ++ " THEN 5 ELSE 6 END", 5 },
        .{ "CASE WHEN i BETWEEN 2 AND " ++ failing ++ " THEN 5 ELSE 6 END", 6 },
        .{ "CASE WHEN (i = 2 AND " ++ failing ++ ") IS NOT TRUE THEN 5 ELSE 6 END", 5 },
    }) |case| try expectValue(.{ .integer = case[1] }, case[0]);
    try expectRefused(error.IntegerOverflow, .value, &.{
        failing,
        "i = 2 AND " ++ failing,
        "i = 1 OR " ++ failing,
        "i BETWEEN 2 AND " ++ failing,
        "1 IN (1, 2, " ++ failing ++ ")",
        "1.0 OR " ++ failing,
        "1_0 OR " ++ failing,
        "2147483648 OR " ++ failing,
        "CASE WHEN NOT (NULL AND " ++ failing ++ ") THEN 1 END",
        "CASE NULL WHEN " ++ failing ++ " THEN 1 END",
    });
}

test "evaluate: a condition keeps a row only if it is true, and stops early" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool }{
        .{ "i", true },
        .{ "'1x'", true },
        .{ "'x'", false },
        .{ "NULL", false },
        .{ "NOT NULL", false },
        .{ "NOT (NULL AND i)", false },
        .{ "NOT (NULL OR 0)", false },
        .{ "NOT (NULL IS TRUE)", true },
        .{ "NULL IS NOT FALSE", true },
        .{ "NOT (i NOT BETWEEN NULL AND 0)", false },
        .{ "NOT (i BETWEEN NULL AND 0)", true },
        .{ "i BETWEEN NULL AND 2", false },
        .{ "i = 2 AND " ++ failing, false },
        .{ "i OR " ++ failing, true },
    }) |case| {
        errdefer std.debug.print("source: {s}\n", .{case[0]});
        try testing.expectEqual(ofTruth(case[1]), try evaluateSource(arena.allocator(), case[0], .condition));
    }
    try expectRefused(error.IntegerOverflow, .condition, &.{ "i AND " ++ failing, "(i = 2 AND " ++ failing ++ ") + 1" });
}

test "evaluate: mistakes are found before a row is there" {
    try expectRefused(error.UnknownFunction, .value, &.{ "nope(1)", "1 OR nope(1)", "nope(x) IN ()", "CASE WHEN 1 THEN 2 ELSE nope(1) END", "0x10000000000000000 + nope(1)", "abs(nope(1), 2)" });
    try expectRefused(error.WrongArgumentCount, .value, &.{ "length()", "abs(*)", "'a' GLOB 'a' ESCAPE 'b'", "abs(1, abs())", "nope(abs())" });
    try expectRefused(error.HexTooBig, .value, &.{ "0x10000000000000000", "-0x8000000000000000", "CASE WHEN 1 THEN 2 ELSE 0x10000000000000000 END", "1.0 OR 0x10000000000000000" });
    try expectRefused(error.UnknownCollation, .value, &.{ "e = 1", "1 = e", "e BETWEEN 1 AND 2", "e IN (1)", "CASE e WHEN 1 THEN 2 END", "'a' = 'b' COLLATE nope", "0 = ('a' COLLATE nope || 'b')" });
    // A collation is looked up only if a comparison uses it.
    try expectTruths(true, &.{ "e IS NULL", "e IS NOT TRUE", "'a' COLLATE nocase = 'A' COLLATE nope", "'a' IN ('a' COLLATE nope, 'b')", "1 OR e = 1", "c = c OR (e COLLATE nocase = 1)" });
    try expectRefused(error.MisusedAggregate, .value, &.{ "count(*)", "1 + max(i)", "sum(i) + max(i, 1)", "group_concat(i)", "group_concat(DISTINCT i, s)" });
    try expectRefused(error.Unsupported, .value, &.{ "json_group_array(i)", "'{}' -> 'a'", "'{}' ->> 'a'" });
    try expectRefused(error.InvalidEscape, .value, &.{ "'a' LIKE 'a' ESCAPE 'ab'", "NULL LIKE 'a' ESCAPE ''" });
}

test "evaluate: coalesce and ifnull compute no argument after one that is not NULL" {
    for ([_][]const u8{
        "coalesce(1, " ++ failing ++ ")",
        "coalesce(NULL, i, " ++ failing ++ ", nullif(" ++ failing ++ ", 1))",
        "ifnull(i, " ++ failing ++ ")",
        "ifnull(nullif(2, 2.0), 1)",
    }) |source| try expectValue(.{ .integer = 1 }, source);
    try expectRefused(error.IntegerOverflow, .value, &.{
        "coalesce(NULL, " ++ failing ++ ", 1)",
        "ifnull(NULL, " ++ failing ++ ")",
        "nullif(NULL, " ++ failing ++ ")",
        "max(NULL, " ++ failing ++ ")",
    });
    // Mistakes that need no row are found in every argument.
    try expectRefused(error.UnknownFunction, .value, &.{"coalesce(1, nope(1))"});
    try expectRefused(error.HexTooBig, .value, &.{ "coalesce(1, 0x10000000000000000)", "max(1, 0x10000000000000000, 'a' COLLATE nope)" });
    try expectRefused(error.WrongArgumentCount, .value, &.{ "coalesce(1)", "ifnull(1, 2, 3)", "nullif(1)", "max()", "min(*)" });
}

test "evaluate: the first argument with a collation decides how nullif, min and max compare" {
    for ([_]struct { []const u8, Value }{
        .{ "max('a', 'B' COLLATE nocase)", .{ .text = "B" } },
        .{ "max('a', 'B' COLLATE nocase, 'C' COLLATE binary)", .{ .text = "C" } },
        .{ "min('b', c, 'A' COLLATE binary)", .{ .text = "A" } },
        .{ "max(c, 'B')", .{ .text = "B" } },
        .{ "max('B', +c)", .{ .text = "B" } },
        .{ "max('B', c || '')", .{ .text = "abc" } },
        // A column without a written collation has BINARY, but the rowid has none.
        .{ "max(s, 'a', 'B' COLLATE nocase)", .{ .text = "a" } },
        .{ "max(k, 'a', 'B' COLLATE nocase)", .{ .text = "B" } },
        .{ "nullif('a' COLLATE nocase, 'A')", .null },
        .{ "nullif('ABC', c)", .null },
        .{ "nullif(s, 'a' COLLATE nocase)", .{ .text = "1" } },
        // No affinity is applied.
        .{ "nullif(i, '1')", .{ .integer = 1 } },
        .{ "max(i, '0')", .{ .text = "0" } },
    }) |case| try expectValue(case[1], case[0]);
    try expectRefused(error.UnknownCollation, .value, &.{ "max('a' COLLATE nope, 'b')", "nullif(e, 1)", "min(1, 'a' COLLATE nope, 'b' COLLATE nocase)" });
    // These look up no collation, or only that of an earlier argument.
    try expectValue(.{ .integer = 1 }, "coalesce(1, 'a' COLLATE nope)");
    try expectValue(.{ .text = "1" }, "max(s, 0 COLLATE nope)");
}

test "evaluate: a term of ORDER BY has the collation of its column, unless one is written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const definition = (try @import("create_table.zig").parse(arena, test_table)).?;
    var preparer: Preparer = .{ .arena = arena, .definitions = &.{&definition} };
    const rowid: Resolved = .{ .name = .{ .rowid = 0 } };
    const c: Resolved = .{ .name = .{ .column = .{ .index = 4 } } };
    const e: Resolved = .{ .name = .{ .column = .{ .index = 6 } } };
    const too_big: Resolved = .{ .number = "0x10000000000000000" };
    for ([_]struct { PrepareError!Collation, Resolved }{
        .{ .binary, rowid },
        .{ .nocase, c },
        .{ .nocase, .{ .unary = .{ .operator = .plus, .operand = &c } } },
        .{ .binary, .{ .unary = .{ .operator = .negate, .operand = &c } } },
        .{ .rtrim, .{ .collate = .{ .operand = &c, .collation = "RTRIM" } } },
        .{ .rtrim, .{ .collate = .{ .operand = &e, .collation = "rtrim" } } },
        .{ error.UnknownCollation, e },
        .{ error.UnknownCollation, .{ .collate = .{ .operand = &too_big, .collation = "nope" } } },
        .{ error.UnknownFunction, .{ .call = .{ .name = .{ .text = "nope" }, .arguments = &.{} } } },
    }) |case| for ([_]bool{ true, false }) |is_computed| {
        if (preparer.prepareTerm(&case[1], is_computed)) |term| try testing.expectEqual(case[0], term.collation) else |err| try testing.expectError(err, case[0]);
    };
    try testing.expectError(error.HexTooBig, preparer.prepareTerm(&too_big, true));
    _ = try preparer.prepareTerm(&too_big, false);
}

test "evaluate: each column is read once, at its place in the row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const definition = (try @import("create_table.zig").parse(arena, test_table)).?;
    var preparer: Preparer = .{ .arena = arena, .definitions = &.{&definition} };
    const column: Resolved = .{ .name = .{ .column = .{ .index = 2 } } };
    const rowid: Resolved = .{ .name = .{ .rowid = 0 } };
    const first = try preparer.prepare(&.{ .binary = .{ .operator = .concat, .left = &column, .right = &rowid } });
    const second = try preparer.prepare(&.{ .binary = .{ .operator = .concat, .left = &rowid, .right = &column } });
    try testing.expectEqualDeep(@as([]const Source, &.{ .{ .column = .{ .index = 2 } }, .{ .rowid = 0 } }), preparer.columns.items);
    const row = [_]Value{ .{ .text = "a" }, .{ .integer = 5 } };
    var budget: Budget = .{ .gpa = testing.allocator };
    var memory: Memory = .init(&budget);
    defer memory.deinit();
    try testing.expectEqualDeep(Value{ .text = "a5" }, try evaluate(&memory, &first, &row));
    try testing.expectEqualDeep(Value{ .text = "5a" }, try evaluate(&memory, &second, &row));
}

test "evaluate: calls of aggregate functions are collected, and each of them only once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const definition = (try @import("create_table.zig").parse(arena, test_table)).?;
    const c: Resolved = .{ .name = .{ .column = .{ .index = 4 } } };
    const written: Resolved = .{ .collate = .{ .operand = &c, .collation = "rtrim" } };
    const count: Resolved = .{ .call = .{ .name = .{ .text = "count" }, .has_star = true } };
    const max: Resolved = .{ .call = .{ .name = .{ .text = "max" }, .arguments = &.{c} } };
    const min: Resolved = .{ .call = .{ .name = .{ .text = "MIN" }, .arguments = &.{written} } };
    const same_max: Resolved = .{ .call = .{ .name = .{ .text = "Max" }, .arguments = &.{.{ .name = .{ .alias = &c } }} } };

    var rows: Preparer = .{ .arena = arena, .definitions = &.{&definition} };
    var aggregates: Aggregates = .{ .arguments = &rows };
    var results: Preparer = .{ .arena = arena, .definitions = &.{&definition}, .aggregates = &aggregates };
    _ = try results.prepare(&.{ .binary = .{ .operator = .concat, .left = &max, .right = &c } });
    _ = try results.prepare(&.{ .binary = .{ .operator = .concat, .left = &count, .right = &same_max } });
    // Around a function, only a written collation counts, and not that of the column.
    try testing.expectEqual(.binary, (try results.prepareTerm(&max, true)).collation);
    try testing.expectEqual(.rtrim, (try results.prepareTerm(&min, true)).collation);

    try testing.expectEqualDeep(@as([]const Source, &.{.{ .column = .{ .index = 4 } }}), rows.columns.items);
    try testing.expectEqualDeep(@as([]const Source, &.{ .{ .aggregate = 0 }, .{ .column = .{ .index = 4 } }, .{ .aggregate = 1 }, .{ .aggregate = 2 } }), results.columns.items);
    for ([_]struct { aggregate.Function, Collation }{ .{ .max, .nocase }, .{ .count, .binary }, .{ .min, .rtrim } }, aggregates.calls.items) |expected, call| {
        try testing.expectEqual(expected, .{ call.function, call.collation });
    }
    // An argument is always computed, so a mistake in it counts even if the value does not matter.
    const too_big: Resolved = .{ .call = .{ .name = .{ .text = "sum" }, .arguments = &.{.{ .number = "0x10000000000000000" }} } };
    _ = try results.prepare(&.{ .binary = .{ .operator = .@"or", .left = &.{ .number = "1" }, .right = &too_big } });
    try testing.expectEqual(error.HexTooBig, aggregates.refusal.?);
}

test "evaluate: a variable has the value that is there when it is computed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var variables = [_]Value{ .null, .{ .text = "1" } };
    var preparer: Preparer = .{ .arena = arena, .variables = &variables };
    const first: Resolved = .{ .variable = 1 };
    const second: Resolved = .{ .variable = 2 };
    const joined = try preparer.prepare(&.{ .binary = .{ .operator = .concat, .left = &first, .right = &second } });
    const equal = try preparer.prepare(&.{ .binary = .{ .operator = .equal, .left = &first, .right = &second } });
    const is_null = try preparer.prepareCondition(&.{ .unary = .{ .operator = .is_null, .operand = &first } });
    try testing.expect(is_null.is_constant);
    var budget: Budget = .{ .gpa = testing.allocator };
    var memory: Memory = .init(&budget);
    defer memory.deinit();
    try testing.expectEqualDeep(Value.null, try evaluate(&memory, &joined, &.{}));
    try testing.expect(try isTrue(&memory, &is_null.expression, &.{}));
    variables[0] = .{ .integer = 1 };
    try testing.expectEqualDeep(Value{ .text = "11" }, try evaluate(&memory, &joined, &.{}));
    try testing.expect(!try isTrue(&memory, &is_null.expression, &.{}));
    // It has no type, so nothing is converted.
    try testing.expectEqualDeep(Value{ .integer = 0 }, try evaluate(&memory, &equal, &.{}));
    variables[0] = .{ .text = "1" };
    try testing.expectEqualDeep(Value{ .integer = 1 }, try evaluate(&memory, &equal, &.{}));
}

test "evaluate: the deepest trees do not use up the stack" {
    // `zig build` gives its tests a larger stack than programs usually have, so use a thread with the usual size.
    var result: anyerror!void = {};
    const thread: std.Thread = try .spawn(.{ .stack_size = 8 * 1024 * 1024 }, struct {
        fn run(out: *anyerror!void) void {
            out.* = evaluateDeepTrees();
        }
    }.run, .{&result});
    thread.join();
    try result;
}

fn evaluateDeepTrees() !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var budget: Budget = .{ .gpa = testing.allocator };
    var memory: Memory = .init(&budget);
    defer memory.deinit();
    // An alias can make a tree twice as deep as the parser does.
    const depth = 2 * @import("sql_expression.zig").max_depth;
    const one: Resolved = .{ .number = "1" };
    for ([_]enum { sum, join, @"and", case, in, between, like, call, coalesce, not }{ .sum, .join, .@"and", .case, .in, .between, .like, .call, .coalesce, .not }) |kind| {
        var tree: *const Resolved = &one;
        for (1..depth) |_| {
            const next = try arena.create(Resolved);
            next.* = switch (kind) {
                .sum => .{ .binary = .{ .operator = .add, .left = tree, .right = &one } },
                .join => .{ .binary = .{ .operator = .concat, .left = tree, .right = &.{ .text = "" } } },
                .@"and" => .{ .binary = .{ .operator = .@"and", .left = tree, .right = &.{ .text = "1" } } },
                .case => .{ .case = .{ .operand = null, .branches = try arena.dupe(Resolved.Case.Branch, &.{.{ .when = tree.*, .then = one }}), .otherwise = null } },
                .in => .{ .in = .{ .value = &one, .items = try arena.dupe(Resolved, &.{tree.*}) } },
                .between => .{ .between = .{ .value = &one, .lower = &one, .upper = tree } },
                .like => .{ .match = .{ .operator = .like, .value = &one, .pattern = tree, .escape = null } },
                .call => .{ .call = .{ .name = .{ .text = "abs" }, .arguments = try arena.dupe(Resolved, &.{tree.*}) } },
                .coalesce => .{ .call = .{ .name = .{ .text = "coalesce" }, .arguments = try arena.dupe(Resolved, &.{ .null, tree.* }) } },
                .not => .{ .unary = .{ .operator = .not, .operand = tree } },
            };
            tree = next;
        }
        var preparer: Preparer = .{ .arena = arena };
        const expression = try preparer.prepare(tree);
        const expected: i64 = switch (kind) {
            .sum => depth,
            .not => 0,
            else => 1,
        };
        try testing.expectEqualDeep(if (kind == .join) Value{ .text = "1" } else Value{ .integer = expected }, try evaluate(&memory, &expression, &.{}));
        try testing.expectEqual(expected != 0, try isTrue(&memory, &expression, &.{}));

        // The second call is compared with the first one, down to the end of both trees.
        var aggregates: Aggregates = .{ .arguments = &preparer };
        var results: Preparer = .{ .arena = arena, .aggregates = &aggregates };
        for (0..2) |_| _ = try results.prepare(&.{ .call = .{ .name = .{ .text = "max" }, .arguments = &.{tree.*} } });
        try testing.expectEqual(1, aggregates.calls.items.len);
    }
}

test "evaluate: a tree of || joins its texts in order, with the memory for only one result" {
    try expectValue(.{ .text = "1abc" }, "(i || 'a') || ('b' || 'c')");
    try expectValue(.{ .text = "11.0ab" }, "i || (r || ('a' || x'62'))");
    for ([_][]const u8{ "'a' || NULL || 'b'", "'a' || ('b' || NULL)", "NULL || ('a' || 'b') || 'c'" }) |source| try expectValue(.null, source);
    // The other operands are computed even beside a NULL.
    try expectRefused(error.IntegerOverflow, .value, &.{"NULL || 'a' || " ++ failing});

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text: Expression = .{ .constant = .{ .text = &@as([1000]u8, @splat('x')) } };
    for ([_]bool{ true, false }) |is_left| {
        var tree = &text;
        for (1..1000) |_| {
            const next = try arena.create(Expression);
            next.* = .{ .arithmetic_binary = .{ .operator = .concat, .left = if (is_left) tree else &text, .right = if (is_left) &text else tree } };
            tree = next;
        }
        // One text for each `||` would need 500 MB.
        const buffer = try arena.alloc(u8, 4_000_000);
        var fixed: std.heap.FixedBufferAllocator = .init(buffer);
        var budget: Budget = .{ .gpa = fixed.allocator() };
        var memory: Memory = .init(&budget);
        defer memory.deinit();
        try testing.expectEqual(1_000_000, (try evaluate(&memory, tree, &.{})).text.len);
    }
}

test "evaluate: a joined text that is too long is refused where sqlite3 makes it" {
    // Only the length is looked at, never the bytes.
    const start: [*]const u8 = "";
    var budget: Budget = .{ .gpa = testing.allocator };
    var memory: Memory = .init(&budget);
    defer memory.deinit();
    const long: Expression = .{ .constant = .{ .text = start[0..functions.max_length] } };
    const a: Expression = .{ .constant = .{ .text = "a" } };
    const empty: Expression = .{ .constant = .null };
    const too_long: Expression = .{ .arithmetic_binary = .{ .operator = .concat, .left = &long, .right = &a } };
    const with_null: Expression = .{ .arithmetic_binary = .{ .operator = .concat, .left = &long, .right = &empty } };
    for ([_]*const Expression{ &a, &empty }) |other| {
        try testing.expectError(error.TooBig, evaluate(&memory, &.{ .arithmetic_binary = .{ .operator = .concat, .left = &too_long, .right = other } }, &.{}));
        try testing.expectError(error.TooBig, evaluate(&memory, &.{ .arithmetic_binary = .{ .operator = .concat, .left = other, .right = &too_long } }, &.{}));
        try testing.expectEqualDeep(Value.null, try evaluate(&memory, &.{ .arithmetic_binary = .{ .operator = .concat, .left = other, .right = &with_null } }, &.{}));
    }
}

test "evaluate: a result does not point into the values that it was made from" {
    // In a debug build, bytes that are freed are overwritten.
    for ([_]struct { []const u8, Value }{
        .{ "substr(upper(c), 2)", .{ .text = "BC" } },
        .{ "substr(upper(c), 9)", .{ .text = "" } },
        .{ "trim(c || ' ')", .{ .text = "abc" } },
        .{ "CAST(c || 'd' AS BLOB)", .{ .blob = "abcd" } },
        .{ "CAST(substr(c || 'd', 2) AS TEXT) || 'x'", .{ .text = "bcdx" } },
        .{ "max(lower(c), upper(c), c || 'd')", .{ .text = "abcd" } },
        .{ "nullif(c || 'd', upper(c))", .{ .text = "abcd" } },
        .{ "coalesce(nullif(c || 'd', 'abcd'), trim(upper(c), 'A'))", .{ .text = "BC" } },
        .{ "CASE c || 'd' WHEN upper(c) THEN 1 WHEN 'abcd' THEN trim(upper(c), 'C') END", .{ .text = "AB" } },
        .{ "round(i || '.75', 1)", .{ .real = 1.8 } },
    }) |case| try expectValue(case[1], case[0]);
}

test "evaluate: a list of constants is computed before the value that is looked for" {
    try expectRefused(error.InvalidEscape, .value, &.{"(i || " ++ failing ++ ") IN (1, 2, 'a' LIKE 'a' ESCAPE 'ab')"});
    try expectRefused(error.IntegerOverflow, .value, &.{ "(i || " ++ failing ++ ") IN (1, 2, 3)", "(i || " ++ failing ++ ") IN (1, i, 'a' LIKE 'a' ESCAPE 'ab')", "1 IN (1, 2, 3, " ++ failing ++ ")" });
}

test "evaluate: the values that are computed for one row have a limit together, and what is freed does not count" {
    var budget: Budget = .{ .gpa = testing.allocator };
    var memory: Memory = .init(&budget);
    defer memory.deinit();
    const ten: Expression = .{ .constant = .{ .text = "0123456789" } };
    const lowered: Expression = .{ .call = .{ .function = try functions.find("lower", 1), .arguments = (&ten)[0..1], .collation = .binary } };
    const twice: Expression = .{ .call = .{ .function = try functions.find("lower", 1), .arguments = (&lowered)[0..1], .collation = .binary } };
    // As if there were already other values.
    const others = max_held - 30;
    memory.held = others;
    budget.total = others;
    // The value in between counts only until the result is there.
    for ([_]usize{ 10, 20 }) |held| {
        _ = try evaluate(&memory, &twice, &.{});
        try testing.expectEqual(others + held, budget.total);
    }
    try testing.expectError(error.TooBig, evaluate(&memory, &twice, &.{}));
    try testing.expectEqual(others + 20, budget.total);
    _ = try evaluate(&memory, &lowered, &.{});
    try testing.expectError(error.TooBig, evaluate(&memory, &lowered, &.{}));
    try testing.expectError(error.TooBig, isTrue(&memory, &lowered, &.{}));
    memory.reset(.retain_capacity);
    try testing.expectEqual(0, budget.total);
    try testing.expect(try isTrue(&memory, &lowered, &.{}));
    try testing.expectEqual(0, budget.total);
    // This is not about the limit.
    var empty: Budget = .{ .gpa = testing.failing_allocator };
    var none: Memory = .init(&empty);
    defer none.deinit();
    try testing.expectError(error.OutOfMemory, evaluate(&none, &lowered, &.{}));
}

test "evaluate: what is kept from one row to the next has the same limit as the values of the row" {
    // Nothing here grows in steps, because these depend on the CPU.
    const held = 60;
    var budget: Budget = .{ .gpa = testing.allocator, .max = held + 49 };
    const kept = budget.allocator();
    const copy = try kept.alloc(u8, held);
    try testing.expectEqual(held, budget.total);
    var memory: Memory = .init(&budget);
    defer memory.deinit();
    const text: Expression = .{ .constant = .{ .text = &@as([50]u8, @splat('y')) } };
    const upper: Expression = .{ .call = .{ .function = try functions.find("upper", 1), .arguments = (&text)[0..1], .collation = .binary } };
    try testing.expectError(error.TooBig, evaluate(&memory, &upper, &.{}));
    budget.allow(50);
    _ = try evaluate(&memory, &upper, &.{});
    try testing.expectEqual(held + 50, budget.total);
    try testing.expectError(error.OutOfMemory, kept.alloc(u8, budget.max - budget.total + 1));
    try testing.expectEqual(error.TooBig, budget.explain(error.OutOfMemory));
    // Only the last failure counts.
    try testing.expectEqual(error.OutOfMemory, budget.explain(error.OutOfMemory));
    memory.reset(.free_all);
    kept.free(copy);
    try testing.expectEqual(0, budget.total);
}

test "evaluate: running out of memory is reported" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try evaluateSource(arena.allocator(), "CASE c WHEN i || 'a' THEN 1 ELSE abs(s = 1) IN (r, 2 BETWEEN 1 AND 3) END", .value);
        }
    }.run, .{});
}

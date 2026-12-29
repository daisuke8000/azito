//! Tests that every declaration in `src` that can be used from outside has a `///` description.
//!
//! This looks at every `pub` in `src`, without working out which files are exposed. It skips only the inside of top-level declarations that are not `pub`.
//! Enum values and struct fields cannot be marked `pub`, so they are not checked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Io = std.Io;
const testing = std.testing;

/// `zig build` runs the tests in the root of the repository.
const source_path = "src";
const source_limit = 4 * 1024 * 1024;

/// Writes each undocumented `pub` to `log`, one per line, and returns how many there are.
fn reportUndocumented(gpa: Allocator, name: []const u8, source: [:0]const u8, log: *Io.Writer) !usize {
    var tree: Ast = try .parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return error.InvalidSource;
    var count: usize = 0;
    for (tree.rootDecls()) |member| {
        const first = tree.firstToken(member);
        // The type of a field can contain declarations too, so do not skip members that cannot be marked `pub`.
        switch (tree.nodeTag(member)) {
            .container_field, .container_field_init, .container_field_align => {},
            else => if (tree.tokenTag(first) != .keyword_pub) continue,
        }
        for (first..tree.lastToken(member) + 1) |i| {
            const token: Ast.TokenIndex = @intCast(i);
            if (tree.tokenTag(token) != .keyword_pub or isDocumented(tree, token)) continue;
            const line = tree.tokenLocation(0, token);
            try log.print("{s}:{d}: no doc comment: {s}\n", .{ name, line.line + 1, std.mem.trim(u8, source[line.line_start..line.line_end], " ") });
            count += 1;
        }
    }
    return count;
}

/// Whether a `///` with some text comes right before `token`.
fn isDocumented(tree: Ast, token: Ast.TokenIndex) bool {
    var i = token;
    while (i > 0 and tree.tokenTag(i - 1) == .doc_comment) : (i -= 1) {
        if (std.mem.trim(u8, tree.tokenSlice(i - 1)["///".len..], " \t\r").len > 0) return true;
    }
    return false;
}

test "doc comments: every public declaration in src has one" {
    const gpa = testing.allocator;
    var log: Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var dir = try Io.Dir.cwd().openDir(testing.io, source_path, .{ .iterate = true });
    defer dir.close(testing.io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var file_count: usize = 0;
    var missing: usize = 0;
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        errdefer std.debug.print("cannot check {s}/{s}\n", .{ source_path, entry.path });
        const source = try dir.readFileAllocOptions(testing.io, entry.path, gpa, .limited(source_limit), .of(u8), 0);
        defer gpa.free(source);
        file_count += 1;
        missing += try reportUndocumented(gpa, entry.path, source, &log.writer);
    }
    // Do not pass by looking in the wrong place and checking nothing.
    try testing.expect(file_count > 10);
    if (missing == 0) return;
    std.debug.print("{s}", .{log.written()});
    return error.MissingDocComment;
}

test "doc comments: a public declaration without one is reported by line" {
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    const count = try reportUndocumented(testing.allocator, "sample.zig",
        \\//! The module.
        \\pub const a = 1;
        \\/// Documented.
        \\pub const B = struct {
        \\    field: u8,
        \\    pub fn c() void {}
        \\    /// Documented.
        \\    pub fn d() void {}
        \\    ///
        \\    pub inline fn e() void {}
        \\};
        \\const Private = struct {
        \\    pub fn f() void {}
        \\};
        \\// Not a doc comment.
        \\pub var g: u8 = 0;
        \\/// Documented.
        \\pub fn H() type {
        \\    return struct {
        \\        pub const i = 1;
        \\    };
        \\}
        \\test "t" {}
        \\field: struct { pub const j = 1; },
        \\
    , &log.writer);
    try testing.expectEqualStrings(
        \\sample.zig:2: no doc comment: pub const a = 1;
        \\sample.zig:6: no doc comment: pub fn c() void {}
        \\sample.zig:10: no doc comment: pub inline fn e() void {}
        \\sample.zig:16: no doc comment: pub var g: u8 = 0;
        \\sample.zig:20: no doc comment: pub const i = 1;
        \\sample.zig:24: no doc comment: field: struct { pub const j = 1; },
        \\
    , log.written());
    try testing.expectEqual(6, count);
}

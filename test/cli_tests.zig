//! Tests that run the built `azito` command as a child process, and check its output and exit code.
//!
//! `test/cli/NAME.txt` holds the correct text for `test/fixtures/NAME.db`. A `$ azito ...` line is a command to run, and its output follows up to the next `$` line.
//! `test/cli/query.txt` has the same form for `azito query` on several fixtures. There, the SQL is the rest of the line, in double quotes.
//! Every command succeeds and prints nothing to stderr.
//!
//! The correct values are not a copy of what azito printed. They were made from the answers of `SELECT` in the real sqlite3. Do the same when you add or fix one.
//! Text was read with `hex(CAST(column AS BLOB))`, so that a NUL does not cut it short, and then written in the form that `azito --help` describes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const options = @import("options");
const child = @import("oracle/child.zig");
const fixtures_tests = @import("oracle/fixtures_tests.zig");
const workspace = @import("oracle/workspace.zig");
const Workspace = workspace.Workspace;

const Term = std.process.Child.Term;

/// Runs the command inside `cwd`. `args` does not include the name of the command.
fn runAzito(arena: Allocator, cwd: Io.Dir, args: []const []const u8) !child.Result {
    const path = try Io.Dir.cwd().realPathFileAlloc(testing.io, options.azito, arena);
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{path}, args });
    return child.run(arena, testing.io, .{ .argv = argv, .cwd = cwd });
}

/// Returns the output of a command that succeeds.
fn output(arena: Allocator, cwd: Io.Dir, args: []const []const u8) ![]const u8 {
    const result = try runAzito(arena, cwd, args);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqual(Term{ .exited = 0 }, result.term);
    return result.stdout;
}

/// Checks that the command gives no answer, and ends after writing the reason to stderr.
fn expectFailure(arena: Allocator, cwd: Io.Dir, args: []const []const u8, message: []const u8) !void {
    const result = try runAzito(arena, cwd, args);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings(message, result.stderr);
    try testing.expectEqual(Term{ .exited = 2 }, result.term);
}

test "cli: the commands print the recorded output for every fixture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        errdefer std.debug.print("test/cli/{s}.txt\n", .{fixture.name});
        const path = try std.fmt.allocPrint(arena, "test/cli/{s}.txt", .{fixture.name});
        const expected = try Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1024 * 1024));
        var actual: Io.Writer.Allocating = .init(arena);
        var lines = std.mem.splitScalar(u8, expected, '\n');
        while (lines.next()) |line| {
            const command = std.mem.cutPrefix(u8, line, "$ azito ") orelse continue;
            var args: std.ArrayList([]const u8) = .empty;
            var words = std.mem.splitScalar(u8, command, ' ');
            while (words.next()) |word| try args.append(arena, word);
            try actual.writer.print("{s}\n{s}", .{ line, try output(arena, dir, args.items) });
        }
        try testing.expectEqualStrings(expected, actual.written());
        // Every fixture at least tries the table list and the check.
        for ([_][]const u8{ "tables", "check" }) |name| {
            const line = try std.fmt.allocPrint(arena, "$ azito {s} {s}.db\n", .{ name, fixture.name });
            try testing.expect(std.mem.find(u8, expected, line) != null);
        }
    }
}

test "cli: dump --canonical agrees with the dump made by sqlite3 for every table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    var count: usize = 0;
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        const file_name = try std.mem.concat(arena, u8, &.{ fixture.name, ".db" });
        var expected: std.ArrayList(u8) = .empty;
        var table: ?[]const u8 = null;
        var lines = std.mem.tokenizeScalar(u8, try fixture.read(arena, "dump"), '\n');
        while (true) {
            const line = lines.next();
            const next_table = if (line) |text| std.mem.cutPrefix(u8, text, "table ") else null;
            if (line != null and next_table == null) {
                try appendCanonical(arena, &expected, line.?, fixture.name);
                continue;
            }
            if (table) |name| {
                errdefer std.debug.print("{s} {s}\n", .{ file_name, name });
                try testing.expectEqualStrings(expected.items, try output(arena, dir, &.{ "dump", "--canonical", file_name, name }));
                count += 1;
            }
            const quoted = next_table orelse break;
            const name = try std.json.parseFromSliceLeaky([]const u8, arena, quoted, .{});
            table = if (std.mem.eql(u8, name, "sqlite_schema")) null else name;
            expected.clearRetainingCapacity();
        }
    }
    try testing.expect(count > 0);
}

/// Turns one line in the form of `oracle/dump.zig` into the form of `--canonical`, without the rowid.
fn appendCanonical(arena: Allocator, out: *std.ArrayList(u8), line: []const u8, fixture_name: []const u8) !void {
    var values = std.mem.splitScalar(u8, line, '|');
    _ = values.next(); // rowid
    var separator: []const u8 = "";
    while (values.next()) |value| {
        try out.appendSlice(arena, separator);
        separator = "\t";
        const hex = std.mem.cutPrefix(u8, value, "text:") orelse {
            try out.appendSlice(arena, value);
            continue;
        };
        var bytes = try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
        const endian: ?std.builtin.Endian = if (std.mem.endsWith(u8, fixture_name, "16le")) .little else if (std.mem.endsWith(u8, fixture_name, "16be")) .big else null;
        if (endian) |order| {
            const units = try arena.alloc(u16, bytes.len / 2);
            for (units, 0..) |*unit, i| unit.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, bytes[i * 2 ..][0..2], order));
            bytes = try std.unicode.utf16LeToUtf8Alloc(arena, units);
        }
        // NUL is the only character in the text of the fixtures that needs escaping.
        for (bytes) |byte| try testing.expect(byte == 0 or (!std.ascii.isControl(byte) and byte != '\\'));
        try out.print(arena, "text:{s}", .{try std.mem.replaceOwned(u8, arena, bytes, "\x00", "\\x00")});
    }
    try out.append(arena, '\n');
}

/// Writes `bytes` to a file and checks it. The output must be `expected` and the exit code 1.
fn expectProblems(arena: Allocator, space: Workspace, bytes: []const u8, expected: []const u8) !void {
    try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = bytes });
    const result = try runAzito(arena, space.dir, &.{ "check", "broken.db" });
    try testing.expectEqualStrings(expected, result.stdout);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqual(Term{ .exited = 1 }, result.term);
}

test "cli: check of a broken file prints one problem per line and exits with 1" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const sound = try Io.Dir.cwd().readFileAlloc(space.io, "test/fixtures/reserved-0.db", arena, .limited(1024 * 1024));

            const bytes = try arena.dupe(u8, sound);
            bytes[39] = 1; // The last byte of the freelist count in the header. It was 0.
            const wrong_count = "page 1: freelist_count: the header's count of free pages is wrong\n";
            try expectProblems(arena, space, bytes, wrong_count);

            const page_size = 4096;
            bytes[3 * page_size] = 0; // The page type of the root of table `empty`.
            const unreadable = "page 4: tree_page: part of this tree page cannot be read, or the page must not be where it is in its tree\n";
            try expectProblems(arena, space, bytes, wrong_count ++ unreadable);
            try expectFailure(
                arena,
                space.dir,
                &.{ "dump", "broken.db", "empty" },
                "azito: broken.db: the database is damaged; azito check may show where\n",
            );

            bytes[0] = 0;
            const no_header = "page 1: header: the file header cannot be read, so nothing else was checked\n";
            try expectProblems(arena, space, bytes, no_header);
            try expectProblems(arena, space, sound[0..50], no_header);

            // The last page is cut short.
            try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = sound[0 .. sound.len - 1] });
            const cut = try runAzito(arena, space.dir, &.{ "check", "broken.db" });
            try testing.expect(std.mem.find(u8, cut.stdout, "page 10: truncated: ") != null);
            try testing.expectEqual(Term{ .exited = 1 }, cut.term);
        }
    }.run, .{});
}

test "cli: a broken row value stops dump, and is outside of what check looks at" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const bytes = try Io.Dir.cwd().readFileAlloc(space.io, "test/fixtures/reserved-0.db", arena, .limited(1024 * 1024));
            // The first row of table `people`: the header length, the type of the text, the type of a 1-byte integer, and the values.
            const row = std.mem.find(u8, bytes, "\x03\x13\x01bob\x1e") orelse return error.RowNotFound;
            bytes[row + 1] = 10; // A type number that is never used.
            try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = bytes });
            try expectFailure(
                arena,
                space.dir,
                &.{ "dump", "broken.db", "people" },
                "azito: broken.db: the database is damaged; azito check may show where\n",
            );
            try testing.expectEqualStrings("", try output(arena, space.dir, &.{ "check", "broken.db" }));
        }
    }.run, .{});
}

test "cli: a file whose changes are left in a neighbor is refused, and harmless leftovers are not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/interrupted", .{});
    defer dir.close(testing.io);
    const hot = "azito: hot-journal.db: an unfinished write is left in the -journal file; open the database with sqlite3 and read from it to undo the write, for example with PRAGMA schema_version\n";
    const wal = "azito: wal-frames.db: changes are left in the -wal file; run PRAGMA wal_checkpoint(TRUNCATE) with sqlite3 first\n";
    const garbage = "azito: garbage-journal.db: an unfinished write is left in the -journal file; open the database with sqlite3 and read from it to undo the write, for example with PRAGMA schema_version\n";
    for ([_]struct { []const u8, []const u8 }{ .{ "hot-journal.db", hot }, .{ "garbage-journal.db", garbage }, .{ "wal-frames.db", wal } }) |case| {
        try expectFailure(arena, dir, &.{ "tables", case[0] }, case[1]);
        try expectFailure(arena, dir, &.{ "dump", case[0], "t" }, case[1]);
        try expectFailure(arena, dir, &.{ "check", case[0] }, case[1]);
    }
    for ([_][]const u8{
        "persist-journal.db", "truncate-journal.db", "zero-head-journal.db", "wal-empty.db",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expectEqualStrings("t\n", try output(arena, dir, &.{ "tables", name }));
        try testing.expectEqualStrings("", try output(arena, dir, &.{ "check", name }));
    }
}

test "cli: a neighbor that cannot be read is named" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const bytes = try Io.Dir.cwd().readFileAlloc(space.io, "test/fixtures/reserved-0.db", arena, .limited(1024 * 1024));
            for ([_][]const u8{ "-journal", "-wal" }) |suffix| {
                const name = try std.mem.concat(arena, u8, &.{ suffix[1..], ".db" });
                try space.dir.writeFile(space.io, .{ .sub_path = name, .data = bytes });
                // Unlike a file without permissions, a folder cannot be read even by root.
                try space.dir.createDir(space.io, try std.mem.concat(arena, u8, &.{ name, suffix }), .default_dir);
                const message = try std.fmt.allocPrint(arena, "azito: {s}: cannot open or read its {s} file: input/output error\n", .{ name, suffix });
                try expectFailure(arena, space.dir, &.{ "tables", name }, message);
                try expectFailure(arena, space.dir, &.{ "check", name }, message);
            }
            // When the main file cannot be read, the message does not name the neighbor.
            try space.dir.createDir(space.io, "folder.db", .default_dir);
            try expectFailure(arena, space.dir, &.{ "tables", "folder.db" }, "azito: folder.db: is a directory\n");
        }
    }.run, .{});
}

test "cli: a folder given as the file is told to be a directory" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            try space.dir.createDir(space.io, "folder", .default_dir);
            try space.dir.symLink(space.io, "folder", "link", .{});
            for ([_][]const u8{ "folder", "folder/", "link", "." }) |path| {
                errdefer std.debug.print("{s}\n", .{path});
                const message = try std.fmt.allocPrint(arena, "azito: {s}: is a directory\n", .{path});
                try expectFailure(arena, space.dir, &.{ "tables", path }, message);
                try expectFailure(arena, space.dir, &.{ "check", path }, message);
                try expectFailure(arena, space.dir, &.{ "dump", path, "t" }, message);
            }
        }
    }.run, .{});
}

test "cli: what cannot be done is told on stderr and exits with 2" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    try expectFailure(arena, dir, &.{ "tables", "none.db" }, "azito: none.db: no such file\n");
    try expectFailure(arena, dir, &.{ "check", "none.db" }, "azito: none.db: no such file\n");
    try expectFailure(arena, dir, &.{ "tables", "SHA256SUMS" }, "azito: SHA256SUMS: not an SQLite database\n");
    try expectFailure(arena, dir, &.{ "dump", "reserved-0.db", "people_name" }, "azito: reserved-0.db: no such table\n");
    try testing.expectError(error.FileNotFound, dir.access(testing.io, "none.db", .{}));

    const wrong = try runAzito(arena, dir, &.{"dump"});
    try testing.expectEqualStrings("", wrong.stdout);
    try testing.expect(std.mem.startsWith(u8, wrong.stderr, "usage: azito "));
    try testing.expectEqual(Term{ .exited = 2 }, wrong.term);
}

test "cli: --help tells the form of every command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    const text = try output(arena_state.allocator(), dir, &.{"--help"});
    for ([_][]const u8{ "azito tables <file>", "azito dump [--canonical] <file> <table>", "azito check <file>", "It does not look at the values in rows", "exit status" }) |part| {
        try testing.expect(std.mem.find(u8, text, part) != null);
    }
}

const unsupported = "azito cannot answer this statement yet; azito --help tells what is not supported";

test "cli: query prints the recorded answers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    const expected = try Io.Dir.cwd().readFileAlloc(testing.io, "test/cli/query.txt", arena, .limited(1024 * 1024));
    var actual: Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |line| {
        const operands = std.mem.cutPrefix(u8, line, "$ azito query ") orelse continue;
        errdefer std.debug.print("{s}\n", .{line});
        const path, const quoted = std.mem.cutScalar(u8, operands, ' ') orelse return error.InvalidLine;
        const sql = std.mem.cutSuffix(u8, std.mem.cutPrefix(u8, quoted, "\"") orelse return error.InvalidLine, "\"") orelse return error.InvalidLine;
        try actual.writer.print("{s}\n{s}", .{ line, try output(arena, dir, &.{ "query", path, sql }) });
    }
    try testing.expect(actual.written().len > 0);
    try testing.expectEqualStrings(expected, actual.written());
}

/// Splits the arguments of a command as sh does. Only words and double quotes without anything special in them are known here.
fn splitArguments(arena: Allocator, line: []const u8) ![]const []const u8 {
    // sh would change these, also inside of double quotes.
    if (std.mem.findAny(u8, line, "\\$`'") != null) return error.UnknownQuoting;
    var args: std.ArrayList([]const u8) = .empty;
    var rest = line;
    while (rest.len > 0) {
        if (rest[0] == '"') {
            const arg, const after = std.mem.cutScalar(u8, rest[1..], '"') orelse return error.UnknownQuoting;
            if (after.len > 0 and after[0] != ' ') return error.UnknownQuoting;
            try args.append(arena, arg);
            rest = std.mem.trimStart(u8, after, " ");
        } else {
            const arg, const after = std.mem.cutScalar(u8, rest, ' ') orelse .{ rest, "" };
            // sh gives these a meaning when they are not in quotes.
            if (std.mem.findAny(u8, arg, "\"*?[]{}()<>|&;#~!") != null) return error.UnknownQuoting;
            try args.append(arena, arg);
            rest = std.mem.trimStart(u8, after, " ");
        }
    }
    return args.items;
}

test "cli: the commands in README.md print what it shows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The paths in README.md start at the root of the repository.
    var dir = try Io.Dir.cwd().openDir(testing.io, ".", .{});
    defer dir.close(testing.io);
    const readme = try Io.Dir.cwd().readFileAlloc(testing.io, "README.md", arena, .limited(1024 * 1024));
    var query_count: usize = 0;
    var blocks = std.mem.splitSequence(u8, readme, "\n```console\n");
    _ = blocks.next(); // What comes before the first block.
    while (blocks.next()) |rest| {
        const block, _ = std.mem.cut(u8, rest, "\n```\n") orelse return error.UnclosedBlock;
        const expected = try std.mem.concat(arena, u8, &.{ block, "\n" });
        var actual: Io.Writer.Allocating = .init(arena);
        var lines = std.mem.splitScalar(u8, block, '\n');
        while (lines.next()) |line| {
            const command = std.mem.cutPrefix(u8, line, "$ ") orelse continue;
            errdefer std.debug.print("{s}\n", .{line});
            try actual.writer.print("{s}\n", .{line});
            // These print nothing. The first made the command that runs here, and the second needs the network.
            if (std.mem.eql(u8, command, "zig build") or std.mem.startsWith(u8, command, "zig fetch --save ")) continue;
            const args = try splitArguments(arena, std.mem.cutPrefix(u8, command, "./zig-out/bin/azito ") orelse return error.UnknownCommand);
            if (std.mem.eql(u8, args[0], "query")) query_count += 1;
            try actual.writer.writeAll(try output(arena, dir, args));
        }
        try testing.expectEqualStrings(expected, actual.written());
    }
    try testing.expect(query_count > 0);
}

test "cli: query prints the rows of every table as dump does, and refuses files in UTF-16" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    var counts: [2]usize = @splat(0);
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        const file_name = try std.mem.concat(arena, u8, &.{ fixture.name, ".db" });
        const is_utf16 = std.mem.startsWith(u8, fixture.name, "utf-16");
        var names = std.mem.tokenizeScalar(u8, try output(arena, dir, &.{ "tables", file_name }), '\n');
        while (names.next()) |name| {
            errdefer std.debug.print("{s} {s}\n", .{ file_name, name });
            // No name in the fixtures has a quote or an escape in it.
            try testing.expect(std.mem.findAny(u8, name, "\"\\") == null);
            const args = [_][]const u8{ "query", file_name, try std.fmt.allocPrint(arena, "SELECT * FROM \"{s}\"", .{name}) };
            if (is_utf16) {
                try expectFailure(arena, dir, &args, try std.fmt.allocPrint(arena, "azito: {s}: {s}\n", .{ file_name, unsupported }));
            } else {
                try testing.expectEqualStrings(try output(arena, dir, &.{ "dump", file_name, name }), try output(arena, dir, &args));
            }
            counts[@intFromBool(is_utf16)] += 1;
        }
    }
    for (counts) |count| try testing.expect(count > 0);
}

test "cli: query tells mistakes, unknown names, and what is not supported apart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    const unreadable = "the SQL has a quote that is not closed, or a character or number that cannot be read";
    const count = "the SQL must be exactly one statement";
    const more = " UNION SELECT 1";
    for ([_]struct { []const u8, []const u8 }{
        .{ "SELECT", "syntax error in the SQL" },
        .{ "SELECT name FROM people WHERE", "syntax error in the SQL" },
        .{ "SELEC name FROM people", "syntax error in the SQL" },
        .{ "SELECT 'a", unreadable },
        .{ "SELECT 1_", unreadable },
        .{ "SELECT " ++ @as([2000]u8, @splat('~')) ++ "1", "the expressions in the SQL are nested too deeply" },
        .{ "", count },
        .{ " ; -- nothing", count },
        .{ "SELECT 1; SELECT 2", count },
        .{ "SELECT 1 FROM nope", "no such table" },
        .{ "SELECT nope FROM people", "no such column" },
        .{ "SELECT nope(age) FROM people", "no such function" },
        .{ "SELECT 1 FROM people INDEXED BY nope", "no such index" },
        .{ "SELECT name = 'a' COLLATE nope FROM people", "no such collation" },
        .{ "SELECT *", "SELECT * needs a table after FROM" },
        .{ "SELECT count(*) AS n FROM people WHERE n", "an aggregate function is used where there can be none" },
        .{ "SELECT abs()", "a function has the wrong number of arguments" },
        .{ "SELECT 0x10000000000000000", "a hexadecimal number in the SQL does not fit in 64 bits" },
        .{ "SELECT 'a' LIKE 'b' ESCAPE 'cc'", "the text after ESCAPE must be a single character" },
        .{ "SELECT name FROM people ORDER BY 2", "a number in ORDER BY or GROUP BY is not that of a column of the answer" },
        .{ "SELECT name FROM people WHERE count(*) > 1", "an aggregate function is used where there can be none" },
        .{ "SELECT max() FROM people", "a function has the wrong number of arguments" },
        .{ "SELECT name FROM people GROUP BY 2", "a number in ORDER BY or GROUP BY is not that of a column of the answer" },
        .{ "SELECT name FROM people GROUP BY count(*)", "an aggregate function is used where there can be none" },
        .{ "SELECT name FROM people HAVING age > 2", "HAVING needs a GROUP BY, or an aggregate function in the answer" },
        .{ "SELECT name FROM people UNION SELECT name, age FROM people", "the SELECTs that are combined do not all have the same number of columns" },
        .{ "SELECT name FROM people UNION SELECT age FROM people ORDER BY age + 1", "a term of the ORDER BY is not a column of any of the SELECTs that are combined" },
        .{ "SELECT 1" ++ @as(*const [500 * more.len]u8, @ptrCast(&@as([500][more.len]u8, @splat(more.*)))), "the SQL combines more than 500 SELECTs" },
        .{ "SELECT name FROM people UNION VALUES (1)", unsupported },
        .{ "SELECT 1 FROM (VALUES (1))", unsupported },
        .{ "SELECT (SELECT 1) FROM people", unsupported },
        .{ "SELECT name FROM people WHERE age IN (SELECT 25)", unsupported },
        .{ "SELECT nope FROM (SELECT name FROM people)", "no such column" },
        .{ "SELECT rowid FROM (SELECT * FROM people)", "no such column" },
        .{ "SELECT * FROM (SELECT name FROM people", "syntax error in the SQL" },
        .{ "SELECT json_group_array(name) FROM people GROUP BY age", unsupported },
        .{ "SELECT json_group_array(name) FROM people", unsupported },
        .{ "SELECT iif(age, 1, 0) FROM people", unsupported },
        .{ "SELECT 1 FROM people JOIN (people a JOIN empty) ON 1", unsupported },
        .{ "SELECT 1 FROM sqlite_schema", unsupported },
        .{ "DELETE FROM people", unsupported },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[0]});
        try expectFailure(arena, dir, &.{ "query", "reserved-0.db", case[0] }, try std.fmt.allocPrint(arena, "azito: reserved-0.db: {s}\n", .{case[1]}));
    }
    try expectFailure(arena, dir, &.{ "query", "none.db", "SELECT 1" }, "azito: none.db: no such file\n");
}

test "cli: query takes a variable as NULL, and refuses forms and numbers that a variable cannot have" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    try testing.expectEqualStrings("\\N\t1\n", try output(arena, dir, &.{ "query", "reserved-0.db", "SELECT ?1, :name IS NULL" }));
    const range = "the variables in the SQL can only have the numbers from 1 to 32766";
    for ([_][2][]const u8{ .{ "SELECT ?0", range }, .{ "SELECT ?32767", range }, .{ "SELECT ?32766, :a", range }, .{ "SELECT @a", unsupported }, .{ "SELECT $a", unsupported } }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[0]});
        try expectFailure(arena, dir, &.{ "query", "reserved-0.db", case[0] }, try std.fmt.allocPrint(arena, "azito: reserved-0.db: {s}\n", .{case[1]}));
    }
}

test "cli: query refuses a LIMIT or OFFSET that is not an integer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    for ([_][]const u8{ "SELECT name FROM people LIMIT 1.5", "SELECT name FROM people LIMIT 1 OFFSET 'x'" }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try expectFailure(arena, dir, &.{ "query", "reserved-0.db", sql }, "azito: reserved-0.db: the value of LIMIT or OFFSET is not an integer\n");
    }
}

test "cli: query prints the rows before a value that cannot be computed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    // The third row has the smallest integer.
    const sql = "SELECT id, abs(v) FROM \"values\" WHERE id BETWEEN 12 AND 15";
    const result = try runAzito(arena_state.allocator(), dir, &.{ "query", "reserved-0.db", sql });
    try testing.expectEqualStrings("12\t140737488355328\n13\t9223372036854775807\n", result.stdout);
    try testing.expectEqualStrings("azito: reserved-0.db: the result of a function does not fit in a 64-bit integer\n", result.stderr);
    try testing.expectEqual(Term{ .exited = 2 }, result.term);
}

test "cli: a row without a value for an expression default stops query only if the value is needed" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const bytes = try Io.Dir.cwd().readFileAlloc(space.io, "test/fixtures/reserved-0.db", arena, .limited(1024 * 1024));
            const old = "people(name TEXT COLLATE NOCASE, age INT)";
            const new = "people(name,age, t DEFAULT CURRENT_TIME )";
            comptime std.debug.assert(old.len == new.len);
            const start = std.mem.find(u8, bytes, old) orelse return error.TableNotFound;
            bytes[start..][0..new.len].* = new.*;
            try space.dir.writeFile(space.io, .{ .sub_path = "old.db", .data = bytes });
            try expectFailure(arena, space.dir, &.{ "query", "old.db", "SELECT t FROM people" }, "azito: old.db: " ++ unsupported ++ "\n");
            // The index on `name` is still sorted without regard to case, which is not the order of the column any more.
            try testing.expectEqualStrings("30\tbob\n", try output(arena, space.dir, &.{ "query", "old.db", "SELECT age, name FROM people NOT INDEXED WHERE name = 'bob'" }));
        }
    }.run, .{});
}

test "cli: --help and the usage tell the form of query" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(testing.io, "test/fixtures", .{});
    defer dir.close(testing.io);
    const form = "azito query <file> \"<SQL>\"";
    try testing.expect(std.mem.find(u8, try output(arena, dir, &.{"--help"}), form) != null);
    const wrong = try runAzito(arena, dir, &.{ "query", "a.db" });
    try testing.expectEqualStrings("", wrong.stdout);
    try testing.expect(std.mem.startsWith(u8, wrong.stderr, "usage: azito "));
    try testing.expect(std.mem.find(u8, wrong.stderr, form) != null);
    try testing.expectEqual(Term{ .exited = 2 }, wrong.term);
}

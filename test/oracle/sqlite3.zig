//! How to find the real sqlite3 for the oracle tests, and the list of features that they need.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const child = @import("child.zig");
const testing = std.testing;
const workspaces = @import("workspace.zig");
const Workspace = workspaces.Workspace;

pub const Sqlite3 = struct {
    /// Where it was chosen: the name of an environment variable, or `PATH`.
    source: []const u8,
    /// An absolute path. The child runs inside a temporary folder, so a relative one would not be found.
    path: []const u8,

    /// Opens `database` in the temporary folder, passing `commands` in order. They can be SQL and dot-commands.
    pub fn run(self: Sqlite3, workspace: Workspace, database: []const u8, commands: []const []const u8, options: RunOptions) !child.Result {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(workspace.gpa);
        try argv.appendSlice(workspace.gpa, &.{
            self.path,
            // Do not read the ~/.sqliterc of the user.
            "-init",
            "/dev/null",
            "-batch",
            "-bail",
            "-list",
            "-noheader",
            database,
        });
        try argv.appendSlice(workspace.gpa, commands);
        return child.run(workspace.gpa, workspace.io, .{
            .argv = argv.items,
            .cwd = workspace.dir,
            .stdin = options.stdin,
            .timeout = options.timeout,
        });
    }

    pub const RunOptions = struct {
        /// A file in the temporary folder. If `commands` is empty, sqlite3 runs its contents.
        stdin: []const u8 = "/dev/null",
        timeout: Io.Duration = .fromSeconds(30),
    };
};

/// Returns every sqlite3 to use: `AZITO_SQLITE3` (or the one in `PATH` if that is not set), and `AZITO_SQLITE3_ALT` if it is set.
/// An empty environment variable counts as not set. If one is not found, writes what is missing to `log`.
pub fn find(arena: Allocator, io: Io, environ: std.process.Environ, log: *Io.Writer) ![]const Sqlite3 {
    var found: std.ArrayList(Sqlite3) = .empty;
    var missing = false;
    if (nonEmpty(environ, "AZITO_SQLITE3")) |name| {
        if (try findNamed(arena, io, "AZITO_SQLITE3", name, log)) |sqlite3| try found.append(arena, sqlite3) else missing = true;
    } else {
        if (try findInPath(arena, io, nonEmpty(environ, "PATH") orelse "")) |path| {
            try found.append(arena, .{ .source = "PATH", .path = path });
        } else {
            try log.writeAll("sqlite3 not found in PATH; install it or set AZITO_SQLITE3\n");
            missing = true;
        }
    }
    if (nonEmpty(environ, "AZITO_SQLITE3_ALT")) |name| {
        if (try findNamed(arena, io, "AZITO_SQLITE3_ALT", name, log)) |sqlite3| try found.append(arena, sqlite3) else missing = true;
    }
    if (missing) return error.Sqlite3NotFound;
    return found.items;
}

/// For tests. Calls `function` for each sqlite3 to use, in a new temporary folder each time.
pub fn forEach(comptime function: fn (Workspace, Sqlite3) anyerror!void) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var log: Io.Writer.Allocating = .init(arena.allocator());
    const found = find(arena.allocator(), testing.io, testing.environ, &log.writer) catch |err| {
        std.debug.print("{s}", .{log.written()});
        return err;
    };
    for (found) |sqlite3| try workspaces.run(testing.allocator, testing.io, function, .{sqlite3});
}

fn nonEmpty(environ: std.process.Environ, key: []const u8) ?[]const u8 {
    const value = environ.getPosix(key) orelse return null;
    return if (value.len == 0) null else value;
}

fn findNamed(arena: Allocator, io: Io, source: []const u8, name: []const u8, log: *Io.Writer) !?Sqlite3 {
    const path = try absolutePath(arena, io, name);
    if (try isExecutable(io, path)) return .{ .source = source, .path = path };
    try log.print("sqlite3 not found: {s} (from {s}) is not an executable file\n", .{ path, source });
    return null;
}

fn findInPath(arena: Allocator, io: Io, path_list: []const u8) !?[]const u8 {
    var entries = std.mem.tokenizeScalar(u8, path_list, ':');
    while (entries.next()) |entry| {
        const path = try absolutePath(arena, io, try std.fs.path.join(arena, &.{ entry, "sqlite3" }));
        if (try isExecutable(io, path)) return path;
    }
    return null;
}

/// Does not follow links, because some executables behave differently depending on the name they are called by.
fn absolutePath(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(io, arena), path });
}

fn isExecutable(io: Io, path: []const u8) !bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled, error.SystemResources => |e| return e,
        else => return false,
    };
    if (stat.kind != .file) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| switch (err) {
        error.Canceled, error.SystemResources => |e| return e,
        else => return false,
    };
    return true;
}

/// The features that the oracle tests need. A sqlite3 that lacks even one of them is not used.
pub const Feature = enum {
    version,
    dbstat,
    dbpage,
    ieee754_to_blob,
    reserve_bytes,

    pub fn label(self: Feature) []const u8 {
        return switch (self) {
            .version => "version >= 3.38",
            .dbstat => "dbstat",
            .dbpage => "sqlite_dbpage",
            .ieee754_to_blob => "ieee754_to_blob",
            .reserve_bytes => ".filectrl reserve_bytes",
        };
    }
};

/// The result of trying one feature.
const Probe = struct {
    ok: bool,
    /// A value to show in the table, or the reason why the feature counts as missing.
    detail: []const u8,
};

/// Tries the features one by one and writes a table to `log`. If any are missing, writes their names and returns `error.MissingFeature`.
pub fn checkFeatures(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, log: *Io.Writer) !void {
    try log.print("sqlite3: {s} (from {s})\n", .{ sqlite3.path, sqlite3.source });
    try log.print("  {s:<24} {s:<8} {s}\n", .{ "feature", "result", "detail" });

    var missing: std.ArrayList([]const u8) = .empty;
    for (std.enums.values(Feature)) |feature| {
        const result = try probe(arena, workspace, sqlite3, feature);
        if (!result.ok) try missing.append(arena, feature.label());
        try log.print("  {s:<24} {s:<8} {s}\n", .{ feature.label(), if (result.ok) "ok" else "missing", result.detail });
    }
    if (missing.items.len == 0) return;
    try log.print("sqlite3 {s} is missing: {s}\n", .{ sqlite3.path, try std.mem.join(arena, ", ", missing.items) });
    return error.MissingFeature;
}

fn probe(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, feature: Feature) !Probe {
    const database = try std.fmt.allocPrint(arena, "{s}-{t}.db", .{ sqlite3.source, feature });
    const commands: []const []const u8 = switch (feature) {
        .version => &.{"SELECT sqlite_version();"},
        .dbstat => &.{ "CREATE TABLE t(x);", "SELECT count(*) FROM dbstat WHERE name = 't';" },
        .dbpage => &.{
            "CREATE TABLE t(x);",
            "SELECT length(data) = (SELECT page_size FROM pragma_page_size) FROM sqlite_dbpage WHERE pgno = 1;",
        },
        .ieee754_to_blob => &.{"SELECT hex(ieee754_to_blob(1.0));"},
        // Ask for 0, then read the value that was accepted. The output of the request itself is the value before the change.
        .reserve_bytes => &.{ ".filectrl reserve_bytes 0", ".filectrl reserve_bytes", "CREATE TABLE t(x);" },
    };

    const result = sqlite3.run(workspace, database, commands, .{ .timeout = .fromSeconds(10) }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return .{ .ok = false, .detail = try std.fmt.allocPrint(arena, "cannot run: {t}", .{e}) },
    };
    defer result.deinit(workspace.gpa);
    if (!result.term.success()) {
        const reason = firstLine(result.stderr);
        return .{ .ok = false, .detail = try std.fmt.allocPrint(arena, "{f}: {s}", .{ result.term, reason }) };
    }

    const output = std.mem.trim(u8, result.stdout, "\r\n");
    const unexpected: Probe = .{ .ok = false, .detail = try std.fmt.allocPrint(arena, "unexpected output: {s}", .{firstLine(output)}) };
    switch (feature) {
        .version => {
            const ok = atLeastVersion(output, 3, 38) catch return unexpected;
            return .{ .ok = ok, .detail = try arena.dupe(u8, output) };
        },
        .dbstat, .dbpage => return if (std.mem.eql(u8, output, "1")) .{ .ok = true, .detail = "" } else unexpected,
        .ieee754_to_blob => return if (std.mem.eql(u8, output, "3FF0000000000000")) .{ .ok = true, .detail = "" } else unexpected,
        .reserve_bytes => {
            const newline = std.mem.lastIndexOfScalar(u8, output, '\n') orelse return unexpected;
            const minimum = std.fmt.parseInt(u8, output[newline + 1 ..], 10) catch return unexpected;

            // Also check that the reported value really went into the file.
            var buffer: [100]u8 = undefined;
            const header = try workspace.dir.readFile(workspace.io, database, &buffer);
            if (header.len < buffer.len or header[20] != minimum) {
                return .{ .ok = false, .detail = try std.fmt.allocPrint(arena, "reported {d}, but the file differs", .{minimum}) };
            }
            // Ordinary versions go down to 0, and the one from Apple down to 12.
            return .{
                .ok = minimum == 0 or minimum == 12,
                .detail = try std.fmt.allocPrint(arena, "minimum {d}", .{minimum}),
            };
        },
    }
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
}

/// Some versions have four numbers, like `3.8.10.2`.
pub fn atLeastVersion(text: []const u8, major: u32, minor: u32) !bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    const actual_major = try std.fmt.parseInt(u32, parts.first(), 10);
    const actual_minor = try std.fmt.parseInt(u32, parts.next() orelse return error.InvalidVersion, 10);
    return actual_major > major or (actual_major == major and actual_minor >= minor);
}

test "oracle: versions compare by number" {
    try std.testing.expect(try atLeastVersion("3.38.0", 3, 38));
    try std.testing.expect(try atLeastVersion("3.100.1", 3, 38));
    try std.testing.expect(try atLeastVersion("4.0.0", 3, 38));
    try std.testing.expect(!try atLeastVersion("3.37.2", 3, 38));
    try std.testing.expect(!try atLeastVersion("3.8.10.2", 3, 38));
    try std.testing.expectError(error.InvalidVersion, atLeastVersion("3", 3, 38));
}

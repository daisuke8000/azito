//! Runs a child process with a time limit.
//!
//! This does not use `std.process.run`. Its limit applies only to each single read, it waits forever for a child that closes its output
//! and keeps running, and it stops a child only with SIGTERM, which the child can ignore.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;

/// The sh script that runs the child. Its arguments are the file that the child reads on stdin, and the command to run.
/// If the parent dies suddenly, nobody is left to stop the child. So a watcher reads from a pipe that only the parent can write to.
/// When the parent dies, the pipe ends and the watcher kills the whole group. The script uses `exec`, so the child keeps the process ID of sh.
/// The watcher closes stdout and stderr. If it kept them open, they would not end when the child closes them.
const supervise =
    \\input=$1; shift
    \\exec 3<&0
    \\(read -r _ <&3; kill -s KILL -- -$$) >/dev/null 2>&1 &
    \\exec "$@" <"$input" 3<&-
;

pub const Options = struct {
    argv: []const []const u8,
    cwd: Io.Dir,
    /// The file that the child reads on stdin. A relative path starts at `cwd`.
    stdin: []const u8 = "/dev/null",
    /// The limit for the whole time from start to end.
    timeout: Io.Duration = .fromSeconds(30),
    /// The size limit of stdout and of stderr, each on its own.
    output_limit: usize = 64 * 1024 * 1024,
};

pub const Result = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Result, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// Runs a child and waits until it ends. Returns `error.Timeout` if it goes over the limit.
/// However it ends, the child and any grandchildren in its process group are stopped before this returns.
/// They do not remain even if this process dies suddenly before returning.
/// If the command cannot be started, the exit code is 126 or 127, as sh defines it.
pub fn run(gpa: Allocator, io: Io, options: Options) !Result {
    const deadline = (Io.Timeout{ .duration = .{ .raw = options.timeout, .clock = .awake } }).toDeadline(io);

    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ "/bin/sh", "-c", supervise, "sh", options.stdin }, options.argv });
    defer gpa.free(argv);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = options.cwd },
        // The pipe for the watcher. Nothing is written to it, and the child does not get it.
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        // Make the child the leader of a new group, so that its grandchildren can be stopped with it.
        .pgid = 0,
    });
    const pid = child.id.?;
    defer {
        child.stdin.?.close(io);
        child.stdout.?.close(io);
        child.stderr.?.close(io);
    }
    var reaped = false;
    defer {
        // Even after the leader is reaped, its ID is not reused while grandchildren remain in the group.
        posix.kill(-pid, .KILL) catch {}; // Fails when nobody is left.
        if (!reaped) {
            posix.kill(pid, .KILL) catch {}; // It may have ended already and only be waiting to be reaped.
            _ = reap(pid, 0) catch {}; // Fails only when there is no child.
        }
    }

    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var readers: Io.File.MultiReader = undefined;
    readers.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();

    while (readers.fill(64, deadline)) |_| {
        // The timeout of fill may never trigger for a child that keeps writing.
        if (expired(io, deadline)) return error.Timeout;
        for (0..2) |i| {
            if (readers.reader(i).buffered().len > options.output_limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try readers.checkAnyError();

    // Some children keep running after they close their output, so this needs a limit too.
    const term = while (true) {
        if (try reap(pid, posix.W.NOHANG)) |term| break term;
        if (expired(io, deadline)) return error.Timeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    };
    reaped = true;

    const stdout = try readers.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try readers.toOwnedSlice(1) };
}

fn expired(io: Io, deadline: Io.Timeout) bool {
    return deadline.toDurationFromNow(io).?.raw.nanoseconds <= 0;
}

/// Reaps a child that ended. With `NOHANG`, returns null if it is still running.
fn reap(pid: posix.pid_t, flags: u32) !?std.process.Child.Term {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) {
        const rc = posix.system.waitpid(pid, &status, @intCast(flags));
        switch (posix.errno(rc)) {
            .SUCCESS => return if (rc == 0) null else Io.Threaded.statusToTerm(@bitCast(status)),
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

//! Tests for the contract of `Storage`. The same cases run on every implementation to show that
//! they behave the same. Used only from tests.

const std = @import("std");
const testing = std.testing;
const Storage = @import("storage.zig").Storage;

const seed = 42;

/// Runs every case, each with a new `Fixture`. A `Fixture` has `init(*Fixture, Allocator, seed:
/// u64) void`, `deinit(*Fixture) void`, `open(*Fixture) Storage.Error!Storage`, which opens the
/// main file, and `clock: ManualClock`, the clock that was passed in.
pub fn run(comptime Fixture: type) !void {
    const cases = Cases(Fixture);
    inline for (@typeInfo(cases).@"struct".decl_names) |name| {
        errdefer std.debug.print("shared suite case failed: {s}\n", .{name});
        var fixture: Fixture = undefined;
        fixture.init(testing.allocator, seed);
        defer fixture.deinit();
        try @field(cases, name)(&fixture);
    }
}

fn Cases(comptime Fixture: type) type {
    return struct {
        pub fn shortReadAtEof(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();

            var buffer: [8]u8 = undefined;
            try testing.expectEqual(0, try file.readAt(&buffer, 0));
            try file.writeAt("hello", 0);
            try expectContent(file, "hello");
            try testing.expectEqual(2, try file.readAt(&buffer, 3));
            try testing.expectEqualStrings("lo", buffer[0..2]);
            try testing.expectEqual(3, try file.readAt(buffer[0..3], 1));
            try testing.expectEqualStrings("ell", buffer[0..3]);
            try testing.expectEqual(0, try file.readAt(buffer[0..0], 0));

            // Reading past the end is not an error, however large the offset is.
            const max_signed = std.math.maxInt(i64);
            for ([_]u64{ 5, 4096, max_signed - 1, max_signed, max_signed + 1, std.math.maxInt(u64) }) |offset| {
                try testing.expectEqual(0, try file.readAt(&buffer, offset));
            }
        }

        pub fn overwriteInPlace(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();

            try file.writeAt("abcdef", 0);
            try file.writeAt("XY", 2);
            try expectContent(file, "abXYef");
            try file.writeAt("Zgh", 5);
            try expectContent(file, "abXYeZgh");
        }

        pub fn holesReadAsZero(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();

            try file.writeAt("ab", 0);
            try file.writeAt("cd", 6);
            try expectContent(file, "ab\x00\x00\x00\x00cd");

            // The old content must not come back in the truncated part.
            try file.truncate(1);
            try expectContent(file, "a");
            try file.writeAt("z", 7);
            try expectContent(file, "a\x00\x00\x00\x00\x00\x00z");
            try file.truncate(1);
            try file.truncate(4);
            try expectContent(file, "a\x00\x00\x00");
            try file.truncate(0);
            try expectContent(file, "");
        }

        pub fn contentSurvivesReopen(fixture: *Fixture) !void {
            {
                const file = try fixture.open();
                defer file.close();
                try file.writeAt("main", 0);
            }
            const file = try fixture.open();
            defer file.close();
            try expectContent(file, "main");
        }

        pub fn openHandlesShareContent(fixture: *Fixture) !void {
            const a = try fixture.open();
            defer a.close();
            const b = try fixture.open();
            defer b.close();

            try a.writeAt("shared", 0);
            try expectContent(b, "shared");
            try b.truncate(2);
            try expectContent(a, "sh");
        }

        pub fn siblingFiles(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();
            try file.writeAt("main", 0);

            try testing.expect(!try file.siblingExists("-journal"));
            try testing.expectError(error.FileNotFound, file.openSibling("-journal", .{}));
            try testing.expectError(error.FileNotFound, file.deleteSibling("-journal"));
            try testing.expect(!try file.siblingExists("-journal"));

            {
                const journal = try file.openSibling("-journal", .{ .create = true });
                defer journal.close();
                try journal.writeAt("journal", 0);
                // The suffix is added to the name of the main file even when called on a sibling's
                // handle.
                try testing.expect(try journal.siblingExists("-journal"));
                const wal = try journal.openSibling("-wal", .{ .create = true });
                defer wal.close();
                try testing.expect(try file.siblingExists("-wal"));
                try journal.deleteSibling("-wal");
                try testing.expect(!try file.siblingExists("-wal"));
            }

            // The content stays after closing. `create` does not erase existing content.
            for ([_]bool{ false, true }) |create| {
                const journal = try file.openSibling("-journal", .{ .create = create });
                defer journal.close();
                try expectContent(journal, "journal");
            }

            try file.deleteSibling("-journal");
            try testing.expect(!try file.siblingExists("-journal"));
            try expectContent(file, "main");
        }

        pub fn deletedSiblingStaysReadableWhileOpen(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();

            const old = try file.openSibling("-wal", .{ .create = true });
            defer old.close();
            try old.writeAt("old", 0);
            try file.deleteSibling("-wal");

            const new = try file.openSibling("-wal", .{ .create = true });
            defer new.close();
            try expectContent(new, "");
            try expectContent(old, "old");
        }

        pub fn invalidSuffixesAreRejected(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();

            for ([_][]const u8{ "", "/x", "-a\\b", "-a\x00" }) |suffix| {
                try testing.expectError(error.InvalidSuffix, file.siblingExists(suffix));
                try testing.expectError(error.InvalidSuffix, file.openSibling(suffix, .{ .create = true }));
                try testing.expectError(error.InvalidSuffix, file.deleteSibling(suffix));
            }
        }

        pub fn oversizedWritesLeaveTheFileUnchanged(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();
            try file.writeAt("abc", 0);

            const max = std.math.maxInt(u64);
            const max_signed = std.math.maxInt(i64);
            try testing.expectError(error.FileTooBig, file.writeAt("xy", max));
            try testing.expectError(error.FileTooBig, file.writeAt("x", max - 1));
            try testing.expectError(error.FileTooBig, file.writeAt("x", max_signed));
            try testing.expectError(error.FileTooBig, file.writeAt("xy", max_signed - 1));
            try testing.expectError(error.FileTooBig, file.truncate(max));
            try testing.expectError(error.FileTooBig, file.truncate(max_signed + 1));
            // An empty write does not extend the file, and any offset is accepted.
            try file.writeAt("", 100);
            try file.writeAt("", max);

            try expectContent(file, "abc");
        }

        pub fn syncAndLocksSucceed(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();
            try file.writeAt("abc", 0);

            for (std.enums.values(Storage.SyncKind)) |kind| try file.sync(kind);
            try file.syncDir();
            for (std.enums.values(Storage.LockLevel)) |level| try file.lock(level);
            try file.unlock(.shared);
            try file.unlock(.none);
            try testing.expect(!try file.isReserved());

            try expectContent(file, "abc");
        }

        pub fn exclusiveLockIsTakenAgainAfterItIsReleased(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();
            try file.writeAt("abc", 0);

            for ([_]Storage.LockLevel{ .none, .shared }) |weaker| {
                for (0..2) |_| try file.lock(.exclusive);
                try file.unlock(weaker);
            }
            try file.unlock(.none);
            // Locks of our own process do not count.
            for ([_]u31{ 0, 128, std.math.maxInt(u31) }) |offset| try testing.expect(!try file.isByteLocked(offset));

            try expectContent(file, "abc");
        }

        pub fn clockAndRandomAreInjected(fixture: *Fixture) !void {
            const file = try fixture.open();
            defer file.close();

            // Compare the random bytes with a separate generator made from the same seed. If any
            // other source were mixed in, they would differ here.
            var expected_prng: std.Random.DefaultPrng = .init(seed);
            for (0..4) |_| {
                var expected: [16]u8 = undefined;
                expected_prng.random().bytes(&expected);
                var actual: [16]u8 = undefined;
                file.randomBytes(&actual);
                try testing.expectEqualSlices(u8, &expected, &actual);
            }

            // The clock advances only when the one passed in is advanced.
            const start = fixture.clock.now_ms;
            try testing.expectEqual(start, file.now());
            fixture.clock.now_ms += 250;
            try testing.expectEqual(start + 250, file.now());
        }
    };
}

fn expectContent(file: Storage, expected: []const u8) !void {
    try testing.expectEqual(expected.len, try file.size());
    var buffer: [64]u8 = undefined;
    const len = try file.readAt(&buffer, 0);
    try testing.expectEqualSlices(u8, expected, buffer[0..len]);
}

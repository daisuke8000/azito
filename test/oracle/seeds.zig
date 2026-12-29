//! The seeds for the tests that compare the parts that read files with the real sqlite3.

const std = @import("std");
const options = @import("options");

/// The seeds that are always compared run from 0 up to this number. They cover every page size, text encoding, auto_vacuum setting and reserve.
const fixed_count = 50;

/// The seeds to compare run from 0 up to this number. `-Diters` adds that many after the fixed ones.
pub const count = countWith(options.iters);

fn countWith(iters: u32) usize {
    return @as(usize, fixed_count) + iters;
}

test "seeds: -Diters adds seeds after the fixed ones" {
    try std.testing.expectEqual(50, countWith(0));
    try std.testing.expectEqual(51, countWith(1));
    try std.testing.expectEqual(1050, countWith(1000));
    try std.testing.expectEqual(50 + @as(usize, options.iters), count);
}

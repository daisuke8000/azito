//! Converts between real numbers and decimal text. The result matches sqlite3 3.55 to the last
//! digit.
//!
//! sqlite3 computes an approximation with 64-bit integers, so its result is not always the nearest
//! real number or the shortest text. That difference shows in `SELECT *` too, so the same steps are
//! used here. The steps follow `sqlite3FpDecode` in `src/util.c` of SQLite, which is in the public
//! domain.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// The maximum number of digits in the text.
const max_digits = 17;

/// Once the value of the digits read reaches this, sqlite3 discards the remaining digits.
const max_significand = (std.math.maxInt(u64) - 9) / 10;

/// Reads the text of a decimal number. Accepts a leading `-` or `+`, a decimal point, and an
/// exponent.
pub fn parse(text: []const u8) std.fmt.ParseFloatError!f64 {
    const nearest = try std.fmt.parseFloat(f64, text);
    var significand: u64 = 0;
    var exponent: i64 = 0;
    var after_point = false;
    var dropped = false;
    const exponent_start = for (text, 0..) |byte, i| {
        switch (byte) {
            '0'...'9' => if (significand >= max_significand) {
                dropped = true;
                if (!after_point) exponent += 1;
            } else {
                significand = significand * 10 + (byte - '0');
                if (after_point) exponent -= 1;
            },
            '.' => after_point = true,
            'e', 'E' => break i + 1,
            else => {},
        }
    } else text.len;
    if (!dropped) return nearest;
    if (exponent_start < text.len) {
        // If the exponent does not fit in 64 bits, the result stays 0 or infinity even after digits
        // are discarded.
        exponent +|= std.fmt.parseInt(i64, text[exponent_start..], 10) catch return nearest;
    }
    return std.math.copysign(scaled(significand, exponent), nearest);
}

/// The text that sqlite3 makes from `real`. It has `.0` even if the value equals an integer. NaN
/// must not be passed.
pub fn format(arena: Allocator, real: f64) Allocator.Error![]const u8 {
    if (std.math.isInf(real)) return if (real < 0) "-Inf" else "Inf";
    if (real == 0) return "0.0"; // -0.0 gives the same text.
    const decimal: Decimal = .fromReal(@abs(real));
    var buffer: [20]u8 = undefined;
    const digits = std.mem.trimEnd(u8, std.fmt.bufPrint(&buffer, "{d}", .{decimal.significand}) catch unreachable, "0"); // A u64 has at most 20 digits.
    // The decimal place of the first digit.
    const place = decimal.exponent + @as(i32, @intCast(std.fmt.count("{d}", .{decimal.significand}))) - 1;

    var out: std.ArrayList(u8) = .empty;
    if (real < 0) try out.append(arena, '-');
    if (place < -4 or place >= max_digits) {
        try out.print(arena, "{c}.{s}e{c}{d:0>2}", .{
            digits[0],
            if (digits.len > 1) digits[1..] else "0",
            @as(u8, if (place < 0) '-' else '+'),
            @abs(place),
        });
    } else if (place < 0) {
        try out.appendSlice(arena, "0.");
        try out.appendNTimes(arena, '0', @intCast(-place - 1));
        try out.appendSlice(arena, digits);
    } else {
        const whole_len: usize = @intCast(place + 1);
        try out.appendSlice(arena, digits[0..@min(whole_len, digits.len)]);
        try out.appendNTimes(arena, '0', whole_len -| digits.len);
        try out.append(arena, '.');
        try out.appendSlice(arena, if (digits.len > whole_len) digits[whole_len..] else "0");
    }
    return out.items;
}

/// Rounds `real` to `places` digits after the decimal point, and halves away from zero. sqlite3
/// rounds the digits of an approximation, so its result can differ from rounding the exact value.
/// The result is never -0.0. NaN must not be passed.
pub fn round(real: f64, places: u8) f64 {
    // From here on, the only digits after the point are zeros.
    if (@abs(real) > 0x1p52) return real;
    if (real == 0) return 0;
    const wide: Decimal = .widen(@abs(real));
    const dropped_len = @max(0, -wide.exponent - places);
    // If the power does not fit in 64 bits, all the digits are too far behind the last place.
    const unit = std.math.powi(u64, 10, @intCast(dropped_len)) catch return 0;
    const significand = (wide.significand + unit / 2) / unit;
    if (significand == 0) return 0;
    return std.math.copysign(scaled(significand, wide.exponent + dropped_len), real);
}

/// `significand * 10^exponent`.
const Decimal = struct {
    significand: u64,
    exponent: i32,

    /// Rounds a positive number to at most 17 digits.
    fn fromReal(real: f64) Decimal {
        const wide = widen(real);
        var buffer: [20]u8 = undefined;
        const digits = std.fmt.bufPrint(&buffer, "{d}", .{wide.significand}) catch unreachable; // A u64 has at most 20 digits.
        if (shorten(digits, wide.exponent)) |short| {
            // Shorten only if the shorter digits still give back the original number.
            if (scaled(short.significand, short.exponent) == real) return short;
        }
        const dropped_len = digits.len - max_digits;
        const unit = std.math.powi(u64, 10, dropped_len) catch unreachable; // At most 3 digits are dropped.
        return .{
            .significand = (wide.significand + unit / 2) / unit,
            .exponent = wide.exponent + @as(i32, @intCast(dropped_len)),
        };
    }

    /// The number with a run of 0s or 9s near its end rounded down or up.
    fn shorten(digits: []const u8, exponent: i32) ?Decimal {
        const is_nines = std.mem.eql(u8, digits[14..16], "99");
        const is_zeros = std.mem.eql(u8, digits[13..15], "00") and (digits[15] == '0' or exponent > 0);
        if (!is_nines and !is_zeros) return null;
        const kept_len = std.mem.trimEnd(u8, digits[0..14], if (is_nines) "9" else "0").len;
        const kept = if (kept_len == 0) 0 else std.fmt.parseInt(u64, digits[0..kept_len], 10) catch unreachable; // At most 14 digits.
        return .{
            .significand = kept + @intFromBool(is_nines),
            .exponent = exponent + @as(i32, @intCast(digits.len - kept_len)),
        };
    }

    /// An approximation with 18 or more digits. Like sqlite3, multiplies by only the upper 64 bits
    /// of the power of ten.
    fn widen(real: f64) Decimal {
        const bits: u64 = @bitCast(real);
        const fraction = bits & ((1 << 52) - 1);
        const biased: i32 = @intCast(bits >> 52);
        // `real` is `mantissa * 2^exponent`, and the top bit of `mantissa` is 1.
        const mantissa, const exponent = if (biased == 0) blk: {
            const zeros = @clz(fraction);
            break :blk .{ fraction << @intCast(zeros), -1074 - @as(i32, zeros) };
        } else .{ fraction << 11 | 1 << 63, biased - 1086 };

        const power = 17 - ((78913 * (exponent + 63)) >> 18); // Multiplies by log10(2).
        const product: u64 = @intCast(@as(u128, mantissa) * powers_of_ten[@intCast(power - min_power)] >> 64);
        // Shifts out the remaining bits. 108853 is 2^15 times log2(10).
        const doubled = product >> @intCast(-(exponent + ((power * 108853) >> 15) + 2));
        return .{ .significand = (doubled + ((doubled << 1) & 2)) >> 1, .exponent = -power };
    }
};

/// Both ends of the powers that `widen` uses, set by the largest and the smallest real number.
const min_power = -290;
const max_power = 341;

/// The upper 64 bits of the powers of ten.
const powers_of_ten: [max_power - min_power + 1]u64 = blk: {
    @setEvalBranchQuota(100_000);
    var powers: [max_power - min_power + 1]u64 = undefined;
    var power = 1;
    var shift = 0;
    for (0..max_power + 1) |i| {
        while (power >> shift >= 1 << 64) shift += 1;
        powers[-min_power + i] = if (shift == 0) power << (63 - std.math.log2_int(u64, power)) else power >> shift;
        power *= 10;
    }
    var divisor = 1;
    var dividend = 1 << 63;
    for (1..-min_power + 1) |i| {
        divisor *= 10;
        while (dividend / divisor < 1 << 63) dividend <<= 1;
        powers[-min_power - i] = dividend / divisor;
    }
    break :blk powers;
};

/// The real number nearest to `significand * 10^exponent`.
fn scaled(significand: u64, exponent: i64) f64 {
    var buffer: [48]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}e{d}", .{ significand, exponent }) catch unreachable; // Both have at most 20 characters.
    return std.fmt.parseFloat(f64, text) catch unreachable; // The text is always a valid number.
}

test "real_text: reals have the text of sqlite3" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { f64, []const u8 }{
        .{ 0, "0.0" },
        .{ -0.0, "0.0" },
        .{ std.math.inf(f64), "Inf" },
        .{ -std.math.inf(f64), "-Inf" },
        .{ 1, "1.0" },
        .{ -12345.678, "-12345.678" },
        .{ 0.1, "0.1" },
        // Both ends of the range written in plain notation.
        .{ 1e-4, "0.0001" },
        .{ 1e-5, "1.0e-05" },
        .{ 1e16, "10000000000000000.0" },
        .{ 1e17, "1.0e+17" },
        .{ 1.0e100, "1.0e+100" },
        // With 17 digits, these are longer than the shortest text.
        .{ 0.30000000000000004, "0.30000000000000004" },
        .{ 3.141592653589793, "3.1415926535897931" },
        .{ 69442.003346854, "69442.003346854006" },
        // Quirks of sqlite3, which does not go back to the short text here.
        .{ 0.000999, "0.00099900000000000011" },
        .{ 0.0009836999999999999, "0.0009836999999999999" },
        .{ 9.60441389e18, "9.604413889999999e+18" },
        // Large numbers of the same form do become short.
        .{ 9.68101219e18, "9.68101219e+18" },
        .{ 9.3e223, "9.3e+223" },
        // The real numbers at both ends.
        .{ std.math.floatMax(f64), "1.7976931348623157e+308" },
        .{ std.math.floatMin(f64), "2.2250738585072014e-308" },
        .{ std.math.floatTrueMin(f64), "4.9406564584124654e-324" },
    }) |case| {
        try testing.expectEqualStrings(case[1], try format(arena.allocator(), case[0]));
    }
}

test "real_text: any real has text that reads back almost as itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    for (0..50_000) |_| {
        _ = arena.reset(.retain_capacity);
        // Shift right to get very small numbers too.
        const real: f64 = @bitCast(random.int(u64) >> random.int(u4));
        if (!std.math.isFinite(real)) continue;
        errdefer std.debug.print("real {x}\n", .{@as(u64, @bitCast(real))});
        const text = try format(arena.allocator(), real);
        try testing.expect(text.len <= 24);
        const read = try std.fmt.parseFloat(f64, text);
        try testing.expect(@abs(@as(i64, @bitCast(read)) -% @as(i64, @bitCast(real))) <= 1);
    }
}

test "real_text: rounding goes by the decimal digits of sqlite3" {
    for ([_]struct { f64, u8, f64 }{
        .{ 2.5, 0, 3 },
        .{ -2.5, 0, -3 },
        // Adding 0.5 to this gives 1.0.
        .{ 0.49999999999999994, 0, 0 },
        // These are a little less than they look.
        .{ 1.005, 2, 1 },
        .{ 2.675, 2, 2.67 },
        .{ 0.15, 1, 0.1 },
        .{ 0.25, 1, 0.3 },
        .{ 99.96, 1, 100 },
        .{ 0.96, 0, 1 },
        .{ 0.30000000000000004, 17, 0.30000000000000004 },
        .{ 0.30000000000000004, 16, 0.3 },
        .{ 123.456, 30, 123.456 },
        .{ 1e-20, 25, 1e-20 },
        .{ 6e-31, 30, 1e-30 },
        .{ 4e-31, 30, 0 },
        .{ std.math.floatTrueMin(f64), 30, 0 },
        // Both ends of the range where there is something to round.
        .{ 0x1p52 - 0.5, 0, 0x1p52 },
        .{ 0x1p52 + 1, 0, 0x1p52 + 1 },
        .{ -std.math.floatMax(f64), 2, -std.math.floatMax(f64) },
        .{ std.math.inf(f64), 2, std.math.inf(f64) },
        .{ -0.0, 0, 0 },
        .{ -0.04, 1, 0 },
    }) |case| {
        const real, const places, const expected = case;
        errdefer std.debug.print("{d} to {d} places\n", .{ real, places });
        try testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(round(real, places))));
    }
}

test "real_text: digits past the 64 bits are dropped before rounding" {
    for ([_]struct { []const u8, u64 }{
        .{ "24.30868945485715393994", 0x40384F0645A93B46 },
        .{ "-24.30868945485715393994", 0xC0384F0645A93B46 },
        .{ "60009729971985258277e-22", 0x3F789479EC463BB0 },
        .{ "322467874095709873046e-224", 0x15B02D2C86A908E3 },
        .{ "354808.169708580855596714", 0x4115A7E0ADC81612 },
        // Numbers with few digits give the nearest real number.
        .{ "0.1", 0x3FB999999999999A },
        .{ "+5e-324", 1 },
        .{ "-0.0", 0x8000000000000000 },
        .{ "123456789012345678901234567890", 0x45F8EE90FF6C373E },
        .{ "123456789012345678901234567890E99999999999999999999", 0x7FF0000000000000 },
        .{ "123456789012345678901234567890e-99999999999999999999", 0 },
        .{ "123456789012345678901234567890e9223372036854775807", 0x7FF0000000000000 },
    }) |case| {
        errdefer std.debug.print("text: {s}\n", .{case[0]});
        try testing.expectEqual(case[1], @as(u64, @bitCast(try parse(case[0]))));
    }
    try testing.expectError(error.InvalidCharacter, parse("1e"));
}

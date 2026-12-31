//! How a number looks as a text, in `${ }` and `console.log` (V7g, V7h, V7l).
//!
//! Two sides use this file. `runtime.zig` is in every program and writes the numbers that are only known while it runs, and `types/texts.zig` writes those
//! that the compiler knows already. So a number can never look different just because it is a `const`.

const std = @import("std");

/// No number is longer than this.
pub const room = 40;

/// Writes a whole number, and gives how many digits and signs that were. `value` is without its sign.
pub fn whole(out: *[room]u8, value: u64, is_negative: bool) usize {
    var reversed: [room]u8 = undefined;
    var count: usize = 0;
    var rest = value;
    while (true) {
        reversed[count] = '0' + @as(u8, @intCast(rest % 10));
        count += 1;
        rest /= 10;
        if (rest == 0) break;
    }
    var line: Line = .{ .out = out };
    if (is_negative) line.add('-');
    while (count > 0) {
        count -= 1;
        line.add(reversed[count]);
    }
    return line.count;
}

const Line = struct {
    out: *[room]u8,
    count: usize = 0,

    fn add(line: *Line, sign: u8) void {
        line.out[line.count] = sign;
        line.count += 1;
    }

    fn zeros(line: *Line, count: usize) void {
        for (0..count) |_| line.add('0');
    }

    fn all(line: *Line, signs: []const u8) void {
        for (signs) |sign| line.add(sign);
    }
};

/// Writes a number with a point: the fewest digits that give the same `T` again when somebody reads them (V7h). The library of Zig finds the digits, and this
/// function puts the point into them. With more than 21 digits in front of the point, or more than five zeros behind it, the zeros would
/// hide the number, so it becomes `1e21` or `1.5e-7`, as one can also write it in a program.
pub fn real(comptime T: type, out: *[room]u8, value: T) usize {
    var line: Line = .{ .out = out };
    if (std.math.isNan(value)) {
        line.all("NaN");
        return line.count;
    }
    if (std.math.signbit(value)) line.add('-');
    if (std.math.isInf(value)) {
        line.all("Infinity");
        return line.count;
    }
    var buffer: [std.fmt.float.bufferSize(.scientific, T)]u8 = undefined;
    // This has the form `1.2345e-7`. The room is always enough.
    const found = std.fmt.float.render(&buffer, @abs(value), .{ .mode = .scientific }) catch unreachable;
    var digits: [room]u8 = undefined;
    var count: usize = 0;
    var at: usize = 0;
    while (found[at] != 'e') : (at += 1) if (found[at] != '.') {
        digits[count] = found[at];
        count += 1;
    };
    at += 1;
    const is_small = found[at] == '-';
    if (is_small) at += 1;
    var power: i32 = 0;
    for (found[at..]) |digit| power = power * 10 + (digit - '0');
    if (is_small) power = -power;

    // The point stands behind this many digits.
    const front = power + 1;
    if (front > 21 or front < -5) {
        line.add(digits[0]);
        if (count > 1) line.add('.');
        line.all(digits[1..count]);
        line.add('e');
        if (power < 0) line.add('-');
        var left: [room]u8 = undefined;
        const length = whole(&left, @abs(power), false);
        line.all(left[0..length]);
    } else if (front <= 0) {
        line.all("0.");
        line.zeros(@intCast(-front));
        line.all(digits[0..count]);
    } else {
        const before: usize = @intCast(front);
        if (count <= before) {
            line.all(digits[0..count]);
            line.zeros(before - count);
        } else {
            line.all(digits[0..before]);
            line.add('.');
            line.all(digits[before..count]);
        }
    }
    return line.count;
}

fn expect(comptime T: type, wanted: []const u8, value: T) !void {
    var out: [room]u8 = undefined;
    try std.testing.expectEqualStrings(wanted, out[0..real(T, &out, value)]);
}

test "V7h: numbers with a point" {
    try expect(f64, "2", 2);
    try expect(f64, "0.5", 0.5);
    try expect(f64, "0.30000000000000004", 0.1 + @as(f64, 0.2));
    try expect(f64, "-0", -0.0);
    try expect(f64, "0", 0);
    try expect(f64, "100", 100);
    try expect(f64, "123.456", 123.456);
    try expect(f64, "100000000000000000000", 1e20);
    try expect(f64, "-123456789012345680000", -123456789012345678901.0);
    try expect(f64, "1e21", 1e21);
    try expect(f64, "0.000001", 1e-6);
    try expect(f64, "1e-7", 1e-7);
    try expect(f64, "-1.5e-7", -1.5e-7);
    try expect(f64, "0.0000012345678901234567", 1.2345678901234567e-6);
    try expect(f64, "1.7976931348623157e308", std.math.floatMax(f64));
    try expect(f64, "-2.2250738585072014e-308", -std.math.floatMin(f64));
    try expect(f64, "5e-324", std.math.floatTrueMin(f64));
    try expect(f32, "0.1", 0.1);
    try expect(f32, "3.4028235e38", std.math.floatMax(f32));
    try expect(f32, "16777216", 16777216);
    try expect(f64, "NaN", std.math.nan(f64));
    try expect(f64, "-Infinity", -std.math.inf(f64));
}

test "V7h: every number can be read again" {
    var random: std.Random.DefaultPrng = .init(5);
    var out: [room]u8 = undefined;
    for (0..200_000) |_| {
        const large: f64 = @bitCast(random.random().int(u64));
        if (std.math.isFinite(large)) try std.testing.expectEqual(large, try std.fmt.parseFloat(f64, out[0..real(f64, &out, large)]));
        const small: f32 = @bitCast(random.random().int(u32));
        if (std.math.isFinite(small)) try std.testing.expectEqual(small, try std.fmt.parseFloat(f32, out[0..real(f32, &out, small)]));
    }
}

test "V7g: whole numbers" {
    var out: [room]u8 = undefined;
    try std.testing.expectEqualStrings("0", out[0..whole(&out, 0, false)]);
    try std.testing.expectEqualStrings("-9223372036854775808", out[0..whole(&out, 1 << 63, true)]);
    try std.testing.expectEqualStrings("18446744073709551615", out[0..whole(&out, std.math.maxInt(u64), false)]);
}

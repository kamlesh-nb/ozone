//! Calculating with a `decimal`: numbers with up to 36 digits, all of them exact (V5a to V5d).
//!
//! Two sides use this file. `runtime.zig` is in every program and calls it for everything that `decimal_code.zig` does not do in a few instructions, and
//! `types/constants.zig` calculates with it what the compiler knows already. So a `const` can never have another value than the same calculation has in the
//! running program.
//!
//! A `decimal` is a single number with 128 bits. The low 6 say how many digits stand behind the point, and the other 122 are all digits without the point,
//! with their sign. So 19.90 is 1990 with 2 places. Two numbers with the same places can be added as they are, which is most of what a program does with money.

const std = @import("std");
const digits = @import("digits.zig");

pub const Decimal = i128;

/// The bits for the places.
pub const place_bits = 6;
/// More digits than this never stand behind the point.
pub const most_places = 36;
/// How many different values the bits for the places have.
const step = 1 << place_bits;

/// The largest number without its point. The smallest one is further away from 0 by one, as with every whole number.
const largest: u128 = (1 << (127 - place_bits)) - 1;

/// The powers of ten that fit into 128 bits.
const powers: [39]u128 = powers: {
    var all: [39]u128 = undefined;
    all[0] = 1;
    for (1..39) |i| all[i] = all[i - 1] * 10;
    break :powers all;
};

/// The largest number that still fits into 128 bits after it is multiplied with a power of ten. Dividing is slow, so all of these are known in advance.
const before_power: [39]u128 = limits: {
    var all: [39]u128 = undefined;
    for (&all, powers) |*one, power| one.* = std.math.maxInt(u128) / power;
    break :limits all;
};

/// A `decimal` in its parts. `size` is the number without its point and without its sign.
const Parts = struct {
    is_negative: bool,
    size: u128,
    places: u32,

    fn from(value: Decimal) Parts {
        const number = value >> place_bits;
        return .{ .is_negative = number < 0, .size = @abs(number), .places = placesIn(value) };
    }

    fn fits(is_negative: bool, size: u128) bool {
        return size <= largest + @intFromBool(is_negative);
    }

    fn join(is_negative: bool, size: u128, places: u32) Decimal {
        const number: i128 = @bitCast(if (is_negative) 0 -% size else size);
        return number * step + places;
    }
};

/// The number of digits behind the point.
pub fn placesIn(value: Decimal) u32 {
    return @intCast(value & (step - 1));
}

/// The same number for `1.50` and `1.5`, which are equal. The zeros at the end go away, many at once where there can be many.
pub fn hash(value: Decimal) u64 {
    var parts: Parts = .from(value);
    if (parts.size == 0) return 0;
    for ([_]u32{ 16, 8, 4, 2, 1 }) |count| {
        while (parts.places >= count and parts.size % powers[count] == 0) {
            parts.size /= powers[count];
            parts.places -= count;
        }
    }
    const bits: u128 = @bitCast(Parts.join(parts.is_negative, parts.size, parts.places));
    return @as(u64, @truncate(bits)) ^ @as(u64, @truncate(bits >> 64)) *% 0x9E37_79B9_7F4A_7C15;
}

pub fn isZero(value: Decimal) bool {
    return value >> place_bits == 0;
}

// ---- Numbers with 256 bits ----

/// What comes out if two sizes are multiplied, before it is rounded. The library of Zig has such numbers, but dividing them needs functions that are not in every
/// program.
const Wide = struct {
    high: u128,
    low: u128,

    fn product(a: u128, b: u128) Wide {
        const half = std.math.maxInt(u64);
        const low = (a & half) * (b & half);
        const first = (a >> 64) * (b & half);
        const second = (a & half) * (b >> 64);
        const middle = (low >> 64) + (first & half) + (second & half);
        return .{ .high = (a >> 64) * (b >> 64) + (first >> 64) + (second >> 64) + (middle >> 64), .low = (low & half) | (middle << 64) };
    }

    fn plus(a: Wide, b: Wide) Wide {
        const low = @addWithOverflow(a.low, b.low);
        return .{ .high = a.high + b.high + low[1], .low = low[0] };
    }

    /// `b` must not be larger than `a`.
    fn minus(a: Wide, b: Wide) Wide {
        const low = @subWithOverflow(a.low, b.low);
        return .{ .high = a.high - b.high - low[1], .low = low[0] };
    }

    fn isSmaller(a: Wide, b: Wide) bool {
        return if (a.high == b.high) a.low < b.low else a.high < b.high;
    }

    /// Divides in place by a number with 64 bits, and gives the rest.
    fn divide(a: *Wide, by: u64) u64 {
        var rest: u128 = 0;
        for ([_]*u128{ &a.high, &a.low }) |half| {
            const first = rest << 64 | half.* >> 64;
            // The rest is worked out by multiplying, because dividing takes ten times as long.
            const high = first / by;
            const second = (first - high * by) << 64 | (half.* & std.math.maxInt(u64));
            const low = second / by;
            half.* = high << 64 | low;
            rest = second - low * by;
        }
        return @intCast(rest);
    }

    fn bits(a: Wide) u32 {
        return if (a.high != 0) 256 - @as(u32, @clz(a.high)) else 128 - @as(u32, @clz(a.low));
    }
};

/// Makes a `decimal` of any size, with as many of its places as fit (V5b). Null if the digits in front of the point do not fit.
fn rounded(is_negative: bool, exact: Wide, places: u32) ?Decimal {
    if (places <= most_places and exact.high == 0 and Parts.fits(is_negative, exact.low)) return Parts.join(is_negative, exact.low, places);
    var size = exact;
    var left = places;
    // Whether something that is not 0 has been dropped behind the last digit that is still known. A tie is only one if nothing has.
    var has_more = false;
    // Three bits are a little less than a digit, so this drops never too many at once. The rest goes one by one.
    var drop: u32 = @max(if (places > most_places) places - most_places else 0, (size.bits() -| 122) * 3 / 10) -| 1;
    drop = @min(drop, left);
    while (drop > 0) {
        const count = @min(drop, 19);
        if (size.divide(@intCast(powers[count])) != 0) has_more = true;
        drop -= count;
        left -= count;
    }
    while (left > 0) {
        const digit = size.divide(10);
        left -= 1;
        if (left <= most_places and size.high == 0) {
            const goes_up = digit > 5 or digit == 5 and (has_more or size.low & 1 == 1);
            const near = size.low + @intFromBool(goes_up);
            if (Parts.fits(is_negative, near)) return Parts.join(is_negative, near, left);
        }
        if (digit != 0) has_more = true;
    }
    return null;
}

// ---- Calculating ----

/// `a + b`. Null if the digits in front of the point do not fit, as for everything here.
pub fn add(a: Decimal, b: Decimal) ?Decimal {
    return sum(.from(a), .from(b));
}

pub fn subtract(a: Decimal, b: Decimal) ?Decimal {
    var other: Parts = .from(b);
    other.is_negative = !other.is_negative;
    return sum(.from(a), other);
}

fn sum(a: Parts, b: Parts) ?Decimal {
    const places = @max(a.places, b.places);
    const x: Wide = .product(a.size, powers[places - a.places]);
    const y: Wide = .product(b.size, powers[places - b.places]);
    if (a.is_negative == b.is_negative) return rounded(a.is_negative, x.plus(y), places);
    if (x.isSmaller(y)) return rounded(b.is_negative, y.minus(x), places);
    const rest = x.minus(y);
    // There is no `-0`.
    return rounded(a.is_negative and (rest.high | rest.low) != 0, rest, places);
}

pub fn multiply(a: Decimal, b: Decimal) ?Decimal {
    const x: Parts = .from(a);
    const y: Parts = .from(b);
    return rounded(x.is_negative != y.is_negative, .product(x.size, y.size), x.places + y.places);
}

/// `a / b`. An exact result keeps the places that `a` has more than `b`, and gets only as many others as it needs. Every other one gets as many as fit.
/// `b` must not be 0.
pub fn divide(a: Decimal, b: Decimal) ?Decimal {
    const x: Parts = .from(a);
    const y: Parts = .from(b);
    const is_negative = x.is_negative != y.is_negative and x.size != 0;
    var size = x.size / y.size;
    var rest = x.size - size * y.size;
    // The places of `size`. Below 0, there are still digits missing in front of the point.
    var places: i32 = @as(i32, @intCast(x.places)) - @as(i32, @intCast(y.places));
    const least = @max(places, 0);
    const most = largest + @intFromBool(is_negative);
    while (places < least or rest != 0 and places < most_places) {
        // As many digits at once as the numbers have room for, first many and at last single ones.
        const wanted: u32 = @intCast((if (places < least) least else most_places) - places);
        const count = for ([_]u32{ 18, 9, 4, 2, 1 }) |count| {
            const power = powers[count];
            if (count > wanted or y.size > before_power[count] or size > before_power[count]) continue;
            // At the end, it matters which digit follows, because the largest number does not consist of nines.
            if (size * power +| (power - 1) <= most or count == 1 and size * 10 +| rest * 10 / y.size <= most) break count;
        } else break;
        const more = rest * powers[count];
        const next = more / y.size;
        size = size * powers[count] + next;
        rest = more - next * y.size;
        places += @intCast(count);
    }
    if (places < 0) return null;
    if (rest == 0) {
        for ([_]u32{ 16, 8, 4, 2, 1 }) |count| {
            if (places - @as(i32, @intCast(count)) >= least and size % powers[count] == 0) {
                size /= powers[count];
                places -= @intCast(count);
            }
        }
        // The smallest number can come from a division by -1, and then the largest one is too small by one.
        return rounded(is_negative, .{ .high = 0, .low = size }, @intCast(places));
    }
    const is_tie = rest == y.size - rest;
    const goes_up = rest > y.size - rest or is_tie and size & 1 == 1;
    const near = size + @intFromBool(goes_up);
    if (Parts.fits(is_negative, near)) return Parts.join(is_negative, near, @intCast(places));
    if (places == 0) return null;
    // `near` is the power of two behind the largest number, which ends with a 2, so that rounding once more cannot go wrong.
    return rounded(is_negative, .{ .high = 0, .low = near }, @intCast(places));
}

/// `a % b`, with the sign of `a` (V4c). It is always exact, because the result is smaller than both numbers. `b` must not be 0.
pub fn remainder(a: Decimal, b: Decimal) Decimal {
    const x: Parts = .from(a);
    const y: Parts = .from(b);
    var rest: u128 = undefined;
    if (x.places >= y.places) {
        const power = powers[x.places - y.places];
        // If `b` is larger than `a` with the same places, all of `a` is left.
        rest = if (y.size > x.size / power) x.size else x.size % (y.size * power);
    } else {
        rest = x.size % y.size;
        var missing = y.places - x.places;
        while (missing > 0) {
            var count = @min(missing, 18);
            while (y.size > before_power[count]) count -= 1;
            rest = rest * powers[count] % y.size;
            missing -= count;
        }
    }
    return Parts.join(x.is_negative and rest != 0, rest, @max(x.places, y.places));
}

/// The number with at most this many places (V5e). It always fits, because it gets fewer digits.
pub fn round(value: Decimal, places: u32) Decimal {
    const parts: Parts = .from(value);
    if (parts.places <= places) return value;
    const power = powers[parts.places - places];
    // Most prices have few digits, and the processor has an instruction that divides 64 bits.
    const half = std.math.maxInt(u64);
    const size = if (parts.size <= half and power <= half) divided(u64, @intCast(parts.size), @intCast(power)) else divided(u128, parts.size, power);
    return Parts.join(parts.is_negative, size, places);
}

/// `size / power`, rounded to the nearest number, and in a tie to the even one.
fn divided(comptime T: type, size: T, power: T) u128 {
    const result = size / power;
    const rest = size - result * power;
    const goes_up = rest > power - rest or rest == power - rest and result & 1 == 1;
    return @as(u128, result) + @intFromBool(goes_up);
}

pub fn negative(a: Decimal) ?Decimal {
    return subtract(placesIn(a), a);
}

/// Which of two numbers is larger. The places do not count: 1.50 is 1.5 (V5c).
pub fn order(a: Decimal, b: Decimal) std.math.Order {
    const x: Parts = .from(a);
    const y: Parts = .from(b);
    if (x.is_negative != y.is_negative) return if (x.is_negative) .lt else .gt;
    const places = @max(x.places, y.places);
    const first: Wide = .product(x.size, powers[places - x.places]);
    const second: Wide = .product(y.size, powers[places - y.places]);
    const found: std.math.Order = if (first.isSmaller(second)) .lt else if (second.isSmaller(first)) .gt else .eq;
    return if (x.is_negative) found.invert() else found;
}

/// The same as a number: below 0 if `a` is smaller, 0 if both are equal, and above 0 if `a` is larger.
pub fn difference(a: Decimal, b: Decimal) i32 {
    return switch (order(a, b)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

// ---- Other types ----

/// A whole number as a `decimal`. Every number with 64 bits fits.
pub fn fromWhole(value: i128) Decimal {
    return value * step;
}

/// What stands in front of the point (V6b).
pub fn whole(value: Decimal) i128 {
    return @divTrunc(value >> place_bits, @as(i128, @intCast(powers[placesIn(value)])));
}

/// The number with the digits that `value` prints (V6b). Null if it does not fit, or if it is no number.
pub fn fromReal(comptime T: type, value: T) ?Decimal {
    if (!std.math.isFinite(value)) return null;
    var out: [digits.room]u8 = undefined;
    return read(out[0..digits.real(T, &out, value)], false);
}

/// The nearest number with a point. For few digits, one division is exact enough, because both numbers exist exactly in the type.
pub fn real(comptime T: type, value: Decimal) T {
    const parts: Parts = .from(value);
    const most_exact = if (T == f32) 10 else 22;
    const number: T = if (parts.places <= most_exact and parts.size < (1 << std.math.floatMantissaBits(T)))
        @as(T, @floatFromInt(@as(u64, @intCast(parts.size)))) / @as(T, @floatFromInt(powers[parts.places]))
    else number: {
        var out: [digits.room]u8 = undefined;
        const from = @intFromBool(parts.is_negative);
        break :number std.fmt.parseFloat(T, out[from..show(&out, value)]) catch unreachable;
    };
    return if (parts.is_negative) -number else number;
}

/// Reads a number as it stands in a program, also with `_`, an exponent and the `m`. With `is_exact`, null also says that some of its digits do not fit, and
/// otherwise they are rounded. The caller knows that nothing else stands in the text.
pub fn read(text: []const u8, is_exact: bool) ?Decimal {
    var size: u128 = 0;
    var places: i32 = 0;
    var has_point = false;
    var is_negative = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '-' => is_negative = true,
        '.' => has_point = true,
        '0'...'9' => |digit| {
            // More digits than this never fit, unless they are zeros at the end.
            if (size > powers[37]) {
                if (digit != '0') return null;
                if (!has_point) places -= 1;
                continue;
            }
            size = size * 10 + (digit - '0');
            if (has_point) places += 1;
        },
        'e', 'E' => {
            const minus = text[at + 1] == '-';
            var power: i32 = 0;
            for (text[at + 1 ..]) |digit| if (std.ascii.isDigit(digit)) {
                power = @min(power * 10 + (digit - '0'), 10_000);
            };
            places += if (minus) power else -power;
            break;
        },
        else => {},
    };
    if (size == 0) return @min(@max(places, 0), most_places);
    while (size % 10 == 0 and (places > most_places or !Parts.fits(is_negative, size))) {
        size /= 10;
        places -= 1;
    }
    if (places < 0) {
        if (places < -most_places) return null;
        const power = powers[@intCast(-places)];
        if (size > largest / power) return null;
        size *= power;
        places = 0;
    }
    if (is_exact) return if (places <= most_places and Parts.fits(is_negative, size)) Parts.join(is_negative, size, @intCast(places)) else null;
    // Such a number is 0 with every digit that there is room for.
    if (places > 100) return most_places;
    return rounded(is_negative, .{ .high = 0, .low = size }, @intCast(places));
}

/// Writes a number with all its places (V5c), and gives how many signs that were.
pub fn show(out: *[digits.room]u8, value: Decimal) usize {
    const parts: Parts = .from(value);
    var reversed: [digits.room]u8 = undefined;
    var count: usize = 0;
    var left = parts.size;
    // At least one digit stands in front of the point.
    while (left != 0 or count <= parts.places) : (left /= 10) {
        reversed[count] = '0' + @as(u8, @intCast(left % 10));
        count += 1;
    }
    var at: usize = 0;
    if (parts.is_negative) {
        out[at] = '-';
        at += 1;
    }
    while (count > 0) {
        count -= 1;
        out[at] = reversed[count];
        at += 1;
        if (count == parts.places and count > 0) {
            out[at] = '.';
            at += 1;
        }
    }
    return at;
}

fn of(text: []const u8) Decimal {
    return read(text, true).?;
}

fn expect(wanted: []const u8, found: ?Decimal) !void {
    var out: [digits.room]u8 = undefined;
    try std.testing.expectEqualStrings(wanted, if (found) |value| out[0..show(&out, value)] else "does not fit");
}

test "V5a and V5c: a number keeps its places" {
    try expect("1.50", of("1.50m"));
    try expect("-0.05", of("-0.05"));
    try expect("1000000", of("1e6"));
    try expect("0.00", of("0.00m"));
    try expect("123456789012345678901234567890123456", of("123_456_789_012_345_678_901_234_567_890_123_456"));
    try expect("0.123456789012345678901234567890123456", of("0.123456789012345678901234567890123456"));
    try expect("does not fit", read("0.1234567890123456789012345678901234567", true));
    try expect("does not fit", read("1e37", true));
    try expect("1000000000000000000000000000000000000", of("1e36"));
    try expect("0", of("-0"));
    try std.testing.expectEqual(.eq, order(of("1.50"), of("1.5")));
    try std.testing.expectEqual(.lt, order(of("-2"), of("-1.99")));
}

test "V5b: what does not fit is rounded, and only behind the point" {
    try expect("59.70", multiply(of("19.90"), of("3")));
    try expect("2.5", divide(of("10"), of("4")));
    try expect("3.00", divide(of("9.00"), of("3")));
    try expect("20", divide(of("10"), of("0.5")));
    try expect("0.333333333333333333333333333333333333", divide(of("1"), of("3")));
    try expect("0.666666666666666666666666666666666667", divide(of("2"), of("3")));
    try expect("3.33333333333333333333333333333333333", divide(of("10"), of("3")));
    try expect("0.000000000000000000000000000000000002", multiply(of("0.000000000000000001"), of("0.0000000000000000025")) orelse null);
    try expect("0.000000000000000000000000000000000004", multiply(of("0.000000000000000001"), of("0.0000000000000000035")));
    try expect("does not fit", multiply(of("1e20"), of("1e20")));
    try expect("does not fit", divide(of("1e20"), of("1e-20")));
    try expect("does not fit", add(largest * step, fromWhole(1)));
    try expect("-1", remainder(of("-10"), of("3")));
    try expect("0.5", remainder(of("10.5"), of("2")));
    try expect("0.01", remainder(of("1e36"), of("0.03")));
    try expect("0.0", subtract(of("1.5"), of("1.5")));
    const lowest = std.math.minInt(i128);
    try expect("does not fit", negative(lowest));
    try expect("26584559915698317458076141205606891.5", negative(lowest + 2));
}

test "V5e: rounding to a number of places" {
    try expect("0.12", round(of("0.125"), 2));
    try expect("0.14", round(of("0.135"), 2));
    try expect("0.13", round(of("0.1250000000000000001"), 2));
    try expect("-0.12", round(of("-0.125"), 2));
    try expect("0", round(of("-0.4"), 0));
    try expect("10.00", round(of("9.999"), 2));
    try expect("1.5", round(of("1.5"), 36));
    try expect("1", round(of("0.999999999999999999999999999999999999"), 0));
}

test "N8: equal numbers have the same hash" {
    for ([_][2][]const u8{ .{ "1.5", "1.50" }, .{ "0", "0.00" }, .{ "-100", "-100.0000000000000000000000000000" }, .{ "0.1", "0.100" } }) |pair| try std.testing.expectEqual(hash(of(pair[0])), hash(of(pair[1])));
    for ([_][2][]const u8{ .{ "1.5", "15" }, .{ "1", "-1" }, .{ "100", "10" }, .{ "0.1", "0.01" } }) |pair| try std.testing.expect(hash(of(pair[0])) != hash(of(pair[1])));
}

test "V5e: both ways of rounding give the same" {
    var random: std.Random.DefaultPrng = .init(5);
    for (0..20_000) |i| {
        const power: u64 = @intCast(powers[random.random().uintLessThan(usize, 20)]);
        // Every second one is a tie or lies directly beside one.
        const size = if (i % 2 == 0) random.random().int(u64) else random.random().int(u32) % (std.math.maxInt(u64) / power) * power +| power / 2 +| random.random().uintLessThan(u64, 2);
        try std.testing.expectEqual(divided(u128, size, power), divided(u64, size, power));
    }
}

test "V6b: other types" {
    try expect("0.1", fromReal(f64, 0.1));
    try expect("0.1", fromReal(f32, 0.1));
    try expect("100000000000000000000000", fromReal(f64, 1e23));
    try expect("does not fit", fromReal(f64, 1e37));
    try expect("does not fit", fromReal(f64, std.math.nan(f64)));
    try expect("0.000000000000000000000000000000000000", fromReal(f64, 1e-300));
    try std.testing.expectEqual(-3, whole(of("-3.99")));
    try std.testing.expectEqual(0.1, real(f64, of("0.1")));
    try std.testing.expectEqual(-0.12345678901234567890123456789, real(f64, of("-0.12345678901234567890123456789")));
    var random: std.Random.DefaultPrng = .init(3);
    for (0..20_000) |_| {
        const value: f64 = @as(f64, @floatFromInt(random.random().int(i40))) / 1000;
        try std.testing.expectEqual(value, real(f64, fromReal(f64, value).?));
    }
}

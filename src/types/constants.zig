//! Values that are known while compiling, and calculating with them.
//!
//! `expressions.zig` asks for the value of an operator whose sides are known, and either gets it or hears that it does not fit
//! (V3). The results have to be exactly those that the finished program would calculate, because the builder puts them into the
//! program in place of the calculation.

const std = @import("std");
const numbers = @import("numbers.zig");
const texts = @import("texts.zig");
const Type = @import("table.zig").Type;
const Sign = @import("../syntax/tree.zig").Sign;
const decimal = @import("../backend/decimal.zig");
const digits = @import("../backend/digits.zig");

pub const Value = union(enum) {
    /// The value of any whole type. It always lies in the range of its type.
    whole: i128,
    /// The value of a `double` or a `float`. For a `float`, it has been rounded to one.
    real: f64,
    decimal: decimal.Decimal,
    truth: bool,
    /// `undefined`, as the value of a type with a `?`.
    missing,
    /// A case of an enum that carries nothing, by its position.
    case: u32,
    /// The bytes of a text.
    text: []const u8,
    /// The address of a function that is given to C, by its number in the middle form. Only the builder makes one.
    function: u32,

    /// The value as a message shows it.
    pub fn write(value: Value, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (value) {
            .whole => |n| try out.print("{d}", .{n}),
            // `2.0` and not `2`, so that the printed steps show that it is no `int`.
            .real => |n| if (@trunc(n) == n and @abs(n) < 1e15) try out.print("{d:.1}", .{n}) else if (n != 0 and (@abs(n) >= 1e15 or @abs(n) < 1e-4)) try out.print("{e}", .{n}) else try out.print("{d}", .{n}),
            .decimal => |n| {
                var text: [digits.room]u8 = undefined;
                try out.print("{s}m", .{text[0..decimal.show(&text, n)]});
            },
            .truth => |yes| try out.print("{}", .{yes}),
            .missing => try out.writeAll("undefined"),
            // Only the printer knows the name of the case.
            .case => |position| try out.print("case {d}", .{position}),
            .text => |text| try texts.write(text, out),
            .function => |id| try out.print("function {d}", .{id}),
        }
    }
};

/// What comes of calculating with known values.
pub const Result = union(enum) {
    value: Value,
    /// It does not fit into its type, and would stop the program.
    too_large,
    /// It cannot be said now, as the program stops for another reason: it divides by zero, or moves by too many bits.
    later,
};

/// Calculates `a <sign> b`. Both values have the type `id`, except for `<<` and `>>`, where only the left one has it.
pub fn between(sign: Sign, id: Type, a: Value, b: Value) Result {
    if (a == .truth) return .{ .value = .{ .truth = switch (sign) {
        .@"&&" => a.truth and b.truth,
        .@"||" => a.truth or b.truth,
        .@"==" => a.truth == b.truth,
        .@"!=" => a.truth != b.truth,
        else => unreachable,
    } } };
    if (a == .decimal) return exactly(sign, a.decimal, b.decimal);
    if (compares(sign)) return .{ .value = .{ .truth = if (a == .whole) compare(sign, a.whole, b.whole) else compare(sign, a.real, b.real) } };
    if (a == .real) return .{ .value = .{ .real = real(sign, id, a.real, b.real) } };
    const form = numbers.whole(id).?;
    const x = a.whole;
    const y = b.whole;
    const exact = switch (sign) {
        .@"+" => x + y,
        .@"-" => x - y,
        // Two `ulong` can give more than 127 bits. Only the low 64 of them count, and they are right all the same.
        .@"*" => x *% y,
        .@"/" => if (y == 0) return .later else @divTrunc(x, y),
        .@"%" => if (y == 0) return .later else @rem(x, y),
        .@"&" => x & y,
        .@"|" => x | y,
        .@"^" => x ^ y,
        .@"<<", .@">>" => {
            if (y < 0 or y >= form.bits) return .later;
            const count: u7 = @intCast(y);
            return .{ .value = .{ .whole = lowBits(if (sign == .@"<<") x << count else x >> count, form) } };
        },
        else => unreachable,
    };
    return fit(exact, form);
}

/// The same with a `decimal`, in the way in which the running program does it.
fn exactly(sign: Sign, a: decimal.Decimal, b: decimal.Decimal) Result {
    if (compares(sign)) return .{ .value = .{ .truth = compare(sign, decimal.difference(a, b), 0) } };
    if ((sign == .@"/" or sign == .@"%") and decimal.isZero(b)) return .later;
    const found = switch (sign) {
        .@"+" => decimal.add(a, b),
        .@"-" => decimal.subtract(a, b),
        .@"*" => decimal.multiply(a, b),
        .@"/" => decimal.divide(a, b),
        .@"%" => decimal.remainder(a, b),
        else => unreachable,
    };
    return if (found) |value| .{ .value = .{ .decimal = value } } else .too_large;
}

fn compare(sign: Sign, a: anytype, b: @TypeOf(a)) bool {
    return switch (sign) {
        .@"==" => a == b,
        .@"!=" => a != b,
        .@"<" => a < b,
        .@">" => a > b,
        .@"<=" => a <= b,
        .@">=" => a >= b,
        else => unreachable,
    };
}

/// Whether an operator compares two numbers, and so gives a `bool`.
pub fn compares(sign: Sign) bool {
    return switch (sign) {
        .@"==", .@"!=", .@"<", .@">", .@"<=", .@">=" => true,
        else => false,
    };
}

fn real(sign: Sign, id: Type, a: f64, b: f64) f64 {
    return rounded(id, switch (sign) {
        .@"+" => a + b,
        .@"-" => a - b,
        .@"*" => a * b,
        .@"/" => a / b,
        // `@rem` needs a right side that is not 0. The processor gives "no number" for it.
        .@"%" => if (b == 0 or std.math.isNan(b)) std.math.nan(f64) else @rem(a, b),
        else => unreachable,
    });
}

/// A number with a point, as its type can hold it.
fn rounded(id: Type, value: f64) f64 {
    return if (id == .float) @as(f32, @floatCast(value)) else value;
}

/// Whether `a <sign> b` wraps around in a type without a sign, so that the result is another number than on paper.
pub fn wraps(sign: Sign, id: Type, a: Value, b: Value) bool {
    if (a != .whole) return false;
    const form = numbers.whole(id).?;
    if (form.has_sign) return false;
    const exact = switch (sign) {
        .@"+" => a.whole + b.whole,
        .@"-" => a.whole - b.whole,
        .@"*" => std.math.mul(i128, a.whole, b.whole) catch return true,
        else => return false,
    };
    return exact < 0 or exact > numbers.largest(form);
}

/// `-a` or `~a`.
pub fn negative(id: Type, a: Value) Result {
    if (a == .real) return .{ .value = .{ .real = -a.real } };
    if (a == .decimal) return if (decimal.negative(a.decimal)) |value| .{ .value = .{ .decimal = value } } else .too_large;
    return fit(-a.whole, numbers.whole(id).?);
}

pub fn inverted(id: Type, a: Value) Value {
    return .{ .whole = lowBits(~a.whole, numbers.whole(id).?) };
}

/// A result of `+`, `-` or `*`: with a sign it has to fit, and without one it wraps around (V4).
fn fit(exact: i128, form: numbers.Whole) Result {
    if (form.has_sign and (exact < numbers.smallest(form) or exact > numbers.largest(form))) return .too_large;
    return .{ .value = .{ .whole = lowBits(exact, form) } };
}

/// The number that the low bits of `value` stand for in a type.
fn lowBits(value: i128, form: numbers.Whole) i128 {
    const count: u7 = @intCast(128 - @as(u8, form.bits));
    const moved = @as(u128, @bitCast(value)) << count;
    return if (form.has_sign) @as(i128, @bitCast(moved)) >> count else @bitCast(moved >> count);
}

/// `a as <to>` (V6 to V6b). With `whole` to a type that holds it, this is also the conversion that happens by itself.
pub fn convert(a: Value, from: Type, wanted: Type) Result {
    if (a != .whole and a != .real and a != .decimal) return .{ .value = a };
    // The value of a `?long` looks like that of a `long`.
    const to = wanted.withoutQuestion();
    if (to == .decimal) {
        const found = switch (a) {
            .whole => |n| decimal.fromWhole(n),
            // A `float` has other digits than a `double` with the same value.
            .real => |n| (if (from.withoutQuestion() == .float) decimal.fromReal(f32, @floatCast(n)) else decimal.fromReal(f64, n)) orelse return .too_large,
            else => a.decimal,
        };
        return .{ .value = .{ .decimal = found } };
    }
    if (a == .decimal and numbers.isReal(to)) return .{ .value = .{ .real = if (to == .float) decimal.real(f32, a.decimal) else decimal.real(f64, a.decimal) } };
    const form = numbers.whole(to) orelse return .{
        .value = .{
            // A `float` is made of the whole number directly. By way of a `double`, it would be rounded twice.
            .real = if (a == .real) rounded(to, a.real) else if (to == .float) @as(f32, @floatFromInt(a.whole)) else @floatFromInt(a.whole),
        },
    };
    const value = if (a == .whole) a.whole else if (a == .decimal) value: {
        const n = decimal.whole(a.decimal);
        if (n < std.math.minInt(i64) or n > std.math.maxInt(u64)) return .too_large;
        break :value n;
    } else value: {
        // The range of a `long` and a `ulong` together. The comparisons are also false for "no number".
        if (!(@trunc(a.real) >= -0x1p63 and @trunc(a.real) < 0x1p64)) return .too_large;
        break :value @as(i128, @intFromFloat(a.real));
    };
    return fit(value, form);
}

fn expectWhole(wanted: ?i128, result: Result) !void {
    if (wanted) |value| try std.testing.expectEqual(value, result.value.whole) else try std.testing.expect(result != .value);
}

test "V4: numbers with a sign have to fit, and others wrap around" {
    try expectWhole(null, between(.@"+", .int, .{ .whole = 2147483647 }, .{ .whole = 1 }));
    try expectWhole(0, between(.@"+", .byte, .{ .whole = 255 }, .{ .whole = 1 }));
    try expectWhole(4294967295, between(.@"-", .uint, .{ .whole = 5 }, .{ .whole = 6 }));
    const most = std.math.maxInt(u64);
    try expectWhole(1, between(.@"*", .ulong, .{ .whole = most }, .{ .whole = most }));
    try expectWhole(null, between(.@"/", .sbyte, .{ .whole = -128 }, .{ .whole = -1 }));
    try expectWhole(0, between(.@"%", .sbyte, .{ .whole = -128 }, .{ .whole = -1 }));
    try expectWhole(-1, between(.@"%", .int, .{ .whole = -7 }, .{ .whole = 3 }));
    try std.testing.expectEqual(Result.later, between(.@"/", .int, .{ .whole = 1 }, .{ .whole = 0 }));
}

test "V4b: moving bits" {
    try expectWhole(-128, between(.@"<<", .sbyte, .{ .whole = 1 }, .{ .whole = 7 }));
    try expectWhole(254, between(.@"<<", .byte, .{ .whole = 255 }, .{ .whole = 1 }));
    try expectWhole(-1, between(.@">>", .int, .{ .whole = -2 }, .{ .whole = 1 }));
    try std.testing.expectEqual(Result.later, between(.@"<<", .int, .{ .whole = 1 }, .{ .whole = 32 }));
    try std.testing.expectEqual(255, inverted(.byte, .{ .whole = 0 }).whole);
}

test "V6: `as`" {
    try expectWhole(44, convert(.{ .whole = 300 }, .int, .byte));
    try expectWhole(null, convert(.{ .whole = 300 }, .int, .sbyte));
    try expectWhole(-2, convert(.{ .real = -2.9 }, .double, .int));
    try expectWhole(255, convert(.{ .real = -1.5 }, .double, .byte));
    try expectWhole(null, convert(.{ .real = std.math.nan(f64) }, .double, .byte));
    try expectWhole(null, convert(.{ .real = 1e30 }, .double, .ulong));
    try std.testing.expectEqual(1152921642045800448, convert(.{ .whole = 1152921573326323713 }, .int, .float).value.real);
    try std.testing.expectEqual(@as(f64, @as(f32, 0.1)), convert(.{ .real = 0.1 }, .double, .float).value.real);
}

test "V5b to V6b: a `decimal` that is known" {
    const price: Value = .{ .decimal = decimal.read("19.90", true).? };
    const three: Value = .{ .decimal = decimal.read("3", true).? };
    try std.testing.expectEqual(decimal.read("59.70", true).?, between(.@"*", .decimal, price, three).value.decimal);
    try std.testing.expect(between(.@">", .decimal, price, three).value.truth);
    try std.testing.expectEqual(Result.later, between(.@"/", .decimal, price, .{ .decimal = 0 }));
    try std.testing.expectEqual(Result.too_large, between(.@"*", .decimal, .{ .decimal = decimal.read("2e36", true).? }, price));
    try std.testing.expectEqual(19, convert(price, .decimal, .int).value.whole);
    // The same digits come from both types, although the numbers behind them are different.
    try std.testing.expectEqual(decimal.read("0.1", true).?, convert(.{ .real = 0.1 }, .double, .decimal).value.decimal);
    try std.testing.expectEqual(decimal.read("0.1", true).?, convert(.{ .real = @as(f32, 0.1) }, .float, .decimal).value.decimal);
}

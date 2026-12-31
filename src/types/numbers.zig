//! What the number types can hold: their ranges, which of them fits into which, and the smallest one for two of them.
//!
//! Everything that depends on the size or the sign of a number type asks here, from the types up to the machine code, so that the
//! rules V2 and V4a stand in one place. The file knows nothing about programs.

const std = @import("std");
const Type = @import("table.zig").Type;

/// The size in bits, and whether there are negative numbers.
pub const Whole = struct { bits: u8, has_sign: bool };

/// The form of a whole number type, or null for every other type.
pub fn whole(id: Type) ?Whole {
    return switch (id) {
        .sbyte => .{ .bits = 8, .has_sign = true },
        .short => .{ .bits = 16, .has_sign = true },
        .int => .{ .bits = 32, .has_sign = true },
        .long => .{ .bits = 64, .has_sign = true },
        .byte => .{ .bits = 8, .has_sign = false },
        .ushort => .{ .bits = 16, .has_sign = false },
        .uint => .{ .bits = 32, .has_sign = false },
        .ulong => .{ .bits = 64, .has_sign = false },
        .broken, .void, .bool, .float, .double, .decimal, .string, .str, .ptr, _ => null,
    };
}

/// Whether it is a type for numbers with a point that the processor calculates with. A `decimal` is none.
pub fn isReal(id: Type) bool {
    return id == .float or id == .double;
}

pub fn isNumber(id: Type) bool {
    return isReal(id) or whole(id) != null or id == .decimal;
}

/// The smallest number of a whole type. All ranges fit into an `i128`, so that no comparison of two types can go wrong.
pub fn smallest(form: Whole) i128 {
    return if (form.has_sign) -(@as(i128, 1) << @intCast(form.bits - 1)) else 0;
}

pub fn largest(form: Whole) i128 {
    return (@as(i128, 1) << @intCast(form.bits - @intFromBool(form.has_sign))) - 1;
}

/// Whether every value of the number type `from` also exists in `to`, so that it can become one by itself (V2).
pub fn holds(to: Type, from: Type) bool {
    if (to == from) return true;
    if (whole(from)) |inner| {
        if (whole(to)) |outer| return smallest(outer) <= smallest(inner) and largest(inner) <= largest(outer);
        // A `float` has 24 bits for the digits and a `double` 53. What needs more would be rounded.
        const digits = inner.bits - @intFromBool(inner.has_sign);
        return switch (to) {
            .float => digits <= 24,
            .double => digits <= 53,
            .decimal => true,
            else => false,
        };
    }
    return from == .float and to == .double;
}

/// All number types, a smaller one always in front of a larger one.
pub const all = [_]Type{ .sbyte, .byte, .short, .ushort, .int, .uint, .long, .ulong, .float, .double, .decimal };

/// The smallest type that holds both numbers, in which two of them are calculated and compared (V4a). Null if there is none.
pub fn common(a: Type, b: Type) ?Type {
    for (all) |id| if (holds(id, a) and holds(id, b)) {
        // A `long` and a `ulong` would both fit into a `decimal`, but nobody who writes neither of them wants to calculate so slowly.
        return if (id == .decimal and a != .decimal and b != .decimal) null else id;
    };
    return null;
}

test "the ranges of the whole types" {
    try std.testing.expectEqual(-128, smallest(whole(.sbyte).?));
    try std.testing.expectEqual(127, largest(whole(.sbyte).?));
    try std.testing.expectEqual(255, largest(whole(.byte).?));
    try std.testing.expectEqual(std.math.minInt(i64), smallest(whole(.long).?));
    try std.testing.expectEqual(std.math.maxInt(u64), largest(whole(.ulong).?));
}

test "V2 and V4a: which type holds which" {
    try std.testing.expect(holds(.long, .int) and holds(.double, .uint) and holds(.long, .uint) and holds(.float, .ushort));
    try std.testing.expect(!holds(.uint, .int) and !holds(.float, .int) and !holds(.double, .long) and !holds(.long, .ulong) and !holds(.float, .double));
    try std.testing.expectEqual(Type.byte, common(.byte, .byte).?);
    try std.testing.expectEqual(Type.short, common(.byte, .sbyte).?);
    try std.testing.expectEqual(Type.long, common(.int, .uint).?);
    try std.testing.expectEqual(Type.double, common(.float, .int).?);
    try std.testing.expectEqual(null, common(.long, .ulong));
    try std.testing.expectEqual(null, common(.long, .float));
    try std.testing.expectEqual(Type.decimal, common(.ulong, .decimal).?);
    try std.testing.expectEqual(null, common(.double, .decimal));
}

//! Whether a value fits where a type is written (F1a).
//!
//! An argument, a `return`, a variable, a field and an element all ask this question, and all of them get their answer here, so
//! that it is the same everywhere. `checker.zig` is the only one that asks.

const std = @import("std");
const Type = @import("table.zig").Type;
const numbers = @import("numbers.zig");

pub const Answer = enum {
    /// The value can be used as it is.
    same,
    /// It has to be converted first, which happens by itself: every value of its type exists in the other one (V2).
    convert,
    /// Both are numbers, but the conversion could lose something, so that somebody has to write `as` (E0302).
    could_lose,
    /// It would fit, but it can be `undefined`, and no value is allowed to be missing here (E0401).
    can_miss,
    /// It does not fit, and there is no conversion that would happen by itself.
    no,
};

/// Whether a value of the type `from` can stand where `to` is needed.
pub fn fits(from: Type, to: Type) Answer {
    // There is already a message about a broken type, and a second one would only repeat it.
    if (from == .broken or to == .broken) return .same;
    if (from == to) return .same;
    // M11: a `*User` can be used as a `User`, and stays with the one who has it.
    if (from.hasStar() and from.withoutStar() == to) return .same;
    if (from.bare().isObject() and from.bare() == to.bare() and (from.hasStar() or !to.hasStar())) return if (from.hasQuestion() and !to.hasQuestion()) .can_miss else .convert;
    if (from.hasQuestion()) return if (!to.hasQuestion() and fits(from.withoutQuestion(), to) != .no) .can_miss else .no;
    // F1a: an `int` for a `?int`, and also for a `?long`.
    if (to.hasQuestion()) {
        const inner = fits(from, to.withoutQuestion());
        return if (inner == .same) .convert else inner;
    }
    if (from == .str and to == .string) return .convert;
    if (!numbers.isNumber(from) or !numbers.isNumber(to)) return .no;
    return if (numbers.holds(to, from)) .convert else .could_lose;
}

test "a type fits itself, and a broken one everything" {
    try std.testing.expectEqual(Answer.same, fits(.int, .int));
    try std.testing.expectEqual(Answer.no, fits(.void, .int));
    try std.testing.expectEqual(Answer.no, fits(.int, .void));
    try std.testing.expectEqual(Answer.same, fits(.broken, .int));
    try std.testing.expectEqual(Answer.same, fits(.int, .broken));
}

test "V2: a number becomes another type if every value fits" {
    try std.testing.expectEqual(Answer.convert, fits(.int, .long));
    try std.testing.expectEqual(Answer.could_lose, fits(.long, .int));
    try std.testing.expectEqual(Answer.no, fits(.bool, .int));
    try std.testing.expectEqual(Answer.no, fits(.int, .bool));
}

test "F1a and O1: a value for a type with a `?`, and never the other way round" {
    const maybe = Type.int.withQuestion();
    try std.testing.expectEqual(Answer.same, fits(maybe, maybe));
    try std.testing.expectEqual(Answer.convert, fits(.int, maybe));
    try std.testing.expectEqual(Answer.convert, fits(.int, Type.long.withQuestion()));
    try std.testing.expectEqual(Answer.could_lose, fits(.long, maybe));
    try std.testing.expectEqual(Answer.no, fits(.bool, maybe));
    try std.testing.expectEqual(Answer.can_miss, fits(maybe, .int));
    try std.testing.expectEqual(Answer.can_miss, fits(maybe, .long));
    try std.testing.expectEqual(Answer.no, fits(maybe, .bool));
    try std.testing.expectEqual(Answer.no, fits(maybe, Type.long.withQuestion()));
}

test "F1a: a `str` for a `string`, and never the other way round" {
    try std.testing.expectEqual(Answer.convert, fits(.str, .string));
    try std.testing.expectEqual(Answer.convert, fits(.str, Type.string.withQuestion()));
    try std.testing.expectEqual(Answer.no, fits(.string, .str));
    try std.testing.expectEqual(Answer.no, fits(.string, .int));
}

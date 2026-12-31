//! The four traits of the language, `Equal`, `Order`, `Hash` and `Copy`: which type has them, and what an operator or a call does with that (N6 to N8).
//!
//! For a struct, they are traits like any other, and `a == b` is only another way to write `a.equals(b)`. A value has no struct in which such a function could
//! stand. So this file says what a value can do by itself, and `5.equals(6)` becomes the same step as `5 == 6`. Because of that, a generic `sort` for `int` is
//! as fast as one that was written for `int`. Only a hash needs functions, which are in the module `std.traits`.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const declarations = @import("../names/declarations.zig");
const calls = @import("calls.zig");
const checked = @import("checked.zig");
const checking = @import("checker.zig");
const copying = @import("copying.zig");
const enums = @import("enums.zig");
const expressions = @import("expressions.zig");
const numbers = @import("numbers.zig");
const responsible = @import("responsible.zig");
const wants = @import("wants.zig");
const Type = @import("table.zig").Type;

const Checker = checking.Checker;
const Error = error{OutOfMemory};

/// What the traits give, by the names of their functions.
pub const Own = enum { equals, less, hash, copy };

/// A call such as `5.hash()`, on a value of this type.
pub const Call = struct { what: Own, type: Type };

/// Two objects with an operator between them: the function that is called, with the right side as `self` if they are `swapped`, and whether the answer is the
/// opposite of what it gives.
pub const Comparison = struct { function: declarations.FunctionId, swapped: bool, negated: bool };

/// The trait that has this function.
pub fn traitFor(declared: *const declarations.Declarations, what: Own) declarations.Id {
    return switch (what) {
        .equals => declared.language.equal,
        .less => declared.language.order,
        .hash => declared.language.hash,
        .copy => declared.language.copy,
    };
}

/// Whether a type without a `*` or a `?` has one of the four traits by itself. Null if this is not one of them, or if a struct has to say it.
pub fn hasItself(checker: *Checker, kind: Type, trait: declarations.Id) Error!?bool {
    const what = for (std.enums.values(Own)) |one| {
        if (traitFor(checker.declared, one) == trait) break one;
    } else return null;
    if (kind.declaration()) |id| {
        if (what != .copy) return null;
        // While the first types are read, some structs have no fields yet. `typeFor` in `generics.zig` asks again then.
        return checker.structs[id] == null or try copying.can(checker, id);
    }
    return canDo(checker, kind, what);
}

/// The same for a value and one of the functions.
fn canDo(checker: *const Checker, kind: Type, what: Own) bool {
    if (numbers.isNumber(kind) or kind == .decimal or kind.isText()) return true;
    if (what != .equals and what != .hash) return false;
    if (kind.enumeration()) |id| return checker.declared.all[id].kind == .enumeration and !checker.declared.isException(id) and enums.addressIn(checker, id) == null;
    return kind == .bool;
}

/// Finds what `5.hash()` calls. Null if a value of this type has no such function.
pub fn called(checker: *Checker, target: *const tree.Expression, found: Type) Error!?calls.Called {
    const member = target.kind.member;
    const what = std.meta.stringToEnum(Own, member.name.text) orelse return null;
    if (!canDo(checker, found, what)) return null;
    // A copy of a written text is still one.
    if (found == .str and what != .copy and !member.optional) {
        try expressions.convert(checker, member.of, .str, .string);
        return .{ .own = .{ .what = what, .type = .string } };
    }
    return .{ .own = .{ .what = what, .type = found } };
}

pub fn parametersFor(checker: *Checker, one: Call) Error![]const Type {
    return if (one.what == .equals or one.what == .less) checker.arena.dupe(Type, &.{one.type}) else &.{};
}

pub fn resultFor(one: Call) Type {
    return switch (one.what) {
        .equals, .less => .bool,
        .hash => .ulong,
        .copy => one.type,
    };
}

/// The function of the library that makes the hash of a value which is no enum, and the type that it takes.
pub fn hashFor(declared: *const declarations.Declarations, kind: Type) struct { function: declarations.FunctionId, type: Type } {
    const name, const wanted: Type = if (kind == .bool) .{ "hashBool", .bool } else if (kind == .decimal) .{ "hashPrice", .decimal } else if (kind.isText()) .{ "hashText", .string } else if (numbers.isReal(kind)) .{ "hashDouble", .double } else .{ "hashWhole", .ulong };
    const found = declared.offered[declared.modules.traits.?].get(name).?.means.declaration;
    return .{ .function = declared.all[found].kind.function, .type = wanted };
}

/// Checks `a == b` or `a < b` for two objects of the same type (N6, N7). Gives false if there is a message.
pub fn compare(checker: *Checker, at: files.Range, sign: tree.Sign, left: *const tree.Expression, right: *const tree.Expression, a: Type, b: Type) Error!bool {
    const only_same = sign == .@"==" or sign == .@"!=";
    const what: Own = if (only_same) .equals else .less;
    const id = a.bare().declaration() orelse a.bare().enumeration().?;
    const methods = if (checker.structs[id]) |one| one.methods else checker.enums[id].?.methods;
    const function = function: {
        const first = methods.get(@tagName(what)) orelse break :function null;
        const trait = traitFor(checker.declared, what);
        if (checker.declared.isParameter(a)) break :function wants.knownFor(checker, a, first, trait);
        break :function if (try wants.has(checker, a.withoutQuestion(), trait)) first else null;
    } orelse {
        const word = checker.typeText(a.bare());
        const trait = if (only_same) "Equal" else "Order";
        const number: messages.Number = if (only_same) .no_equal else .wrong_operator;
        if (checker.declared.isParameter(a)) {
            try checker.faults.add(number, at, "`{t}` does not work for every `{s}`", .{ sign, word }, try checker.print("add `where {s}: {s}`", .{ word, trait }));
        } else try checker.faults.add(number, at, "`{t}` does not work for {s}", .{ sign, try checker.described(a.bare()) }, try howToCompare(checker, sign, left, right, a.bare(), trait));
        return false;
    };
    for ([_]*const tree.Expression{ left, right }, [_]Type{ a, b }) |side, kind| {
        if (kind.hasQuestion()) {
            try checked.needsValue(checker, side, "`{t}` needs a value on both sides", .{sign});
            return false;
        }
        try responsible.nobodyHas(checker, side, kind);
    }
    // `a > b` is `b < a`, and `a <= b` is the opposite of that (N7a).
    const swapped = sign == .@">" or sign == .@"<=";
    const negated = sign == .@"!=" or sign == .@"<=" or sign == .@">=";
    try checker.comparisons.put(checker.arena, left, .{ .function = function, .swapped = swapped, .negated = negated });
    const first, const second = if (swapped) .{ right, left } else .{ left, right };
    try checked.handed(checker, function, first, &.{@constCast(second)});
    return true;
}

/// What to write in place of a comparison of two objects, with the names of the program.
fn howToCompare(checker: *Checker, sign: tree.Sign, left: *const tree.Expression, right: *const tree.Expression, kind: Type, trait: []const u8) Error![]const u8 {
    const one = checker.structs[kind.declaration().?].?;
    if (one.array != null) return "compare the elements in a loop";
    if (one.trait != null) return "compare what their functions give";
    const own = try checker.print("write `struct {s} impl {s}`, and its function", .{ checker.declared.all[kind.declaration().?].name.text, trait });
    if (one.fields.len == 0) return own;
    const name = one.fields[0].name.text;
    return checker.print("compare the fields that matter, such as `{s}.{s} {t} {s}.{s}`, or {s}", .{ checker.source.slice(left.at), name, sign, checker.source.slice(right.at), name, own });
}

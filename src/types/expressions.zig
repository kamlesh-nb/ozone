//! The type of each value, and its conversion where another number type is needed.
//!
//! `checker.zig` goes through the declarations and statements and calls this file for each value in them, either with
//! `expression`, or with `expect` if the value has to have a certain type. Besides the types, it finds the values that are known
//! while compiling, because a number that is too large (V3) and a comparison that is always the same can only be seen in them.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const constants = @import("constants.zig");
const decimal = @import("../backend/decimal.zig");
const numbers = @import("numbers.zig");
const texts = @import("texts.zig");
const fits = @import("fits.zig").fits;
const Type = @import("table.zig").Type;
const traits = @import("traits.zig");
const own_values = @import("values.zig");
const all_exceptions = @import("all_exceptions.zig");
const checking = @import("checker.zig");
const calls = @import("calls.zig");
const checked = @import("checked.zig");
const responsible = @import("responsible.zig");
const exceptions = @import("exceptions.zig");
const arrays = @import("arrays.zig");
const generics = @import("generics.zig");
const enums = @import("enums.zig");

const Checker = checking.Checker;
const Value = constants.Value;
const Error = error{OutOfMemory};

// ---- A value where it stands ----

/// Checks a value that has to have the type `wanted`, and writes down its conversion if it needs one. `place` and `values` say in a
/// message what needs it.
pub fn expect(checker: *Checker, value: *const tree.Expression, wanted: Type, comptime place: []const u8, values: anytype) Error!void {
    // `undefined` has no type of its own and takes the one of its place.
    if (withoutGroups(value).kind == .missing) {
        if (wanted == .broken) return;
        // Only of a plain value is it useful to know it.
        if (wanted.hasQuestion()) return everywhere(checker, value, wanted, if (wanted.bare().isObject()) null else .missing);
        return checker.faults.add(.other_type, value.at, place ++ " cannot be `undefined`", values, try checker.print("it needs {s}", .{try checker.described(wanted)}));
    }
    if (arrays.literal(value) != null and arrays.behind(checker, wanted) != null) return arrays.expect(checker, value, wanted, place, values);
    // Each branch of an `if` stands where the whole value stands, so it is compared by itself (C3a).
    if (withoutGroups(value).kind == .choice) {
        const choice = withoutGroups(value).kind.choice;
        try condition(checker, choice.condition);
        const ways = checked.ways(checker);
        checker.state = ways.yes;
        try expect(checker, choice.then, wanted, place, values);
        const then = checker.state;
        checker.state = ways.no;
        try expect(checker, choice.otherwise, wanted, place, values);
        checker.state = try then.join(checker.arena, checker.state);
        checker.ways = null;
        return branchTaken(checker, value, wanted);
    }
    // Nothing has to be taken out where it can be missing as well.
    if (wanted.hasQuestion() and try checked.isWhole(checker, value, wanted)) return if (wanted.hasStar()) responsible.handOn(checker, value);
    const own = try expression(checker, value, wanted.withoutQuestion());
    if (try all_exceptions.stands(checker, value, own, wanted)) return;
    const found = try traits.seen(checker, own, wanted);
    if (wanted.hasStar() and !found.hasStar() and found.bare() == wanted.bare()) {
        // A trait that gives a new `Self` is never one of a `*User`, so its `T` lies in its place in every copy, and a new one can go there.
        if (checker.declared.isParameter(found) and calls.makesObject(checker, value)) return;
        return responsible.onlyUsed(checker, value, wanted);
    }
    switch (fits(found, wanted)) {
        .same => if (wanted.hasStar()) try responsible.handOn(checker, value) else if (wanted != .broken) try responsible.nobodyHas(checker, value, own),
        .convert => if (wanted.hasStar()) try responsible.handOn(checker, value) else if (wanted.bare().isObject()) try responsible.nobodyHas(checker, value, own) else try convert(checker, value, found, wanted),
        .could_lose => {
            const help = try checker.print("write `as {s}` behind it, if something may get lost", .{checker.typeText(wanted.withoutQuestion())});
            try checker.faults.add(.could_lose, value.at, place ++ " needs {s}, and this is {s}", values ++ .{ try checker.described(wanted), try checker.described(found) }, help);
        },
        .can_miss => try checked.needsValue(checker, value, place ++ " needs {s}", values ++ .{try checker.described(wanted)}),
        .no => {
            if (try traits.isMissing(checker, value, own, wanted)) return;
            if (wanted.withoutQuestion() == .str and found.withoutQuestion() == .string) return onlyWritten(checker, value, found, wanted, place, values);
            const verb = if (found == .void) "gives" else "is";
            const help = if (found == .void) "a function gives a value if its result is written: `fn f(): int`" else try all_exceptions.helpFor(checker, value, found, wanted);
            try checker.faults.add(.other_type, value.at, place ++ " needs {s}, and this {s} {s}", values ++ .{ try checker.described(wanted), verb, try checker.described(found) }, help);
        },
    }
}

/// Lets a text go to a `str`, if it is known, and reports every other one (E0319).
fn onlyWritten(checker: *Checker, value: *const tree.Expression, found: Type, wanted: Type, comptime place: []const u8, values: anytype) Error!void {
    if (converted(checker, value)) |known| if (known == .text) return convert(checker, value, found, wanted);
    const help = try checker.print("use the type `{s}`", .{checker.typeText(if (wanted.hasQuestion()) Type.string.withQuestion() else .string)});
    try checker.faults.add(.not_written, value.at, place ++ " needs a text that is written in the program, and this one is made while it runs", values, help);
}

/// Writes down the type of an `if` whose branches both have it by now, for each pair of brackets around it as well. If it is known which
/// branch is taken and what its value is, the `if` has that value.
fn branchTaken(checker: *Checker, value: *const tree.Expression, id: Type) Error!void {
    const choice = withoutGroups(value).kind.choice;
    // C3b: otherwise nobody could say whether the object ends with the variable that gets it.
    if (id.isObjectOrMissing() and calls.origin(checker, choice.then).isOther(calls.origin(checker, choice.otherwise))) {
        try checker.faults.add(.new_and_old, value.at, "one branch makes a new object, and the other one names an object that exists", .{}, "write `.copy()` behind the one that exists");
    }
    // What a branch makes ends with it, so that it cannot give a part of that (M1a).
    if (id.isObjectOrMissing()) for ([_]*const tree.Expression{ choice.then, choice.otherwise }) |branch| try responsible.named(checker, branch);
    // Each branch would make an object of its own type, and there is no place that fits all of them.
    if (id.isObjectOrMissing() and traits.isTrait(checker, id)) for ([_]*const tree.Expression{ choice.then, choice.otherwise }) |branch| {
        if (calls.makesObject(checker, branch)) try traits.onlyNamed(checker, branch, id);
    };
    const known: ?Value = known: {
        const yes = checker.known.get(choice.condition) orelse break :known null;
        if (id == .broken) break :known null;
        break :known converted(checker, if (yes.truth) choice.then else choice.otherwise);
    };
    try everywhere(checker, value, id, known);
}

/// Writes down a type for a value and for what stands in each pair of brackets around it.
pub fn everywhere(checker: *Checker, value: *const tree.Expression, id: Type, known: ?Value) Error!void {
    var one = value;
    while (true) {
        _ = checker.conversions.remove(one);
        _ = checker.known.remove(one);
        try checker.expressions.put(checker.arena, one, id);
        if (known) |is_known| try checker.known.put(checker.arena, one, is_known);
        if (one.kind != .group) return;
        one = one.kind.group;
    }
}

/// Checks the condition of an `if`, a loop or a `case` (C1).
pub fn condition(checker: *Checker, value: *const tree.Expression) Error!void {
    const found = try expression(checker, value, null);
    if (found == .bool or found == .broken) return;
    if (found == Type.bool.withQuestion()) {
        try checked.needsValue(checker, value, "a condition is a `bool`", .{});
    } else try checker.faults.add(.not_a_condition, value.at, "a condition is a `bool`, and this is {s}", .{try checker.described(found)}, asCondition(found));
    // Whoever asks for a known value of a condition expects a `bool`.
    _ = checker.known.remove(value);
}

/// What to write where a `bool` is needed.
pub fn asCondition(found: Type) []const u8 {
    if (found.hasQuestion()) return "write what is meant, such as `a != undefined`";
    return if (numbers.isNumber(found)) "write what is meant, such as `n != 0`" else "";
}

/// Writes down that a value becomes a `to` where it stands. The caller knows that every value of its type exists there.
pub fn convert(checker: *Checker, value: *const tree.Expression, from: Type, to: Type) Error!void {
    if (from == to) return;
    if ((numbers.isReal(to.withoutQuestion()) or to.withoutQuestion() == .decimal) and dropsRest(checker, value)) {
        // V2: it would fit, but whoever writes `let d: double = 1 / 2;` does not want a 0.
        const help = if (to.withoutQuestion() == .decimal) "write one of the two numbers with an `m`, or `as decimal` behind it" else "write one of the two numbers with a point, or `as double` behind it";
        return checker.faults.add(.could_lose, value.at, "dividing whole numbers drops the rest, and {s} is needed here", .{try checker.described(to)}, help);
    }
    try checker.conversions.put(checker.arena, value, to);
}

/// Whether a whole number comes from a division, so that its rest is already gone.
fn dropsRest(checker: *const Checker, value: *const tree.Expression) bool {
    const one = withoutGroups(value);
    if (numbers.whole(checker.expressions.get(one) orelse .broken) == null) return false;
    return switch (one.kind) {
        .before => |before| before.sign == .@"-" and dropsRest(checker, before.value),
        .between => |between| switch (between.sign) {
            .@"/" => true,
            .@"+", .@"-", .@"*" => dropsRest(checker, between.left) or dropsRest(checker, between.right),
            else => false,
        },
        .choice => |choice| dropsRest(checker, choice.then) or dropsRest(checker, choice.otherwise),
        else => false,
    };
}

/// The value of an expression where it stands, after its conversion. Null if it is not known while compiling.
pub fn converted(checker: *const Checker, one: *const tree.Expression) ?Value {
    const value = checker.known.get(one) orelse return null;
    const to = checker.conversions.get(one) orelse return value;
    // An exception that stands for any of them is packed while the program runs.
    if (value == .case and all_exceptions.isAny(checker.declared, to)) return null;
    return constants.convert(value, checker.expressions.get(one).?, to).value;
}

// ---- The kinds of values ----

/// Finds the type of an expression and writes it down. `wanted` is the type that its place asks for. Only a number that is written
/// in the program can follow that wish (V1), so the caller has to compare the result.
pub fn expression(checker: *Checker, one: *const tree.Expression, wanted: ?Type) Error!Type {
    // `beside` can read an expression twice, and what the first time has found must not stay.
    _ = checker.conversions.remove(one);
    _ = checker.known.remove(one);
    _ = checker.taken.remove(one);
    const found = try kindOfValue(checker, one, wanted);
    try checker.expressions.put(checker.arena, one, found);
    // Only a condition says something about its two ways, and it has just done so.
    switch (one.kind) {
        .group, .truth => {},
        .before => |before| if (before.sign != .@"!") {
            checker.ways = null;
        },
        .between => |between| if (between.sign != .@"&&" and between.sign != .@"||" and checked.askedFor(one) == null) {
            checker.ways = null;
        },
        else => checker.ways = null,
    }
    return found;
}

/// The type of any value. A chain with a `?.` is missing if an object in it is, so it gets a `?` as a whole. A method that gives nothing is only
/// skipped (O4a).
fn kindOfValue(checker: *Checker, one: *const tree.Expression, wanted: ?Type) Error!Type {
    const is_part = checker.in_chain == one;
    checker.in_chain = null;
    const found = try kindAlone(checker, one, wanted);
    return if (is_part or found == .broken or found == .void or !calls.isChain(one)) found else found.withQuestion();
}

fn kindAlone(checker: *Checker, one: *const tree.Expression, wanted: ?Type) Error!Type {
    switch (one.kind) {
        .number => |digits| return number(checker, one, digits, false, wanted),
        .truth => |yes| {
            try checker.known.put(checker.arena, one, .{ .truth = yes });
            // Nothing ever goes the other way.
            checker.ways = if (yes) .{ .yes = checker.state, .no = .nowhere } else .{ .yes = .nowhere, .no = checker.state };
            return .bool;
        },
        .character => |source| return number(checker, one, try texts.character(checker.arena, source), false, wanted),
        .text => |source| {
            try checker.known.put(checker.arena, one, .{ .text = try texts.bytes(checker.arena, source) });
            return if (wanted == .str) .str else .string;
        },
        .template => return texts.template(checker, one, wanted),
        .element => return arrays.element(checker, one),
        .group => |inner| {
            const found = try expression(checker, inner, wanted);
            if (checker.known.get(inner)) |value| try checker.known.put(checker.arena, one, value);
            return found;
        },
        // `Box<int>` or `first<int>`, with nothing behind it that would use it.
        .with_types => {
            try generics.settle(checker, one);
            if (checker.meanings.names.contains(one)) {
                try checker.faults.add(.other_type, one.at, "`{s}` is a type, and a value is needed here", .{checker.source.slice(one.at)}, "write what makes a value of it behind it, such as `(..)`");
            } else if (checker.meanings.typed.get(one)) |typed| if (typed.declaration == null or checker.declared.all[typed.declaration.?].kind == .function) {
                try checker.faults.add(.other_type, one.at, "`{s}` is a function, and a value is needed here", .{checker.source.slice(one.at)}, "write `(..)` behind it to call it");
            };
            return .broken;
        },
        .name => {
            const found: Type, const value: ?Value = switch (checker.meanings.names.get(one) orelse return .broken) {
                .variable => |id| .{ checker.variables[id], checker.fixed[id] },
                .declaration => |id| found: {
                    if (checker.declared.all[id].kind == .structure) {
                        const name = checker.declared.all[id].name.text;
                        const help = if (checker.structs[id].?.init != null) try checker.print("write `{s}(..)` to make an object", .{name}) else try checker.print("write `{s} {{ .. }}` to make an object", .{name});
                        try checker.faults.add(.other_type, one.at, "`{s}` is a type, and a value is needed here", .{name}, help);
                        return .broken;
                    }
                    if (checker.declared.all[id].kind == .trait) {
                        try checker.faults.add(.other_type, one.at, "`{s}` is a trait, and a value is needed here", .{checker.declared.all[id].name.text}, "write an object of a struct that has it");
                        return .broken;
                    }
                    if (checker.declared.all[id].kind == .enumeration) {
                        const name = checker.declared.all[id].name.text;
                        try checker.faults.add(.other_type, one.at, "`{s}` is a type, and a value is needed here", .{name}, try checker.print("write one of its cases, such as `{s}.{s}`", .{ name, checker.enums[id].?.cases[0].name.text }));
                        return .broken;
                    }
                    const constant = try checker.constant(id);
                    break :found .{ constant.type, constant.value };
                },
            };
            if (value) |is_known| try checker.known.put(checker.arena, one, is_known);
            return checked.typeHere(checker, one, found);
        },
        .before => |before| return if (before.sign == .@"try") exceptions.passOn(checker, one, before.value, wanted) else signBefore(checker, one, before.sign, before.value, wanted),
        .between => |between| {
            if (checked.askedFor(one)) |value| return checked.ask(checker, one, value);
            const found = try calculate(checker, one.at, between.sign, between.left, between.right, wanted);
            return knownResult(checker, one, found);
        },
        .choice => |choice| {
            try condition(checker, choice.condition);
            const ways = checked.ways(checker);
            var a, var b = try bothSides(checker, .@"+", choice.then, choice.otherwise, wanted, ways);
            // C3a: a written number also takes a type with a `?`.
            for ([_]*const tree.Expression{ choice.then, choice.otherwise }, [_]*Type{ &a, &b }, [_]Type{ b, a }) |branch, own, other| {
                if (!other.hasQuestion() or open(branch) == .no or fits(own.*, other) != .convert) continue;
                try convert(checker, branch, own.*, other);
                own.* = other;
            }
            if (a.hasStar() or b.hasStar()) {
                const makes = calls.makesObject(checker, choice.then);
                if (a.withoutStar() == b.withoutStar() and makes != calls.makesObject(checker, choice.otherwise)) {
                    const help = try checker.print("write the type `*{s}` in front of it, if both are handed on here", .{checker.typeText(a.withoutStar())});
                    try checker.faults.add(.new_and_old, one.at, "one branch makes a new object, and the other one names an object that exists", .{}, help);
                    return .broken;
                }
                // M10a: where nobody wants a `*User`, one that exists is only used.
                if (!makes) a, b = .{ a.withoutStar(), b.withoutStar() };
            }
            if (a != b and a != .broken and b != .broken) {
                try checker.faults.add(.different_branches, one.at, "one branch is {s} and the other one {s}", .{ try checker.described(a), try checker.described(b) }, "convert one of them, or write the type that is wanted");
            }
            const id: Type = if (a == b) a else .broken;
            try branchTaken(checker, one, id);
            return id;
        },
        .cast => |cast| return castTo(checker, one, cast.value, try arrays.written(checker, cast.type)),
        .call => |call| return calls.result(checker, one, call.function, call.arguments),
        .fields => |fields| return calls.make(checker, one, fields.values),
        .make => |made| return calls.makeNew(checker, one, made.type, made.content),
        .member => |member| return checked.typeHere(checker, one, try calls.field(checker, one, member.of, member.name)),
        .array, .filled => {
            const id = wanted orelse .broken;
            if (arrays.behind(checker, id) == null) return arrays.infer(checker, one);
            try arrays.expect(checker, one, id, "this", .{});
            return id.bare();
        },
        .fallback => return checked.fallback(checker, one, wanted),
        .caught => return exceptions.caught(checker, one, wanted),
        .missing => {
            try checker.faults.add(.type_not_known, one.at, "the type of `undefined` is not known here", .{}, "write it after the name, such as `let a: ?int = undefined;`");
            return .broken;
        },
        // `@exceptionTrace(self)`, which only the library can write.
        .attribute => |attribute| {
            for (attribute.arguments) |argument| _ = try expression(checker, argument, null);
            return .string;
        },
        // `scopes.zig` has a message about one that goes to C, which is the only place for it so far.
        .closure => return .broken,
        // `scopes.zig` has named the others as not built.
        else => unreachable,
    }
}

// ---- Written numbers ----

/// The type of a number that is written in the program: the wanted one, or else `int` or `double` (V1). A `-` in front of it belongs
/// to it here, because `-128` fits into a `sbyte` and `128` does not.
fn number(checker: *Checker, one: *const tree.Expression, digits: []const u8, is_negative: bool, wanted: ?Type) Error!Type {
    const id = openType(kindWritten(digits), wanted);
    const value: ?Value = value: {
        if (id == .decimal) {
            // The smallest number is further away from 0 by one than the largest, so the sign is read with the digits.
            const signed = if (is_negative) try checker.print("-{s}", .{digits}) else digits;
            break :value .{ .decimal = decimal.read(signed, true) orelse break :value null };
        }
        if (!isWhole(digits)) {
            const real = try pointValue(checker.arena, digits, id);
            break :value if (std.math.isInf(real)) null else .{ .real = if (is_negative) -real else real };
        }
        const size: i128 = numberValue(digits) orelse break :value null;
        const exact = if (is_negative) -size else size;
        if (numbers.whole(id)) |form| break :value if (exact < numbers.smallest(form) or exact > numbers.largest(form)) null else .{ .whole = exact };
        const real = constants.convert(.{ .whole = exact }, .long, id).value.real;
        // `16777217` does not exist as a `float`, and nobody expects another number than the one that is written.
        break :value if (@as(i128, @intFromFloat(real)) == exact) .{ .real = real } else null;
    };
    if (value) |fitting| {
        try checker.known.put(checker.arena, one, fitting);
        return id;
    }
    const help = if (numbers.whole(id)) |form| help: {
        if (is_negative) break :help try checker.print("the smallest `{s}` is {d}", .{ checker.typeText(id), numbers.smallest(form) });
        break :help try checker.print("the largest `{s}` is {d}", .{ checker.typeText(id), numbers.largest(form) });
    } else if (id == .decimal) "it has room for 36 digits" else "use a larger type, or a number with fewer digits";
    try checker.faults.add(.number_too_large, one.at, "{s}{s} does not fit into {s}", .{ if (is_negative) "-" else "", digits, try checker.described(id) }, help);
    return .broken;
}

fn rangeText(checker: *Checker, id: Type, form: numbers.Whole) Error![]const u8 {
    return checker.print("{s} goes from {d} to {d}", .{ try checker.described(id), numbers.smallest(form), numbers.largest(form) });
}

/// Whether an expression consists only of written numbers, so that its type can follow its place: `real` if one of them has a point, and `exact` if one ends
/// with an `m`. All of them are a `decimal` then, wherever they stand.
pub const Open = enum {
    no,
    whole,
    real,
    exact,

    pub fn with(a: Open, b: Open) Open {
        return @enumFromInt(@max(@intFromEnum(a), @intFromEnum(b)));
    }

    /// The type if nothing around it asks for one (V1).
    pub fn plain(kind: Open) Type {
        return switch (kind) {
            .exact => .decimal,
            .real => .double,
            else => .int,
        };
    }
};

/// What a single number is, from the way in which it is written.
pub fn kindWritten(digits: []const u8) Open {
    if (std.mem.endsWith(u8, digits, "m")) return .exact;
    return if (isWhole(digits)) .whole else .real;
}

pub fn open(one: *const tree.Expression) Open {
    return switch (one.kind) {
        .number => |digits| kindWritten(digits),
        .character => .whole,
        .group => |inner| open(inner),
        .before => |before| if (before.sign == .@"-" or before.sign == .@"~") open(before.value) else .no,
        .between => |between| {
            if (constants.compares(between.sign) or between.sign == .@"&&" or between.sign == .@"||") return .no;
            const left = open(between.left);
            if (left == .no) return .no;
            const right = open(between.right);
            if (right == .no) return .no;
            return left.with(right);
        },
        else => .no,
    };
}

/// The type that written numbers get, if their place asks for `wanted`.
fn openType(kind: Open, wanted: ?Type) Type {
    const id = wanted orelse .broken;
    const can_be = switch (kind) {
        .exact => id == .decimal,
        .real => numbers.isReal(id) or id == .decimal,
        else => numbers.isNumber(id),
    };
    return if (can_be) id else kind.plain();
}

/// The type of a value that stands beside one with the type `other`. If it consists of written numbers and fits, it gets that type
/// (V1a), and otherwise the one that it would have alone. To find out, it is tried, and the messages of the trial are forgotten.
pub fn beside(checker: *Checker, one: *const tree.Expression, other: Type) Error!Type {
    if (other.withoutQuestion() == .str and withoutGroups(one).kind == .text) return expression(checker, one, .str);
    if (open(one) == .no or !numbers.isNumber(other)) return expression(checker, one, null);
    const before = checker.faults.items.items.len;
    const found = try expression(checker, one, other);
    if (found == other and checker.faults.items.items.len == before) return found;
    checker.faults.items.items.len = before;
    return expression(checker, one, null);
}

/// The type of a value behind a `??` or a `catch`, in front of which stands one with the type `other`. An `if` with nothing but written values in its branches
/// gets that type as well, as it would in a place with that type (C3a, fault 57).
pub fn behind(checker: *Checker, one: *const tree.Expression, other: Type) Error!Type {
    if (withoutGroups(one).kind != .choice or !isWritten(one)) return beside(checker, one, other);
    const before = checker.faults.items.items.len;
    const state = checker.state;
    try expect(checker, one, other, "the value", .{});
    if (checker.faults.items.items.len == before) return other;
    checker.faults.items.items.len = before;
    checker.state = state;
    return expression(checker, one, null);
}

fn isWritten(one: *const tree.Expression) bool {
    const inner = withoutGroups(one);
    return switch (inner.kind) {
        .text => true,
        .choice => |choice| isWritten(choice.then) and isWritten(choice.otherwise),
        else => open(inner) != .no,
    };
}

// ---- Operators ----

fn signBefore(checker: *Checker, one: *const tree.Expression, sign: tree.Before, value: *const tree.Expression, wanted: ?Type) Error!Type {
    const inner = withoutGroups(value);
    if (sign == .@"-" and inner.kind == .number) return number(checker, one, inner.kind.number, true, wanted);
    // The bits of a number with a point mean nothing, so `~1` stays an `int` in front of a `double`.
    const wish = if (sign == .@"-" or numbers.whole(wanted orelse .broken) != null) wanted else null;
    const found = try expression(checker, value, wish);
    if (found == .broken) return .broken;
    if (sign == .@"!") {
        const ways = checked.ways(checker);
        checker.ways = .{ .yes = ways.no, .no = ways.yes };
    }
    if (found.hasQuestion()) {
        try checked.needsValue(checker, value, "`{t}` needs a value", .{sign});
        return if (sign == .@"!") .bool else .broken;
    }
    const form = numbers.whole(found);
    const works = switch (sign) {
        .@"-" => numbers.isReal(found) or found == .decimal or (form != null and form.?.has_sign),
        .@"~" => form != null,
        .@"!" => found == .bool,
        else => unreachable,
    };
    if (!works) {
        const help = switch (sign) {
            .@"-" => if (form != null) try checker.print("{s} has no sign; convert it first, such as with `as long`", .{try checker.described(found)}) else "it works with numbers",
            .@"~" => "it works with whole numbers",
            else => if (numbers.isNumber(found)) "it works with a `bool`; write what is meant, such as `n == 0`" else "it works with a `bool`",
        };
        try checker.faults.add(.wrong_operator, one.at, "`{t}` does not work with {s}", .{ sign, try checker.described(found) }, help);
        return if (sign == .@"!") .bool else .broken;
    }
    const a = checker.known.get(value) orelse return found;
    const result: constants.Result = switch (sign) {
        .@"-" => constants.negative(found, a),
        .@"~" => .{ .value = constants.inverted(found, a) },
        else => .{ .value = .{ .truth = !a.truth } },
    };
    return remember(checker, one, found, result);
}

/// Checks both sides of an operator, writes down their conversions, and returns the type of the result. It is also used for `a += b`,
/// where there is no expression for the whole calculation (V4d).
fn calculate(checker: *Checker, at: files.Range, sign: tree.Sign, left: *const tree.Expression, right: *const tree.Expression, wanted: ?Type) Error!Type {
    switch (sign) {
        .@"&&", .@"||" => return checked.both(checker, sign, left, right),
        .@"<<", .@">>" => {
            // V4b: only the left side decides about the type.
            const found = try expression(checker, left, if (numbers.whole(wanted orelse .broken) != null) wanted else null);
            const count = try expression(checker, right, null);
            if (found == .broken or count == .broken) return found;
            if (try isMissing(checker, sign, left, found, right, count)) return .broken;
            if (numbers.whole(found) != null and numbers.whole(count) != null) return found;
            return wrongOperator(checker, at, sign, found, count, "it works with whole numbers");
        },
        else => {},
    }
    const compares = constants.compares(sign);
    const broken: Type = if (compares) .bool else .broken;
    const a, const b = try bothSides(checker, sign, left, right, wanted, null);
    if (a == .broken or b == .broken) return broken;
    if (compares and a.bare() == b.bare() and (a.bare().isObject() or checker.declared.isParameter(a))) {
        return if (try own_values.compare(checker, at, sign, left, right, a, b)) .bool else broken;
    }
    if (a.bare() == b.bare() and checker.declared.isParameter(a)) {
        const help = "nobody knows its type here, so it can only be stored, passed on and returned";
        try checker.faults.add(.wrong_operator, at, "`{t}` does not work for every `{s}`", .{ sign, checker.typeText(a.bare()) }, help);
        return broken;
    }
    if (try isMissing(checker, sign, left, a, right, b)) return broken;
    if (a.isText() or b.isText()) return texts.calculate(checker, at, sign, left, a, right, b);
    if (a == b and (sign == .@"==" or sign == .@"!=")) if (a.enumeration()) |id| {
        const carried = enums.addressIn(checker, id) orelse return .bool;
        _ = try wrongOperator(checker, at, sign, a, b, try checker.print("{s}; or write a `switch`", .{try enums.whyAddress(checker, carried, "Equal")}));
        return broken;
    };
    if (a == .bool and b == .bool and (sign == .@"==" or sign == .@"!=")) return .bool;
    if (!numbers.isNumber(a) or !numbers.isNumber(b)) {
        _ = try wrongOperator(checker, at, sign, a, b, "");
        return broken;
    }
    const only_whole = sign == .@"&" or sign == .@"|" or sign == .@"^";
    if (only_whole and (numbers.whole(a) == null or numbers.whole(b) == null)) return wrongOperator(checker, at, sign, a, b, "it works with whole numbers");
    const id = numbers.common(a, b) orelse {
        _ = try wrongOperator(checker, at, sign, a, b, "no type holds every value of both; convert one of them with `as`");
        return broken;
    };
    try convert(checker, left, a, id);
    try convert(checker, right, b, id);
    if (!compares) return id;
    try alwaysTheSame(checker, at, sign, left, a, right, b);
    return .bool;
}

/// Reports each side of an operator that can be missing (O2a).
fn isMissing(checker: *Checker, sign: tree.Sign, left: *const tree.Expression, a: Type, right: *const tree.Expression, b: Type) Error!bool {
    for ([_]*const tree.Expression{ left, right }, [_]Type{ a, b }) |side, found| {
        if (found.hasQuestion()) try checked.needsValue(checker, side, "`{t}` needs a value on both sides", .{sign});
    }
    return a.hasQuestion() or b.hasQuestion();
}

/// The types of two values side by side, where written numbers follow the other side (V1a), or `wanted` if both consist of them. For the
/// branches of an `if`, `ways` says what is known in each of them.
fn bothSides(checker: *Checker, sign: tree.Sign, left: *const tree.Expression, right: *const tree.Expression, wanted: ?Type, ways: ?checked.Ways) Error!struct { Type, Type } {
    if (ways) |both| checker.state = if (open(left) != .no) both.no else both.yes;
    const left_open = open(left);
    const right_open = open(right);
    if (left_open != .no and right_open != .no) {
        if (ways) |both| checker.state = try both.yes.join(checker.arena, both.no);
        const kind = left_open.with(right_open);
        const asked = openType(kind, if (constants.compares(sign)) null else wanted);
        // Only `+`, `-` and `*` give the same with a point. `1 / 2` stays a division of whole numbers (V2).
        const same = sign == .@"+" or sign == .@"-" or sign == .@"*" or kind != .whole;
        const id = if (same or numbers.whole(asked) != null) asked else .int;
        return .{ try expression(checker, left, id), try expression(checker, right, id) };
    }
    if (left_open != .no) {
        const b = try expression(checker, right, null);
        const a = try beside(checker, left, b);
        if (ways) |both| checker.state = try both.yes.join(checker.arena, checker.state);
        return .{ a, b };
    }
    const a = try expression(checker, left, null);
    const then = checker.state;
    if (ways) |both| checker.state = both.no;
    const b = try beside(checker, right, a);
    if (ways != null) checker.state = try then.join(checker.arena, checker.state);
    return .{ a, b };
}

/// Checks the two ends of `a..b`, and returns the type in which the loop counts (C8a).
pub fn range(checker: *Checker, at: files.Range, from: *const tree.Expression, until: *const tree.Expression) Error!Type {
    const a, const b = try bothSides(checker, .@"<", from, until, null, null);
    if (a == .broken or b == .broken) return .broken;
    for ([_]*const tree.Expression{ from, until }, [_]Type{ a, b }) |one, id| if (id.hasQuestion()) {
        try checked.needsValue(checker, one, "a loop counts with numbers", .{});
        return .broken;
    };
    // In `0..1.5`, the `0` is a `double` only because of the other side, so it is not the one to name.
    for ([_]*const tree.Expression{ from, until }, [_]Type{ a, b }) |one, id| if (numbers.whole(id) == null and open(one) != .whole) {
        try checker.faults.add(.wrong_operator, one.at, "a loop counts with whole numbers, and this is {s}", .{try checker.described(id)}, "");
        return .broken;
    };
    const id = numbers.common(a, b) orelse {
        try checker.faults.add(.wrong_operator, at, "a loop cannot count from {s} to {s}", .{ try checker.described(a), try checker.described(b) }, "no type holds every value of both; convert one of them with `as`");
        return .broken;
    };
    try convert(checker, from, a, id);
    try convert(checker, until, b, id);
    return id;
}

fn wrongOperator(checker: *Checker, at: files.Range, sign: tree.Sign, a: Type, b: Type, help: []const u8) Error!Type {
    if (a == b) {
        try checker.faults.add(.wrong_operator, at, "`{t}` does not work with {s}", .{ sign, try checker.described(a) }, help);
    } else {
        try checker.faults.add(.wrong_operator, at, "`{t}` does not work with {s} and {s}", .{ sign, try checker.described(a), try checker.described(b) }, help);
    }
    return .broken;
}

/// Reports a comparison whose result follows from the range of a type, such as `b < 300` for a `byte` (E0310). If both values are
/// known, nothing is wrong: `LIMIT > 5` asks how somebody has set a constant.
fn alwaysTheSame(checker: *Checker, at: files.Range, sign: tree.Sign, left: *const tree.Expression, a: Type, right: *const tree.Expression, b: Type) Error!void {
    const x = checker.known.get(left);
    const y = checker.known.get(right);
    if ((x == null) == (y == null)) return;
    const id = if (x == null) a else b;
    const form = numbers.whole(id) orelse return;
    const value = x orelse y.?;
    if (value != .whole) return;
    const smallest: Value = .{ .whole = numbers.smallest(form) };
    const largest: Value = .{ .whole = numbers.largest(form) };
    // With `==`, both ends can say "no" although a number between them says "yes".
    if ((sign == .@"==" or sign == .@"!=") and value.whole >= smallest.whole and value.whole <= largest.whole) return;
    const first = if (x == null) constants.between(sign, id, smallest, value) else constants.between(sign, id, value, smallest);
    const last = if (x == null) constants.between(sign, id, largest, value) else constants.between(sign, id, value, largest);
    if (first.value.truth != last.value.truth) return;
    try checker.faults.add(.always_the_same, at, "this comparison always gives `{}`", .{first.value.truth}, try rangeText(checker, id, form));
}

/// Calculates an operator whose sides are both known.
fn knownResult(checker: *Checker, one: *const tree.Expression, found: Type) Error!Type {
    const between = one.kind.between;
    if (found == .broken) return found;
    const a = converted(checker, between.left) orelse return found;
    const b = converted(checker, between.right) orelse return found;
    // After a message about one side, the two can still be different.
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return found;
    // Anything but `==` and `!=` has a message already.
    if (a == .case) return if (between.sign == .@"==" or between.sign == .@"!=") remember(checker, one, found, .{ .value = .{ .truth = (a.case == b.case) == (between.sign == .@"==") } }) else found;
    if (a == .text) return remember(checker, one, found, .{ .value = try texts.known(checker.arena, between.sign, a.text, b.text) });
    const id = checker.conversions.get(between.left) orelse checker.expressions.get(between.left).?;
    // Without a sign, a result wraps around, as a hash needs it. With written numbers alone, nobody can want that.
    if (open(one) != .no and constants.wraps(between.sign, id, a, b)) return remember(checker, one, found, .too_large);
    return remember(checker, one, found, constants.between(between.sign, id, a, b));
}

/// Keeps a result that is known, or reports that it does not fit (V3). If the program would stop for another reason, it is allowed to.
fn remember(checker: *Checker, one: *const tree.Expression, found: Type, result: constants.Result) Error!Type {
    switch (result) {
        .value => |value| try checker.known.put(checker.arena, one, value),
        .later => {},
        .too_large => {
            var text: std.Io.Writer.Allocating = .init(checker.arena);
            describeCalculation(checker, one, &text.writer) catch return error.OutOfMemory;
            const help = if (numbers.whole(found)) |form| try rangeText(checker, found, form) else "";
            try checker.faults.add(.number_too_large, one.at, "{s} does not fit into {s}", .{ text.written(), try checker.described(found) }, help);
            return .broken;
        },
    }
    return found;
}

/// Writes a calculation with its values, such as `2147483647 + 1` for `LIMIT + 1`.
fn describeCalculation(checker: *const Checker, one: *const tree.Expression, out: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (one.kind) {
        .between => |between| {
            try converted(checker, between.left).?.write(out);
            try out.print(" {t} ", .{between.sign});
            try converted(checker, between.right).?.write(out);
        },
        .before => |before| {
            try out.print("{t}(", .{before.sign});
            try checker.known.get(before.value).?.write(out);
            try out.writeAll(")");
        },
        .cast => |cast| try checker.known.get(cast.value).?.write(out),
        else => unreachable,
    }
}

/// Checks `a += b` and its like (V4d). `needed` is the type of `a`.
pub fn change(checker: *Checker, at: files.Range, one: tree.Assignment, needed: Type) Error!void {
    // What is wrong with `a` has been said when its type was asked for, and `calculate` would say it again (fault 46).
    if (needed == .broken) {
        _ = try expression(checker, one.value, null);
        return;
    }
    const found = try calculate(checker, at, one.sign, one.target, one.value, null);
    // A `bool` can only come from a fault in the calculation, as no such sign compares.
    if (found == .broken or found == needed) return;
    const name = checker.source.slice(one.target.at);
    if (needed == .str) return checker.faults.add(.not_written, at, "`{s}` needs a text that is written in the program, and `{t}` makes another one", .{ name, one.sign }, "use the type `string`");
    const value = withoutGroups(one.value);
    const is_short = value.kind == .name or value.kind == .number or value.kind == .call;
    const text = checker.source.slice(one.value.at);
    const help = try checker.print("write `{s} {t}= {s}{s}{s} as {s}`, if something may get lost", .{ name, one.sign, if (is_short) "" else "(", text, if (is_short) "" else ")", checker.typeText(needed) });
    try checker.faults.add(.could_lose, one.value.at, "`{s}` is {s}, and with this value the result is {s}", .{ name, try checker.described(needed), try checker.described(found) }, help);
}

/// `a as int` (V6). It works between all number types.
fn castTo(checker: *Checker, one: *const tree.Expression, value: *const tree.Expression, to: Type) Error!Type {
    // `5000000000 as long` is right, although the number alone would be too large for an `int`.
    const from = try beside(checker, value, to);
    // Without knowing what it comes from, nobody can say whether `as Square` gives a `Square` or a `?Square`.
    if (from == .broken) return if (to.isObject()) .broken else to;
    if (to == .broken) return to;
    if (from.hasQuestion() and !to.hasQuestion()) {
        try checked.needsValue(checker, value, "`as` needs a value", .{});
        return if (traits.isTrait(checker, from) or all_exceptions.isAny(checker.declared, from)) .broken else to;
    }
    for ([_]Type{ from, to }) |kind| if (checker.declared.isParameter(kind)) {
        try checker.faults.add(.cannot_convert, one.at, "{s} cannot become {s}", .{ try checker.described(from), try checker.described(to) }, try checker.print("nobody knows here what a `{s}` is", .{checker.typeText(kind.bare())}));
        return .broken;
    };
    if (try all_exceptions.cast(checker, one, from, to)) |found| return found;
    if (try traits.cast(checker, one, from, to)) |found| {
        if (found != .broken) try responsible.nobodyHas(checker, value, from);
        return found;
    }
    // FF7: from an object to its address, and from an address to the object that lies there. Nobody can check the second one.
    if (to == .ptr and from.bare().isObject()) {
        try responsible.nobodyHas(checker, value, from);
        return to;
    }
    if (from == .ptr and to.isObject()) return to;
    if (!(numbers.isNumber(from) and numbers.isNumber(to)) and !(from == .bool and to == .bool)) {
        const help = if (from == to) "remove the `as`" else if (from == .bool) "write what is meant, such as `if (ready) 1 else 0`" else if (to == .bool) "write what is meant, such as `n != 0`" else if (to.hasQuestion()) "remove the `as`; a value fits a type with a `?` by itself" else "";
        try checker.faults.add(.cannot_convert, one.at, "{s} cannot become {s}", .{ try checker.described(from), try checker.described(to) }, help);
        return if (to == .void) .broken else to;
    }
    const known = checker.known.get(value) orelse return to;
    return remember(checker, one, to, constants.convert(known, from, to));
}

// ---- The text of a value ----

/// The expression inside of any number of brackets.
pub fn withoutGroups(one: *const tree.Expression) *const tree.Expression {
    var inner = one;
    while (inner.kind == .group) inner = inner.kind.group;
    return inner;
}

/// Whether a number is written without a point and an exponent. In `0xe5`, the `e` is a digit.
fn isWhole(digits: []const u8) bool {
    return std.mem.startsWith(u8, digits, "0x") or std.mem.indexOfAny(u8, digits, ".eE") == null;
}

/// The value of a whole number as it is written, or null if it is larger than any type of the language. The lexer has already
/// made sure that only digits and `_` stand in it.
pub fn numberValue(digits: []const u8) ?u64 {
    const base: u8 = if (std.mem.startsWith(u8, digits, "0x")) 16 else if (std.mem.startsWith(u8, digits, "0b")) 2 else 10;
    var value: u64 = 0;
    for (if (base == 10) digits else digits[2..]) |digit| {
        if (digit == '_') continue;
        const next = std.fmt.charToDigit(digit, base) catch unreachable;
        value = std.math.mul(u64, value, base) catch return null;
        value = std.math.add(u64, value, next) catch return null;
    }
    return value;
}

/// The value of a number with a point, as `id` holds it: the nearest `float` or `double`.
fn pointValue(arena: std.mem.Allocator, digits: []const u8, id: Type) Error!f64 {
    const plain = try arena.alloc(u8, digits.len);
    const text = plain[0 .. digits.len - std.mem.replace(u8, digits, "_", "", plain)];
    // Going over a `double` to a `float` would round twice, and could give a neighbour of the nearest one.
    if (id == .float) return std.fmt.parseFloat(f32, text) catch unreachable;
    return std.fmt.parseFloat(f64, text) catch unreachable;
}

test "the value of a number in all its forms" {
    try std.testing.expectEqual(1_000, numberValue("1_000").?);
    try std.testing.expectEqual(255, numberValue("0xfF").?);
    try std.testing.expectEqual(5, numberValue("0b1_01").?);
    try std.testing.expectEqual(7, numberValue("007").?);
    try std.testing.expectEqual(std.math.maxInt(u64), numberValue("18446744073709551615").?);
    try std.testing.expectEqual(null, numberValue("18446744073709551616"));
    try std.testing.expect(isWhole("0xe5") and !isWhole("1e5") and !isWhole("0.5"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(1000.25, try pointValue(arena.allocator(), "1_000.2_5", .double));
    try std.testing.expectEqual(@as(f64, @as(f32, 0.1)), try pointValue(arena.allocator(), "0.1", .float));
}

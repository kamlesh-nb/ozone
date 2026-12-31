//! Which variables and fields have been checked for `undefined`, and so have a value for certain (C2, O5, O5a).
//!
//! In `if (age != undefined) { .. }`, the type of `age` is `?int` in front of the brackets and `int` between them. A type therefore depends on
//! the way that leads to a place, and the checker keeps a `State` with everything that has been checked on its way. This file has the
//! states, what a condition and an assignment do with them, and `??`, which is a check and a value in one.
//!
//! For a variable, the answer is exact. An object can also change under another name, and the checker does not follow names. So it takes
//! the obvious cases from `changing.zig` and relies on the check for the rest, and `checks/missing.zig` makes sure in the steps that it could.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const scopes = @import("../names/scopes.zig");
const declarations = @import("../names/declarations.zig");
const expressions = @import("expressions.zig");
const constants = @import("constants.zig");
const changing = @import("changing.zig");
const calls = @import("calls.zig");
const traits = @import("traits.zig");
const arrays = @import("arrays.zig");
const responsible = @import("responsible.zig");
const fits = @import("fits.zig").fits;
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// A variable, or a field behind one, by the positions of the fields that lead to it.
pub const Place = struct {
    of: scopes.VariableId,
    path: []const u32 = &.{},

    fn same(a: Place, b: Place) bool {
        return a.of == b.of and std.mem.eql(u32, a.path, b.path);
    }

    /// Whether `other` is this place or lies behind it.
    fn holds(place: Place, other: Place) bool {
        return place.of == other.of and std.mem.startsWith(u32, other.path, place.path);
    }
};

/// What is known at some place in the program: a set with the numbers of all places that have a value for certain. A set is never changed once it is
/// made, so states can share it.
pub const State = struct {
    words: []const u64 = &.{},
    /// Whether any way leads here. Behind a `return`, there is none.
    is_reached: bool = true,

    pub const nowhere: State = .{ .is_reached = false };

    pub fn has(state: State, number: usize) bool {
        return number / 64 < state.words.len and state.words[number / 64] >> @intCast(number % 64) & 1 != 0;
    }

    fn with(state: State, arena: std.mem.Allocator, number: usize) Error!State {
        if (state.has(number)) return state;
        const all = try arena.alloc(u64, @max(state.words.len, number / 64 + 1));
        @memset(all, 0);
        @memcpy(all[0..state.words.len], state.words);
        all[number / 64] |= @as(u64, 1) << @intCast(number % 64);
        return .{ .words = all, .is_reached = state.is_reached };
    }

    fn without(state: State, arena: std.mem.Allocator, number: usize) Error!State {
        if (!state.has(number)) return state;
        const all = try arena.dupe(u64, state.words);
        all[number / 64] &= ~(@as(u64, 1) << @intCast(number % 64));
        return .{ .words = all, .is_reached = state.is_reached };
    }

    /// What is known where two ways meet: only what is so on both.
    pub fn join(a: State, arena: std.mem.Allocator, b: State) Error!State {
        if (!b.is_reached) return a;
        if (!a.is_reached) return b;
        if (a.isIn(b)) return a;
        const all = try arena.alloc(u64, @min(a.words.len, b.words.len));
        for (all, a.words[0..all.len], b.words[0..all.len]) |*word, one, other| word.* = one & other;
        return .{ .words = all };
    }

    /// Whether everything that is known here is also known in the other state.
    pub fn isIn(a: State, b: State) bool {
        if (a.words.ptr == b.words.ptr and a.words.len == b.words.len) return true;
        for (a.words, 0..) |word, i| if (word & ~(if (i < b.words.len) b.words[i] else 0) != 0) return false;
        return true;
    }
};

/// What a `defer` is going to do with the checks when it runs.
pub const Loss = struct { place: Place, keeps_own: bool };

/// The number of a place in the states. A variable has its own one, and the fields that somebody has asked for come behind all variables.
fn numberFor(checker: *Checker, place: Place) Error!usize {
    if (place.path.len == 0) return place.of;
    return try numberIfAsked(checker, place) orelse {
        try checker.asked.append(checker.arena, place);
        return checker.variables.len + checker.asked.items.len - 1;
    };
}

fn numberIfAsked(checker: *const Checker, place: Place) Error!?usize {
    if (place.path.len == 0) return place.of;
    for (checker.asked.items, checker.variables.len..) |one, number| if (one.same(place)) return number;
    return null;
}

/// Forgets the checks of a place and of all that lies behind it, or only of the latter.
fn lose(checker: *Checker, one: Loss) Error!void {
    if (checker.losses) |losses| try losses.append(checker.arena, one);
    if (one.place.path.len == 0 and !one.keeps_own) checker.state = try checker.state.without(checker.arena, one.place.of);
    for (checker.asked.items, checker.variables.len..) |other, number| {
        if (!one.place.holds(other) or one.keeps_own and one.place.same(other)) continue;
        checker.state = try checker.state.without(checker.arena, number);
    }
}

/// Lets each `defer` run that stands behind the number `first` on the list. They stay there, as a `break` is only one of the ways out.
pub fn runDeferred(checker: *Checker, first: usize) Error!void {
    for (first..checker.deferred.items.len) |position| try lose(checker, checker.deferred.items[position]);
}

/// What is known behind a condition, if it is true and if it is not.
pub const Ways = struct { yes: State, no: State };

/// What the last expression says about its two ways. Behind one that is no condition, both are the same.
pub fn ways(checker: *const Checker) Ways {
    return checker.ways orelse .{ .yes = checker.state, .no = checker.state };
}

/// Keeps what an expression says about its two ways. Who only needs its value goes on with what is known on both.
pub fn split(checker: *Checker, found: Ways) Error!void {
    checker.state = try found.yes.join(checker.arena, found.no);
    checker.ways = found;
}

/// The place that an expression means, or null if it is neither a variable nor a field behind one. The expression has to have its type already.
pub fn placeBehind(checker: *const Checker, value: *const tree.Expression) Error!?Place {
    const one = expressions.withoutGroups(value);
    if (one.kind == .name) return if (checker.variableBehind(one)) |id| .{ .of = id } else null;
    // Behind a `?.`, nobody knows which object it is.
    if (one.kind != .member or one.kind.member.optional) return null;
    const outer = try placeBehind(checker, one.kind.member.of) orelse return null;
    const path = try checker.arena.alloc(u32, outer.path.len + 1);
    @memcpy(path[0..outer.path.len], outer.path);
    path[outer.path.len] = checker.fields.get(one) orelse return null;
    return .{ .of = outer.of, .path = path };
}

/// The type of a name or a field whose own type is `found`: without its `?` if it has been checked. The builder has to take the value out
/// there, so this is written down.
pub fn typeHere(checker: *Checker, one: *const tree.Expression, found: Type) Error!Type {
    if (!found.hasQuestion() or checker.as_declared == one) return found;
    const place = try placeBehind(checker, one) orelse return found;
    const number = try numberIfAsked(checker, place) orelse return found;
    if (!checker.state.has(number)) return found;
    try checker.taken.put(checker.arena, one, {});
    // `const a: ?int = undefined;`, and then a branch for a value that is never there.
    if (checker.known.get(one)) |value| if (value == .missing) {
        _ = checker.known.remove(one);
    };
    return found.withoutQuestion();
}

/// The type of a value as it was declared, also if it has been checked. Asking again is always allowed.
pub fn declaredType(checker: *Checker, value: *const tree.Expression) Error!Type {
    const before = checker.as_declared;
    defer checker.as_declared = before;
    checker.as_declared = expressions.withoutGroups(value);
    return expressions.expression(checker, value, null);
}

/// Whether a value is a variable or a field that has the type `wanted` already, together with its `?`. A check of it does not matter then, so this
/// is also right if the object has changed under another name since.
pub fn isWhole(checker: *Checker, value: *const tree.Expression, wanted: Type) Error!bool {
    const inner = expressions.withoutGroups(value);
    if (inner.kind != .name and inner.kind != .member or calls.root(inner).kind != .name) return false;
    const before = checker.faults.items.items.len;
    const found = try traits.seen(checker, try declaredType(checker, value), wanted);
    if (found == wanted or found.hasQuestion() and found.bare().isObject() and found.withoutStar() == wanted) return true;
    // It is read once more, with its messages.
    checker.faults.items.items.len = before;
    return false;
}

// ---- Questions ----

/// The other side of `a == undefined` or `undefined != a`. Null for every other expression.
pub fn askedFor(one: *const tree.Expression) ?*const tree.Expression {
    if (one.kind != .between) return null;
    const sides = one.kind.between;
    if (sides.sign != .@"==" and sides.sign != .@"!=") return null;
    if (expressions.withoutGroups(sides.right).kind == .missing) return sides.left;
    return if (expressions.withoutGroups(sides.left).kind == .missing) sides.right else null;
}

/// Checks `a != undefined`, which is the only comparison that a `?T` can take part in (O2a).
pub fn ask(checker: *Checker, one: *const tree.Expression, value: *const tree.Expression) Error!Type {
    const found = try declaredType(checker, value);
    checker.ways = null;
    if (found == .broken) return .bool;
    try responsible.nobodyHas(checker, value, found);
    const is_there = one.kind.between.sign == .@"!=";
    if (!found.hasQuestion()) {
        try checker.faults.add(.always_the_same, one.at, "this comparison always gives `{}`", .{is_there}, try checker.print("{s} always has a value; only a type with a `?` can be `undefined`", .{try checker.described(found)}));
        return .bool;
    }
    const place = try placeBehind(checker, value) orelse {
        // A constant outside of functions can use this to work out its value.
        if (checker.known.get(value)) |known| try checker.known.put(checker.arena, one, .{ .truth = (known != .missing) == is_there });
        return .bool;
    };
    const with = try checker.state.with(checker.arena, try numberFor(checker, place));
    try split(checker, if (is_there) .{ .yes = with, .no = checker.state } else .{ .yes = checker.state, .no = with });
    return .bool;
}

/// Checks `a && b` and `a || b`. The right side only runs on one of the two ways, and knows what is known there.
pub fn both(checker: *Checker, sign: tree.Sign, left: *const tree.Expression, right: *const tree.Expression) Error!Type {
    try side(checker, sign, left);
    const first = ways(checker);
    checker.state = if (sign == .@"&&") first.yes else first.no;
    try side(checker, sign, right);
    const second = ways(checker);
    try split(checker, if (sign == .@"&&")
        .{ .yes = second.yes, .no = try first.no.join(checker.arena, second.no) }
    else
        .{ .yes = try first.yes.join(checker.arena, second.yes), .no = second.no });
    return .bool;
}

fn side(checker: *Checker, sign: tree.Sign, value: *const tree.Expression) Error!void {
    const found = try expressions.expression(checker, value, null);
    if (found == .bool or found == .broken) return;
    if (found.hasQuestion()) return needsValue(checker, value, "`{t}` needs a `bool` on both sides", .{sign});
    try checker.faults.add(.wrong_operator, value.at, "`{t}` needs a `bool` on both sides, and this is {s}", .{ sign, try checker.described(found) }, expressions.asCondition(found));
}

/// Reports a value that can be missing in a place that needs one (E0401). `place` and `values` say what needs it.
pub fn needsValue(checker: *Checker, value: *const tree.Expression, comptime place: []const u8, values: anytype) Error!void {
    const text = checker.source.slice(value.at);
    const help = if (try placeBehind(checker, value) != null)
        try checker.print("check it first with `{s} != undefined`, or write `{s} ?? ..` with another value", .{ text, text })
    else
        "write `?? ..` behind it with another value, or put it into a variable and check that";
    try checker.faults.add(.can_be_missing, value.at, place ++ ", and this may be `undefined`", values, help);
}

// ---- `??` ----

/// Checks `a ?? b` (O3). `b` has to fit what `a` has, unless it leaves the function or the round of a loop.
pub fn fallback(checker: *Checker, one: *const tree.Expression, wanted: ?Type) Error!Type {
    const value = one.kind.fallback.value;
    const found = try declaredType(checker, value);
    if (found != .broken and !found.hasQuestion()) {
        const what = if (found == .void) "gives" else "is";
        try checker.faults.add(.other_type, value.at, "`??` needs something that can be `undefined`, and this {s} {s}", .{ what, try checker.described(found) }, "remove the `??` and what stands behind it");
    }
    // M10a: where nobody wants a `*User`, one that exists is only used.
    const is_used = found.hasStar() and !calls.makesObject(checker, value) and !(wanted orelse Type.broken).hasStar();
    const kind = if (is_used) found.bare() else found.withoutQuestion();
    const before = checker.state;
    switch (one.kind.fallback.otherwise) {
        .leave => |leave| {
            try checker.leave(leave);
            checker.state = before;
            return kind;
        },
        .value => |other| {
            const result = try otherValue(checker, value, other, if (is_used) found.withoutStar() else found, wanted, .{});
            checker.state = try before.join(checker.arena, checker.state);
            if (result == .broken) return .broken;
            const known = checker.known.get(value) orelse return result;
            const chosen = if (known == .missing) expressions.converted(checker, other) else if (result.hasQuestion()) known else constants.convert(known, checker.expressions.get(value).?, kind).value;
            if (chosen) |is_known| try checker.known.put(checker.arena, one, is_known);
            return result;
        },
    }
}

/// What is different for `f() catch b`, which is checked in the same way. The value of `f` is given with a `?`, and `can_miss` says that it has one of
/// its own, so that the whole can be missing whatever stands behind the `catch`.
pub const Beside = struct { sign: []const u8 = "??", can_miss: bool = false };

/// Checks the value behind a `??`, and gives the type of the whole: with a `?` if this value can be missing as well.
pub fn otherValue(checker: *Checker, value: *const tree.Expression, other: *const tree.Expression, found: Type, wanted: ?Type, beside: Beside) Error!Type {
    if (expressions.withoutGroups(other).kind == .missing) {
        if (found == .broken) return .broken;
        try expressions.expect(checker, other, found, "", .{});
        return found;
    }
    const kind = found.withoutQuestion();
    if (kind.bare().isObject()) return otherObject(checker, value, other, found, wanted, beside);
    const own = try expressions.behind(checker, other, kind);
    if (own == .broken or found == .broken or !found.hasQuestion()) return .broken;
    const result = if (own.hasQuestion() or beside.can_miss) found else kind;
    switch (fits(own, result)) {
        .same => {},
        .convert => try expressions.convert(checker, other, own, result),
        else => {
            try checker.faults.add(.other_fallback, other.at, "this is {s}, and the value in front of `{s}` is {s}", .{ try checker.described(own), beside.sign, try checker.described(kind) }, "both sides have the same type; convert one of them");
            return .broken;
        },
    }
    return result;
}

/// The same for objects. Both sides are handed on, or both are new, or both exist already (O3a).
fn otherObject(checker: *Checker, value: *const tree.Expression, other: *const tree.Expression, found: Type, wanted: ?Type, beside: Beside) Error!Type {
    // An array with numbers is made as the other side has them.
    const alone = try expressions.expression(checker, other, wanted orelse if (arrays.literal(other) != null) found else null);
    const own = try traits.seen(checker, alone, found);
    if (own == .broken or !found.hasQuestion()) return .broken;
    if (own.bare() != found.bare()) {
        if (try traits.isMissing(checker, other, alone, found)) return .broken;
        try checker.faults.add(.other_fallback, other.at, "this is {s}, and the value in front of `{s}` is {s}", .{ try checker.described(own), beside.sign, try checker.described(found.withoutQuestion()) }, "both sides have the same type");
        return .broken;
    }
    const is_handed_on = found.hasStar() and (wanted orelse Type.broken).hasStar();
    if (!is_handed_on and calls.origin(checker, value).isOther(calls.origin(checker, other))) {
        try checker.faults.add(.new_and_old, other.at, "one side of `{s}` makes a new object, and the other one names an object that exists", .{beside.sign}, "write `.copy()` behind the one that exists, or check with `if` first");
        return .broken;
    }
    if (found.hasStar() and !own.hasStar()) {
        try responsible.onlyUsed(checker, other, found.withoutQuestion());
        return .broken;
    }
    if (!found.hasStar()) {
        try responsible.nobodyHas(checker, other, alone);
        try responsible.named(checker, other);
    }
    return if (own.hasQuestion() or beside.can_miss) found else found.withoutQuestion();
}

// ---- What ends a check ----

/// A variable or a field gets another value. If that can be missing, or if it is an object with other fields, the check does not count any more (O5a).
pub fn given(checker: *Checker, target: *const tree.Expression, kind: Type, value: *const tree.Expression) Error!void {
    const place = try placeBehind(checker, target) orelse return;
    try lose(checker, .{ .place = place, .keeps_own = kind.hasQuestion() and !try canMiss(checker, value) });
}

/// Whether a value can be `undefined`. For an `if`, it depends on the branches, whose own types are not lost where a `?T` is wanted.
fn canMiss(checker: *const Checker, value: *const tree.Expression) Error!bool {
    const one = expressions.withoutGroups(value);
    return switch (one.kind) {
        .missing => true,
        .choice => |choice| try canMiss(checker, choice.then) or try canMiss(checker, choice.otherwise),
        else => {
            if (!(checker.expressions.get(one) orelse @as(Type, .broken)).hasQuestion()) return false;
            const place = try placeBehind(checker, one) orelse return true;
            return !checker.state.has(try numberIfAsked(checker, place) orelse return true);
        },
    };
}

/// An object goes to a function. If that could change it, no check of a field in it counts any more (O5). `first` is the object of a method.
pub fn handed(checker: *Checker, function: declarations.FunctionId, first: ?*const tree.Expression, arguments: []const *tree.Expression) Error!void {
    // In a `defer`, it can be about a field that is only asked for behind it.
    if (checker.asked.items.len == 0 and checker.losses == null) return;
    const changes = try changing.of(checker, function);
    const skipped = changes.len - @min(changes.len, checker.declared.functions[function].parameters.len);
    // The `self` of an `init` is the object that is only being made.
    const behind: usize = if (first != null) 1 else skipped;
    if (first) |object| if (changes[0]) try forget(checker, object);
    for (arguments, behind..) |argument, position| if (position < changes.len and changes[position]) try forget(checker, argument);
}

/// Forgets every check of a field in the object that a value stands for.
fn forget(checker: *Checker, value: *const tree.Expression) Error!void {
    const one = expressions.withoutGroups(value);
    switch (one.kind) {
        .name, .member => try lose(checker, .{ .place = try placeBehind(checker, one) orelse return, .keeps_own = true }),
        .choice => |choice| for ([_]*const tree.Expression{ choice.then, choice.otherwise }) |branch| try forget(checker, branch),
        .fallback => |inner| {
            try forget(checker, inner.value);
            if (inner.otherwise == .value) try forget(checker, inner.otherwise.value);
        },
        .before => |inner| if (inner.sign == .@"try") try forget(checker, inner.value),
        .caught => |inner| {
            try forget(checker, inner.value);
            if (inner.otherwise == .value) try forget(checker, inner.otherwise.value);
        },
        // It can give back a part of what it gets (M12).
        .call => |call| if (!calls.makesObject(checker, one)) {
            const kind = (checker.expressions.get(one) orelse return).bare();
            const target = expressions.withoutGroups(call.function);
            if (target.kind == .member) try forgetParts(checker, target.kind.member.of, kind);
            for (call.arguments) |argument| try forgetParts(checker, argument, kind);
        },
        else => {},
    }
}

/// The same for an object of the type `kind` that lies somewhere in another one: only what is asked for behind such an object can change.
fn forgetParts(checker: *Checker, value: *const tree.Expression, kind: Type) Error!void {
    const place = try placeBehind(checker, value) orelse return forget(checker, value);
    var next: usize = 0;
    while (next < checker.asked.items.len) : (next += 1) {
        const asked = checker.asked.items[next];
        if (!place.holds(asked)) continue;
        var own = checker.variables[place.of].bare();
        for (asked.path, 0..) |position, length| {
            if (length >= place.path.len and own == kind) {
                try lose(checker, .{ .place = .{ .of = asked.of, .path = asked.path[0..length] }, .keeps_own = true });
                break;
            }
            own = checker.structs[own.declaration() orelse break].?.fields[position].type.bare();
        }
    }
}

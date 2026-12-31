//! Calls that can fail, and what handles their exceptions: `try`, `catch`, and a `return` that gives one (7.2).
//!
//! A function with the result `ShopException!int` gives an `int` or an exception. No variable can hold both, so a call of such a function always stands
//! behind a `try` or in front of a `catch`, and these two come here from `expressions.zig`. `calls.zig` asks for every other call whether an exception
//! would get lost, and `checker.zig` for every `return` whether it gives an exception or a value.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const all_exceptions = @import("all_exceptions.zig");
const checked = @import("checked.zig");
const fits = @import("fits.zig").fits;
const Type = @import("table.zig").Type;
const checking = @import("checker.zig");

const Checker = checking.Checker;
const Error = error{OutOfMemory};

/// What a call that can fail gives: a value, or an exception.
const Failing = struct { value: Type, exception: Type };

/// A `try` block while it is checked.
pub const Attempt = struct {
    /// The type of the exceptions in it, once a call that can fail has been found.
    exception: ?Type = null,
    /// What is known about missing values at all of these calls.
    state: checked.State = .nowhere,
    /// How many `defer`s stand in front of the block. Those behind them run before the `catch`.
    first: usize,
};

// ---- Calls ----

/// Notes a call that goes to the `catch` of the `try` block around it (R7). With calls of several types in the block, its `e` can be any exception (R9).
fn goesToBlock(checker: *Checker, attempt: *Attempt, exception: Type) Error!void {
    const own = attempt.exception orelse exception;
    attempt.exception = if (own == exception) own else .enumerated(checker.declared.exception);
    const here = checker.state;
    try checked.runDeferred(checker, attempt.first);
    attempt.state = try attempt.state.join(checker.arena, checker.state);
    checker.state = here;
}

/// The type of the result of a call. If the function can fail and nothing handles that, there is a message, and the type is `broken`.
pub fn resultHere(checker: *Checker, one: *const tree.Expression, signature: checking.Signature, is_handled: bool) Error!Type {
    const exception = signature.exception orelse return signature.result;
    if (is_handled) return signature.result;
    if (checker.attempt) |attempt| {
        try goesToBlock(checker, attempt, exception);
        return signature.result;
    }
    const text = checker.source.slice(one.at);
    const is_short = std.mem.indexOfScalar(u8, text, '\n') == null;
    const call = if (is_short) text else "..";
    // `try` helps only where the function has the same exception.
    const with_try = if (checker.exception == exception and !checker.is_deferred) try checker.print("write `try {s}`, or ", .{call}) else "write ";
    // For an `init`, the result is the object that it makes.
    if (checker.calls.get(one).? == .init) {
        const help = try checker.print("{s}`{s} catch ..`", .{ with_try, call });
        try checker.faults.add(.init_can_fail, one.at, "making this object may give {s}", .{try checker.described(exception)}, help);
    } else if (checker.unneeded == one) {
        const help = try checker.print("{s}`{s} catch (e) ..`, also if nobody needs the result", .{ with_try, call });
        try checker.faults.add(.exception_lost, one.at, "{s} would get lost here", .{try checker.described(exception)}, help);
    } else {
        const help = try checker.print("{s}`{s} catch ..` with another value", .{ with_try, call });
        try checker.faults.add(.can_fail, one.at, "this may give {s} instead of a value", .{try checker.described(exception)}, help);
    }
    return .broken;
}

/// Checks the call behind a `try` or in front of a `catch`. Null if there is a message, also about something that cannot fail (E0406).
fn failing(checker: *Checker, value: *const tree.Expression, word: []const u8, wanted: ?Type) Error!?Failing {
    const inner = expressions.withoutGroups(value);
    checker.handled = inner;
    const before = checker.faults.items.items.len;
    const found = try expressions.expression(checker, value, wanted);
    if (inner.kind == .call or inner.kind == .make) if (checker.calls.get(inner)) |called| switch (called) {
        .function, .method, .init => |id| if (checker.signatures[id].exception) |exception| return .{ .value = found, .exception = exception },
        .copy, .case, .given, .own, .from_c, .log => {},
    };
    if (found == .broken or checker.faults.items.items.len > before) return null;
    try checker.faults.add(.cannot_fail, value.at, "this cannot fail", .{}, try checker.print("remove the `{s}`{s}", .{ word, if (word[0] == 'c') " and what stands behind it" else "" }));
    return null;
}

// ---- `try` ----

/// Checks `try f()` (R3). An exception goes on to the caller, so the function has to have the same one.
pub fn passOn(checker: *Checker, one: *const tree.Expression, value: *const tree.Expression, wanted: ?Type) Error!Type {
    const found = try failing(checker, value, "try", wanted) orelse return .broken;
    const name = checker.typeText(found.exception);
    if (checker.attempt) |attempt| {
        try goesToBlock(checker, attempt, found.exception);
        return found.value;
    }
    if (checker.is_deferred) {
        const help = try checker.print("write `{s} catch ..`", .{checker.source.slice(value.at)});
        try checker.faults.add(.other_exception, one.at, "a `defer` cannot pass an exception on, as its block is being left already", .{}, help);
        return .broken;
    }
    const own = checker.exception orelse {
        const help = if (checker.has_own_self or checker.result == .broken) "handle it here with `catch`" else try checker.print("handle it here with `catch`, or give the function the result `{s}!{s}`", .{ name, checker.typeText(checker.result) });
        try checker.faults.add(.other_exception, one.at, "nobody could get the `{s}` that `try` passes on here", .{name}, help);
        return .broken;
    };
    if (own != found.exception) {
        const text = checker.source.slice(value.at);
        const help = try checker.print("turn it into yours: `{s} catch (e) return {s}.Case(..)`", .{ text, checker.typeText(own) });
        try checker.faults.add(.other_exception, one.at, "`try` passes on {s}, and this function can only give {s}", .{ try checker.described(found.exception), try checker.described(own) }, help);
        return .broken;
    }
    return found.value;
}

// ---- `catch` ----

/// Checks `f() catch (e) b` (R4). `b` has to fit what `f` gives, unless it leaves the function or the round of a loop.
pub fn caught(checker: *Checker, one: *const tree.Expression, wanted: ?Type) Error!Type {
    const parts = one.kind.caught;
    const found = try failing(checker, parts.value, "catch", wanted);
    if (checker.meanings.caught.get(one)) |id| checker.variables[id] = if (found) |both| both.exception else .broken;
    const kind: Type = if (found) |both| both.value else .broken;
    const before = checker.state;
    switch (parts.otherwise) {
        .leave => |leave| {
            try checker.leave(leave);
            checker.state = before;
            return kind;
        },
        .value => |other| {
            const result = try otherValue(checker, parts.value, other, kind, wanted);
            checker.state = try before.join(checker.arena, checker.state);
            return result;
        },
    }
}

/// Checks the value behind a `catch`, and gives the type of the whole. It is the one of the call, with a `?` if the other value can be missing (R4a).
fn otherValue(checker: *Checker, value: *const tree.Expression, other: *const tree.Expression, found: Type, wanted: ?Type) Error!Type {
    if (found != .void) {
        const whole = if (found == .broken) found else found.withQuestion();
        return checked.otherValue(checker, value, other, whole, wanted, .{ .sign = "catch", .can_miss = found.hasQuestion() });
    }
    const is_missing = expressions.withoutGroups(other).kind == .missing;
    const own: Type = if (is_missing) .broken else try expressions.expression(checker, other, null);
    if (!is_missing and fits(own, .void) == .same) return .void;
    const what = if (is_missing) "`undefined`" else try checker.described(own);
    try checker.faults.add(.other_fallback, other.at, "this is {s}, and the call in front of `catch` gives nothing", .{what}, "call a function that gives nothing either, or write `return`");
    return .broken;
}

// ---- `return` ----

/// Checks a `return` in a function that can fail, if it gives an exception. If only one branch of an `if` does, each of them is checked as if it stood
/// behind a `return` of its own. It says no for everything else, which is a value like in any other function.
pub fn given(checker: *Checker, value: *const tree.Expression) Error!bool {
    const wanted = checker.exception orelse return false;
    if (!try isException(checker, value, wanted)) return false;
    const inner = expressions.withoutGroups(value);
    try checker.failures.put(checker.arena, inner, {});
    if (inner.kind != .choice) {
        try expressions.expect(checker, value, wanted, "the result", .{});
        return true;
    }
    const choice = inner.kind.choice;
    try expressions.condition(checker, choice.condition);
    const ways = checked.ways(checker);
    for ([_]checked.State{ ways.yes, ways.no }, [_]*const tree.Expression{ choice.then, choice.otherwise }) |state, branch| {
        checker.state = state;
        try checker.leaveWith(branch.at, branch);
    }
    checker.ways = null;
    return true;
}

/// Whether a value is an exception, or an `if` with one in a branch. To find out, its type is looked up once in advance, and everything that this has
/// changed is taken back.
fn isException(checker: *Checker, value: *const tree.Expression, wanted: Type) Error!bool {
    const inner = expressions.withoutGroups(value);
    switch (inner.kind) {
        .choice => |choice| return try isException(checker, choice.then, wanted) or try isException(checker, choice.otherwise, wanted),
        .name, .member, .call => {},
        else => return false,
    }
    const messages = checker.faults.items.items.len;
    const state = checker.state;
    const ways = checker.ways;
    const found = try expressions.expression(checker, inner, null);
    checker.faults.items.items.len = messages;
    checker.state = state;
    checker.ways = ways;
    // No function gives an `Exception`, so whoever writes this means the exception too, and the message says how to get the right one.
    return found.withoutQuestion() == wanted or all_exceptions.isAny(checker.declared, found);
}

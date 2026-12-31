//! The type `Exception`, which stands for every exception of a program (R9, R11, T4a, T5).
//!
//! An exception is a value, so an `Exception` is one as well, and not the address of an object like a value of any other trait. The compiler knows all
//! exceptions of a program, and so it can treat `Exception` like an enum that it has written itself: with one case for each of them, which carries the
//! exception. The stages behind this one then need no other way to copy such a value, to end the texts in it, or to put it into registers.
//!
//! `enums.zig` asks here for the cases, and `expressions.zig` where an exception stands for all of them, and for `e as ShopException`.
//! `middle/all_exceptions.zig` makes the steps.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const enums = @import("enums.zig");
const expressions = @import("expressions.zig");
const checked = @import("checked.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// Whether a type is `Exception`, also with a `?`.
pub fn isAny(declared: *const declarations.Declarations, kind: Type) bool {
    return kind.withoutQuestion().enumeration() == declared.exception;
}

/// The entry of `Exception` in the table of enums.
pub fn entry(checker: *Checker) Error!enums.Enum {
    var cases: std.ArrayList(enums.Case) = .empty;
    for (checker.declared.all, 0..) |one, id| if (checker.declared.isException(@intCast(id))) {
        const carries = try checker.arena.alloc(enums.Carried, 1);
        carries[0] = .{ .name = one.name, .type = .enumerated(@intCast(id)) };
        try cases.append(checker.arena, .{ .name = one.name, .carries = carries, .text = one.name.text });
    };
    return .{ .is_exception = true, .cases = cases.items };
}

/// The number of the case for one of the exceptions. `types` is the checker or what comes of it.
pub fn caseFor(types: anytype, all: declarations.Id, exception: Type) u32 {
    for (types.enums[all].?.cases, 0..) |one, number| if (one.carries[0].type == exception) return @intCast(number);
    unreachable;
}

/// Notes that an exception stands where any of them can (R11), or reports one that can be missing there. Gives false if this is about something else.
pub fn stands(checker: *Checker, value: *const tree.Expression, own: Type, wanted: Type) Error!bool {
    if (!isAny(checker.declared, wanted) or isAny(checker.declared, own)) return false;
    if (!checker.declared.isException(own.withoutQuestion().enumeration() orelse return false)) return false;
    if (own.hasQuestion() and !wanted.hasQuestion()) {
        try checked.needsValue(checker, value, "{s} is needed here", .{try checker.described(wanted)});
        return true;
    }
    try checker.conversions.put(checker.arena, value, wanted);
    return true;
}

/// The type of `e as ShopException` (T5). Null if there is no `Exception` in it.
pub fn cast(checker: *Checker, one: *const tree.Expression, from: Type, to: Type) Error!?Type {
    if (!isAny(checker.declared, from) and !isAny(checker.declared, to)) return null;
    if (isAny(checker.declared, from)) if (to.enumeration()) |id| if (checker.declared.isException(id)) return to.withQuestion();
    const help = if (isAny(checker.declared, to))
        (if (from.enumeration()) |id| if (checker.declared.isException(id) or id == checker.declared.exception) "remove the `as`, as it is one already" else "" else "")
    else if (to.hasQuestion() and checker.declared.isException(to.withoutQuestion().enumeration() orelse 0))
        try checker.print("write `as {s}`, which gives a `{s}`", .{ checker.typeText(to.withoutQuestion()), checker.typeText(to) })
    else
        "`as` can only ask for one of the exceptions";
    try checker.faults.add(.cannot_convert, one.at, "{s} cannot become {s}", .{ try checker.described(from), try checker.described(to) }, help);
    return .broken;
}

/// What to write if an `Exception` stands where one of them is needed. Empty if this is about something else.
pub fn helpFor(checker: *Checker, value: *const tree.Expression, found: Type, wanted: Type) Error![]const u8 {
    if (!isAny(checker.declared, found) or !checker.declared.isException(wanted.withoutQuestion().enumeration() orelse return "")) return "";
    const word = checker.typeText(wanted.withoutQuestion());
    return checker.print("write `{s} as {s}`, which gives a `?{s}`", .{ checker.source.slice(value.at), word, word });
}

/// Reports an `Exception` in a place that keeps it, where a trait needs a `*` (T4), which an exception does not have (T4a).
pub fn cannotStay(checker: *Checker, written: *const tree.Type, comptime what: []const u8) Error!Type {
    try checker.faults.add(.other_type, written.at, "an `Exception` cannot be " ++ what ++ ", only a parameter or a variable", .{}, "write the name of one exception, or keep the text that `message()` gives");
    return .broken;
}

/// Notes a call that leads to the `trace` of the library, so that the program writes traces (R15). `function` is a method of an exception.
pub fn called(checker: *Checker, function: declarations.FunctionId) void {
    const part = checker.declared.functions[function].part orelse return;
    // An exception gets nothing from its trait but the functions that have a body there.
    if (checker.declared.all[part.trait].kind.trait.functions[part.position].body != null) checker.reads_trace = true;
}

// ---- What an exception has to write ----

/// Compares what an exception has written with its trait (R1, T2).
pub fn compare(checker: *Checker, one: enums.Enum, id: declarations.Id) Error!void {
    const owner = checker.declared.all[id].name;
    for (checker.declared.functions, 0..) |wanted, number| {
        if (wanted.owner != id) continue;
        const part = wanted.part orelse continue;
        if (part.role != .wanted) continue;
        const name = wanted.name.text;
        const has_body = checker.declared.all[part.trait].kind.trait.functions[part.position].body != null;
        const what = if (has_body) ", or leave it out" else ", which says what went wrong";
        const help = try checker.print("write `pub fn {s}(self: {s}): string {{ .. }}`{s}", .{ name, owner.text, what });
        const own = one.methods.get(name) orelse {
            // Another message says that its name was taken.
            if (!has_body) try checker.faults.add(.exception_without_trait, owner.at, "`{s}` has no `{s}`", .{ owner.text, name }, help);
            continue;
        };
        const a = checker.signatures[own];
        const b = checker.signatures[number];
        if (a.result == .broken or std.mem.indexOfScalar(Type, a.parameters, .broken) != null) continue;
        if (a.exception == null and a.result == b.result and std.mem.eql(Type, a.parameters, b.parameters)) continue;
        try checker.faults.add(.exception_without_trait, checker.declared.functions[own].name.at, "the `{s}` of `{s}` has another form than in `Exception`", .{ name, owner.text }, help);
    }
}

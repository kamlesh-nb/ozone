//! Who is responsible for an object, as far as the types and the place of a value can say it (4.3).
//!
//! `User` only uses an object, and `*User` means that whoever has it has to end it. The other files of this folder come here wherever a value of
//! one of the two meets a place for the other. Whether a `*User` is really ended, and only once, is a question about ways, which
//! `checks/ends.zig` answers later on the steps.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const scopes = @import("../names/scopes.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const checked = @import("checked.zig");
const generics = @import("generics.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const makesObject = calls.makesObject;
const Error = error{OutOfMemory};

/// Checks that a `*User` can be handed on. A new one always can. Otherwise it has to be the name of a variable that has it, because an
/// object in a field belongs to the object around it (M10, F10).
pub fn handOn(checker: *Checker, value: *const tree.Expression) Error!void {
    const inner = expressions.withoutGroups(value);
    if (inner.kind == .choice) {
        try handOn(checker, inner.kind.choice.then);
        return handOn(checker, inner.kind.choice.otherwise);
    }
    if (inner.kind == .fallback) {
        try handOn(checker, inner.kind.fallback.value);
        return if (inner.kind.fallback.otherwise == .value) handOn(checker, inner.kind.fallback.otherwise.value);
    }
    if (inner.kind == .caught) {
        try handOn(checker, inner.kind.caught.value);
        return if (inner.kind.caught.otherwise == .value) handOn(checker, inner.kind.caught.otherwise.value);
    }
    if (calls.origin(checker, inner) != .old or inner.kind == .name) return;
    const text = checker.source.slice(inner.at);
    const is_parameter = if (checker.expressions.get(value)) |kind| checker.declared.isParameter(kind) else false;
    const help = if (is_parameter) "for some types it is an object, and only a parameter of the function can hand its object on" else "only a variable with a `*T` can hand its object on";
    try checker.faults.add(.not_yours, value.at, "`{s}` belongs to the object around it, and cannot be handed on", .{text}, help);
}

/// Reports an object that is only used here, although somebody has to be responsible for it from here on.
pub fn onlyUsed(checker: *Checker, value: *const tree.Expression, wanted: Type) Error!void {
    if (try generics.keeps(checker, value)) return;
    const text = checker.source.slice(value.at);
    if (makesObject(checker, value)) {
        const help = switch (expressions.withoutGroups(value).kind) {
            .fields => try checker.print("write `new {s}`", .{text}),
            .call => if (checker.calls.get(expressions.withoutGroups(value))) |called| if (called == .init) try checker.print("write `new {s}`", .{text}) else "" else "",
            else => "",
        };
        return checker.faults.add(.other_type, value.at, "this needs {s}, and `{s}` is made without `new`", .{ try checker.described(wanted), text }, help);
    }
    const id = if (expressions.withoutGroups(value).kind == .name) checker.variableBehind(expressions.withoutGroups(value)) else null;
    const is_made = checker.declared.isParameter(wanted) and id != null and checker.holds[id.?];
    const help = if (is_made) "call the function that makes it right here, without a variable" else try checker.print("only what you have as a `{s}` can be handed on", .{checker.typeText(wanted)});
    try checker.faults.add(.not_yours, value.at, "`{s}` is only used here, and cannot be handed on", .{text}, help);
}

/// Reports a new `*User` in a place that only uses it. Nobody could ever delete it (F8).
pub fn nobodyHas(checker: *Checker, value: *const tree.Expression, found: Type) Error!void {
    if (!found.hasStar() or !makesObject(checker, value)) return;
    const name = checker.typeText(found.bare());
    const is_new = expressions.withoutGroups(value).kind == .make;
    const help: []const u8 = if (is_new) "put it into a variable and delete it, or make it without `new`" else "put it into a variable, and delete it";
    try checker.faults.add(.nobody_has_it, value.at, "nobody has the `{s}` that is made here", .{name}, help);
}

/// Checks `delete value;` (M2, M21).
pub fn delete(checker: *Checker, value: *const tree.Expression) Error!void {
    const found = try expressions.expression(checker, value, null);
    if (found == .broken) return;
    const inner = expressions.withoutGroups(value);
    const text = checker.source.slice(value.at);
    // N3: nobody knows whether it is an object at all.
    if (checker.declared.isParameter(found)) {
        const help = "nobody knows its type here, so it can only be stored, passed on and returned";
        return checker.faults.add(.not_yours, value.at, "not every `{s}` can be deleted", .{checker.typeText(found.bare())}, help);
    }
    if (found.hasQuestion() and found.hasStar()) return checked.needsValue(checker, value, "`delete` needs an object", .{});
    if (found.hasStar()) {
        if (inner.kind != .member and inner.kind != .element) return;
        return checker.faults.add(.not_yours, value.at, "`{s}` belongs to the object around it, and ends with it", .{text}, "remove the `delete`");
    }
    if (!found.isObjectOrMissing()) {
        return checker.faults.add(.other_type, value.at, "only an object from `new` can be deleted, and this is {s}", .{try checker.described(found)}, "remove the `delete`");
    }
    const id = if (inner.kind == .name) checker.variableBehind(inner) else null;
    if (id != null and checker.holds[id.?] or makesObject(checker, inner)) {
        return checker.faults.add(.not_yours, value.at, "`{s}` was made without `new`, and ends by itself", .{text}, "remove the `delete`");
    }
    const help = try checker.print("only what you have as a `*{s}` can be deleted", .{checker.typeText(found.bare())});
    try checker.faults.add(.not_yours, value.at, "`{s}` is only used here, and cannot be deleted", .{text}, help);
}

/// Checks a default. No object exists that it could name, so one that is not new is a part of an object that ends together with the default (M1a).
pub fn alone(checker: *Checker, default: *const tree.Expression, wanted: Type) Error!void {
    if (!wanted.isObjectOrMissing() or calls.origin(checker, default) != .old or checker.expressions.get(default) == .broken) return;
    try checker.faults.add(.ends_too_early, default.at, "this is a part of an object that ends here", .{}, "write `.copy()` behind it");
}

/// Checks a value that a variable is going to name. A part of an object without a name would end before the variable could be used (M1a).
pub fn named(checker: *Checker, value: *const tree.Expression) Error!void {
    if (checker.expressions.get(value) == .broken or !isPartOfNew(checker, value)) return;
    const text = checker.source.slice(calls.root(value).at);
    try checker.faults.add(.ends_too_early, value.at, "`{s}` ends here, and this is a part of it", .{text}, "put it into a variable first, or write `.copy()` behind the part");
}

fn isPartOfNew(checker: *const Checker, value: *const tree.Expression) bool {
    const one = expressions.withoutGroups(value);
    return (one.kind == .member or one.kind == .element) and makesObject(checker, calls.root(value));
}

/// Checks `a = object`, where `a` is a variable for an object without a `*` (M5a). One that has an object of its own needs a new one, and
/// a name needs one that exists.
pub fn another(checker: *Checker, id: scopes.VariableId, value: *const tree.Expression) Error!void {
    if (checker.expressions.get(value) == .broken) return;
    const name = checker.names[id].name.text;
    const text = checker.source.slice(value.at);
    if (checker.holds[id]) return calls.keep(checker, value, try checker.print("`{s}`", .{name}));
    if (calls.origin(checker, value) != .new) {
        checker.has_other_objects = true;
        return named(checker, value);
    }
    const kind = checker.variables[id];
    // O8: `undefined` does not say what the variable is for.
    const help = if (kind.hasQuestion()) try checker.print("write `let {s}: ?*{s}` and make the object with `new`, or put it into a variable of its own", .{ name, checker.typeText(kind.bare()) }) else "put it into a variable of its own, with `let`";
    try checker.faults.add(.not_kept, value.at, "`{s}` is only a name for another object, so nobody would have `{s}`", .{ name, text }, help);
}

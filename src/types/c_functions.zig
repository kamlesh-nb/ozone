//! What a C function can take and give (13.3), and what is different when a program calls one.
//!
//! `checker.zig` asks here for the signature of each `extern`, and `calls.zig` for each argument that such a function gets. Everything else is the
//! same as for a function of the program: the types are compared by `expressions.zig`, and the object of a `*User` is handed on. Nobody can compare
//! an `extern` with the real function in C, so what is reported here is only what could never be right.

const std = @import("std");
const arrays = @import("arrays.zig");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const traits = @import("traits.zig");
const checked = @import("checked.zig");
const numbers = @import("numbers.zig");
const Type = @import("table.zig").Type;
const checking = @import("checker.zig");

const Checker = checking.Checker;
const Error = error{OutOfMemory};

/// What the signature of a C function has in addition.
pub const Different = struct {
    /// Whether `...` stands behind its parameters (FF2).
    takes_more: bool,
    /// For each parameter that is a function, what this function takes and gives. Its type is a `ptr` then.
    functions: []const ?Wanted,
};

/// The type of a function that C wants to call, such as `(ptr, ptr) -> int`.
const Wanted = struct { parameters: []const Type, result: Type };

/// Where a type stands. A text can only be given to C (Z11), since nobody would know who frees one that comes from there.
const Place = enum { parameter, result, parameter_for_c, result_for_c };

/// The signature of a C function whose types have been found. It reports the types that have no counterpart in C (FF1). Behind `extern("ozone")` stand the
/// instructions that only the library can use (`backend/instructions.zig`), and they can also give a text.
pub fn signature(checker: *Checker, one: *const tree.CFunction, in_library: bool, parameters: []Type, result: Type, exception: ?Type) Error!checking.Signature {
    const functions = try checker.arena.alloc(?Wanted, one.parameters.len);
    if (std.mem.eql(u8, one.library.text, "\"ozone\"")) {
        if (!in_library) try checker.faults.add(.no_library, one.library.at, "only the library of Ozone itself can use `extern(\"ozone\")`", .{}, "write `extern(\"c\")` for a C function");
        @memset(functions, null);
        return .{ .parameters = parameters, .result = result, .needed = parameters.len, .c = .{ .takes_more = false, .functions = functions } };
    }
    for (one.parameters, parameters, functions) |parameter, *kind, *wanted| {
        wanted.* = null;
        if (functionBehind(parameter.type)) |written| {
            if (kind.* == .ptr) wanted.* = try wantedFunction(checker, written);
            if (parameter.default) |default| try checker.faults.add(.not_built, default.at, "a default for a function that C gets", .{}, "");
        } else if (!try fitsC(checker, kind.*, parameter.type.at, .parameter)) kind.* = .broken;
    }
    var kind = result;
    if (one.result) |written| {
        if (exception != null) {
            try checker.faults.add(.not_for_c, written.at, "a C function cannot give an exception", .{}, "C says in the result whether something went wrong; write its type");
            kind = .broken;
        } else if (!try fitsC(checker, result, written.at, .result)) kind = .broken;
    }
    var needed = parameters.len;
    while (needed > 0 and one.parameters[needed - 1].default != null) needed -= 1;
    return .{ .parameters = parameters, .result = kind, .needed = needed, .c = .{ .takes_more = one.takes_more, .functions = functions } };
}

const Written = @FieldType(@FieldType(tree.Type, "kind"), "function");

fn functionBehind(written: *const tree.Type) ?Written {
    return switch (written.kind) {
        .group => |inner| functionBehind(inner),
        .function => |function| function,
        else => null,
    };
}

fn wantedFunction(checker: *Checker, written: Written) Error!Wanted {
    const parameters = try checker.arena.alloc(Type, written.parameters.len);
    for (written.parameters, parameters) |parameter, *kind| {
        kind.* = try checker.valueType(parameter);
        if (functionBehind(parameter) != null) {
            try checker.faults.add(.not_built, parameter.at, "a function that gets another one from C", .{}, "");
            kind.* = .broken;
        } else if (!try fitsC(checker, kind.*, parameter.at, .parameter_for_c)) kind.* = .broken;
    }
    const result = try arrays.written(checker, written.result);
    return .{ .parameters = parameters, .result = if (try fitsC(checker, result, written.result.at, .result_for_c)) result else .broken };
}

/// Whether a type has a counterpart in C, by the table in 13.3. There is a message if it has none.
fn fitsC(checker: *Checker, kind: Type, at: files.Range, place: Place) Error!bool {
    if (kind == .broken or kind == .bool or kind.isAddress() or numbers.isNumber(kind) and kind != .decimal) return true;
    const is_result = place == .result or place == .result_for_c;
    // `checker.zig` reports a parameter without a value.
    if (kind == .void) return is_result;
    if ((kind == .string or kind == .str) and place == .parameter) return true;
    if (traits.isTrait(checker, kind)) {
        try checker.faults.add(.not_for_c, at, "there is no `{s}` in C, as a trait is more than an address", .{checker.typeText(kind)}, "write the type of the struct");
        return false;
    }
    if (kind.bare().isObject() and !is_result) return true;
    const word = checker.typeText(kind);
    if (kind.isText() or kind.bare().isObject()) {
        const help = if (kind.isText()) "write `ptr`, or `?ptr` if it may be `NULL`" else try checker.print("write `ptr`, and use what is there with `as {s}`", .{checker.typeText(kind.bare())});
        try checker.faults.add(.not_for_c, at, "between C and the program, a `{s}` can only go to C", .{word}, help);
    } else {
        const help = if (kind.enumeration() != null) "give C a number that means the same" else if (kind == .decimal) "give C a text, or a whole number of cents" else "a value that may be missing can only be a `?ptr`, which is `NULL` in C";
        try checker.faults.add(.not_for_c, at, "there is no `{s}` in C", .{word}, help);
    }
    return false;
}

// ---- Calls ----

/// Checks an argument that only a C function can get: a function, and what stands in the place of the `...`. Gives false for all others, which are
/// checked like those of every other function.
pub fn argument(checker: *Checker, value: *const tree.Expression, position: usize, name: []const u8, c: Different) Error!bool {
    if (position >= c.functions.len) {
        if (c.takes_more) try more(checker, value, position, name);
        return c.takes_more;
    }
    const inner = expressions.withoutGroups(value);
    const found = functionNamed(checker, inner);
    const wanted = c.functions[position] orelse {
        const id = found orelse return false;
        try checker.faults.add(.other_type, value.at, "argument {d} of `{s}` is no function", .{ position + 1, name }, try checker.print("write `{s}(..)` to call it", .{checker.declared.functions[id].name.text}));
        return true;
    };
    const id = found orelse {
        const help = "give the name of a function of your own";
        if (inner.kind == .missing) {
            try checker.faults.add(.not_for_c, value.at, "argument {d} of `{s}` is a function, and cannot be `undefined`", .{ position + 1, name }, help);
            return true;
        }
        const kind = try expressions.expression(checker, value, null);
        if (kind != .broken) try checker.faults.add(.not_for_c, value.at, "argument {d} of `{s}` is a function, and this is {s}", .{ position + 1, name, try checker.described(kind) }, help);
        return true;
    };
    try compare(checker, value, id, wanted);
    try checker.given_to_c.put(checker.arena, inner, id);
    var one = value;
    while (true) : (one = one.kind.group) {
        try checker.expressions.put(checker.arena, one, .ptr);
        if (one.kind != .group) break;
    }
    return true;
}

/// The function whose name stands here: `compare`, or `Price.compare` for one without a `self`.
fn functionNamed(checker: *const Checker, one: *const tree.Expression) ?declarations.FunctionId {
    if (one.kind == .member) {
        const owner = calls.structBehind(checker, one.kind.member.of) orelse return null;
        const id = checker.structs[owner].?.methods.get(one.kind.member.name.text) orelse return null;
        return if (checker.declared.functions[id].usesObject()) null else id;
    }
    const id = calls.declarationBehind(checker, one) orelse return null;
    const kind = checker.declared.all[id].kind;
    return if (kind == .function) kind.function else null;
}

/// Compares a function with what C calls. Both have to agree exactly, because C passes the values as they are and nobody converts them.
fn compare(checker: *Checker, value: *const tree.Expression, id: declarations.FunctionId, wanted: Wanted) Error!void {
    const name = checker.source.slice(value.at);
    const own = checker.signatures[id];
    if (checker.declared.functions[id].c != null) {
        return checker.faults.add(.not_for_c, value.at, "`{s}` is a C function itself", .{name}, "give the name of a function of your own, which can call it");
    }
    if (own.exception) |exception| {
        return checker.faults.add(.not_for_c, value.at, "`{s}` can give a `{s}`, and C knows no exceptions", .{ name, checker.typeText(exception) }, "handle it in the function with `catch`");
    }
    for (own.parameters) |kind| if (kind == .broken) return;
    for (wanted.parameters) |kind| if (kind == .broken) return;
    if (own.result == .broken or wanted.result == .broken) return;
    if (own.result == wanted.result and std.mem.eql(Type, own.parameters, wanted.parameters)) return;
    const help = try checker.print("C calls it as `{s}`", .{try shown(checker, wanted.parameters, wanted.result)});
    try checker.faults.add(.other_type, value.at, "`{s}` has the type `{s}`", .{ name, try shown(checker, own.parameters, own.result) }, help);
}

/// The type of a function, as it is written.
fn shown(checker: *Checker, parameters: []const Type, result: Type) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(checker.arena, '(');
    for (parameters, 0..) |kind, i| try out.print(checker.arena, "{s}{s}", .{ if (i == 0) "" else ", ", checker.typeText(kind) });
    try out.print(checker.arena, ") -> {s}", .{checker.typeText(result)});
    return out.items;
}

/// Checks a value in the place of the `...` (FF2). Nobody knows what the function makes of it, so only the kind of value can be looked at.
fn more(checker: *Checker, value: *const tree.Expression, position: usize, name: []const u8) Error!void {
    if (functionNamed(checker, expressions.withoutGroups(value)) != null) {
        return checker.faults.add(.not_for_c, value.at, "a function cannot stand in the place of the `...`", .{}, "it needs a parameter whose type says how C calls it");
    }
    const kind = try expressions.expression(checker, value, null);
    if (kind == .broken or kind == .bool or kind == .string or kind == .str or kind == .ptr or numbers.isNumber(kind) and kind != .decimal) return;
    if (kind.hasQuestion() and !kind.bare().isObject()) return checked.needsValue(checker, value, "argument {d} of `{s}` needs a value", .{ position + 1, name });
    const help = if (kind.bare().isObject()) "write `as ptr` behind it to give its address" else "only numbers, `bool`, texts and `ptr` can stand in the place of the `...`";
    try checker.faults.add(.not_for_c, value.at, "C cannot get {s} in the place of the `...`", .{try checker.described(kind)}, help);
}

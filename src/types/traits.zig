//! Which structs have which traits, whether their functions fit, and where an object can stand for one of a trait (9.1).
//!
//! A trait has an entry in the table of structs, without fields, and with the functions that can be called through it. So `s.area()` is found in the
//! same way whether `s` is a `Square` or a `Shape`. `fits.zig` compares two types and knows nothing of declarations, which is why the question whether a
//! `Square` can stand where a `Shape` is needed is answered here: `seen` gives the type that the value has for that place.
//!
//! The functions that a struct has to write, and copies of those that it takes over, come from `names/traits.zig`.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const Type = @import("table.zig").Type;
const checking = @import("checker.zig");
const structs = @import("structs.zig");
const all_exceptions = @import("all_exceptions.zig");
const parts = @import("../names/traits.zig");
const wants = @import("wants.zig");

const Checker = checking.Checker;
const Error = error{OutOfMemory};

/// What the table of structs says about a trait: its functions in their order, which is also that in the table of each type.
pub const Trait = struct { functions: []declarations.FunctionId };

/// Makes the entry of a trait. Nobody knows what an object of a `Shape` has to do at its end, so it counts as one that needs it.
pub fn entry(checker: *Checker, trait: *const tree.Trait) Error!structs.Struct {
    return .{ .needs_end = true, .trait = .{ .functions = try checker.arena.alloc(declarations.FunctionId, trait.functions.len) } };
}

/// Puts a function that belongs to a trait where a call finds it.
pub fn add(checker: *Checker, one: *structs.Struct, function: declarations.Function, id: declarations.FunctionId) Error!void {
    const part = function.part.?;
    const name = function.name;
    switch (part.role) {
        .open => {
            one.trait.?.functions[part.position] = id;
            // A second one of the same name has a message.
            const found = try one.methods.getOrPut(checker.arena, name.text);
            if (!found.found_existing) found.value_ptr.* = id;
        },
        // Nobody calls these.
        .checked, .wanted => {},
        // Two traits can have a function of the same name, and `wants.zig` finds the right one.
        .known => {
            const found = try one.methods.getOrPut(checker.arena, name.text);
            if (!found.found_existing) found.value_ptr.* = id;
        },
        .brought => {
            if (one.methods.get(name.text)) |other| if (checker.declared.functions[other].part) |its| {
                const owner = checker.declared.all[function.owner.?];
                const both = .{ checker.typeText(.declared(its.trait)), checker.typeText(.declared(part.trait)), name.text };
                const help = try checker.print("write a function `{s}` in `{s}`, which counts for both", .{ name.text, owner.name.text });
                return checker.faults.add(.not_as_in_trait, owner.name.at, "`{s}` and `{s}` both bring a `{s}` along", both, help);
            };
            // If a field has this name, its message is about the struct, where somebody can do something about it.
            if (one.field(name.text)) |position| {
                const help = try checker.print("the trait `{s}` brings a function of this name along; choose another name for the field", .{checker.typeText(.declared(part.trait))});
                return checker.faults.add(.declared_twice, one.fields[position].name.at, "`{s}` is already a function of the struct", .{name.text}, help);
            }
            try one.methods.put(checker.arena, name.text, id);
        },
    }
}

/// Whether a struct has a trait. For a `T`, it depends on the `where` of the function that is being read.
pub fn has(checker: *Checker, structure: declarations.Id, trait: declarations.Id) Error!bool {
    return try wants.has(checker, .declared(structure), trait);
}

/// Whether a type is a trait, also with a `*` or a `?`.
pub fn isTrait(types: anytype, kind: Type) bool {
    const id = kind.bare().declaration() orelse return false;
    return if (types.structs[id]) |one| one.trait != null else false;
}

/// The type that a value has for a place with the type `wanted`: a `*Shape` for a `*Square` where some `Shape` is needed, and otherwise its own.
pub fn seen(checker: *Checker, own: Type, wanted: Type) Error!Type {
    const from = own.bare().declaration() orelse return own;
    if (!isTrait(checker, wanted) or own.bare() == wanted.bare() or !try has(checker, from, wanted.bare().declaration().?)) return own;
    var kind = wanted.bare();
    if (own.hasStar()) kind = kind.withStar();
    return if (own.hasQuestion()) kind.withQuestion() else kind;
}

/// Reports a struct that stands where a trait is needed that it does not have (T3, T4). Gives false if it is something else.
pub fn isMissing(checker: *Checker, value: *const tree.Expression, own: Type, wanted: Type) Error!bool {
    const from = own.bare().declaration() orelse return false;
    if (!isTrait(checker, wanted) or own.bare() == wanted.bare() or checker.structs[from].?.array != null or isTrait(checker, own)) return false;
    try notImplemented(checker, value, own.bare(), wanted.bare(), "");
    return true;
}

fn notImplemented(checker: *Checker, value: *const tree.Expression, own: Type, trait: Type, comptime rest: []const u8) Error!void {
    const word = checker.typeText(own);
    const help = try checker.print("write `struct {s} impl {s}`, and the functions of the trait", .{ word, checker.typeText(trait) });
    try checker.faults.add(.not_implemented, value.at, "`{s}` does not have the trait `{s}`" ++ rest, .{ word, checker.typeText(trait) }, help);
}

/// Reports a trait without a `*` in a place that has to have room for the object (T4). Gives the type, or `broken` with a message.
pub fn withRoom(checker: *Checker, written: *const tree.Type, kind: Type, comptime what: []const u8) Error!Type {
    if (all_exceptions.isAny(checker.declared, kind)) return all_exceptions.cannotStay(checker, written, what);
    if (kind.hasStar() or !isTraitDeclared(checker, kind)) return kind;
    // A trait with a `Self` in a result can only stand behind `where`, and there it is always a type whose size is known (T7).
    if (parts.mentionsSelf(written)) return kind;
    const word = checker.typeText(kind.bare());
    const help = try checker.print("write `{s}*{s}`, which is responsible for the object", .{ if (kind.hasQuestion()) "?" else "", word });
    try checker.faults.add(.other_type, written.at, "a `{s}` cannot be " ++ what ++ ", as its objects differ in size", .{word}, help);
    return .broken;
}

/// The same question as `isTrait`, for the time before the entries of all structs are there.
fn isTraitDeclared(checker: *const Checker, kind: Type) bool {
    const id = kind.bare().declaration() orelse return false;
    return id < checker.declared.all.len and checker.declared.all[id].kind == .trait;
}

/// Reports a new object where only a name for one of a `Shape` can be. Nobody would know where it has to lie and when it ends.
pub fn onlyNamed(checker: *Checker, value: *const tree.Expression, kind: Type) Error!void {
    const word = checker.typeText(kind.bare());
    try checker.faults.add(.not_kept, value.at, "a `{s}` is only a name for an object, so nobody would have the one that is made here", .{word}, try checker.print("make it with `new` for a `*{s}`, or put it into a variable of its own type first", .{word}));
}

// ---- `as` ----

/// The type of `s as Square` (T5). Null if this is about something else than a trait.
pub fn cast(checker: *Checker, one: *const tree.Expression, from: Type, to: Type) Error!?Type {
    const is_brought = if (checker.brought) |trait| from.bare().isObject() and try has(checker, from.bare().declaration().?, trait) and to.bare().isObject() else false;
    if (!isTrait(checker, from)) {
        if (!is_brought) {
            if (!isTrait(checker, to)) return null;
            const help = if (try seen(checker, from, to) != from) "remove the `as`, as it is one already" else "";
            try checker.faults.add(.cannot_convert, one.at, "{s} cannot become {s}", .{ try checker.described(from), try checker.described(to) }, help);
            return .broken;
        }
    } else if (to == .ptr) return null;
    if (to.isObject() and !isTrait(checker, to) and checker.structs[to.declaration().?].?.array == null) {
        const trait: Type = if (is_brought) .declared(checker.brought.?) else from.bare();
        if (!try has(checker, to.declaration().?, trait.declaration().?)) {
            try notImplemented(checker, one, to, trait, ", so no object of it can be behind this name");
            return .broken;
        }
        return to.withQuestion();
    }
    const help = if (to.bare().isObject() and !isTrait(checker, to)) try checker.print("write `as {s}`, which gives a `?{s}`", .{ checker.typeText(to.bare()), checker.typeText(to.bare()) }) else "`as` can only ask for a struct that has the trait";
    try checker.faults.add(.cannot_convert, one.at, "{s} cannot become {s}", .{ try checker.described(from), try checker.described(to) }, help);
    return .broken;
}

// ---- Whether the functions fit ----

/// Compares what each struct has written with what its traits want (T1, T2, T8). It reports E0709.
pub fn compare(checker: *Checker) Error!void {
    for (checker.declared.functions, 0..) |wanted, number| {
        const part = wanted.part orelse continue;
        // `all_exceptions.zig` compares those of an exception.
        if (part.role != .wanted or part.trait == checker.declared.exception) continue;
        // The generic struct has been compared, and its copies have the same functions.
        if (checker.declared.all[wanted.owner.?].like != null) continue;
        const owner = checker.declared.all[wanted.owner.?];
        const trait = checker.typeText(.declared(part.trait));
        const name = wanted.name.text;
        const id = own: {
            const found = checker.structs[wanted.owner.?].?.methods.get(name) orelse break :own null;
            // What another trait brings along was not written by the struct.
            break :own if (checker.declared.functions[found].part == null) found else null;
        } orelse {
            const help = try checker.print("write `pub {s} {{ .. }}`", .{try firstLine(checker, @intCast(number))});
            try checker.faults.add(.not_as_in_trait, owner.name.at, "`{s}` is missing in `{s}`, which has the trait `{s}`", .{ name, owner.name.text, trait }, help);
            continue;
        };
        const at = checker.declared.functions[id].name.at;
        if (keepsAnother(checker, id, @intCast(number))) |position| {
            const parameter = checker.declared.functions[id].parameters[position].name.text;
            const help = if (part.checked == null) "only a `T` that the function does not keep can come in through a trait" else "either both keep it or none of them, as nobody else could tell who is responsible for it";
            switch (part.checked == null) {
                inline else => |is_open| try checker.faults.add(.not_as_in_trait, at, if (is_open) "`{s}` keeps `{s}`, and without a body in the trait `{s}` it can only use it" else "`{s}` does something else with `{s}` than the body in the trait `{s}`", .{ name, parameter, trait }, help),
            }
            continue;
        }
        if (!isSame(checker, id, @intCast(number))) {
            const help = try checker.print("write `{s}`", .{try firstLine(checker, @intCast(number))});
            try checker.faults.add(.not_as_in_trait, at, "`{s}` is different from that of the trait `{s}`", .{ name, trait }, help);
        } else if (checker.results[id].gives_part) {
            // M12a: whoever calls it through the trait has no body to look into.
            try checker.faults.add(.not_as_in_trait, at, "`{s}` gives an object that exists, and through the trait `{s}` it is always a new one", .{ name, trait }, "write `.copy()` behind what it returns");
        }
    }
}

/// The parameter of the type `T` that one of the two functions keeps and the other one only uses. Null if there is none.
fn keepsAnother(checker: *const Checker, id: declarations.FunctionId, other: declarations.FunctionId) ?usize {
    const a = checker.signatures[id];
    const b = checker.signatures[other];
    if (a.parameters.len != b.parameters.len) return null;
    for (a.parameters, b.parameters, 0..) |own, wanted, position| {
        if (own.bare() != wanted.bare()) continue;
        const takes = position < a.takes.len and a.takes[position];
        const is_other = takes != (position < b.takes.len and b.takes[position]);
        if (if (own.hasStar() or wanted.hasStar()) own.hasStar() != wanted.hasStar() and checker.declared.isParameter(own) else is_other) return position;
    }
    return null;
}

fn isSame(checker: *const Checker, id: declarations.FunctionId, other: declarations.FunctionId) bool {
    const a = checker.signatures[id];
    const b = checker.signatures[other];
    if (checker.declared.functions[id].usesObject() != checker.declared.functions[other].usesObject()) return false;
    if (a.parameters.len != b.parameters.len or (a.exception == null) != (b.exception == null)) return false;
    // A type with a message fits everywhere.
    if (a.exception != null and !isEqual(a.exception.?, b.exception.?)) return false;
    for (a.parameters, b.parameters) |own, wanted| if (!isEqual(own, wanted)) return false;
    return isEqual(a.result, b.result);
}

fn isEqual(a: Type, b: Type) bool {
    return a == b or a == .broken or b == .broken;
}

/// The first line of a function as a struct has to write it.
fn firstLine(checker: *Checker, id: declarations.FunctionId) Error![]const u8 {
    const function = checker.declared.functions[id];
    const signature = checker.signatures[id];
    var out: std.ArrayList(u8) = .empty;
    try out.print(checker.arena, "fn {s}(", .{function.name.text});
    for (function.parameters, signature.parameters, 0..) |parameter, kind, position| {
        try out.print(checker.arena, "{s}{s}: {s}", .{ if (position == 0) "" else ", ", parameter.name.text, checker.typeText(kind) });
    }
    try out.appendSlice(checker.arena, "): ");
    if (signature.exception) |exception| try out.print(checker.arena, "{s}!", .{checker.typeText(exception)});
    try out.appendSlice(checker.arena, checker.typeText(signature.result));
    return out.items;
}

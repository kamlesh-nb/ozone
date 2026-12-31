//! What a type can do for generic code: the rules of `where` (N3, N3a, N3b).
//!
//! A `where T: Named` has two sides. Inside of the function, it is a fact, because only types with that trait ever come in: `known` finds the functions that a `T`
//! has because of it. Whoever calls the function, or writes `Best<Door>`, has to make sure that it is true, and `check` reports if it is not (E0308).
//!
//! `has` is the question behind both. For a `T`, it looks at the `where` of the function that is being read, as another function can say something else about
//! the same `T`. For every other type, the answer is always the same.

const std = @import("std");
const files = @import("../source/files.zig");
const declarations = @import("../names/declarations.zig");
const parts = @import("../names/traits.zig");
const copying = @import("copying.zig");
const enums = @import("enums.zig");
const trait_types = @import("trait_types.zig");
const own_values = @import("values.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};
const Want = parts.Want;

/// The types that stand for the type parameters of a function, and for those of its struct or enum.
pub const Given = struct {
    own: []const Type = &.{},
    outer: []const Type = &.{},
    /// The type parameters for which `own` stands. A trait such as `Source<T>` can have them in it.
    from: []const Type = &.{},

    fn behind(given: Given, want: Want) Type {
        return if (want.of == .own) given.own[want.position] else given.outer[want.position];
    }
};

/// Whether a type has a trait at the place that is being read, so that it can stand for a `T` with that trait.
pub fn has(checker: *Checker, kind: Type, trait: declarations.Id) Error!bool {
    if (kind.hasQuestion()) return false;
    if (checker.declared.isParameter(kind)) return isFact(checker, kind, trait);
    return try hasBare(checker, kind.bare(), trait) and fitsStar(checker, kind, trait) == .fits;
}

/// The same without the question whether the object comes from `new`.
fn hasBare(checker: *Checker, kind: Type, trait: declarations.Id) Error!bool {
    if (try own_values.hasItself(checker, kind, trait)) |answer| return answer;
    if (kind.enumeration()) |id| return trait == checker.declared.exception and checker.declared.isException(id);
    const id = kind.declaration() orelse return false;
    if (id == trait) return true;
    try trait_types.settle(checker, id);
    if (std.mem.indexOfScalar(declarations.Id, checker.declared.all[id].traits, trait) == null) return false;
    // A function for the trait can have a `where` of its own, which leaves it out in some copies.
    for (checker.declared.functions, 0..) |one, number| {
        if (one.owner != id or one.wants.len == 0 or one.kind != .method) continue;
        for (checker.declared.all[trait].kind.trait.functions) |open| {
            if (std.mem.eql(u8, open.signature.name.text, one.name.text) and !try holds(checker, @intCast(number), .here)) return false;
        }
    }
    return true;
}

const Star = enum { fits, needs_none, needs_one };

/// Whether the functions of a trait work for an object from `new`, or only for one. A function with the result `Self` gives a `User` and never a `*User`, and one
/// that takes a `*Self` wants to be responsible for it.
fn fitsStar(checker: *const Checker, kind: Type, trait: declarations.Id) Star {
    for (checker.declared.all[trait].kind.trait.functions) |one| {
        if (kind.hasStar()) {
            if (one.signature.result) |result| if (parts.mentionsSelf(result)) return .needs_none;
        } else if (kind.isObject()) for (one.signature.parameters) |parameter| {
            if (parameter.type.kind == .pointer and parts.mentionsSelf(parameter.type)) return .needs_one;
        };
    }
    return .fits;
}

/// Whether the function or the struct that is being read has a `where` that says this about a `T`.
pub fn isFact(checker: *const Checker, kind: Type, trait: declarations.Id) bool {
    return switch (checker.generics.current orelse return false) {
        .type => |id| says(checker.declared.all[id].wants, .{ .own = checker.declared.all[id].given }, kind, trait),
        .function => |id| {
            const one = checker.declared.functions[id];
            const owner = if (one.owner) |number| checker.declared.all[number] else return says(one.wants, .{ .own = one.given }, kind, trait);
            return says(one.wants, .{ .own = one.given, .outer = owner.given }, kind, trait) or says(owner.wants, .{ .own = owner.given }, kind, trait);
        },
    };
}

fn says(all: []const Want, given: Given, kind: Type, trait: declarations.Id) bool {
    for (all) |want| if (want.trait == trait and given.behind(want).bare() == kind.bare()) return true;
    return false;
}

/// Whether what the `where` of a method asks of the types of its struct is true for them (N3b). For a `T`, it is either looked up what is known about it `here`,
/// or whether the method can exist `inside` of the struct at all. That is so if any `where` asks the same of this `T`. In `fn f<T>(c: Cell<T>)` without one, nobody
/// can ever call a method of `c` that needs more.
pub fn holds(checker: *Checker, id: declarations.FunctionId, place: enum { here, inside }) Error!bool {
    const one = checker.declared.functions[id];
    const outer = if (one.owner) |owner| checker.declared.all[owner].given else return true;
    for (one.wants) |want| {
        if (want.of == .own) continue;
        if (place == .inside and checker.declared.isParameter(outer[want.position])) {
            const parameter = checker.declared.all[outer[want.position].bare().declaration() orelse outer[want.position].bare().enumeration().?];
            if (std.mem.indexOfScalar(declarations.Id, parameter.traits, want.trait) == null) return false;
            continue;
        }
        if (!try has(checker, outer[want.position], want.trait)) return false;
    }
    return true;
}

/// Checks that the types have the traits that somebody asks of them. `name` is whose `where` it is. Gives false if there is a message.
pub fn check(checker: *Checker, at: files.Range, all: []const Want, given: Given, name: []const u8) Error!bool {
    for (all) |want| {
        const kind = given.behind(want);
        if (kind == .broken) continue;
        const needed = try trait_types.traitFor(checker, want.trait, given.from, given.own, at) orelse return false;
        if (try has(checker, kind, needed)) continue;
        const word = checker.typeText(kind);
        const trait = if (checker.declared.all[needed].given.len > 0) checker.declared.all[needed].full else checker.declared.all[needed].name.text;
        const help = help: {
            if (checker.declared.all[needed].given.len > 0) if (try trait_types.same(checker, kind, needed)) |other| if (other != needed) {
                break :help try checker.print("it has `{s}`, and a type has this trait only once", .{checker.declared.all[other].full});
            };
            if (checker.declared.isParameter(kind)) break :help try checker.print("write `where {s}: {s}` here as well", .{ word, trait });
            const id = kind.bare().declaration() orelse {
                if (!checker.declared.language.has(want.trait)) break :help "only a struct can have it";
                if (kind.bare() == .ptr) break :help "an address has none of these traits";
                if (kind.enumeration()) |enumeration| if (enums.addressIn(checker, enumeration)) |carried| break :help try enums.whyAddress(checker, carried, trait);
                if (kind.enumeration()) |enumeration| if (checker.declared.isException(enumeration)) break :help "an exception has none of these traits";
                break :help "`bool` and enums have only `Equal` and `Hash`";
            };
            if (try hasBare(checker, kind.bare(), needed)) switch (fitsStar(checker, kind, needed)) {
                .needs_none => break :help try checker.print("a function of `{s}` gives a new `Self`, which is made without `new`; use `{s}`", .{ trait, checker.typeText(kind.bare()) }),
                .needs_one => break :help try checker.print("a function of `{s}` takes a `*Self`; use `*{s}`", .{ trait, word }),
                .fits => {},
            };
            if (want.trait == checker.declared.language.copy) break :help if (try copying.whyNot(checker, id)) |why| try checker.print("{s}; {s}", .{ why.text, why.help }) else "its own `copy` has another form";
            if (id >= checker.declared.all.len or checker.declared.all[id].kind != .structure) break :help "only a struct can have it";
            if (std.mem.indexOfScalar(declarations.Id, checker.declared.all[id].traits, needed) != null) break :help "its functions for this trait have a `where` that is not true for these types";
            break :help try checker.print("write `struct {s} impl {s}`, and the functions of the trait", .{ checker.declared.all[id].name.text, trait });
        };
        try checker.faults.add(.not_implemented, at, "`{s}` does not have the trait `{s}`, which `{s}` needs", .{ word, trait, name }, help);
        return false;
    }
    return true;
}

/// Whether the answer depends on the fields and methods of a struct, as it does for `Copy`.
pub fn needsFields(checker: *const Checker, all: []const Want, given: Given) bool {
    for (all) |want| {
        const kind = given.behind(want);
        if (want.trait == checker.declared.language.copy and kind.isObject() and !checker.declared.isParameter(kind)) return true;
    }
    return false;
}

/// Whether a call can go to a function of a `T`: only if a `where` says here that the `T` has the trait. Gives the function, which can be another one than
/// `first` if two traits have one with the same name.
pub fn known(checker: *const Checker, kind: Type, first: declarations.FunctionId) ?declarations.FunctionId {
    return knownFor(checker, kind, first, null);
}

/// The same for the function of one certain trait.
pub fn knownFor(checker: *const Checker, kind: Type, first: declarations.FunctionId, trait: ?declarations.Id) ?declarations.FunctionId {
    const one = checker.declared.functions[first];
    for (checker.declared.functions, 0..) |other, id| {
        const part = other.part orelse continue;
        if (part.role != .known or other.owner != one.owner or !std.mem.eql(u8, other.name.text, one.name.text)) continue;
        if (trait != null and trait != part.trait) continue;
        if (isFact(checker, kind, part.trait)) return @intCast(id);
    }
    return null;
}

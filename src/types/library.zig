//! The functions of the library that are called on a value which is no object: `line.trim()` and `price.round(2)` (V7b, V5e).
//!
//! For the compiler, a text and a `decimal` are values without methods. Their functions are ordinary ones in the modules `std.string` and `std.decimal`, which every
//! program knows (X8). One that is called on the value has it as its first parameter, with the name `self`. `calls.zig` comes here when such a value stands in
//! front of the point, and goes on with what is found as with a method of a struct.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const modules = @import("../names/modules.zig");
const declarations = @import("../names/declarations.zig");
const similar = @import("../names/similar.zig");
const calls = @import("calls.zig");
const expressions = @import("expressions.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// The module with the functions for a type, or null if there is none.
fn moduleFor(checker: *const Checker, kind: Type) ?modules.Id {
    const all = checker.declared.modules;
    return if (kind.isText()) all.string else if (kind == .decimal) all.decimal else null;
}

/// Finds what `line.trim()` calls. `found` is the type in front of the point. Null if there is a message.
pub fn method(checker: *Checker, target: *const tree.Expression, found: Type) Error!?calls.Called {
    const member = target.kind.member;
    const id = function(checker, found, member.name.text) orelse {
        if (found.isText() and std.mem.eql(u8, member.name.text, "length")) {
            try checker.faults.add(.not_a_function, member.name.at, "`length` is a number and no function", .{}, "write it without the brackets");
        } else _ = try calls.noMember(checker, member.name, found, "method");
        return null;
    };
    if (!usesSelf(checker, id)) {
        try checker.faults.add(.no_such_member, member.name.at, "`{s}` is not called on a text", .{member.name.text}, try checker.print("write `string.{s}(..)`", .{member.name.text}));
        return null;
    }
    // One that is written in the program goes into a `string` as it is. Behind a `?.`, the value is taken out first.
    if (found == .str and !member.optional) try expressions.convert(checker, member.of, .str, .string);
    return .{ .method = id };
}

/// Finds what `string.parseInt("5")` calls. Null if there is a message.
pub fn alone(checker: *Checker, name: tree.Name) Error!?calls.Called {
    const id = function(checker, .string, name.text) orelse {
        const word = try nearest(checker, .string, name.text);
        try checker.faults.add(.no_such_member, name.at, "there is no `string.{s}`", .{name.text}, if (word) |one| try checker.print("did you mean `{s}`?", .{one}) else "check the spelling");
        return null;
    };
    if (!usesSelf(checker, id)) return .{ .function = id };
    try checker.faults.add(.no_such_member, name.at, "`{s}` is called on a text", .{name.text}, try checker.print("write the text in front of the point: `name.{s}(..)`", .{name.text}));
    return null;
}

/// A function for this type that a program can use.
pub fn function(checker: *const Checker, kind: Type, name: []const u8) ?declarations.FunctionId {
    const known = checker.declared.offered[moduleFor(checker, kind) orelse return null].get(name) orelse return null;
    if (known.means != .declaration) return null;
    const one = checker.declared.all[known.means.declaration].kind;
    return if (one == .function) one.function else null;
}

fn usesSelf(checker: *const Checker, id: declarations.FunctionId) bool {
    const parameters = checker.declared.functions[id].parameters;
    return parameters.len > 0 and std.mem.eql(u8, parameters[0].name.text, "self");
}

/// The function whose name is most like this one, for a message.
pub fn nearest(checker: *const Checker, kind: Type, name: []const u8) Error!?[]const u8 {
    var search: similar.Search = .start(name);
    if (moduleFor(checker, kind)) |id| for (checker.declared.offered[id].keys()) |other| search.look(other);
    return search.best;
}

/// Whether something of `string` is called here. The name is known everywhere (X8), and no value.
pub fn isOfString(target: *const tree.Expression) bool {
    if (target.kind != .member or target.kind.member.optional) return false;
    const of = expressions.withoutGroups(target.kind.member.of);
    return of.kind == .name and std.mem.eql(u8, of.kind.name, "string");
}

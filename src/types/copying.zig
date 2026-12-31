//! Whether an object can be copied, and why not (M6, M6a).
//!
//! `a.copy()` gives everything in the object a second time. That works for numbers and texts, but not for an object somebody is responsible for, and
//! not for one with a `deinit`, because both objects would end what is there only once. A struct can say itself how it is copied, with a `copy` of its own, and
//! then the object around it can be copied as well. `calls.zig` asks this file for each `a.copy()`, and `middle/copying.zig` makes the steps.

const std = @import("std");
const declarations = @import("../names/declarations.zig");
const structs = @import("structs.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// What stands in the way of a copy, and what can be done about it.
pub const Reason = struct { text: []const u8, help: []const u8 };

/// Why the objects of a struct or an array cannot be copied, or null if they can. The struct has no `copy` of its own, or this is not asked.
pub fn whyNot(checker: *Checker, id: declarations.Id) Error!?Reason {
    const one = checker.structs[id].?;
    const own_copy = "give the struct a `copy` of its own";
    if (one.trait != null) return .{ .text = "nobody knows its type here", .help = "give the trait a function that makes a new one" };
    if (one.deinit != null) return .{ .text = "it has a `deinit`", .help = own_copy };
    if (one.array) |shape| {
        const other = "make a new one, with the elements that it needs";
        if (shape.element.hasStar()) return .{ .text = "its elements belong to it", .help = other };
        const inner = shape.element.bare().declaration() orelse return null;
        const why = try whyNotInside(checker, inner) orelse return null;
        return .{ .text = "its elements cannot be copied", .help = if (why.is_own) why.reason.help else other };
    }
    for (one.fields) |field| {
        const lying = structs.inside(checker.structs, field.type);
        if (lying.hasStar()) return .{ .text = try checker.print("its field `{s}` is a `{s}`", .{ field.name.text, checker.typeText(field.type) }), .help = own_copy };
        const inner = lying.bare().declaration() orelse continue;
        const why = try whyNotInside(checker, inner) orelse continue;
        return .{ .text = try checker.print("its field `{s}` cannot be copied", .{field.name.text}), .help = if (why.is_own) why.reason.help else own_copy };
    }
    return null;
}

/// Whether there is a copy of such an object: with its own `copy`, or with the one that every struct and array has.
pub fn can(checker: *Checker, id: declarations.Id) Error!bool {
    return try whyNotInside(checker, id) == null;
}

/// The same for an object that lies in another one. There, its own `copy` counts, but only if it can be called without knowing anything about it.
fn whyNotInside(checker: *Checker, id: declarations.Id) Error!?struct { reason: Reason, is_own: bool } {
    const function = checker.structs[id].?.methods.get("copy") orelse {
        return if (try whyNot(checker, id)) |reason| .{ .reason = reason, .is_own = false } else null;
    };
    const signature = checker.signatures[function];
    const own: Type = .declared(id);
    const fits = checker.declared.functions[function].usesObject() and signature.needed == 1 and signature.parameters[0] == own and
        signature.result == own and signature.exception == null and !checker.results[function].gives_part;
    if (fits) return null;
    const word = checker.typeText(own);
    const help = try checker.print("write the `copy` of `{s}` as `fn copy(self: {s}): {s}`, and let it give a new object", .{ word, word, word });
    return .{ .reason = .{ .text = "", .help = help }, .is_own = true };
}

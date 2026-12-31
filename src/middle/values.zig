//! The steps for what the four traits of the language give (N6 to N8): `5.hash()`, `a == b` for two objects, and the hash of an enum.
//!
//! `types/values.zig` has found out what is meant. For a value, `equals` and `less` are the same step as the operator, and `copy` gives the value itself. For
//! two objects, the operator becomes a call of the function that the struct has written.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const own_values = @import("../types/values.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const cases = @import("cases.zig");
const given = @import("given.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// The call of a function that a value has by itself. `wanted` is the variable for the result, if there is one already.
pub fn call(builder: *Builder, at: files.Range, one: own_values.Call, of: *const tree.Expression, is_optional: bool, written: []const *tree.Expression, wanted: ?steps.VariableId) Error!void {
    const value = try cases.inFront(builder, of, is_optional);
    const to = wanted orelse try builder.variable("value", own_values.resultFor(one));
    switch (one.what) {
        .equals, .less => try builder.between(at, to, if (one.what == .equals) .@"==" else .@"<", .{ .made = value }, written[0]),
        .hash => try hash(builder, at, one.type, value, to),
        .copy => try builder.step(at, .{ .assign = .{ .to = to, .value = value } }),
    }
}

/// Puts the hash of a value into a variable.
pub fn hash(builder: *Builder, at: files.Range, kind: Type, value: steps.Operand, to: steps.VariableId) Error!void {
    if (kind.enumeration()) |id| {
        _ = try given.call(builder, at, .{ .enumeration = id, .what = .hash }, &.{value}, to);
        return;
    }
    const found = own_values.hashFor(builder.program.declared, kind);
    var argument = value;
    if (found.type != kind) {
        const fitting = try builder.variable("value", found.type);
        try builder.step(at, if (kind.isText()) .{ .assign = .{ .to = fitting, .value = value } } else .{ .cast = .{ .to = fitting, .value = value } });
        argument = .{ .copy = fitting };
    }
    const arguments = try builder.program.arena.dupe(steps.Operand, &.{argument});
    try builder.step(at, .{ .call = .{ .to = to, .function = try builder.program.number(.{ .function = found.function }), .arguments = arguments } });
}

/// Compares two objects with the function of their struct. Both sides are there already, from left to right.
pub fn compare(builder: *Builder, at: files.Range, to: steps.VariableId, one: own_values.Comparison, left: steps.Operand, right: steps.Operand) Error!void {
    const arguments = try builder.program.arena.dupe(steps.Operand, if (one.swapped) &.{ right, left } else &.{ left, right });
    const answer = if (one.negated) try builder.variable("value", .bool) else to;
    try builder.step(at, .{ .call = .{ .to = answer, .function = try builder.program.number(.{ .function = one.function }), .arguments = arguments } });
    if (one.negated) try builder.step(at, .{ .before = .{ .to = to, .sign = .@"!", .value = .{ .copy = answer } } });
}

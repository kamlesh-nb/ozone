//! Values that become a text: templates and `console.log` (V7c, V7g, V7k).
//!
//! `builder.zig` comes here for both. They are the same apart from their end: the values are calculated from left to right, and then a single step takes all
//! of them. So a template gets its memory once and not for each part, and `console.log` of a template needs none at all.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const expressions = @import("../types/expressions.zig");
const texts = @import("../types/texts.zig");
const steps = @import("steps.zig");
const given = @import("given.zig");
const builders = @import("builder.zig");

const Builder = builders.Builder;
const Error = error{OutOfMemory};

/// `` `..${a}..` ``.
pub fn template(builder: *Builder, one: *const tree.Expression, to: steps.VariableId) Error!void {
    const parts = try partsIn(builder, one);
    // With a single text in it, nothing has to be put together.
    if (parts.len == 1 and parts[0].kind(builder.variables.items) == .string) return builder.step(one.at, .{ .assign = .{ .to = to, .value = parts[0] } });
    try builder.step(one.at, .{ .template = .{ .to = to, .parts = parts } });
}

/// `console.log(value)`.
pub fn log(builder: *Builder, at: files.Range, value: *const tree.Expression) Error!void {
    const inner = expressions.withoutGroups(value);
    const parts = if (inner.kind == .template and !builder.program.types.known.contains(inner)) try partsIn(builder, inner) else one: {
        const one = try builder.program.arena.alloc(steps.Operand, 1);
        one[0] = try simple(builder, value);
        break :one one;
    };
    try builder.step(at, .{ .print = .{ .parts = parts } });
}

/// Calculates the values of a template. Known ones that stand beside each other become one.
fn partsIn(builder: *Builder, one: *const tree.Expression) Error![]const steps.Operand {
    const arena = builder.program.arena;
    var all: std.ArrayList(steps.Operand) = .empty;
    var known: std.ArrayList(u8) = .empty;
    for (one.kind.template.parts) |part| switch (part) {
        .text => |source| try known.appendSlice(arena, try texts.withoutEscapes(arena, source)),
        .value => |value| {
            const operand = try simple(builder, value);
            if (operand == .known) {
                try known.appendSlice(arena, operand.known.value.text);
                continue;
            }
            if (known.items.len > 0) try all.append(arena, .{ .known = .{ .type = .string, .value = .{ .text = known.items } } });
            known = .empty;
            try all.append(arena, operand);
        },
    };
    if (known.items.len > 0) try all.append(arena, .{ .known = .{ .type = .string, .value = .{ .text = known.items } } });
    return all.items;
}

/// A value for the step. One that is known becomes its text, and so does an enum whose cases carry something, by its `toString`.
fn simple(builder: *Builder, value: *const tree.Expression) Error!steps.Operand {
    const operand = try builder.operand(value);
    if (operand != .known) {
        const id = operand.kind(builder.variables.items).enumeration() orelse return operand;
        if (!builder.program.types.enums[id].?.carries()) return operand;
        return .{ .copy = try given.call(builder, value.at, .{ .enumeration = id, .what = .toString }, &.{operand}, null) };
    }
    const text = try texts.shown(builder.program.arena, builder.program.types, operand.known.type, operand.known.value);
    return .{ .known = .{ .type = .string, .value = .{ .text = text } } };
}

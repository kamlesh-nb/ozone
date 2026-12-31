//! The part of the builder that knows arrays: how one is made, and how `for (x in xs)` goes through it.
//!
//! An array is an object whose elements lie in a row, so `objects.zig` does almost everything for it, also `a[i] = x`. What is left are the two ways to
//! write a new one. The values of `[a, b, c]` are worked out first and go into the array in one step. `[x; N]` means the same as `x` written `N` times
//! (V7o). If it cannot make a difference, `x` is worked out once and one step fills the array. Otherwise there is a loop, which works it out for each
//! element, and until the last one is there, the array is not complete.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const expressions = @import("../types/expressions.zig");
const arrays = @import("../types/arrays.zig");
const calls = @import("../types/calls.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const Builder = @import("builder.zig").Builder;
const leaving = @import("leaving.zig");
const objects = @import("objects.zig");

const Error = error{OutOfMemory};

fn shapeBehind(builder: *const Builder, kind: Type) arrays.Shape {
    return builder.program.types.structs[kind.bare().declaration().?].?.array.?;
}

/// The number of elements of an array. Null for a value that is none.
pub fn lengthBehind(builder: *const Builder, value: *const tree.Expression) ?u32 {
    const types = builder.program.types;
    const id = types.expressions.get(expressions.withoutGroups(value)).?.bare().declaration() orelse return null;
    return (types.structs[id].?.array orelse return null).length;
}

/// Makes an array in the place that `to` has or names.
pub fn make(builder: *Builder, inner: *const tree.Expression, to: steps.VariableId) Error!void {
    const shape = shapeBehind(builder, builder.variables.items[to].type);
    if (shape.length == 0) return builder.step(inner.at, .{ .list = .{ .to = to, .values = &.{} } });
    if (inner.kind == .array) return list(builder, inner, to, shape.element);
    const value = inner.kind.filled.value;
    if (shape.element.bare().isObject() or !isAlike(value)) return round(builder, inner.at, value, to, shape);
    try builder.step(inner.at, .{ .fill = .{ .to = to, .value = try builder.operand(value) } });
}

/// Whether a value is the same each time, and nothing else happens when it is worked out.
fn isAlike(value: *const tree.Expression) bool {
    return switch (value.kind) {
        .number, .truth, .text, .character, .name, .missing => true,
        .group => |inner| isAlike(inner),
        .member => |member| isAlike(member.of),
        .element => |element| isAlike(element.of) and isAlike(element.position),
        .cast => |cast| isAlike(cast.value),
        .before => |before| before.sign != .@"try" and isAlike(before.value),
        .between => |between| isAlike(between.left) and isAlike(between.right),
        .choice => |choice| isAlike(choice.condition) and isAlike(choice.then) and isAlike(choice.otherwise),
        .template => |template| for (template.parts) |part| {
            if (part == .value and !isAlike(part.value)) break false;
        } else true,
        .fallback => |fallback| isAlike(fallback.value) and fallback.otherwise == .value and isAlike(fallback.otherwise.value),
        else => false,
    };
}

/// `[a, b, c]`: all values from left to right, and then the array.
fn list(builder: *Builder, inner: *const tree.Expression, to: steps.VariableId, element: Type) Error!void {
    const values = inner.kind.array;
    const all = try builder.program.arena.alloc(steps.Operand, values.len);
    if (!element.bare().isObject()) {
        for (values, all) |value, *found| found.* = try builder.operand(value);
        return builder.step(inner.at, .{ .list = .{ .to = to, .values = all } });
    }
    const needs_end = try builder.program.needsEnd(element);
    // If a value behind it leaves, one that is there already has to end.
    var held: std.ArrayList(usize) = .empty;
    for (values, all, 1..) |value, *found, next| {
        const from = try objects.forGood(builder, value, element);
        found.* = .{ .move = from };
        if (needs_end and from >= builder.written and leaving.anyLeaves(builder, values[next..])) try held.append(builder.program.arena, try leaving.hold(builder, value.at, from));
    }
    try builder.step(inner.at, .{ .list = .{ .to = to, .values = all } });
    while (held.pop()) |position| leaving.handedOn(builder, position);
}

/// `[x; N]` with an `x` that has to be worked out for each element.
fn round(builder: *Builder, at: files.Range, value: *const tree.Expression, to: steps.VariableId, shape: arrays.Shape) Error!void {
    const arena = builder.program.arena;
    const index = try startIndex(builder, at);
    // If `x` leaves, the elements that are there have to end.
    const held: ?usize = if (try builder.program.needsEnd(shape.element) and leaving.canLeave(builder, value)) held: {
        try leaving.add(builder, at, .{ .elements = .{ .of = to, .count = index } });
        break :held builder.ends.items.len - 1;
    } else null;
    const head = try builder.newBlock();
    const inside = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.end(.{ .goto = head });
    builder.begin(head);
    try builder.compare(at, .@"<", index, .{ .known = .{ .type = .int, .value = .{ .whole = shape.length } } }, inside, behind);
    builder.begin(inside);
    const first = builder.ends.items.len;
    const place: steps.Place = .{ .of = to, .path = try arena.dupe(u32, &.{0}), .index = .{ .copy = index } };
    if (shape.element.bare().isObject()) {
        const from = try objects.forGood(builder, value, shape.element);
        try builder.step(value.at, .{ .move = .{ .to = place, .from = from } });
    } else try builder.step(value.at, .{ .set = .{ .to = place, .value = try builder.operand(value) } });
    try leaving.close(builder, first);
    if (!builder.ended) {
        try builder.step(at, .{ .count = .{ .to = index } });
        builder.end(.{ .goto = head });
    }
    builder.begin(behind);
    if (held) |position| leaving.handedOn(builder, position);
    try builder.step(at, .{ .full = .{ .of = to, .path = &.{} } });
}

/// A loop over all positions of an array, for steps that nobody has written.
pub const Round = struct { index: steps.VariableId, head: steps.BlockId, behind: steps.BlockId };

pub fn beginRound(builder: *Builder, at: files.Range, length: u32) Error!Round {
    const index = try startIndex(builder, at);
    const head = try builder.newBlock();
    const inside = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.end(.{ .goto = head });
    builder.begin(head);
    try builder.compare(at, .@"<", index, .{ .known = .{ .type = .int, .value = .{ .whole = length } } }, inside, behind);
    builder.begin(inside);
    return .{ .index = index, .head = head, .behind = behind };
}

pub fn endRound(builder: *Builder, at: files.Range, one: Round) Error!void {
    try builder.step(at, .{ .count = .{ .to = one.index } });
    builder.end(.{ .goto = one.head });
    builder.begin(one.behind);
}

fn startIndex(builder: *Builder, at: files.Range) Error!steps.VariableId {
    const index = try builder.variable("index", .int);
    try builder.step(at, .{ .assign = .{ .to = index, .value = .{ .known = .{ .type = .int, .value = .{ .whole = 0 } } } } });
    return index;
}

/// `for (x in xs)` (C9). The loop keeps the array under a name of its own, because `xs` can get another one in the body. LLVM sees that the
/// position is always inside, so it costs nothing to ask.
pub fn goThrough(builder: *Builder, at: files.Range, loop: *const tree.ForEach) Error!void {
    const arena = builder.program.arena;
    const source = try objects.object(builder, loop.from);
    const kind = builder.variables.items[source].type;
    const array = try builder.variable("array", kind);
    builder.variables.items[array].is_name = true;
    try builder.step(loop.from.at, .{ .name = .{ .to = array, .from = .{ .of = source, .path = &.{} } } });
    const index = try startIndex(builder, loop.from.at);
    const head = try builder.newBlock();
    const first = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.end(.{ .goto = head });
    builder.begin(head);
    try builder.compare(at, .@"<", index, .{ .known = .{ .type = .int, .value = .{ .whole = shapeBehind(builder, kind).length } } }, first, behind);
    builder.begin(first);
    const element = builder.program.meanings.counted.get(loop).?;
    const from: steps.Place = .{ .of = array, .path = try arena.dupe(u32, &.{0}), .index = .{ .copy = index } };
    if (builder.variables.items[element].type.bare().isObject()) {
        builder.variables.items[element].is_name = true;
        try builder.step(loop.from.at, .{ .name = .{ .to = element, .from = from } });
    } else try builder.step(loop.from.at, .{ .read = .{ .to = element, .from = from } });
    try builder.loops.append(arena, .{ .behind = behind, .first = builder.ends.items.len });
    try builder.body(loop.body);
    try builder.endRound();
    if (!builder.ended) {
        try builder.step(at, .{ .count = .{ .to = index } });
        builder.end(.{ .goto = head });
    }
    builder.endLoop();
}

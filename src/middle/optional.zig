//! The part of the builder that knows values which can be missing: `a != undefined`, `a ?? b`, `a?.b` and `while (let x = f())`.
//!
//! All four ask whether there is a value and go one of two ways. The question is always the step `has`, and a block that asks ends with it, so that the
//! checks know the answer on both ways. A variable and a field of one are asked where they are, because the checks have to see which one it is.
//! Everything else gets a variable first. If that has a new object, the file also sees to it that the object goes on to somebody or ends.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const calls = @import("../types/calls.zig");
const expressions = @import("../types/expressions.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const objects = @import("objects.zig");
const leaving = @import("leaving.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// Where a chain goes on if one of its objects is missing, and how long the list of `leaving.zig` was at its first `?.`. What the chain has made in front of
/// that is there on both ways and ends with the statement. What comes behind it is only there if the chain goes on, so it ends with the chain.
pub const Skip = struct { block: steps.BlockId, first: ?usize = null };

/// The place of a `?T`. A name and a field are asked where they are, and everything else gets a variable. `is_new` says that it is a variable which has a new object, and that nobody else knows it.
const Asked = struct { place: steps.Place, is_new: bool = false };

pub fn find(builder: *Builder, value: *const tree.Expression) Error!Asked {
    const inner = expressions.withoutGroups(value);
    if (!calls.isChain(inner)) if (rootVariable(builder, inner)) |id| {
        return .{ .place = if (inner.kind == .name) .{ .of = id, .path = &.{} } else try objects.place(builder, inner) };
    };
    const kind = builder.program.types.expressions.get(inner).?;
    const is_object = kind.bare().isObject();
    const is_new = is_object and calls.makesObject(builder.program.types, inner);
    const result = try builder.variable("value", if (is_object and !is_new) kind.withoutStar() else kind);
    builder.variables.items[result].is_name = is_object and !is_new;
    try builder.store(value.at, result, value);
    return .{ .place = .{ .of = result, .path = &.{} }, .is_new = is_new };
}

/// The variable to which a name or a field belongs, if it is one.
fn rootVariable(builder: *const Builder, inner: *const tree.Expression) ?steps.VariableId {
    if (inner.kind != .name and inner.kind != .member) return null;
    const root = calls.root(inner);
    if (root.kind != .name) return null;
    const meaning = builder.program.meanings.names.get(root) orelse return null;
    return if (meaning == .variable) meaning.variable else null;
}

// ---- Questions ----

/// `to = a != undefined`.
pub fn answer(builder: *Builder, at: files.Range, value: *const tree.Expression, to: steps.VariableId) Error!void {
    const from = try find(builder, value);
    try builder.step(at, .{ .has = .{ .to = to, .from = from.place } });
    try endNew(builder, at, from);
}

/// Goes to `yes` if there is a value, and to `no` otherwise. The objects without a name that the question needed end before the ways part (M1a).
pub fn decide(builder: *Builder, at: files.Range, value: *const tree.Expression, yes: steps.BlockId, no: steps.BlockId) Error!void {
    const first = builder.ends.items.len;
    const result = try builder.variable("value", .bool);
    try answer(builder, at, value, result);
    try leaving.close(builder, first);
    builder.end(.{ .branch = .{ .condition = .{ .copy = result }, .yes = yes, .no = no } });
}

/// Ends a new object about which somebody has only asked.
fn endNew(builder: *Builder, at: files.Range, from: Asked) Error!void {
    if (from.is_new and try builder.program.needsEnd(builder.variables.items[from.place.of].type)) try builder.step(at, .{ .end = from.place.of });
}

/// Goes to `yes` if there is something at a place, and to `no` otherwise.
pub fn askFor(builder: *Builder, at: files.Range, from: steps.Place, yes: steps.BlockId, no: steps.BlockId) Error!void {
    const result = try builder.variable("value", .bool);
    try builder.step(at, .{ .has = .{ .to = result, .from = from } });
    builder.end(.{ .branch = .{ .condition = .{ .copy = result }, .yes = yes, .no = no } });
}

/// Puts what is there into a variable. It goes there for good if the variable has its object itself, and is only named otherwise.
fn take(builder: *Builder, at: files.Range, to: steps.VariableId, from: steps.Place) Error!void {
    const one = builder.variables.items[to];
    if (one.type.bare().isObject()) {
        if (one.is_name) return builder.step(at, .{ .name = .{ .to = to, .from = from } });
        return builder.step(at, .{ .move = .{ .to = .{ .of = to, .path = &.{} }, .from = from.of } });
    }
    // In `a ?? b ?? 0`, the first part can still be missing as a whole.
    if (!one.type.hasQuestion()) return builder.step(at, .{ .value = .{ .to = to, .from = from } });
    try builder.step(at, if (from.path.len > 0) .{ .read = .{ .to = to, .from = from } } else .{ .assign = .{ .to = to, .value = .{ .copy = from.of } } });
}

/// Lets a variable have nothing.
pub fn setMissing(builder: *Builder, at: files.Range, to: steps.VariableId) Error!void {
    try builder.step(at, .{ .assign = .{ .to = to, .value = .{ .known = .{ .type = builder.variables.items[to].type, .value = .missing } } } });
}

/// Makes a value of another type out of one that a variable has, by a conversion that always works.
pub fn fitted(builder: *Builder, at: files.Range, from: steps.VariableId, kind: Type) Error!steps.VariableId {
    const result = try builder.variable("value", kind);
    try builder.step(at, .{ .fit = .{ .to = result, .value = .{ .copy = from } } });
    return result;
}

// ---- `??` ----

/// `a ?? b` (O3). `b` is only calculated if `a` is missing. It can also leave, and then nothing comes from there. Without a `to`, nobody needs the
/// value.
pub fn orElse(builder: *Builder, inner: *const tree.Expression, to: ?steps.VariableId) Error!void {
    const one = inner.kind.fallback;
    const from = (try find(builder, one.value)).place;
    const yes = try builder.newBlock();
    const no = try builder.newBlock();
    const behind = try builder.newBlock();
    try askFor(builder, one.value.at, from, yes, no);
    builder.begin(yes);
    if (to) |id| try take(builder, one.value.at, id, from);
    builder.end(.{ .goto = behind });
    builder.begin(no);
    const first = builder.ends.items.len;
    switch (one.otherwise) {
        .value => |value| if (to) |id| try builder.store(value.at, id, value) else try builder.run(value),
        .leave => |way| try builder.leaveBy(way.at, way),
    }
    try leaving.close(builder, first);
    if (!builder.ended) builder.end(.{ .goto = behind });
    builder.begin(behind);
}

// ---- `?.` ----

/// `a?.b.c` and `a?.f()` (O4). The chain is calculated as if it had only points, and each `?.` in it can leave it with `ask`. Without a `to`, nobody
/// needs the value.
pub fn chain(builder: *Builder, inner: *const tree.Expression, to: ?steps.VariableId) Error!void {
    const outer = builder.skip;
    defer builder.skip = outer;
    const missing = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.skip = .{ .block = missing };
    builder.part = inner;
    if (to) |id| {
        const kind = builder.variables.items[id].type;
        const own = calls.typeAlone(builder.program.types, inner);
        if (kind.bare().isObject() and !own.hasQuestion() and !builder.variables.items[id].is_name and kind.hasQuestion() and !kind.hasStar()) {
            // The new object gets a variable of its own first. Its place in `to` must not be opened before the last `?.`, which can still leave.
            const made = try builder.variable("object", own);
            try objects.store(builder, made, inner);
            try builder.step(inner.at, .{ .move = .{ .to = .{ .of = id, .path = &.{} }, .from = made } });
        } else if (kind.bare().isObject()) {
            try objects.store(builder, id, inner);
        } else if (own.hasQuestion()) {
            try builder.calculate(inner, id);
        } else {
            const value = try builder.variable("value", own);
            try builder.calculate(inner, value);
            try builder.step(inner.at, .{ .fit = .{ .to = id, .value = .{ .copy = value } } });
        }
    } else try builder.call(inner, null);
    try leaving.close(builder, builder.skip.?.first.?);
    builder.end(.{ .goto = behind });
    builder.begin(missing);
    if (to) |id| try setMissing(builder, inner.at, id);
    builder.end(.{ .goto = behind });
    builder.begin(behind);
}

/// Goes on only if there is an object in front of a `?.`, and leaves the chain otherwise. What the chain has made so far ends on that way.
pub fn ask(builder: *Builder, at: files.Range, from: steps.Place) Error!void {
    const skip = &builder.skip.?;
    if (skip.first == null) skip.first = builder.ends.items.len;
    const yes = try builder.newBlock();
    if (builder.ends.items.len == skip.first.?) {
        try askFor(builder, at, from, yes, skip.block);
    } else {
        const no = try builder.newBlock();
        try askFor(builder, at, from, yes, no);
        builder.begin(no);
        try leaving.leave(builder, at, skip.first.?);
        builder.end(.{ .goto = skip.block });
    }
    builder.begin(yes);
}

// ---- `while (let x = f())` ----

/// Each round begins with the call, and `x` gets the value if there is one (C5). What `x` has ends with the round.
pub fn loopOver(builder: *Builder, one: *const tree.While) Error!void {
    const head = try builder.newBlock();
    builder.end(.{ .goto = head });
    builder.begin(head);
    const outside = builder.ends.items.len;
    const from = (try find(builder, one.value)).place;
    try leaving.close(builder, outside);
    const first = try builder.newBlock();
    const behind = try builder.newBlock();
    try askFor(builder, one.value.at, from, first, behind);
    builder.begin(first);
    const id = builder.program.meanings.repeated.get(one).?;
    const found = &builder.variables.items[id];
    found.is_name = found.type.isObjectOrMissing() and !calls.makesObject(builder.program.types, one.value);
    try take(builder, one.value.at, id, from);
    try builder.loops.append(builder.program.arena, .{ .behind = behind, .first = outside });
    try leaving.addVariable(builder, one.name.?.at, id);
    try builder.body(one.body);
    try leaving.close(builder, outside);
    try builder.endRound();
    if (!builder.ended) builder.end(.{ .goto = head });
    builder.endLoop();
}

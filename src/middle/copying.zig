//! The part of the builder that copies objects (M6, M6a).
//!
//! Most objects are copied by a single step: the bytes of the object, and then new memory for each text in it. If a field or an element has a `copy` of its own,
//! that has to be called, which one step cannot do. Such a struct or array gets a function, `Team.copy`, that makes the new object field by field. It is
//! made of the same steps as a function that somebody has written, so all checks of the later stages hold for it as well.

const std = @import("std");
const files = @import("../source/files.zig");
const declarations = @import("../names/declarations.zig");
const checking = @import("../types/checker.zig");
const structs = @import("../types/structs.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const objects = @import("objects.zig");
const arrays = @import("arrays.zig");
const optional = @import("optional.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// Copies the object that `from` has or names into the one of `to`, which is empty. With `is_whole`, the struct itself is not asked for a `copy` of its own,
/// because the program would have called that one.
pub fn copy(builder: *Builder, at: files.Range, to: steps.VariableId, from: steps.VariableId, is_whole: bool) Error!void {
    const types = builder.program.types;
    const id = builder.variables.items[from].type.bare().declaration().?;
    if (!is_whole) if (types.structs[id].?.methods.get("copy")) |own| {
        return builder.callFunction(at, own, .{ .copy = from }, &.{}, to, null);
    };
    if (!callsOwn(types, id)) return builder.step(at, .{ .copy = .{ .to = to, .from = from } });
    const arguments = try builder.program.arena.dupe(steps.Operand, &.{.{ .copy = from }});
    try builder.step(at, .{ .call = .{ .to = to, .function = try builder.program.number(.{ .copier = id }), .arguments = arguments } });
}

/// Whether something in an object has a `copy` of its own.
fn callsOwn(types: *const checking.Types, id: declarations.Id) bool {
    for (types.structs[id].?.fields) |field| if (isCalledFor(types, field.type)) return true;
    return false;
}

fn isCalledFor(types: *const checking.Types, kind: Type) bool {
    const inner = structs.inside(types.structs, kind).bare().declaration() orelse return false;
    return types.structs[inner].?.methods.contains("copy") or callsOwn(types, inner);
}

/// The content of such a function. The variable 0 is the old object, and `to` the new one.
pub fn whole(builder: *Builder, at: files.Range, id: declarations.Id, to: steps.VariableId) Error!void {
    const arena = builder.program.arena;
    const one = builder.program.types.structs[id].?;
    if (one.array) |shape| {
        const round = try arrays.beginRound(builder, at, shape.length);
        const path = try arena.dupe(u32, &.{0});
        const index: steps.Operand = .{ .copy = round.index };
        try part(builder, at, shape.element, .{ .of = to, .path = path, .index = index }, .{ .of = 0, .path = path, .index = index });
        try arrays.endRound(builder, at, round);
        return builder.step(at, .{ .full = .{ .of = to, .path = &.{} } });
    }
    for (one.fields, 0..) |field, position| {
        const path = try arena.dupe(u32, &.{@intCast(position)});
        try part(builder, at, field.type, .{ .of = to, .path = path }, .{ .of = 0, .path = path });
    }
}

/// Copies one field or element into its empty place.
fn part(builder: *Builder, at: files.Range, kind: Type, to: steps.Place, from: steps.Place) Error!void {
    if (!kind.bare().isObject()) {
        const value = try builder.variable("value", kind);
        try builder.step(at, .{ .read = .{ .to = value, .from = from } });
        return builder.step(at, .{ .set = .{ .to = to, .value = .{ .copy = value } } });
    }
    if (!kind.hasQuestion()) return object(builder, at, kind, to, from);
    const yes = try builder.newBlock();
    const no = try builder.newBlock();
    const behind = try builder.newBlock();
    try optional.askFor(builder, at, from, yes, no);
    builder.begin(yes);
    try object(builder, at, kind, to, from);
    builder.end(.{ .goto = behind });
    builder.begin(no);
    try objects.startMissing(builder, at, to, kind);
    builder.end(.{ .goto = behind });
    builder.begin(behind);
}

fn object(builder: *Builder, at: files.Range, kind: Type, to: steps.Place, from: steps.Place) Error!void {
    const old = try builder.variable("old", kind.bare());
    builder.variables.items[old].is_name = true;
    try builder.step(at, .{ .name = .{ .to = old, .from = from } });
    if (to.index != null) {
        // An element is made alone and then moved, as in `[x; N]`. The verifier counts complete elements, and not rooms for them.
        const made = try builder.variable("object", kind.bare());
        try copy(builder, at, made, old, false);
        return builder.step(at, .{ .move = .{ .to = to, .from = made } });
    }
    const room = try objects.roomIn(builder, at, to, kind);
    try copy(builder, at, room, old, false);
    try builder.step(at, .{ .full = to });
}

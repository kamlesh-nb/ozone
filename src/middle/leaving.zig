//! What happens when a block is left: objects end, and `defer` runs.
//!
//! The builder keeps one list for the function that it translates. Whatever has to happen at the end of a block is added to it as soon as it is
//! known, and every way out runs the list backwards, down to where the block began that it leaves (M1, M16, M17). In the steps, nothing ends by
//! itself any more: each end is written out on each way.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const Type = @import("../types/table.zig").Type;
const expressions = @import("../types/expressions.zig");
const steps = @import("steps.zig");
const failing = @import("failing.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// Something that happens when its block is left.
pub const Entry = struct {
    /// The declaration or the `defer` that asks for it.
    at: files.Range,
    kind: union(enum) {
        /// The object of this variable ends.
        object: steps.VariableId,
        /// This variable for a `*User` goes away. Nothing ends by that, but `checks/ends.zig` looks whether it still has its object.
        responsible: steps.VariableId,
        /// The object of this variable goes away, but nothing happens then. `checks/names.zig` looks for names that are used after that.
        plain: steps.VariableId,
        /// A `defer` runs.
        later: *const tree.Statement,
        /// An `errdefer` runs, but only if an exception leaves the block (M17).
        after_exception: *const tree.Statement,
        /// The first entry of an `init` that can fail: these fields of `self` end, from the last to the first, but only if it fails (R17).
        fields: []const u32,
        /// The array `[x; N]` is not complete yet, and the elements that it has so far end.
        elements: @FieldType(@FieldType(steps.Step, "kind"), "end_first"),
        /// The first entry of a `catch`: the trace of its exception goes away.
        trace,
    },
    /// Whether this entry and all in front of it can share their steps. A message about a `*User` names the way on which it gets lost, so each way
    /// has steps of its own as long as there is one. The fields that an `init` has set are different on each way as well.
    can_share: bool,
    /// What the ways that end with a `return` have in common, and the same for those that end with an exception.
    normal: Way = .{},
    failing: Way = .{},

    const Way = struct {
        /// Whether a way out of the function has run this entry already.
        was_run: bool = false,
        /// The block that runs this entry and all in front of it, and then ends the function.
        shared: ?steps.BlockId = null,
    };
};

/// Adds something to the list.
pub fn add(builder: *Builder, at: files.Range, kind: @FieldType(Entry, "kind")) Error!void {
    const before = if (builder.ends.getLastOrNull()) |last| last.can_share else true;
    try builder.ends.append(builder.program.arena, .{ .at = at, .kind = kind, .can_share = before and kind != .responsible and kind != .fields });
}

/// Adds the end of a variable, if it needs one. Most objects need none, and then nothing happens at all.
pub fn addVariable(builder: *Builder, at: files.Range, id: steps.VariableId) Error!void {
    const one = builder.variables.items[id];
    // `texts.zig` finds the ends of texts, which nobody can notice.
    if (one.is_name or one.is_taken or !one.type.bare().isObject()) return;
    // Whoever deletes it needs the `deinit`, also if nobody does in this function.
    const needs_end = try builder.program.needsEnd(one.type);
    if (one.type.hasStar()) return add(builder, at, .{ .responsible = id });
    if (needs_end) return add(builder, at, .{ .object = id });
    if (builder.drops_all and one.type.isObjectOrMissing()) try add(builder, at, .{ .plain = id });
}

/// Adds the end of an object without a name that a function gets which gives a part of it back. That part can get a name, so the check has to see
/// where the object goes away. Every other variable is on the list already, or cannot be outlived.
pub fn addPlain(builder: *Builder, at: files.Range, id: steps.VariableId) Error!void {
    const one = builder.variables.items[id];
    if (builder.drops_all or one.is_name or id < builder.written or !one.type.isObjectOrMissing() or try builder.program.needsEnd(one.type)) return;
    try add(builder, at, .{ .plain = id });
}

/// Keeps an object without a name on the list until it is handed on, because something behind it can leave the function before that. Gives the
/// position for `handedOn`.
pub fn hold(builder: *Builder, at: files.Range, id: steps.VariableId) Error!usize {
    try add(builder, at, .{ .object = id });
    return builder.ends.items.len - 1;
}

/// Takes an entry from the list, as its object has gone to somebody else. The entries behind it stay, but the blocks that they share would still end
/// the object.
pub fn handedOn(builder: *Builder, position: usize) void {
    _ = builder.ends.orderedRemove(position);
    for (builder.ends.items[position..]) |*entry| {
        entry.normal = .{};
        entry.failing = .{};
    }
}

/// Whether calculating a value can leave the function, the round of a loop or a `try` block: `f(a ?? return)`.
pub fn canLeave(builder: *const Builder, value: *const tree.Expression) bool {
    return failing.canFail(builder.program.types, value) or partLeaves(builder, value);
}

/// The same without the call itself that the value is.
fn partLeaves(builder: *const Builder, value: *const tree.Expression) bool {
    return switch (value.kind) {
        .group => |inner| canLeave(builder, inner),
        .call => |call| canLeave(builder, call.function) or anyLeaves(builder, call.arguments),
        .make => |made| switch (made.content) {
            .arguments => |arguments| anyLeaves(builder, arguments),
            .fields => |values| anyFieldLeaves(builder, values),
        },
        .fields => |made| anyFieldLeaves(builder, made.values),
        .choice => |choice| canLeave(builder, choice.condition) or canLeave(builder, choice.then) or canLeave(builder, choice.otherwise),
        .member => |member| canLeave(builder, member.of),
        .element => |element| canLeave(builder, element.of) or canLeave(builder, element.position),
        .array => |values| anyLeaves(builder, values),
        .filled => |filled| canLeave(builder, filled.value),
        .template => |template| for (template.parts) |part| {
            if (part == .value and canLeave(builder, part.value)) break true;
        } else false,
        .cast => |cast| canLeave(builder, cast.value),
        // What the call gives can be an exception, which goes on to the caller.
        .before => |before| before.sign == .@"try" or canLeave(builder, before.value),
        .caught => |caught| caught.otherwise == .leave or partLeaves(builder, expressions.withoutGroups(caught.value)) or canLeave(builder, caught.otherwise.value),
        .between => |between| canLeave(builder, between.left) or canLeave(builder, between.right),
        .fallback => |fallback| fallback.otherwise == .leave or canLeave(builder, fallback.value) or canLeave(builder, fallback.otherwise.value),
        else => false,
    };
}

pub fn anyLeaves(builder: *const Builder, values: []const *tree.Expression) bool {
    for (values) |value| if (canLeave(builder, value)) return true;
    return false;
}

pub fn anyFieldLeaves(builder: *const Builder, values: []const tree.FieldValue) bool {
    for (values) |value| if (canLeave(builder, value.value)) return true;
    return false;
}

/// Ends a block whose first entry has the number `first`. Without a way to this place, nothing has to happen any more.
pub fn close(builder: *Builder, first: usize) Error!void {
    try leave(builder, null, first);
    builder.ends.shrinkRetainingCapacity(first);
}

/// Runs the list down to `first`, but keeps it, as `break` and `continue` are only one of the ways out. `at` is the statement that leaves, or null
/// at the end of the block.
pub fn leave(builder: *Builder, at: ?files.Range, first: usize) Error!void {
    var position = builder.ends.items.len;
    while (position > first and !builder.ended) {
        position -= 1;
        try run(builder, at, position, false);
    }
}

/// The same for a call that fails in a `try` block, where the `errdefer`s run as well (R8).
pub fn leaveFailed(builder: *Builder, at: files.Range, first: usize) Error!void {
    var position = builder.ends.items.len;
    while (position > first and !builder.ended) {
        position -= 1;
        try run(builder, at, position, true);
    }
}

/// Runs the whole list and returns. `kept` is the variable whose object is the result, which does not end. The first `return` writes out what
/// happens on its way. If a second one comes to the same entry, it gets a block that all others can use, so that many of them in a
/// function with many objects do not become an endless list of steps.
pub fn giveBack(builder: *Builder, at: files.Range, kept: ?steps.VariableId) Error!void {
    var position = builder.ends.items.len;
    while (position > 0) {
        position -= 1;
        const entry = &builder.ends.items[position];
        if (kept) |id| {
            const own = switch (entry.kind) {
                .object, .responsible, .plain => |own| own,
                .later, .after_exception, .fields, .elements, .trace => null,
            };
            if (own != id) try run(builder, at, position, false);
            continue;
        }
        if (try isShared(builder, entry, &entry.normal)) return;
        try run(builder, at, position, false);
    }
    if (kept) |id| if (builder.result.? != id) {
        try builder.step(at, .{ .move = .{ .to = .{ .of = builder.result.?, .path = &.{} }, .from = id } });
    };
    builder.end(.@"return");
}

/// The same for a way that ends with an exception, which is in its variable already. Only here do the `errdefer`s run as well.
pub fn fail(builder: *Builder, at: files.Range) Error!void {
    var position = builder.ends.items.len;
    while (position > 0) {
        position -= 1;
        const entry = &builder.ends.items[position];
        if (try isShared(builder, entry, &entry.failing)) return;
        try run(builder, at, position, true);
    }
    builder.end(.fail);
}

/// Whether a way out can go on in the block of another one that has come to the same entry. The second way that comes here begins such a block.
fn isShared(builder: *Builder, entry: *const Entry, way: *Entry.Way) Error!bool {
    if (entry.can_share and way.was_run) {
        if (way.shared) |block| {
            builder.end(.{ .goto = block });
            return true;
        }
        const block = try builder.newBlock();
        way.shared = block;
        builder.end(.{ .goto = block });
        builder.begin(block);
    }
    way.was_run = true;
    return false;
}

/// Does what an entry asks for.
fn run(builder: *Builder, at: ?files.Range, position: usize, has_failed: bool) Error!void {
    // A copy, as a `defer` adds to the list while it runs.
    const entry = builder.ends.items[position];
    switch (entry.kind) {
        .object => |id| try builder.step(at orelse entry.at, .{ .end = id }),
        .elements => |elements| try builder.step(at orelse entry.at, .{ .end_first = elements }),
        .responsible, .plain => |id| try builder.step(at orelse entry.at, .{ .drop = id }),
        // An exception that is on its way has a newer trace, and that one stays.
        .trace => try builder.step(at orelse entry.at, .{ .end_trace = .{ .is_beneath = has_failed } }),
        .later => |action| try builder.statement(action),
        .after_exception => |action| if (has_failed) try builder.statement(action),
        .fields => |positions| if (has_failed) for (positions) |field| {
            const path = try builder.program.arena.dupe(u32, &.{field});
            try builder.step(at.?, .{ .end_in = .{ .of = 0, .path = path } });
        },
    }
}

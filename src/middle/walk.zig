//! Goes along every way through a function and keeps count of what can be true on it.
//!
//! The checks and the verifier ask the same kind of question: "can this field still be empty here?" The answer depends on the ways that
//! lead to a place, and a loop makes endlessly many of them. This file has the part that is always the same. What a step means for
//! the facts is known only to the visitor, such as `checks/fields.zig`.

const std = @import("std");
const steps = @import("steps.zig");

/// What can be true at some place. Each visitor decides what its bits mean, but a bit always has to say that something **can** be so, because
/// where two ways meet, everything counts that is true on one of them.
pub const Facts = std.DynamicBitSetUnmanaged;

/// Goes through all blocks that can be reached, with `start` at the beginning of the function. The visitor needs two functions:
///
/// - `step(visitor, one: steps.Step, facts: *Facts, place: Place)` changes the facts as the step does.
/// - `end(visitor, one: steps.End, facts: *const Facts, place: Place)` looks at the end of a block, and is called only in the last round.
///
/// It can have a third one, `along(visitor, id: steps.BlockId, position: usize, facts: *Facts)`, for what is true only on one of the ways that lead out of
/// a block: the one with this position among them.
///
/// A block can be visited several times until nothing new is found. Only when `is_last` is true are the facts complete, so nothing may
/// be reported before.
pub fn follow(arena: std.mem.Allocator, blocks: []const steps.Block, start: Facts, visitor: anytype) !void {
    // A C function has none.
    if (blocks.len == 0) return;
    const order = try inOrder(arena, blocks);
    const begins = try arena.alloc(Facts, blocks.len);
    const waiting = try arena.alloc(bool, blocks.len);
    for (order) |id| {
        begins[id] = try .initEmpty(arena, start.bit_length);
        waiting[id] = true;
    }
    begins[0].setUnion(start);
    var now: Facts = try .initEmpty(arena, start.bit_length);
    const has_along = @hasDecl(std.meta.Child(@TypeOf(visitor)), "along");
    var leaving: Facts = try .initEmpty(arena, if (has_along) start.bit_length else 0);

    var changed = true;
    while (changed) {
        changed = false;
        for (order) |id| {
            if (!waiting[id]) continue;
            waiting[id] = false;
            set(&now, begins[id]);
            for (blocks[id].steps, 0..) |step, number| try visitor.step(step, &now, .{ .block = id, .step = number, .is_last = false });
            var n: usize = 0;
            while (next(blocks[id].end, n)) |to| : (n += 1) {
                const facts = if (has_along) facts: {
                    set(&leaving, now);
                    try visitor.along(id, n, &leaving);
                    break :facts leaving;
                } else now;
                if (facts.subsetOf(begins[to])) continue;
                begins[to].setUnion(facts);
                waiting[to] = true;
                changed = true;
            }
        }
    }
    for (order) |id| {
        set(&now, begins[id]);
        for (blocks[id].steps, 0..) |step, number| try visitor.step(step, &now, .{ .block = id, .step = number, .is_last = true });
        try visitor.end(blocks[id].end, &now, .{ .block = id, .step = blocks[id].steps.len, .is_last = true });
    }
}

/// Where the walk is.
pub const Place = struct { block: steps.BlockId, step: usize, is_last: bool };

fn set(facts: *Facts, to: Facts) void {
    facts.unsetAll();
    facts.setUnion(to);
}

/// The block to which the end of another one leads, by its position among them. Null behind the last one.
pub fn next(end: steps.End, position: usize) ?steps.BlockId {
    return switch (end) {
        .@"return", .fail => null,
        .goto => |to| if (position == 0) to else null,
        .branch => |branch| switch (position) {
            0 => branch.yes,
            1 => branch.no,
            else => null,
        },
        .failed => |failed| switch (position) {
            0 => failed.yes,
            1 => failed.no,
            else => null,
        },
        .choose => |choose| if (position < choose.cases.len) choose.cases[position].to else if (position == choose.cases.len) choose.otherwise else null,
    };
}

/// The place that is asked for at the end of a block, if it ends with the question whether there is something. The first way is the one for yes.
pub fn askedAtEnd(block: steps.Block) ?steps.Place {
    if (block.end != .branch or block.steps.len == 0) return null;
    const last = block.steps[block.steps.len - 1].kind;
    const condition = block.end.branch.condition;
    return if (last == .has and condition == .copy and condition.copy == last.has.to) last.has.from else null;
}

/// The variable that has nothing on one of the two ways behind a call that can fail: the one for the result if it has failed, which is the first
/// way, and the one for the exception otherwise. Null for every other end of a block, and if nobody needs the result.
pub fn nothingAlong(block: steps.Block, position: usize) ?steps.VariableId {
    if (block.end != .failed) return null;
    const call = block.steps[block.steps.len - 1].kind.call;
    return if (position == 0) call.to else call.exception;
}

/// All blocks that can be reached, each one behind those that lead to it, except where a loop leads back. In this order, one round is
/// enough for a function without loops.
fn inOrder(arena: std.mem.Allocator, blocks: []const steps.Block) error{OutOfMemory}![]const steps.BlockId {
    const Open = struct { block: steps.BlockId, position: usize = 0 };
    const seen = try arena.alloc(bool, blocks.len);
    @memset(seen, false);
    var order: std.ArrayList(steps.BlockId) = .empty;
    // A list and not a function that calls itself, as a long function can have thousands of blocks in a row.
    var open: std.ArrayList(Open) = .empty;
    seen[0] = true;
    try open.append(arena, .{ .block = 0 });
    while (open.items.len > 0) {
        const last = &open.items[open.items.len - 1];
        if (next(blocks[last.block].end, last.position)) |to| {
            last.position += 1;
            if (!seen[to]) {
                seen[to] = true;
                try open.append(arena, .{ .block = to });
            }
        } else {
            try order.append(arena, last.block);
            _ = open.pop();
        }
    }
    std.mem.reverse(steps.BlockId, order.items);
    return order.items;
}

//! What each function does with its arguments: the summaries (section 5 of the design).
//!
//! A function gets the object itself and not a copy (M5), so `move(p)` can change `p`, and `team.replace()` can end the user that `team.lead` was. The
//! signature says nothing about it, but the steps show it. Whoever calls a function needs only its `Summary`, and never looks into its body.
//! `checks/names.zig` asks for them, and the generator, which passes a small object by value if nobody can notice that.

const std = @import("std");
const steps = @import("../middle/steps.zig");
const Type = @import("../types/table.zig").Type;
const walk = @import("../middle/walk.zig");
const places = @import("places.zig");

const Facts = walk.Facts;
const Error = error{OutOfMemory};

/// A part of an argument, by the fields that lead to it. Without any, it is the argument itself.
pub const Part = struct { parameter: u32, path: []const u32, is_cut: bool };

pub const Summary = struct {
    /// For each parameter, whether its object can change.
    changes: []bool,
    /// The parts of arguments that can end, because a field gets another object. An argument for a `*User` is not among them: it is gone for the
    /// caller in any case.
    ends: std.ArrayList(Part) = .empty,
    /// What the result can be, if it is no new object.
    gives: std.ArrayList(Part) = .empty,
    /// Whether it works with addresses, or a function that it calls does, as every C function can. Then nobody knows which objects are read and changed,
    /// so each of them has to be the real one and not a copy in registers.
    uses_addresses: bool = false,
};

/// Finds the summaries of all functions. Only the last round of each function counts, in which the summaries of those that it calls are complete.
pub fn find(arena: std.mem.Allocator, program: steps.Program) Error![]const Summary {
    const count = program.functions.len;
    const summaries = try arena.alloc(Summary, count);
    const callers = try arena.alloc(std.ArrayList(steps.FunctionId), count);
    @memset(callers, .empty);
    for (program.functions, summaries, 0..) |function, *summary, id| {
        summary.* = .{ .changes = try arena.alloc(bool, function.parameter_count), .uses_addresses = if (function.c) |c| !c.isInstruction() else false };
        @memset(summary.changes, false);
        for (function.blocks) |block| for (block.steps) |step| {
            if (step.kind != .call) continue;
            const all = &callers[step.kind.call.function];
            if (all.getLastOrNull() != @as(steps.FunctionId, @intCast(id))) try all.append(arena, @intCast(id));
        };
    }
    // A call through a trait can do whatever a function behind it does, so it is looked at again together with the callers of these.
    const behind = try arena.alloc(std.ArrayList(steps.FunctionId), count);
    @memset(behind, .empty);
    for (program.functions, behind, 0..) |function, *all, id| {
        const position = function.through orelse continue;
        for (program.tables) |table| if (Type.declared(table.trait) == function.variables[0].type.bare()) {
            try all.append(arena, table.functions[position]);
            try callers[table.functions[position]].append(arena, @intCast(id));
        };
    }
    const waiting = try arena.alloc(bool, count);
    @memset(waiting, true);
    var memory: std.heap.ArenaAllocator = .init(arena);
    defer memory.deinit();
    // Functions can call each other in a circle, so whoever calls one with a new answer is looked at again. The called ones mostly stand behind their
    // callers, so this begins with the last one.
    var is_done = false;
    while (!is_done) {
        is_done = true;
        var left = count;
        while (left > 0) {
            left -= 1;
            if (!waiting[left]) continue;
            waiting[left] = false;
            if (program.functions[left].through != null) {
                if (!try join(arena, program, &summaries[left], behind[left].items, summaries)) continue;
                for (callers[left].items) |caller| {
                    waiting[caller] = true;
                    if (caller >= left) is_done = false;
                }
                continue;
            }
            _ = memory.reset(.retain_capacity);
            var names: places.Names = try .find(memory.allocator(), program, &program.functions[left], summaries);
            // A function that calls itself reads its own summary, which must not change under its eyes (fault 33).
            var own = summaries[left];
            var visitor: Visitor = .{ .arena = arena, .names = &names, .own = &own };
            try walk.follow(memory.allocator(), names.in.blocks, try names.start(), &visitor);
            summaries[left] = own;
            if (!visitor.is_new) continue;
            for (callers[left].items) |caller| {
                waiting[caller] = true;
                if (caller >= left) is_done = false;
            }
        }
    }
    return summaries;
}

/// Puts together what the functions behind a call through a trait do. Says whether something is new. The caller knows no fields of a `Shape`, so for him it is
/// always some part of it that ends.
fn join(arena: std.mem.Allocator, program: steps.Program, own: *Summary, behind: []const steps.FunctionId, summaries: []const Summary) Error!bool {
    var is_new = false;
    for (behind) |id| {
        const other = summaries[id];
        for (own.changes, other.changes) |*through, is_changed| if (is_changed and !through.*) {
            through.* = true;
            is_new = true;
        };
        if (other.uses_addresses and !own.uses_addresses) {
            own.uses_addresses = true;
            is_new = true;
        }
        parts: for (other.ends.items) |part| {
            const is_self = part.parameter == 0 and !program.isTrait(program.functions[id].variables[0].type);
            const seen: Part = if (is_self) .{ .parameter = 0, .path = &.{}, .is_cut = true } else part;
            for (own.ends.items) |known| if (known.parameter == seen.parameter and known.is_cut == seen.is_cut and std.mem.eql(u32, known.path, seen.path)) continue :parts;
            try own.ends.append(arena, seen);
            is_new = true;
        }
    }
    return is_new;
}

const Visitor = struct {
    /// Where the answers live.
    arena: std.mem.Allocator,
    names: *places.Names,
    own: *Summary,
    is_new: bool = false,

    pub fn step(visitor: *Visitor, one: steps.Step, now: *Facts, place: walk.Place) Error!void {
        const names = visitor.names;
        if (place.is_last) {
            switch (one.kind) {
                .set => |set| visitor.change(set.to.of, now),
                inline .list, .fill => |new| visitor.change(new.to, now),
                .copy => |copy| visitor.change(copy.to, now),
                .move => |move| visitor.change(move.to.of, now),
                .replace => |replace| visitor.change(replace.to.of, now),
                .call => |call| {
                    const summary = names.summaries[call.function];
                    // The result can be made in an object that a parameter names, as in `self.start = make();`.
                    if (call.to) |to| if (names.is_room[to]) visitor.change(to, now);
                    if (summary.uses_addresses) visitor.useAddresses();
                    for (call.arguments[0..summary.changes.len], summary.changes) |argument, is_changed| {
                        if (is_changed) if (places.argument(argument)) |id| visitor.change(id, now);
                    }
                },
                .address, .at_address => visitor.useAddresses(),
                else => {},
            }
            for (try names.endings(one, now)) |ending| if (ending.object.path.len > 0) try visitor.add(&visitor.own.ends, ending.object);
        }
        try names.apply(one, now);
    }

    pub fn end(visitor: *Visitor, one: steps.End, now: *const Facts, _: walk.Place) Error!void {
        const names = visitor.names;
        const result = names.in.result orelse return;
        if (one != .@"return" or !names.in.variables[result].is_name) return;
        var all = names.current(result, now);
        while (all.next()) |object| try visitor.add(&visitor.own.gives, object);
    }

    fn useAddresses(visitor: *Visitor) void {
        if (visitor.own.uses_addresses) return;
        visitor.own.uses_addresses = true;
        visitor.is_new = true;
    }

    fn change(visitor: *Visitor, id: steps.VariableId, now: *const Facts) void {
        const names = visitor.names;
        var all = names.current(id, now);
        while (all.next()) |object| {
            if (object.root >= names.in.parameter_count or visitor.own.changes[object.root]) continue;
            visitor.own.changes[object.root] = true;
            visitor.is_new = true;
        }
    }

    /// Notes a part of an argument. Objects of the function itself mean nothing to the caller.
    fn add(visitor: *Visitor, all: *std.ArrayList(Part), object: places.Object) Error!void {
        if (object.root >= visitor.names.in.parameter_count or !visitor.names.in.variables[object.root].is_name) return;
        for (all.items) |other| {
            if (other.parameter == object.root and other.is_cut == object.is_cut and std.mem.eql(u32, other.path, object.path)) return;
        }
        try all.append(visitor.arena, .{ .parameter = object.root, .path = try visitor.arena.dupe(u32, object.path), .is_cut = object.is_cut });
        visitor.is_new = true;
    }
};

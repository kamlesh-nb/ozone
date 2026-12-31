//! Whether every object from `new` ends exactly once, and is not used after that (4.1, 4.3, 4.4).
//!
//! Only a variable for a `*User` is looked at. Everything else ends by steps that the builder has made, which is a matter for the verifier. Two facts
//! about each such variable are enough: that it can have an object at some place, and that its object can be gone. `middle/walk.zig` takes them along
//! every way through the function, so that "deleted in one branch" is both at once behind the `if`.
//!
//! What a name of an object may do after the object has ended is another question, which `checks/names.zig` answers.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const steps = @import("../middle/steps.zig");
const walk = @import("../middle/walk.zig");

const Facts = walk.Facts;
const Error = error{OutOfMemory};

/// Checks every function, also one that nobody calls.
pub fn check(arena: std.mem.Allocator, source: files.Sources, program: steps.Program, faults: *messages.List) Error!void {
    defer faults.in_copy = false;
    for (program.functions) |*function| {
        faults.in_copy = function.is_copy;
        const numbers = try arena.alloc(?u32, function.variables.len);
        var count: u32 = 0;
        for (function.variables, numbers) |variable, *number| {
            number.* = if (variable.type.hasStar()) count else null;
            if (number.* != null) count += 1;
        }
        if (count == 0) continue;
        var start: Facts = try .initEmpty(arena, 2 * count);
        for (numbers[0..function.parameter_count]) |number| if (number) |own| start.set(there(own));
        var visitor: Visitor = .{ .arena = arena, .source = source, .program = program, .in = function, .numbers = numbers, .faults = faults };
        try walk.follow(arena, function.blocks, start, &visitor);
    }
}

/// The fact that the variable with this number can have an object, and the one that it can have had one that is gone.
fn there(number: u32) usize {
    return 2 * number;
}

fn gone(number: u32) usize {
    return 2 * number + 1;
}

const Visitor = struct {
    arena: std.mem.Allocator,
    source: files.Sources,
    program: steps.Program,
    in: *const steps.Function,
    /// For each variable for a `*User`, its number among them.
    numbers: []const ?u32,
    faults: *messages.List,
    /// The messages about this function so far. A `defer` has steps on every way out, and one message about it is enough.
    said: std.AutoHashMapUnmanaged(struct { u32, messages.Number, steps.VariableId }, void) = .empty,

    /// Where a variable is known to be `undefined`, nobody has to delete anything (O7), and neither where a call has failed that would have given it an
    /// object.
    pub fn along(visitor: *Visitor, id: steps.BlockId, position: usize, now: *Facts) Error!void {
        if (walk.nothingAlong(visitor.in.blocks[id], position)) |nothing| return visitor.empty(nothing, now);
        const asked = walk.askedAtEnd(visitor.in.blocks[id]) orelse return;
        if (position == 0 or asked.path.len > 0) return;
        if (visitor.numbers[asked.of]) |number| now.unset(there(number));
    }

    pub fn end(_: *Visitor, _: steps.End, _: *const Facts, _: walk.Place) Error!void {}

    pub fn step(visitor: *Visitor, one: steps.Step, now: *Facts, place: walk.Place) Error!void {
        switch (one.kind) {
            .read => |read| try visitor.use(place, one.at, read.from.of, now),
            .name => |name| try visitor.use(place, one.at, name.from.of, now),
            .has => |has| try visitor.use(place, one.at, has.from.of, now),
            .value => |value| try visitor.use(place, one.at, value.from.of, now),
            .set => |set| try visitor.use(place, one.at, set.to.of, now),
            .room => |room| try visitor.use(place, one.at, room.in.of, now),
            .copy => |copy| try visitor.use(place, one.at, copy.from, now),
            .address => |address| try visitor.use(place, one.at, address.of, now),
            .new => |new| visitor.give(new.to, now),
            .move => |move| {
                const brings = if (visitor.numbers[move.from]) |number| now.isSet(there(number)) or now.isSet(gone(number)) else false;
                try visitor.handOn(place, one.at, move.from, now);
                if (move.to.path.len > 0) return visitor.use(place, one.at, move.to.of, now);
                const number = visitor.numbers[move.to.of] orelse return;
                if (place.is_last and now.isSet(there(number))) {
                    const name = visitor.shownName(move.to.of);
                    try visitor.report(move.to.of, .would_get_lost, one.at, "the object in `{s}` would get lost", .{name}, try visitor.print("write `{s}delete {s};` in front of this line", .{ try visitor.question(move.to.of), name }));
                }
                if (brings) visitor.give(move.to.of, now) else visitor.empty(move.to.of, now);
            },
            .list => |list| for (list.values) |value| if (value == .move) try visitor.handOn(place, one.at, value.move, now),
            .replace => |replace| {
                try visitor.handOn(place, one.at, replace.from, now);
                try visitor.use(place, one.at, replace.to.of, now);
            },
            .call => |call| {
                for (call.arguments) |argument| switch (argument) {
                    .known => {},
                    .copy => |id| try visitor.use(place, one.at, id, now),
                    .move => |id| try visitor.handOn(place, one.at, id, now),
                };
                if (call.to) |to| visitor.give(to, now);
            },
            .end => |id| {
                const number = visitor.numbers[id] orelse return;
                if (place.is_last and now.isSet(gone(number))) try visitor.isGone(place, one.at, id, now.isSet(there(number)), true);
                take(number, now);
            },
            .drop => |id| {
                const number = visitor.numbers[id] orelse return;
                if (place.is_last and now.isSet(there(number))) try visitor.neverDeleted(place.block, one.at, id);
                // In the next round of a loop, it is a new variable.
                visitor.empty(id, now);
            },
            // The memory of a `new` goes back, and there was never an object in it.
            .free => |id| visitor.empty(id, now),
            // This can only be `undefined`.
            .assign => |assign| visitor.empty(assign.to, now),
            // Only plain values are used here, or a place that a step before it has looked at.
            .between, .combined, .count, .before, .fit, .cast, .at_address, .full, .fill, .end_first, .end_in, .pack, .which, .unpack, .length, .byte, .text_at, .template, .print, .blank, .note, .end_trace, .trace => {},
        }
    }

    fn give(visitor: *Visitor, id: steps.VariableId, now: *Facts) void {
        const number = visitor.numbers[id] orelse return;
        now.set(there(number));
        now.unset(gone(number));
    }

    /// A variable that has nothing, and has lost nothing either.
    fn empty(visitor: *Visitor, id: steps.VariableId, now: *Facts) void {
        const number = visitor.numbers[id] orelse return;
        now.unset(there(number));
        now.unset(gone(number));
    }

    /// What was never there does not go.
    fn take(number: u32, now: *Facts) void {
        if (now.isSet(there(number))) now.set(gone(number));
        now.unset(there(number));
    }

    fn use(visitor: *Visitor, place: walk.Place, at: files.Range, id: steps.VariableId, now: *const Facts) Error!void {
        const number = visitor.numbers[id] orelse return;
        if (place.is_last and now.isSet(gone(number))) try visitor.isGone(place, at, id, now.isSet(there(number)), false);
    }

    fn handOn(visitor: *Visitor, place: walk.Place, at: files.Range, id: steps.VariableId, now: *Facts) Error!void {
        const number = visitor.numbers[id] orelse return;
        try visitor.use(place, at, id, now);
        take(number, now);
    }

    // ---- Messages ----

    /// Reports the use of an object that has ended, on every way or on some (M14).
    fn isGone(visitor: *Visitor, place: walk.Place, at: files.Range, id: steps.VariableId, is_there_too: bool, deletes: bool) Error!void {
        const name = visitor.shownName(id);
        // Only a call that gets the same object twice has ended it itself.
        const last = try visitor.whoEnded(place, id) orelse visitor.in.blocks[place.block].steps[place.step];
        const text = std.mem.trimEnd(u8, visitor.firstLine(last.at), ";");
        const line = visitor.source.place(last.at.start).line;
        // Where only the name stands, as in `return u` or in a branch, repeating it would say nothing.
        const way = if (std.mem.eql(u8, text, name))
            try visitor.print("it was handed on in line {d}", .{line})
        else
            try visitor.print("`{s}` in line {d} {s}", .{ text, line, if (visitor.isDeletion(last, id)) "deleted it" else "handed it on" });
        if (is_there_too) {
            const help = try visitor.print("{s}, but not on every path that leads here", .{way});
            return visitor.report(id, .ended_on_one_path, at, "`{s}` may no longer exist here", .{name}, help);
        }
        if (deletes and last.kind == .end) return visitor.report(id, .deleted_twice, at, "`{s}` is deleted twice", .{name}, way);
        try visitor.report(id, .no_longer_exists, at, "`{s}` no longer exists here", .{name}, way);
    }

    /// Whether an exception leaves the function or a `try` block behind this block.
    fn hasFailed(visitor: *const Visitor, start: steps.BlockId) bool {
        for (visitor.in.blocks) |block| if (block.end == .failed and block.end.failed.yes == start) return true;
        var id = start;
        // The blocks behind a loop without an end could lead back here.
        for (visitor.in.blocks) |_| switch (visitor.in.blocks[id].end) {
            .fail => return true,
            .goto => |next| id = next,
            else => return false,
        };
        return false;
    }

    fn neverDeleted(visitor: *Visitor, block: steps.BlockId, at: files.Range, id: steps.VariableId) Error!void {
        const name = visitor.shownName(id);
        // Nobody writes a `*` in generic code, so the usual help would not fit (N4b).
        if (id < visitor.in.parameter_count and visitor.program.structs[visitor.in.variables[id].type.bare().declaration().?].?.is_parameter) {
            // The end of the function says nothing. What has to be changed is the line that keeps it.
            const kept = for (visitor.in.blocks) |inner| {
                if (lastEnd(inner.steps, id)) |last| break last.at;
            } else at;
            return visitor.report(id, .kept_on_one_path, kept, "`{s}` is kept on one path only", .{name}, "a function keeps a `T` on every path or on none, as nobody else could tell who is responsible for it");
        }
        if (id >= visitor.in.parameter_count and !visitor.in.variables[id].type.hasQuestion() and visitor.hasFailed(block)) {
            const help = try visitor.print("write `errdefer delete {s};` behind the line that makes it if you hand it on later, and `defer delete {s};` if not", .{ name, name });
            return visitor.report(id, .never_deleted, at, "`{s}` is never deleted if there is an exception here", .{name}, help);
        }
        const structure = visitor.in.variables[id].type.bare().declaration();
        const help = if (structure != null and visitor.program.structs[structure.?].?.is_parameter)
            try visitor.print("hand `{s}` on or return it, as nobody knows here whether its type has something to delete", .{name})
        else if (id < visitor.in.parameter_count)
            try visitor.print("a function with a `*` in front of the type deletes the object, stores it or returns it; if it only uses `{s}`, leave the `*` out", .{name})
        else if (visitor.in.variables[id].type.hasQuestion())
            try visitor.print("write `if ({s} != undefined) delete {s};` where nobody needs it any more, or hand it on", .{ name, name })
        else
            try visitor.print("write `defer delete {s};` behind the line that makes it, or hand it on", .{name});
        try visitor.report(id, .never_deleted, at, "`{s}` is never deleted on this path", .{name}, help);
    }

    /// What has to stand in front of a `delete`, if the object can be missing.
    fn question(visitor: *Visitor, id: steps.VariableId) Error![]const u8 {
        return if (visitor.in.variables[id].type.hasQuestion()) visitor.print("if ({s} != undefined) ", .{visitor.shownName(id)}) else "";
    }

    /// The step that ended the object of a variable last, seen from a place where it is gone. It goes back from block to block, and the first
    /// one that it meets is the nearest one. This is only done for a message, so it does not have to be fast.
    fn whoEnded(visitor: *Visitor, place: walk.Place, id: steps.VariableId) Error!?steps.Step {
        const blocks = visitor.in.blocks;
        if (lastEnd(blocks[place.block].steps[0..place.step], id)) |found| return found;
        const seen = try visitor.arena.alloc(bool, blocks.len);
        @memset(seen, false);
        var waiting: std.ArrayList(steps.BlockId) = .empty;
        try waiting.append(visitor.arena, place.block);
        var position: usize = 0;
        while (position < waiting.items.len) : (position += 1) {
            for (blocks, 0..) |block, from| {
                if (seen[from]) continue;
                var n: usize = 0;
                while (walk.next(block.end, n)) |to| : (n += 1) if (to == waiting.items[position]) {
                    seen[from] = true;
                    if (lastEnd(block.steps, id)) |found| return found;
                    try waiting.append(visitor.arena, @intCast(from));
                    break;
                };
            }
        }
        return null;
    }

    fn lastEnd(all: []const steps.Step, id: steps.VariableId) ?steps.Step {
        var left = all.len;
        while (left > 0) {
            left -= 1;
            const ends = switch (all[left].kind) {
                .end => |own| own == id,
                .move => |move| move.from == id,
                .replace => |replace| replace.from == id,
                .list => |list| for (list.values) |value| {
                    if (value == .move and value.move == id) break true;
                } else false,
                .call => |call| for (call.arguments) |argument| {
                    if (argument == .move and argument.move == id) break true;
                } else false,
                else => false,
            };
            if (ends) return all[left];
        }
        return null;
    }

    /// Whether the step deletes the object itself, or calls a function that does. Any other one has only handed it on.
    fn isDeletion(visitor: *Visitor, one: steps.Step, id: steps.VariableId) bool {
        const call = switch (one.kind) {
            .end => return true,
            .call => |call| call,
            else => return false,
        };
        for (call.arguments, 0..) |argument, position| {
            if (argument != .move or argument.move != id) continue;
            for (visitor.program.functions[call.function].blocks) |block| for (block.steps) |inner| {
                if (inner.kind == .end and inner.kind.end == position) return true;
            };
        }
        return false;
    }

    /// The name as it stands in the program. The second `a` of a function is `a#2` in the steps.
    fn shownName(visitor: *const Visitor, id: steps.VariableId) []const u8 {
        const name = visitor.in.variables[id].name;
        return name[0 .. std.mem.indexOfScalar(u8, name, '#') orelse name.len];
    }

    fn firstLine(visitor: *const Visitor, at: files.Range) []const u8 {
        const text = visitor.source.slice(at);
        return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    }

    fn report(visitor: *Visitor, id: steps.VariableId, number: messages.Number, at: files.Range, comptime what: []const u8, values: anytype, help: []const u8) Error!void {
        const found = try visitor.said.getOrPut(visitor.arena, .{ at.start, number, id });
        if (!found.found_existing) try visitor.faults.add(number, at, what, values, help);
    }

    fn print(visitor: *Visitor, comptime text: []const u8, values: anytype) Error![]const u8 {
        return std.fmt.allocPrint(visitor.arena, text, values);
    }
};

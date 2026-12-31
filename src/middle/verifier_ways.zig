//! The second half of the verifier: whether everything has a value before it is used, and whether every object ends exactly once, on every way.
//!
//! `verifier.zig` has made sure that all numbers lead to something and that the types fit, so nothing here can point to nowhere. Each variable gets some
//! facts, `middle/walk.zig` takes them along every way, and each step is asked what it needs and what it does.

const std = @import("std");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const walk = @import("walk.zig");
const verifiers = @import("verifier.zig");

const Facts = walk.Facts;
const Verifier = verifiers.Verifier;
const Error = verifiers.Error;

/// What a variable is, seen from its object.
pub const Role = union(enum) {
    /// It has its value itself. This is so for every plain value.
    holds,
    /// It is a name for an object that existed before.
    name,
    /// It is a name for an object that is made after the step `room`.
    room: steps.Place,
};

/// The facts about something: `count` of them, one for each plain value in it. Such a fact says that the value can be missing, and as far behind it
/// as there are such facts in the function, another one says that the value can be there. A `*User` counts as a plain value, and a struct with a
/// `deinit` has one more fact in front of its fields, for being complete.
///
/// `is_behind` means that the place lies behind a `*User` in a field. Nothing is known about it, and the facts are those of the `*User`.
const Part = struct { start: usize, count: usize, is_behind: bool = false };

// ---- Whether everything has a value ----

/// Finds out what each variable is, and gives it its facts.
pub fn findRoles(verifier: *Verifier) Error!void {
    const in = verifier.in;
    verifier.roles = try verifier.arena.alloc(Role, in.variables.len);
    for (verifier.roles, in.variables) |*role, variable| role.* = if (variable.is_name) .name else .holds;
    // The `self` of an `init` is the object that it makes, and has its facts.
    if (in.makes != null) verifier.roles[0] = .holds;
    for (in.blocks, 0..) |block, id| for (block.steps) |one| {
        const to = switch (one.kind) {
            .name => |name| name.to,
            .room => |room| room.to,
            else => continue,
        };
        verifier.fault.block = @intCast(id);
        verifier.show(one);
        if (one.kind == .room and to < in.parameter_count or verifier.roles[to] == .holds) return verifier.wrong("this variable cannot become another name");
        if (verifier.roles[to] == .room) return verifier.wrong("this variable is a name for two different things");
        if (one.kind == .room) {
            verifier.roles[to] = .{ .room = one.kind.room.in };
            try verifier.rooms.append(verifier.arena, to);
        }
    };
    for (verifier.rooms.items) |room| {
        // A room can lie in another one, but never in itself.
        var outer = room;
        var depth: usize = 0;
        while (verifier.roles[outer] == .room) : (depth += 1) {
            if (depth > verifier.rooms.items.len) return verifier.wrong("an object lies in itself");
            outer = verifier.roles[outer].room.of;
        }
    }
    verifier.hide();

    verifier.bases = try verifier.arena.alloc(usize, in.variables.len + 1);
    var count: usize = 0;
    for (verifier.roles, in.variables, 0..) |role, variable, id| {
        verifier.bases[id] = count;
        count += switch (role) {
            .holds => try variableSize(verifier, variable.type),
            .name => 1,
            .room => 2,
        };
    }
    verifier.bases[in.variables.len] = count;
    for (verifier.roles, in.variables, 0..) |role, variable, id| {
        const is_kept = in.result != null and in.result.? == id or in.exception != null and in.exception.? == id or in.makes != null and id == 0;
        if (role == .holds and !is_kept and !variable.only_looks and verifier.needsEnd(variable.type)) try verifier.ending.append(verifier.arena, @intCast(id));
    }
    try findLooks(verifier);
}

/// Finds out at the texts of which variables each one can look that has none itself.
fn findLooks(verifier: *Verifier) Error!void {
    const count = verifier.in.variables.len;
    verifier.looks = try verifier.arena.alloc(std.ArrayList(steps.VariableId), count);
    @memset(verifier.looks, .empty);
    verifier.in_fields = .empty;
    const in_field = try verifier.arena.alloc(bool, count);
    @memset(in_field, false);
    const seen = try verifier.arena.alloc(std.ArrayList(steps.VariableId), count);
    @memset(seen, .empty);
    // From each variable to those that look at it directly.
    for (verifier.in.blocks) |block| for (block.steps) |one| {
        const to, const from: ?steps.VariableId = switch (one.kind) {
            .assign => |inner| if (inner.value == .copy) .{ inner.to, inner.value.copy } else continue,
            .fit => |inner| if (inner.value == .copy) .{ inner.to, inner.value.copy } else continue,
            .unpack => |inner| .{ inner.to, inner.from },
            inline .read, .value => |inner| .{ inner.to, if (verifier.program.hasText(verifier.in.variables[inner.from.of].type)) inner.from.of else null },
            else => continue,
        };
        if (!verifier.in.variables[to].only_looks) continue;
        if (from) |id| try seen[id].append(verifier.arena, to) else in_field[to] = true;
    };
    var waiting: std.ArrayList(steps.VariableId) = .empty;
    const done = try verifier.arena.alloc(bool, count);
    for (0..count + 1) |number| {
        @memset(done, false);
        // The last round is for the texts in fields.
        const list = if (number == count) &verifier.in_fields else &verifier.looks[number];
        if (number == count) {
            for (in_field, 0..) |is_there, id| if (is_there) try waiting.append(verifier.arena, @intCast(id));
        } else {
            if (!verifier.has(@intCast(number))) continue;
            try waiting.appendSlice(verifier.arena, seen[number].items);
        }
        while (waiting.pop()) |id| {
            if (done[id]) continue;
            done[id] = true;
            try list.append(verifier.arena, id);
            try waiting.appendSlice(verifier.arena, seen[id].items);
        }
    }
}

/// The text of a variable has ended or belongs to somebody else, so nobody may look at it through this one any more.
fn lookNoMore(verifier: *const Verifier, now: *Facts, id: steps.VariableId) void {
    for (verifier.looks[id].items) |other| now.set(verifier.bases[other]);
}

/// The same for all texts that lie in a field.
fn fieldEnds(verifier: *const Verifier, now: *Facts) void {
    for (verifier.in_fields.items) |other| now.set(verifier.bases[other]);
}

/// A step gives a variable a plain value. A text that it has already would get lost.
fn give(verifier: *Verifier, is_last: bool, now: *Facts, to: steps.VariableId) Error!void {
    if (verifier.has(to)) {
        try needEmpty(verifier, is_last, now, .{ .of = to, .path = &.{} });
        lookNoMore(verifier, now, to);
    }
    fill(verifier, now, to);
}

/// The text of an operand has gone to somebody else.
fn taken(verifier: *Verifier, now: *Facts, operand: steps.Operand) void {
    if (operand != .move) return;
    empty(verifier, now, operand.move);
    lookNoMore(verifier, now, operand.move);
}

/// The facts of a variable. A `*User` has one for its address, and behind it those of the object.
fn variableSize(verifier: *Verifier, kind: Type) Error!usize {
    return if (kind.hasStar()) 1 + @as(usize, try size(verifier, kind.bare())) else try size(verifier, kind);
}

/// How many facts stand in front of those of the fields.
fn before(verifier: *const Verifier, id: u32) u32 {
    return @intFromBool(verifier.program.structs[id].?.deinit != null);
}

/// How many facts there are about a value of this type in a field.
fn size(verifier: *Verifier, kind: Type) Error!u32 {
    if (kind.hasStar()) return 1;
    const id = kind.bare().declaration() orelse return 1;
    if (verifier.sizes[id]) |known| return known;
    var count: u32 = before(verifier, id);
    for (verifier.program.structs[id].?.fields) |field| count += try size(verifier, field.type);
    verifier.sizes[id] = count;
    return count;
}

/// The facts of a place, or null if it lies in an object that existed before, which has all its values.
fn part(verifier: *Verifier, place: steps.Place) Error!?Part {
    var outer: Part = switch (verifier.roles[place.of]) {
        .holds => .{ .start = verifier.bases[place.of], .count = 0 },
        .name => return null,
        .room => |in| try part(verifier, in) orelse return null,
    };
    if (outer.is_behind) return outer;
    var kind = verifier.in.variables[place.of].type;
    if (place.path.len == 0) {
        outer.count = try variableSize(verifier, kind);
        return outer;
    }
    if (kind.hasStar()) outer.start += 1;
    kind = kind.withoutStar();
    for (place.path) |position| {
        if (kind.hasStar()) return .{ .start = outer.start, .count = 1, .is_behind = true };
        const id = kind.bare().declaration().?;
        const fields = verifier.program.structs[id].?.fields;
        outer.start += before(verifier, id);
        for (fields[0..position]) |field| outer.start += try size(verifier, field.type);
        kind = fields[position].type;
    }
    outer.count = try size(verifier, kind);
    return outer;
}

/// Follows every way with the facts about what can still be missing.
pub fn follow(verifier: *Verifier) Error!void {
    const in = verifier.in;
    const total = verifier.bases[in.variables.len];
    var start: Facts = try .initEmpty(verifier.arena, 2 * total);
    for (verifier.roles, 0..) |role, id| {
        const is_given = id < in.parameter_count and !(id == 0 and in.makes != null);
        if (is_given) {
            if (role == .holds) start.setRangeValue(.{ .start = total + verifier.bases[id], .end = total + verifier.bases[id + 1] }, true);
            continue;
        }
        const count = if (role == .room) 1 else verifier.bases[id + 1] - verifier.bases[id];
        start.setRangeValue(.{ .start = verifier.bases[id], .end = verifier.bases[id] + count }, true);
    }
    // An `init` makes its object complete by coming to its end.
    if (in.makes) |id| start.setRangeValue(.{ .start = 0, .end = before(verifier, id) }, false);
    var visitor: Visitor = .{ .verifier = verifier };
    try walk.follow(verifier.arena, in.blocks, start, &visitor);
}

const Visitor = struct {
    verifier: *Verifier,

    pub fn step(visitor: *Visitor, one: steps.Step, now: *Facts, place: walk.Place) Error!void {
        const verifier = visitor.verifier;
        const is_last = place.is_last;
        if (is_last) {
            verifier.fault.block = place.block;
            verifier.show(one);
        }
        if (steps.placeIn(one)) |found| if (found.index) |index| try need(verifier, is_last, now, index);
        switch (one.kind) {
            .assign => |inner| if (Verifier.isNothing(inner.value)) {
                if (verifier.roles[inner.to] != .holds) return now.unset(verifier.bases[inner.to]);
                try needEmpty(verifier, is_last, now, .{ .of = inner.to, .path = &.{} });
                hasNothing(verifier, now, inner.to);
            } else {
                try need(verifier, is_last, now, inner.value);
                taken(verifier, now, inner.value);
                try give(verifier, is_last, now, inner.to);
            },
            .between => |inner| {
                try need(verifier, is_last, now, inner.left);
                try need(verifier, is_last, now, inner.right);
                taken(verifier, now, inner.left);
                try give(verifier, is_last, now, inner.to);
            },
            .length => |inner| {
                try need(verifier, is_last, now, inner.of);
                fill(verifier, now, inner.to);
            },
            .byte => |inner| {
                try need(verifier, is_last, now, inner.of);
                try need(verifier, is_last, now, inner.position);
                fill(verifier, now, inner.to);
            },
            .text_at => |inner| {
                try need(verifier, is_last, now, inner.address);
                try give(verifier, is_last, now, inner.to);
            },
            .combined => |inner| {
                for ([_]steps.Operand{ inner.a, inner.b, inner.c }) |operand| try need(verifier, is_last, now, operand);
                fill(verifier, now, inner.to);
            },
            .count => |inner| try need(verifier, is_last, now, .{ .copy = inner.to }),
            .before => |inner| {
                try need(verifier, is_last, now, inner.value);
                fill(verifier, now, inner.to);
            },
            .fit => |inner| {
                try need(verifier, is_last, now, inner.value);
                taken(verifier, now, inner.value);
                try give(verifier, is_last, now, inner.to);
            },
            .cast => |inner| {
                try need(verifier, is_last, now, inner.value);
                fill(verifier, now, inner.to);
            },
            .read => |inner| {
                try needPlace(verifier, is_last, now, inner.from);
                try give(verifier, is_last, now, inner.to);
            },
            .has => |inner| {
                try needPlace(verifier, is_last, now, inner.from);
                fill(verifier, now, inner.to);
            },
            .value => |inner| {
                try needPlace(verifier, is_last, now, inner.from);
                if (inner.takes_all) taken(verifier, now, .{ .move = inner.from.of });
                try give(verifier, is_last, now, inner.to);
            },
            .set => |inner| {
                try need(verifier, is_last, now, inner.value);
                try needName(verifier, is_last, now, inner.to.of);
                taken(verifier, now, inner.value);
                if (inner.ends_old) {
                    try needPlace(verifier, is_last, now, inner.to);
                    fieldEnds(verifier, now);
                } else if (inner.to.index != null) {
                    return addPart(verifier, now, inner.to);
                } else if (verifier.program.hasText(verifier.typeAt(inner.to))) try needEmpty(verifier, is_last, now, inner.to);
                try fillPlace(verifier, now, inner.to);
            },
            .name => |inner| {
                try needPlace(verifier, is_last, now, inner.from);
                now.unset(verifier.bases[inner.to]);
            },
            .room => |inner| {
                try needName(verifier, is_last, now, inner.in.of);
                now.unset(verifier.bases[inner.to]);
                now.set(verifier.bases[inner.to] + 1);
            },
            .full => |inner| {
                const kind = verifier.typeAt(inner).bare();
                // All elements of an array have got their values, one after the other.
                const is_array = inner.path.len == 0 and verifier.program.structs[kind.declaration().?].?.length != null;
                if (is_array) try fillPlace(verifier, now, inner);
                var own = try part(verifier, inner);
                if (own) |*facts| if (!facts.is_behind) {
                    if (inner.path.len == 0 and verifier.in.variables[inner.of].type.hasStar()) facts.start += 1;
                    fillFacts(verifier, now, facts.start, before(verifier, kind.declaration().?));
                };
                try needPlace(verifier, is_last, now, inner);
                // An object in a variable needs no room, but its `deinit` may run only when it is complete.
                var is_open = is_array or inner.path.len == 0 and before(verifier, kind.declaration().?) > 0;
                for (verifier.rooms.items) |room| {
                    const in = verifier.roles[room].room;
                    if (in.of != inner.of or !std.mem.eql(u32, in.path, inner.path)) continue;
                    if (now.isSet(verifier.bases[room] + 1)) is_open = true;
                    now.unset(verifier.bases[room] + 1);
                }
                if (is_last and !is_open) return verifier.wrong("nobody has begun to make this object");
            },
            .new => |inner| {
                try needEmpty(verifier, is_last, now, .{ .of = inner.to, .path = &.{} });
                empty(verifier, now, inner.to);
                fillFacts(verifier, now, verifier.bases[inner.to], 1);
            },
            .move => |inner| {
                try need(verifier, is_last, now, .{ .copy = inner.from });
                try needName(verifier, is_last, now, inner.to.of);
                if (inner.to.index != null) {
                    empty(verifier, now, inner.from);
                    return addPart(verifier, now, inner.to);
                }
                try needEmpty(verifier, is_last, now, inner.to);
                const start = verifier.bases[inner.from];
                const brings = isThere(verifier, now, start, verifier.bases[inner.from + 1] - start);
                if (!brings and inner.to.path.len == 0 and verifier.roles[inner.to.of] == .holds) hasNothing(verifier, now, inner.to.of) else try fillPlace(verifier, now, inner.to);
                empty(verifier, now, inner.from);
            },
            .replace => |inner| {
                try need(verifier, is_last, now, .{ .copy = inner.from });
                try needPlace(verifier, is_last, now, inner.to);
                empty(verifier, now, inner.from);
                fieldEnds(verifier, now);
            },
            .end => |id| {
                try need(verifier, is_last, now, .{ .copy = id });
                empty(verifier, now, id);
                if (verifier.has(id)) lookNoMore(verifier, now, id) else fieldEnds(verifier, now);
            },
            .end_in => |field| {
                fieldEnds(verifier, now);
                try needPlace(verifier, is_last, now, field);
                const own = (try part(verifier, field)).?;
                emptyFacts(verifier, now, own.start, own.count);
            },
            .template => |inner| {
                for (inner.parts) |operand| try need(verifier, is_last, now, operand);
                for (inner.parts) |operand| taken(verifier, now, operand);
                try give(verifier, is_last, now, inner.to);
            },
            .print => |inner| for (inner.parts) |operand| try need(verifier, is_last, now, operand),
            .list => |inner| {
                for (inner.values) |operand| {
                    try need(verifier, is_last, now, operand);
                    // Nothing can go to two elements.
                    if (operand == .move) taken(verifier, now, operand);
                }
                try needName(verifier, is_last, now, inner.to);
                try needEmpty(verifier, is_last, now, .{ .of = inner.to, .path = &.{} });
                try fillPlace(verifier, now, .{ .of = inner.to, .path = &.{} });
            },
            .fill => |inner| {
                try need(verifier, is_last, now, inner.value);
                try needName(verifier, is_last, now, inner.to);
                try needEmpty(verifier, is_last, now, .{ .of = inner.to, .path = &.{} });
                try fillPlace(verifier, now, .{ .of = inner.to, .path = &.{} });
            },
            .end_first => |inner| {
                try need(verifier, is_last, now, .{ .copy = inner.count });
                try needName(verifier, is_last, now, inner.of);
                fieldEnds(verifier, now);
                try emptyPlace(verifier, now, inner.of);
            },
            .blank => |field| {
                try needEmpty(verifier, is_last, now, field);
                try fillPlace(verifier, now, field);
            },
            .free => |id| {
                const start = verifier.bases[id];
                if (is_last and now.isSet(start)) return verifier.wrong("something is used before it has a value");
                if (is_last and isThere(verifier, now, start + 1, verifier.bases[id + 1] - start - 1)) return verifier.wrong("an object gets lost");
                empty(verifier, now, id);
            },
            .note, .end_trace => {},
            .trace => |inner| {
                try need(verifier, is_last, now, inner.of);
                try give(verifier, is_last, now, inner.to);
            },
            .address => |inner| {
                try needPlace(verifier, is_last, now, .{ .of = inner.of, .path = &.{} });
                fill(verifier, now, inner.to);
            },
            .at_address => |inner| {
                try need(verifier, is_last, now, inner.address);
                now.unset(verifier.bases[inner.to]);
            },
            .drop => |id| try needEmpty(verifier, is_last, now, .{ .of = id, .path = &.{} }),
            .copy => |inner| {
                try needPlace(verifier, is_last, now, .{ .of = inner.from, .path = &.{} });
                try needName(verifier, is_last, now, inner.to);
                try fillPlace(verifier, now, .{ .of = inner.to, .path = &.{} });
            },
            .call => |inner| {
                const makes = verifier.program.functions[inner.function].makes != null;
                for (inner.arguments, 0..) |argument, position| {
                    if (!(makes and position == 0)) try need(verifier, is_last, now, argument);
                    if (argument == .move) empty(verifier, now, argument.move);
                }
                for (inner.arguments) |argument| if (argument == .move) fieldEnds(verifier, now);
                if (inner.exception) |id| try give(verifier, is_last, now, id);
                if (inner.to) |id| if (verifier.has(id)) {
                    try give(verifier, is_last, now, id);
                    return;
                };
                const to = if (makes) inner.arguments[0].copy else inner.to orelse return;
                if (isNameFrom(verifier, inner.function)) return now.unset(verifier.bases[to]);
                const kind = verifier.in.variables[to].type;
                if (kind.bare().isObject()) {
                    if (is_last) try newPlace(verifier, to, inner.arguments[@intFromBool(makes)..]);
                    try needName(verifier, is_last, now, to);
                }
                // An `init` gets the memory of a `*User`, which is there already.
                if (makes and kind.hasStar()) {
                    const facts = try part(verifier, .{ .of = to, .path = &.{} }) orelse return;
                    if (is_last and now.isSet(facts.start)) return verifier.wrong("something is used before it has a value");
                } else try needEmpty(verifier, is_last, now, .{ .of = to, .path = &.{} });
                try fillPlace(verifier, now, .{ .of = to, .path = &.{} });
            },
            .pack => |inner| {
                for (inner.values) |operand| try need(verifier, is_last, now, operand);
                for (inner.values) |operand| taken(verifier, now, operand);
                try give(verifier, is_last, now, inner.to);
            },
            .which => |inner| {
                try need(verifier, is_last, now, inner.value);
                fill(verifier, now, inner.to);
            },
            .unpack => |inner| {
                try need(verifier, is_last, now, .{ .copy = inner.from });
                try give(verifier, is_last, now, inner.to);
            },
        }
    }

    /// Where a variable is known to be `undefined`, there is no object that would have to end. Behind a call that can fail, either the result or the
    /// exception is there.
    pub fn along(visitor: *Visitor, id: steps.BlockId, position: usize, now: *Facts) Error!void {
        const verifier = visitor.verifier;
        const block = verifier.in.blocks[id];
        if (walk.nothingAlong(block, position)) |nothing| return emptyPlace(verifier, now, nothing);
        if (block.end == .failed) {
            const call = block.steps[block.steps.len - 1].kind.call;
            if (position == 0 and verifier.program.functions[call.function].makes != null) try notMade(verifier, now, call.arguments[0].copy);
            return;
        }
        const asked = walk.askedAtEnd(block) orelse return;
        if (position == 0 or asked.path.len > 0 or verifier.roles[asked.of] != .holds) return;
        hasNothing(verifier, now, asked.of);
    }

    pub fn end(visitor: *Visitor, one: steps.End, now: *const Facts, place: walk.Place) Error!void {
        const verifier = visitor.verifier;
        verifier.fault.block = place.block;
        verifier.hide();
        switch (one) {
            .goto, .failed => {},
            .branch => |branch| try need(verifier, true, now, branch.condition),
            .choose => |choose| try need(verifier, true, now, choose.value),
            .@"return" => {
                if (verifier.in.result) |id| try need(verifier, true, now, .{ .copy = id });
                if (verifier.in.makes != null) try need(verifier, true, now, .{ .copy = 0 });
                try allEnded(verifier, now);
                // Nobody gets an exception, so nothing can be left in its place.
                if (verifier.in.exception) |id| if (verifier.has(id)) try hasEnded(verifier, now, id);
            },
            .fail => {
                try need(verifier, true, now, .{ .copy = verifier.in.exception.? });
                try allEnded(verifier, now);
                // The same holds for the object that an `init` has not finished.
                if (verifier.in.makes) |id| for (verifier.program.structs[id].?.fields, 0..) |field, position| if (verifier.needsEnd(field.type)) {
                    const own = (try part(verifier, .{ .of = 0, .path = &.{@intCast(position)} })).?;
                    if (isThere(verifier, now, own.start, own.count)) return verifier.wrong("an object never ends");
                };
                // Nobody gets the result, so nothing can be left in its place.
                if (verifier.in.result) |id| if (verifier.roles[id] == .holds and verifier.needsEnd(verifier.in.variables[id].type)) try hasEnded(verifier, now, id);
            },
        }
    }
};

/// Whether the function leaves nothing behind.
fn allEnded(verifier: *Verifier, now: *const Facts) Error!void {
    for (verifier.ending.items) |id| try hasEnded(verifier, now, id);
    for (verifier.rooms.items) |room| {
        if (now.isSet(verifier.bases[room] + 1)) return verifier.wrong("an object is never finished");
    }
}

fn hasEnded(verifier: *Verifier, now: *const Facts, id: steps.VariableId) Error!void {
    if (isThere(verifier, now, verifier.bases[id], verifier.bases[id + 1] - verifier.bases[id])) return verifier.wrong("an object never ends");
}

/// Whether a function gives another name for an object that exists (M12).
fn isNameFrom(verifier: *const Verifier, id: steps.FunctionId) bool {
    const function = verifier.program.functions[id];
    return if (function.result) |result| function.variables[result].is_name else false;
}

/// A new object is made in a place of its own. An argument that lies there would be written over while it is still read.
fn newPlace(verifier: *Verifier, to: steps.VariableId, arguments: []const steps.Operand) Error!void {
    if (verifier.roles[to] == .name) return verifier.wrong("a new object is made over one that exists");
    const own = try part(verifier, .{ .of = to, .path = &.{} }) orelse return;
    for (arguments) |argument| {
        const id = switch (argument) {
            .known => continue,
            .copy, .move => |id| id,
        };
        if (!verifier.typeIn(argument).bare().isObject()) continue;
        const other = try part(verifier, .{ .of = id, .path = &.{} }) orelse continue;
        if (own.start < other.start + other.count and other.start < own.start + own.count) return verifier.wrong("a new object is made over one of the arguments");
    }
}

fn need(verifier: *Verifier, is_last: bool, now: *const Facts, operand: steps.Operand) Error!void {
    switch (operand) {
        .known => {},
        .copy, .move => |id| try needPlace(verifier, is_last, now, .{ .of = id, .path = &.{} }),
    }
}

/// Everything in this place has to have a value.
fn needPlace(verifier: *Verifier, is_last: bool, now: *const Facts, place: steps.Place) Error!void {
    if (!is_last) return;
    try needName(verifier, is_last, now, place.of);
    const own = try part(verifier, place) orelse return;
    for (own.start..own.start + own.count) |fact| if (now.isSet(fact)) return verifier.wrong("something is used before it has a value");
}

/// If the variable is a name, there has to be something that it names.
fn needName(verifier: *Verifier, is_last: bool, now: *const Facts, id: steps.VariableId) Error!void {
    if (is_last and verifier.roles[id] != .holds and now.isSet(verifier.bases[id])) return verifier.wrong("a name is used before it names an object");
}

fn fill(verifier: *Verifier, now: *Facts, to: steps.VariableId) void {
    fillFacts(verifier, now, verifier.bases[to], 1);
}

fn fillFacts(verifier: *const Verifier, now: *Facts, start: usize, count: usize) void {
    const total = verifier.bases[verifier.in.variables.len];
    now.setRangeValue(.{ .start = start, .end = start + count }, false);
    now.setRangeValue(.{ .start = total + start, .end = total + start + count }, true);
}

/// An `init` has failed, so there is no object. The memory of a `*User` is still there.
fn notMade(verifier: *Verifier, now: *Facts, id: steps.VariableId) Error!void {
    if (!verifier.in.variables[id].type.hasStar()) return emptyPlace(verifier, now, id);
    const start = verifier.bases[id] + 1;
    emptyFacts(verifier, now, start, verifier.bases[id + 1] - start);
}

fn emptyFacts(verifier: *const Verifier, now: *Facts, start: usize, count: usize) void {
    const total = verifier.bases[verifier.in.variables.len];
    now.setRangeValue(.{ .start = start, .end = start + count }, true);
    now.setRangeValue(.{ .start = total + start, .end = total + start + count }, false);
}

/// Takes everything out of a variable.
fn empty(verifier: *const Verifier, now: *Facts, id: steps.VariableId) void {
    const total = verifier.bases[verifier.in.variables.len];
    const start = verifier.bases[id];
    const behind = verifier.bases[id + 1];
    now.setRangeValue(.{ .start = start, .end = behind }, true);
    now.setRangeValue(.{ .start = total + start, .end = total + behind }, false);
}

/// The same for a variable that can also be a name. An object that was going to be made in a room has not been begun.
fn emptyPlace(verifier: *Verifier, now: *Facts, id: steps.VariableId) Error!void {
    switch (verifier.roles[id]) {
        .holds => empty(verifier, now, id),
        .name => now.set(verifier.bases[id]),
        .room => {
            now.unset(verifier.bases[id] + 1);
            const own = try part(verifier, .{ .of = id, .path = &.{} }) orelse return;
            if (own.is_behind) return;
            const total = verifier.bases[verifier.in.variables.len];
            now.setRangeValue(.{ .start = own.start, .end = own.start + own.count }, true);
            now.setRangeValue(.{ .start = total + own.start, .end = total + own.start + own.count }, false);
        },
    }
}

/// Notes that a variable has the value `undefined`, and so no object.
fn hasNothing(verifier: *const Verifier, now: *Facts, id: steps.VariableId) void {
    const total = verifier.bases[verifier.in.variables.len];
    now.setRangeValue(.{ .start = verifier.bases[id], .end = verifier.bases[id + 1] }, false);
    now.setRangeValue(.{ .start = total + verifier.bases[id], .end = total + verifier.bases[id + 1] }, false);
}

/// Whether any of these facts says that something can be there.
fn isThere(verifier: *const Verifier, now: *const Facts, start: usize, count: usize) bool {
    const total = verifier.bases[verifier.in.variables.len];
    for (total + start..total + start + count) |fact| if (now.isSet(fact)) return true;
    return false;
}

/// An object that needs an end must not be written over.
fn needEmpty(verifier: *Verifier, is_last: bool, now: *const Facts, place: steps.Place) Error!void {
    if (!is_last or !verifier.needsEnd(verifier.typeAt(place)) or place.path.len == 0 and verifier.in.variables[place.of].only_looks) return;
    const own = try part(verifier, place) orelse return;
    if (!own.is_behind and isThere(verifier, now, own.start, own.count)) return verifier.wrong("an object gets lost");
}

/// An array gets one of its elements. It is not complete by that, but something is in it that has to end.
fn addPart(verifier: *Verifier, now: *Facts, place: steps.Place) Error!void {
    const own = try part(verifier, place) orelse return;
    const total = verifier.bases[verifier.in.variables.len];
    if (!own.is_behind) now.setRangeValue(.{ .start = total + own.start, .end = total + own.start + own.count }, true);
}

fn fillPlace(verifier: *Verifier, now: *Facts, place: steps.Place) Error!void {
    const own = try part(verifier, place) orelse return;
    if (!own.is_behind) fillFacts(verifier, now, own.start, own.count);
}

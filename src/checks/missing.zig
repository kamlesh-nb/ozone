//! Whether a value that can be missing is really there wherever the program takes it out (O5, E0401).
//!
//! `types/checked.zig` has decided where `age` is an `int` and not a `?int` any more. For that, it relied on each check until something obvious ended
//! it. This file makes sure on the steps that it could: the object of a checked field can also change under another name, in a function, or in a
//! `defer` that runs later than it stands in the source. Whatever gets past this check has a value.
//!
//! There is one fact for each place that is asked for: that it can be missing. `summaries/places.zig` knows which names can mean the same object.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const steps = @import("../middle/steps.zig");
const walk = @import("../middle/walk.zig");
const places = @import("../summaries/places.zig");
const functions = @import("../summaries/functions.zig");
const Type = @import("../types/table.zig").Type;

const Facts = walk.Facts;
const Object = places.Object;
const Error = error{OutOfMemory};

/// Checks every function that takes a value out somewhere. Most do not, and cost nothing here.
pub fn check(arena: std.mem.Allocator, source: files.Sources, program: steps.Program, summaries: []const functions.Summary, faults: *messages.List) Error!void {
    var memory: std.heap.ArenaAllocator = .init(arena);
    defer memory.deinit();
    defer faults.in_copy = false;
    for (program.functions) |*function| {
        faults.in_copy = function.is_copy;
        if (!takesValue(program, function)) continue;
        _ = memory.reset(.retain_capacity);
        const own = memory.allocator();
        var names: places.Names = try .find(own, program, function, summaries);
        var visitor: Visitor = .{ .arena = arena, .own = own, .source = source, .program = program, .in = function, .names = &names, .faults = faults, .first = names.bases[function.variables.len] };
        try visitor.collect();
        const all = try names.start();
        var start: Facts = try .initEmpty(own, visitor.first + visitor.asked.items.len);
        var set = all.iterator(.{});
        while (set.next()) |fact| start.set(fact);
        start.setRangeValue(.{ .start = visitor.first, .end = start.bit_length }, true);
        try walk.follow(own, function.blocks, start, &visitor);
    }
}

fn takesValue(program: steps.Program, function: *const steps.Function) bool {
    for (function.blocks) |block| for (block.steps) |step| {
        var all: Needed = .{ .program = program, .in = function, .step = step };
        if (all.next() != null) return true;
    };
    return false;
}

/// Goes through the places that have to be there when a step begins: the one whose value it takes out, and each object on its way to a field.
const Needed = struct {
    program: steps.Program,
    in: *const steps.Function,
    step: steps.Step,
    /// Which place of the step is looked at, and how much of its path.
    position: usize = 0,
    length: usize = 0,

    fn next(all: *Needed) ?steps.Place {
        while (all.placeAt(all.position)) |found| {
            const place, const is_taken = found;
            while (all.length < place.path.len or all.length == place.path.len and is_taken) {
                const length = all.length;
                all.length += 1;
                const part: steps.Place = .{ .of = place.of, .path = place.path[0..length] };
                if (all.typeAt(part).hasQuestion()) return part;
            }
            all.position += 1;
            all.length = 0;
        }
        return null;
    }

    fn typeAt(all: *const Needed, place: steps.Place) Type {
        var kind = all.in.variables[place.of].type;
        for (place.path) |position| kind = all.program.structs[kind.bare().declaration().?].?.fields[position].type;
        return kind;
    }

    /// One of the places of the step, and whether what is there is needed itself.
    fn placeAt(all: *const Needed, position: usize) ?struct { steps.Place, bool } {
        const variables = all.in.variables;
        switch (all.step.kind) {
            .value => |value| if (position == 0) return .{ value.from, true },
            .read => |read| if (position == 0) return .{ read.from, false },
            .has => |has| if (position == 0) return .{ has.from, false },
            .set => |set| if (position == 0) return .{ set.to, false },
            .room => |room| if (position == 0) return .{ room.in, false },
            .name => |name| if (position == 0) return .{ name.from, !variables[name.to].type.hasQuestion() },
            .move, .replace => |move| {
                if (position == 0) return .{ move.to, false };
                if (position == 1) return .{ whole(move.from), !all.typeAt(move.to).hasQuestion() };
            },
            .copy => |copy| {
                if (position == 0) return .{ whole(copy.to), true };
                if (position == 1) return .{ whole(copy.from), true };
            },
            .list => |list| if (position < list.values.len and list.values[position] == .move) {
                const element = all.program.structs[variables[list.to].type.declaration().?].?.fields[0].type;
                return .{ whole(list.values[position].move), !element.hasQuestion() };
            },
            .address => |address| if (position == 0) return .{ whole(address.of), true },
            .call => |call| if (position < call.arguments.len) {
                const id = places.argument(call.arguments[position]) orelse return .{ whole(0), false };
                const target = all.program.functions[call.function];
                // An `init` only gets the memory.
                const is_made = target.makes != null and position == 0;
                if (position >= target.parameter_count) return .{ whole(id), false };
                return .{ whole(id), variables[id].type.bare().isObject() and !is_made and !target.variables[position].type.hasQuestion() };
            },
            else => {},
        }
        return null;
    }

    fn whole(id: steps.VariableId) steps.Place {
        return .{ .of = id, .path = &.{} };
    }
};

/// What a step does with one place.
const Effect = enum { nothing, has_value, can_miss };

const Visitor = struct {
    /// Where the messages live.
    arena: std.mem.Allocator,
    /// Where everything lives that only this function needs.
    own: std.mem.Allocator,
    source: files.Sources,
    program: steps.Program,
    in: *const steps.Function,
    names: *places.Names,
    faults: *messages.List,
    /// The number of the first fact that belongs to this file. Those in front of it belong to `names`.
    first: usize,
    /// The variables with a `?` in their type, and behind them the fields that are asked for or taken out.
    asked: std.ArrayList(steps.Place) = .empty,
    /// For each variable, its position on this list.
    positions: []?usize = &.{},
    /// Where the fields begin.
    first_field: usize = 0,
    /// Where there is a message already. A `defer` has steps on every way out.
    said: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn collect(visitor: *Visitor) Error!void {
        visitor.positions = try visitor.own.alloc(?usize, visitor.in.variables.len);
        for (visitor.in.variables, visitor.positions, 0..) |variable, *position, id| {
            position.* = if (variable.type.hasQuestion()) visitor.asked.items.len else null;
            if (position.* != null) try visitor.asked.append(visitor.own, .{ .of = @intCast(id), .path = &.{} });
        }
        visitor.first_field = visitor.asked.items.len;
        for (visitor.in.blocks) |block| for (block.steps) |one| {
            if (one.kind == .has and visitor.factFor(one.kind.has.from) == null) try visitor.asked.append(visitor.own, one.kind.has.from);
            var all: Needed = .{ .program = visitor.program, .in = visitor.in, .step = one };
            while (all.next()) |place| if (visitor.factFor(place) == null) try visitor.asked.append(visitor.own, place);
        };
    }

    fn factFor(visitor: *const Visitor, place: steps.Place) ?usize {
        if (place.path.len == 0) return visitor.first + (visitor.positions[place.of] orelse return null);
        for (visitor.asked.items[visitor.first_field..], visitor.first + visitor.first_field..) |one, fact| if (same(one, place)) return fact;
        return null;
    }

    fn same(a: steps.Place, b: steps.Place) bool {
        return a.of == b.of and std.mem.eql(u32, a.path, b.path);
    }

    pub fn step(visitor: *Visitor, one: steps.Step, now: *Facts, place: walk.Place) Error!void {
        if (place.is_last) {
            var all: Needed = .{ .program = visitor.program, .in = visitor.in, .step = one };
            while (all.next()) |from| if (now.isSet(visitor.factFor(from).?)) {
                try visitor.report(one, from, place);
                break;
            };
        }
        // A step writes into one variable at most, and only some steps can reach a field. A function can have thousands of both.
        const to: ?steps.VariableId = switch (one.kind) {
            .assign => |assign| assign.to,
            .unpack => |unpack| unpack.to,
            .fit => |fit| fit.to,
            .read => |read| read.to,
            .call => |call| call.to,
            .name => |name| name.to,
            .new => |new| new.to,
            .at_address => |found| found.to,
            .move, .replace => |move| if (move.to.path.len == 0) move.to.of else null,
            .full => |full| if (full.path.len == 0) full.of else null,
            else => null,
        };
        if (to) |id| if (visitor.positions[id]) |position| try visitor.apply(one, position, now);
        switch (one.kind) {
            .assign, .set, .move, .replace, .room, .full, .name, .at_address, .new, .copy, .call => {
                for (visitor.first_field..visitor.asked.items.len) |position| try visitor.apply(one, position, now);
            },
            else => {},
        }
        try visitor.names.apply(one, now);
    }

    fn apply(visitor: *Visitor, one: steps.Step, position: usize, now: *Facts) Error!void {
        const fact = visitor.first + position;
        switch (try visitor.effect(one, visitor.asked.items[position], now)) {
            .nothing => {},
            .has_value => now.unset(fact),
            .can_miss => now.set(fact),
        }
    }

    pub fn end(_: *Visitor, _: steps.End, _: *const Facts, _: walk.Place) Error!void {}

    /// A block that ends with the question whether a place has a value leads to one block where it has.
    pub fn along(visitor: *Visitor, id: steps.BlockId, position: usize, now: *Facts) Error!void {
        const asked = walk.askedAtEnd(visitor.in.blocks[id]) orelse return;
        if (position == 0) now.unset(visitor.factFor(asked).?);
    }

    // ---- What a step does ----

    /// What a step does with a place that is asked for. Without facts, it says what the step could do anywhere, which is enough for a message.
    fn effect(visitor: *Visitor, one: steps.Step, asked: steps.Place, now: ?*const Facts) Error!Effect {
        const is_variable = asked.path.len == 0;
        switch (one.kind) {
            .assign => |assign| if (assign.to == asked.of) return if (is_variable) visitor.behind(assign.value, now) else .can_miss,
            .fit => |fit| if (is_variable and fit.to == asked.of) return .has_value,
            .read => |read| if (is_variable and read.to == asked.of) {
                const fact = visitor.factFor(read.from) orelse return .can_miss;
                return if (now == null or now.?.isSet(fact)) .can_miss else .has_value;
            },
            .set => |set| {
                if (is_variable) return .nothing;
                const found = visitor.behind(set.value, now);
                if (same(set.to, asked)) return found;
                if (found == .can_miss and try visitor.passes(asked, set.to, now)) return .can_miss;
            },
            .move, .replace => |move| {
                const found = visitor.behind(.{ .copy = move.from }, now);
                if (same(move.to, asked)) return found;
                if (is_variable) return .nothing;
                if (move.to.path.len > 0 and found == .can_miss and try visitor.passes(asked, move.to, now)) return .can_miss;
                return visitor.goesTo(asked, move.to, now);
            },
            .full => |full| if (same(full, asked)) return .has_value,
            .room => |room| {
                if (room.to == asked.of) return .can_miss;
                if (!is_variable) return visitor.goesTo(asked, room.in, now);
            },
            .name => |name| if (name.to == asked.of) {
                if (!is_variable) return .can_miss;
                // `s as Square` has nothing if it is something else.
                const from = visitor.typeAlong(name.from);
                if (visitor.program.isTrait(from) and !visitor.program.isTrait(visitor.in.variables[name.to].type)) return .can_miss;
                if (!from.hasQuestion()) return .has_value;
                const fact = visitor.factFor(name.from) orelse return .can_miss;
                return if (now == null or now.?.isSet(fact)) .can_miss else .has_value;
            },
            .at_address => |found| if (found.to == asked.of) return if (is_variable) .has_value else .can_miss,
            .new => |new| if (new.to == asked.of) return if (is_variable) .has_value else .can_miss,
            .copy => |copy| if (copy.to == asked.of) return .can_miss,
            .unpack => |unpack| if (unpack.to == asked.of) return .can_miss,
            .call => |call| {
                if (call.to == asked.of) {
                    const target = visitor.program.functions[call.function];
                    return if (is_variable and !target.variables[target.result.?].type.hasQuestion()) .has_value else .can_miss;
                }
                if (is_variable) return .nothing;
                const changes = visitor.names.summaries[call.function].changes;
                for (call.arguments[0..changes.len], changes) |argument, is_changed| {
                    if (is_changed and argument == .copy and try visitor.liesIn(asked, argument.copy, now)) return .can_miss;
                }
            },
            else => {},
        }
        return .nothing;
    }

    /// Whether a value of a type with a `?` can be missing.
    fn behind(visitor: *const Visitor, value: steps.Operand, now: ?*const Facts) Effect {
        switch (value) {
            .known => |known| return if (known.value == .missing) .can_miss else .has_value,
            .copy, .move => |id| {
                const fact = visitor.factFor(.{ .of = id, .path = &.{} }) orelse return .has_value;
                return if (now == null or now.?.isSet(fact)) .can_miss else .has_value;
            },
        }
    }

    /// An object goes to a place, and brings fields of its own.
    fn goesTo(visitor: *Visitor, asked: steps.Place, to: steps.Place, now: ?*const Facts) Error!Effect {
        if (to.path.len == 0) return if (to.of == asked.of) .can_miss else .nothing;
        // If it is the last field that gets another object, what counts is whether there is one.
        for (1..asked.path.len) |length| {
            if (try visitor.passes(.{ .of = asked.of, .path = asked.path[0..length] }, to, now)) return .can_miss;
        }
        return .nothing;
    }

    /// The type of a place, with its `?` and its `*`.
    fn typeAlong(visitor: *const Visitor, place: steps.Place) Type {
        const all: Needed = .{ .program = visitor.program, .in = visitor.in, .step = undefined };
        return all.typeAt(place);
    }

    fn typeAt(visitor: *const Visitor, of: steps.VariableId, path: []const u32) Type {
        var kind = visitor.in.variables[of].type.bare();
        for (path) |position| kind = visitor.program.structs[kind.declaration().?].?.fields[position].type.bare();
        return kind;
    }

    /// Whether the last field on the way to a place can be the field that `to` means.
    fn passes(visitor: *Visitor, asked: steps.Place, to: steps.Place, now: ?*const Facts) Error!bool {
        const last = to.path.len - 1;
        const length = asked.path.len - 1;
        const outer = asked.path[0..length];
        if (asked.path[length] != to.path[last] or visitor.typeAt(asked.of, outer) != visitor.typeAt(to.of, to.path[0..last])) return false;
        return visitor.meet(.{ .of = asked.of, .path = outer }, .{ .of = to.of, .path = to.path[0..last] }, false, now);
    }

    /// Whether the object with the field that is asked for can be that of a variable, or lie behind it.
    fn liesIn(visitor: *Visitor, asked: steps.Place, id: steps.VariableId, now: ?*const Facts) Error!bool {
        return visitor.meet(.{ .of = asked.of, .path = asked.path[0 .. asked.path.len - 1] }, .{ .of = id, .path = &.{} }, true, now);
    }

    /// Whether two places can mean the same object. With `or_behind`, the first one can also lie behind the second one.
    fn meet(visitor: *Visitor, a: steps.Place, b: steps.Place, or_behind: bool, now: ?*const Facts) Error!bool {
        var left = visitor.names.current(a.of, now);
        while (left.next()) |outer_a| {
            const one = try visitor.names.behind(outer_a, a.of, a.path, false);
            var right = visitor.names.current(b.of, now);
            while (right.next()) |outer_b| {
                const other = try visitor.names.behind(outer_b, b.of, b.path, false);
                if (one.root == other.root) {
                    if (other.ends(one) and (or_behind or other.is_cut or one.is_cut or one.path.len == other.path.len)) return true;
                } else if (visitor.isGiven(one) and visitor.isGiven(other)) {
                    // Nobody says that two arguments are two objects.
                    const kind = visitor.typeAt(a.of, a.path);
                    if (if (or_behind) try visitor.contains(visitor.typeAt(b.of, b.path), kind) else visitor.typeAt(b.of, b.path) == kind) return true;
                }
            }
        }
        return false;
    }

    /// Whether an object has come with a parameter, and the caller can have given it twice. The object of an `init` is new.
    fn isGiven(visitor: *const Visitor, object: Object) bool {
        return object.root < visitor.in.parameter_count and visitor.in.variables[object.root].is_name and !(object.root == 0 and visitor.in.makes != null);
    }

    /// Whether an object of the type `outer` is one of the type `inner`, or can have one behind it.
    fn contains(visitor: *Visitor, outer: Type, inner: Type) Error!bool {
        const seen = try visitor.own.alloc(bool, visitor.program.structs.len);
        @memset(seen, false);
        var waiting: std.ArrayList(Type) = .empty;
        try waiting.append(visitor.own, outer);
        while (waiting.pop()) |one| {
            if (one == inner) return true;
            const id = one.declaration() orelse continue;
            if (seen[id]) continue;
            seen[id] = true;
            // A `Shape` can be anything.
            if (visitor.program.structs[id].?.is_trait) return true;
            for (visitor.program.structs[id].?.fields) |field| try waiting.append(visitor.own, field.type.bare());
        }
        return false;
    }

    // ---- Messages ----

    fn report(visitor: *Visitor, one: steps.Step, from: steps.Place, place: walk.Place) Error!void {
        if ((try visitor.said.getOrPut(visitor.own, one.at.start)).found_existing) return;
        const text = if (one.kind != .value and from.of < visitor.in.written) try visitor.describe(from) else visitor.source.slice(one.at);
        const why = if (try visitor.nearest(place, from)) |at| why: {
            const whole = visitor.source.slice(at);
            const line = whole[0 .. std.mem.indexOfScalar(u8, whole, '\n') orelse whole.len];
            const what: []const u8 = if (from.path.len > 0) "could change it" else "gave it another value";
            break :why try std.fmt.allocPrint(visitor.arena, "`{s}` in line {d} {s} after the check; ", .{ std.mem.trimEnd(u8, line, ";"), visitor.source.place(at.start).line, what });
        } else "";
        const help = try std.fmt.allocPrint(visitor.arena, "{s}check it again, or put its value into a variable first", .{why});
        try visitor.faults.add(.can_be_missing, one.at, "`{s}` may be `undefined` here", .{text}, help);
    }

    /// A place as somebody would write it: `s.user`.
    fn describe(visitor: *Visitor, place: steps.Place) Error![]const u8 {
        const name = visitor.in.variables[place.of].name;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(visitor.arena, name[0 .. std.mem.indexOfScalar(u8, name, '#') orelse name.len]);
        for (place.path, 0..) |position, length| {
            const id = visitor.typeAt(place.of, place.path[0..length]).declaration().?;
            try out.print(visitor.arena, ".{s}", .{visitor.program.structs[id].?.fields[position].name});
        }
        return out.items;
    }

    /// The place in the source of the step that has made the check worthless. It goes back from block to block, which only happens for a message.
    fn nearest(visitor: *Visitor, place: walk.Place, asked: steps.Place) Error!?files.Range {
        const blocks = visitor.in.blocks;
        if (try visitor.lastOne(blocks[place.block].steps[0..place.step], asked)) |at| return at;
        const seen = try visitor.own.alloc(bool, blocks.len);
        @memset(seen, false);
        var waiting: std.ArrayList(steps.BlockId) = .empty;
        try waiting.append(visitor.own, place.block);
        var position: usize = 0;
        while (position < waiting.items.len) : (position += 1) {
            for (blocks, 0..) |block, from| {
                if (seen[from]) continue;
                var n: usize = 0;
                while (walk.next(block.end, n)) |to| : (n += 1) if (to == waiting.items[position]) {
                    seen[from] = true;
                    if (try visitor.lastOne(block.steps, asked)) |at| return at;
                    try waiting.append(visitor.own, @intCast(from));
                    break;
                };
            }
        }
        return null;
    }

    fn lastOne(visitor: *Visitor, all: []const steps.Step, asked: steps.Place) Error!?files.Range {
        var left = all.len;
        while (left > 0) {
            left -= 1;
            if (try visitor.effect(all[left], asked, null) == .can_miss) return all[left].at;
        }
        return null;
    }
};

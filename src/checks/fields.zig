//! Whether each `init` gives all fields a value, and uses none of them before that (S4, S6, S6a, S6b, S6c).
//!
//! This is the first check that works on the steps and not on the tree, because it is a question about ways: a field that is set in one
//! branch of an `if` is not set behind it. In the middle form, every way through a function is a way from block to block.
//! `middle/walk.zig` goes along all of them, and this file says what each step means for the fields.
//!
//! `builder.zig` has given every field that can start by itself its first value, so only the others are empty at the beginning.
//!
//! The same facts answer another question, which the builder had to leave open: whether an assignment in an `init` gives a field its first object,
//! or a second one, for which the first one has to end. In the same way, they tell which fields have to end where an `init` fails.
//!
//! If nobody can say whether there is something to end, an object is refused (S6b, S6c). A text is a value, and the person who writes the program does not
//! have to think about its end. So a field in which only texts have to end begins with empty ones in this case.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const structs = @import("../types/structs.zig");
const steps = @import("../middle/steps.zig");
const walk = @import("../middle/walk.zig");

const Facts = walk.Facts;
const Error = error{OutOfMemory};

/// The two facts about each field: whether it can be empty at some place, and whether it can be full.
fn empty(field: usize) usize {
    return 2 * field;
}

fn full(field: usize) usize {
    return 2 * field + 1;
}

/// Checks every `init` of the program, also one that nobody calls. It reports E0703 and E0704, and returns the program with a `move` in place of
/// each `replace` that has nothing to end, and without the ends of fields that are still empty.
pub fn check(arena: std.mem.Allocator, program: steps.Program, types: []const ?structs.Struct, faults: *messages.List) Error!steps.Program {
    const functions = try arena.dupe(steps.Function, program.functions);
    defer faults.in_copy = false;
    for (functions) |*function| {
        faults.in_copy = function.is_copy;
        const makes = function.makes orelse continue;
        const fields = types[makes].?.fields;
        var start: Facts = try .initEmpty(arena, 2 * fields.len);
        for (0..fields.len) |field| start.set(empty(field));
        var visitor: Visitor = .{ .arena = arena, .fields = fields, .types = types, .program = program, .faults = faults, .at_end = try .initEmpty(arena, 2 * fields.len) };
        try walk.follow(arena, function.blocks, start, &visitor);
        try visitor.notSet();
        try visitor.notClear();
        if (visitor.has_nothing.count() > 0) function.blocks = try withoutEnds(arena, function.blocks, &visitor);
        if (visitor.blank.count() > 0) try addBlanks(arena, function, fields, visitor.blank.keys());
    }
    var complete = program;
    complete.functions = functions;
    return complete;
}

/// Lets some of the fields begin with an empty text before anything else happens. The first object for a field is made in its place, which is no longer
/// free then. So it is made in a variable, and goes from there into the field like every later one.
fn addBlanks(arena: std.mem.Allocator, function: *steps.Function, fields: []const structs.Field, blank: []const usize) Error!void {
    var variables: std.ArrayList(steps.Variable) = .empty;
    try variables.appendSlice(arena, function.variables);
    const blocks = try arena.dupe(steps.Block, function.blocks);
    for (blocks, 0..) |*block, id| {
        var all: std.ArrayList(steps.Step) = try .initCapacity(arena, block.steps.len + blank.len);
        const start: files.Range = if (block.steps.len > 0) block.steps[0].at else .{ .start = 0, .end = 0 };
        if (id == 0) for (blank) |field| {
            try all.append(arena, .{ .at = start, .kind = .{ .blank = .{ .of = 0, .path = try arena.dupe(u32, &.{@intCast(field)}) } } });
        };
        for (block.steps) |one| {
            const place = switch (one.kind) {
                .room => |room| room.in,
                .full => |full_place| full_place,
                else => null,
            };
            const number = if (place) |found| if (found.of == 0 and found.path.len == 1) std.mem.indexOfScalar(usize, blank, found.path[0]) else null else null;
            if (number == null) {
                try all.append(arena, one);
                continue;
            }
            const made: steps.VariableId = @intCast(function.variables.len + number.?);
            // They all get one, so that the number of the variable follows from the field.
            while (variables.items.len <= made) {
                const field = blank[variables.items.len - function.variables.len];
                const name = try std.fmt.allocPrint(arena, "{s}#f{d}", .{ fields[field].name.text, field });
                try variables.append(arena, .{ .name = name, .type = fields[field].type });
            }
            const whole: steps.Place = .{ .of = made, .path = &.{} };
            if (one.kind == .room) {
                try all.append(arena, .{ .at = one.at, .kind = .{ .room = .{ .to = one.kind.room.to, .in = whole } } });
            } else {
                try all.append(arena, .{ .at = one.at, .kind = .{ .full = whole } });
                try all.append(arena, .{ .at = one.at, .kind = .{ .replace = .{ .to = place.?, .from = made } } });
            }
        }
        block.steps = all.items;
    }
    function.blocks = blocks;
    function.variables = variables.items;
}

/// The same blocks without the ends that would find nothing. In a field that begins with an empty text, there always is something.
fn withoutEnds(arena: std.mem.Allocator, old: []const steps.Block, visitor: *const Visitor) Error![]const steps.Block {
    const blocks = try arena.dupe(steps.Block, old);
    for (blocks, 0..) |*block, id| {
        var all: std.ArrayList(steps.Step) = try .initCapacity(arena, block.steps.len);
        for (block.steps, 0..) |one, position| {
            const field = visitor.has_nothing.get(.{ @intCast(id), position });
            if (field == null or visitor.blank.contains(field.?)) {
                all.appendAssumeCapacity(one);
            } else if (one.kind == .replace) {
                all.appendAssumeCapacity(.{ .at = one.at, .kind = .{ .move = one.kind.replace } });
            } else if (one.kind == .set) {
                all.appendAssumeCapacity(.{ .at = one.at, .kind = .{ .set = .{ .to = one.kind.set.to, .value = one.kind.set.value } } });
            }
        }
        block.steps = all.items;
    }
    return blocks;
}

/// Steps, by their block and their position in it, with the field that each is about.
const Places = std.AutoHashMapUnmanaged(struct { steps.BlockId, usize }, usize);

const Visitor = struct {
    arena: std.mem.Allocator,
    fields: []const structs.Field,
    types: []const ?structs.Struct,
    program: steps.Program,
    faults: *messages.List,
    /// What can be true at a `return`, for all of them together.
    at_end: Facts,
    /// The steps that would end what is in a field, where there is nothing.
    has_nothing: Places = .empty,
    /// The fields that have to begin with an empty text.
    blank: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
    /// For each field that has an object on some paths only where the `init` fails, the first such place. One message is enough for all of them.
    unclear: std.AutoArrayHashMapUnmanaged(usize, files.Range) = .empty,

    pub fn end(visitor: *Visitor, one: steps.End, now: *const Facts, _: walk.Place) Error!void {
        if (one == .@"return") visitor.at_end.setUnion(now.*);
    }

    /// Reports the fields that can be empty when the `init` is over.
    fn notSet(visitor: *Visitor) Error!void {
        for (visitor.fields, 0..) |field, position| if (visitor.at_end.isSet(empty(position))) {
            const ways: []const u8 = if (visitor.at_end.isSet(full(position))) " on every path" else "";
            const name = field.name.text;
            try visitor.faults.add(.field_not_set, field.name.at, "`init` does not set `{s}`{s}", .{ name, ways }, try visitor.print("set `self.{s}` in it, or give `{s}` a default", .{ name, name }));
        };
    }

    /// Reports the fields of which nobody could say whether they have to end when the `init` fails (S6c).
    fn notClear(visitor: *Visitor) Error!void {
        for (visitor.unclear.keys(), visitor.unclear.values()) |field, at| {
            const name = visitor.fields[field].name.text;
            const help = try visitor.print("set `self.{s}` on every path in front of this line, or behind it", .{name});
            try visitor.faults.add(.field_too_early, at, "if the `init` fails here, `{s}` has an object on some paths only", .{name}, help);
        }
    }

    fn fill(now: *Facts, field: usize) void {
        now.unset(empty(field));
        now.set(full(field));
    }

    /// What a step does with the fields. The first variable is `self`.
    pub fn step(visitor: *Visitor, one: steps.Step, now: *Facts, place: walk.Place) Error!void {
        const is_last = place.is_last;
        switch (one.kind) {
            .read => |read| try visitor.use(is_last, one.at, read.from, now),
            .name => |name| try visitor.use(is_last, one.at, name.from, now),
            .has => |has| try visitor.use(is_last, one.at, has.from, now),
            .value => |value| try visitor.use(is_last, one.at, value.from, now),
            .set => |set| {
                try visitor.operand(is_last, one.at, set.value, now);
                if (set.to.of != 0) return;
                if (is_last and set.ends_old and set.to.path.len == 1) try visitor.giveAgain(one.at, set.to.path[0], now, place);
                if (set.to.path.len == 1) fill(now, set.to.path[0]) else try visitor.use(is_last, one.at, set.to, now);
            },
            .room => |room| if (room.in.path.len > 1) try visitor.use(is_last, one.at, room.in, now),
            .move => |move| try visitor.give(is_last, one.at, move.to, now),
            .replace => |replace| {
                if (is_last and replace.to.of == 0 and replace.to.path.len == 1) try visitor.giveAgain(one.at, replace.to.path[0], now, place);
                try visitor.give(is_last, one.at, replace.to, now);
            },
            .end_in => |place_in| if (is_last) {
                const field = place_in.path[0];
                if (!now.isSet(full(field))) return visitor.has_nothing.put(visitor.arena, .{ place.block, place.step }, field);
                if (!now.isSet(empty(field))) return;
                if (!visitor.hasObject(field)) return visitor.blank.put(visitor.arena, field, {});
                const found = try visitor.unclear.getOrPut(visitor.arena, field);
                if (!found.found_existing or one.at.start < found.value_ptr.start) found.value_ptr.* = one.at;
            },
            .full => |made| if (made.of == 0 and made.path.len == 1) {
                fill(now, made.path[0]);
            },
            .copy => |copy| for ([_]steps.VariableId{ copy.to, copy.from }) |id| {
                try visitor.use(is_last, one.at, .{ .of = id, .path = &.{} }, now);
            },
            .address => |address| try visitor.use(is_last, one.at, .{ .of = address.of, .path = &.{} }, now),
            .call => |call| for (call.arguments) |argument| try visitor.operand(is_last, one.at, argument, now),
            // These work with plain values and with whole variables, and `self` is neither.
            .assign, .between, .combined, .count, .before, .fit, .cast, .at_address, .new, .end, .free, .drop, .pack, .which, .unpack, .length, .byte, .text_at, .template, .list, .fill, .end_first, .print, .blank, .note, .end_trace, .trace => {},
        }
    }

    /// Finds out whether a field that gets a value has one already, which has to end.
    fn giveAgain(visitor: *Visitor, at: files.Range, field: usize, now: *const Facts, place: walk.Place) Error!void {
        if (!now.isSet(empty(field))) return;
        if (!(visitor.needsEnd(field) and now.isSet(full(field)))) return visitor.has_nothing.put(visitor.arena, .{ place.block, place.step }, field);
        if (!visitor.hasObject(field)) return visitor.blank.put(visitor.arena, field, {});
        try visitor.faults.add(.field_too_early, at, "`{s}` has an object already, but not on every path that leads here", .{visitor.fields[field].name.text}, "write an `else`, so that each path sets it once");
    }

    /// An object goes to a place, which can be a field of `self` or lie behind one.
    fn give(visitor: *Visitor, is_last: bool, at: files.Range, to: steps.Place, now: *Facts) Error!void {
        if (to.of != 0) return;
        if (to.path.len == 1) fill(now, to.path[0]) else try visitor.use(is_last, at, to, now);
    }

    fn needsEnd(visitor: *const Visitor, field: usize) bool {
        const kind = visitor.fields[field].type;
        if (kind.hasStar() or visitor.program.hasText(kind)) return true;
        return if (kind.bare().declaration()) |id| visitor.program.structs[id].?.needs_end else false;
    }

    /// Whether an object in the field needs an end, and not only a text.
    fn hasObject(visitor: *const Visitor, field: usize) bool {
        const kind = visitor.fields[field].type;
        return kind.hasStar() or if (kind.bare().declaration()) |id| visitor.types[id].?.needs_end else false;
    }

    fn operand(visitor: *Visitor, is_last: bool, at: files.Range, one: steps.Operand, now: *const Facts) Error!void {
        if (one == .copy) try visitor.use(is_last, at, .{ .of = one.copy, .path = &.{} }, now);
    }

    /// Reports a field that is used although it can be empty. Whoever uses all of `self` can use every field.
    fn use(visitor: *Visitor, is_last: bool, at: files.Range, place: steps.Place, now: *const Facts) Error!void {
        if (!is_last or place.of != 0) return;
        if (place.path.len > 0) {
            const position = place.path[0];
            const name = visitor.fields[position].name.text;
            if (!now.isSet(empty(position))) return;
            const what: []const u8 = if (now.isSet(full(position))) "does not have a value on every path" else "has no value yet";
            return visitor.faults.add(.field_too_early, at, "`{s}` {s}", .{ name, what }, try visitor.print("set `self.{s}` before this line", .{name}));
        }
        for (visitor.fields, 0..) |field, position| if (now.isSet(empty(position))) {
            const help = try visitor.print("set `self.{s}` before this line; until then, `self` can only be used for its fields", .{field.name.text});
            return visitor.faults.add(.field_too_early, at, "`{s}` has no value yet, and this uses all of `self`", .{field.name.text}, help);
        };
    }

    fn print(visitor: *Visitor, comptime text: []const u8, values: anytype) Error![]const u8 {
        return std.fmt.allocPrint(visitor.arena, text, values);
    }
};

//! Whether every name still has its object when it is used, and whether nothing changes a `const` in a roundabout way (4.4, V11a).
//!
//! `ends.zig` looks at the variables that are responsible for an object. This file looks at all others that only use one: `let v = u;`, a part such as
//! `let log = team.log;`, a parameter, and what a function gave back that belongs to one of its arguments. `summaries/places.zig` knows for which
//! objects each name can stand at some place, and the summaries know what a function does with them.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const steps = @import("../middle/steps.zig");
const walk = @import("../middle/walk.zig");
const places = @import("../summaries/places.zig");
const functions = @import("../summaries/functions.zig");

const Facts = walk.Facts;
const Object = places.Object;
const Error = error{OutOfMemory};

/// Checks every function, also one that nobody calls.
pub fn check(arena: std.mem.Allocator, source: files.Sources, program: steps.Program, summaries: []const functions.Summary, faults: *messages.List) Error!void {
    var memory: std.heap.ArenaAllocator = .init(arena);
    defer memory.deinit();
    defer faults.in_copy = false;
    for (program.functions) |*function| {
        faults.in_copy = function.is_copy;
        _ = memory.reset(.retain_capacity);
        var names: places.Names = try .find(memory.allocator(), program, function, summaries);
        var visitor: Visitor = .{ .arena = arena, .source = source, .program = program, .in = function, .names = &names, .faults = faults };
        try walk.follow(memory.allocator(), function.blocks, try names.start(), &visitor);
    }
}

const Visitor = struct {
    /// Where the messages live.
    arena: std.mem.Allocator,
    source: files.Sources,
    program: steps.Program,
    in: *const steps.Function,
    names: *places.Names,
    faults: *messages.List,
    /// The messages about this function so far, by their place and number. A `defer` has steps on every way out.
    said: std.AutoHashMapUnmanaged(struct { u32, messages.Number, steps.VariableId }, void) = .empty,

    pub fn step(visitor: *Visitor, one: steps.Step, now: *Facts, place: walk.Place) Error!void {
        if (place.is_last) {
            try visitor.uses(one, now, place);
            try visitor.changes(one, now);
            if (one.kind == .call) try visitor.twice(one, now);
        }
        try visitor.names.apply(one, now);
        if (place.is_last) try visitor.gives(one, now);
    }

    /// A `defer` can end what the function gives back, when the result is known already.
    pub fn end(visitor: *Visitor, one: steps.End, now: *const Facts, place: walk.Place) Error!void {
        const result = visitor.in.result orelse return;
        if (one != .@"return") return;
        const found = visitor.names.ended(result, now) orelse return;
        // There is a message about an object of the function itself.
        if (!visitor.isArgument(found.object)) return;
        const last = try visitor.nearest(place, .{ .names = result }) orelse return;
        try visitor.isGone(place, last.at, result, found.object, found.exists_too);
    }

    // ---- What a step uses ----

    fn uses(visitor: *Visitor, one: steps.Step, now: *const Facts, place: walk.Place) Error!void {
        switch (one.kind) {
            .read => |read| try visitor.use(place, one.at, read.from.of, now),
            .name => |name| try visitor.use(place, one.at, name.from.of, now),
            .has => |has| try visitor.use(place, one.at, has.from.of, now),
            .value => |value| try visitor.use(place, one.at, value.from.of, now),
            .set => |set| try visitor.use(place, one.at, set.to.of, now),
            .room => |room| try visitor.use(place, one.at, room.in.of, now),
            .move => |move| try visitor.use(place, one.at, move.to.of, now),
            inline .list, .fill => |new| try visitor.use(place, one.at, new.to, now),
            .replace => |replace| try visitor.use(place, one.at, replace.to.of, now),
            .copy => |copy| for ([_]steps.VariableId{ copy.to, copy.from }) |id| try visitor.use(place, one.at, id, now),
            .address => |address| try visitor.use(place, one.at, address.of, now),
            .call => |call| for (call.arguments) |argument| if (places.argument(argument)) |id| try visitor.use(place, one.at, id, now),
            // Only plain values are used here, or a variable that has its object itself.
            .assign, .between, .combined, .count, .before, .fit, .cast, .at_address, .full, .new, .end, .end_first, .end_in, .free, .drop, .pack, .which, .unpack, .length, .byte, .text_at, .template, .print, .blank, .note, .end_trace, .trace => {},
        }
    }

    fn use(visitor: *Visitor, place: walk.Place, at: files.Range, id: steps.VariableId, now: *const Facts) Error!void {
        const found = visitor.names.ended(id, now) orelse return;
        try visitor.isGone(place, at, id, found.object, found.exists_too);
    }

    /// M13a: a function that ends a part of one argument must not get that part, or something in it, as another one.
    fn twice(visitor: *Visitor, one: steps.Step, now: *const Facts) Error!void {
        const call = one.kind.call;
        for (call.arguments, 0..) |argument, position| if (argument == .move) {
            try visitor.overlaps(one, .{ .root = argument.move }, position, now);
        };
        for (visitor.names.summaries[call.function].ends.items) |part| {
            const id = places.argument(call.arguments[part.parameter]) orelse continue;
            var all = visitor.names.current(id, now);
            while (all.next()) |object| try visitor.overlaps(one, try visitor.names.behind(object, id, part.path, part.is_cut), part.parameter, now);
        }
    }

    /// Looks for another argument that lies in an object which the call ends. `position` is the argument to which the object belongs.
    fn overlaps(visitor: *Visitor, one: steps.Step, object: Object, position: usize, now: *const Facts) Error!void {
        const call = one.kind.call;
        for (call.arguments, 0..) |argument, other| {
            if (other == position or argument != .copy) continue;
            // `f(u, u)` has a message from `ends.zig` if the first one hands the object on.
            if (argument.copy == object.root and !visitor.in.variables[object.root].is_name and other > position) continue;
            var all = visitor.names.current(argument.copy, now);
            while (all.next()) |used| {
                if (!object.ends(used)) continue;
                const name = visitor.functionName(call.function);
                const what = try visitor.describe(used);
                return visitor.report(.still_in_use, one.at, argument.copy, "`{s}` ends {s}, which it also gets as another argument", .{ name, what }, "give it a copy, or do the two things one after the other");
            }
        }
    }

    // ---- Constants ----

    /// Looks for a step that changes something in a `const` (V11a). What the program changes under the name of the constant itself has a message
    /// from the types, and what is left there is how the object was made.
    fn changes(visitor: *Visitor, one: steps.Step, now: *const Facts) Error!void {
        switch (one.kind) {
            .set => |set| try visitor.change(one.at, set.to.of, now),
            .move => |move| if (move.to.path.len > 0) try visitor.change(one.at, move.to.of, now),
            .replace => |replace| if (replace.to.path.len > 0) try visitor.change(one.at, replace.to.of, now),
            .call => |call| {
                const makes = visitor.program.functions[call.function].makes != null;
                const all_changes = visitor.names.summaries[call.function].changes;
                for (call.arguments[0..all_changes.len], all_changes, 0..) |argument, is_changed, position| {
                    if (!is_changed or argument != .copy or makes and position == 0) continue;
                    var all = visitor.names.current(argument.copy, now);
                    while (all.next()) |object| {
                        const constant = object.constant orelse continue;
                        const name = visitor.shownName(constant);
                        const what: []const u8 = if (object.path.len > 0 and object.root == constant) "a part of the constant " else if (position == 0 and visitor.isMethod(call.function)) "the constant " else "its argument, the constant ";
                        try visitor.report(.cannot_change, one.at, argument.copy, "`{s}` changes {s}`{s}`", .{ visitor.functionName(call.function), what, name }, try visitor.print("use `let` for `{s}` if its object changes", .{name}));
                        break;
                    }
                }
            },
            else => {},
        }
    }

    fn change(visitor: *Visitor, at: files.Range, id: steps.VariableId, now: *const Facts) Error!void {
        if (!visitor.in.variables[id].is_name or visitor.names.is_room[id]) return;
        var all = visitor.names.current(id, now);
        while (all.next()) |object| {
            const constant = object.constant orelse continue;
            const name = visitor.shownName(constant);
            const what: []const u8 = if (object.path.len > 0 and object.root == constant) "a part of the constant" else "the constant";
            const own: []const u8 = if (id < visitor.in.written) try visitor.print("`{s}`", .{visitor.shownName(id)}) else "this";
            return visitor.report(.cannot_change, at, id, "{s} is {s} `{s}`", .{ own, what, name }, try visitor.print("a `const` protects its object under every name; use `let` for `{s}` if it changes", .{name}));
        }
    }

    // ---- Results ----

    /// Looks at a step that sets the result of a function that gives a part of an argument. An object of the function itself ends with it.
    fn gives(visitor: *Visitor, one: steps.Step, now: *const Facts) Error!void {
        const result = visitor.in.result orelse return;
        const to = switch (one.kind) {
            .name => |name| name.to,
            .call => |call| call.to orelse return,
            else => return,
        };
        if (to != result or !visitor.in.variables[result].is_name) return;
        var all = visitor.names.current(result, now);
        while (all.next()) |object| {
            if (visitor.isArgument(object)) continue;
            const what = try visitor.describe(object);
            const help = if (object.path.len == 0 and object.root < visitor.in.written and !visitor.in.variables[object.root].type.hasStar())
                try visitor.print("write `return {s};`, or `.copy()` behind the name", .{visitor.shownName(object.root)})
            else
                "write `.copy()` behind it";
            return visitor.report(.ends_too_early, one.at, to, "this is {s}, which ends with the function", .{what}, help);
        }
    }

    /// Whether an object belongs to the caller, who only lets this function use it.
    fn isArgument(visitor: *const Visitor, object: Object) bool {
        return object.root < visitor.in.parameter_count and visitor.in.variables[object.root].is_name;
    }

    // ---- Messages ----

    /// Reports the use of an object that has ended, with the object and what ended it (M14).
    fn isGone(visitor: *Visitor, place: walk.Place, at: files.Range, id: steps.VariableId, object: Object, exists_too: bool) Error!void {
        const what = try visitor.describe(object);
        const name = if (id < visitor.in.written) try visitor.print("`{s}`", .{visitor.shownName(id)}) else "this";
        const last = try visitor.nearest(place, .{ .ends = object });
        const way: []const u8 = if (visitor.names.isElement(object)) ", and all elements of an array count as one here" else if (exists_too) ", but not on every path that leads here" else "";
        const ending = last orelse return visitor.report(.no_longer_exists, at, id, "{s} no longer exists here", .{name}, "");
        const line = visitor.source.place(ending.at.start).line;
        if (visitor.isEndOfBlock(ending)) {
            if (object.root >= visitor.in.written) {
                const help = try visitor.print("it was {s}, made in line {d}{s}; put that object into a variable first", .{ what, line, way });
                return visitor.report(.ends_too_early, at, id, "the object of {s} has ended with its statement", .{name}, help);
            }
            const help = try visitor.print("it was {s}{s}; put `{s}` in front of the block, or make it with `new`", .{ what, way, visitor.shownName(object.root) });
            return visitor.report(.ends_too_early, at, id, "the object of {s} has ended with its block", .{name}, help);
        }
        const text = std.mem.trimEnd(u8, visitor.firstLine(ending.at), ";");
        const did: []const u8 = switch (ending.kind) {
            .end => "deleted it",
            .replace => "put another one there",
            .call => |call| for (call.arguments) |argument| {
                if (argument == .move and argument.move == object.root) break "handed it on";
            } else "ended it",
            else => "handed it on",
        };
        const help = if (std.mem.eql(u8, text, visitor.shownName(object.root)))
            try visitor.print("it was {s}, which was handed on in line {d}{s}", .{ what, line, way })
        else
            try visitor.print("it was {s}, and `{s}` in line {d} {s}{s}", .{ what, text, line, did, way });
        if (exists_too) return visitor.report(.ended_on_one_path, at, id, "{s} may no longer exist here", .{name}, help);
        try visitor.report(.no_longer_exists, at, id, "{s} no longer exists here", .{name}, help);
    }

    /// Whether a step is the end of a block or a statement, and not something that the program does.
    fn isEndOfBlock(visitor: *const Visitor, one: steps.Step) bool {
        return switch (one.kind) {
            .end => |id| !visitor.in.variables[id].type.hasStar(),
            .drop => true,
            else => false,
        };
    }

    /// An object as somebody would write it: `team.lead`.
    fn describe(visitor: *Visitor, object: Object) Error![]const u8 {
        if (object.root >= visitor.in.written) return if (object.path.len == 0) "an object without a name" else "a part of an object without a name";
        var out: std.ArrayList(u8) = .empty;
        try out.print(visitor.arena, "{s}`{s}", .{ if (object.is_cut) "a part of " else "", visitor.shownName(object.root) });
        var kind = visitor.in.variables[object.root].type;
        for (object.path) |position| {
            const structure = visitor.program.structs[kind.bare().declaration().?].?;
            const field = structure.fields[position];
            // All elements are one for the check (V7q).
            if (structure.length != null) try out.appendSlice(visitor.arena, "[..]") else try out.print(visitor.arena, ".{s}", .{field.name});
            kind = field.type;
        }
        try out.append(visitor.arena, '`');
        return out.items;
    }

    const Wanted = union(enum) {
        /// Ends this object, or one around it.
        ends: Object,
        /// Gives this name an object.
        names: steps.VariableId,
    };

    /// The nearest step in front of a place that does something. It goes back from block to block, and is only needed for a message.
    fn nearest(visitor: *Visitor, place: walk.Place, wanted: Wanted) Error!?steps.Step {
        const blocks = visitor.in.blocks;
        if (try visitor.lastOne(blocks[place.block].steps[0..place.step], wanted)) |found| return found;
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
                    if (try visitor.lastOne(block.steps, wanted)) |found| return found;
                    try waiting.append(visitor.arena, @intCast(from));
                    break;
                };
            }
        }
        return null;
    }

    fn lastOne(visitor: *Visitor, all: []const steps.Step, wanted: Wanted) Error!?steps.Step {
        var left = all.len;
        while (left > 0) {
            left -= 1;
            const one = all[left];
            switch (wanted) {
                .ends => |object| for (try visitor.names.endings(one, null)) |ending| if (ending.object.ends(object)) return one,
                .names => |id| switch (one.kind) {
                    .name => |name| if (name.to == id) return one,
                    .assign => |assign| if (assign.to == id) return one,
                    .call => |call| if (call.to == id) return one,
                    else => {},
                },
            }
        }
        return null;
    }

    fn isMethod(visitor: *const Visitor, id: steps.FunctionId) bool {
        const function = visitor.program.functions[id];
        return function.parameter_count > 0 and std.mem.eql(u8, function.variables[0].name, "self");
    }

    /// The name of a function without that of its struct, as it stands in the call.
    fn functionName(visitor: *const Visitor, id: steps.FunctionId) []const u8 {
        const name = visitor.program.functions[id].name;
        if (visitor.program.functions[id].makes != null) return name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
        return name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| dot + 1 else 0..];
    }

    fn shownName(visitor: *const Visitor, id: steps.VariableId) []const u8 {
        const name = visitor.in.variables[id].name;
        return name[0 .. std.mem.indexOfScalar(u8, name, '#') orelse name.len];
    }

    fn firstLine(visitor: *const Visitor, at: files.Range) []const u8 {
        const text = visitor.source.slice(at);
        return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    }

    fn report(visitor: *Visitor, number: messages.Number, at: files.Range, id: steps.VariableId, comptime what: []const u8, values: anytype, help: []const u8) Error!void {
        const found = try visitor.said.getOrPut(visitor.arena, .{ at.start, number, id });
        if (!found.found_existing) try visitor.faults.add(number, at, what, values, help);
    }

    fn print(visitor: *Visitor, comptime text: []const u8, values: anytype) Error![]const u8 {
        return std.fmt.allocPrint(visitor.arena, text, values);
    }
};

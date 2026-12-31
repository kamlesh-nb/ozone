//! For which objects each name in a function can stand, and which of them have ended.
//!
//! In the steps, `let s = line.start;` is `s = name line.start`, and from there on `s` is an address. Two stages have to know what is behind it. The
//! summaries ask which argument a function changes when it changes `s`, and `checks/names.zig` asks whether the object still exists. This file
//! has what is the same for both: the objects, and what each step does with them. `middle/walk.zig` goes along the ways.
//!
//! An object is known by the variable that it belongs to and by the fields that lead to it. This is enough, because a field can never point to an
//! object of somebody else (M20): whatever ends takes everything with it that lies behind it, and nothing else.

const std = @import("std");
const steps = @import("../middle/steps.zig");
const walk = @import("../middle/walk.zig");
const Type = @import("../types/table.zig").Type;
const functions = @import("functions.zig");

const Facts = walk.Facts;
const Error = error{OutOfMemory};

/// An object, seen from the function.
pub const Object = struct {
    /// The variable that has it, or the parameter with which it has come.
    root: steps.VariableId,
    path: []const u32 = &.{},
    /// Whether the real path is longer, or can be. A struct can lead back to itself by way of a `*Node`, and the paths have to come to an end.
    is_cut: bool = false,
    /// The `const` through which the name came to the object. Nothing may be changed on this way (V11a).
    constant: ?steps.VariableId = null,

    fn same(a: Object, b: Object) bool {
        return a.root == b.root and a.is_cut == b.is_cut and a.constant == b.constant and std.mem.eql(u32, a.path, b.path);
    }

    /// Whether `other` ends if this one does: it is the same object, or lies somewhere behind it.
    pub fn ends(object: Object, other: Object) bool {
        if (object.root != other.root) return false;
        if (std.mem.startsWith(u32, other.path, object.path)) return !object.is_cut or other.path.len > object.path.len or other.is_cut;
        return other.is_cut and std.mem.startsWith(u32, object.path, other.path);
    }
};

/// An object that a step ends. `is_certain` is false if the step ends this one or another one, as with a name that can stand for two.
pub const Ending = struct { object: Object, is_certain: bool };

/// The longest path that is kept.
const longest = 8;

/// What is known about one function. There are two facts for each name and each object for which it can stand: that it can be so while the object
/// exists, and that it can be so although the object has ended.
pub const Names = struct {
    arena: std.mem.Allocator,
    program: steps.Program,
    in: *const steps.Function,
    summaries: []const functions.Summary,
    /// For each variable, the objects for which it can stand anywhere in the function. A variable with an object of its own stands for that one.
    objects: []std.ArrayList(Object),
    /// Where the facts about a name begin.
    bases: []usize,
    /// For each variable that has an object, the names that can stand for it or for a part of it.
    named: []std.ArrayList(Named),
    /// The variables that are names for an object that is only going to be made there.
    is_room: []bool,
    /// Used again for each step.
    found: std.ArrayList(Ending) = .empty,
    now_named: std.ArrayList(usize) = .empty,

    const Named = struct { name: steps.VariableId, position: usize };

    pub fn find(arena: std.mem.Allocator, program: steps.Program, in: *const steps.Function, summaries: []const functions.Summary) Error!Names {
        const count = in.variables.len;
        var names: Names = .{
            .arena = arena,
            .program = program,
            .in = in,
            .summaries = summaries,
            .objects = try arena.alloc(std.ArrayList(Object), count),
            .bases = try arena.alloc(usize, count + 1),
            .named = try arena.alloc(std.ArrayList(Named), count),
            .is_room = try arena.alloc(bool, count),
        };
        @memset(names.objects, .empty);
        @memset(names.named, .empty);
        @memset(names.is_room, false);
        for (in.variables, 0..) |variable, id| {
            if (!variable.type.bare().isObject() or variable.is_name and id >= in.parameter_count) continue;
            _ = try names.add(@intCast(id), .{ .root = @intCast(id) });
        }
        try names.follow();
        var total: usize = 0;
        for (in.variables, names.objects, 0..) |variable, all, id| {
            names.bases[id] = total;
            if (!variable.is_name) continue;
            total += 2 * all.items.len;
            for (all.items, 0..) |object, position| try names.named[object.root].append(arena, .{ .name = @intCast(id), .position = position });
        }
        names.bases[count] = total;
        return names;
    }

    /// Finds out what each name can stand for, without looking at the order of the steps. A name can lead to another one in a loop, so this goes on
    /// until nothing is new.
    fn follow(names: *Names) Error!void {
        var makers: std.ArrayList(steps.Step) = .empty;
        for (names.in.blocks) |block| for (block.steps) |step| switch (step.kind) {
            .name => try makers.append(names.arena, step),
            .room => |room| {
                names.is_room[room.to] = true;
                try makers.append(names.arena, step);
            },
            .call => |call| if (call.to) |to| if (names.in.variables[to].is_name) try makers.append(names.arena, step),
            else => {},
        };
        var changed = true;
        while (changed) {
            changed = false;
            for (makers.items) |step| switch (step.kind) {
                .name => |name| changed = try names.addAll(name.to, name.from.of, name.from.path, false) or changed,
                .room => |room| changed = try names.addAll(room.to, room.in.of, room.in.path, false) or changed,
                .call => |call| for (names.summaries[call.function].gives.items) |part| {
                    const from = argument(call.arguments[part.parameter]) orelse continue;
                    changed = try names.addAll(call.to.?, from, part.path, part.is_cut) or changed;
                },
                else => unreachable,
            };
        }
    }

    fn addAll(names: *Names, to: steps.VariableId, from: steps.VariableId, path: []const u32, is_cut: bool) Error!bool {
        var is_new = false;
        // A name can become a part of itself, and then the list grows here.
        const count = names.objects[from].items.len;
        for (0..count) |position| {
            if (try names.add(to, try names.behind(names.objects[from].items[position], from, path, is_cut))) is_new = true;
        }
        return is_new;
    }

    fn add(names: *Names, to: steps.VariableId, object: Object) Error!bool {
        if (names.placeIn(to, object) != null) return false;
        try names.objects[to].append(names.arena, names.through(to, object));
        return true;
    }

    /// The object as it is seen through this name. What comes through a `const` stays protected.
    fn through(names: *const Names, to: steps.VariableId, object: Object) Object {
        var seen = object;
        if (seen.constant == null and names.in.variables[to].is_constant) seen.constant = to;
        return seen;
    }

    fn placeIn(names: *const Names, to: steps.VariableId, object: Object) ?usize {
        const wanted = names.through(to, object);
        for (names.objects[to].items, 0..) |other, position| if (other.same(wanted)) return position;
        return null;
    }

    /// The object that lies some fields behind another one.
    /// `from` is the variable from which the path goes. Its type can be another one than that of the object, if one of them is a trait. The fields of a
    /// `Square` mean nothing for a `Shape`, and then all that is known is that it is some part of the object.
    pub fn behind(names: *const Names, object: Object, from: steps.VariableId, path: []const u32, is_cut: bool) Error!Object {
        if (object.is_cut or path.len == 0 and !is_cut) return object;
        if (path.len > 0 and names.typeBehind(object) != names.in.variables[from].type.bare()) {
            var part = object;
            part.is_cut = true;
            return part;
        }
        const all = try names.arena.alloc(u32, object.path.len + path.len);
        @memcpy(all[0..object.path.len], object.path);
        @memcpy(all[object.path.len..], path);
        var result = object;
        const kept = names.keeps(object.root, all);
        result.path = all[0..kept];
        result.is_cut = is_cut or kept < all.len;
        return result;
    }

    fn typeBehind(names: *const Names, object: Object) Type {
        var kind = names.in.variables[object.root].type.bare();
        for (object.path) |position| kind = names.program.structs[kind.declaration().?].?.fields[position].type.bare();
        return kind;
    }

    /// How much of a path is kept: as far as no struct comes a second time.
    fn keeps(names: *const Names, root: steps.VariableId, path: []const u32) usize {
        var seen: [longest + 1]Type = undefined;
        seen[0] = names.in.variables[root].type.bare();
        for (path, 1..) |position, length| {
            if (length > longest) return longest;
            const next = names.program.structs[seen[length - 1].declaration().?].?.fields[position].type.bare();
            for (seen[0..length]) |other| if (other == next) return length;
            seen[length] = next;
        }
        return path.len;
    }

    // ---- Facts ----

    /// The fact that a name can stand for one of its objects, and that this object exists. The next one says the same for an object that has ended.
    fn there(names: *const Names, name: steps.VariableId, position: usize) usize {
        return names.bases[name] + 2 * position;
    }

    /// The facts at the beginning: each parameter stands for its argument.
    pub fn start(names: *const Names) Error!Facts {
        var facts: Facts = try .initEmpty(names.arena, names.bases[names.in.variables.len]);
        for (names.in.variables[0..names.in.parameter_count], 0..) |variable, id| {
            if (variable.is_name) facts.set(names.there(@intCast(id), 0));
        }
        return facts;
    }

    /// Goes through the objects for which a variable can stand at some place.
    pub const Iterator = struct {
        names: *const Names,
        of: steps.VariableId,
        /// Without facts, everything counts for which it can stand anywhere.
        now: ?*const Facts,
        position: usize = 0,

        pub fn next(all: *Iterator) ?Object {
            const objects = all.names.objects[all.of].items;
            while (all.position < objects.len) {
                all.position += 1;
                const now = all.now orelse return objects[all.position - 1];
                if (!all.names.in.variables[all.of].is_name) return objects[all.position - 1];
                const fact = all.names.there(all.of, all.position - 1);
                if (now.isSet(fact) or now.isSet(fact + 1)) return objects[all.position - 1];
            }
            return null;
        }
    };

    pub fn current(names: *const Names, of: steps.VariableId, now: ?*const Facts) Iterator {
        return .{ .names = names, .of = of, .now = now };
    }

    /// An object for which a name can stand although it has ended, and whether the name can stand for one that exists as well.
    pub fn ended(names: *const Names, name: steps.VariableId, now: *const Facts) ?struct { object: Object, exists_too: bool } {
        if (!names.in.variables[name].is_name) return null;
        var found: ?Object = null;
        var exists_too = false;
        for (names.objects[name].items, 0..) |object, position| {
            const fact = names.there(name, position);
            if (now.isSet(fact)) exists_too = true;
            if (now.isSet(fact + 1) and found == null) found = object;
        }
        return if (found) |object| .{ .object = object, .exists_too = exists_too } else null;
    }

    // ---- What a step does ----

    /// The objects that a step ends. The list is valid until the next call.
    pub fn endings(names: *Names, step: steps.Step, now: ?*const Facts) Error![]const Ending {
        names.found.clearRetainingCapacity();
        switch (step.kind) {
            .end => |id| try names.addEnding(id, &.{}, false, now),
            // A variable for a `*User` has nothing any more when it goes away, or there is a message from `ends.zig`.
            .drop => |id| if (!names.in.variables[id].type.hasStar()) try names.addEnding(id, &.{}, false, now),
            .move => |move| try names.addEnding(move.from, &.{}, false, now),
            .list => |list| for (list.values) |value| if (value == .move and names.in.variables[value.move].type.bare().isObject()) try names.addEnding(value.move, &.{}, false, now),
            .replace => |replace| {
                try names.addEnding(replace.from, &.{}, false, now);
                try names.addEnding(replace.to.of, replace.to.path, false, now);
            },
            .call => |call| {
                for (call.arguments) |one| if (one == .move) try names.addEnding(one.move, &.{}, false, now);
                for (names.summaries[call.function].ends.items) |part| {
                    const id = argument(call.arguments[part.parameter]) orelse continue;
                    try names.addEnding(id, part.path, part.is_cut, now);
                }
            },
            else => {},
        }
        return names.found.items;
    }

    fn addEnding(names: *Names, of: steps.VariableId, path: []const u32, is_cut: bool, now: ?*const Facts) Error!void {
        const first = names.found.items.len;
        var all = names.current(of, now);
        while (all.next()) |object| {
            const one = try names.behind(object, of, path, is_cut);
            try names.found.append(names.arena, .{ .object = one, .is_certain = !one.is_cut and !names.isElement(one) });
        }
        if (names.found.items.len > first + 1) for (names.found.items[first..]) |*one| {
            one.is_certain = false;
        };
    }

    /// Whether an object is an element of an array, or lies in one. All elements are one here, so it can as well be another element that ends (V7q).
    pub fn isElement(names: *const Names, object: Object) bool {
        var kind = names.in.variables[object.root].type;
        for (object.path) |position| {
            const structure = names.program.structs[kind.bare().declaration().?].?;
            if (structure.length != null) return true;
            kind = structure.fields[position].type;
        }
        return false;
    }

    /// Changes the facts as the step does.
    pub fn apply(names: *Names, step: steps.Step, now: *Facts) Error!void {
        for (try names.endings(step, now)) |ending| for (names.named[ending.object.root].items) |one| {
            const fact = names.there(one.name, one.position);
            const object = names.objects[one.name].items[one.position];
            if (!now.isSet(fact) or !ending.object.ends(object)) continue;
            now.set(fact + 1);
            if (ending.is_certain and !object.is_cut) now.unset(fact);
        };
        names.now_named.clearRetainingCapacity();
        const to = switch (step.kind) {
            .name => |name| to: {
                try names.becomes(name.to, name.from.of, name.from.path, false, now);
                break :to name.to;
            },
            .room => |room| to: {
                try names.becomes(room.to, room.in.of, room.in.path, false, now);
                break :to room.to;
            },
            // Nobody knows what lies at an address, so no object of the function is behind this name (M15).
            .at_address => |found| found.to,
            // A name for nothing.
            .assign => |assign| if (names.in.variables[assign.to].is_name) assign.to else return,
            .call => |call| to: {
                const to = call.to orelse return;
                if (!names.in.variables[to].is_name or names.is_room[to]) return;
                for (names.summaries[call.function].gives.items) |part| {
                    const from = argument(call.arguments[part.parameter]) orelse continue;
                    try names.becomes(to, from, part.path, part.is_cut, now);
                }
                break :to to;
            },
            else => return,
        };
        now.setRangeValue(.{ .start = names.bases[to], .end = names.bases[to + 1] }, false);
        for (names.now_named.items) |fact| now.set(fact);
    }

    /// Collects what a name stands for from now on. Whoever used an ended object for it has a message, and another one for each use of the new name
    /// would help nobody, so the object counts as one that exists.
    fn becomes(names: *Names, to: steps.VariableId, from: steps.VariableId, path: []const u32, is_cut: bool, now: *const Facts) Error!void {
        var all = names.current(from, now);
        while (all.next()) |object| {
            const position = names.placeIn(to, try names.behind(object, from, path, is_cut)).?;
            try names.now_named.append(names.arena, names.there(to, position));
        }
    }
};

/// The variable behind an argument, if it is an object.
pub fn argument(one: steps.Operand) ?steps.VariableId {
    return switch (one) {
        .known => null,
        .copy, .move => |id| id,
    };
}

//! Whether a function gives a new object, or a part of one that it got (M12).
//!
//! `let s = line.first();` makes `s` a variable with an object of its own or another name for a part of `line`, and the signature does not say which.
//! The body does. The checker has to know it before it looks at the first body, because functions can call each other in any order, so this file
//! looks only at what stands behind each `return`, and finds as many types as it needs for that by itself.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const systems = @import("../names/systems.zig");
const declarations = @import("../names/declarations.zig");
const scopes = @import("../names/scopes.zig");
const expressions = @import("expressions.zig");
const arrays = @import("arrays.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// What can come back from a function, or be behind a value. Both at once is a mixture, which `checker.zig` reports (M12b, E0515).
pub const Kinds = packed struct {
    makes: bool = false,
    gives_part: bool = false,

    fn with(a: Kinds, b: Kinds) Kinds {
        return .{ .makes = a.makes or b.makes, .gives_part = a.gives_part or b.gives_part };
    }

    pub fn isMixed(kinds: Kinds) bool {
        return kinds.makes and kinds.gives_part;
    }
};

/// Finds the answer again after a round, in which the checker has found out what each call leads to (see `generics.zig`). Says whether something is new. What was
/// known before stays, so that the rounds come to an end, unless `starts_anew` says that a function keeps more than the last round knew. That happens only as
/// often as there are parameters.
pub fn findAgain(checker: *Checker, starts_anew: bool) Error!bool {
    const found = try find(checker);
    var is_new = false;
    for (found, checker.result_list.items) |now, *own| {
        const both = if (starts_anew) now else own.with(now);
        if (both != own.*) is_new = true;
        own.* = both;
    }
    return is_new;
}

/// Finds the answer for every function whose result is an object without a `*`. The others have none.
pub fn find(checker: *Checker) Error![]const Kinds {
    const arena = checker.arena;
    const kinds = try arena.alloc(Kinds, checker.declared.functions.len);
    @memset(kinds, .{});
    var finders: std.ArrayList(Finder) = .empty;
    for (checker.declared.functions, 0..) |function, id| {
        if (!checker.signatures[id].result.isObjectOrMissing()) continue;
        // M12a: there is no body to look into.
        if (function.isWithoutBody()) {
            if (function.c == null) kinds[id] = .{ .makes = true };
            continue;
        }
        var finder: Finder = try .prepare(checker, kinds, @intCast(id));
        try finder.block(function.body);
        try finders.append(arena, finder);
    }
    // Functions can call each other in a circle, so this goes on until nothing new is found. Each round goes the other way round, because a long
    // row of functions can stand in either order.
    var changed = true;
    while (changed) {
        changed = false;
        std.mem.reverse(Finder, finders.items);
        for (finders.items) |*finder| {
            const own = &kinds[finder.function];
            for (finder.returned.items) |value| {
                const now = own.with(try finder.returns(value));
                if (now != own.*) changed = true;
                own.* = now;
            }
        }
    }
    return kinds;
}

/// Reads one function. `changing.zig` uses it as well, to find out which function a call means.
pub const Finder = struct {
    checker: *Checker,
    kinds: []const Kinds,
    function: declarations.FunctionId,
    /// What each variable gets first, by its number. A parameter has nothing here.
    values: []?*const tree.Expression,
    /// For the `e` of a `catch`, the call in front of it.
    caught: []?*const tree.Expression,
    /// The types that have been found already.
    types: []?Type,
    /// What stands behind each `return`.
    returned: std.ArrayList(*const tree.Expression) = .empty,

    pub fn prepare(checker: *Checker, kinds: []const Kinds, function: declarations.FunctionId) Error!Finder {
        const count = checker.meanings.functions[function].len;
        const finder: Finder = .{ .checker = checker, .kinds = kinds, .function = function, .values = try checker.arena.alloc(?*const tree.Expression, count), .caught = try checker.arena.alloc(?*const tree.Expression, count), .types = try checker.arena.alloc(?Type, count) };
        @memset(finder.values, null);
        @memset(finder.caught, null);
        @memset(finder.types, null);
        return finder;
    }

    pub fn block(finder: *Finder, one: tree.Block) Error!void {
        for (one.statements) |inner| try finder.statement(inner);
    }

    fn statement(finder: *Finder, one: *const tree.Statement) Error!void {
        switch (one.kind) {
            .block => |inner| try finder.block(inner),
            .variable => |*declared| {
                finder.values[finder.checker.meanings.variables.get(declared).?] = declared.value;
                try finder.leavesIn(declared.value);
            },
            .assignment => |assignment| {
                try finder.leavesIn(assignment.target);
                try finder.leavesIn(assignment.value);
            },
            .expression, .delete => |value| try finder.leavesIn(value),
            .leave => |leave| try finder.leaveWith(leave),
            .condition => |condition| {
                try finder.leavesIn(condition.value);
                try finder.statement(condition.then);
                if (condition.otherwise) |other| try finder.statement(other);
            },
            .repeat => |*loop| {
                if (loop.name != null) finder.values[finder.checker.meanings.repeated.get(loop).?] = loop.value;
                try finder.leavesIn(loop.value);
                try finder.statement(loop.body);
            },
            .count => |loop| {
                if (loop.start) |start| try finder.statement(start);
                if (loop.condition) |condition| try finder.leavesIn(condition);
                if (loop.step) |after| try finder.statement(after);
                try finder.statement(loop.body);
            },
            .each => |*loop| {
                try finder.leavesIn(loop.from);
                if (loop.until) |until| try finder.leavesIn(until) else finder.types[finder.checker.meanings.counted.get(loop).?] = try finder.elementType(loop.from);
                try finder.statement(loop.body);
            },
            .choice => |choice| {
                try finder.leavesIn(choice.value);
                for (choice.choices) |case| {
                    for (case.values) |value| finder.takenOut(value);
                    if (case.guard) |guard| try finder.leavesIn(guard);
                    try finder.block(case.body);
                }
                if (choice.default) |default| try finder.block(default);
            },
            .only => |only| if (systems.counts(only.target)) try finder.block(only.block),
            .attempt => |attempt| for ([_]tree.Block{ attempt.block, attempt.handler }) |inner| try finder.block(inner),
            else => {},
        }
    }

    fn leaveWith(finder: *Finder, one: tree.Leave) Error!void {
        const value = if (one.kind == .result) one.kind.result orelse return else return;
        try finder.leavesIn(value);
        try finder.returned.append(finder.checker.arena, value);
    }

    /// Looks for a `return` behind a `??` in a value (fault 37).
    fn leavesIn(finder: *Finder, value: *const tree.Expression) Error!void {
        switch (value.kind) {
            .group => |inner| try finder.leavesIn(inner),
            .call => |call| {
                try finder.leavesIn(call.function);
                for (call.arguments) |argument| try finder.leavesIn(argument);
            },
            .make => |made| switch (made.content) {
                .arguments => |arguments| for (arguments) |argument| try finder.leavesIn(argument),
                .fields => |values| for (values) |inner| try finder.leavesIn(inner.value),
            },
            .fields => |made| for (made.values) |inner| try finder.leavesIn(inner.value),
            .choice => |choice| for ([_]*const tree.Expression{ choice.condition, choice.then, choice.otherwise }) |inner| try finder.leavesIn(inner),
            .member => |member| try finder.leavesIn(member.of),
            .element => |element| for ([_]*const tree.Expression{ element.of, element.position }) |inner| try finder.leavesIn(inner),
            .array, .filled => for (arrays.valuesIn(value)) |inner| try finder.leavesIn(inner),
            .cast => |cast| try finder.leavesIn(cast.value),
            .with_types => |typed| try finder.leavesIn(typed.of),
            .before => |before| try finder.leavesIn(before.value),
            .between => |between| for ([_]*const tree.Expression{ between.left, between.right }) |inner| try finder.leavesIn(inner),
            .fallback => |fallback| {
                try finder.leavesIn(fallback.value);
                switch (fallback.otherwise) {
                    .value => |other| try finder.leavesIn(other),
                    .leave => |way| try finder.leaveWith(way),
                }
            },
            .caught => |caught| {
                try finder.leavesIn(caught.value);
                if (expressions.withoutGroups(caught.value).kind == .call) if (finder.checker.meanings.caught.get(value)) |id| {
                    finder.caught[id] = caught.value;
                };
                switch (caught.otherwise) {
                    .value => |other| try finder.leavesIn(other),
                    .leave => |way| try finder.leaveWith(way),
                }
            },
            else => {},
        }
    }

    /// Notes the types of what a `case` takes out of an enum, since these variables have no value of their own.
    fn takenOut(finder: *Finder, value: *const tree.Expression) void {
        if (value.kind != .call or value.kind.call.function.kind != .member) return;
        const member = value.kind.call.function.kind.member;
        const id = finder.declaration(expressions.withoutGroups(member.of)) orelse return;
        const one = finder.checker.enums[id] orelse return;
        const case = one.cases[one.case(member.name.text) orelse return];
        for (value.kind.call.arguments, 0..) |name, position| {
            if (position < case.carries.len) finder.types[finder.variable(name) orelse continue] = case.carries[position].type;
        }
    }

    /// What a `return` gives. An exception is no object. An object from a variable of the function moves to the caller, so it counts as a new one (M12c).
    fn returns(finder: *Finder, value: *const tree.Expression) Error!Kinds {
        const one = expressions.withoutGroups(value);
        if (!try finder.canBeObject(one)) return .{};
        if (one.kind != .name) return try finder.kindsOf(one);
        const id = finder.variable(one) orelse return .{};
        const takes = finder.checker.signatures[finder.function].takes;
        // A parameter that the function keeps belongs to it like a variable of its own (N4a).
        if (id < takes.len and takes[id]) return .{ .makes = true };
        const first = finder.values[id] orelse return .{ .gives_part = true };
        // The object of a `*User` is not made for the caller, whatever stands behind the name.
        const found = try finder.typeBehind(id) orelse return .{};
        // One that starts as `undefined` is a name (O8).
        const is_name = found.hasStar() or expressions.withoutGroups(first).kind == .missing;
        return if (is_name) .{ .gives_part = true } else try finder.kindsOf(first);
    }

    /// What is behind a value. Nothing at all if it cannot be known, because there is a message about it or because the function that it calls
    /// is still open.
    fn kindsOf(finder: *Finder, value: *const tree.Expression) Error!Kinds {
        const one = expressions.withoutGroups(value);
        if (!try finder.canBeObject(one)) return .{};
        return switch (one.kind) {
            .fields, .make, .array, .filled => .{ .makes = true },
            // `p as User` names an object that exists (FF7).
            .cast => .{ .gives_part = true },
            .name, .member, .element => .{ .gives_part = true },
            .choice => |choice| (try finder.kindsOf(choice.then)).with(try finder.kindsOf(choice.otherwise)),
            .fallback => |fallback| (try finder.kindsOf(fallback.value)).with(if (fallback.otherwise == .value) try finder.kindsOf(fallback.otherwise.value) else .{}),
            .before => |before| if (before.sign == .@"try") try finder.kindsOf(before.value) else .{},
            .caught => |caught| (try finder.kindsOf(caught.value)).with(if (caught.otherwise == .value) try finder.kindsOf(caught.otherwise.value) else .{}),
            .call => |call| switch (try finder.called(call.function) orelse return .{}) {
                .function => |id| finder.kinds[id],
                .structure => .{ .makes = true },
            },
            else => .{},
        };
    }

    /// Whether a name or what stands behind a point can be an object, as far as its type is known.
    fn canBeObject(finder: *Finder, one: *const tree.Expression) Error!bool {
        if (one.kind != .name and one.kind != .member and one.kind != .element) return true;
        const found = try finder.typeOfValue(one) orelse return true;
        return found.bare().isObject();
    }

    pub fn variable(finder: *const Finder, name: *const tree.Expression) ?scopes.VariableId {
        const meaning = finder.checker.meanings.names.get(name) orelse return null;
        return if (meaning == .variable) meaning.variable else null;
    }

    /// What a call leads to. The `copy` that every struct has makes an object like an `init`.
    pub const Target = union(enum) { function: declarations.FunctionId, structure: declarations.Id };

    pub fn called(finder: *Finder, function: *const tree.Expression) Error!?Target {
        const target = expressions.withoutGroups(function);
        // Only the checker knows which copy of generic code is meant.
        if (finder.checker.generics.is_used) if (finder.checker.targets.get(target)) |known| return switch (known) {
            .function, .method => |id| .{ .function = id },
            .init => |id| .{ .structure = finder.checker.declared.functions[id].owner.? },
            .copy => .{ .structure = (finder.checker.expressions.get(target.kind.member.of) orelse return null).bare().declaration() orelse return null },
            else => null,
        };
        if (target.kind == .name) {
            const id = finder.declaration(target) orelse return null;
            return switch (finder.checker.declared.all[id].kind) {
                .function => |found| .{ .function = found },
                .structure => .{ .structure = id },
                else => null,
            };
        }
        if (target.kind != .member) return null;
        const of = expressions.withoutGroups(target.kind.member.of);
        const id = finder.declaration(of) orelse id: {
            const found = ((try finder.typeOfValue(of)) orelse return null).bare();
            break :id found.declaration() orelse found.enumeration() orelse return null;
        };
        if (id < finder.checker.enums.len) if (finder.checker.enums[id]) |one| return if (one.methods.get(target.kind.member.name.text)) |found| .{ .function = found } else null;
        const structure = finder.checker.structs[id] orelse return null;
        if (structure.methods.get(target.kind.member.name.text)) |found| return .{ .function = found };
        return if (std.mem.eql(u8, target.kind.member.name.text, "copy")) .{ .structure = id } else null;
    }

    fn declaration(finder: *const Finder, name: *const tree.Expression) ?declarations.Id {
        if (name.kind != .name) return null;
        const meaning = finder.checker.meanings.names.get(name) orelse return null;
        return if (meaning == .declaration) meaning.declaration else null;
    }

    /// The type of a value, as far as it is an object. The checker finds it once more later, with all the messages.
    fn typeOfValue(finder: *Finder, value: *const tree.Expression) Error!?Type {
        const one = expressions.withoutGroups(value);
        if (finder.checker.generics.is_used) if (finder.checker.expressions.get(one)) |known| if (known != .broken) return known;
        switch (one.kind) {
            .name => return try finder.typeBehind(finder.variable(one) orelse return null),
            .fields => return .declared((finder.checker.meanings.names.get(one) orelse return null).declaration),
            .make => return Type.declared((finder.checker.meanings.names.get(one) orelse return null).declaration).withStar(),
            .choice => |choice| return try finder.typeOfValue(choice.then) orelse finder.typeOfValue(choice.otherwise),
            .fallback => |fallback| return try finder.typeOfValue(fallback.value),
            .before => |before| return if (before.sign == .@"try") try finder.typeOfValue(before.value) else null,
            .caught => |caught| return try finder.typeOfValue(caught.value),
            .cast => |cast| return try arrays.guessed(finder.checker, cast.type),
            // Nobody here asks for the length.
            .array, .filled => {
                for (arrays.valuesIn(one)) |inner| if (try finder.typeOfValue(inner)) |element| return try arrays.kind(finder.checker, .{ .element = element, .length = 0 });
                return try arrays.kind(finder.checker, .{ .element = .int, .length = 0 });
            },
            .element => |element| return finder.elementType(element.of),
            .call => |call| return switch (try finder.called(call.function) orelse return null) {
                .function => |id| finder.checker.signatures[id].result,
                .structure => |id| .declared(id),
            },
            .member => |member| {
                if (finder.declaration(expressions.withoutGroups(member.of))) |id| return if (finder.checker.enums[id] != null) .enumerated(id) else null;
                const id = ((try finder.typeOfValue(member.of)) orelse return null).bare().declaration() orelse return null;
                const structure = finder.checker.structs[id] orelse return null;
                return structure.fields[structure.field(member.name.text) orelse return null].type;
            },
            else => return null,
        }
    }

    /// The type of the elements of an array. Null if this is none, or if nobody knows it here.
    fn elementType(finder: *Finder, of: *const tree.Expression) Error!?Type {
        const found = try finder.typeOfValue(of) orelse return null;
        return if (arrays.behind(finder.checker, found)) |shape| shape.element else null;
    }

    fn typeBehind(finder: *Finder, id: scopes.VariableId) Error!?Type {
        const parameters = finder.checker.signatures[finder.function].parameters;
        if (id < parameters.len) return parameters[id];
        if (finder.types[id]) |known| return known;
        if (finder.checker.generics.is_used and finder.function < finder.checker.all_variables.items.len) {
            const known = finder.checker.all_variables.items[finder.function];
            if (id < known.len and known[id] != .broken) return known[id];
        }
        const found = if (finder.checker.meanings.functions[finder.function][id].type) |written|
            try arrays.guessed(finder.checker, written)
        else if (finder.caught[id]) |call| caught: {
            const target = try finder.called(expressions.withoutGroups(call).kind.call.function) orelse return null;
            break :caught if (target == .function) finder.checker.signatures[target.function].exception orelse return null else return null;
        } else try finder.typeOfValue(finder.values[id] orelse return null) orelse return null;
        finder.types[id] = found;
        return found;
    }
};

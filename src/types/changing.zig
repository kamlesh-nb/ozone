//! Which arguments a function could change, for the checks of fields that `checked.zig` keeps (O5).
//!
//! `if (session.age != undefined) { renew(session); .. }` has to know whether `renew` could change the session. The summaries of the middle form
//! say it exactly, but they need steps, and there are none before the types are known. So this file reads the tree. It follows the names in a
//! function to its parameters, looks for assignments to their fields, and goes on into the functions that are called.
//!
//! A small mistake here can only make a type less comfortable. Whether a value is really there is made sure of in `checks/missing.zig`.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const systems = @import("../names/systems.zig");
const declarations = @import("../names/declarations.zig");
const scopes = @import("../names/scopes.zig");
const expressions = @import("expressions.zig");
const results = @import("results.zig");
const calls = @import("calls.zig");
const arrays = @import("arrays.zig");
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// For each parameter of a function, together with `self`, whether its object could change. All functions are looked at when somebody asks for the
/// first time, as most programs never do.
pub fn of(checker: *Checker, function: declarations.FunctionId) Error![]const bool {
    if (checker.changing.len != checker.declared.functions.len) checker.changing = try find(checker);
    return checker.changing[function];
}

fn find(checker: *Checker) Error![]const []const bool {
    const arena = checker.arena;
    const count = checker.declared.functions.len;
    const changes = try arena.alloc([]bool, count);
    const readers = try arena.alloc(Reader, count);
    for (checker.declared.functions, changes, readers, 0..) |function, *own, *reader, id| {
        own.* = try arena.alloc(bool, checker.signatures[id].parameters.len);
        @memset(own.*, false);
        const names = try arena.alloc(std.DynamicBitSetUnmanaged, checker.meanings.functions[id].len);
        for (names, 0..) |*name, variable| {
            name.* = try .initEmpty(arena, own.len);
            if (variable < own.len) name.set(variable);
        }
        reader.* = .{ .finder = try .prepare(checker, checker.results, @intCast(id)), .changes = changes, .own = own.*, .names = names };
        try reader.finder.block(function.body);
    }
    // As in `results.zig`: functions call each other in a circle, and a long row of them can stand in either order.
    var is_done = false;
    while (!is_done) {
        is_done = true;
        std.mem.reverse(Reader, readers);
        for (readers) |*reader| {
            reader.is_new = false;
            try reader.block(checker.declared.functions[reader.finder.function].body);
            if (reader.is_new) is_done = false;
        }
        if (joinTraits(checker, changes)) is_done = false;
    }
    return changes;
}

/// A function that is called through a trait can do what each of its implementations does. Says whether something is new.
fn joinTraits(checker: *Checker, changes: []const []bool) bool {
    var is_new = false;
    for (checker.structs) |found| {
        const one = found orelse continue;
        for (one.traits) |trait| for (checker.structs[trait].?.trait.?.functions) |open| {
            const own = one.methods.get(checker.declared.functions[open].name.text) orelse continue;
            // They have the same parameters, or there is a message.
            if (changes[own].len != changes[open].len) continue;
            for (changes[own], changes[open]) |is_changed, *through| if (is_changed and !through.*) {
                through.* = true;
                is_new = true;
            };
        };
    }
    return is_new;
}

/// Reads one function.
const Reader = struct {
    /// Knows which function a call means.
    finder: results.Finder,
    changes: []const []bool,
    own: []bool,
    /// For each variable, the parameters in whose objects it can be.
    names: []std.DynamicBitSetUnmanaged,
    is_new: bool = false,

    fn block(reader: *Reader, one: tree.Block) Error!void {
        for (one.statements) |inner| try reader.statement(inner);
    }

    fn statement(reader: *Reader, one: *const tree.Statement) Error!void {
        switch (one.kind) {
            .block => |inner| try reader.block(inner),
            .variable => |*declared| {
                try reader.expression(declared.value);
                try reader.becomes(reader.finder.checker.meanings.variables.get(declared).?, declared.value);
            },
            .assignment => |assignment| {
                try reader.expression(assignment.target);
                try reader.expression(assignment.value);
                const target = expressions.withoutGroups(assignment.target);
                if (target.kind == .member or target.kind == .element) return try reader.change(target);
                try reader.becomes(reader.finder.variable(target) orelse return, assignment.value);
            },
            .expression, .delete => |value| try reader.expression(value),
            .later => |later| try reader.statement(later.action),
            .leave => |way| try reader.leave(way),
            .condition => |condition| {
                try reader.expression(condition.value);
                try reader.statement(condition.then);
                if (condition.otherwise) |other| try reader.statement(other);
            },
            .repeat => |*loop| {
                try reader.expression(loop.value);
                if (loop.name != null) try reader.becomes(reader.finder.checker.meanings.repeated.get(loop).?, loop.value);
                try reader.statement(loop.body);
            },
            .count => |loop| {
                if (loop.start) |start| try reader.statement(start);
                if (loop.condition) |condition| try reader.expression(condition);
                if (loop.step) |step| try reader.statement(step);
                try reader.statement(loop.body);
            },
            .each => |*loop| {
                try reader.expression(loop.from);
                if (loop.until) |until| try reader.expression(until) else try reader.becomes(reader.finder.checker.meanings.counted.get(loop).?, loop.from);
                try reader.statement(loop.body);
            },
            .choice => |choice| {
                try reader.expression(choice.value);
                for (choice.choices) |case| {
                    if (case.guard) |guard| try reader.expression(guard);
                    try reader.block(case.body);
                }
                if (choice.default) |default| try reader.block(default);
            },
            .only => |only| if (systems.counts(only.target)) try reader.block(only.block),
            .attempt => |attempt| for ([_]tree.Block{ attempt.block, attempt.handler }) |inner| try reader.block(inner),
            // `scopes.zig` has named the others as not built.
            else => {},
        }
    }

    fn leave(reader: *Reader, one: tree.Leave) Error!void {
        if (one.kind == .result) if (one.kind.result) |value| try reader.expression(value);
    }

    /// Looks for calls in a value, and notes what they change.
    fn expression(reader: *Reader, value: *const tree.Expression) Error!void {
        const one = expressions.withoutGroups(value);
        switch (one.kind) {
            .call => |call| {
                const target = expressions.withoutGroups(call.function);
                const object = if (target.kind == .member) target.kind.member.of else null;
                if (object) |inner| try reader.expression(inner);
                for (call.arguments) |argument| try reader.expression(argument);
                switch (try reader.finder.called(call.function) orelse return) {
                    .function => |id| {
                        const uses_object = reader.finder.checker.declared.functions[id].usesObject();
                        if (uses_object and reader.changes[id].len > 0 and reader.changes[id][0]) try reader.change(object orelse return);
                        try reader.arguments(id, @intFromBool(uses_object), call.arguments);
                    },
                    // `p.copy()` leads to a struct as well, but has no arguments.
                    .structure => |id| if (reader.finder.checker.structs[id].?.init) |init| try reader.arguments(init, 1, call.arguments),
                }
            },
            .make => |made| switch (made.content) {
                .fields => |values| for (values) |inner| try reader.expression(inner.value),
                .arguments => |arguments_| {
                    for (arguments_) |argument| try reader.expression(argument);
                    const meaning = reader.finder.checker.meanings.names.get(one) orelse return;
                    const init = (reader.finder.checker.structs[meaning.declaration] orelse return).init orelse return;
                    try reader.arguments(init, 1, arguments_);
                },
            },
            .fields => |made| for (made.values) |inner| try reader.expression(inner.value),
            .choice => |choice| for ([_]*const tree.Expression{ choice.condition, choice.then, choice.otherwise }) |inner| try reader.expression(inner),
            .caught => |caught| {
                try reader.expression(caught.value);
                switch (caught.otherwise) {
                    .value => |other| try reader.expression(other),
                    .leave => |way| try reader.leave(way),
                }
            },
            .member => |member| try reader.expression(member.of),
            .element => |element| for ([_]*const tree.Expression{ element.of, element.position }) |inner| try reader.expression(inner),
            .array, .filled => for (arrays.valuesIn(one)) |inner| try reader.expression(inner),
            .template => |template| for (template.parts) |part| if (part == .value) try reader.expression(part.value),
            .cast => |cast| try reader.expression(cast.value),
            .before => |before| try reader.expression(before.value),
            .between => |between| for ([_]*const tree.Expression{ between.left, between.right }) |inner| try reader.expression(inner),
            .fallback => |fallback| {
                try reader.expression(fallback.value);
                switch (fallback.otherwise) {
                    .value => |other| try reader.expression(other),
                    .leave => |way| try reader.leave(way),
                }
            },
            else => {},
        }
    }

    fn arguments(reader: *Reader, id: declarations.FunctionId, skipped: usize, written: []const *tree.Expression) Error!void {
        for (written, skipped..) |argument, position| {
            if (position < reader.changes[id].len and reader.changes[id][position]) try reader.change(argument);
        }
    }

    /// Something in the object of this value changes.
    fn change(reader: *Reader, value: *const tree.Expression) Error!void {
        try reader.each(value, null);
    }

    /// A variable gets a value, and can be a name for the same object from then on.
    fn becomes(reader: *Reader, id: scopes.VariableId, value: *const tree.Expression) Error!void {
        try reader.each(value, id);
    }

    /// Goes to every parameter in whose object a value can lie. It is noted as changed, or as something that the variable `to` can name.
    fn each(reader: *Reader, value: *const tree.Expression, to: ?scopes.VariableId) Error!void {
        const one = calls.root(value);
        switch (one.kind) {
            .name => {
                const from = &reader.names[reader.finder.variable(one) orelse return];
                var all = from.iterator(.{});
                while (all.next()) |parameter| {
                    const is_known = if (to) |id| reader.names[id].isSet(parameter) else reader.own[parameter];
                    if (is_known) continue;
                    if (to) |id| reader.names[id].set(parameter) else reader.own[parameter] = true;
                    reader.is_new = true;
                }
            },
            .choice => |choice| for ([_]*const tree.Expression{ choice.then, choice.otherwise }) |branch| try reader.each(branch, to),
            .before => |before| if (before.sign == .@"try") try reader.each(before.value, to),
            .caught => |caught| {
                try reader.each(caught.value, to);
                if (caught.otherwise == .value) try reader.each(caught.otherwise.value, to);
            },
            .fallback => |fallback| {
                try reader.each(fallback.value, to);
                if (fallback.otherwise == .value) try reader.each(fallback.otherwise.value, to);
            },
            // `s as Square` is the same object.
            .cast => |cast| try reader.each(cast.value, to),
            .call => |call| {
                const target = try reader.finder.called(call.function) orelse return;
                if (target != .function or !reader.finder.kinds[target.function].gives_part) return;
                const function = expressions.withoutGroups(call.function);
                if (function.kind == .member) try reader.each(function.kind.member.of, to);
                for (call.arguments) |argument| try reader.each(argument, to);
            },
            else => {},
        }
    }
};

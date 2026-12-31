//! What each name in a function means: the second half of the stage for names.
//!
//! The tree and the list of `declarations.zig` come in. What goes out is `Meanings`, which leads from each name in the tree to a
//! declaration or a variable, and from each variable to its number. After this stage, nobody looks up a name again.
//!
//! The tree changes in a single way: `price.TAX`, with a module in front of the point, becomes a name like any other. Only this stage knows what a module
//! is, and to those behind it, it makes no difference from where a constant or a function comes.
//!
//! This is also the first stage that walks through all statements and expressions, so it is the one place that says which of them
//! the compiler cannot translate yet. The stages behind it can rely on that and handle only the others.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const tree = @import("../syntax/tree.zig");
const systems = @import("systems.zig");
const texts = @import("../types/texts.zig");
const library = @import("../types/library.zig");
const table = @import("../types/table.zig");
const declarations = @import("declarations.zig");
const modules = @import("modules.zig");
const similar = @import("similar.zig");
const traits = @import("traits.zig");
const Growing = @import("growing.zig").Growing;

/// The number of a variable in its function. The parameters come first, in their order.
pub const VariableId = u32;

pub const Variable = struct {
    name: tree.Name,
    is_constant: bool,
    /// The type that is written for it. A parameter always has one, except the `self` of an `init`, which nobody writes.
    type: ?*const tree.Type,
    /// Whether it is the `i` of `for (i in 0..3)`, or the `x` of `for (x in xs)`. Neither can be assigned, but the object of an `x` can change (C10).
    in_loop: enum { no, counter, element } = .no,
};

/// What a name in an expression stands for.
pub const Meaning = union(enum) { declaration: declarations.Id, variable: VariableId };

pub const Meanings = struct {
    /// For each expression that is a name, and for `Point { x: 1 }`, whose name is that of the struct. A name with a message about it is
    /// missing here.
    names: std.AutoHashMapUnmanaged(*const tree.Expression, Meaning) = .empty,
    /// For each `let` and `const` in a function.
    variables: std.AutoHashMapUnmanaged(*const tree.Variable, VariableId) = .empty,
    /// For each `for (i in 0..3)`, its `i`.
    counted: std.AutoHashMapUnmanaged(*const tree.ForEach, VariableId) = .empty,
    /// The variable of each `while (let x = ..)`.
    repeated: std.AutoHashMapUnmanaged(*const tree.While, VariableId) = .empty,
    /// The `e` of each `f() catch (e) ..`.
    caught: std.AutoHashMapUnmanaged(*const tree.Expression, VariableId) = .empty,
    /// The `e` of each `try { } catch (e) { }`.
    attempts: std.AutoHashMapUnmanaged(*const tree.Statement, VariableId) = .empty,
    /// The type behind each type that is written in the program. One with a message about it is `broken`. For an `E!T`, this is the `T`. A type with an
    /// array in it is missing here, since its length can be a constant: `types/arrays.zig` finds it.
    types: std.AutoHashMapUnmanaged(*const tree.Type, table.Type) = .empty,
    /// For each result `E!T`, the `E`.
    exceptions: std.AutoHashMapUnmanaged(*const tree.Type, table.Type) = .empty,
    /// What the name stands for that is the length of an array: `SIZE` in `int[SIZE]`. One that nobody knows is missing.
    lengths: std.AutoHashMapUnmanaged(*const tree.Type, Meaning) = .empty,
    /// For each function, its variables.
    functions: []const []const Variable = &.{},
    function_list: Growing([]const Variable) = .{},
    /// The declaration behind each type that is written with a `<..>`. The types in it can have arrays in them, so `types/generics.zig` finds out which
    /// copy is meant, and the type is missing in `types`.
    generics: std.AutoHashMapUnmanaged(*const tree.Type, declarations.Id) = .empty,
    /// The same for expressions: `Box<int>`, `first<int>`, and what stands behind the `new` in `new Box<int>(7)`.
    typed: std.AutoHashMapUnmanaged(*const tree.Expression, Typed) = .empty,
    /// Each written type that is a type parameter and nothing else, or a `?T`. Whether a `*User` stands there or a `User`, the function decides (N4a).
    parameters: std.AutoHashMapUnmanaged(*const tree.Type, void) = .empty,
};

/// Types that somebody has written behind a name in an expression. `declaration` is missing for a method, which only the checker finds.
pub const Typed = struct { at: files.Range, declaration: ?declarations.Id, types: []const *tree.Type };

/// Finds the meaning of all names. It reports E0201, E0202, E0204 and E0205 behind the name of a module, E0206 for variables, E0208, E0306, E0325, and `null`.
pub fn resolve(arena: std.mem.Allocator, source: files.Sources, declared: *const declarations.Declarations, faults: *messages.List) error{OutOfMemory}!Meanings {
    var meanings: Meanings = .{};
    try resolveFrom(arena, source, declared, &meanings, faults, 0);
    return meanings;
}

/// The same for the declarations behind the first `known`, and for all functions that `meanings` does not have yet. A copy for `Box<int>` comes here later than
/// the others.
pub fn resolveFrom(arena: std.mem.Allocator, source: files.Sources, declared: *const declarations.Declarations, meanings: *Meanings, faults: *messages.List, known: usize) error{OutOfMemory}!void {
    var walk: Walk = .{ .arena = arena, .source = source, .declared = declared, .meanings = meanings, .faults = faults };
    for (declared.all[known..]) |declaration| {
        walk.module = declaration.module;
        walk.outer = walk.parametersIn(declaration);
        switch (declaration.kind) {
            .constant => |constant| {
                if (constant.type) |written| try walk.type(written);
                try walk.expression(constant.value);
            },
            // The default of a field can use what the file declares, but no other field: those have no names here.
            .structure => |structure| {
                for (structure.traits) |named| try walk.implemented(named);
                if (declaration.like == null) try walk.bounds(structure.bounds);
                for (structure.members) |member| if (member.kind == .field) {
                    try walk.type(member.kind.field.type);
                    if (member.kind.field.default) |default| try walk.expression(default);
                };
            },
            .enumeration => |enumeration| for (enumeration.cases) |case| for (case.carries) |carried| try walk.type(carried.type),
            .function, .trait, .type, .parameter, .other => {},
        }
    }
    for (declared.functions[meanings.functions.len..]) |function| {
        walk.variables = .empty;
        walk.module = function.module;
        try walk.function(function);
        try meanings.function_list.append(arena, walk.variables.items);
    }
    meanings.functions = meanings.function_list.items;
}

const Walk = struct {
    arena: std.mem.Allocator,
    source: files.Sources,
    declared: *const declarations.Declarations,
    faults: *messages.List,
    meanings: *Meanings,
    /// The module in which this place lies.
    module: modules.Id = 0,
    /// All variables of the function so far.
    variables: std.ArrayList(Variable) = .empty,
    /// The variables that can be used at this place, the innermost last.
    visible: std.ArrayList(Visible) = .empty,
    /// The same from a name to the innermost variable that has it, so that finding a name does not take longer with each variable.
    innermost: std.StringHashMapUnmanaged(VariableId) = .empty,
    /// The blocks around this place, the innermost last.
    blocks: std.ArrayList(Open) = .empty,
    /// The type parameters of the function, and those of its struct or enum.
    inner: Parameters = .{},
    outer: Parameters = .{},
    /// Whether the name that is looked up has a `<..>` behind it.
    has_types: bool = false,
    /// What `Self` means in a function of a trait.
    self: ?table.Type = null,
    /// The parameters of a function while its defaults are read, which cannot use them (F4b).
    out_of_reach: []const tree.Parameter = &.{},

    /// The names in a `<..>`, and what each of them stands for here.
    const Parameters = struct { names: []const tree.Name = &.{}, given: []const table.Type = &.{} };

    /// A variable, and the outer one of the same name that it hides.
    const Visible = struct { id: VariableId, hides: ?VariableId };

    /// A block that is being read.
    const Open = struct {
        /// How many variables were visible in front of it.
        first: usize,
        /// The number that its first variable gets, if it has any.
        first_id: VariableId,
        /// Its statements behind the one that is being read, for the message about a variable that is used too early.
        rest: []const *tree.Statement = &.{},
    };

    // ---- Functions, blocks and variables ----

    fn function(walk: *Walk, one: declarations.Function) !void {
        walk.inner = .{ .names = one.type_parameters, .given = one.given };
        // What comes from a trait uses the names of the trait, wherever it belongs now.
        const around = if (one.part) |part| part.trait else one.owner;
        walk.outer = if (around) |id| walk.parametersIn(walk.declared.all[id]) else .{};
        defer walk.inner = .{};
        walk.self = if (one.part == null) null else if (one.part.?.self) |own| own else if (one.owner.? == walk.declared.exception or walk.declared.isException(one.owner.?)) .enumerated(one.owner.?) else .declared(one.owner.?);
        // A copy has what the original has, and with its messages.
        if (one.like == null) try walk.bounds(one.bounds);
        try walk.defaults(one.parameters);
        // The parameters belong to the block of the function (P4), so there is one `Open` for both.
        try walk.blocks.append(walk.arena, .{ .first = 0, .first_id = 0 });
        if (one.hasOwnSelf()) _ = try walk.declare(.{ .name = .{ .at = one.name.at, .text = "self" }, .is_constant = false, .type = null });
        for (one.parameters) |*parameter| {
            if (one.c != null) try walk.typeForC(parameter.type) else try walk.type(parameter.type);
            _ = try walk.declare(.{ .name = parameter.name, .is_constant = false, .type = parameter.type });
        }
        if (one.result) |result| if (one.c != null and result.kind != .failing) try walk.typeForC(result) else try walk.resultType(result);
        try walk.statements(one.body.statements);
        walk.close();
    }

    /// Reads the defaults before any parameter can be used, and makes sure that none is missing in between (F4a).
    fn defaults(walk: *Walk, parameters: []const tree.Parameter) !void {
        walk.out_of_reach = parameters;
        defer walk.out_of_reach = &.{};
        var first: ?tree.Name = null;
        for (parameters) |parameter| {
            if (parameter.default) |default| {
                try walk.expression(default);
                if (first == null) first = parameter.name;
            } else if (first) |other| {
                const help = try std.fmt.allocPrint(walk.arena, "`{s}` has one; give `{s}` a default as well, or put it in front of `{s}`", .{ other.text, parameter.name.text, other.text });
                try walk.faults.add(.missing_default, parameter.name.at, "`{s}` stands behind a parameter with a default and has none", .{parameter.name.text}, help);
            }
        }
    }

    fn block(walk: *Walk, one: tree.Block) error{OutOfMemory}!void {
        try walk.openBlock();
        try walk.statements(one.statements);
        walk.close();
    }

    fn openBlock(walk: *Walk) !void {
        try walk.blocks.append(walk.arena, .{ .first = walk.visible.items.len, .first_id = @intCast(walk.variables.items.len) });
    }

    /// Reads the value of a `case`. `Shape.Rect(w, h)` is no call: `w` and `h` are new variables for what the case carries (G3), and `_` stands for
    /// one that nobody needs.
    fn caseValue(walk: *Walk, one: tree.Choice, value: *const tree.Expression) !void {
        if (value.kind != .call or value.kind.call.function.kind != .member) return walk.expression(value);
        try walk.expression(value.kind.call.function);
        for (value.kind.call.arguments) |argument| {
            if (argument.kind != .name) {
                try walk.faults.add(.expected_other, argument.at, "only a name can stand here", .{}, "a `case` gives names to what the enum carries, or `_` to what is not needed; compare the value with an `if` behind them");
                continue;
            }
            const name = argument.kind.name;
            if (std.mem.eql(u8, name, "_")) continue;
            if (one.values.len > 1) {
                try walk.notBuilt(argument.at, "a name for what a case carries, beside other values of the same `case`", .{});
                // Otherwise the block would have a message about a name that nobody knows. The next value can have the same one.
                if (walk.innermost.contains(name)) continue;
            }
            const id = try walk.declare(.{ .name = .{ .at = argument.at, .text = name }, .is_constant = false, .type = null });
            try walk.meanings.names.put(walk.arena, argument, .{ .variable = id });
        }
    }

    /// What a `return` gives, if this is one.
    fn leave(walk: *Walk, one: tree.Leave) !void {
        if (one.kind == .result) if (one.kind.result) |value| try walk.expression(value);
    }

    /// What stands behind `if (..)` and its like. Without brackets it is a block all the same, so that `if (a) let b = 1;` declares
    /// nothing for the lines behind it.
    fn body(walk: *Walk, one: *const tree.Statement) error{OutOfMemory}!void {
        try walk.openBlock();
        if (one.kind == .block) try walk.statements(one.kind.block.statements) else try walk.statement(one);
        walk.close();
    }

    fn statements(walk: *Walk, all: []const *tree.Statement) !void {
        for (all, 1..) |one, next| {
            walk.blocks.items[walk.blocks.items.len - 1].rest = all[next..];
            try walk.statement(one);
        }
    }

    /// Leaves a block. Its variables stay in `variables`, but nobody can use them from here on.
    fn close(walk: *Walk) void {
        const first = walk.blocks.pop().?.first;
        while (walk.visible.items.len > first) {
            const last = walk.visible.pop().?;
            const name = walk.variables.items[last.id].name.text;
            if (last.hides) |outer| walk.innermost.putAssumeCapacity(name, outer) else _ = walk.innermost.remove(name);
        }
    }

    /// Makes a variable visible, unless its block has one with this name (P4). In an inner block, the same name is allowed and
    /// hides the outer variable.
    fn declare(walk: *Walk, variable: Variable) !VariableId {
        const id: VariableId = @intCast(walk.variables.items.len);
        const found = try walk.innermost.getOrPut(walk.arena, variable.name.text);
        const other: ?VariableId = if (found.found_existing) found.value_ptr.* else null;
        found.value_ptr.* = id;
        // The numbers only grow, so a visible variable with a number from this block on belongs to it.
        if (other) |first| if (first >= walk.blocks.getLast().first_id) {
            const line = walk.source.place(walk.variables.items[first].name.at.start).line;
            try walk.faults.add(.declared_twice, variable.name.at, "`{s}` is already declared in line {d}", .{ variable.name.text, line }, "choose another name for one of them");
        };
        try walk.variables.append(walk.arena, variable);
        try walk.visible.append(walk.arena, .{ .id = id, .hides = other });
        return id;
    }

    fn statement(walk: *Walk, one: *const tree.Statement) error{OutOfMemory}!void {
        switch (one.kind) {
            .block => |inner| try walk.block(inner),
            .variable => |*variable| {
                if (variable.type) |written| try walk.type(written);
                // The value comes first, as the variable cannot be used in it yet.
                try walk.expression(variable.value);
                const id = try walk.declare(.{ .name = variable.name, .is_constant = variable.is_constant, .type = variable.type });
                try walk.meanings.variables.put(walk.arena, variable, id);
            },
            .assignment => |assignment| {
                try walk.expression(assignment.target);
                try walk.expression(assignment.value);
            },
            .expression => |value| try walk.expression(value),
            .leave => |way| try walk.leave(way),
            .condition => |condition| {
                try walk.expression(condition.value);
                try walk.body(condition.then);
                if (condition.otherwise) |otherwise| try walk.body(otherwise);
            },
            .repeat => |*loop| {
                // The value is calculated before each round, so it cannot use the variable.
                try walk.expression(loop.value);
                const name = loop.name orelse return walk.body(loop.body);
                try walk.openBlock();
                try walk.meanings.repeated.put(walk.arena, loop, try walk.declare(.{ .name = name, .is_constant = false, .type = null }));
                try walk.body(loop.body);
                walk.close();
            },
            .count => |loop| {
                // The counter belongs to the loop (C7), and a variable in the body can hide it.
                try walk.openBlock();
                if (loop.start) |start| try walk.statement(start);
                if (loop.condition) |condition| try walk.expression(condition);
                if (loop.step) |step| try walk.statement(step);
                try walk.body(loop.body);
                walk.close();
            },
            .each => |*loop| {
                if (loop.second != null) return walk.notBuilt(one.at, "`for` over a map", .{});
                try walk.expression(loop.from);
                if (loop.until) |until| try walk.expression(until);
                try walk.openBlock();
                const id = try walk.declare(.{ .name = loop.first, .is_constant = true, .type = null, .in_loop = if (loop.until == null) .element else .counter });
                try walk.meanings.counted.put(walk.arena, loop, id);
                try walk.body(loop.body);
                walk.close();
            },
            .choice => |choice| {
                try walk.expression(choice.value);
                for (choice.choices) |one_case| {
                    // The condition can use the names of the `case`, and a variable in the block can hide them.
                    try walk.openBlock();
                    for (one_case.values) |value| try walk.caseValue(one_case, value);
                    if (one_case.guard) |guard| try walk.expression(guard);
                    try walk.block(one_case.body);
                    walk.close();
                }
                if (choice.default) |default| try walk.block(default);
            },
            .attempt => |attempt| {
                try walk.block(attempt.block);
                // As with a `case`, a variable in the block can hide the name.
                try walk.openBlock();
                try walk.meanings.attempts.put(walk.arena, one, try walk.declare(.{ .name = attempt.name, .is_constant = false, .type = null }));
                try walk.block(attempt.handler);
                walk.close();
            },
            .later => |later| try walk.statement(later.action),
            .delete => |value| try walk.expression(value),
            .only => |only| if (systems.unknown(only.target)) |name| {
                try walk.faults.add(.unknown_target, name.at, "there is no {s} `{s}`", .{ if (only.target.word == .os) "system" else "processor", name.text }, systems.known(only.target.word));
            } else if (systems.counts(only.target)) try walk.block(only.block),
            .markup => try walk.notBuilt(one.at, "markup", .{}),
        }
    }

    // ---- Expressions ----

    fn expression(walk: *Walk, one: *const tree.Expression) error{OutOfMemory}!void {
        switch (one.kind) {
            .number, .missing, .truth, .text, .character => {},
            .group => |inner| try walk.expression(inner),
            .name => |name| {
                const meaning = try walk.lookUp(one, name) orelse return;
                if (meaning == .variable) return;
                switch (walk.declared.all[meaning.declaration].kind) {
                    .constant => {},
                    // The declaration itself has the message. For a struct, it is the checker that knows whether a value was needed.
                    .structure, .enumeration, .trait, .type, .parameter, .other => {},
                    .function => try walk.notBuilt(one.at, "a function as a value", .{}),
                }
            },
            .call => |call| {
                // Here, the name of a function is no value of its own.
                // X8: `string` and `console` are known everywhere and no values, so nobody looks for them.
                if (library.isOfString(call.function) and walk.find("string") == null or texts.isLog(call.function) and walk.find("console") == null) {
                    for (call.arguments) |argument| try walk.expression(argument);
                    return;
                }
                const called = if (call.function.kind == .with_types) called: {
                    try walk.withTypes(call.function);
                    break :called null;
                } else if (try walk.behindModule(call.function)) walk.meanings.names.get(call.function) else if (call.function.kind == .name) try walk.lookUp(call.function, call.function.kind.name) else called: {
                    try walk.expression(call.function);
                    break :called null;
                };
                const is_for_c = called != null and walk.isForC(called.?);
                for (call.arguments) |argument| if (is_for_c) try walk.argumentForC(argument) else try walk.expression(argument);
            },
            .member => |member| if (try walk.behindModule(one)) {
                // It is a name now, which may be that of a function.
                if (one.kind == .name and walk.meanings.names.contains(one)) try walk.expression(one);
            } else try walk.expression(member.of),
            .template => |template| {
                if (template.is_sql) try walk.notBuilt(one.at, "`sql`", .{});
                for (template.parts) |part| if (part == .value) try walk.expression(part.value);
            },
            .closure => try walk.notBuilt(one.at, "closures", .{}),
            .choice => |choice| {
                try walk.expression(choice.condition);
                try walk.expression(choice.then);
                try walk.expression(choice.otherwise);
            },
            .make => |made| {
                switch (made.content) {
                    .arguments => |arguments| for (arguments) |argument| try walk.expression(argument),
                    .fields => |values| for (values) |value| try walk.expression(value.value),
                }
                try walk.madeStruct(one, made.type, "only a struct can be made with `new`; a number needs none");
            },
            .fields => |made| {
                for (made.values) |value| try walk.expression(value.value);
                if (made.of == .value) return walk.fieldsWithTypes(one, made.of.value);
                try walk.madeStruct(one, made.of.type, "only a struct has fields between `{` and `}`");
            },
            .element => |element| {
                try walk.expression(element.of);
                try walk.expression(element.position);
            },
            .array => |values| for (values) |value| try walk.expression(value),
            .filled => |filled| {
                try walk.expression(filled.value);
                try walk.expression(filled.count);
            },
            .attribute => |attribute| {
                // Only the library uses this one, for the `trace` of every exception (7.2).
                if (!walk.declared.modules.inLibrary(walk.module) or !std.mem.eql(u8, attribute.name.text, "exceptionTrace")) return walk.notBuilt(one.at, "`@{s}`", .{attribute.name.text});
                for (attribute.arguments) |argument| try walk.expression(argument);
            },
            .markup => try walk.notBuilt(one.at, "markup", .{}),
            // `Box<int>.empty()`, as those of a call are looked at there.
            .with_types => |typed| {
                try walk.withTypes(one);
                const found = walk.meanings.typed.get(one) orelse return;
                if (found.declaration) |id| if (walk.declared.all[id].kind != .function) return;
                try walk.faults.add(.expected_other, typed.of.at, "`{s}` is not a type", .{walk.source.slice(typed.of.at)}, "only a type or a call can have types in a `<..>` behind it");
                _ = walk.meanings.typed.remove(one);
            },
            .cast => |cast| {
                try walk.expression(cast.value);
                try walk.type(cast.type);
            },
            .before => |before| switch (before.sign) {
                .@"-", .@"!", .@"~", .@"try" => try walk.expression(before.value),
                .await, .spawn => try walk.notBuilt(one.at, "`{t}` in front of a value", .{before.sign}),
            },
            .between => |between| {
                try walk.expression(between.left);
                try walk.expression(between.right);
            },
            .fallback => |fallback| {
                try walk.expression(fallback.value);
                switch (fallback.otherwise) {
                    .value => |value| try walk.expression(value),
                    .leave => |way| try walk.leave(way),
                }
            },
            .caught => |caught| {
                try walk.expression(caught.value);
                try walk.openBlock();
                if (caught.name) |name| try walk.meanings.caught.put(walk.arena, one, try walk.declare(.{ .name = name, .is_constant = false, .type = null }));
                switch (caught.otherwise) {
                    .value => |value| try walk.expression(value),
                    .leave => |way| try walk.leave(way),
                }
                walk.close();
            },
        }
    }

    fn isForC(walk: *const Walk, meaning: Meaning) bool {
        if (meaning != .declaration) return false;
        const one = walk.declared.all[meaning.declaration];
        return one.kind == .function and walk.declared.functions[one.kind.function].c != null;
    }

    /// An argument for a C function. It can also be the name of a function (Z14), which is no value anywhere else so far.
    fn argumentForC(walk: *Walk, argument: *const tree.Expression) error{OutOfMemory}!void {
        if (try walk.behindModule(argument) and !walk.meanings.names.contains(argument)) return;
        switch (argument.kind) {
            .group => |inner| try walk.argumentForC(inner),
            .name => |name| {
                const meaning = try walk.lookUp(argument, name) orelse return;
                // `types/c_functions.zig` looks at the function.
                if (meaning == .declaration and walk.declared.all[meaning.declaration].kind != .function) try walk.expression(argument);
            },
            .closure => try walk.faults.add(.not_for_c, argument.at, "C cannot call a closure, which is more than an address", .{}, "give the name of a function"),
            else => try walk.expression(argument),
        }
    }

    /// Finds the struct of which an expression makes an object, and writes it down as the meaning of the whole expression.
    fn madeStruct(walk: *Walk, one: *const tree.Expression, named: tree.NamedType, help: []const u8) !void {
        const id = if (named.arguments.len > 0) try walk.genericType(named) orelse return else try walk.typeOnPath(named, .value);
        if (id.declaration()) |declaration| if (walk.declared.all[declaration].kind == .structure) {
            if (named.arguments.len == 0) return walk.meanings.names.put(walk.arena, one, .{ .declaration = declaration });
            return walk.meanings.typed.put(walk.arena, one, .{ .at = named.at, .declaration = declaration, .types = named.arguments });
        };
        if (id != .broken) try walk.faults.add(.unknown_type, named.at, "`{s}` is not a struct", .{named.path[named.path.len - 1].text}, help);
    }

    /// The same for `Box<int> { value: 7 }`, which the parser reads as an expression with types.
    fn fieldsWithTypes(walk: *Walk, one: *const tree.Expression, of: *const tree.Expression) !void {
        try walk.expression(of);
        const typed = walk.meanings.typed.get(of) orelse return;
        if (walk.declared.all[typed.declaration.?].kind == .structure) return walk.meanings.typed.put(walk.arena, one, typed);
        try walk.faults.add(.unknown_type, of.at, "`{s}` is not a struct", .{walk.source.slice(of.at)}, "only a struct has fields between `{` and `}`");
    }

    // ---- What has a `<..>` ----

    /// Reads `Box<int>` or `first<int>` in an expression, and notes what stands in front of the `<`.
    fn withTypes(walk: *Walk, one: *const tree.Expression) !void {
        const typed = one.kind.with_types;
        for (typed.types) |written| try walk.type(written);
        const at: files.Range = .{ .start = typed.of.at.start, .end = one.at.end };
        const is_alone = typed.of.kind == .name or try walk.behindModule(typed.of);
        if (!is_alone) {
            // A method, or something that cannot have types at all, which the checker sees.
            try walk.expression(typed.of);
            return walk.meanings.typed.put(walk.arena, one, .{ .at = at, .declaration = null, .types = typed.types });
        }
        if (typed.of.kind != .name) return;
        walk.has_types = true;
        defer walk.has_types = false;
        const meaning = try walk.lookUp(typed.of, typed.of.kind.name) orelse return;
        const name = typed.of.kind.name;
        if (meaning != .declaration) return walk.faults.add(.wrong_number_of_types, typed.of.at, "`{s}` is a variable, and takes no types", .{name}, "remove the `<..>`");
        if (!try walk.takesTypes(at, name, meaning.declaration, typed.types.len)) return;
        try walk.meanings.typed.put(walk.arena, one, .{ .at = at, .declaration = meaning.declaration, .types = typed.types });
    }

    /// The type parameters of a declaration.
    fn parametersIn(walk: *const Walk, one: declarations.Declaration) Parameters {
        const names = switch (one.kind) {
            .structure => |structure| structure.type_parameters,
            .enumeration => |enumeration| enumeration.type_parameters,
            .trait => |trait| trait.type_parameters,
            .function => |id| return .{ .names = walk.declared.functions[id].type_parameters, .given = walk.declared.functions[id].given },
            else => return .{},
        };
        return .{ .names = names, .given = one.given };
    }

    /// Compares the number of types in a `<..>` with the declaration (E0306).
    fn takesTypes(walk: *Walk, at: files.Range, name: []const u8, id: declarations.Id, count: usize) !bool {
        const names = walk.parametersIn(walk.declared.all[id]).names;
        if (names.len == count) return true;
        if (names.len == 0) {
            try walk.faults.add(.wrong_number_of_types, at, "`{s}` takes no types", .{name}, "remove the `<..>`");
            return false;
        }
        const help = if (walk.declared.all[id].kind == .function) "write as many as its declaration has" else try std.fmt.allocPrint(walk.arena, "write a type for each of them, as in `{s}`", .{try walk.example(name, names)});
        const verb: []const u8 = if (count == 0) "none" else try std.fmt.allocPrint(walk.arena, "{d}", .{count});
        try walk.faults.add(.wrong_number_of_types, at, "`{s}` needs {d} type{s}, and there {s} {s}", .{ name, names.len, if (names.len == 1) "" else "s", if (count < 2) "is" else "are", verb }, help);
        return false;
    }

    /// `Box<int>`, for a message.
    fn example(walk: *Walk, name: []const u8, names: []const tree.Name) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(walk.arena, name);
        for (names, 0..) |_, position| try out.appendSlice(walk.arena, if (position == 0) "<int" else ", int");
        try out.append(walk.arena, '>');
        return out.items;
    }

    /// Finds the struct or enum of a type with a `<..>`, and reads the types in it. Null if there is a message.
    fn genericType(walk: *Walk, named: tree.NamedType) error{OutOfMemory}!?table.Type {
        for (named.arguments) |inner| try walk.type(inner);
        walk.has_types = true;
        defer walk.has_types = false;
        const id = try walk.typeOnPath(named, .value);
        if (id == .broken) return null;
        const name = named.path[named.path.len - 1].text;
        const number = id.bare().declaration() orelse id.bare().enumeration() orelse {
            try walk.faults.add(.wrong_number_of_types, named.at, "`{s}` takes no types", .{name}, "remove the `<..>`");
            return null;
        };
        return if (try walk.takesTypes(named.at, name, number, named.arguments.len)) id else null;
    }

    /// Whether a type is a type parameter and nothing else, or one that can be missing.
    fn isOnlyParameter(walk: *const Walk, written: *const tree.Type) bool {
        return switch (written.kind) {
            .group, .optional => |inner| walk.isOnlyParameter(inner),
            .named => |named| named.path.len == 1 and named.arguments.len == 0 and walk.typeParameter(named.path[0].text) != null,
            else => false,
        };
    }

    /// The type that a type parameter with this name stands for here.
    fn typeParameter(walk: *const Walk, name: []const u8) ?table.Type {
        for ([_]Parameters{ walk.inner, walk.outer }) |all| {
            for (all.names, all.given) |one, given| if (std.mem.eql(u8, one.text, name)) return given;
        }
        return null;
    }

    /// Whether this is `price.TAX` with the name of a module in front of the point. If so, it is made a name with its meaning, or there is a message about it.
    fn behindModule(walk: *Walk, one: *const tree.Expression) !bool {
        if (one.kind != .member) return false;
        const member = one.kind.member;
        const id = if (member.of.kind == .name) walk.moduleBehind(member.of.kind.name) orelse return false else return walk.wholePath(one);
        if (member.optional) {
            try walk.faults.add(.expected_other, member.name.at, "`{s}` is a module and always there", .{member.of.kind.name}, "write `.` in place of `?.`");
            return true;
        }
        if (try walk.offeredBy(id, member.name)) |found| {
            // The stages in front of this one are through with the tree, and those behind it only ever see the name.
            @constCast(one).kind = .{ .name = member.name.text };
            try walk.meanings.names.put(walk.arena, one, .{ .declaration = found });
        }
        return true;
    }

    /// What a module offers under a name. Null if there is a message.
    fn offeredBy(walk: *Walk, id: modules.Id, name: tree.Name) !?declarations.Id {
        if (walk.declared.offered[id].get(name.text)) |known| switch (known.means) {
            .declaration => |found| return found,
            .module => {
                try walk.faults.add(.not_imported, name.at, "`{s}` is a module, and no name can stand behind it here", .{name.text}, "import it by itself");
                return null;
            },
            .nothing => return null,
        };
        try declarations.notOffered(walk.arena, walk.faults, walk.declared.modules.all[id].path, &walk.declared.names[id], &walk.declared.offered[id], name);
        return null;
    }

    /// The module that is known under this name here, unless a variable hides it.
    fn moduleBehind(walk: *const Walk, name: []const u8) ?modules.Id {
        if (walk.innermost.contains(name)) return null;
        const known = walk.declared.names[walk.module].get(name) orelse return null;
        return if (known.means == .module) known.means.module else null;
    }

    /// Whether this is `shop.price.TAX` although the module is known as `price`. If so, there is a message (E0202).
    fn wholePath(walk: *Walk, one: *const tree.Expression) !bool {
        const path = walk.source.slice(one.kind.member.of.at);
        for (walk.declared.names[walk.module].keys(), walk.declared.names[walk.module].values()) |name, known| {
            if (known.means != .module or !std.mem.eql(u8, walk.declared.modules.all[known.means.module].path, path)) continue;
            const help = try std.fmt.allocPrint(walk.arena, "write `{s}.{s}`", .{ name, one.kind.member.name.text });
            try walk.faults.add(.not_imported, one.at, "the module `{s}` is known as `{s}` here", .{ path, name }, help);
            return true;
        }
        return false;
    }

    /// Finds what a name means and writes it down: the innermost variable first, then what the file declares or imports.
    fn lookUp(walk: *Walk, one: *const tree.Expression, name: []const u8) !?Meaning {
        // It has been looked up already, or it stood behind the name of a module.
        if (walk.meanings.names.get(one)) |meaning| return meaning;
        // Also if there is a constant of this name: whoever reads the line would take it for the parameter.
        for (walk.out_of_reach) |parameter| if (std.mem.eql(u8, parameter.name.text, name)) {
            try walk.faults.add(.unknown_name, one.at, "a default cannot use the parameter `{s}`", .{name}, "use a constant or a function, or make the parameter a `?T` and give it its value in the function");
            return null;
        };
        const meaning = walk.find(name) orelse {
            if (!walk.isWithoutMeaning(name)) try walk.unknown(one.at, name);
            return null;
        };
        // Without its types, nobody knows which `Box` is meant.
        if (meaning == .declaration and !walk.has_types) {
            const kind = walk.declared.all[meaning.declaration].kind;
            if ((kind == .structure or kind == .enumeration) and !try walk.takesTypes(one.at, name, meaning.declaration, 0)) return null;
        }
        try walk.meanings.names.put(walk.arena, one, meaning);
        return meaning;
    }

    fn find(walk: *const Walk, name: []const u8) ?Meaning {
        if (walk.innermost.get(name)) |id| return .{ .variable = id };
        const known = walk.declared.names[walk.module].get(name) orelse return null;
        return if (known.means == .declaration) .{ .declaration = known.means.declaration } else null;
    }

    /// Whether there is a message about this name already, at the place where it was imported.
    fn isWithoutMeaning(walk: *const Walk, name: []const u8) bool {
        const known = walk.declared.names[walk.module].get(name) orelse return false;
        return known.means == .nothing;
    }

    /// The message about a name that nobody has declared. It looks for the most likely reason, as "unknown" alone helps nobody.
    fn unknown(walk: *Walk, at: files.Range, name: []const u8) !void {
        if (std.mem.eql(u8, name, "null")) {
            return walk.faults.add(.expected_other, at, "there is no `null`", .{}, "a missing value is `undefined`, and its type is written with a `?`, such as `?int`");
        }
        if (walk.moduleBehind(name) != null) {
            return walk.faults.add(.unknown_name, at, "`{s}` is a module and no value", .{name}, try std.fmt.allocPrint(walk.arena, "write `{s}.` and the name that is meant in it", .{name}));
        }
        if (try walk.couldBeImported(at, name)) return;
        // X8: these are known everywhere, so it is not a fault of the program that they are missing.
        for ([_][]const u8{ "console", "string", "simd" }) |module| {
            if (std.mem.eql(u8, name, module)) return walk.notBuilt(at, "`{s}`", .{name});
        }
        if (std.mem.eql(u8, name, "self")) {
            return walk.faults.add(.unknown_name, at, "there is no `self` here", .{}, "a method that uses the object has it as its first parameter, such as `self: Point`");
        }
        if (walk.declaredLater(name)) |line| {
            return walk.faults.add(.unknown_name, at, "`{s}` is used before it is declared", .{name}, try std.fmt.allocPrint(walk.arena, "its declaration is in line {d}", .{line}));
        }
        var search: similar.Search = .start(name);
        var left = walk.visible.items.len;
        while (left > 0) : (left -= 1) search.look(walk.variables.items[walk.visible.items[left - 1].id].name.text);
        for (walk.declared.names[walk.module].keys()) |known| search.look(known);
        try walk.faults.add(.unknown_name, at, "there is no `{s}`", .{name}, try walk.suggestion(search, "check the spelling, or declare it"));
    }

    /// Looks for a name in the modules that this one imports as a whole, and says how to reach it (E0202).
    fn couldBeImported(walk: *Walk, at: files.Range, name: []const u8) !bool {
        for (walk.declared.names[walk.module].keys(), walk.declared.names[walk.module].values()) |word, known| {
            if (known.means != .module or !walk.declared.offered[known.means.module].contains(name)) continue;
            const path = walk.declared.modules.all[known.means.module].path;
            const help = try std.fmt.allocPrint(walk.arena, "write `{s}.{s}`, or `import {{ {s} }} from {s};`", .{ word, name, name, path });
            try walk.faults.add(.not_imported, at, "`{s}` is not imported", .{name}, help);
            return true;
        }
        return false;
    }

    /// The line in which one of the blocks around this place declares the name further on.
    fn declaredLater(walk: *const Walk, name: []const u8) ?u32 {
        for (walk.blocks.items) |open| for (open.rest) |one| {
            if (one.kind != .variable or !std.mem.eql(u8, one.kind.variable.name.text, name)) continue;
            return walk.source.place(one.kind.variable.name.at.start).line;
        };
        return null;
    }

    // ---- Types ----

    /// Finds the types for the result of a function, which is the only place for an `E!T` (R2a).
    fn resultType(walk: *Walk, written: *const tree.Type) !void {
        if (written.kind != .failing) return walk.type(written);
        const failing = written.kind.failing;
        var value = try walk.typeBehind(failing.value);
        if (walk.isOnlyParameter(failing.value)) try walk.meanings.parameters.put(walk.arena, failing.value, {});
        const exception = try walk.typeBehind(failing.exception) orelse table.Type.void;
        if (exception.enumeration() == walk.declared.exception) {
            try walk.faults.add(.unknown_type, failing.exception.at, "`Exception` stands for every exception, and a function names the one that it gives", .{}, "write its name in front of the `!`, such as `ShopException!int`");
            value = .broken;
        } else if (!walk.isException(exception)) {
            if (exception != .broken) try walk.faults.add(.unknown_type, failing.exception.at, "`{s}` is not an exception", .{walk.source.slice(failing.exception.at)}, "only the name of an exception can stand in front of the `!`");
            value = .broken;
        } else if (value != null and value.?.bare() == exception) {
            try walk.faults.add(.unknown_type, written.at, "there is no type `{s}`", .{walk.source.slice(written.at)}, "nobody could tell the value from the exception");
            value = .broken;
        } else try walk.meanings.exceptions.put(walk.arena, written, exception);
        if (value) |id| try walk.meanings.types.put(walk.arena, written, id);
    }

    fn isException(walk: *const Walk, id: table.Type) bool {
        return if (id.enumeration()) |number| walk.declared.isException(number) else false;
    }

    /// Finds the type for what is written, and reports a name that is no type (E0208).
    fn @"type"(walk: *Walk, written: *const tree.Type) error{OutOfMemory}!void {
        if (try walk.typeBehind(written)) |id| try walk.meanings.types.put(walk.arena, written, id);
        if (walk.isOnlyParameter(written)) try walk.meanings.parameters.put(walk.arena, written, {});
    }

    /// The same for a C function, which can also get a function. The function is an address, and `types/c_functions.zig` compares its types.
    fn typeForC(walk: *Walk, written: *const tree.Type) error{OutOfMemory}!void {
        const id: ?table.Type = switch (written.kind) {
            .group => |inner| id: {
                try walk.typeForC(inner);
                break :id walk.meanings.types.get(inner);
            },
            .function => |function_type| id: {
                if (function_type.is_async) {
                    try walk.faults.add(.not_for_c, written.at, "C cannot wait for an `async` function", .{}, "remove the `async`");
                    break :id .broken;
                }
                for (function_type.parameters) |parameter| try walk.typeForC(parameter);
                try walk.typeForC(function_type.result);
                break :id .ptr;
            },
            else => try walk.typeBehind(written),
        };
        if (id) |known| try walk.meanings.types.put(walk.arena, written, known);
    }

    /// The type for what is written. Null if there is an array or a `<..>` in it.
    fn typeBehind(walk: *Walk, written: *const tree.Type) error{OutOfMemory}!?table.Type {
        switch (written.kind) {
            .named => |named| return walk.simpleType(written, named),
            .group => |inner| return walk.typeBehind(inner),
            .pointer => |named| {
                const name = named.path[named.path.len - 1].text;
                if (named.path.len == 1 and walk.typeParameter(name) != null) {
                    try walk.faults.add(.unknown_type, written.at, "there is no type `*{s}`", .{name}, try std.fmt.allocPrint(walk.arena, "write `{s}`; whoever uses it decides about the `*`, as in `Box<*User>`", .{name}));
                    return .broken;
                }
                const id = try walk.simpleType(written, named) orelse return null;
                if (id.isObject()) return id.withStar();
                if (id != .broken) try walk.faults.add(.unknown_type, written.at, "there is no type `*{s}`", .{named.path[named.path.len - 1].text}, "a `*` belongs to an object from `new`, and this is a value");
            },
            .optional => |inner| {
                const id = try walk.typeBehind(inner) orelse return null;
                if (id == .broken) return .broken;
                if (id == .void) {
                    try walk.faults.add(.unknown_type, written.at, "there is no type `?void`", .{}, "a function that gives nothing has no result; give a `bool` if the caller has to know something");
                } else if (id.hasQuestion()) {
                    try walk.faults.add(.expected_other, written.at, "there is no `??T`", .{}, "a value is there or it is not, so one `?` is enough");
                } else return id.withQuestion();
            },
            .failing => try walk.faults.add(.unknown_type, written.at, "`{s}` can only be the result of a function", .{walk.source.slice(written.at)}, "handle the exception where the function is called, with `try` or `catch`"),
            .array => |array| {
                try walk.type(array.element);
                const name = array.length;
                if (!std.ascii.isDigit(name.text[0])) {
                    if (walk.find(name.text)) |meaning| try walk.meanings.lengths.put(walk.arena, written, meaning) else try walk.unknown(name.at, name.text);
                }
                return null;
            },
            .function => try walk.notBuilt(written.at, "closures", .{}),
        }
        return .broken;
    }

    /// The type behind a name. Null if it has a `<..>`, for which its declaration is noted.
    fn simpleType(walk: *Walk, written: *const tree.Type, named: tree.NamedType) !?table.Type {
        if (named.arguments.len == 0) return try walk.typeOnPath(named, .value);
        const id = try walk.genericType(named) orelse return .broken;
        try walk.meanings.generics.put(walk.arena, written, id.declaration() orelse id.enumeration().?);
        return null;
    }

    /// The type behind `Point`, or behind `shapes.Point` with a module in front of the point.
    fn typeOnPath(walk: *Walk, named: tree.NamedType, use: Use) !table.Type {
        const name = named.path[named.path.len - 1];
        if (named.path.len == 1) return walk.namedType(name, use);
        const first = named.path[0];
        if (named.path.len == 2) if (walk.moduleBehind(first.text)) |id| {
            return if (try walk.offeredBy(id, name)) |found| walk.declaredType(name, found, use) else .broken;
        };
        const at: files.Range = .{ .start = first.at.start, .end = named.path[named.path.len - 2].at.end };
        const path = walk.source.slice(at);
        try walk.faults.add(.not_imported, at, "`{s}` is not imported", .{path}, try std.fmt.allocPrint(walk.arena, "a type can only have the name of an imported module in front of it: `import {s};`", .{path}));
        return .broken;
    }

    /// Whether a type is that of a value, or a trait behind `impl`.
    const Use = enum { value, implemented };

    /// Looks at a name behind `impl`, which has to be that of a trait.
    fn implemented(walk: *Walk, named: tree.NamedType) !void {
        const name = named.path[named.path.len - 1];
        if (named.path.len == 1 and std.mem.eql(u8, name.text, "Exception")) {
            return walk.faults.add(.no_traits, named.at, "only an exception has the trait `Exception`", .{}, "remove it, or write `exception` in place of `struct`");
        }
        const id = try walk.traitOnPath(named);
        if (id.declaration() == walk.declared.language.copy) {
            return walk.faults.add(.no_traits, named.at, "`Copy` is never written", .{}, "everything with a `copy()` has it; if something in the struct cannot be copied, write a `copy` of its own");
        }
        if (id == .broken or id.declaration() != null and walk.declared.all[id.declaration().?].kind == .trait) return;
        try walk.faults.add(.unknown_type, named.at, "`{s}` is not a trait", .{name.text}, "only the name of a trait can stand behind `impl`");
    }

    /// Looks at the names behind a `where`: a type parameter that is known here, and its traits. What they mean has been found out by `traits.zig`.
    fn bounds(walk: *Walk, all: []const tree.Bound) !void {
        for (all) |bound| {
            if (walk.typeParameter(bound.name.text) == null) {
                try walk.faults.add(.unknown_type, bound.name.at, "there is no type parameter `{s}` here", .{bound.name.text}, "a `where` says what one of the types between `<` and `>` can do");
            }
            for (bound.traits, 0..) |named, position| {
                const name = named.path[named.path.len - 1];
                for (bound.traits[0..position]) |other| if (std.mem.eql(u8, other.path[other.path.len - 1].text, name.text) and other.path.len == named.path.len) {
                    try walk.faults.add(.declared_twice, named.at, "`{s}` stands here twice", .{name.text}, "remove one of them");
                    break;
                };
                if (named.path.len == 1 and std.mem.eql(u8, name.text, "Exception")) continue;
                const id = try walk.traitOnPath(named);
                if (id == .broken or id.declaration() != null and walk.declared.all[id.declaration().?].kind == .trait) continue;
                try walk.faults.add(.unknown_type, named.at, "`{s}` is not a trait", .{name.text}, "only the name of a trait can stand behind the `:` of a `where`");
            }
        }
    }

    /// The trait behind a name with its types: `Source<int>`. What is no trait is left for the caller, who has the message.
    fn traitOnPath(walk: *Walk, named: tree.NamedType) !table.Type {
        for (named.arguments) |inner| try walk.type(inner);
        const id = try walk.typeOnPath(named, .implemented);
        const number = id.declaration() orelse return id;
        if (walk.declared.all[number].kind != .trait) return id;
        return if (try walk.takesTypes(named.at, named.path[named.path.len - 1].text, number, named.arguments.len)) id else .broken;
    }

    /// The type that a declaration stands for.
    fn declaredType(walk: *Walk, name: tree.Name, id: declarations.Id, use: Use) !table.Type {
        if (!walk.has_types and use == .value) switch (walk.declared.all[id].kind) {
            .structure, .enumeration, .trait => if (!try walk.takesTypes(name.at, name.text, id, 0)) return .broken,
            else => {},
        };
        switch (walk.declared.all[id].kind) {
            .structure => return .declared(id),
            .trait => |trait| {
                if (id == walk.declared.exception) return .enumerated(id);
                if (use == .value) if (traits.onlyBehindWhere(trait)) |why| {
                    const help = switch (why.what) {
                        .without_self => try std.fmt.allocPrint(walk.arena, "its function `{s}` has no `self`, so there would be no object that says which one is meant", .{why.function}),
                        .other_self => try std.fmt.allocPrint(walk.arena, "its function `{s}` needs another object of the same type, and nobody would know whether it is", .{why.function}),
                    };
                    try walk.faults.add(.only_behind_where, name.at, "`{s}` can only stand behind `where`", .{name.text}, help);
                    return .broken;
                };
                return .declared(id);
            },
            .enumeration => return .enumerated(id),
            // The declaration itself has the message.
            .type, .parameter, .other => return .broken,
            .function, .constant => {
                try walk.faults.add(.unknown_type, name.at, "`{s}` is not a type", .{name.text}, "");
                return .broken;
            },
        }
    }

    fn namedType(walk: *Walk, name: tree.Name, use: Use) !table.Type {
        if (std.mem.eql(u8, name.text, "Self")) if (walk.self) |own| return own;
        if (walk.typeParameter(name.text)) |given| return given;
        // X8: like `console`, it is known without an import.
        if (std.mem.eql(u8, name.text, "Exception")) return .enumerated(walk.declared.exception);
        if (table.builtIn(name.text)) |id| return id;
        const names = &walk.declared.names[walk.module];
        if (names.get(name.text)) |known| switch (known.means) {
            .declaration => |id| return walk.declaredType(name, id, use),
            .module => {
                try walk.faults.add(.unknown_type, name.at, "`{s}` is a module and no type", .{name.text}, try std.fmt.allocPrint(walk.arena, "write `{s}.` and the name of the type", .{name.text}));
                return .broken;
            },
            .nothing => return .broken,
        };
        // N7b: the traits of the language are known without an import.
        const language = &walk.declared.offered[walk.declared.modules.traits.?];
        if (language.get(name.text)) |known| if (known.means == .declaration and walk.declared.language.has(known.means.declaration)) return walk.declaredType(name, known.means.declaration, use);
        if (try walk.couldBeImported(name.at, name.text)) return .broken;
        for ([_][]const u8{ "byte16", "int4", "uint4", "ulong2", "float4", "double4" }) |word| if (std.mem.eql(u8, word, name.text)) {
            try walk.notBuilt(name.at, "the type `{s}`", .{word});
            return .broken;
        };
        var search: similar.Search = .start(name.text);
        for (table.words) |word| search.look(word);
        for (names.keys(), names.values()) |word, known| if (known.means == .declaration) switch (walk.declared.all[known.means.declaration].kind) {
            .type, .structure, .enumeration, .trait => search.look(word),
            else => {},
        };
        try walk.faults.add(.unknown_type, name.at, "there is no type `{s}`", .{name.text}, try walk.suggestion(search, "check the spelling, or import it"));
        return .broken;
    }

    // ---- Messages ----

    /// The second line of a message about an unknown name.
    fn suggestion(walk: *Walk, search: similar.Search, otherwise: []const u8) ![]const u8 {
        const word = search.best orelse return otherwise;
        return std.fmt.allocPrint(walk.arena, "did you mean `{s}`?", .{word});
    }

    fn notBuilt(walk: *Walk, at: files.Range, comptime what: []const u8, values: anytype) !void {
        try walk.faults.add(.not_built, at, what, values, "");
    }
};

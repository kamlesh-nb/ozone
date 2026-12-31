//! The type of each expression, and whether it fits where it stands.
//!
//! The tree comes in with the meaning of its names. What goes out is `Types`: the type of each expression and variable, the
//! signature of each function, and the value of each constant. From here on, the program is known to be right as far as types can
//! say it, so `middle/builder.zig` translates it without asking again.
//!
//! `names/scopes.zig` has named everything that is not built yet, and this stage does not start if there is something. It does
//! start if a name is unknown: such a name has no meaning, gets the type `broken`, and causes no second message.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const tree = @import("../syntax/tree.zig");
const systems = @import("../names/systems.zig");
const declarations = @import("../names/declarations.zig");
const scopes = @import("../names/scopes.zig");
const Type = @import("table.zig").Type;
const fits = @import("fits.zig").fits;
const expressions = @import("expressions.zig");
const Value = @import("constants.zig").Value;
const numbers = @import("numbers.zig");
const texts = @import("texts.zig");
const structs = @import("structs.zig");
const calls = @import("calls.zig");
const responsible = @import("responsible.zig");
const checked = @import("checked.zig");
const results = @import("results.zig");
const enums = @import("enums.zig");
const arrays = @import("arrays.zig");
const traits = @import("traits.zig");
const exceptions = @import("exceptions.zig");
const all_exceptions = @import("all_exceptions.zig");
const c_functions = @import("c_functions.zig");
const generics = @import("generics.zig");
const own_values = @import("values.zig");
const Growing = @import("../names/growing.zig").Growing;

/// The types of the parameters and of the result. A function without a written result gives `void` (F1).
pub const Signature = struct {
    parameters: []const Type,
    result: Type,
    /// What a call can give instead of the result, for a function that can fail (R2).
    exception: ?Type = null,
    /// How many arguments a call has to have, together with `self`. The parameters behind them have a default (F4).
    needed: usize,
    /// What is different for a C function. Null for all others.
    c: ?c_functions.Different = null,
    /// For each parameter, whether the function keeps an object that the caller has made for it without `new` (N4a). Empty if there are no type parameters.
    takes: []bool = &.{},
};

pub const Types = struct {
    /// The type of each expression, except of names that are called.
    expressions: std.AutoHashMapUnmanaged(*const tree.Expression, Type) = .empty,
    /// The type that the value of an expression gets where it stands, if that is another one (F1a, V4a).
    conversions: std.AutoHashMapUnmanaged(*const tree.Expression, Type) = .empty,
    /// The values that are known while compiling, in the type of their expression. A conversion comes after it.
    known: std.AutoHashMapUnmanaged(*const tree.Expression, Value) = .empty,
    /// The names and fields with a `?` in their type that have been checked, so that their value is taken out there (C2, O5).
    taken: std.AutoHashMapUnmanaged(*const tree.Expression, void) = .empty,
    /// For each function, the types of its variables, by their numbers.
    variables: []const []Type = &.{},
    /// For each function, its signature. The `self` of a method is a parameter like the others.
    signatures: []const Signature = &.{},
    /// For each declaration, what it consists of. Null if it is no struct. Behind the declarations, there is an entry for each type of array.
    structs: []const ?structs.Struct = &.{},
    /// How each of these types and the enums are written, for `Type.text`.
    type_names: []const []const u8 = &.{},
    /// The same for enums and exceptions.
    enums: []const ?enums.Enum = &.{},
    /// The values behind a `return` that are exceptions, and each `if` with such a branch.
    failures: std.AutoHashMapUnmanaged(*const tree.Expression, void) = .empty,
    /// Whether the program asks an exception for its trace somewhere.
    reads_trace: bool = false,
    /// What each call does.
    calls: std.AutoHashMapUnmanaged(*const tree.Expression, calls.Called) = .empty,
    /// For each `a == b` and `a < b` between two objects, by the left side, the function that compares them (N7).
    comparisons: std.AutoHashMapUnmanaged(*const tree.Expression, own_values.Comparison) = .empty,
    /// For each `a.x`, the position of the field.
    fields: std.AutoHashMapUnmanaged(*const tree.Expression, u32) = .empty,
    /// The names of functions that are given to C, and the functions behind them (Z14).
    given_to_c: std.AutoHashMapUnmanaged(*const tree.Expression, declarations.FunctionId) = .empty,
    /// For each function, the variable whose object it always returns, which can be made in the place of the caller (M12c). Null if
    /// there is none.
    returned: []const ?scopes.VariableId = &.{},
    /// For each function, whether its result is a new object or a part of an argument (M12).
    results: []const results.Kinds = &.{},
    /// For each function, whether one of its names gets another object after its first one. Such a name can live longer than the object.
    has_other_objects: []const bool = &.{},
};

/// What is known about a constant outside of functions.
pub const Constant = struct {
    state: enum { new, working, done } = .new,
    type: Type = .broken,
    /// Null if there is a message about it.
    value: ?Value = null,
};

pub const Checker = struct {
    arena: std.mem.Allocator,
    source: files.Sources,
    declared: *declarations.Declarations,
    meanings: *scopes.Meanings,
    faults: *messages.List,
    signatures: []const Signature = &.{},
    constants: []Constant = &.{},
    structs: []?structs.Struct = &.{},
    type_names: std.ArrayList([]const u8) = .empty,
    /// The lists behind these tables and the ones below, which `rounds.zig` makes longer.
    signature_list: Growing(Signature) = .{},
    constant_list: Growing(Constant) = .{},
    struct_list: Growing(?structs.Struct) = .{},
    enum_list: Growing(?enums.Enum) = .{},
    result_list: Growing(results.Kinds) = .{},
    /// What the check of each body has found, by the number of the function (see `Types`).
    all_variables: Growing([]Type) = .{},
    returned: Growing(?scopes.VariableId) = .{},
    all_other_objects: Growing(bool) = .{},
    /// How many declarations are complete in the tables, and whether others are just being added.
    count_completed: usize = 0,
    is_completing: bool = false,
    /// What is known about generic code, and the types of arguments that were needed before anybody knew the types of the parameters.
    generics: generics.State = .{},
    early: std.AutoHashMapUnmanaged(*const tree.Expression, Type) = .empty,
    /// The function whose body is being checked.
    function_id: ?declarations.FunctionId = null,
    /// From an element and a length to the type of the array.
    arrays: std.AutoHashMapUnmanaged(arrays.Shape, Type) = .empty,
    /// Whether only the kind of a written type matters, and no length has to be right.
    only_guesses: bool = false,
    enums: []?enums.Enum = &.{},
    failures: std.AutoHashMapUnmanaged(*const tree.Expression, void) = .empty,
    reads_trace: bool = false,
    results: []const results.Kinds = &.{},
    calls: std.AutoHashMapUnmanaged(*const tree.Expression, calls.Called) = .empty,
    comparisons: std.AutoHashMapUnmanaged(*const tree.Expression, own_values.Comparison) = .empty,
    /// The same by the expression in front of the brackets.
    targets: std.AutoHashMapUnmanaged(*const tree.Expression, calls.Called) = .empty,
    fields: std.AutoHashMapUnmanaged(*const tree.Expression, u32) = .empty,
    given_to_c: std.AutoHashMapUnmanaged(*const tree.Expression, declarations.FunctionId) = .empty,
    expressions: std.AutoHashMapUnmanaged(*const tree.Expression, Type) = .empty,
    conversions: std.AutoHashMapUnmanaged(*const tree.Expression, Type) = .empty,
    known: std.AutoHashMapUnmanaged(*const tree.Expression, Value) = .empty,
    taken: std.AutoHashMapUnmanaged(*const tree.Expression, void) = .empty,
    /// For each function, which arguments it could change. Empty as long as nobody has asked.
    changing: []const []const bool = &.{},
    /// The variables of the function that is being checked, and their types. A type is set at the declaration, which always
    /// comes before the first use.
    names: []const scopes.Variable = &.{},
    variables: []Type = &.{},
    /// The values of its constants, as far as they are known while compiling.
    fixed: []?Value = &.{},
    /// Which of its variables have an object of their own. Every other variable for an object is another name for one (4.2).
    holds: []bool = &.{},
    /// What the function has to give back.
    result: Type = .void,
    /// The exception that it can give instead.
    exception: ?Type = null,
    /// The call behind a `try` or in front of a `catch`, and the one whose result nobody needs. Every other call that can fail is a mistake.
    handled: ?*const tree.Expression = null,
    unneeded: ?*const tree.Expression = null,
    /// The `try` block around this place. A call in it that fails goes to its `catch`.
    attempt: ?*exceptions.Attempt = null,
    /// Whether this is in a `defer` or an `errdefer`.
    is_deferred: bool = false,
    returns: Returns = .{},
    /// Whether one of its names gets another object after its first one.
    has_other_objects: bool = false,
    /// Whether it is an `init` or a `deinit`, whose `self` nobody has written.
    has_own_self: bool = false,
    /// The struct, enum or trait to which it belongs.
    owner: ?declarations.Id = null,
    /// For a function that a struct takes over from a trait, this trait, and the types of the variables as they are in the trait. `let best = self;` is
    /// a `Shape` there and can get another one later, so it has to be a `Shape` in every copy as well.
    brought: ?declarations.Id = null,
    as_in_trait: []const Type = &.{},
    /// What leaves the way through the program last, as far as it can be reached, and the message about what stands behind it.
    left_at: files.Range = .{ .start = 0, .end = 0 },
    left_by: Left = .@"return",
    /// What a `break` at this place would end.
    around: Around = .nothing,
    /// Whether a `continue` at this place has a loop.
    is_in_loop: bool = false,
    /// Whether something ends the innermost loop with a `break`.
    has_break: bool = false,
    /// What has been checked for `undefined` on the way to this place, and what the last condition says about its two ways.
    state: checked.State = .{},
    ways: ?checked.Ways = null,
    /// The fields that have been asked for in this function. Their numbers in the states come behind those of the variables.
    asked: std.ArrayList(checked.Place) = .empty,
    /// What the `defer`s of the open blocks are going to do with the checks, and where to write it down while one of them is read.
    deferred: std.ArrayList(checked.Loss) = .empty,
    losses: ?*std.ArrayList(checked.Loss) = null,
    /// How many of them stand in front of the innermost loop.
    first_in_loop: usize = 0,
    /// What is known on all ways that lead out of the innermost loop with a `break`, and into its next round with a `continue`.
    at_break: checked.State = .nowhere,
    at_next: checked.State = .nowhere,
    /// What is known at the beginning of each round of a loop. It is worked out once, and found again if a loop around it is read once more.
    heads: std.AutoHashMapUnmanaged(*const tree.Statement, checked.State) = .empty,
    /// The name or field whose type is needed as it was declared, although it has been checked.
    as_declared: ?*const tree.Expression = null,
    /// The part of a chain that stands in front of a point. Its type is that of an object that is there, and only the whole chain gets a `?` (O4).
    in_chain: ?*const tree.Expression = null,
    /// Whether what is being checked never runs, and there is a warning about it already.
    is_unreachable: bool = false,

    const Around = enum { nothing, loop, case };
    const Left = enum { @"return", @"break", @"continue", loop };

    /// Which object the function returns. A variable that is returned everywhere can lie in the place of the caller from the beginning.
    const Returns = struct {
        variable: ?scopes.VariableId = null,
        is_mixed: bool = false,
        /// Where the last `return` with another object stands.
        other: u32 = 0,
        /// Whether the first `return` gives a new object, and where it stands. All others have to do the same (M12b).
        first: ?struct { makes: bool, at: files.Range } = null,
        /// Whether there is a message about that already.
        is_reported: bool = false,
    };

    /// The type as it is written in a program.
    pub fn typeText(checker: *const Checker, id: Type) []const u8 {
        return id.text(checker.type_names.items);
    }

    /// The type in a sentence.
    pub fn described(checker: *const Checker, id: Type) error{OutOfMemory}![]const u8 {
        return id.described(checker.arena, checker.type_names.items);
    }

    // ---- Declarations ----

    /// The types of a function. The `self` of an `init` comes first, although nobody has written it.
    pub fn signature(checker: *Checker, one: declarations.Function) error{OutOfMemory}!Signature {
        var parameters: std.ArrayList(Type) = .empty;
        if (one.hasOwnSelf()) try parameters.append(checker.arena, .declared(one.owner.?));
        for (one.parameters) |parameter| try parameters.append(checker.arena, try checker.valueType(parameter.type));
        if (one.usesObject()) {
            const self = one.parameters[0];
            const own = if (one.part) |part| part.self else null;
            const wanted: Type = own orelse if (checker.declared.all[one.owner.?].kind == .enumeration or one.owner == checker.declared.exception) .enumerated(one.owner.?) else .declared(one.owner.?);
            if (parameters.items[0].withoutStar() != wanted and parameters.items[0] != .broken) {
                try checker.faults.add(.other_type, self.type.at, "`self` is what the method is called on, which is {s}", .{try checker.described(wanted)}, try checker.print("write `self: {s}`", .{checker.typeText(wanted)}));
                parameters.items[0] = .broken;
            }
        }
        const result = if (one.result) |written| try traits.withRoom(checker, written, try arrays.written(checker, written), "a result") else .void;
        const exception = if (one.result) |written| checker.meanings.exceptions.get(written) else null;
        // R17: the object is what an `init` gives, so only the exception is left to be named.
        if (one.kind == .init) if (one.result) |written| if (result != .broken and (result != .void or exception == null)) {
            try checker.faults.add(.wrong_init, written.at, "an `init` gives nothing back except an exception", .{}, "remove the type, or write `FileException!void` with the name of your exception if it can fail");
        };
        if (one.c) |c| return c_functions.signature(checker, c, checker.declared.modules.inLibrary(one.module), parameters.items, result, exception);
        var needed = parameters.items.len;
        var left = one.parameters.len;
        while (left > 0 and one.parameters[left - 1].default != null) : (left -= 1) needed -= 1;
        return .{ .parameters = parameters.items, .result = if (one.kind == .init) .void else result, .exception = exception, .needed = needed };
    }

    /// Checks the defaults of a function. They belong to none of its variables, so they do not need its body.
    pub fn defaults(checker: *Checker, one: declarations.Function, types: Signature) !void {
        for (one.parameters, types.parameters[types.parameters.len - one.parameters.len ..]) |parameter, wanted| {
            const default = parameter.default orelse continue;
            try expressions.expect(checker, default, wanted, "`{s}`", .{parameter.name.text});
            try responsible.alone(checker, default, wanted);
        }
    }

    /// The type that is written for a variable or a parameter. `void` cannot stand there, as it has no value.
    pub fn valueType(checker: *Checker, written: *const tree.Type) !Type {
        const found = try arrays.written(checker, written);
        if (found != .void) return found;
        try checker.faults.add(.other_type, written.at, "`void` is only the result of a function", .{}, "write the type of the value");
        return .broken;
    }

    /// Checks the body of a function, and returns the types of its variables.
    pub fn function(checker: *Checker, one: declarations.Function, names: []const scopes.Variable, types: Signature) ![]Type {
        checker.names = names;
        checker.variables = try checker.arena.alloc(Type, names.len);
        @memset(checker.variables, .broken);
        checker.fixed = try checker.arena.alloc(?Value, names.len);
        @memset(checker.fixed, null);
        @memcpy(checker.variables[0..types.parameters.len], types.parameters);
        checker.holds = try checker.arena.alloc(bool, names.len);
        @memset(checker.holds, false);
        for (types.takes, 0..) |is_taken, parameter| checker.holds[parameter] = is_taken;
        checker.result = types.result;
        checker.exception = types.exception;
        checker.returns = .{};
        checker.has_other_objects = false;
        checker.has_own_self = one.hasOwnSelf();
        checker.owner = one.owner;
        checker.state = .{};
        checker.asked = .empty;
        checker.deferred = .empty;
        const ends = try checker.block(one.body);
        if (!ends and types.result != .void and types.result != .broken) {
            const name = one.name;
            try checker.faults.add(.path_without_value, name.at, "`{s}` can end without a value", .{name.text}, try checker.print("add a `return` with {s}", .{try checker.described(types.result)}));
        }
        return checker.variables;
    }

    /// P1: `main` gives nothing, or an `int` that is the exit status.
    pub fn main(checker: *Checker, id: declarations.FunctionId) !void {
        const result = checker.signatures[id].result;
        if (result == .void or result == .int or result == .broken) return;
        try checker.faults.add(.no_main, checker.declared.functions[id].name.at, "`main` cannot give a `{s}`", .{checker.typeText(result)}, "write `fn main(): void { }` or `fn main(): int { .. }`");
    }

    /// Works out the type and the value of a constant, when it is used for the first time or when its turn has come. Constants
    /// can use each other in any order, so it may be needed long before its line.
    pub fn constant(checker: *Checker, id: declarations.Id) error{OutOfMemory}!Constant {
        const one = &checker.constants[id];
        const declaration = checker.declared.all[id];
        const variable = declaration.kind.constant;
        switch (one.state) {
            .done => return one.*,
            .working => {
                try checker.faults.add(.type_not_known, declaration.name.at, "the value of `{s}` depends on itself", .{declaration.name.text}, "give it a value of its own");
                return .{};
            },
            .new => {},
        }
        one.state = .working;
        const before = checker.faults.items.items.len;
        const wanted = if (variable.type) |written| try checker.valueType(written) else null;
        one.type = try checker.variableType(variable, wanted);
        one.value = expressions.converted(checker, variable.value);
        if (one.value == null and one.type != .broken and checker.faults.items.items.len == before) {
            try checker.faults.add(.not_built, variable.value.at, "a constant outside of functions that is calculated while the program runs", .{}, "");
        }
        one.state = .done;
        return one.*;
    }

    // ---- Statements ----

    /// Checks a block, and says whether the program never gets to what stands behind it, because it always leaves the function or the
    /// round of a loop, or never ends.
    fn block(checker: *Checker, one: tree.Block) error{OutOfMemory}!bool {
        var ends = false;
        const first = checker.deferred.items.len;
        const was_unreachable = checker.is_unreachable;
        defer checker.is_unreachable = was_unreachable;
        for (one.statements) |inner| {
            if (ends and !checker.is_unreachable) {
                const line = checker.source.place(checker.left_at.start).line;
                const help = switch (checker.left_by) {
                    .@"return" => try checker.print("the `return` in line {d} ends the function before it", .{line}),
                    .@"break" => try checker.print("the `break` in line {d} ends the loop before it", .{line}),
                    .@"continue" => try checker.print("the `continue` in line {d} begins the next round before it", .{line}),
                    .loop => try checker.print("the loop in line {d} never ends", .{line}),
                };
                try checker.faults.add(.never_runs, inner.at, "this never runs", .{}, help);
                checker.is_unreachable = true;
            }
            if (try checker.statement(inner)) ends = true;
        }
        try checker.closeBlock(first);
        return ends;
    }

    /// What stands behind `if (..)` and its like, which is a block also without its brackets.
    fn body(checker: *Checker, one: *const tree.Statement) error{OutOfMemory}!bool {
        const first = checker.deferred.items.len;
        const ends = try checker.statement(one);
        try checker.closeBlock(first);
        return ends;
    }

    /// The `defer`s of a block run at its end.
    fn closeBlock(checker: *Checker, first: usize) error{OutOfMemory}!void {
        try checked.runDeferred(checker, first);
        checker.deferred.shrinkRetainingCapacity(first);
    }

    fn statement(checker: *Checker, one: *const tree.Statement) error{OutOfMemory}!bool {
        checker.early.clearRetainingCapacity();
        switch (one.kind) {
            .block => |inner| return checker.block(inner),
            .variable => |*variable| {
                const id = checker.meanings.variables.get(variable).?;
                const wanted = if (variable.type) |written| try checker.valueType(written) else checker.typeInTrait(id);
                checker.variables[id] = try checker.variableType(variable, wanted);
                if (checker.variables[id].isObjectOrMissing()) {
                    checker.holds[id] = calls.makesObject(checker, variable.value);
                    try responsible.named(checker, variable.value);
                }
                if (variable.is_constant) checker.fixed[id] = expressions.converted(checker, variable.value);
            },
            .assignment => |assignment| try checker.assign(one.at, assignment),
            .expression => |value| {
                checker.unneeded = expressions.withoutGroups(value);
                try responsible.nobodyHas(checker, value, try expressions.expression(checker, value, null));
            },
            .delete => |value| try responsible.delete(checker, value),
            // It runs later, but with the names and types of this place.
            .later => |later| {
                // Whether a check still counts when it runs is found out in the steps.
                const before = checker.state;
                const outer = checker.losses;
                if (later.only_after_exception and checker.exception == null and checker.attempt == null) {
                    try checker.faults.add(.never_runs, one.at, "this never runs", .{}, "an `errdefer` runs when the function gives an exception, and this function cannot fail");
                }
                checker.is_deferred = true;
                defer checker.is_deferred = false;
                // The block is being left already, so nothing can go to its `catch` any more.
                const attempt = checker.attempt;
                checker.attempt = null;
                defer checker.attempt = attempt;
                var losses: std.ArrayList(checked.Loss) = .empty;
                checker.losses = &losses;
                _ = try checker.statement(later.action);
                checker.losses = outer;
                checker.state = before;
                // An `errdefer` only runs where nothing comes behind it any more.
                if (!later.only_after_exception) try checker.deferred.appendSlice(checker.arena, losses.items);
            },
            .leave => |way| {
                try checker.leave(way);
                return true;
            },
            .condition => |condition| {
                try expressions.condition(checker, condition.value);
                const ways = checked.ways(checker);
                checker.state = ways.yes;
                const then = try checker.body(condition.then);
                const behind = checker.state;
                checker.state = ways.no;
                const otherwise = if (condition.otherwise) |other| try checker.body(other) else false;
                checker.state = try behind.join(checker.arena, checker.state);
                return then and otherwise;
            },
            .repeat => |*loop| return checker.repeat(one, .{ .repeat = loop }),
            .count => |*loop| {
                if (loop.start) |start| _ = try checker.statement(start);
                return checker.repeat(one, .{ .count = loop });
            },
            .each => |*loop| {
                const id = checker.meanings.counted.get(loop).?;
                checker.variables[id] = if (loop.until) |until| try expressions.range(checker, one.at, loop.from, until) else try arrays.goesThrough(checker, loop.from);
                return checker.repeat(one, .{ .each = loop });
            },
            .choice => |choice| return checker.switchOver(choice),
            .only => |only| return systems.counts(only.target) and try checker.block(only.block),
            .attempt => |*attempt| return checker.attemptBlock(one, attempt.block, attempt.handler),
            else => unreachable,
        }
        return false;
    }

    /// Checks `try { } catch (e) { }` (R7). The `catch` begins with what is known at every call that can fail.
    fn attemptBlock(checker: *Checker, one: *const tree.Statement, inside: tree.Block, handler: tree.Block) error{OutOfMemory}!bool {
        const outer = checker.attempt;
        var attempt: exceptions.Attempt = .{ .first = checker.deferred.items.len };
        checker.attempt = &attempt;
        const before = checker.state;
        const faults = checker.faults.items.items.len;
        const ends = try checker.block(inside);
        checker.attempt = outer;
        const behind = checker.state;
        if (attempt.exception == null and checker.faults.items.items.len == faults) {
            const at: files.Range = .{ .start = one.at.start, .end = one.at.start + 3 };
            try checker.faults.add(.cannot_fail, at, "nothing in this block can fail", .{}, "remove the `try` and the `catch`");
        }
        checker.variables[checker.meanings.attempts.get(one).?] = attempt.exception orelse .broken;
        checker.state = if (attempt.exception == null) before else attempt.state;
        const handler_ends = try checker.block(handler);
        checker.state = try behind.join(checker.arena, checker.state);
        return ends and handler_ends;
    }

    /// Checks a `return`, a `break` or a `continue`, also one behind a `??`. Nothing goes on behind it.
    pub fn leave(checker: *Checker, one: tree.Leave) error{OutOfMemory}!void {
        if (checker.is_deferred) {
            const word = switch (one.kind) {
                .result => "return",
                .stop => "break",
                .next => "continue",
            };
            return checker.faults.add(.misplaced_leave, one.at, "`{s}` does not work in a `defer`, as its block is being left already", .{word}, "write another value in its place");
        }
        checker.leftBy(one.at, switch (one.kind) {
            .result => .@"return",
            .stop => .@"break",
            .next => .@"continue",
        });
        if (one.kind != .result) try checked.runDeferred(checker, checker.first_in_loop);
        switch (one.kind) {
            .result => |result| try checker.leaveWith(one.at, result),
            .stop => switch (checker.around) {
                .loop => {
                    if (!checker.is_unreachable) checker.has_break = true;
                    checker.at_break = try checker.at_break.join(checker.arena, checker.state);
                },
                .nothing => try checker.faults.add(.misplaced_leave, one.at, "there is no loop here that `break` could end", .{}, "remove it"),
                .case => try checker.faults.add(.misplaced_leave, one.at, "`break` does not work in a `case`", .{}, "remove it, as a `case` ends by itself; to end a loop around the `switch`, put it into a function and write `return`"),
            },
            .next => if (checker.is_in_loop) {
                checker.at_next = try checker.at_next.join(checker.arena, checker.state);
            } else try checker.faults.add(.misplaced_leave, one.at, "there is no loop here that `continue` could go on with", .{}, "remove it"),
        }
        checker.state.is_reached = false;
    }

    /// Remembers what the program does last before something that never runs.
    fn leftBy(checker: *Checker, at: files.Range, way: Left) void {
        if (checker.is_unreachable) return;
        checker.left_at = at;
        checker.left_by = way;
    }

    /// C5a: only a condition that is written as `true`. One that is known in another way, such as a constant, may be changed tomorrow.
    pub fn isAlways(value: *const tree.Expression) bool {
        const inner = expressions.withoutGroups(value);
        return inner.kind == .truth and inner.kind.truth;
    }

    /// What is different in the three loops.
    const Loop = union(enum) { repeat: *const tree.While, count: *const tree.ForCount, each: *const tree.ForEach };

    /// Checks a loop from the place to which each round comes back, and says whether it never ends. What was checked in front of it counts in the first
    /// round. If a round ends without it, the check does not hold at the beginning of the next one, and the loop is read again without it.
    fn repeat(checker: *Checker, whole: *const tree.Statement, loop: Loop) error{OutOfMemory}!bool {
        const at_break = checker.at_break;
        const at_next = checker.at_next;
        const first_in_loop = checker.first_in_loop;
        checker.first_in_loop = checker.deferred.items.len;
        defer {
            checker.first_in_loop = first_in_loop;
            checker.at_break = at_break;
            checker.at_next = at_next;
        }
        // A loop around this one can only know less when it is read again, so what was found out before still holds.
        var head = if (checker.heads.get(whole)) |known| try checker.state.join(checker.arena, known) else checker.state;
        const messages_before = checker.faults.items.items.len;
        const returns = checker.returns;
        while (true) {
            checker.state = head;
            checker.at_break = .nowhere;
            checker.at_next = .nowhere;
            const behind, const never_ends = try checker.round(whole.at, loop);
            const next = try head.join(checker.arena, checker.state);
            if (head.isIn(next)) {
                checker.state = try behind.join(checker.arena, checker.at_break);
                return never_ends;
            }
            head = next;
            try checker.heads.put(checker.arena, whole, head);
            checker.faults.items.items.len = messages_before;
            checker.returns = returns;
        }
    }

    /// Checks one round of a loop. It gives what is known where the condition ends the loop, and whether the loop never ends. What is known at the
    /// end of the round is in `state`.
    fn round(checker: *Checker, at: files.Range, loop: Loop) error{OutOfMemory}!struct { checked.State, bool } {
        const value, const inner, const step = switch (loop) {
            .repeat => |one| .{ one.value, one.body, null },
            .count => |one| .{ one.condition, one.body, one.step },
            .each => |one| .{ null, one.body, null },
        };
        var behind: checked.State = if (loop == .each) checker.state else .nowhere;
        var is_endless = loop != .each;
        if (value) |condition| {
            if (loop == .repeat and loop.repeat.name != null) {
                try checker.nextValue(loop.repeat);
                is_endless = false;
            } else {
                try expressions.condition(checker, condition);
                is_endless = isAlways(condition);
            }
            const ways = checked.ways(checker);
            behind = ways.no;
            checker.state = ways.yes;
        }
        const never_ends = try checker.loopBody(at, inner, is_endless);
        checker.state = try checker.state.join(checker.arena, checker.at_next);
        if (step) |after| _ = try checker.statement(after);
        return .{ behind, never_ends };
    }

    /// C5: `while (let x = f())` goes on as long as there is a value, and `x` always has one.
    fn nextValue(checker: *Checker, loop: *const tree.While) !void {
        const found = try checked.declaredType(checker, loop.value);
        if (found != .broken and !found.hasQuestion()) {
            const verb = if (found == .void) "gives" else "is";
            try checker.faults.add(.other_type, loop.value.at, "this loop ends when its value is `undefined`, and this {s} {s}", .{ verb, try checker.described(found) }, "only a type with a `?` can be `undefined`");
        }
        const id = checker.meanings.repeated.get(loop).?;
        checker.holds[id] = calls.makesObject(checker, loop.value);
        // As with a `let`, nothing is handed on (M10).
        checker.variables[id] = if (checker.holds[id]) found.withoutQuestion() else found.bare();
        if (found.isObjectOrMissing()) try responsible.named(checker, loop.value);
    }

    /// Checks the body of a loop, and says whether the loop never ends. `is_endless` means that its condition does not end it.
    fn loopBody(checker: *Checker, at: files.Range, one: *const tree.Statement, is_endless: bool) !bool {
        const around = checker.around;
        const is_in_loop = checker.is_in_loop;
        const has_break = checker.has_break;
        defer {
            checker.around = around;
            checker.is_in_loop = is_in_loop;
            checker.has_break = has_break;
        }
        checker.around = .loop;
        checker.is_in_loop = true;
        checker.has_break = false;
        _ = try checker.body(one);
        if (!is_endless or checker.has_break) return false;
        checker.leftBy(at, .loop);
        return true;
    }

    /// Checks a `switch`, and says whether all its ways lead away.
    fn switchOver(checker: *Checker, one: tree.Switch) !bool {
        const around = checker.around;
        defer checker.around = around;
        checker.around = .case;
        var wanted = try expressions.expression(checker, one.value, null);
        if (wanted.hasQuestion()) {
            try checked.needsValue(checker, one.value, "`switch` needs a value", .{});
            wanted = .broken;
        }
        if (all_exceptions.isAny(checker.declared, wanted)) {
            const some = checker.enums[checker.declared.exception].?.cases;
            const help = if (some.len == 0) "" else try checker.print("ask for one type first, such as `{s} as {s}`", .{ checker.source.slice(one.value.at), some[0].name.text });
            try checker.faults.add(.wrong_operator, one.value.at, "`switch` needs the exact type, and this can be any exception", .{}, help);
            wanted = .broken;
        }
        const enumeration = if (checker.declared.isParameter(wanted)) null else wanted.enumeration();
        // The value of a `case` is written in the program, so a `str` is compared like every other text.
        if (wanted == .str) {
            try expressions.convert(checker, one.value, .str, .string);
            wanted = .string;
        }
        if (wanted != .broken and wanted != .string and enumeration == null and numbers.whole(wanted) == null) {
            const help = if (wanted == .bool) "write an `if`" else "";
            try checker.faults.add(.wrong_operator, one.value.at, "`switch` does not work with {s}", .{try checker.described(wanted)}, help);
            wanted = .broken;
        }
        // For each value, the line of the first `case` that always takes it.
        var taken: std.AutoHashMapUnmanaged(i128, u32) = .empty;
        // A text gets the number of its place in here.
        var numbered: std.StringArrayHashMapUnmanaged(void) = .empty;
        var ends = true;
        // What is known in front of the next `case`, and behind all of them.
        var next = checker.state;
        var behind: checked.State = .nowhere;
        for (one.choices) |case| {
            checker.state = next;
            // What this one takes counts at once for its own values, and for the next ones only if it has no condition (C18a).
            var own: std.AutoHashMapUnmanaged(i128, u32) = .empty;
            for (case.values) |value| {
                const known = (if (enumeration) |id| try enums.caseValue(checker, value, id) else try checker.caseValue(value, wanted, &numbered)) orelse continue;
                if (taken.get(known) orelse own.get(known)) |line| {
                    const text = if (enumeration) |id| checker.enums[id].?.cases[@intCast(known)].name.text else if (wanted == .string) checker.source.slice(value.at) else try checker.print("{d}", .{known});
                    try checker.faults.add(.same_case, value.at, "a `case` with the value {s} is there already", .{text}, try checker.print("the one in line {d} takes it", .{line}));
                    continue;
                }
                try own.put(checker.arena, known, checker.source.place(value.at.start).line);
            }
            if (case.guard) |guard| {
                try expressions.condition(checker, guard);
                const ways = checked.ways(checker);
                next = try next.join(checker.arena, ways.no);
                checker.state = ways.yes;
            } else {
                var all = own.iterator();
                while (all.next()) |entry| try taken.put(checker.arena, entry.key_ptr.*, entry.value_ptr.*);
            }
            if (!try checker.block(case.body)) ends = false;
            behind = try behind.join(checker.arena, checker.state);
        }
        checker.state = next;
        if (one.default) |default| {
            if (!try checker.block(default)) ends = false;
        } else if (enumeration) |id| {
            try enums.allTaken(checker, one.value.at, id, &taken);
            // One of the cases always runs (G4).
            checker.state = .nowhere;
        } else ends = false;
        checker.state = try behind.join(checker.arena, checker.state);
        return ends;
    }

    /// The value of a `case`. Null if there is a message about it.
    fn caseValue(checker: *Checker, value: *const tree.Expression, wanted: Type, numbered: *std.StringArrayHashMapUnmanaged(void)) !?i128 {
        const before = checker.faults.items.items.len;
        try expressions.expect(checker, value, wanted, "this `case`", .{});
        if (checker.faults.items.items.len > before or wanted == .broken) return null;
        if (expressions.converted(checker, value)) |known| return if (known == .text) @intCast((try numbered.getOrPut(checker.arena, known.text)).index) else known.whole;
        // A name without a meaning has its message from the names, and a type that is broken.
        if (checker.expressions.get(value) != .broken) {
            try checker.faults.add(.unknown_case, value.at, "the value of a `case` has to be known while compiling", .{}, if (wanted == .string) "use a written text or a `const`; for anything else, write an `if`" else "use a number or a `const`; for anything else, write an `if`");
        }
        return null;
    }

    /// The type of a variable that is a `Shape` in the trait from which the function comes. Null for all others.
    fn typeInTrait(checker: *const Checker, id: scopes.VariableId) ?Type {
        if (checker.brought == null or !traits.isTrait(checker, checker.as_in_trait[id])) return null;
        return checker.as_in_trait[id];
    }

    /// The type of a variable: the one that is written, or that of its value (P3).
    fn variableType(checker: *Checker, variable: *const tree.Variable, wanted: ?Type) !Type {
        if (wanted) |whole| {
            // N4a: `let x: T = self.value;` only shows the object, as it does without the type (M10).
            const is_parameter = variable.type != null and checker.meanings.parameters.contains(variable.type.?);
            const needed = if (is_parameter and !(try arrays.typeQuietly(checker, variable.value)).hasStar() or is_parameter and !calls.makesObject(checker, variable.value)) whole.withoutStar() else whole;
            try expressions.expect(checker, variable.value, needed, "`{s}`", .{variable.name.text});
            if (!needed.hasStar() and traits.isTrait(checker, needed) and calls.makesObject(checker, variable.value)) {
                try traits.onlyNamed(checker, variable.value, needed);
                return .broken;
            }
            return needed;
        }
        const found = try expressions.expression(checker, variable.value, null);
        // M10: `let b = a;` hands nothing on.
        if (found.hasStar() and !calls.makesObject(checker, variable.value)) return found.withoutStar();
        if (found != .void) return found;
        try checker.faults.add(.other_type, variable.value.at, "this gives no value for `{s}`", .{variable.name.text}, "a function gives a value if its result is written: `fn f(): int`");
        return .broken;
    }

    fn assign(checker: *Checker, at: files.Range, one: tree.Assignment) !void {
        const target = expressions.withoutGroups(one.target);
        // There is a message about an unknown name, but the value can have faults of its own.
        if (target.kind == .name and !checker.meanings.names.contains(target)) return expressions.expect(checker, one.value, .broken, "", .{});
        const can_change = switch (target.kind) {
            .name => try checker.canChange(target, target.at),
            .member => |member| can_change: {
                const of = if (std.mem.eql(u8, member.name.text, "length")) try arrays.typeQuietly(checker, member.of) else Type.void;
                if (of.isText() or arrays.behind(checker, of) != null) {
                    _ = try expressions.expect(checker, one.value, .broken, "", .{});
                    if (of.isText()) return checker.faults.add(.cannot_change, one.target.at, "a text never changes, and neither does its length", .{}, "make a new one with `+`");
                    return checker.faults.add(.cannot_change, one.target.at, "the length of an array never changes", .{}, "it is a part of the type");
                }
                if (!calls.isChain(target)) break :can_change try checker.canChange(calls.root(member.of), one.target.at);
                _ = try expressions.expression(checker, target, null);
                _ = try expressions.expect(checker, one.value, .broken, "", .{});
                return checker.faults.add(.can_be_missing, one.target.at, "nothing can be assigned through `?.`, as there may be no object", .{}, "check with `if` that the object is there, and write `.`");
            },
            .element => |element| can_change: {
                const of = try arrays.typeQuietly(checker, element.of);
                if (arrays.behind(checker, of) != null) break :can_change try checker.canChange(calls.root(target), one.target.at);
                _ = try expressions.expression(checker, target, null);
                _ = try expressions.expect(checker, one.value, .broken, "", .{});
                if (of.isText() and !of.hasQuestion()) try checker.faults.add(.cannot_change, one.target.at, "a text never changes", .{}, "make a new one with `+`");
                return;
            },
            else => {
                _ = try expressions.expression(checker, one.target, null);
                _ = try expressions.expression(checker, one.value, null);
                return checker.faults.add(.cannot_change, one.target.at, "only a variable or a field can get a value", .{}, "put its name in front of the `=`");
            },
        };
        // `a = b` asks what the variable can hold, and `a += b` for the value that it has.
        const needed = if (!can_change) .broken else if (one.sign == .@"=") try checked.declaredType(checker, one.target) else try expressions.expression(checker, one.target, null);
        if (can_change and target.kind == .member) try structs.onlyRead(checker, target);
        const name = checker.source.slice(target.at);
        // `a = b` is the one sign that calculates nothing.
        if (one.sign == .@"=" or !can_change) {
            try expressions.expect(checker, one.value, needed, "`{s}`", .{name});
            if (needed.isObjectOrMissing()) try checker.giveObject(target, one.value);
            return checked.given(checker, target, needed, one.value);
        }
        try expressions.change(checker, at, one, needed);
    }

    /// Whether something can get another value, and a message if not. `root` is the variable to which it belongs: a `const` protects all of
    /// its object (V9, V11). If it is no variable, it is an object without a name, which nothing protects.
    fn canChange(checker: *Checker, root: *const tree.Expression, at: files.Range) !bool {
        if (root.kind != .name) return true;
        // An unknown name has a message, and a type has one as soon as its field is looked up.
        const meaning = checker.meanings.names.get(root) orelse return true;
        const name = root.kind.name;
        const is_whole = at.start == root.at.start and at.end == root.at.end;
        switch (meaning) {
            .variable => |id| {
                const in_loop = checker.names[id].in_loop;
                if (in_loop == .element and is_whole) {
                    try checker.faults.add(.cannot_change, at, "the loop gives `{s}` its values, and nothing else can change it", .{name}, "to change the array itself, write `for (i in 0..a.length)` and `a[i] = ..`");
                } else if (in_loop == .counter and is_whole) {
                    try checker.faults.add(.cannot_change, at, "the loop counts `{s}`, and nothing else can change it", .{name}, "for steps of another size, write `for (let i = 0; i < 10; i += 2)`");
                } else if (checker.names[id].is_constant and in_loop == .no) {
                    const help = if (is_whole) "use `let` for a variable that changes" else "a `const` protects the whole object; use `let` if it changes";
                    try checker.faults.add(.cannot_change, at, "`{s}` is a constant", .{name}, help);
                } else return true;
            },
            .declaration => |id| {
                if (checker.declared.all[id].kind != .constant) return true;
                try checker.faults.add(.cannot_change, at, "`{s}` is a constant", .{name}, "a variable outside of functions never changes; use `let` in a function");
            },
        }
        return false;
    }

    /// Checks `a = object`, for a variable or a field without a `*`.
    fn giveObject(checker: *Checker, target: *const tree.Expression, value: *const tree.Expression) !void {
        if (target.kind == .element) return calls.keep(checker, value, "an array");
        if (target.kind == .member) return calls.keep(checker, value, try checker.print("`{s}`", .{target.kind.member.name.text}));
        const id = checker.variableBehind(target).?;
        if (id == 0 and checker.has_own_self) {
            return checker.faults.add(.cannot_change, target.at, "`self` is the object that is made or ended here", .{}, "change its fields");
        }
        try responsible.another(checker, id, value);
    }

    /// The variable that a name means, or null if it means something else.
    pub fn variableBehind(checker: *const Checker, name: *const tree.Expression) ?scopes.VariableId {
        const meaning = checker.meanings.names.get(name) orelse return null;
        return if (meaning == .variable) meaning.variable else null;
    }

    /// Checks what a `return` gives. In a function that can fail, this can be an exception as well (F1a).
    pub fn leaveWith(checker: *Checker, at: files.Range, result: ?*const tree.Expression) error{OutOfMemory}!void {
        if (result) |value| {
            if (try exceptions.given(checker, value)) return;
            if (checker.result != .void) {
                try generics.noteHandedOn(checker, value);
                try expressions.expect(checker, value, checker.result, "the result", .{});
                if (checker.result.isObjectOrMissing()) try checker.returnObject(at, value);
                return;
            }
            // `return show();` is right if `show` gives nothing either.
            if (fits(try expressions.expression(checker, value, null), .void) == .same) return;
            return checker.faults.add(.other_type, value.at, "this function gives nothing back", .{}, "write `return;`, or the type of the result behind the parameters");
        }
        if (checker.result == .void or checker.result == .broken) return;
        try checker.faults.add(.other_type, at, "this `return` has no value", .{}, try checker.print("write {s} behind it", .{try checker.described(checker.result)}));
    }

    /// Looks at an object that a function returns: whether it is new or a part of an argument, as with every other `return` (M12b), and whether it is
    /// always the one of the same variable.
    fn returnObject(checker: *Checker, at: files.Range, value: *const tree.Expression) !void {
        if (checker.expressions.get(value) == .broken) return;
        const returns = &checker.returns;
        const inner = expressions.withoutGroups(value);
        const variable = if (inner.kind == .name) checker.variableBehind(inner) else null;
        const holds = variable != null and checker.holds[variable.?];
        const makes = holds or calls.makesObject(checker, value);
        if (!makes) try responsible.named(checker, value);
        // `undefined` can stand beside both.
        if (holds or calls.origin(checker, value) != .nothing) try checker.sameKind(at, value, makes);
        if (holds) {
            const id = variable.?;
            // A `return` in front of the declaration does not matter, as the object does not exist there.
            const is_only = returns.variable == null or returns.variable == id;
            // A `User` lies in another way in a `?User`.
            const is_same = checker.variables[id] == checker.result;
            // A parameter lies where the caller has put it, and its object has to move from there to the place of the result.
            const is_parameter = id < checker.signatures[checker.function_id.?].parameters.len;
            if (!is_only or !is_same or is_parameter or returns.other > checker.names[id].name.at.start) returns.is_mixed = true;
            returns.variable = id;
            return;
        }
        returns.other = at.start;
        if (returns.variable != null) returns.is_mixed = true;
    }

    /// Reports a `return` that gives a part of an argument while another one gives a new object (E0515).
    fn sameKind(checker: *Checker, at: files.Range, value: *const tree.Expression, makes: bool) !void {
        const returns = &checker.returns;
        // A function that mixes them itself has the message.
        if (checker.calls.get(expressions.withoutGroups(value))) |called| switch (called) {
            .function, .method => |id| if (checker.results[id].isMixed()) return,
            .init, .copy, .case, .given, .own, .from_c, .log => {},
        };
        const first = returns.first orelse {
            returns.first = .{ .makes = makes, .at = at };
            return;
        };
        if (first.makes == makes or returns.is_reported) return;
        returns.is_reported = true;
        const line = checker.source.place(first.at.start).line;
        if (makes) {
            try checker.faults.add(.new_and_old, value.at, "this gives a new object, and the `return` in line {d} one that exists", .{line}, "write `.copy()` behind the one that exists, or make two functions");
        } else {
            try checker.faults.add(.new_and_old, value.at, "this gives an object that exists, and the `return` in line {d} a new one", .{line}, "write `.copy()` behind it, or make two functions");
        }
    }

    pub fn print(checker: *Checker, comptime text: []const u8, values: anytype) ![]const u8 {
        return std.fmt.allocPrint(checker.arena, text, values);
    }
};

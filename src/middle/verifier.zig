//! Checks the steps themselves, before machine code is made of them.
//!
//! The checks in front of it find what is wrong with a program. The verifier knows neither the source nor the specification, and what it finds
//! is always a fault of the compiler (E0903). It asks only what has to be true for any steps: do all numbers lead to something, are the types on
//! both sides the same, does everything have a value before it is used, and does every object end exactly once? Without it, such a fault would become a program that
//! calculates something wrong, and nobody would know where to look.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const constants = @import("../types/constants.zig");
const numbers = @import("../types/numbers.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const walk = @import("walk.zig");
const ways = @import("verifier_ways.zig");
const printer = @import("printer.zig");

/// The first thing that is wrong.
pub const Fault = struct {
    function: []const u8,
    block: steps.BlockId = 0,
    /// The place in the source, if a step is wrong.
    at: ?files.Range = null,
    /// The step as `--steps` prints it. Empty if it is the end of a block, or if the step cannot be printed because its numbers lead nowhere.
    step: []const u8 = "",
    what: []const u8,

    /// Writes the message for the person who should report it.
    pub fn write(fault: Fault, source: files.Sources, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll("error E0903: a fault in the compiler, please report it with the program\n");
        if (fault.at) |at| try out.print("  {s}:{d}, ", .{ source.at(at.start).name, source.place(at.start).line }) else try out.writeAll("  ");
        try out.print("in `{s}`, block b{d}: {s}\n", .{ fault.function, fault.block, fault.what });
        if (fault.step.len > 0) try out.print("  {s}\n", .{fault.step});
    }
};

pub const Error = error{ OutOfMemory, Broken };

/// Looks at every function and gives the first fault, or null if all is well.
pub fn check(arena: std.mem.Allocator, program: steps.Program) error{OutOfMemory}!?Fault {
    const sizes = try arena.alloc(?u32, program.structs.len);
    @memset(sizes, null);
    // What is only needed for one function goes away with it.
    var memory: std.heap.ArenaAllocator = .init(arena);
    defer memory.deinit();
    if (program.used == 0 or program.used > program.functions.len) return .{ .function = "main", .what = "the program does not have the functions that it uses" };
    // A call relies on what the other function says about itself, so this comes first for all of them.
    for ([_]bool{ false, true }) |with_content| for (program.functions, 0..) |function, id| {
        _ = memory.reset(.retain_capacity);
        var verifier: Verifier = .{ .arena = memory.allocator(), .program = program, .in = function, .is_main = id == 0, .is_used = id < program.used, .sizes = sizes, .fault = .{ .function = function.name, .what = "" } };
        const result = if (with_content) verifier.content() else verifier.variablesExist();
        result catch |wrong| switch (wrong) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Broken => {
                if (verifier.shown) |step| {
                    var text: std.Io.Writer.Allocating = .init(arena);
                    printer.step(&text.writer, program, function, step) catch return error.OutOfMemory;
                    verifier.fault.step = text.written();
                }
                return verifier.fault;
            },
        };
    };
    return null;
}

/// What is known while one function is looked at. `verifier_ways.zig` works with it as well.
pub const Verifier = struct {
    arena: std.mem.Allocator,
    program: steps.Program,
    in: steps.Function,
    /// Whether the system calls it.
    is_main: bool,
    /// Whether the function goes into the finished program.
    is_used: bool,
    /// For each struct, how many plain values are in it, also in its inner structs. Null if nobody has asked yet.
    sizes: []?u32,
    fault: Fault,
    /// The step that is looked at, once all its numbers are known to be right.
    shown: ?steps.Step = null,
    roles: []ways.Role = &.{},
    /// Where the facts of each variable begin. A name has one, that it can still be a name for nothing. A room has a second one, that its object
    /// can still be unfinished.
    bases: []usize = &.{},
    rooms: std.ArrayList(steps.VariableId) = .empty,
    /// For each variable with a text, those that can look at it, and the ones that can look at a text in a field.
    looks: []std.ArrayList(steps.VariableId) = &.{},
    in_fields: std.ArrayList(steps.VariableId) = .empty,
    /// The variables whose objects have to end before the function does.
    ending: std.ArrayList(steps.VariableId) = .empty,

    /// Checks the blocks of the function.
    fn content(verifier: *Verifier) Error!void {
        const in = verifier.in;
        if (in.c != null) return if (in.blocks.len > 0) verifier.wrong("a C function has blocks");
        if (in.through != null) return if (in.blocks.len > 0) verifier.wrong("a function of a trait has blocks");
        if (in.is_promised) return if (in.blocks.len > 0 or verifier.is_used) verifier.wrong("a function of a type parameter is in the program") else {};
        if (in.blocks.len == 0) return verifier.wrong("there is no block");
        // Everything else relies on the numbers.
        for (in.blocks, 0..) |block, id| {
            verifier.fault.block = @intCast(id);
            for (block.steps) |one| {
                verifier.fault.at = one.at;
                try verifier.stepExists(one);
            }
            verifier.fault.at = null;
            try verifier.endExists(block.end);
        }
        try ways.findRoles(verifier);
        for (in.blocks, 0..) |block, id| {
            verifier.fault.block = @intCast(id);
            for (block.steps) |one| {
                verifier.show(one);
                try verifier.stepFits(one);
            }
            verifier.hide();
            try verifier.endFits(block.end);
            for (block.steps, 1..) |one, count| {
                const can_fail = one.kind == .call and one.kind.call.exception != null;
                if (can_fail and (count < block.steps.len or block.end != .failed)) return verifier.wrong("nobody asks whether a call has failed");
                if (count == block.steps.len and block.end == .failed and !can_fail) return verifier.wrong("there is no call that could have failed");
            }
            if (block.end == .failed and block.steps.len == 0) return verifier.wrong("there is no call that could have failed");
        }
        try ways.follow(verifier);
    }

    pub fn wrong(verifier: *Verifier, what: []const u8) Error {
        verifier.fault.what = what;
        return error.Broken;
    }

    /// Remembers which step is looked at. It is printed only if something is wrong with it.
    pub fn show(verifier: *Verifier, one: steps.Step) void {
        verifier.fault.at = one.at;
        verifier.shown = one;
    }

    pub fn hide(verifier: *Verifier) void {
        verifier.fault.at = null;
        verifier.shown = null;
    }

    // ---- Whether everything exists ----

    /// Checks what the function says about itself: its variables, its parameters and its result.
    fn variablesExist(verifier: *Verifier) Error!void {
        const in = verifier.in;
        if (in.parameter_count > in.variables.len) return verifier.wrong("a parameter is no variable");
        for (in.variables, 0..) |variable, id| {
            if (!verifier.typeExists(variable.type)) return verifier.wrong("a variable has no type");
            if (variable.is_name and !variable.type.isObjectOrMissing()) return verifier.wrong("a plain value has a second name");
            if (id < in.parameter_count and verifier.has(@intCast(id))) return verifier.wrong("a parameter has a text of its own");
            if (id < in.parameter_count and variable.type.isObjectOrMissing() and !variable.is_name and !variable.is_taken) return verifier.wrong("a parameter has an object of its own");
            if (variable.is_taken and (id >= in.parameter_count or !variable.type.isObjectOrMissing() or variable.is_name)) return verifier.wrong("a function keeps something that is no object of the caller");
        }
        if (in.makes) |id| {
            if (in.parameter_count == 0 or in.variables[0].type != Type.declared(id)) return verifier.wrong("an `init` has no object");
            if (in.result != null) return verifier.wrong("an `init` has a result");
        }
        if (in.through) |position| {
            if (in.parameter_count == 0 or !verifier.program.isTrait(in.variables[0].type)) return verifier.wrong("a function of a trait has no object");
            try verifier.tablesFit(position);
        }
        if (in.result) |id| {
            if (id < in.parameter_count or id >= in.variables.len) return verifier.wrong("the result is no variable of the function");
            if (in.variables[id].only_looks) return verifier.wrong("the result only looks at a text");
        }
        if (in.exception) |id| {
            if (id < in.parameter_count or id >= in.variables.len or id == in.result) return verifier.wrong("the exception is no variable of the function");
            if (in.variables[id].type.enumeration() == null) return verifier.wrong("the exception has another type");
        }
        if (in.c != null) {
            const is_given = in.result != null and in.variables[in.result.?].type.bare().isObject();
            if (in.exception != null or in.makes != null or is_given or verifier.is_main) return verifier.wrong("no C function can be like this");
        }
        if (verifier.is_main) {
            const is_right = in.parameter_count == 0 and verifier.canShow(in.exception) and (in.result == null or in.variables[in.result.?].type == .int);
            if (!is_right) return verifier.wrong("the system cannot call this `main`");
        }
    }

    /// Whether each function that a call through a trait can lead to exists, and takes and gives the same.
    fn tablesFit(verifier: *Verifier, position: u32) Error!void {
        const in = verifier.in;
        for (verifier.program.tables) |table| {
            if (Type.declared(table.trait) != in.variables[0].type.bare()) continue;
            if (position >= table.functions.len or table.functions[position] >= verifier.program.functions.len) return verifier.wrong("a function is missing in a table");
            const target = verifier.program.functions[table.functions[position]];
            var is_right = target.parameter_count == in.parameter_count and target.variables.len >= in.parameter_count and target.variables[0].type.bare() == Type.declared(table.structure) and target.variables[0].type.hasStar() == in.variables[0].type.hasStar();
            if (is_right) for (in.variables[1..in.parameter_count], target.variables[1..in.parameter_count]) |a, b| {
                if (a.type != b.type or a.is_taken != b.is_taken) is_right = false;
            };
            for ([_]?steps.VariableId{ in.result, in.exception }, [_]?steps.VariableId{ target.result, target.exception }) |a, b| {
                // The other function may not have had its turn yet, so its numbers can still be wrong, and so can those of this one.
                if ((a == null) != (b == null)) is_right = false else if (a) |own| {
                    if (own >= in.variables.len or b.? >= target.variables.len or in.variables[own].type != target.variables[b.?].type) is_right = false;
                }
            }
            if (table.is_used and table.functions[position] >= verifier.program.used) return verifier.wrong("a table leads to a function that is not in the program");
            if (!is_right) return verifier.wrong("a function in a table takes or gives something else than its trait says");
        }
    }

    /// Whether the program has the `message` of the exception that `main` can give, and none if it cannot fail.
    fn canShow(verifier: *const Verifier, exception: ?steps.VariableId) bool {
        const id = exception orelse return verifier.program.message == null;
        const number = verifier.program.message orelse return false;
        if (number >= verifier.program.used) return false;
        const message = verifier.program.functions[number];
        if (message.parameter_count != 1 or message.exception != null) return false;
        const result = message.result orelse return false;
        return message.variables[0].type == verifier.in.variables[id].type and message.variables[result].type == .string;
    }

    fn typeExists(verifier: *const Verifier, whole: Type) bool {
        const id = whole.bare();
        if (id.declaration()) |number| return number < verifier.program.structs.len and verifier.program.structs[number] != null;
        if (id.enumeration()) |number| return number < verifier.program.enums.len and verifier.program.enums[number] != null;
        return id == .bool or id.isText() or id == .ptr or numbers.isNumber(id);
    }

    fn stepExists(verifier: *Verifier, whole: steps.Step) Error!void {
        if (steps.placeIn(whole)) |place| if (place.index) |index| try verifier.operandExists(index);
        switch (whole.kind) {
            .assign => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.value);
            },
            .between => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.left);
                try verifier.operandExists(one.right);
            },
            .combined => |one| {
                try verifier.variableExists(one.to);
                for ([_]steps.Operand{ one.a, one.b, one.c }) |operand| try verifier.operandExists(operand);
            },
            .count => |one| try verifier.variableExists(one.to),
            .before => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.value);
            },
            .fit => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.value);
            },
            .cast => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.value);
            },
            .read => |one| {
                try verifier.variableExists(one.to);
                try verifier.placeExists(one.from);
            },
            .has => |one| {
                try verifier.variableExists(one.to);
                try verifier.placeExists(one.from);
            },
            .value => |one| {
                try verifier.variableExists(one.to);
                try verifier.placeExists(one.from);
            },
            .set => |one| {
                try verifier.placeExists(one.to);
                try verifier.operandExists(one.value);
            },
            .name => |one| {
                try verifier.variableExists(one.to);
                try verifier.placeExists(one.from);
            },
            .room => |one| {
                try verifier.variableExists(one.to);
                try verifier.placeExists(one.in);
            },
            .full => |one| try verifier.placeExists(one),
            .new => |one| try verifier.variableExists(one.to),
            .move => |one| {
                try verifier.placeExists(one.to);
                try verifier.variableExists(one.from);
            },
            .replace => |one| {
                try verifier.placeExists(one.to);
                try verifier.variableExists(one.from);
                try verifier.endExistsFor(verifier.typeAt(one.to));
            },
            .end => |id| {
                try verifier.variableExists(id);
                try verifier.endExistsFor(verifier.in.variables[id].type);
            },
            .end_in => |field| {
                try verifier.placeExists(field);
                try verifier.endExistsFor(verifier.typeAt(field));
            },
            .template => |one| {
                try verifier.variableExists(one.to);
                for (one.parts) |part| try verifier.operandExists(part);
            },
            .print => |one| for (one.parts) |part| try verifier.operandExists(part),
            .list => |one| {
                try verifier.variableExists(one.to);
                for (one.values) |inner| try verifier.operandExists(inner);
            },
            .fill => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.value);
            },
            .end_first => |one| {
                try verifier.variableExists(one.of);
                try verifier.variableExists(one.count);
                try verifier.endExistsFor(verifier.in.variables[one.of].type);
            },
            .blank => |field| try verifier.placeExists(field),
            .drop, .free => |id| try verifier.variableExists(id),
            .address => |one| {
                try verifier.variableExists(one.to);
                try verifier.variableExists(one.of);
            },
            .at_address => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.address);
            },
            .length => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.of);
            },
            .byte => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.of);
                try verifier.operandExists(one.position);
            },
            .text_at => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.address);
            },
            .note => {},
            .end_trace => {},
            .trace => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.of);
            },
            .copy => |one| {
                try verifier.variableExists(one.to);
                try verifier.variableExists(one.from);
            },
            .call => |one| {
                if (one.to) |to| try verifier.variableExists(to);
                if (one.function >= verifier.program.functions.len) return verifier.wrong("a call leads to no function");
                if (verifier.is_used and one.function >= verifier.program.used) return verifier.wrong("a call leads to a function that is not in the program");
                for (one.arguments) |argument| try verifier.operandExists(argument);
                if (one.exception) |id| try verifier.variableExists(id);
            },
            .pack => |one| {
                try verifier.variableExists(one.to);
                for (one.values) |inner| try verifier.operandExists(inner);
                try verifier.caseExists(one.to, one.case, null);
            },
            .which => |one| {
                try verifier.variableExists(one.to);
                try verifier.operandExists(one.value);
            },
            .unpack => |one| {
                try verifier.variableExists(one.to);
                try verifier.variableExists(one.from);
                try verifier.caseExists(one.from, one.case, one.position);
            },
        }
    }

    /// Whether the type of a variable has a case, and a value at a position in it.
    fn caseExists(verifier: *Verifier, id: steps.VariableId, number: u32, position: ?u32) Error!void {
        const enumeration = verifier.in.variables[id].type.enumeration() orelse return verifier.wrong("only an enum has cases");
        const cases = verifier.program.enums[enumeration].?.cases;
        if (number >= cases.len or position != null and position.? >= cases[number].carries.len) return verifier.wrong("a case does not exist");
    }

    /// What ends an object calls its `deinit` and those of its fields, which have to be functions of the program.
    fn endExistsFor(verifier: *Verifier, kind: Type) Error!void {
        const count = verifier.program.structs.len;
        const seen = try verifier.arena.alloc(bool, count);
        @memset(seen, false);
        var waiting: std.ArrayList(Type) = .empty;
        try waiting.append(verifier.arena, kind);
        while (waiting.pop()) |one| {
            const id = one.bare().declaration() orelse continue;
            if (seen[id]) continue;
            seen[id] = true;
            const structure = verifier.program.structs[id].?;
            for (structure.fields) |field| try waiting.append(verifier.arena, field.type);
            const deinit = structure.deinit orelse continue;
            if (deinit >= verifier.program.functions.len or verifier.is_used and deinit >= verifier.program.used) return verifier.wrong("a `deinit` is not in the program");
            const target = verifier.program.functions[deinit];
            const fits = target.parameter_count == 1 and target.result == null and target.makes == null and target.variables[0].type == Type.declared(id);
            if (!fits) return verifier.wrong("a `deinit` does not fit its object");
        }
    }

    fn endExists(verifier: *Verifier, way: steps.End) Error!void {
        var n: usize = 0;
        while (walk.next(way, n)) |to| : (n += 1) {
            if (to >= verifier.in.blocks.len) return verifier.wrong("a way leads to no block");
        }
        switch (way) {
            .@"return", .fail, .goto, .failed => {},
            .branch => |one| try verifier.operandExists(one.condition),
            .choose => |one| {
                try verifier.operandExists(one.value);
                for (one.cases) |case| try verifier.operandExists(case.value);
            },
        }
    }

    fn variableExists(verifier: *Verifier, id: steps.VariableId) Error!void {
        if (id >= verifier.in.variables.len) return verifier.wrong("a variable does not exist");
    }

    /// A known value also has to be one of its type.
    fn operandExists(verifier: *Verifier, operand: steps.Operand) Error!void {
        const known = switch (operand) {
            .copy, .move => |id| return verifier.variableExists(id),
            .known => |known| known,
        };
        const kind = known.type.withoutQuestion();
        const is_right = switch (known.value) {
            .whole => |value| if (numbers.whole(kind)) |form| value >= numbers.smallest(form) and value <= numbers.largest(form) else false,
            .real => numbers.isReal(kind),
            .decimal => kind == .decimal,
            .truth => kind == .bool,
            .missing => known.type.hasQuestion(),
            .case => |number| if (kind.enumeration()) |id| cases: {
                const cases = verifier.program.enums[id].?.cases;
                break :cases number < cases.len and cases[number].carries.len == 0;
            } else false,
            .text => kind.isText(),
            .function => |id| kind == .ptr and id < verifier.program.functions.len and (!verifier.is_used or id < verifier.program.used) and verifier.program.functions[id].c == null,
        };
        if (!is_right) return verifier.wrong("a known value does not belong to its type");
    }

    fn placeExists(verifier: *Verifier, place: steps.Place) Error!void {
        try verifier.variableExists(place.of);
        var kind = verifier.in.variables[place.of].type;
        for (place.path) |position| {
            const id = kind.bare().declaration() orelse return verifier.wrong("a plain value has no fields");
            const fields = verifier.program.structs[id].?.fields;
            if (position >= fields.len) return verifier.wrong("a field does not exist");
            kind = fields[position].type;
        }
        try verifier.indexExists(place);
    }

    /// The last field on the way to an element is that of an array, and only that one.
    fn indexExists(verifier: *Verifier, place: steps.Place) Error!void {
        var kind = verifier.in.variables[place.of].type;
        for (place.path, 1..) |position, count| {
            const structure = verifier.program.structs[kind.bare().declaration().?].?;
            const has_index = count == place.path.len and place.index != null;
            if ((structure.length != null) != has_index) return verifier.wrong("nobody knows which element of an array is meant");
            if (has_index) if (place.index.? == .known) {
                const value = place.index.?.known.value;
                if (value != .whole or value.whole < 0 or value.whole >= structure.length.?) return verifier.wrong("an element does not exist");
            };
            kind = structure.fields[position].type;
        }
        if (place.path.len == 0 and place.index != null) return verifier.wrong("nobody knows which element of an array is meant");
    }

    // ---- Whether the types fit ----

    pub fn typeAt(verifier: *const Verifier, place: steps.Place) Type {
        var kind = verifier.in.variables[place.of].type;
        for (place.path) |position| kind = verifier.program.structs[kind.bare().declaration().?].?.fields[position].type;
        return kind;
    }

    pub fn typeIn(verifier: *const Verifier, operand: steps.Operand) Type {
        return operand.kind(verifier.in.variables);
    }

    /// A plain step only works with numbers and `bool`.
    fn same(verifier: *Verifier, a: Type, b: Type) Error!void {
        if (a != b) return verifier.wrong("the types are not the same");
        if (a.bare().isObject()) return verifier.wrong("an object is used like a number");
    }

    /// `missing.zig` has made sure that a `User` comes out of a `?User` only where it is there, so only the structs are compared.
    fn sameObject(verifier: *Verifier, a: Type, b: Type) Error!void {
        if (!verifier.program.isSameObject(a, b)) return verifier.wrong("the types are not the same");
        if (!a.isObjectOrMissing()) return verifier.wrong("a number is used like an object");
    }

    /// Whether what has the type `from` can go as it is to where a `to` is wanted: the addresses of a `*User` and of a `?*User` look the same.
    fn goesAsItIs(to: Type, from: Type) bool {
        return to == from or to.bare().isObject() and to.bare() == from.bare() and to.hasStar() == from.hasStar();
    }

    /// The only known value of an object is that there is none.
    pub fn isNothing(operand: steps.Operand) bool {
        return operand == .known and operand.known.value == .missing and operand.known.type.bare().isObject();
    }

    fn stepFits(verifier: *Verifier, whole: steps.Step) Error!void {
        try verifier.textsFit(whole);
        const variables = verifier.in.variables;
        if (steps.placeIn(whole)) |place| if (place.index) |index| if (index == .move or numbers.whole(verifier.typeIn(index)) == null or index == .known and index.known.type != .int) return verifier.wrong("a position is no whole number");
        switch (whole.kind) {
            .assign => |one| if (isNothing(one.value)) {
                if (variables[one.to].type != one.value.known.type) return verifier.wrong("the types are not the same");
            } else try verifier.same(variables[one.to].type, verifier.typeIn(one.value)),
            .between => |one| try verifier.betweenFits(variables[one.to].type, one.sign, verifier.typeIn(one.left), verifier.typeIn(one.right)),
            .combined => |one| {
                const kind = variables[one.to].type;
                for ([_]steps.Operand{ one.a, one.b, one.c }) |operand| try verifier.same(kind, verifier.typeIn(operand));
                if (!numbers.isReal(kind) or one.sign != .@"+" and one.sign != .@"-") return verifier.wrong("this calculation does not exist for its type");
            },
            .count => |one| if (numbers.whole(variables[one.to].type) == null) return verifier.wrong("this calculation does not exist for its type"),
            .before => |one| {
                const kind = variables[one.to].type;
                try verifier.same(kind, verifier.typeIn(one.value));
                const form = numbers.whole(kind);
                const exists = switch (one.sign) {
                    .@"-" => numbers.isReal(kind) or kind == .decimal or form != null and form.?.has_sign,
                    .@"!" => kind == .bool,
                    .@"~" => form != null,
                    // These have steps of their own.
                    .@"try", .await, .spawn => false,
                };
                if (!exists) return verifier.wrong("this calculation does not exist for its type");
            },
            .fit => |one| {
                const to = variables[one.to].type;
                const from = verifier.typeIn(one.value);
                const inner = to.withoutQuestion();
                const is_right = numbers.isNumber(inner) and numbers.isNumber(from) and numbers.holds(inner, from) or (inner == from or inner == .string and from == .str) and !from.bare().isObject();
                if (!is_right or to == from) return verifier.wrong("a `fit` cannot do this conversion");
            },
            .cast => |one| {
                const to = variables[one.to].type;
                const from = verifier.typeIn(one.value);
                const is_right = numbers.isNumber(to) and numbers.isNumber(from) or to == .bool and from == .bool;
                if (!is_right) return verifier.wrong("an `as` cannot do this conversion");
            },
            .read => |one| try verifier.same(variables[one.to].type, verifier.typeAt(one.from)),
            .has => |one| {
                if (variables[one.to].type != .bool) return verifier.wrong("the types are not the same");
                if (!verifier.typeAt(one.from).hasQuestion()) return verifier.wrong("this value can never be missing");
            },
            .value => |one| {
                const from = verifier.typeAt(one.from);
                if (!from.hasQuestion()) return verifier.wrong("this value can never be missing");
                try verifier.same(variables[one.to].type, from.withoutQuestion());
                if (one.takes_all and (one.from.path.len > 0 or !verifier.has(one.from.of) or !verifier.has(one.to))) return verifier.wrong("a text is taken from somebody who has none");
            },
            .set => |one| {
                if (one.to.path.len == 0) return verifier.wrong("a `set` has no field");
                if (isNothing(one.value)) {
                    if (verifier.typeAt(one.to) != one.value.known.type) return verifier.wrong("the types are not the same");
                } else try verifier.same(verifier.typeAt(one.to), verifier.typeIn(one.value));
            },
            .name => |one| {
                const from = verifier.typeAt(one.from).withoutStar();
                try verifier.sameObject(variables[one.to].type, from);
                if (verifier.program.isTrait(from) and from.bare() != variables[one.to].type.bare() and !variables[one.to].type.hasQuestion()) return verifier.wrong("nobody knows whether an object of a trait has this type");
            },
            .room => |one| {
                const in = verifier.typeAt(one.in);
                if (in.hasStar() or variables[one.to].type.hasQuestion()) return verifier.wrong("an object is made in the place of an address");
                try verifier.sameObject(variables[one.to].type, in);
            },
            .full => |one| if (!(if (one.path.len == 0) verifier.typeAt(one).withoutStar() else verifier.typeAt(one)).isObjectOrMissing()) return verifier.wrong("a number is used like an object"),
            .new => |one| if (!variables[one.to].type.hasStar()) return verifier.wrong("there is no `*` for a new object"),
            .move => |one| try verifier.moveFits(one.to, one.from),
            .replace => |one| try verifier.moveFits(one.to, one.from),
            .end => |id| if (verifier.roles[id] != .holds or !variables[id].type.bare().isObject() and !verifier.has(id)) return verifier.wrong("a variable without an object of its own ends"),
            .end_in => |field| {
                if (verifier.in.makes == null or field.of != 0 or field.path.len != 1) return verifier.wrong("only an `init` ends the fields of its object");
                const kind = verifier.typeAt(field);
                if (!kind.bare().isObject() and !verifier.program.hasText(kind)) return verifier.wrong("a number is used like an object");
            },
            .template => |one| {
                if (variables[one.to].type != .string or one.parts.len == 0) return verifier.wrong("a template gives something else than a text");
                for (one.parts) |part| try verifier.isShown(part);
            },
            .print => |one| for (one.parts) |part| try verifier.isShown(part),
            .list => |one| {
                const structure = try verifier.newArray(one.to);
                if (one.values.len != structure.length.?) return verifier.wrong("an array gets another number of values than it has elements");
                const element = structure.fields[0].type;
                for (one.values) |inner| if (element.bare().isObject()) {
                    if (inner != .move) return verifier.wrong("a name gives an object away");
                    try verifier.objectFits(element, inner.move);
                    if (inner.move == one.to) return verifier.wrong("an object goes to itself");
                } else try verifier.same(element, verifier.typeIn(inner));
            },
            .fill => |one| {
                const structure = try verifier.newArray(one.to);
                try verifier.same(structure.fields[0].type, verifier.typeIn(one.value));
                if (one.value == .move) return verifier.wrong("a text goes to nobody");
            },
            .end_first => |one| {
                const structure = try verifier.newArray(one.of);
                if (!verifier.needsEnd(structure.fields[0].type) or variables[one.count].type != .int) return verifier.wrong("a variable without an object of its own ends");
            },
            .blank => |field| {
                if (verifier.in.makes == null or field.of != 0 or field.path.len != 1) return verifier.wrong("only an `init` begins with an empty field");
                if (!verifier.hasOnlyTexts(verifier.typeAt(field))) return verifier.wrong("only a text can be empty from the beginning");
            },
            .free => |id| if (verifier.roles[id] != .holds or !variables[id].type.hasStar()) return verifier.wrong("a variable without an object of its own ends"),
            .drop => |id| {
                const kind = variables[id].type;
                if (verifier.roles[id] != .holds or !kind.bare().isObject()) return verifier.wrong("a variable without an object of its own ends");
                if (!kind.hasStar() and verifier.needsEnd(kind)) return verifier.wrong("an object goes away without its end");
            },
            .copy => |one| {
                try verifier.sameObject(variables[one.to].type, variables[one.from].type.withoutStar());
                if (one.to == one.from) return verifier.wrong("an object is copied over itself");
            },
            .address => |one| if (variables[one.to].type != .ptr or !variables[one.of].type.bare().isObject()) return verifier.wrong("only an object has an address"),
            .at_address => |one| {
                if (verifier.typeIn(one.address) != .ptr) return verifier.wrong("only an address leads to an object");
                if (verifier.roles[one.to] != .name) return verifier.wrong("an object at an address goes to a variable that has one");
            },
            .call => |one| try verifier.callFits(one),
            .length => |one| if (variables[one.to].type != .int or !verifier.typeIn(one.of).isText() or verifier.typeIn(one.of).hasQuestion()) return verifier.wrong("only a text has a length"),
            .byte => |one| {
                if (variables[one.to].type != .byte or !verifier.typeIn(one.of).isText() or verifier.typeIn(one.of).hasQuestion()) return verifier.wrong("only a text has bytes");
                if (numbers.whole(verifier.typeIn(one.position)) == null) return verifier.wrong("a position is no whole number");
            },
            .text_at => |one| if (variables[one.to].type != .string or verifier.typeIn(one.address) != .ptr) return verifier.wrong("only an address leads to a text"),
            .note, .end_trace => if (!verifier.program.has_traces) return verifier.wrong("a trace is written that nobody reads"),
            .trace => |one| {
                if (variables[one.to].type != .string) return verifier.wrong("a trace is a text");
                const id = verifier.typeIn(one.of).enumeration();
                if (id == null or !verifier.program.enums[id.?].?.is_exception) return verifier.wrong("only an exception has a trace");
            },
            .pack => |one| {
                const case = verifier.program.enums[variables[one.to].type.enumeration().?].?.cases[one.case];
                if (case.carries.len != one.values.len) return verifier.wrong("a case gets another number of values than it carries");
                for (case.carries, one.values) |carried, inner| try verifier.same(carried.type, verifier.typeIn(inner));
            },
            .which => |one| if (variables[one.to].type != .uint or verifier.typeIn(one.value).enumeration() == null) return verifier.wrong("only an enum has cases"),
            .unpack => |one| {
                const case = verifier.program.enums[variables[one.from].type.enumeration().?].?.cases[one.case];
                try verifier.same(variables[one.to].type, case.carries[one.position].type);
            },
        }
    }

    /// Whether a value can become a part of a text (V7g).
    fn isShown(verifier: *Verifier, part: steps.Operand) Error!void {
        const kind = verifier.typeIn(part);
        // `shown.zig` makes a text of everything that is known already.
        if (part == .known and (part.known.value != .text or !kind.isText())) return verifier.wrong("this value has no text");
        if (kind.enumeration()) |id| {
            for (verifier.program.enums[id].?.cases) |case| if (case.carries.len > 0) return verifier.wrong("this value has no text");
        } else if (kind.hasQuestion() or kind != .bool and !kind.isText() and !numbers.isNumber(kind)) return verifier.wrong("this value has no text");
    }

    /// Whether something has to end in a value of this type, and it is nothing but texts.
    fn hasOnlyTexts(verifier: *const Verifier, kind: Type) bool {
        if (verifier.program.hasText(kind)) return true;
        const one = verifier.program.structs[if (kind.hasStar()) return false else kind.bare().declaration() orelse return false].?;
        if (!one.needs_end or one.deinit != null) return false;
        for (one.fields) |field| if (verifier.needsEnd(field.type) and !verifier.hasOnlyTexts(field.type)) return false;
        return true;
    }

    /// Whether a variable has a text that belongs to nobody else.
    pub fn has(verifier: *const Verifier, id: steps.VariableId) bool {
        const one = verifier.in.variables[id];
        return !one.only_looks and verifier.program.hasText(one.type);
    }

    /// A text can only go from a variable that has it to somebody who has it from then on.
    fn textsFit(verifier: *Verifier, whole: steps.Step) Error!void {
        const operands: []const steps.Operand, const stays = switch (whole.kind) {
            .assign => |one| .{ &.{one.value}, verifier.has(one.to) },
            .fit => |one| .{ &.{one.value}, verifier.has(one.to) },
            .set => |one| .{ &.{one.value}, true },
            .pack => |one| .{ one.values, true },
            // The elements that are objects are looked at together with their types.
            .list => |one| .{ if (one.values.len > 0 and !verifier.typeIn(one.values[0]).bare().isObject()) one.values else &.{}, true },
            .between => |one| if (one.right == .move) return verifier.wrong("a text goes to nobody") else .{ &.{one.left}, one.sign == .@"+" },
            .length => |one| .{ &.{one.of}, false },
            .trace => |one| .{ &.{one.of}, false },
            .byte => |one| .{ &.{one.of}, false },
            .which => |one| .{ &.{one.value}, false },
            .print => |one| .{ one.parts, false },
            // Only the first one can hand its memory on, as the others go behind it.
            .template => |one| parts: {
                for (one.parts[@min(1, one.parts.len)..]) |part| if (part == .move) return verifier.wrong("a text goes to nobody");
                break :parts .{ one.parts, true };
            },
            // For a call, only an object from `new` can be handed on.
            else => .{ &.{}, false },
        };
        for (operands) |operand| if (operand == .move) {
            if (!stays) return verifier.wrong("a text goes to nobody");
            if (!verifier.has(operand.move)) return verifier.wrong("a text is taken from somebody who has none");
        };
        const makes = switch (whole.kind) {
            .between => |one| one.to,
            .pack => |one| one.to,
            .text_at => |one| one.to,
            .trace => |one| one.to,
            .template => |one| one.to,
            else => return,
        };
        if (verifier.program.hasText(verifier.in.variables[makes].type) and !verifier.has(makes)) return verifier.wrong("nobody has a new text");
    }

    pub fn needsEnd(verifier: *const Verifier, kind: Type) bool {
        if (kind.hasStar() or verifier.program.hasText(kind)) return true;
        return if (kind.bare().declaration()) |id| verifier.program.structs[id].?.needs_end else false;
    }

    /// Only a variable that has an object can give it away, and only to a place of the same type.
    fn moveFits(verifier: *Verifier, to: steps.Place, from: steps.VariableId) Error!void {
        try verifier.objectFits(verifier.typeAt(to), from);
        if (to.of == from) return verifier.wrong("an object goes to itself");
        if (to.path.len == 0 and verifier.roles[to.of] == .name) return verifier.wrong("a name gets an object");
    }

    fn objectFits(verifier: *Verifier, target: Type, from: steps.VariableId) Error!void {
        const kind = verifier.in.variables[from].type;
        const is_right = target.bare() == kind.bare() or verifier.program.isTrait(target) and verifier.program.isSameObject(target, kind);
        if (!is_right or target.hasStar() != kind.hasStar()) return verifier.wrong("the types are not the same");
        if (!kind.bare().isObject()) return verifier.wrong("a number is used like an object");
        if (verifier.roles[from] != .holds) return verifier.wrong("a name gives an object away");
    }

    /// The array that is made in the place that a variable has or names.
    fn newArray(verifier: *Verifier, to: steps.VariableId) Error!steps.Struct {
        const structure = verifier.program.structs[verifier.in.variables[to].type.declaration() orelse return verifier.wrong("only an array has elements")].?;
        if (structure.length == null) return verifier.wrong("only an array has elements");
        if (verifier.roles[to] == .name) return verifier.wrong("a new object is made over one that exists");
        return structure;
    }

    fn betweenFits(verifier: *Verifier, to: Type, sign: tree.Sign, left: Type, right: Type) Error!void {
        const is_shift = sign == .@"<<" or sign == .@">>";
        if (left.isText() and !left.hasQuestion()) {
            try verifier.same(left, right);
            const compares = constants.compares(sign);
            if (!compares and sign != .@"+") return verifier.wrong("this calculation does not exist for its type");
            return verifier.same(to, if (compares) .bool else .string);
        }
        if (is_shift) {
            if (numbers.whole(right) == null) return verifier.wrong("this calculation does not exist for its type");
        } else try verifier.same(left, right);
        const is_whole = numbers.whole(left) != null;
        const exists = switch (sign) {
            .@"==", .@"!=" => numbers.isNumber(left) or left == .bool,
            .@"<", .@"<=", .@">", .@">=", .@"+", .@"-", .@"*", .@"/", .@"%" => numbers.isNumber(left),
            .@"&", .@"|", .@"^", .@"<<", .@">>" => is_whole,
            // These have become ways from block to block.
            else => false,
        };
        if (!exists) return verifier.wrong("this calculation does not exist for its type");
        try verifier.same(to, if (constants.compares(sign)) .bool else left);
    }

    fn callFits(verifier: *Verifier, one: @FieldType(@FieldType(steps.Step, "kind"), "call")) Error!void {
        const variables = verifier.in.variables;
        const target = verifier.program.functions[one.function];
        const takes_more = target.c != null and target.c.?.takes_more;
        if (one.arguments.len < target.parameter_count or one.arguments.len > target.parameter_count and !takes_more) return verifier.wrong("a call has another number of arguments than its function");
        for (one.arguments[target.parameter_count..]) |argument| if (verifier.typeIn(argument).bare().isObject() or verifier.typeIn(argument).hasQuestion()) return verifier.wrong("C gets something for which it has no type");
        for (one.arguments[0..target.parameter_count], target.variables[0..target.parameter_count]) |argument, parameter| {
            const given = verifier.typeIn(argument);
            if (argument == .move and !given.hasStar() and !parameter.is_taken) return verifier.wrong("only an object from `new` can go to a function for good");
            if (parameter.is_taken and (argument != .move or given != parameter.type)) return verifier.wrong("a function keeps an object that nobody has given to it");
            const fits = if (parameter.is_name) given.bare() == parameter.type.bare() else goesAsItIs(parameter.type, given);
            if (!fits) return verifier.wrong("an argument has another type than its parameter");
        }
        if ((target.exception == null) != (one.exception == null)) return verifier.wrong("nobody knows whether a call has failed");
        if (one.exception) |id| {
            try verifier.same(variables[id].type, target.variables[target.exception.?].type);
            if (one.to == id) return verifier.wrong("the result goes to the place of the exception");
        }
        const place = one.to orelse {
            // An object always needs a place where it can be made, and a text one from which it can end.
            if (target.result) |id| if (target.variables[id].type.bare().isObject() or verifier.program.hasText(target.variables[id].type)) return verifier.wrong("the result has no place");
            return;
        };
        const result = target.result orelse return verifier.wrong("a function without a result gives one");
        if (verifier.program.hasText(variables[place].type) and !verifier.has(place)) return verifier.wrong("nobody has a new text");
        const gives = target.variables[result];
        // In generic code, a new `T` can go to a place that is responsible for it.
        const is_parameter = if (gives.type.bare().declaration()) |id| if (verifier.program.structs[id]) |found| found.is_parameter else false else false;
        const fits = is_parameter and !gives.is_name and gives.type.bare() == variables[place].type.bare() or goesAsItIs(variables[place].type, gives.type) and (gives.is_name or gives.type.hasStar() or gives.type == variables[place].type);
        if (!fits) return verifier.wrong("the result has another type than its place");
        if (target.variables[result].is_name and verifier.roles[place] != .name) return verifier.wrong("a name for an object goes to a variable that has one");
    }

    fn endFits(verifier: *Verifier, way: steps.End) Error!void {
        switch (way) {
            .@"return", .goto, .failed => {},
            .fail => if (verifier.in.exception == null) return verifier.wrong("a function that cannot fail gives an exception"),
            .branch => |one| if (verifier.typeIn(one.condition) != .bool) return verifier.wrong("a condition is no `bool`"),
            .choose => |one| {
                const kind = verifier.typeIn(one.value);
                if (numbers.whole(kind) == null) return verifier.wrong("a `case` can only compare whole numbers");
                var taken: std.AutoHashMapUnmanaged(i128, void) = .empty;
                for (one.cases) |case| {
                    if (case.value != .known) return verifier.wrong("the value of a `case` is not known");
                    if (verifier.typeIn(case.value) != kind) return verifier.wrong("the types are not the same");
                    if (try taken.fetchPut(verifier.arena, case.value.known.value.whole, {}) != null) return verifier.wrong("a value stands in two cases");
                }
            },
        }
    }
};

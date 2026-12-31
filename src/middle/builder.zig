//! From the tree to the middle form.
//!
//! The tree comes in together with the meaning of its names and with the types, and a `steps.Program` goes out. All questions about
//! the program have been answered by now, so this stage reports nothing. It begins with `main` and translates only what can be
//! reached from there: a function that nobody calls has been checked, but takes no room in the finished program.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const systems = @import("../names/systems.zig");
const declarations = @import("../names/declarations.zig");
const scopes = @import("../names/scopes.zig");
const checker = @import("../types/checker.zig");
const expressions = @import("../types/expressions.zig");
const checked = @import("../types/checked.zig");
const constants = @import("../types/constants.zig");
const numbers = @import("../types/numbers.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const objects = @import("objects.zig");
const leaving = @import("leaving.zig");
const optional = @import("optional.zig");
const failing = @import("failing.zig");
const cases = @import("cases.zig");
const shown = @import("shown.zig");
const arrays = @import("arrays.zig");
const copying = @import("copying.zig");
const given = @import("given.zig");
const values = @import("values.zig");
const all_exceptions = @import("all_exceptions.zig");
const enum_types = @import("../types/enums.zig");
const exception_types = @import("../types/all_exceptions.zig");
const texts = @import("../types/texts.zig");
const calls = @import("../types/calls.zig");
const traits = @import("../types/traits.zig");
const makesObject = calls.makesObject;

const Error = error{OutOfMemory};

/// Translates the program that begins with the function `main`. The functions that it does not reach come last: they do not go into the
/// finished program, but they can have faults that only a check of the steps finds.
pub fn build(arena: std.mem.Allocator, declared: *const declarations.Declarations, meanings: *const scopes.Meanings, types: *const checker.Types) Error!steps.Program {
    var program: ProgramBuilder = .{ .arena = arena, .declared = declared, .meanings = meanings, .types = types, .has_traces = types.reads_trace or types.signatures[declared.main.?].exception != null };
    _ = try program.number(.{ .function = declared.main.? });
    if (types.signatures[declared.main.?].exception) |kind| {
        program.message = try program.number(.{ .function = types.enums[kind.enumeration().?].?.methods.get("message").? });
    }
    try program.translate();
    const used = program.functions.items.len;
    program.is_rest = true;
    for (declared.functions, 0..) |one, id| {
        // Nobody can call what a `where` leaves out. What a trait asks for only has types, and if nobody calls it, there is nothing to check.
        const only_types = if (one.part) |part| part.role == .wanted or part.role == .open and part.trait != declared.exception else false;
        if (!one.is_left_out and !only_types) _ = try program.number(.{ .function = @intCast(id) });
    }
    try program.translate();
    return .{ .functions = program.functions.items, .tables = program.tables.items, .used = used, .structs = try program.layouts(), .enums = try program.enums(), .message = program.message, .has_traces = program.has_traces };
}

/// What becomes a function of the middle form.
pub const Wanted = union(enum) {
    function: declarations.FunctionId,
    /// The default of a parameter, by its position among those that are written. It is a function of its own, because it can call the
    /// function to which it belongs, and putting it into every call would never come to an end.
    default: struct { function: declarations.FunctionId, parameter: u32 },
    /// The default of a field, for the same reason.
    field: struct { structure: declarations.Id, position: u32 },
    /// The copy of a struct or an array in which something has a `copy` of its own.
    copier: declarations.Id,
    /// A function that every enum has by itself, such as `toString`.
    given: given.Function,
};

const ProgramBuilder = struct {
    arena: std.mem.Allocator,
    declared: *const declarations.Declarations,
    meanings: *const scopes.Meanings,
    types: *const checker.Types,
    /// The functions that something calls, in the order in which they were found. The position is their number.
    wanted: std.ArrayList(Wanted) = .empty,
    numbers: std.AutoHashMapUnmanaged(Wanted, steps.FunctionId) = .empty,
    /// The structs of which an object ends somewhere.
    ending: std.AutoHashMapUnmanaged(declarations.Id, void) = .empty,
    /// The structs that become a value of a trait somewhere.
    tables: std.ArrayList(steps.Table) = .empty,
    /// Whether everything that `main` needs is there, and only functions follow that nobody calls. They are translated because they are checked as well.
    is_rest: bool = false,
    /// Those of them that are translated.
    functions: std.ArrayList(steps.Function) = .empty,
    /// The `message` of the exception that `main` can give.
    message: ?steps.FunctionId = null,
    /// Whether somebody can read a trace: the program with `trace()`, or a person because `main` can fail. If not, none is written (R15).
    has_traces: bool,

    /// The number of a function in the middle form. A function that is asked for the first time will be translated.
    pub fn number(program: *ProgramBuilder, one: Wanted) Error!steps.FunctionId {
        const found = try program.numbers.getOrPut(program.arena, one);
        if (!found.found_existing) {
            found.value_ptr.* = @intCast(program.wanted.items.len);
            try program.wanted.append(program.arena, one);
        }
        return found.value_ptr.*;
    }

    /// Translates everything that is on the list. While a function is translated, others can join it.
    fn translate(program: *ProgramBuilder) Error!void {
        while (program.functions.items.len < program.wanted.items.len) {
            try program.functions.append(program.arena, switch (program.wanted.items[program.functions.items.len]) {
                .function => |id| try program.function(id),
                .default => |default| default: {
                    const source = program.declared.functions[default.function];
                    const types = program.types.signatures[default.function].parameters;
                    const kind = types[types.len - source.parameters.len + default.parameter];
                    const parameter = source.parameters[default.parameter];
                    const name = try std.fmt.allocPrint(program.arena, "{s}.{s}", .{ try program.fullName(source), parameter.name.text });
                    break :default try program.valueAlone(name, kind, parameter.default.?);
                },
                .field => |field| field: {
                    const one = program.types.structs[field.structure].?.fields[field.position];
                    const name = try std.fmt.allocPrint(program.arena, "{s}.{s}", .{ program.declared.all[field.structure].full, one.name.text });
                    break :field try program.valueAlone(name, one.type, one.default.?);
                },
                .copier => |id| try program.copier(id),
                .given => |one| try program.givenFunction(one),
            });
        }
    }

    /// Makes sure that there is a table for an object of the type `from` that is used as a `to`. From then on, a call through the trait can lead to each
    /// function in it, and whoever has a `*Shape` can end the object.
    pub fn table(program: *ProgramBuilder, from: Type, to: Type) Error!void {
        if (from.bare() == to.bare() or !traits.isTrait(program.types, to) or traits.isTrait(program.types, from)) return;
        const structure = from.bare().declaration().?;
        const trait = to.bare().declaration().?;
        for (program.tables.items) |one| if (one.structure == structure and one.trait == trait) return;
        const functions = program.types.structs[trait].?.trait.?.functions;
        const all = try program.arena.alloc(steps.FunctionId, functions.len);
        const own = program.types.structs[structure].?.methods;
        for (functions, all) |open, *found| found.* = try program.number(.{ .function = own.get(program.declared.functions[open].name.text).? });
        try program.tables.append(program.arena, .{ .structure = structure, .trait = trait, .functions = all, .is_used = !program.is_rest });
        _ = try program.needsEnd(from.bare().withStar());
    }

    /// Whether something happens when a value of this type ends. If so, each `deinit` that this can run joins the list.
    pub fn needsEnd(program: *ProgramBuilder, kind: Type) Error!bool {
        const id = kind.bare().declaration() orelse return texts.isIn(program.types, kind);
        const one = program.types.structs[id].?;
        if (!(try program.ending.getOrPut(program.arena, id)).found_existing and one.needs_end) {
            if (one.deinit) |deinit| _ = try program.number(.{ .function = deinit });
            for (one.fields) |field| _ = try program.needsEnd(field.type);
        }
        return kind.hasStar() or one.needs_end or one.has_text;
    }

    /// The fields of each struct, for the memory and for the printed steps.
    fn layouts(program: *ProgramBuilder) Error![]const ?steps.Struct {
        const all = try program.arena.alloc(?steps.Struct, program.types.structs.len);
        for (program.types.structs, all, 0..) |found, *layout, position| {
            const one = found orelse {
                layout.* = null;
                continue;
            };
            const fields = try program.arena.alloc(steps.Field, one.fields.len);
            for (one.fields, fields) |field, *to| to.* = .{ .name = field.name.text, .type = field.type };
            const deinit = if (one.deinit) |id| program.numbers.get(.{ .function = id }) else null;
            const length = if (one.array) |shape| shape.length else null;
            layout.* = .{ .name = Type.declared(@intCast(position)).text(program.types.type_names), .fields = fields, .deinit = deinit, .needs_end = one.needs_end or one.has_text, .length = length, .is_trait = one.trait != null, .is_parameter = program.declared.all[position].kind == .parameter };
        }
        return all;
    }

    /// The cases of each enum and exception.
    fn enums(program: *ProgramBuilder) Error![]const ?steps.Enum {
        const arena = program.arena;
        const all = try arena.alloc(?steps.Enum, program.types.enums.len);
        for (program.types.enums, all, program.declared.all) |found, *made, declaration| {
            made.* = null;
            const one = found orelse continue;
            const inner = try arena.alloc(steps.EnumCase, one.cases.len);
            for (one.cases, inner) |case, *to| {
                const carries = try arena.alloc(steps.Field, case.carries.len);
                for (case.carries, carries) |carried, *field| field.* = .{ .name = carried.name.text, .type = carried.type };
                to.* = .{ .name = case.name.text, .text = case.text, .carries = carries };
            }
            made.* = .{ .name = declaration.full, .cases = inner, .has_text = one.has_text, .is_exception = one.is_exception };
        }
        return all;
    }

    /// The name of a function, with that of its struct: `Point.sum`.
    fn fullName(program: *ProgramBuilder, source: declarations.Function) Error![]const u8 {
        const owner = source.owner orelse return source.name.text;
        return std.fmt.allocPrint(program.arena, "{s}.{s}", .{ program.declared.all[owner].full, source.name.text });
    }

    fn function(program: *ProgramBuilder, id: declarations.FunctionId) Error!steps.Function {
        const source = program.declared.functions[id];
        const signature = program.types.signatures[id];
        if (source.c) |c| return program.functionOfC(c, program.meanings.functions[id], signature);
        if (source.part) |part| if (part.role == .known) return program.functionOfTrait(source, null, program.meanings.functions[id], signature);
        if (source.part) |part| if (part.role == .open) return if (part.trait == program.declared.exception) program.forEveryException(source, signature) else program.functionOfTrait(source, part.position, program.meanings.functions[id], signature);
        var builder: Builder = .{ .program = program };
        _ = try builder.newBlock();
        for (program.meanings.functions[id], program.types.variables[id]) |variable, kind| {
            const made = try builder.variable(variable.name.text, kind);
            builder.variables.items[made].is_constant = variable.is_constant and variable.in_loop == .no;
        }
        builder.written = @intCast(builder.variables.items.len);
        builder.drops_all = program.types.has_other_objects[id];
        // Whoever calls a function keeps the object, so the parameter is another name for it (M5).
        for (builder.variables.items[0..signature.parameters.len], 0..) |*parameter, position| {
            parameter.is_taken = position < signature.takes.len and signature.takes[position];
            parameter.is_name = parameter.type.isObjectOrMissing() and !parameter.is_taken;
        }
        if (signature.result != .void) builder.result = program.types.returned[id] orelse try builder.variable("result", signature.result);
        if (program.types.results[id].gives_part) builder.variables.items[builder.result.?].is_name = true;
        if (signature.exception) |kind| builder.exception = try builder.variable("exception", kind);
        if (source.kind == .init) {
            builder.makes = source.owner;
            builder.given = try .initEmpty(program.arena, program.types.structs[source.owner.?].?.fields.len);
            try objects.startFields(&builder, source.name.at, source.owner.?);
            try leaving.close(&builder, 0);
            if (signature.exception != null) try objects.endFields(&builder, source.name.at, source.owner.?);
        }
        const names = program.meanings.functions[id];
        for (0..signature.parameters.len) |parameter| try leaving.addVariable(&builder, names[parameter].name.at, @intCast(parameter));
        try builder.block(source.body);
        // A function that gives nothing can simply reach its end.
        try leaving.close(&builder, 0);
        if (!builder.ended) builder.end(.@"return");
        return .{
            .name = try program.fullName(source),
            .at = source.name.at,
            .variables = builder.variables.items,
            .parameter_count = @intCast(signature.parameters.len),
            .result = builder.result,
            .exception = builder.exception,
            .makes = builder.makes,
            .blocks = builder.blocks.items,
            .written = builder.written,
            .is_copy = source.like != null,
        };
    }

    /// A C function, of which there is only what a call has to know.
    fn functionOfC(program: *ProgramBuilder, one: *const tree.CFunction, names: []const scopes.Variable, signature: checker.Signature) Error!steps.Function {
        var builder: Builder = .{ .program = program };
        for (names, signature.parameters) |name, kind| {
            const made = try builder.variable(name.name.text, kind);
            builder.variables.items[made].is_name = kind.isObjectOrMissing();
            builder.variables.items[made].only_looks = texts.isIn(program.types, kind) and !kind.bare().isObject();
        }
        const result = if (signature.result != .void) try builder.variable("result", signature.result) else null;
        const library = one.library.text[1 .. one.library.text.len - 1];
        return .{ .name = one.name.text, .variables = builder.variables.items, .parameter_count = @intCast(names.len), .result = result, .blocks = &.{}, .written = @intCast(names.len), .c = .{ .library = library, .takes_more = one.takes_more, .at = one.name.at } };
    }

    /// A function that is called through a trait. Which one runs is known only then, so here is only what a call has to know. The function of a `T` has no
    /// position in a table, as each copy calls the one of its own type.
    fn functionOfTrait(program: *ProgramBuilder, source: declarations.Function, position: ?u32, names: []const scopes.Variable, signature: checker.Signature) Error!steps.Function {
        var builder: Builder = .{ .program = program };
        for (names, signature.parameters) |name, kind| {
            const made = try builder.variable(name.name.text, kind);
            const is_taken = made < signature.takes.len and signature.takes[made];
            builder.variables.items[made].is_taken = is_taken;
            builder.variables.items[made].is_name = kind.isObjectOrMissing() and !is_taken;
            builder.variables.items[made].only_looks = texts.isIn(program.types, kind) and !kind.bare().isObject();
        }
        const result = if (signature.result != .void) try builder.variable("result", signature.result) else null;
        const exception = if (signature.exception) |kind| try builder.variable("exception", kind) else null;
        const count: u32 = @intCast(names.len);
        return .{ .name = try program.fullName(source), .at = source.name.at, .variables = builder.variables.items, .parameter_count = count, .result = result, .exception = exception, .blocks = &.{}, .written = count, .through = position, .is_promised = position == null };
    }

    /// `message` or `trace` of an `Exception`, which leads to that of the exception that it is.
    fn forEveryException(program: *ProgramBuilder, source: declarations.Function, signature: checker.Signature) Error!steps.Function {
        var builder: Builder = .{ .program = program };
        _ = try builder.newBlock();
        _ = try builder.variable("self", signature.parameters[0]);
        const result = try builder.variable("result", signature.result);
        try all_exceptions.through(&builder, source, result);
        return .{ .name = try program.fullName(source), .at = source.name.at, .variables = builder.variables.items, .parameter_count = 1, .result = result, .blocks = builder.blocks.items, .written = 1 };
    }

    /// The function that copies such an object.
    fn copier(program: *ProgramBuilder, id: declarations.Id) Error!steps.Function {
        var builder: Builder = .{ .program = program };
        _ = try builder.newBlock();
        const kind: Type = .declared(id);
        const from = try builder.variable("self", kind);
        builder.variables.items[from].is_name = true;
        const result = try builder.variable("result", kind);
        // An array has no declaration. Nothing in here can stop the program, so nobody ever sees its line.
        const at: files.Range = if (id < program.declared.all.len) program.declared.all[id].name.at else .{ .start = 0, .end = 0 };
        try copying.whole(&builder, at, id, result);
        builder.end(.@"return");
        const name = try std.fmt.allocPrint(program.arena, "{s}.copy", .{kind.text(program.types.type_names)});
        return .{ .name = name, .at = at, .variables = builder.variables.items, .parameter_count = 1, .result = result, .blocks = builder.blocks.items, .written = 1 };
    }

    /// One of the functions of an enum that nobody has written.
    fn givenFunction(program: *ProgramBuilder, one: given.Function) Error!steps.Function {
        var builder: Builder = .{ .program = program };
        _ = try builder.newBlock();
        const own: Type = .enumerated(one.enumeration);
        _ = try builder.variable("self", if (one.what == .from) enum_types.givenParameter(program.types, one.enumeration) else own);
        if (one.what == .same) _ = try builder.variable("other", own);
        const count: u32 = @intCast(builder.variables.items.len);
        const result = try builder.variable("result", enum_types.givenResult(program.types, one.enumeration, one.what));
        const declaration = program.declared.all[one.enumeration];
        try given.content(&builder, declaration.name.at, one, result);
        const name = try std.fmt.allocPrint(program.arena, "{s}.{t}", .{ declaration.full, one.what });
        return .{ .name = name, .at = declaration.name.at, .variables = builder.variables.items, .parameter_count = count, .result = result, .blocks = builder.blocks.items, .written = count };
    }

    /// A function without parameters that calculates a default.
    fn valueAlone(program: *ProgramBuilder, word: []const u8, kind: Type, value: *const tree.Expression) Error!steps.Function {
        var builder: Builder = .{ .program = program };
        _ = try builder.newBlock();
        const result = try builder.variable("result", kind);
        try builder.store(value.at, result, value);
        try leaving.close(&builder, 0);
        builder.end(.@"return");
        return .{ .name = word, .at = value.at, .variables = builder.variables.items, .parameter_count = 0, .result = result, .blocks = builder.blocks.items };
    }
};

/// Translates one function.
pub const Builder = struct {
    program: *ProgramBuilder,
    variables: std.ArrayList(steps.Variable) = .empty,
    /// How often each name has been asked for.
    names: std.StringHashMapUnmanaged(u32) = .empty,
    result: ?steps.VariableId = null,
    /// Where the exception goes that the function gives, if it can fail.
    exception: ?steps.VariableId = null,
    /// What handles the call that is translated next, if that can fail.
    handler: ?failing.Handler = null,
    /// The `try` block around this place.
    attempt: ?failing.Attempt = null,
    /// Whether this place is in a `catch`, so that a `return` with an exception continues its trace (R13).
    is_handling: bool = false,
    /// How many of the variables stand in the source.
    written: steps.VariableId = 0,
    /// For an `init`, its struct.
    makes: ?declarations.Id = null,
    /// All blocks, by their numbers. One that has a number but no content yet is empty and only returns.
    blocks: std.ArrayList(steps.Block) = .empty,
    /// The number of the block that is being made, and its steps so far.
    open: steps.BlockId = 0,
    current: std.ArrayList(steps.Step) = .empty,
    /// Whether the last block is complete and no other has begun. What comes now can never run.
    ended: bool = false,
    /// What happens when the blocks around this place are left, the innermost last. `leaving.zig` looks after it.
    ends: std.ArrayList(leaving.Entry) = .empty,
    /// The fields of an `init` that can have got an object on the way to this place, as far as they could not start by themselves.
    given: std.DynamicBitSetUnmanaged = .{},
    /// Whether the end of every object is a step, also if nothing happens then, because a name in this function can live longer.
    drops_all: bool = false,
    /// The chain with a `?.` that is being calculated, and the part of one whose turn is next. Such a part is not calculated as a chain of its own.
    skip: ?optional.Skip = null,
    part: ?*const tree.Expression = null,
    /// The loops around this place, the innermost last.
    loops: std.ArrayList(Loop) = .empty,

    /// Where `continue` and `break` lead. Both blocks are made only when something goes there, so that there is none without a way to it.
    /// What has been added to `ends` since `first` happens at the end of each round.
    pub const Loop = struct { next: ?steps.BlockId = null, behind: ?steps.BlockId = null, first: usize };

    /// Adds a variable under a name that no other one of the function has.
    pub fn variable(builder: *Builder, name: []const u8, kind: Type) Error!steps.VariableId {
        const arena = builder.program.arena;
        const count = try builder.names.getOrPutValue(arena, name, 0);
        count.value_ptr.* += 1;
        const different = if (count.value_ptr.* == 1) name else try std.fmt.allocPrint(arena, "{s}#{d}", .{ name, count.value_ptr.* });
        try builder.variables.append(arena, .{ .name = different, .type = kind });
        return @intCast(builder.variables.items.len - 1);
    }

    pub fn step(builder: *Builder, at: files.Range, kind: @FieldType(steps.Step, "kind")) Error!void {
        try builder.current.append(builder.program.arena, .{ .at = at, .kind = kind });
    }

    /// Gives a new block its number, so that others can lead to it before it has its content.
    pub fn newBlock(builder: *Builder) Error!steps.BlockId {
        try builder.blocks.append(builder.program.arena, .{ .steps = &.{}, .end = .@"return" });
        return @intCast(builder.blocks.items.len - 1);
    }

    /// Ends the block that is being made.
    pub fn end(builder: *Builder, way: steps.End) void {
        builder.blocks.items[builder.open] = .{ .steps = builder.current.items, .end = way };
        builder.current = .empty;
        builder.ended = true;
    }

    /// Goes on with another block. The one before it has to be ended.
    pub fn begin(builder: *Builder, id: steps.BlockId) void {
        builder.open = id;
        builder.ended = false;
    }

    /// Goes to a block that is made if it does not exist yet.
    pub fn goTo(builder: *Builder, block_id: *?steps.BlockId) Error!void {
        if (block_id.* == null) block_id.* = try builder.newBlock();
        builder.end(.{ .goto = block_id.*.? });
    }

    // ---- Statements ----

    pub fn block(builder: *Builder, one: tree.Block) Error!void {
        const first = builder.ends.items.len;
        for (one.statements) |inner| {
            // Nothing leads to a statement behind a `return`.
            if (builder.ended) break;
            try builder.statement(inner);
        }
        try leaving.close(builder, first);
    }

    /// What stands behind `if (..)` and its like, which is a block also without its brackets.
    pub fn body(builder: *Builder, one: *const tree.Statement) Error!void {
        const first = builder.ends.items.len;
        try builder.statement(one);
        try leaving.close(builder, first);
    }

    /// Translates one statement. Objects without a name end with it (M1a), and only what it declares lives on in its block.
    pub fn statement(builder: *Builder, one: *const tree.Statement) Error!void {
        const first = builder.ends.items.len;
        switch (one.kind) {
            .later => |later| return leaving.add(builder, one.at, if (later.only_after_exception) .{ .after_exception = later.action } else .{ .later = later.action }),
            .variable => |*declared| {
                const id = builder.program.meanings.variables.get(declared).?;
                const found = &builder.variables.items[id];
                found.is_name = found.type.isObjectOrMissing() and !makesObject(builder.program.types, declared.value);
                try builder.store(one.at, id, declared.value);
                try leaving.close(builder, first);
                return leaving.addVariable(builder, declared.name.at, id);
            },
            else => try builder.simple(one),
        }
        try leaving.close(builder, first);
    }

    /// A statement that adds nothing to the block around it.
    fn simple(builder: *Builder, one: *const tree.Statement) Error!void {
        switch (one.kind) {
            .block => |inner| try builder.block(inner),
            .assignment => |assignment| {
                const target = expressions.withoutGroups(assignment.target);
                if (target.kind == .member or target.kind == .element) return objects.assign(builder, one.at, target, assignment);
                const to = builder.program.meanings.names.get(target).?.variable;
                const found = builder.variables.items[to];
                if (assignment.sign != .@"=") {
                    if (!found.type.hasQuestion()) return builder.between(one.at, to, assignment.sign, .{ .value = assignment.target }, assignment.value);
                    // It is calculated with the value of the `?int`, and the result has to become one again.
                    const result = try builder.variable("value", found.type.withoutQuestion());
                    try builder.between(one.at, result, assignment.sign, .{ .value = assignment.target }, assignment.value);
                    return builder.step(one.at, .{ .fit = .{ .to = to, .value = .{ .copy = result } } });
                }
                if (found.type.bare().isObject() and !found.is_name) return objects.giveVariable(builder, one.at, to, assignment.value);
                try builder.store(one.at, to, assignment.value);
            },
            .expression => |value| try builder.run(value),
            .delete => |value| try builder.step(one.at, .{ .end = try objects.handOn(builder, value) }),
            .leave => |way| try builder.leaveBy(one.at, way),
            .condition => |condition| {
                const yes = try builder.newBlock();
                const no = try builder.newBlock();
                try builder.decide(condition.value, yes, no);
                builder.begin(yes);
                const before = try builder.given.clone(builder.program.arena);
                try builder.body(condition.then);
                const otherwise = condition.otherwise orelse {
                    if (!builder.ended) builder.end(.{ .goto = no });
                    return builder.begin(no);
                };
                var behind: ?steps.BlockId = null;
                if (!builder.ended) try builder.goTo(&behind);
                builder.begin(no);
                const then = builder.given;
                builder.given = before;
                try builder.body(otherwise);
                builder.given.setUnion(then);
                // If only the second branch goes on, it needs no block for that.
                if (behind) |id| {
                    if (!builder.ended) builder.end(.{ .goto = id });
                    builder.begin(id);
                }
            },
            .repeat => |*loop| if (loop.name == null) try builder.loopWhile(loop.value, null, loop.body) else try optional.loopOver(builder, loop),
            .count => |loop| {
                // What stands in the first part ends behind the loop, together with this statement.
                if (loop.start) |start| try builder.statement(start);
                try builder.loopWhile(loop.condition, loop.step, loop.body);
            },
            .each => |*loop| if (loop.until == null) try arrays.goThrough(builder, one.at, loop) else try builder.countTo(one.at, loop),
            .choice => |choice| try cases.switchOver(builder, choice),
            .attempt => try failing.block(builder, one),
            .only => |only| if (systems.counts(only.target)) try builder.block(only.block),
            // `scopes.zig` has refused the others.
            else => unreachable,
        }
    }

    /// `return`, `break` or `continue`, as a statement or behind a `??`.
    pub fn leaveBy(builder: *Builder, at: files.Range, way: tree.Leave) Error!void {
        if (way.kind == .result) return builder.giveBack(at, way.kind.result);
        try leaving.leave(builder, at, builder.loops.getLast().first);
        const loop = &builder.loops.items[builder.loops.items.len - 1];
        try builder.goTo(if (way.kind == .stop) &loop.behind else &loop.next);
    }

    /// Translates `return`. The result is calculated first, and then the objects of the function end. If the result is what a variable has, it goes
    /// to the caller last of all, so that a `defer` can still use it. An object is in its place there already, if the function always returns this one.
    pub fn giveBack(builder: *Builder, at: files.Range, result: ?*const tree.Expression) Error!void {
        if (result) |value| {
            if (builder.program.types.failures.contains(expressions.withoutGroups(value))) return failing.giveBack(builder, at, value);
            const to = builder.result orelse {
                try builder.run(value);
                return leaving.giveBack(builder, at, null);
            };
            const inner = expressions.withoutGroups(value);
            const kind = builder.variables.items[to].type;
            if (inner.kind == .name and kind.bare().isObject() and !builder.variables.items[to].is_name) {
                return leaving.giveBack(builder, at, builder.program.meanings.names.get(inner).?.variable);
            }
            try builder.store(at, to, value);
        }
        try leaving.giveBack(builder, at, null);
    }

    /// `while (condition) { .. }`, and what `for (..; condition; step)` is behind its first part.
    fn loopWhile(builder: *Builder, condition: ?*const tree.Expression, step_after: ?*const tree.Statement, inner: *const tree.Statement) Error!void {
        const program = builder.program;
        const head = try builder.newBlock();
        builder.end(.{ .goto = head });
        builder.begin(head);
        var loop: Loop = .{ .first = builder.ends.items.len };
        if (condition) |value| if (!checker.Checker.isAlways(value)) {
            const first = try builder.newBlock();
            loop.behind = try builder.newBlock();
            try builder.decide(value, first, loop.behind.?);
            builder.begin(first);
        };
        try builder.loops.append(program.arena, loop);
        try builder.body(inner);
        try builder.endRound();
        if (!builder.ended) {
            if (step_after) |after| try builder.statement(after);
            builder.end(.{ .goto = head });
        }
        builder.endLoop();
    }

    /// Joins the end of a round with the places from which a `continue` comes.
    pub fn endRound(builder: *Builder) Error!void {
        const next = builder.loops.getLast().next orelse return;
        if (!builder.ended) builder.end(.{ .goto = next });
        builder.begin(next);
    }

    /// Goes on behind the innermost loop, if anything leads there.
    pub fn endLoop(builder: *Builder) void {
        if (builder.loops.pop().?.behind) |behind| builder.begin(behind);
    }

    /// `for (i in a..b)` and `for (i in a..=b)`. A round of `a..b` begins with the question whether `i < b`, and since that was true, `i` can
    /// count on without a check. `a..=b` becomes `a..b + 1` if that number is known. Otherwise a round begins with `i <= b`, and only if `b` is
    /// the largest number of its type is there a second question before counting, because `i` could not get past it. Whether it is that number
    /// is asked in front of the loop, so that LLVM can make a loop without the second question for all other cases (fault 20).
    fn countTo(builder: *Builder, at: files.Range, loop: *const tree.ForEach) Error!void {
        const outside = builder.ends.items.len;
        const counter = builder.program.meanings.counted.get(loop).?;
        try builder.store(at, counter, loop.from);
        var last = try builder.operand(loop.until.?);
        var with_last = loop.with_last;
        const kind = last.kind(builder.variables.items);
        const largest = numbers.largest(numbers.whole(kind).?);
        switch (last) {
            .known => |known| if (with_last and known.value.whole < largest) {
                last.known.value = .{ .whole = known.value.whole + 1 };
                with_last = false;
            },
            // The body can change a variable, but both numbers are calculated only once (C8).
            .copy => {
                const kept = try builder.variable("last", kind);
                try builder.step(at, .{ .assign = .{ .to = kept, .value = last } });
                last = .{ .copy = kept };
            },
            .move => unreachable,
        }
        try leaving.close(builder, outside);
        const is_largest = if (with_last) try builder.variable("isLargest", .bool) else null;
        if (is_largest) |to| {
            const limit: steps.Operand = .{ .known = .{ .type = kind, .value = .{ .whole = largest } } };
            try builder.step(at, .{ .between = .{ .to = to, .sign = .@"==", .left = last, .right = limit } });
        }
        const head = try builder.newBlock();
        const first = try builder.newBlock();
        const behind = try builder.newBlock();
        builder.end(.{ .goto = head });
        builder.begin(head);
        try builder.compare(at, if (with_last) .@"<=" else .@"<", counter, last, first, behind);
        builder.begin(first);
        try builder.loops.append(builder.program.arena, .{ .behind = behind, .first = outside });
        try builder.body(loop.body);
        try builder.endRound();
        if (!builder.ended) {
            if (is_largest) |condition| {
                const ask = try builder.newBlock();
                const more = try builder.newBlock();
                builder.end(.{ .branch = .{ .condition = .{ .copy = condition }, .yes = ask, .no = more } });
                builder.begin(ask);
                try builder.compare(at, .@"==", counter, last, behind, more);
                builder.begin(more);
            }
            try builder.step(at, .{ .count = .{ .to = counter } });
            builder.end(.{ .goto = head });
        }
        builder.endLoop();
    }

    /// Compares the counter of a loop with its end, and goes to one of two blocks.
    pub fn compare(builder: *Builder, at: files.Range, sign: tree.Sign, counter: steps.VariableId, last: steps.Operand, yes: steps.BlockId, no: steps.BlockId) Error!void {
        const result = try builder.variable("value", .bool);
        try builder.step(at, .{ .between = .{ .to = result, .sign = sign, .left = .{ .copy = counter }, .right = last } });
        builder.end(.{ .branch = .{ .condition = .{ .copy = result }, .yes = yes, .no = no } });
    }

    // ---- Expressions ----

    /// Puts a value into a variable. The last step of a calculation writes into it directly.
    pub fn store(builder: *Builder, at: files.Range, to: steps.VariableId, value: *const tree.Expression) Error!void {
        const types = builder.program.types;
        const inner = expressions.withoutGroups(value);
        const kind = builder.variables.items[to].type;
        if (kind.bare().isObject()) return objects.store(builder, to, inner);
        if (!types.known.contains(value)) {
            if (types.conversions.contains(value)) return all_exceptions.fit(builder, value.at, to, try builder.unconverted(inner));
            // `x = y && x` must not change `x` before it has been read, so these two need a variable in between.
            if (isCalculated(inner) and !isOnlyIfNeeded(inner)) return builder.calculate(inner, to);
        }
        try builder.step(at, .{ .assign = .{ .to = to, .value = try builder.operand(value) } });
    }

    /// Makes the step for one calculation or call, without its conversion.
    pub fn calculate(builder: *Builder, inner: *const tree.Expression, to: steps.VariableId) Error!void {
        switch (inner.kind) {
            .call => try builder.call(inner, to),
            .between => |one| {
                const asked = checked.askedFor(inner) orelse return builder.between(inner.at, to, one.sign, .{ .value = one.left }, one.right);
                try optional.answer(builder, inner.at, asked, to);
                if (one.sign == .@"==") try builder.step(inner.at, .{ .before = .{ .to = to, .sign = .@"!", .value = .{ .copy = to } } });
            },
            .before => |one| if (one.sign == .@"try") try failing.passOn(builder, one.value, to) else try builder.step(inner.at, .{ .before = .{ .to = to, .sign = one.sign, .value = try builder.operand(one.value) } }),
            .cast => |one| if (builder.program.types.expressions.get(one.value).?.bare().isObject())
                try builder.step(inner.at, .{ .address = .{ .to = to, .of = try objects.object(builder, one.value) } })
            else if (exception_types.isAny(builder.program.declared, builder.program.types.expressions.get(one.value).?))
                try all_exceptions.cast(builder, inner.at, to, try builder.operand(one.value))
            else
                try builder.step(inner.at, .{ .cast = .{ .to = to, .value = try builder.operand(one.value) } }),
            .choice => try builder.branches(inner, to),
            .template => try shown.template(builder, inner, to),
            .element => |one| if (!builder.program.types.expressions.get(one.of).?.isText()) {
                try builder.step(inner.at, .{ .read = .{ .to = to, .from = try objects.place(builder, inner) } });
            } else {
                const of = try builder.operand(one.of);
                try builder.step(inner.at, .{ .byte = .{ .to = to, .of = of, .position = try builder.operand(one.position) } });
            },
            .member => |one| {
                if (builder.isWholeChain(inner)) return optional.chain(builder, inner, to);
                // The only member that is no field is a `length`. That of an array is known, but what is in front of it has to run.
                if (!builder.program.types.fields.contains(inner)) if (arrays.lengthBehind(builder, one.of)) |length| {
                    _ = try objects.inFront(builder, one.of, one.optional);
                    return builder.step(inner.at, .{ .assign = .{ .to = to, .value = .{ .known = .{ .type = .int, .value = .{ .whole = length } } } } });
                };
                if (!builder.program.types.fields.contains(inner)) return builder.step(inner.at, .{ .length = .{ .to = to, .of = try cases.inFront(builder, one.of, one.optional) } });
                const from = try objects.place(builder, inner);
                try builder.step(inner.at, if (builder.program.types.taken.contains(inner)) .{ .value = .{ .to = to, .from = from } } else .{ .read = .{ .to = to, .from = from } });
            },
            .fallback => try optional.orElse(builder, inner, to),
            .caught => try failing.orCatch(builder, inner, to),
            .attribute => |one| try builder.step(inner.at, .{ .trace = .{ .to = to, .of = try builder.operand(one.arguments[0]) } }),
            else => unreachable,
        }
    }

    /// Whether a chain with a `?.` begins to be calculated here, and is not only the front part of a longer one.
    pub fn isWholeChain(builder: *const Builder, inner: *const tree.Expression) bool {
        return builder.part != inner and calls.isChain(inner);
    }

    fn isCalculated(inner: *const tree.Expression) bool {
        return switch (inner.kind) {
            .call, .between, .before, .cast, .choice, .member, .element, .template, .fallback, .caught, .attribute => true,
            else => false,
        };
    }

    fn isOnlyIfNeeded(inner: *const tree.Expression) bool {
        return inner.kind == .between and (inner.kind.between.sign == .@"&&" or inner.kind.between.sign == .@"||");
    }

    /// Runs a value that nobody needs. It is calculated all the same, since that can stop the program.
    pub fn run(builder: *Builder, value: *const tree.Expression) Error!void {
        const inner = expressions.withoutGroups(value);
        // An object needs a place, also if nobody wants it.
        if (builder.program.types.expressions.get(inner)) |kind| if (kind.bare().isObject()) {
            _ = try objects.object(builder, inner);
            return;
        };
        switch (inner.kind) {
            .call => try builder.call(inner, null),
            .choice => try builder.branches(inner, null),
            .fallback => try optional.orElse(builder, inner, null),
            .caught => try failing.orCatch(builder, inner, null),
            .before => |one| if (one.sign == .@"try") try failing.passOn(builder, one.value, null) else {
                _ = try builder.operand(inner);
            },
            else => _ = try builder.operand(inner),
        }
    }

    /// `if (a) b else c` as a value. Each branch puts its own value into the variable, or only runs if there is none.
    pub fn branches(builder: *Builder, inner: *const tree.Expression, to: ?steps.VariableId) Error!void {
        const choice = inner.kind.choice;
        const yes = try builder.newBlock();
        const no = try builder.newBlock();
        const behind = try builder.newBlock();
        try builder.decide(choice.condition, yes, no);
        for ([_]steps.BlockId{ yes, no }, [_]*const tree.Expression{ choice.then, choice.otherwise }) |start, value| {
            builder.begin(start);
            const first = builder.ends.items.len;
            if (to) |id| try builder.store(value.at, id, value) else try builder.run(value);
            try leaving.close(builder, first);
            builder.end(.{ .goto = behind });
        }
        builder.begin(behind);
    }

    /// Makes the steps for a call. The object of a method comes first, then the arguments from left to right (F6), and behind them the
    /// defaults (F4b). For an `init`, `to` is the object that it makes.
    pub fn call(builder: *Builder, one: *const tree.Expression, wanted: ?steps.VariableId) Error!void {
        const program = builder.program;
        if (builder.isWholeChain(one)) return optional.chain(builder, one, wanted);
        const whole = expressions.withoutGroups(one.kind.call.function);
        // In `box.pair<int>(1)`, the types have done their work already.
        const target = if (whole.kind == .with_types and whole.kind.with_types.of.kind == .member) whole.kind.with_types.of else whole;
        const written = one.kind.call.arguments;
        // It is only for this call, and not for those in its arguments.
        const handler = builder.handler;
        builder.handler = null;
        switch (program.types.calls.get(one).?) {
            .function => |id| try builder.callFunction(one.at, id, null, written, wanted, handler),
            .method => |id| {
                const parameter = program.types.signatures[id].parameters[0];
                const member = target.kind.member;
                if (!parameter.bare().isObject()) return builder.callFunction(one.at, id, try cases.inFront(builder, member.of, member.optional), written, wanted, handler);
                const self: steps.Operand = if (!member.optional and parameter.hasStar()) try builder.argument(member.of, parameter, false) else self: {
                    const found = try objects.inFront(builder, member.of, member.optional);
                    break :self if (parameter.hasStar()) .{ .move = found } else .{ .copy = found };
                };
                try builder.callFunction(one.at, id, self, written, wanted, handler);
            },
            .init => |id| try builder.callFunction(one.at, id, .{ .copy = wanted.? }, written, null, handler),
            .from_c => {
                const address = try builder.operand(written[0]);
                try builder.step(one.at, .{ .text_at = .{ .to = wanted orelse try builder.variable("value", .string), .address = address } });
            },
            .own => |own| try values.call(builder, one.at, own, target.kind.member.of, target.kind.member.optional, written, wanted),
            .log => try shown.log(builder, one.at, written[0]),
            .case => |found| try cases.make(builder, one.at, found, written, wanted),
            .given => |found| {
                const of = target.kind.member;
                const value = if (found.what == .from) try builder.operand(written[0]) else try cases.inFront(builder, of.of, of.optional);
                _ = try given.call(builder, one.at, .{ .enumeration = found.enumeration, .what = found.what }, &.{value}, wanted);
            },
            .copy => try copying.copy(builder, one.at, wanted.?, try objects.inFront(builder, target.kind.member.of, target.kind.member.optional), true),
        }
    }

    /// The step for a call, behind those for its arguments. `first` is the object of a method, or the one that an `init` makes. If the function can
    /// fail, `handler` says what happens then, and the block that is open afterwards is the one with the result.
    pub fn callFunction(builder: *Builder, at: files.Range, id: declarations.FunctionId, first: ?steps.Operand, written: []const *tree.Expression, to: ?steps.VariableId, handler: ?failing.Handler) Error!void {
        const program = builder.program;
        const parameters = program.types.signatures[id].parameters;
        const takes = program.types.signatures[id].takes;
        const skipped: usize = if (first == null) 0 else 1;
        const behind = skipped + written.len;
        // A C function can get more than it has parameters.
        const arguments = try program.arena.alloc(steps.Operand, @max(parameters.len, behind));
        if (first) |object| arguments[0] = object;
        // What stands on the list only until the function gets it.
        var held: std.ArrayList(usize) = .empty;
        if (first) |object| if (object == .move) try builder.holdFor(at, object.move, written, &held);
        for (written, arguments[skipped..behind], skipped.., 1..) |value, *found, position, next| {
            found.* = if (position < parameters.len) try builder.argument(value, parameters[position], position < takes.len and takes[position]) else try builder.operand(value);
            if (found.* == .move) try builder.holdFor(value.at, found.move, written[next..], &held);
        }
        for (arguments[behind..], behind..) |*found, position| found.* = try builder.leftOut(at, id, position);
        // The memory of a `new` has waited for the arguments.
        if (first) |object| if (object == .copy and program.declared.functions[id].kind == .init and builder.variables.items[object.copy].type.hasStar() and leaving.anyLeaves(builder, written)) {
            try builder.step(at, .{ .new = .{ .to = object.copy } });
        };
        if (program.types.results[id].gives_part) for (arguments) |one| if (one == .copy) try leaving.addPlain(builder, at, one.copy);
        const number = try program.number(.{ .function = id });
        // Without a `try` or `catch` of its own, it stands in a `try` block.
        const handled = handler orelse if (program.types.signatures[id].exception != null) failing.handlerAround(builder) else {
            try builder.step(at, .{ .call = .{ .to = to, .function = number, .arguments = arguments } });
            while (held.pop()) |position| leaving.handedOn(builder, position);
            return;
        };
        const place = try failing.placeFor(builder, id, to);
        const exception = try handled.placeFor(builder, program.types.signatures[id].exception.?);
        try builder.step(at, .{ .call = .{ .to = place, .function = number, .arguments = arguments, .exception = exception } });
        while (held.pop()) |position| leaving.handedOn(builder, position);
        const is_new = program.declared.functions[id].kind == .init and builder.variables.items[first.?.copy].type.hasStar();
        try failing.divide(builder, at, handled, exception, if (is_new) first.?.copy else null);
        if (place != to) try failing.keep(builder, at, to.?, place.?);
    }

    /// Makes sure that a new `*User` ends if one of the values behind it leaves before a function gets it. One that has a name belongs to the program.
    fn holdFor(builder: *Builder, at: files.Range, id: steps.VariableId, others: []const *tree.Expression, held: *std.ArrayList(usize)) Error!void {
        if (id >= builder.written and leaving.anyLeaves(builder, others)) try held.append(builder.program.arena, try leaving.hold(builder, at, id));
    }

    /// A value for a parameter. Only a parameter with a `*` gets the object for good (M10a), and in generic code one that is kept (`is_taken`). That one is
    /// made here, and the function moves it to where it belongs.
    fn argument(builder: *Builder, value: *const tree.Expression, wanted: Type, is_taken: bool) Error!steps.Operand {
        if (is_taken) return .{ .move = try objects.forTaking(builder, value, wanted) };
        const own = builder.program.types.expressions.get(value) orelse wanted;
        if (own.bare() != wanted.bare() and traits.isTrait(builder.program.types, wanted)) {
            // A `Square` where a `Shape` is needed: the function gets a value of the trait, which is a variable of its own.
            const result = try builder.variable("object", wanted);
            builder.variables.items[result].is_name = !wanted.hasStar();
            try objects.store(builder, result, expressions.withoutGroups(value));
            return if (wanted.hasStar()) .{ .move = result } else .{ .copy = result };
        }
        return if (wanted.hasStar()) .{ .move = try objects.handOn(builder, value) } else builder.operand(value);
    }

    /// The value for an argument that a call leaves out, by its position in the signature. A default that is known needs no function.
    pub fn leftOut(builder: *Builder, at: files.Range, function: declarations.FunctionId, position: usize) Error!steps.Operand {
        const program = builder.program;
        const source = program.declared.functions[function];
        const types = program.types.signatures[function].parameters;
        const parameter = position - (types.len - source.parameters.len);
        return builder.defaultValue(at, types[position], source.parameters[parameter].default.?, .{ .default = .{ .function = function, .parameter = @intCast(parameter) } });
    }

    /// The value of a default, by a call of the function that calculates it, unless it is known.
    pub fn defaultValue(builder: *Builder, at: files.Range, kind: Type, default: *const tree.Expression, wanted: Wanted) Error!steps.Operand {
        if (builder.program.types.known.contains(default)) return builder.operand(default);
        const value = try builder.variable("value", kind);
        if (expressions.withoutGroups(default).kind == .missing) {
            builder.variables.items[value].is_name = !kind.hasStar();
            try optional.setMissing(builder, at, value);
            return if (kind.hasStar()) .{ .move = value } else .{ .copy = value };
        }
        try builder.step(at, .{ .call = .{ .to = value, .function = try builder.program.number(wanted), .arguments = &.{} } });
        if (kind.hasStar()) return .{ .move = value };
        try leaving.addVariable(builder, at, value);
        return .{ .copy = value };
    }

    /// The left side of an operator. For `p.x += 1`, the field has been read already, as `p` is calculated only once (V4d).
    pub const Left = union(enum) { value: *const tree.Expression, made: steps.Operand };

    fn leftSide(builder: *Builder, left: Left) Error!steps.Operand {
        return switch (left) {
            .value => |value| builder.operand(value),
            .made => |made| made,
        };
    }

    /// Makes the steps for an operator with two sides, which are calculated from left to right as well.
    pub fn between(builder: *Builder, at: files.Range, to: steps.VariableId, sign: tree.Sign, left: Left, right: *const tree.Expression) Error!void {
        if (sign == .@"+" or sign == .@"-") {
            if (if (left == .value) builder.realProduct(left.value) else null) |product| {
                const a = try builder.operand(product.kind.between.left);
                const b = try builder.operand(product.kind.between.right);
                const c = try builder.operand(right);
                return builder.step(at, .{ .combined = .{ .to = to, .sign = sign, .product_first = true, .a = a, .b = b, .c = c } });
            }
            if (builder.realProduct(right)) |product| {
                const c = try builder.leftSide(left);
                const a = try builder.operand(product.kind.between.left);
                const b = try builder.operand(product.kind.between.right);
                return builder.step(at, .{ .combined = .{ .to = to, .sign = sign, .product_first = false, .a = a, .b = b, .c = c } });
            }
        }
        const a = try builder.leftSide(left);
        const b = try builder.operand(right);
        if (left == .value) if (builder.program.types.comparisons.get(left.value)) |found| return values.compare(builder, at, to, found, a, b);
        if (a.kind(builder.variables.items).enumeration()) |id| return given.compare(builder, at, to, sign, id, a, b);
        try builder.step(at, .{ .between = .{ .to = to, .sign = sign, .left = a, .right = b } });
    }

    /// The expression `a * b` without its brackets, if this is a product of numbers with a point that can be combined with a sum (V4e). A product that is
    /// known has been rounded already, and so has one that becomes a `double` after it was calculated as a `float`.
    fn realProduct(builder: *const Builder, value: *const tree.Expression) ?*const tree.Expression {
        const types = builder.program.types;
        if (types.known.contains(value) or types.conversions.contains(value)) return null;
        const inner = expressions.withoutGroups(value);
        if (inner.kind != .between or inner.kind.between.sign != .@"*") return null;
        return if (numbers.isReal(types.expressions.get(inner).?)) inner else null;
    }

    /// `a && b` and `a || b` calculate the right side only if the left one leaves the answer open. So the right side gets a block of
    /// its own. If the left one decides alone, the result is known: `false` for `&&` and `true` for `||`.
    fn onlyIfNeeded(builder: *Builder, one: *const tree.Expression) Error!steps.Operand {
        const sides = one.kind.between;
        const is_and = sides.sign == .@"&&";
        const result = try builder.variable("value", .bool);
        const right = try builder.newBlock();
        const decided = try builder.newBlock();
        const behind = try builder.newBlock();
        if (is_and) try builder.decide(sides.left, right, decided) else try builder.decide(sides.left, decided, right);
        builder.begin(right);
        const first = builder.ends.items.len;
        try builder.store(one.at, result, sides.right);
        try leaving.close(builder, first);
        builder.end(.{ .goto = behind });
        builder.begin(decided);
        try builder.step(one.at, .{ .assign = .{ .to = result, .value = .{ .known = .{ .type = .bool, .value = .{ .truth = !is_and } } } } });
        builder.end(.{ .goto = behind });
        builder.begin(behind);
        return .{ .copy = result };
    }

    /// Goes to the block `yes` if a `bool` is true, and to `no` otherwise. An `&&`, an `||` or a `!` in it only decides about the way and
    /// never becomes a value of its own, which would be tested a second time (fault 17).
    pub fn decide(builder: *Builder, value: *const tree.Expression, yes: steps.BlockId, no: steps.BlockId) Error!void {
        const inner = expressions.withoutGroups(value);
        if (!builder.program.types.known.contains(value)) {
            if (isOnlyIfNeeded(inner)) {
                const sides = inner.kind.between;
                const right = try builder.newBlock();
                if (sides.sign == .@"&&") try builder.decide(sides.left, right, no) else try builder.decide(sides.left, yes, right);
                builder.begin(right);
                return builder.decide(sides.right, yes, no);
            }
            if (inner.kind == .before and inner.kind.before.sign == .@"!") return builder.decide(inner.kind.before.value, no, yes);
            if (checked.askedFor(inner)) |asked| {
                const is_there = inner.kind.between.sign == .@"!=";
                return optional.decide(builder, inner.at, asked, if (is_there) yes else no, if (is_there) no else yes);
            }
        }
        builder.end(.{ .branch = .{ .condition = try builder.alone(value), .yes = yes, .no = no } });
    }

    /// Calculates a condition or its like, and ends the objects without a name in it at once, since the ways part behind it (M1a).
    pub fn alone(builder: *Builder, value: *const tree.Expression) Error!steps.Operand {
        const first = builder.ends.items.len;
        const found = try builder.operand(value);
        try leaving.close(builder, first);
        return found;
    }

    /// Makes a value that a step can work with, after its conversion if there is one.
    pub fn operand(builder: *Builder, value: *const tree.Expression) Error!steps.Operand {
        const types = builder.program.types;
        if (types.given_to_c.get(expressions.withoutGroups(value))) |id| return .{ .known = .{ .type = .ptr, .value = .{ .function = try builder.program.number(.{ .function = id }) } } };
        if (types.expressions.get(value).?.bare().isObject()) return .{ .copy = try objects.object(builder, value) };
        const to = types.conversions.get(value);
        if (types.known.get(value)) |known| {
            const kind = to orelse types.expressions.get(value).?;
            if (known == .case and kind != types.expressions.get(value).? and exception_types.isAny(builder.program.declared, kind)) {
                const packed_one = try builder.variable("value", kind);
                try all_exceptions.pack(builder, value.at, packed_one, .{ .known = .{ .type = types.expressions.get(value).?, .value = known } });
                return .{ .copy = packed_one };
            }
            return .{ .known = .{ .type = kind, .value = if (to != null) constants.convert(known, types.expressions.get(value).?, kind).value else known } };
        }
        const plain = try builder.unconverted(expressions.withoutGroups(value));
        const kind = to orelse return plain;
        const fitting = try builder.variable("value", kind);
        try all_exceptions.fit(builder, value.at, fitting, plain);
        return .{ .copy = fitting };
    }

    /// The same before the conversion. What a step calculates gets a variable of its own.
    fn unconverted(builder: *Builder, inner: *const tree.Expression) Error!steps.Operand {
        if (inner.kind == .name) {
            const id = builder.program.meanings.names.get(inner).?.variable;
            if (!builder.program.types.taken.contains(inner)) return .{ .copy = id };
            const value = try builder.variable("value", builder.program.types.expressions.get(inner).?);
            try builder.step(inner.at, .{ .value = .{ .to = value, .from = .{ .of = id, .path = &.{} } } });
            return .{ .copy = value };
        }
        if (isOnlyIfNeeded(inner)) return builder.onlyIfNeeded(inner);
        const result = try builder.variable("value", builder.program.types.expressions.get(inner).?);
        try builder.calculate(inner, result);
        return .{ .copy = result };
    }
};

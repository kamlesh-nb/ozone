//! From the middle form to machine code, with LLVM.
//!
//! A `steps.Program` comes in, and an object file goes out, which `linker.zig` makes a program of. Each step is translated for itself.
//! There is nothing to decide here: what happens in which order stands in the steps, and how fast code comes of it is a matter for
//! the optimiser of LLVM.

const std = @import("std");
const builtin = @import("builtin");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const functions = @import("../summaries/functions.zig");
const Type = @import("../types/table.zig").Type;
const linker = @import("linker.zig");
const files = @import("../source/files.zig");
const types = @import("../types/numbers.zig");
const numbers = @import("numbers.zig");
const Stops = @import("stop.zig").Stops;
const Heap = @import("heap.zig").Heap;
const Lines = @import("lines.zig").Lines;
const enums = @import("enums.zig");
const texts = @import("texts.zig");
const arrays = @import("arrays.zig");
const tables = @import("tables.zig");
const fast_loops = @import("fast_loops.zig");
const failing = @import("failing.zig");
const c_functions = @import("c_functions.zig");
const instructions = @import("instructions.zig");
const bytes = @import("bytes.zig");
const apart = @import("apart.zig");

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;

pub const Options = struct {
    /// Lets LLVM make the program faster, with `--release`.
    release: bool = false,
    /// Adds checks of all memory that the program uses, with `--asan`.
    asan: bool = false,
    /// Lets the program count its objects from `new`, and say at its end whether some are left, with `--leaks`.
    leaks: bool = false,
};

/// Every error here is a fault of the compiler (E0903) or of its installation, and never one of the program.
pub const Error = error{ OutOfMemory, NoTarget, WrongCode, NotOptimised, NotWritten };

/// Translates a program and writes it as an object file to `path`, and the table of its lines to `table`. If something fails, `reason` has what LLVM says about it.
pub fn writeObject(arena: std.mem.Allocator, program: steps.Program, source: files.Sources, options: Options, path: [:0]const u8, table: [:0]const u8, reason: *[]const u8) Error!void {
    const context = core.LLVMContextCreate();
    defer core.LLVMContextDispose(context);
    const machine = try thisComputer(options.release);
    defer llvm.target_machine.LLVMDisposeTargetMachine(machine);

    const module = core.LLVMModuleCreateWithNameInContext("ozone", context);
    defer core.LLVMDisposeModule(module);
    const triple = llvm.target_machine.LLVMGetTargetMachineTriple(machine);
    defer core.LLVMDisposeMessage(triple);
    core.LLVMSetTarget(module, triple);
    const layout = llvm.target_machine.LLVMCreateTargetDataLayout(machine);
    defer llvm.target.LLVMDisposeTargetData(layout);
    llvm.target.LLVMSetModuleDataLayout(module, layout);

    const builder = core.LLVMCreateBuilderInContext(context);
    defer core.LLVMDisposeBuilder(builder);
    var generator: Generator = .{ .arena = arena, .context = context, .module = module, .builder = builder, .program = program, .layout = layout, .summaries = try functions.find(arena, program), .asan = options.asan, .release = options.release, .stops = try .prepare(arena, context, module, builder, source), .heap = .{ .counts = options.leaks }, .lines = try .prepare(arena, context, module, builder) };
    try generator.translate();

    var message: [*c]u8 = null;
    if (llvm.analysis.LLVMVerifyModule(module, .LLVMReturnStatusAction, &message) != 0) {
        reason.* = try arena.dupe(u8, std.mem.span(message));
        core.LLVMDisposeMessage(message);
        return error.WrongCode;
    }
    core.LLVMDisposeMessage(message);
    if (options.release) {
        bytes.widen(module, context, builder);
        try run(module, machine, "default<O3>");
    }
    if (options.asan) {
        try run(module, machine, "asan");
        generator.acceptRuntime();
    }
    try generator.lines.number();
    message = null;
    if (llvm.target_machine.LLVMTargetMachineEmitToFile(machine, module, path.ptr, .LLVMObjectFile, &message) != 0) {
        reason.* = try arena.dupe(u8, std.mem.span(message));
        core.LLVMDisposeMessage(message);
        return error.NotWritten;
    }
    try generator.lines.write(machine, path, table, reason);
}

/// The processor and the system on which the compiler runs. It does not use what only this processor has, so that the program
/// also runs on others of its kind.
fn thisComputer(release: bool) Error!llvm.types.LLVMTargetMachineRef {
    llvm.target.LLVMInitializeAllTargetInfos();
    llvm.target.LLVMInitializeAllTargets();
    llvm.target.LLVMInitializeAllTargetMCs();
    llvm.target.LLVMInitializeAllAsmPrinters();
    if (release) actLikeC();
    const own = llvm.target_machine.LLVMGetDefaultTargetTriple();
    defer core.LLVMDisposeMessage(own);
    // On a Mac, LLVM would take the version of the running system, and the program would need that one or a newer one.
    const triple = if (builtin.target.os.tag == .macos) @tagName(builtin.target.cpu.arch) ++ "-apple-macosx" ++ linker.oldest_macos else own;
    var target: llvm.types.LLVMTargetRef = null;
    var message: [*c]u8 = null;
    if (llvm.target_machine.LLVMGetTargetFromTriple(triple, &target, &message) != 0) {
        core.LLVMDisposeMessage(message);
        return error.NoTarget;
    }
    const level: llvm.types.LLVMCodeGenOptLevel = if (release) .LLVMCodeGenLevelAggressive else .LLVMCodeGenLevelNone;
    const machine = llvm.target_machine.LLVMCreateTargetMachine(target, triple, "generic", "", level, .LLVMRelocPIC, .LLVMCodeModelDefault) orelse return error.NoTarget;
    if (!release) {
        // LLVM has two ways to choose instructions quickly. The one that it takes by itself on ARM becomes very slow in a long function (fault 27).
        llvm.target_machine.LLVMSetTargetMachineGlobalISel(machine, 0);
        llvm.target_machine.LLVMSetTargetMachineFastISel(machine, 1);
    }
    return machine;
}

extern fn LLVMParseCommandLineOptions(count: c_int, words: [*]const [*:0]const u8, overview: ?[*:0]const u8) void;
var acts_like_c = false;

/// Lets a loop that works on several values at once do four such steps in each round on a Mac with ARM, as C does there. LLVM takes two for a processor that it
/// does not know. It also turns a choice between two values into a jump for such a processor, which is slow where nobody can foresee the answer, as in a search
/// (fault 81). Naming the processor would change both, but also makes some programs nearly twice as slow. LLVM accepts an option only once.
fn actLikeC() void {
    if (acts_like_c or builtin.target.os.tag != .macos or builtin.target.cpu.arch != .aarch64) return;
    acts_like_c = true;
    LLVMParseCommandLineOptions(3, &.{ "ozone", "-force-target-max-vector-interleave=4", "-aarch64-select-opt=false" }, null);
}

/// Lets LLVM go over the whole module, with the passes that it calls by these names.
fn run(module: llvm.types.LLVMModuleRef, machine: llvm.types.LLVMTargetMachineRef, passes: [:0]const u8) Error!void {
    const options = llvm.transform.LLVMCreatePassBuilderOptions();
    defer llvm.transform.LLVMDisposePassBuilderOptions(options);
    const failed = llvm.transform.LLVMRunPasses(module, passes.ptr, machine, options) orelse return;
    llvm.errors.LLVMConsumeError(failed);
    return error.NotOptimised;
}

pub const Generator = struct {
    arena: std.mem.Allocator,
    context: llvm.types.LLVMContextRef,
    module: llvm.types.LLVMModuleRef,
    builder: llvm.types.LLVMBuilderRef,
    program: steps.Program,
    /// How large types are on the processor of the program.
    layout: llvm.types.LLVMTargetDataRef,
    /// What each function does with its arguments.
    summaries: []const functions.Summary,
    asan: bool,
    /// Whether some loops get a second form that is faster.
    release: bool,
    /// What ends the program with a message.
    stops: Stops,
    /// What makes and ends the objects from `new`.
    heap: Heap,
    /// To which line the code belongs.
    lines: Lines,
    /// The functions of LLVM, by the numbers of ours.
    functions: []Value = &.{},
    /// The functions around ours that C calls, by the numbers of ours.
    for_c: std.AutoHashMapUnmanaged(steps.FunctionId, Value) = .empty,
    /// The tables of the traits, and the functions that stand in them in place of one that gets something in registers.
    tables: tables.Tables = .empty,
    through: std.AutoHashMapUnmanaged(steps.FunctionId, Value) = .empty,
    /// Where each variable of the current function lies.
    places: []Value = &.{},
    /// Where the step stands in the program that is translated now, for a message when a position is outside of an array.
    at: files.Range = .{ .start = 0, .end = 0 },
    /// The variable that counts the rounds which `fast_loops.zig` is making.
    at_index: ?steps.VariableId = null,
    /// Whether the block that is made now belongs to a loop with only one way through its rounds.
    is_straight: bool = false,
    /// Where a trial collects the signs of what did not fit, for numbers with 8, 16, 32 and 64 bits.
    signs: [4]Value = @splat(null),
    /// What the last call that can fail has given back about that.
    status: Value = null,

    fn translate(generator: *Generator) Error!void {
        generator.functions = try generator.arena.alloc(Value, generator.program.used);
        // All of them come first, as each can call any other.
        const used = generator.program.functions[0..generator.program.used];
        for (used, generator.functions, 0..) |one, *made, id| made.* = try generator.declare(one, @intCast(id));
        for (used, generator.functions, 0..) |one, made, id| if (one.c == null and one.through == null) try generator.function(one, made, @intCast(id));
        try generator.start();
        generator.lines.finish();
    }

    /// Makes a function without its content. Nothing outside of the program can call it, so LLVM may change or remove it.
    fn declare(generator: *Generator, one: steps.Function, id: steps.FunctionId) Error!Value {
        // An instruction is written where it is called.
        if (one.c) |c| return if (c.isInstruction()) null else c_functions.declare(generator, one);
        // Which function a call through a trait leads to stands in a table.
        if (one.through != null) return null;
        // With a dot in front of it, the name can never be that of a C function such as `exit`.
        const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.{s}", .{one.name}, 0);
        const made = core.LLVMAddFunction(generator.module, name.ptr, try generator.functionType(one, id));
        core.LLVMSetLinkage(made, .LLVMInternalLinkage);
        generator.watch(made);
        // The place for the result is new, so nothing else in the function can mean it.
        if (generator.resultInPlace(one)) core.LLVMAddAttributeAtIndex(made, 1, generator.mark("noalias"));
        if (failing.inPlace(generator, one)) core.LLVMAddAttributeAtIndex(made, core.LLVMCountParams(made), generator.mark("noalias"));
        return made;
    }

    /// Whether the result is an object that is made in the place of the caller, who passes its address in front of the arguments. A small one
    /// comes back in registers, which is a lot faster.
    pub fn resultInPlace(generator: *Generator, one: steps.Function) bool {
        const kind = one.variables[one.result orelse return false].type;
        return kind.isObjectOrMissing() and !givesPart(one) and (kind.hasQuestion() or !generator.isSmall(kind));
    }

    /// Whether the result is the address of an object that belongs to an argument (M12).
    fn givesPart(one: steps.Function) bool {
        return if (one.result) |id| one.variables[id].is_name else false;
    }

    /// Whether an object fits into registers, as C decides it: up to 16 bytes. LLVM uses a register for each number, so there can only be few.
    /// An object without bytes goes by its address, because the checks of memory cannot stand a load of nothing (fault 26).
    fn isSmall(generator: *Generator, kind: Type) bool {
        const size = llvm.target.LLVMABISizeOfType(generator.layout, generator.typeFor(kind));
        return size > 0 and size <= 16 and generator.countNumbers(kind) <= 4;
    }

    /// How many numbers lie in an object, also in the objects inside of it.
    fn countNumbers(generator: *Generator, kind: Type) usize {
        if (generator.program.isTrait(kind) or kind.isText()) return 2;
        if (kind.hasStar() or kind.isAddress()) return 1;
        var count: usize = @intFromBool(kind.hasQuestion());
        if (kind.bare().enumeration()) |id| return count + enums.countNumbers(generator, id);
        const id = kind.bare().declaration() orelse return count + 1;
        const structure = generator.program.structs[id].?;
        for (structure.fields) |field| count += generator.countNumbers(field.type) * (structure.length orelse 1);
        return count;
    }

    /// Whether a function gets the value of an object and not its address. It must change none of its arguments, not only this one: another
    /// argument can be the same object, and then this one would have to change as well.
    pub fn byValue(generator: *Generator, id: steps.FunctionId, position: usize) bool {
        const kind = generator.program.functions[id].variables[position].type;
        // It is going to be moved, and lies in memory already.
        if (generator.program.functions[id].variables[position].is_taken) return false;
        // Whoever calls a function through a trait does not know which one it is, so everything goes by its address.
        if (generator.program.functions[id].through != null or generator.program.isTrait(kind)) return false;
        if (!kind.isObject() or !generator.isSmall(kind)) return false;
        // If the result is a part of an argument, it has to lie where the caller can find it.
        if (givesPart(generator.program.functions[id])) return false;
        return !generator.summaries[id].uses_addresses and std.mem.indexOfScalar(bool, generator.summaries[id].changes, true) == null;
    }

    pub fn functionType(generator: *Generator, one: steps.Function, id: steps.FunctionId) error{OutOfMemory}!llvm.types.LLVMTypeRef {
        const in_place = generator.resultInPlace(one);
        const more = @intFromBool(failing.inPlace(generator, one));
        const parameters = try generator.arena.alloc(llvm.types.LLVMTypeRef, one.parameter_count + @intFromBool(in_place) + more);
        for (one.variables[0..one.parameter_count], parameters[@intFromBool(in_place)..][0..one.parameter_count]) |parameter, *made| made.* = generator.variableType(parameter);
        for (parameters[@intFromBool(in_place)..][0..one.parameter_count], 0..) |*made, position| {
            if (generator.byValue(id, position)) made.* = generator.typeFor(one.variables[position].type);
        }
        // A function in a table gets only the object, as it knows the type.
        if (one.through != null) parameters[@intFromBool(in_place)] = generator.address();
        if (in_place) parameters[0] = generator.address();
        if (more > 0) parameters[parameters.len - 1] = generator.address();
        const plain: llvm.types.LLVMTypeRef = if (one.result != null and !in_place) generator.variableType(one.variables[one.result.?]) else null;
        const result = if (one.exception != null) failing.resultType(generator, one, plain) else if (plain != null) plain else generator.typeFor(.void);
        return core.LLVMFunctionType(result, parameters.ptr, @intCast(parameters.len), 0);
    }

    pub fn typeFor(generator: *Generator, id: Type) llvm.types.LLVMTypeRef {
        if (generator.program.isTrait(id)) return tables.typeFor(generator);
        // A `?ptr` is the same as a `ptr`, and the address 0 is `undefined`, as `NULL` in C (FF4).
        if (id.hasStar() or id.isAddress()) return generator.address();
        if (id.isText()) return texts.typeFor(generator);
        // `?int` is the number and one byte, which says whether it is there. The smaller part comes last, as in the struct that one would write in C.
        if (id.hasQuestion()) {
            var parts = [_]llvm.types.LLVMTypeRef{ generator.typeFor(id.withoutQuestion()), generator.typeFor(.bool) };
            return core.LLVMStructTypeInContext(generator.context, &parts, parts.len, 0);
        }
        if (types.whole(id)) |form| return core.LLVMIntTypeInContext(generator.context, form.bits);
        if (id.enumeration()) |number| return enums.typeFor(generator, number);
        return switch (id) {
            .void => core.LLVMVoidTypeInContext(generator.context),
            .bool => core.LLVMIntTypeInContext(generator.context, 1),
            .float => core.LLVMFloatTypeInContext(generator.context),
            .double => core.LLVMDoubleTypeInContext(generator.context),
            .decimal => core.LLVMIntTypeInContext(generator.context, 128),
            // An array has its elements in a row, and a struct has its fields in their order, with the gaps that C leaves (Z5).
            _ => {
                const structure = generator.program.structs[id.declaration().?].?;
                const fields = structure.fields;
                if (structure.length) |length| return core.LLVMArrayType(generator.typeFor(fields[0].type), length);
                const inner = generator.arena.alloc(llvm.types.LLVMTypeRef, fields.len) catch @panic("out of memory");
                for (fields, inner) |field, *made| made.* = generator.typeFor(field.type);
                return core.LLVMStructTypeInContext(generator.context, inner.ptr, @intCast(inner.len), 0);
            },
            else => unreachable,
        };
    }

    pub fn address(generator: *Generator) llvm.types.LLVMTypeRef {
        return core.LLVMPointerTypeInContext(generator.context, 0);
    }

    /// What lies in the variable itself: its value, or the address of the object for which it is a name.
    pub fn variableType(generator: *Generator, variable: steps.Variable) llvm.types.LLVMTypeRef {
        return if ((variable.is_name or variable.is_taken) and !generator.program.isTrait(variable.type)) generator.address() else generator.typeFor(variable.type);
    }

    /// The address of the object that a variable has or names.
    pub fn object(generator: *Generator, in: steps.Function, id: steps.VariableId) Value {
        if (generator.program.isTrait(in.variables[id].type)) return tables.object(generator, generator.whole(in, id));
        const own = generator.places[id];
        return if (in.variables[id].is_name or in.variables[id].type.hasStar()) core.LLVMBuildLoad2(generator.builder, generator.address(), own, "") else own;
    }

    /// The address of a field, or of what a variable has. For a `*User`, this is where its address lies.
    fn place(generator: *Generator, in: steps.Function, one: steps.Place) error{OutOfMemory}!Value {
        if (one.path.len == 0 and in.variables[one.of].type.hasStar()) return generator.places[one.of];
        var found = generator.object(in, one.of);
        var kind = in.variables[one.of].type.bare();
        for (one.path, 0..) |position, i| {
            if (i > 0) found = generator.follow(kind, found);
            kind = kind.bare();
            const structure = generator.program.structs[kind.declaration().?].?;
            // Only the last part of the way can lead to an element.
            found = if (structure.length != null) try arrays.place(generator, in, kind, found, one.index.?) else core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), found, position, "");
            kind = structure.fields[position].type;
        }
        return found;
    }

    /// The address of the object, if a place has the type `kind`: a `*User` is followed. For a `*Shape`, this is the whole value with its table.
    pub fn follow(generator: *Generator, kind: Type, at: Value) Value {
        return if (kind.hasStar()) core.LLVMBuildLoad2(generator.builder, generator.typeFor(kind), at, "") else at;
    }

    /// The value of a trait in a place: two addresses.
    fn traitIn(generator: *Generator, in: steps.Function, from: steps.Place) error{OutOfMemory}!Value {
        return if (from.path.len == 0) generator.whole(in, from.of) else generator.follow(generator.typeAt(in, from), try generator.place(in, from));
    }

    /// What a name for the object in a place has if it has the type `wanted`: its address, or the value of a trait.
    fn named(generator: *Generator, in: steps.Function, from: steps.Place, wanted: Type) error{OutOfMemory}!Value {
        const kind = generator.typeAt(in, from);
        if (!generator.program.isTrait(kind)) {
            const at = try generator.addressIn(in, from, wanted.hasQuestion());
            return if (generator.program.isTrait(wanted)) try tables.value(generator, at, kind, wanted) else at;
        }
        const whole_value = try generator.traitIn(in, from);
        return if (generator.program.isTrait(wanted)) whole_value else try tables.narrow(generator, whole_value, kind, wanted);
    }

    pub fn typeAt(generator: *const Generator, in: steps.Function, one: steps.Place) Type {
        var kind = in.variables[one.of].type;
        for (one.path) |position| kind = generator.program.structs[kind.bare().declaration().?].?.fields[position].type;
        return kind;
    }

    /// Lets what a variable has go to another place, byte for byte. Nothing uses the variable after that.
    pub fn move(generator: *Generator, in: steps.Function, to: steps.Place, from: steps.VariableId) error{OutOfMemory}!void {
        const kind = in.variables[from].type;
        const target = try generator.place(in, to);
        if (kind.hasStar()) {
            _ = core.LLVMBuildStore(generator.builder, try generator.named(in, .{ .of = from, .path = &.{} }, generator.typeAt(in, to)), target);
            return;
        }
        const wanted = generator.typeAt(in, to);
        const is_whole = wanted == kind;
        generator.copyBytes(if (is_whole) kind else kind.bare(), target, generator.object(in, from));
        if (!is_whole and wanted.hasQuestion()) generator.setThere(wanted, target, true);
    }

    // ---- Objects that can be missing ----

    // A `?*User` is an address, and 0 if there is no object. A `?User` in a field or in a variable that has its object itself is the object with one
    // byte behind it. A name is always an address, so a function does not have to know where the object lies.

    /// Whether there is something in a `?T`.
    fn isThere(generator: *Generator, in: steps.Function, from: steps.Place) error{OutOfMemory}!Value {
        const kind = generator.typeAt(in, from);
        if (generator.program.isTrait(kind)) return generator.isAddress(tables.object(generator, try generator.traitIn(in, from)));
        const is_plain = !kind.bare().isObject();
        const is_name = from.path.len == 0 and in.variables[from.of].is_name;
        // A text begins with its address.
        if (kind.isAddress() or kind.isText()) return generator.isAddress(core.LLVMBuildLoad2(generator.builder, generator.address(), try generator.place(in, from), ""));
        if (is_plain or !kind.hasStar() and !is_name) return core.LLVMBuildLoad2(generator.builder, generator.typeFor(.bool), try generator.half(in, from, 1), "");
        return generator.isAddress(generator.follow(kind, try generator.place(in, from)));
    }

    pub fn isAddress(generator: *Generator, at: Value) Value {
        return core.LLVMBuildICmp(generator.builder, .LLVMIntNE, at, core.LLVMConstNull(generator.address()), "");
    }

    /// Whether the byte behind a `?User` says that there is one.
    pub fn hasByte(generator: *Generator, kind: Type, at: Value) Value {
        const byte = core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), at, 1, "");
        return core.LLVMBuildLoad2(generator.builder, generator.typeFor(.bool), byte, "");
    }

    fn setThere(generator: *Generator, kind: Type, at: Value, is_there: bool) void {
        const byte = core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), at, 1, "");
        _ = core.LLVMBuildStore(generator.builder, core.LLVMConstInt(generator.typeFor(.bool), @intFromBool(is_there), 0), byte);
    }

    /// Puts `undefined` where an object can be. `at` is the place, and not what an address in it leads to.
    fn setMissing(generator: *Generator, kind: Type, is_address: bool, at: Value) void {
        if (!is_address) return generator.setThere(kind, at, false);
        _ = core.LLVMBuildStore(generator.builder, core.LLVMConstNull(if (generator.program.isTrait(kind)) generator.typeFor(kind) else generator.address()), at);
    }

    /// The address of the object in a place. If it can be missing and somebody wants to know that, the address is 0 then.
    fn addressIn(generator: *Generator, in: steps.Function, from: steps.Place, can_miss: bool) error{OutOfMemory}!Value {
        const kind = generator.typeAt(in, from);
        const at = generator.follow(kind, try generator.place(in, from));
        const is_address = kind.hasStar() or from.path.len == 0 and in.variables[from.of].is_name;
        if (!can_miss or is_address or !kind.hasQuestion()) return at;
        return core.LLVMBuildSelect(generator.builder, generator.hasByte(kind, at), at, core.LLVMConstNull(generator.address()), "");
    }

    pub fn copyBytes(generator: *Generator, id: Type, to: Value, from: Value) void {
        const kind = generator.typeFor(id);
        const alignment = llvm.target.LLVMABIAlignmentOfType(generator.layout, kind);
        const size = core.LLVMConstInt(generator.typeFor(.long), llvm.target.LLVMABISizeOfType(generator.layout, kind), 0);
        _ = core.LLVMBuildMemCpy(generator.builder, to, alignment, from, alignment, size);
    }

    /// A new block in the function that is being made.
    pub fn newBlock(generator: *Generator, name: [*:0]const u8) llvm.types.LLVMBasicBlockRef {
        const inside = core.LLVMGetBasicBlockParent(core.LLVMGetInsertBlock(generator.builder));
        return core.LLVMAppendBasicBlockInContext(generator.context, inside, name);
    }

    /// The parts of a template as texts.
    fn shownParts(generator: *Generator, in: steps.Function, parts: []const steps.Operand) Error![]const Value {
        const all = try generator.arena.alloc(Value, parts.len);
        for (parts, all) |part, *made| made.* = try texts.shown(generator, part.kind(in.variables), try generator.operand(in, part));
        return all;
    }

    /// Gives a variable its own text, if it has one and not only looks at it. The bits of the value are there already.
    fn keepText(generator: *Generator, in: steps.Function, id: steps.VariableId) Error!void {
        if (!in.variables[id].only_looks) try texts.own(generator, in.variables[id].type, generator.places[id]);
    }

    fn function(generator: *Generator, one: steps.Function, made: Value, number: steps.FunctionId) Error!void {
        // The variables get their places in front of the first block, so that they are made only once.
        core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "variables"));
        generator.places = try generator.arena.alloc(Value, one.variables.len);
        const in_place = generator.resultInPlace(one);
        try generator.lines.begin(made, one.name, generator.stops.source.at(one.at.start).name);
        for (one.variables, generator.places, 0..) |variable, *own, id| {
            if (in_place and id == one.result.?) {
                own.* = core.LLVMGetParam(made, 0);
                continue;
            }
            if (failing.inPlace(generator, one) and id == one.exception.?) {
                own.* = core.LLVMGetLastParam(made);
                continue;
            }
            if (variable.is_taken) {
                own.* = core.LLVMGetParam(made, @intCast(id + @intFromBool(in_place)));
                continue;
            }
            const name = try generator.arena.dupeZ(u8, variable.name);
            own.* = core.LLVMBuildAlloca(generator.builder, generator.variableType(variable), name.ptr);
        }
        for (generator.places[0..one.parameter_count], 0..) |own, position| {
            // The object stays where the caller has made it.
            if (one.variables[position].is_taken) continue;
            const argument = core.LLVMGetParam(made, @intCast(position + @intFromBool(in_place)));
            if (generator.byValue(number, position)) {
                // The variable stays a name, now for a place in this function.
                const object_here = core.LLVMBuildAlloca(generator.builder, generator.typeFor(one.variables[position].type), "object");
                _ = core.LLVMBuildStore(generator.builder, argument, object_here);
                _ = core.LLVMBuildStore(generator.builder, object_here, own);
            } else _ = core.LLVMBuildStore(generator.builder, argument, own);
        }
        const blocks = try generator.arena.alloc(llvm.types.LLVMBasicBlockRef, one.blocks.len);
        for (blocks) |*block| block.* = core.LLVMAppendBasicBlockInContext(generator.context, made, "b");
        const loops: std.AutoHashMapUnmanaged(steps.BlockId, *fast_loops.Loop) = if (generator.release) try fast_loops.find(generator, one) else .empty;
        if (loops.count() > 0) fast_loops.begin(generator);
        // Every way to the head of such a loop comes to its trial first.
        const heads = try generator.arena.dupe(llvm.types.LLVMBasicBlockRef, blocks);
        var each = loops.iterator();
        while (each.next()) |entry| {
            const loop = entry.value_ptr.*;
            try fast_loops.prepare(generator, one, loop);
            blocks[entry.key_ptr.*] = loop.start;
        }
        _ = core.LLVMBuildBr(generator.builder, blocks[0]);

        const straight = try fast_loops.straight(generator, one);
        for (one.blocks, heads, 0..) |block, made_block, id| {
            generator.is_straight = straight.isSet(id);
            core.LLVMPositionBuilderAtEnd(generator.builder, made_block);
            for (block.steps) |inner| try generator.step(one, inner);
            switch (block.end) {
                .fail => failing.giveException(generator, one),
                .failed => |failed| _ = core.LLVMBuildCondBr(generator.builder, failing.hasFailed(generator), blocks[failed.yes], blocks[failed.no]),
                .@"return" => if (one.exception != null) {
                    failing.giveResult(generator, one, in_place);
                } else {
                    _ = if (one.result != null and !in_place) core.LLVMBuildRet(generator.builder, generator.whole(one, one.result.?)) else core.LLVMBuildRetVoid(generator.builder);
                },
                .goto => |to| {
                    const loop = loops.get(to);
                    const is_next = loop != null and loop.?.body[loop.?.body.len - 1] == id;
                    _ = core.LLVMBuildBr(generator.builder, if (is_next) loop.?.next else blocks[to]);
                },
                .branch => |branch| _ = core.LLVMBuildCondBr(generator.builder, try generator.operand(one, branch.condition), blocks[branch.yes], blocks[branch.no]),
                .choose => |choose| {
                    const made_switch = core.LLVMBuildSwitch(generator.builder, try generator.operand(one, choose.value), blocks[choose.otherwise], @intCast(choose.cases.len));
                    for (choose.cases) |case| core.LLVMAddCase(made_switch, try generator.operand(one, case.value), blocks[case.to]);
                },
            }
        }
        each = loops.iterator();
        while (each.next()) |entry| try fast_loops.make(generator, one, entry.value_ptr.*, heads[entry.key_ptr.*], heads[entry.value_ptr.*.body[0]]);
    }

    pub fn step(generator: *Generator, in: steps.Function, one: steps.Step) Error!void {
        const line = generator.stops.lineAt(one.at.start);
        try generator.lines.at(line);
        generator.at = one.at;
        switch (one.kind) {
            .assign => |assign| if (isNothing(assign.value)) {
                const to = in.variables[assign.to];
                generator.setMissing(to.type, to.is_name or to.type.hasStar(), generator.places[assign.to]);
            } else {
                _ = core.LLVMBuildStore(generator.builder, try generator.operand(in, assign.value), generator.places[assign.to]);
                if (assign.value == .copy) try generator.keepText(in, assign.to);
            },
            .between => |between| {
                const left = try generator.operand(in, between.left);
                const right = try generator.operand(in, between.right);
                const result = if (between.left.kind(in.variables).isText())
                    if (between.sign == .@"+") try texts.join(generator, one.at, left, right, between.left == .move) else texts.compare(generator, between.sign, left, right)
                else
                    try numbers.between(generator, one.at, between.sign, between.left.kind(in.variables), left, between.right.kind(in.variables), right, generator.is_straight and between.left == .copy and between.left.copy == between.to);
                _ = core.LLVMBuildStore(generator.builder, result, generator.places[between.to]);
            },
            .combined => |combined| {
                const a = try generator.operand(in, combined.a);
                const b = try generator.operand(in, combined.b);
                const result = numbers.combined(generator, combined.sign, combined.product_first, combined.a.kind(in.variables), a, b, try generator.operand(in, combined.c));
                _ = core.LLVMBuildStore(generator.builder, result, generator.places[combined.to]);
            },
            .count => |count| {
                const result = numbers.next(generator, in.variables[count.to].type, generator.load(in, count.to));
                _ = core.LLVMBuildStore(generator.builder, result, generator.places[count.to]);
            },
            .before => |before| {
                const result = try numbers.before(generator, one.at, before.sign, before.value.kind(in.variables), try generator.operand(in, before.value));
                _ = core.LLVMBuildStore(generator.builder, result, generator.places[before.to]);
            },
            .fit => |fit| {
                const from = fit.value.kind(in.variables);
                const to = in.variables[fit.to].type;
                const inner = to.withoutQuestion();
                const value = try generator.operand(in, fit.value);
                const fitting = if (from == inner or from == .str) value else numbers.fit(generator, from, inner, value);
                const result = if (to.hasQuestion()) generator.present(to, fitting) else fitting;
                _ = core.LLVMBuildStore(generator.builder, result, generator.places[fit.to]);
                if (fit.value == .copy) try generator.keepText(in, fit.to);
            },
            .cast => |cast| {
                const result = try numbers.cast(generator, one.at, cast.value.kind(in.variables), in.variables[cast.to].type, try generator.operand(in, cast.value));
                _ = core.LLVMBuildStore(generator.builder, result, generator.places[cast.to]);
            },
            .call => |call| {
                const target = generator.program.functions[call.function];
                if (target.c != null) return generator.callC(in, call, target);
                const in_place = generator.resultInPlace(target);
                const more = @intFromBool(failing.inPlace(generator, target));
                const arguments = try generator.arena.alloc(Value, call.arguments.len + @intFromBool(in_place) + more);
                if (more > 0) arguments[arguments.len - 1] = generator.places[call.exception.?];
                if (in_place) arguments[0] = generator.object(in, call.to.?);
                for (call.arguments, arguments[@intFromBool(in_place)..][0..call.arguments.len], target.variables[0..call.arguments.len], 0..) |argument, *value, parameter, position| {
                    // Only who asks for a `?User` wants to know whether there is one.
                    value.* = if (argument == .copy and parameter.type.hasQuestion() and parameter.is_name)
                        try generator.named(in, .{ .of = argument.copy, .path = &.{} }, parameter.type)
                    else
                        try generator.operand(in, argument);
                    if (generator.byValue(call.function, position)) value.* = core.LLVMBuildLoad2(generator.builder, generator.typeFor(parameter.type), value.*, "");
                }
                const called = try generator.functionType(target, call.function);
                const reached = if (target.through) |position| reached: {
                    const self = &arguments[@intFromBool(in_place)];
                    const found = tables.function(generator, self.*, position);
                    self.* = tables.object(generator, self.*);
                    break :reached found;
                } else generator.functions[call.function];
                const given = core.LLVMBuildCall2(generator.builder, called, reached, arguments.ptr, @intCast(arguments.len), "");
                const result = if (call.exception) |id| failing.take(generator, target, given, generator.places[id], in_place) else given;
                if (call.to) |to| if (!in_place) {
                    // A name gets the address itself, and does not lead to where the result goes.
                    const target_place = if (givesPart(target)) generator.places[to] else try generator.place(in, .{ .of = to, .path = &.{} });
                    _ = core.LLVMBuildStore(generator.builder, result, target_place);
                };
            },
            .read => |read| {
                const kind = generator.typeFor(in.variables[read.to].type);
                const value = core.LLVMBuildLoad2(generator.builder, kind, try generator.place(in, read.from), "");
                apart.mark(generator, in, read.from, value);
                _ = core.LLVMBuildStore(generator.builder, value, generator.places[read.to]);
                try generator.keepText(in, read.to);
            },
            .has => |has| {
                _ = core.LLVMBuildStore(generator.builder, try generator.isThere(in, has.from), generator.places[has.to]);
            },
            .value => |value| {
                const found = core.LLVMBuildLoad2(generator.builder, generator.typeFor(in.variables[value.to].type), try generator.half(in, value.from, 0), "");
                _ = core.LLVMBuildStore(generator.builder, found, generator.places[value.to]);
                if (!value.takes_all) try generator.keepText(in, value.to);
            },
            .set => |set| if (isNothing(set.value)) {
                const kind = generator.typeAt(in, set.to);
                generator.setMissing(kind, kind.hasStar(), try generator.place(in, set.to));
            } else {
                const value = try generator.operand(in, set.value);
                const at = try generator.place(in, set.to);
                const kind = generator.typeAt(in, set.to);
                if (set.ends_old) try texts.end(generator, kind, at);
                apart.mark(generator, in, set.to, core.LLVMBuildStore(generator.builder, value, at));
                if (set.value == .copy) try texts.own(generator, kind, at);
            },
            .length => |length| {
                _ = core.LLVMBuildStore(generator.builder, texts.shortLength(generator, try generator.operand(in, length.of)), generator.places[length.to]);
            },
            .byte => |byte| {
                const of = try generator.operand(in, byte.of);
                const found = try texts.byte(generator, one.at, of, byte.position.kind(in.variables), try generator.operand(in, byte.position));
                _ = core.LLVMBuildStore(generator.builder, found, generator.places[byte.to]);
            },
            .template => |template| {
                const made = try texts.template(generator, one.at, try generator.shownParts(in, template.parts), template.parts[0] == .move);
                _ = core.LLVMBuildStore(generator.builder, made, generator.places[template.to]);
            },
            .print => |printed| texts.print(generator, try generator.shownParts(in, printed.parts)),
            .text_at => |found| _ = core.LLVMBuildStore(generator.builder, try texts.fromC(generator, one.at, try generator.operand(in, found.address)), generator.places[found.to]),
            .name => |name| {
                const found = try generator.named(in, name.from, in.variables[name.to].type);
                _ = core.LLVMBuildStore(generator.builder, found, generator.places[name.to]);
            },
            .room => |room| _ = core.LLVMBuildStore(generator.builder, try generator.place(in, room.in), generator.places[room.to]),
            .full => |full| {
                const kind = generator.typeAt(in, full);
                if (kind.hasQuestion() and !kind.hasStar()) generator.setThere(kind, try generator.place(in, full), true);
            },
            .drop => {},
            // Nothing but zeros is an empty text without memory, the first case of an enum with such texts, and a `?T` without a value.
            .blank => |field| _ = core.LLVMBuildStore(generator.builder, core.LLVMConstNull(generator.typeFor(generator.typeAt(in, field))), try generator.place(in, field)),
            .end_in => |field| {
                const kind = generator.typeAt(in, field);
                if (generator.program.hasText(kind)) return texts.end(generator, kind, try generator.place(in, field));
                try generator.heap.end(generator, kind, generator.follow(kind, try generator.place(in, field)));
            },
            .free => |id| generator.heap.giveBack(generator, generator.object(in, id)),
            .new => |new| _ = core.LLVMBuildStore(generator.builder, try generator.heap.make(generator, one.at, in.variables[new.to].type.bare()), generator.places[new.to]),
            .move => |inner| try generator.move(in, inner.to, inner.from),
            .replace => |inner| {
                const kind = generator.typeAt(in, inner.to);
                try generator.heap.end(generator, kind, generator.follow(kind, try generator.place(in, inner.to)));
                try generator.move(in, inner.to, inner.from);
            },
            .end => |id| if (generator.program.hasText(in.variables[id].type)) try texts.end(generator, in.variables[id].type, generator.places[id]) else try generator.heap.end(generator, in.variables[id].type, generator.load(in, id)),
            .pack => |pack| {
                const values = try generator.arena.alloc(Value, pack.values.len);
                for (pack.values, values) |value, *made| made.* = try generator.operand(in, value);
                enums.pack(generator, in.variables[pack.to].type.enumeration().?, pack.case, values, generator.places[pack.to]);
                for (pack.values, 0..) |value, position| if (value == .copy) {
                    const at = enums.place(generator, in.variables[pack.to].type.enumeration().?, pack.case, @intCast(position), generator.places[pack.to]);
                    try texts.own(generator, in.variables[value.copy].type, at);
                };
            },
            .list => |list| try arrays.list(generator, in, list.to, list.values),
            .fill => |fill| try arrays.fill(generator, in, fill.to, fill.value),
            .end_first => |some| try arrays.endFirst(generator, in, some.of, some.count),
            .which => |which| {
                const id = which.value.kind(in.variables).enumeration().?;
                _ = core.LLVMBuildStore(generator.builder, enums.number(generator, id, try generator.operand(in, which.value)), generator.places[which.to]);
            },
            .unpack => |unpack| {
                const id = in.variables[unpack.from].type.enumeration().?;
                const at = enums.place(generator, id, unpack.case, unpack.position, generator.places[unpack.from]);
                const found = core.LLVMBuildLoad2(generator.builder, generator.typeFor(in.variables[unpack.to].type), at, "");
                _ = core.LLVMBuildStore(generator.builder, found, generator.places[unpack.to]);
                try generator.keepText(in, unpack.to);
            },
            .note => |how| {
                const number = generator.typeFor(.uint);
                const place_here = try generator.lines.place(line);
                generator.callRuntime("ozone_note", &.{ core.LLVMConstInt(number, place_here, 0), core.LLVMConstInt(number, @intFromEnum(how), 0) });
            },
            .end_trace => |trace| generator.callRuntime("ozone_end_trace", &.{core.LLVMConstInt(generator.typeFor(.uint), @intFromBool(trace.is_beneath), 0)}),
            .trace => |trace| {
                // Once for the number of bytes, and once more to write them.
                var parameters = [_]llvm.types.LLVMTypeRef{generator.address()};
                const kind = core.LLVMFunctionType(generator.typeFor(.uint), &parameters, 1, 0);
                const count = generator.stops.call("ozone_trace", kind, &.{core.LLVMConstNull(generator.address())});
                const made = texts.blank(generator, count);
                _ = generator.stops.call("ozone_trace", kind, &.{texts.bytes(generator, made)});
                _ = core.LLVMBuildStore(generator.builder, made, generator.places[trace.to]);
            },
            .address => |one_address| _ = core.LLVMBuildStore(generator.builder, generator.object(in, one_address.of), generator.places[one_address.to]),
            .at_address => |found| _ = core.LLVMBuildStore(generator.builder, try generator.operand(in, found.address), generator.places[found.to]),
            .copy => |copy| {
                const to = generator.object(in, copy.to);
                generator.copyBytes(in.variables[copy.to].type.bare(), to, generator.object(in, copy.from));
                try texts.own(generator, in.variables[copy.to].type.bare(), to);
            },
        }
    }

    /// Calls a C function. An object that can be missing is an address or 0, as for every other function.
    fn callC(generator: *Generator, in: steps.Function, one: @FieldType(@FieldType(steps.Step, "kind"), "call"), target: steps.Function) Error!void {
        const values = try generator.arena.alloc(Value, one.arguments.len);
        const kinds = try generator.arena.alloc(Type, one.arguments.len);
        for (one.arguments, values, kinds, 0..) |argument, *value, *kind, position| {
            kind.* = argument.kind(in.variables);
            const can_miss = position < target.parameter_count and target.variables[position].type.hasQuestion() and target.variables[position].is_name;
            value.* = if (argument == .copy and can_miss) try generator.addressIn(in, .{ .of = argument.copy, .path = &.{} }, true) else try generator.operand(in, argument);
        }
        const result = if (target.c.?.isInstruction()) instructions.call(generator, target.name, values) else try c_functions.call(generator, target, generator.functions[one.function], kinds, values);
        if (one.to) |to| _ = core.LLVMBuildStore(generator.builder, result, generator.places[to]);
    }

    fn isNothing(one: steps.Operand) bool {
        return one == .known and one.known.value == .missing and one.known.type.bare().isObject();
    }

    pub fn operand(generator: *Generator, in: steps.Function, one: steps.Operand) error{OutOfMemory}!Value {
        return switch (one) {
            .known => |known| if (known.value == .missing)
                core.LLVMConstNull(generator.typeFor(known.type))
            else if (known.type.hasQuestion())
                generator.present(known.type, try generator.operand(in, .{ .known = .{ .type = known.type.withoutQuestion(), .value = known.value } }))
            else switch (known.value) {
                .whole => |value| core.LLVMConstInt(generator.typeFor(known.type), @truncate(@as(u128, @bitCast(value))), 1),
                .decimal => |value| core.LLVMConstIntOfArbitraryPrecision(generator.typeFor(.decimal), 2, &[_]u64{ @truncate(@as(u128, @bitCast(value))), @truncate(@as(u128, @bitCast(value)) >> 64) }),
                .real => |value| core.LLVMConstReal(generator.typeFor(known.type), value),
                .truth => |yes| core.LLVMConstInt(generator.typeFor(.bool), @intFromBool(yes), 0),
                .case => |number| enums.known(generator, known.type.enumeration().?, number),
                .text => |text| texts.known(generator, text),
                .function => |id| try c_functions.addressFor(generator, id),
                .missing => unreachable,
            },
            .copy => |id| generator.load(in, id),
            .move => |id| if (generator.program.hasText(in.variables[id].type)) generator.whole(in, id) else generator.load(in, id),
        };
    }

    /// A `?T` that has this value.
    fn present(generator: *Generator, kind: Type, value: Value) Value {
        if (kind.isAddress() or kind.isText()) return value;
        const with_value = core.LLVMBuildInsertValue(generator.builder, core.LLVMGetUndef(generator.typeFor(kind)), value, 0, "");
        return core.LLVMBuildInsertValue(generator.builder, with_value, core.LLVMConstInt(generator.typeFor(.bool), 1, 0), 1, "");
    }

    /// The address of the value in a `?T`, or of the byte behind it that says whether there is one.
    fn half(generator: *Generator, in: steps.Function, from: steps.Place, position: u32) error{OutOfMemory}!Value {
        // A `?ptr` has only one part, and a `?string` those of a text.
        const kind = generator.typeAt(in, from);
        if (kind.isAddress() or kind.isText()) return try generator.place(in, from);
        return core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), try generator.place(in, from), position, "");
    }

    /// What a step gets from a variable: its value, or the address of its object.
    fn load(generator: *Generator, in: steps.Function, id: steps.VariableId) Value {
        return if (in.variables[id].type.bare().isObject() and !generator.program.isTrait(in.variables[id].type)) generator.object(in, id) else generator.whole(in, id);
    }

    /// All that lies in a variable: a value, an address, or an object that is small enough for the registers.
    pub fn whole(generator: *Generator, in: steps.Function, id: steps.VariableId) Value {
        return core.LLVMBuildLoad2(generator.builder, generator.variableType(in.variables[id]), generator.places[id], "");
    }

    /// Makes the `main` that the system calls. It calls ours and gives its result to the system, or 0 if it gives nothing (P1).
    fn start(generator: *Generator) Error!void {
        const int = generator.typeFor(.int);
        const made = core.LLVMAddFunction(generator.module, "main", core.LLVMFunctionType(int, null, 0, 0));
        generator.watch(made);
        core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "start"));
        try generator.lines.begin(made, "", "");
        // With `--asan`, the checks of memory have a message of their own when the stack is full.
        if (!generator.asan) generator.callRuntime("ozone_begin", &.{});
        const ours = generator.program.functions[0];
        const type_of_ours = try generator.functionType(ours, 0);
        const zero = core.LLVMConstInt(int, 0, 0);
        if (ours.exception) |id| {
            const exception = core.LLVMBuildAlloca(generator.builder, generator.typeFor(ours.variables[id].type), "exception");
            var arguments = [_]Value{exception};
            const given = core.LLVMBuildCall2(generator.builder, type_of_ours, generator.functions[0], &arguments, core.LLVMCountParams(generator.functions[0]), "");
            const status = failing.take(generator, ours, given, exception, false);
            const failed = core.LLVMAppendBasicBlockInContext(generator.context, made, "failed");
            const fine = core.LLVMAppendBasicBlockInContext(generator.context, made, "fine");
            _ = core.LLVMBuildCondBr(generator.builder, failing.hasFailed(generator), failed, fine);
            core.LLVMPositionBuilderAtEnd(generator.builder, failed);
            try generator.showFailure(ours.variables[id].type, exception);
            try generator.heap.report(generator);
            _ = core.LLVMBuildRet(generator.builder, core.LLVMConstInt(int, 1, 0));
            core.LLVMPositionBuilderAtEnd(generator.builder, fine);
            try generator.heap.report(generator);
            _ = core.LLVMBuildRet(generator.builder, if (ours.result == null) zero else status);
            return;
        }
        const status = core.LLVMBuildCall2(generator.builder, type_of_ours, generator.functions[0], null, 0, "");
        try generator.heap.report(generator);
        _ = core.LLVMBuildRet(generator.builder, if (ours.result == null) zero else status);
    }

    /// Prints the exception with which `main` has failed: its name, what its `message` says, and the trace (R16).
    fn showFailure(generator: *Generator, kind: Type, exception: Value) Error!void {
        const id = kind.enumeration().?;
        const value = core.LLVMBuildLoad2(generator.builder, generator.typeFor(kind), exception, "");
        const enumeration = generator.program.enums[id].?;
        var name = core.LLVMConstNull(generator.address());
        for (enumeration.cases, 0..) |case, number| {
            const word = try std.fmt.allocPrintSentinel(generator.arena, "{s}.{s}", .{ enumeration.name, case.name }, 0);
            const is_this = core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, enums.number(generator, id, value), core.LLVMConstInt(generator.typeFor(.uint), number, 0), "");
            name = core.LLVMBuildSelect(generator.builder, is_this, core.LLVMBuildGlobalStringPtr(generator.builder, word.ptr, ""), name, "");
        }
        const message = generator.program.message.?;
        var arguments = [_]Value{value};
        const text = core.LLVMBuildCall2(generator.builder, try generator.functionType(generator.program.functions[message], message), generator.functions[message], &arguments, 1, "");
        generator.callRuntime("ozone_failed", &.{ name, texts.bytes(generator, text), texts.length(generator, text) });
        const said = core.LLVMBuildAlloca(generator.builder, texts.typeFor(generator), "message");
        _ = core.LLVMBuildStore(generator.builder, text, said);
        try texts.end(generator, .string, said);
        try texts.end(generator, kind, exception);
    }

    /// Calls a function of `runtime.zig` that gives nothing back.
    fn callRuntime(generator: *Generator, name: [*:0]const u8, arguments: []const Value) void {
        var parameters: [4]llvm.types.LLVMTypeRef = undefined;
        for (arguments, parameters[0..arguments.len]) |argument, *made| made.* = core.LLVMTypeOf(argument);
        _ = generator.stops.call(name, core.LLVMFunctionType(generator.typeFor(.void), &parameters, @intCast(arguments.len), 0), arguments);
    }

    pub fn print(generator: *Generator, comptime text: []const u8, values: anytype) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(generator.arena, text, values);
    }

    // ---- Checks of memory ----

    fn setMark(generator: *Generator, made: Value, name: [:0]const u8, value: [:0]const u8) void {
        core.LLVMAddAttributeAtIndex(made, 0xFFFF_FFFF, core.LLVMCreateStringAttribute(generator.context, name.ptr, @intCast(name.len), value.ptr, @intCast(value.len)));
    }

    /// Marks each function that is made. The stack can only be read if a function says where the frame of its caller is, as C also does it. With `--asan`,
    /// LLVM checks the memory that the function uses, and without the mark it would silently check nothing.
    pub fn watch(generator: *Generator, made: Value) void {
        generator.setMark(made, "frame-pointer", "non-leaf");
        if (builtin.target.os.tag == .linux) core.LLVMAddAttributeAtIndex(made, 0xFFFF_FFFF, core.LLVMCreateEnumAttribute(generator.context, core.LLVMGetEnumAttributeKindForName("uwtable", 7), 1));
        if (!generator.asan) return;
        core.LLVMAddAttributeAtIndex(made, 0xFFFF_FFFF, generator.mark("sanitize_address"));
    }

    pub fn mark(generator: *Generator, name: [:0]const u8) llvm.types.LLVMAttributeRef {
        return core.LLVMCreateEnumAttribute(generator.context, core.LLVMGetEnumAttributeKindForName(name.ptr, name.len), 0);
    }

    /// LLVM asks the runtime for its version by calling a function. The runtime of Apple can do all that is needed, but does not
    /// have this function, so the program gets one that does nothing.
    fn acceptRuntime(generator: *Generator) void {
        const question = core.LLVMGetNamedFunction(generator.module, "__asan_version_mismatch_check_v8") orelse return;
        core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, question, "yes"));
        _ = core.LLVMBuildRetVoid(generator.builder);
        core.LLVMSetLinkage(question, .LLVMInternalLinkage);
    }
};

//! Which line of the source a place in the finished program belongs to, for the trace of an exception (R12) and for the call stack (P5).
//!
//! The running program does nothing for the call stack, as the addresses to which the functions return lie on the stack anyway. What it needs is a table
//! that leads from such an address to a function and a line, and this file makes that table. LLVM moves the code around, and replaces calls by the
//! function itself, but it takes the line of each instruction along, together with the lines of the calls that it has replaced. So the way is this:
//!
//! 1. `at` gives the instructions of each step their place.
//! 2. When LLVM has optimised everything, `number` gives each call that is left a number for its whole list of places, instead of the line.
//! 3. `line_table.zig` finds out at which address each number ended up.
//! 4. `write` puts all of it into a second object file, from where `runtime.zig` reads it when the program stops.

const std = @import("std");
const llvm = @import("llvm");
const line_table = @import("line_table.zig");

const core = llvm.core;
const debug = llvm.debug;
const Value = llvm.types.LLVMValueRef;
const TypeRef = llvm.types.LLVMTypeRef;
const Location = llvm.types.LLVMMetadataRef;

pub const Error = line_table.Error;

/// A line in a function. `runtime.zig` reads it from the table.
const Place = struct { function: u32, line: u32 };
/// A function by its name, and the name of its file.
const Function = struct { name: []const u8, file: []const u8 };

pub const Lines = struct {
    arena: std.mem.Allocator,
    context: llvm.types.LLVMContextRef,
    module: llvm.types.LLVMModuleRef,
    builder: llvm.types.LLVMBuilderRef,
    /// What LLVM needs to know before an instruction can have a line.
    information: llvm.types.LLVMDIBuilderRef,
    file: Location,
    kind: Location,
    /// The functions with a line in the table. The number 0 is one without a name, for what the compiler has made itself and nobody should see.
    functions: std.ArrayList(Function) = .empty,
    /// The places, and the number of each. 0 is no place.
    places: std.AutoArrayHashMapUnmanaged(Place, void) = .empty,
    /// Those that are left when LLVM has optimised everything. Their positions here are the numbers in the finished program.
    used: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// The lists of places, one behind the other, with a 0 behind each of them, and where each one begins. 0 is the empty list.
    chains: std.ArrayList(u32) = .empty,
    known: std.StringHashMapUnmanaged(u32) = .empty,
    /// The function that is being made.
    current: Location = null,

    pub fn prepare(arena: std.mem.Allocator, context: llvm.types.LLVMContextRef, module: llvm.types.LLVMModuleRef, builder: llvm.types.LLVMBuilderRef) error{OutOfMemory}!Lines {
        const information = debug.LLVMCreateDIBuilder(module);
        const file = debug.LLVMDIBuilderCreateFile(information, "ozone", 4, "", 0);
        _ = debug.LLVMDIBuilderCreateCompileUnit(information, .LLVMDWARFSourceLanguageC99, file, "ozone", 4, 0, "", 0, 0, "", 0, .LLVMDWARFEmissionLineTablesOnly, 0, 0, 0, "", 0, "", 0);
        var lines: Lines = .{ .arena = arena, .context = context, .module = module, .builder = builder, .information = information, .file = file, .kind = debug.LLVMDIBuilderCreateSubroutineType(information, file, null, 0, .LLVMDIFlagZero) };
        const whole = core.LLVMInt32TypeInContext(context);
        for ([_][:0]const u8{ "Debug Info Version", "Dwarf Version" }, [_]u64{ 3, 4 }) |name, version| {
            core.LLVMAddModuleFlag(module, .LLVMModuleFlagBehaviorWarning, name.ptr, name.len, core.LLVMValueAsMetadata(core.LLVMConstInt(whole, version, 0)));
        }
        try lines.functions.append(arena, .{ .name = "", .file = "" });
        try lines.places.put(arena, .{ .function = 0, .line = 0 }, {});
        try lines.used.put(arena, 0, {});
        try lines.chains.append(arena, 0);
        return lines;
    }

    // ---- While the code is made ----

    /// Begins a function. Without a name, no message ever shows it.
    pub fn begin(lines: *Lines, made: Value, name: []const u8, file: []const u8) error{OutOfMemory}!void {
        if (name.len > 0) try lines.functions.append(lines.arena, .{ .name = name, .file = file });
        lines.beginInside(made);
    }

    /// Leaves the function that is being made for one that only the compiler knows, such as the end of an object. No message shows it, but what it calls.
    pub fn beginInside(lines: *Lines, made: Value) void {
        lines.current = lines.describe(made);
        lines.set(0);
    }

    /// Where the builder stands, for `goBack`.
    pub const Position = struct { function: Location, location: Location };

    pub fn position(lines: *const Lines) Position {
        return .{ .function = lines.current, .location = core.LLVMGetCurrentDebugLocation2(lines.builder) };
    }

    pub fn goBack(lines: *Lines, to: Position) void {
        lines.current = to.function;
        core.LLVMSetCurrentDebugLocation2(lines.builder, to.location);
    }

    fn describe(lines: *Lines, made: Value) Location {
        const found = debug.LLVMDIBuilderCreateFunction(lines.information, lines.file, "", 0, "", 0, lines.file, 0, lines.kind, 1, 1, 0, .LLVMDIFlagZero, 0);
        debug.LLVMSetSubprogram(made, found);
        return found;
    }

    /// The place of a line in the function that is being made.
    pub fn place(lines: *Lines, line: usize) error{OutOfMemory}!u32 {
        const found = try lines.places.getOrPut(lines.arena, .{ .function = @intCast(lines.functions.items.len - 1), .line = @intCast(line) });
        return @intCast(found.index);
    }

    /// What is made from now on belongs to this line.
    pub fn at(lines: *Lines, line: usize) error{OutOfMemory}!void {
        lines.set(try lines.place(line));
    }

    fn set(lines: *Lines, number_of_place: u32) void {
        core.LLVMSetCurrentDebugLocation2(lines.builder, debug.LLVMDIBuilderCreateDebugLocation(lines.context, number_of_place, 0, lines.current, null));
    }

    /// Has to be called behind the last function. LLVM may make one call out of two that do the same, and then it would belong to no line, so each call
    /// gets the mark that forbids it.
    pub fn finish(lines: *Lines) void {
        debug.LLVMDIBuilderFinalize(lines.information);
        debug.LLVMDisposeDIBuilder(lines.information);
        const name = "nomerge";
        const mark = core.LLVMCreateEnumAttribute(lines.context, core.LLVMGetEnumAttributeKindForName(name, name.len), 0);
        var all: Instructions = .init(lines.module);
        while (all.next()) |one| if (isRealCall(one)) core.LLVMAddCallSiteAttribute(one, 0xFFFF_FFFF, mark);
    }

    // ---- When LLVM has optimised it ----

    /// Gives each call the number of its places as its line, and takes the line from everything else. A `note` has the number of its place as an argument.
    pub fn number(lines: *Lines) error{OutOfMemory}!void {
        const note = core.LLVMGetNamedFunction(lines.module, "ozone_note");
        var all: Instructions = .init(lines.module);
        while (all.next()) |one| {
            const location = debug.LLVMInstructionGetDebugLoc(one) orelse continue;
            if (!isRealCall(one)) {
                debug.LLVMInstructionSetDebugLoc(one, null);
                continue;
            }
            if (core.LLVMGetCalledValue(one) == note) {
                const given = core.LLVMGetOperand(one, 0);
                core.LLVMSetOperand(one, 0, core.LLVMConstInt(core.LLVMTypeOf(given), try lines.numberInProgram(@intCast(core.LLVMConstIntGetZExtValue(given))), 0));
            }
            const scope = debug.LLVMGetSubprogram(all.function);
            const found = try lines.chain(location);
            // A line has to be more than 0, because 0 is none.
            debug.LLVMInstructionSetDebugLoc(one, debug.LLVMDIBuilderCreateDebugLocation(lines.context, found + 1, 0, scope, null));
        }
    }

    /// The list of places for a location: its own, and those of the calls that were replaced by the function in which it stood.
    fn chain(lines: *Lines, location: Location) error{OutOfMemory}!u32 {
        const start = lines.chains.items.len;
        var next = location;
        while (next) |one| : (next = debug.LLVMDILocationGetInlinedAt(one)) {
            const found = debug.LLVMDILocationGetLine(one);
            if (found != 0) try lines.chains.append(lines.arena, try lines.numberInProgram(found));
        }
        if (lines.chains.items.len == start) return 0;
        const found = try lines.known.getOrPut(lines.arena, try lines.arena.dupe(u8, std.mem.sliceAsBytes(lines.chains.items[start..])));
        if (found.found_existing) {
            lines.chains.shrinkRetainingCapacity(start);
            return found.value_ptr.*;
        }
        found.value_ptr.* = @intCast(start);
        try lines.chains.append(lines.arena, 0);
        return @intCast(start);
    }

    fn numberInProgram(lines: *Lines, id: u32) error{OutOfMemory}!u32 {
        return @intCast((try lines.used.getOrPut(lines.arena, id)).index);
    }

    /// Whether an instruction calls a function. LLVM has many own ones that only look like calls.
    fn isRealCall(one: Value) bool {
        if (core.LLVMIsACallInst(one) == null) return false;
        const called = core.LLVMIsAFunction(core.LLVMGetCalledValue(one));
        return called == null or core.LLVMGetIntrinsicID(called) == 0;
    }

    // ---- When the object file is written ----

    /// Writes the table for the object file `object` to another one.
    pub fn write(lines: *Lines, machine: llvm.types.LLVMTargetMachineRef, object: [:0]const u8, path: [:0]const u8, reason: *[]const u8) Error!void {
        const found = found: {
            var buffer: llvm.types.LLVMMemoryBufferRef = null;
            var message: [*c]u8 = null;
            if (core.LLVMCreateMemoryBufferWithContentsOfFile(object.ptr, &buffer, &message) != 0) return error.NotWritten;
            defer core.LLVMDisposeMemoryBuffer(buffer);
            break :found line_table.read(lines.arena, lines.context, buffer) catch |failed| {
                reason.* = "the table of lines cannot be read";
                return failed;
            };
        };
        const module = core.LLVMModuleCreateWithNameInContext("ozone.table", lines.context);
        defer core.LLVMDisposeModule(module);
        const layout = llvm.target_machine.LLVMCreateTargetDataLayout(machine);
        defer llvm.target.LLVMDisposeTargetData(layout);
        llvm.target.LLVMSetModuleDataLayout(module, layout);
        const triple = llvm.target_machine.LLVMGetTargetMachineTriple(machine);
        defer core.LLVMDisposeMessage(triple);
        core.LLVMSetTarget(module, triple);
        try lines.fill(module, found);
        var message: [*c]u8 = null;
        if (llvm.target_machine.LLVMTargetMachineEmitToFile(machine, module, path.ptr, .LLVMObjectFile, &message) != 0) {
            reason.* = try lines.arena.dupe(u8, std.mem.span(message));
            core.LLVMDisposeMessage(message);
            return error.NotWritten;
        }
    }

    /// Makes the constants of which the table consists, in the order that `runtime.zig` expects.
    fn fill(lines: *Lines, module: llvm.types.LLVMModuleRef, found: line_table.Table) error{OutOfMemory}!void {
        const arena = lines.arena;
        const whole = core.LLVMInt32TypeInContext(lines.context);
        const long = core.LLVMInt64TypeInContext(lines.context);
        var written: std.StringHashMapUnmanaged(Value) = .empty;
        // LLVM has removed many functions, so those that are left get new numbers.
        var with_place: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        const places = try arena.alloc(u32, 2 * lines.used.count());
        for (lines.used.keys(), 0..) |id, i| {
            const one = lines.places.keys()[id];
            places[2 * i] = @intCast((try with_place.getOrPut(arena, one.function)).index);
            places[2 * i + 1] = one.line;
        }
        const functions = try arena.alloc(Value, with_place.count());
        for (with_place.keys(), functions) |id, *made| {
            const one = lines.functions.items[id];
            const file = try written.getOrPut(arena, one.file);
            if (!file.found_existing) file.value_ptr.* = try lines.text(module, one.file);
            var parts = [_]Value{ try lines.text(module, one.name), file.value_ptr.* };
            made.* = core.LLVMConstStructInContext(lines.context, &parts, parts.len, 0);
        }
        var calls: std.ArrayList(u32) = .empty;
        var before: u32 = 0;
        for (found.rows) |row| {
            if (row.line == 0 or row.line == before) continue;
            before = row.line;
            const from: i32 = @intCast(@as(i64, @bitCast(row.address -% found.main)));
            try calls.appendSlice(arena, &.{ @bitCast(from), row.line - 1 });
        }
        var parts = [_]Value{
            constant(module, core.LLVMConstArray(core.LLVMTypeOf(functions[0]), functions.ptr, @intCast(functions.len))),
            constant(module, try lines.numbers(whole, places)),
            constant(module, try lines.numbers(whole, calls.items)),
            core.LLVMConstInt(long, calls.items.len / 2, 0),
            constant(module, try lines.numbers(whole, lines.chains.items)),
            core.LLVMAddFunction(module, "main", core.LLVMFunctionType(whole, null, 0, 0)),
            core.LLVMConstInt(long, found.end -% found.main, 0),
        };
        const table = constant(module, core.LLVMConstStructInContext(lines.context, &parts, parts.len, 0));
        core.LLVMSetLinkage(table, .LLVMExternalLinkage);
        core.LLVMSetValueName2(table, "ozone_table", "ozone_table".len);
    }

    fn numbers(lines: *Lines, whole: TypeRef, values: []const u32) error{OutOfMemory}!Value {
        const made = try lines.arena.alloc(Value, values.len);
        for (values, made) |value, *one| one.* = core.LLVMConstInt(whole, value, 0);
        return core.LLVMConstArray(whole, made.ptr, @intCast(made.len));
    }

    fn text(lines: *Lines, module: llvm.types.LLVMModuleRef, content: []const u8) error{OutOfMemory}!Value {
        return constant(module, core.LLVMConstStringInContext(lines.context, (try lines.arena.dupeZ(u8, content)).ptr, @intCast(content.len), 0));
    }
};

fn constant(module: llvm.types.LLVMModuleRef, value: Value) Value {
    const made = core.LLVMAddGlobal(module, core.LLVMTypeOf(value), "");
    core.LLVMSetInitializer(made, value);
    core.LLVMSetLinkage(made, .LLVMPrivateLinkage);
    core.LLVMSetGlobalConstant(made, 1);
    return made;
}

/// All instructions of a module, one after the other.
const Instructions = struct {
    function: Value,
    block: llvm.types.LLVMBasicBlockRef = null,
    instruction: Value = null,

    fn init(module: llvm.types.LLVMModuleRef) Instructions {
        const first = core.LLVMGetFirstFunction(module);
        return .{ .function = first, .block = if (first) |one| core.LLVMGetFirstBasicBlock(one) else null };
    }

    fn next(all: *Instructions) ?Value {
        if (all.instruction) |one| {
            all.instruction = core.LLVMGetNextInstruction(one);
            if (all.instruction == null) all.block = core.LLVMGetNextBasicBlock(all.block);
        }
        while (all.instruction == null) {
            if (all.block) |block| {
                all.instruction = core.LLVMGetFirstInstruction(block);
                if (all.instruction == null) all.block = core.LLVMGetNextBasicBlock(block);
                continue;
            }
            all.function = core.LLVMGetNextFunction(all.function orelse return null);
            all.block = core.LLVMGetFirstBasicBlock(all.function orelse return null);
        }
        return all.instruction;
    }
};

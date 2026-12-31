//! Calling the functions of C, and being called by them (13.3).
//!
//! `generator.zig` comes here for each function that has no blocks. The functions of the program may pass their arguments as they like, since
//! nobody else calls them, but here everything has to be where the C compiler expects it: an object is its address, a text is the address of its
//! bytes, and a number that is smaller than an `int` fills its register. A function of the program that C is going to call gets a small one around
//! it that translates between the two.

const std = @import("std");
const builtin = @import("builtin");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const numbers = @import("../types/numbers.zig");
const Type = @import("../types/table.zig").Type;
const generating = @import("generator.zig");

const Generator = generating.Generator;
const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const TypeRef = llvm.types.LLVMTypeRef;

/// Whether the one who passes a small number fills the rest of the register. It is so in C on every system except for ARM outside of macOS, where
/// the one who gets it must not rely on that.
const fills_registers = builtin.target.cpu.arch != .aarch64 or builtin.target.os.tag == .macos;

/// The type of a value on its way to C or back.
fn typeFor(generator: *Generator, kind: Type) TypeRef {
    return if (kind.isText() or kind.bare().isObject()) generator.address() else generator.typeFor(kind);
}

fn functionType(generator: *Generator, one: steps.Function, takes_more: bool) error{OutOfMemory}!TypeRef {
    const parameters = try generator.arena.alloc(TypeRef, one.parameter_count);
    for (one.variables[0..one.parameter_count], parameters) |parameter, *made| made.* = typeFor(generator, parameter.type);
    const result = typeFor(generator, if (one.result) |id| one.variables[id].type else .void);
    return core.LLVMFunctionType(result, parameters.ptr, @intCast(parameters.len), @intFromBool(takes_more));
}

/// Makes a function known under its name in C. The compiler can need the same one itself, such as `free`, and then there is only one of them.
pub fn declare(generator: *Generator, one: steps.Function) error{OutOfMemory}!Value {
    const name = try generator.arena.dupeZ(u8, one.name);
    const made = core.LLVMGetNamedFunction(generator.module, name.ptr) orelse core.LLVMAddFunction(generator.module, name.ptr, try functionType(generator, one, one.c.?.takes_more));
    var marks: Marks = .{ .generator = generator, .one = one };
    while (marks.next()) |mark| core.LLVMAddAttributeAtIndex(made, mark.index, mark.attribute);
    return made;
}

/// The marks for the numbers that are smaller than an `int`: first that of the result, then those of the parameters.
const Marks = struct {
    generator: *Generator,
    one: steps.Function,
    index: c_uint = 0,

    fn next(marks: *Marks) ?struct { index: c_uint, attribute: llvm.types.LLVMAttributeRef } {
        if (!fills_registers) return null;
        const one = marks.one;
        while (marks.index <= one.parameter_count) {
            const index = marks.index;
            marks.index += 1;
            const id = if (index > 0) index - 1 else one.result orelse continue;
            const kind = one.variables[id].type;
            const form = numbers.whole(kind);
            if (kind != .bool and (form == null or form.?.bits >= 32)) continue;
            return .{ .index = index, .attribute = marks.generator.mark(if (form != null and form.?.has_sign) "signext" else "zeroext") };
        }
        return null;
    }
};

/// Calls a C function. The values are those that the steps have for it.
pub fn call(generator: *Generator, one: steps.Function, function: Value, kinds: []const Type, values: []Value) error{OutOfMemory}!Value {
    for (values, kinds, 0..) |*value, kind, position| {
        if (kind.isText()) value.* = core.LLVMBuildExtractValue(generator.builder, value.*, 0, "");
        if (position >= one.parameter_count) value.* = promoted(generator, kind, value.*);
    }
    const made = core.LLVMBuildCall2(generator.builder, try functionType(generator, one, one.c.?.takes_more), function, values.ptr, @intCast(values.len), "");
    var marks: Marks = .{ .generator = generator, .one = one };
    while (marks.next()) |mark| core.LLVMAddCallSiteAttribute(made, mark.index, mark.attribute);
    return made;
}

/// In the place of the `...`, C only knows `int` and what is larger, and no `float` (FF2).
fn promoted(generator: *Generator, kind: Type, value: Value) Value {
    if (kind == .float) return core.LLVMBuildFPExt(generator.builder, value, generator.typeFor(.double), "");
    const int = generator.typeFor(.int);
    if (kind == .bool) return core.LLVMBuildZExt(generator.builder, value, int, "");
    const form = numbers.whole(kind) orelse return value;
    if (form.bits >= 32) return value;
    return if (form.has_sign) core.LLVMBuildSExt(generator.builder, value, int, "") else core.LLVMBuildZExt(generator.builder, value, int, "");
}

/// The address of a function of the program that C can call (Z14). The small function behind it is made when the first one asks for it.
pub fn addressFor(generator: *Generator, id: steps.FunctionId) error{OutOfMemory}!Value {
    if (generator.for_c.get(id)) |made| return made;
    const one = generator.program.functions[id];
    const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.c.{s}", .{one.name}, 0);
    const made = core.LLVMAddFunction(generator.module, name.ptr, try functionType(generator, one, false));
    core.LLVMSetLinkage(made, .LLVMInternalLinkage);
    generator.watch(made);
    try generator.for_c.put(generator.arena, id, made);
    var marks: Marks = .{ .generator = generator, .one = one };
    while (marks.next()) |mark| core.LLVMAddAttributeAtIndex(made, mark.index, mark.attribute);

    const outside = core.LLVMGetInsertBlock(generator.builder);
    const line = generator.lines.position();
    core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "from C"));
    generator.lines.beginInside(made);
    const values = try generator.arena.alloc(Value, one.parameter_count);
    for (values, 0..) |*value, position| {
        value.* = core.LLVMGetParam(made, @intCast(position));
        if (generator.byValue(id, position)) value.* = core.LLVMBuildLoad2(generator.builder, generator.typeFor(one.variables[position].type), value.*, "");
    }
    const result = core.LLVMBuildCall2(generator.builder, try generator.functionType(one, id), generator.functions[id], values.ptr, @intCast(values.len), "");
    _ = if (one.result == null) core.LLVMBuildRetVoid(generator.builder) else core.LLVMBuildRet(generator.builder, result);
    core.LLVMPositionBuilderAtEnd(generator.builder, outside);
    generator.lines.goBack(line);
    return made;
}

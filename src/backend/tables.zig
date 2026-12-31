//! Values of a trait, and the tables behind them.
//!
//! A `Shape` or a `*Shape` is two addresses: that of the object, and that of the table for its type. The object itself has nothing of it, so a `Square` is
//! as small with traits as without them, and `square.area()` is a direct call. There is one table for each pair of a struct and a trait, and only for
//! those that occur. It begins with the function that ends an object from `new` and gives its memory back, and behind it stand the functions of the trait
//! in their order. As no two tables have the same address, `s as Square` only has to compare it.
//!
//! `generator.zig` comes here whenever a type is a trait. A function gets a small object in registers if nobody can notice it, but a caller that
//! knows only the trait has nothing more than the address. For such a function there is another one in the table, which reads the object first.

const std = @import("std");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const Type = @import("../types/table.zig").Type;
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const TypeRef = llvm.types.LLVMTypeRef;
const Error = error{OutOfMemory};

/// The tables that have been made so far, by their struct and their trait.
pub const Tables = std.AutoHashMapUnmanaged([2]u32, Value);

pub fn typeFor(generator: *Generator) TypeRef {
    var parts = [_]TypeRef{ generator.address(), generator.address() };
    return core.LLVMStructTypeInContext(generator.context, &parts, parts.len, 0);
}

/// The address of the object in a value of a trait.
pub fn object(generator: *Generator, whole: Value) Value {
    return core.LLVMBuildExtractValue(generator.builder, whole, 0, "");
}

/// A value of the trait `trait` for an object of the type `kind`, or for nothing if the address is 0.
pub fn value(generator: *Generator, at: Value, kind: Type, trait: Type) Error!Value {
    const found = try tableFor(generator, kind.bare().declaration().?, trait.bare().declaration().?);
    const with_object = core.LLVMBuildInsertValue(generator.builder, core.LLVMGetUndef(typeFor(generator)), at, 0, "");
    return core.LLVMBuildInsertValue(generator.builder, with_object, found, 1, "");
}

/// The address of the object if its type is `kind`, and 0 otherwise (T5).
pub fn narrow(generator: *Generator, whole: Value, trait: Type, kind: Type) Error!Value {
    const nothing = core.LLVMConstNull(generator.address());
    const structure = kind.bare().declaration().?;
    // If no object of this type ever becomes a value of the trait, it cannot be one.
    const one = generator.program.table(structure, trait.bare().declaration().?) orelse return nothing;
    if (!one.is_used) return nothing;
    const found = try tableFor(generator, structure, trait.bare().declaration().?);
    const is_it = core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, core.LLVMBuildExtractValue(generator.builder, whole, 1, ""), found, "");
    return core.LLVMBuildSelect(generator.builder, is_it, object(generator, whole), nothing, "");
}

/// Ends the object of a `*Shape` and gives its memory back.
pub fn end(generator: *Generator, whole: Value) void {
    var parameters = [_]TypeRef{generator.address()};
    var arguments = [_]Value{object(generator, whole)};
    const kind = core.LLVMFunctionType(generator.typeFor(.void), &parameters, 1, 0);
    _ = core.LLVMBuildCall2(generator.builder, kind, entry(generator, whole, 0), &arguments, 1, "");
}

/// The address of a function that a call through a trait leads to. `position` is that in the trait.
pub fn function(generator: *Generator, whole: Value, position: u32) Value {
    return entry(generator, whole, position + 1);
}

fn entry(generator: *Generator, whole: Value, number: u32) Value {
    const table = core.LLVMBuildExtractValue(generator.builder, whole, 1, "");
    var index = [_]Value{core.LLVMConstInt(generator.typeFor(.long), number, 0)};
    const at = core.LLVMBuildInBoundsGEP2(generator.builder, generator.address(), table, &index, 1, "");
    return core.LLVMBuildLoad2(generator.builder, generator.address(), at, "");
}

fn tableFor(generator: *Generator, structure: u32, trait: u32) Error!Value {
    const found = try generator.tables.getOrPut(generator.arena, .{ structure, trait });
    if (found.found_existing) return found.value_ptr.*;
    const one = generator.program.table(structure, trait).?;
    const all = try generator.arena.alloc(Value, one.functions.len + 1);
    const kind = core.LLVMArrayType(generator.address(), @intCast(all.len));
    const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.{s} as {s}", .{ generator.program.structs[structure].?.name, generator.program.structs[trait].?.name }, 0);
    // It is known before it has its content, as the functions in it can need it again.
    const made = core.LLVMAddGlobal(generator.module, kind, name.ptr);
    found.value_ptr.* = made;
    core.LLVMSetGlobalConstant(made, 1);
    core.LLVMSetLinkage(made, .LLVMInternalLinkage);
    all[0] = try generator.heap.endingNew(generator, .declared(structure));
    for (one.functions, all[1..]) |id, *to| to.* = try reached(generator, id);
    core.LLVMSetInitializer(made, core.LLVMConstArray(generator.address(), all.ptr, @intCast(all.len)));
    return made;
}

/// The function that stands in the table: the one of the struct, or one that brings the small objects among its arguments into registers.
fn reached(generator: *Generator, id: steps.FunctionId) Error!Value {
    const target = generator.program.functions[id];
    const own = generator.functions[id];
    const in_registers = for (0..target.parameter_count) |position| {
        if (generator.byValue(id, position)) break true;
    } else false;
    if (!in_registers) return own;
    if (generator.through.get(id)) |made| return made;

    const own_type = try generator.functionType(target, id);
    const count = core.LLVMCountParams(own);
    const first = @intFromBool(generator.resultInPlace(target));
    const parameters = try generator.arena.alloc(TypeRef, count);
    core.LLVMGetParamTypes(own_type, parameters.ptr);
    for (0..target.parameter_count) |position| if (generator.byValue(id, position)) {
        parameters[position + first] = generator.address();
    };
    const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.{s} through a trait", .{target.name}, 0);
    const made = core.LLVMAddFunction(generator.module, name.ptr, core.LLVMFunctionType(core.LLVMGetReturnType(own_type), parameters.ptr, count, 0));
    core.LLVMSetLinkage(made, .LLVMInternalLinkage);
    generator.watch(made);
    try generator.through.put(generator.arena, id, made);

    const outside = core.LLVMGetInsertBlock(generator.builder);
    const line = generator.lines.position();
    defer generator.lines.goBack(line);
    core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "start"));
    generator.lines.beginInside(made);
    const arguments = try generator.arena.alloc(Value, count);
    for (arguments, 0..) |*argument, position| argument.* = core.LLVMGetParam(made, @intCast(position));
    for (0..target.parameter_count) |position| if (generator.byValue(id, position)) {
        const kind = generator.typeFor(target.variables[position].type);
        arguments[position + first] = core.LLVMBuildLoad2(generator.builder, kind, arguments[position + first], "");
    };
    const given = core.LLVMBuildCall2(generator.builder, own_type, own, arguments.ptr, count, "");
    _ = if (core.LLVMGetTypeKind(core.LLVMGetReturnType(own_type)) == .LLVMVoidTypeKind) core.LLVMBuildRetVoid(generator.builder) else core.LLVMBuildRet(generator.builder, given);
    core.LLVMPositionBuilderAtEnd(generator.builder, outside);
    return made;
}

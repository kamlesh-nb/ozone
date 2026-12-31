//! How enums and exceptions lie in memory, and the steps `pack`, `which` and `unpack`.
//!
//! An enum has the number of its case first and behind it room for what its largest case carries. If no case carries anything, it is only the number,
//! as in C. The case that is in the room lies there like a struct.

const std = @import("std");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const TypeRef = llvm.types.LLVMTypeRef;

// ---- Layout ----

/// The type for the number of the case: a byte, unless there are more cases than it can count.
pub fn numberType(generator: *Generator, id: u32) TypeRef {
    return smallest(generator, casesIn(generator, id).len -| 1);
}

/// The smallest whole type that holds a number.
pub fn smallest(generator: *Generator, most: usize) TypeRef {
    return core.LLVMIntTypeInContext(generator.context, if (most < 1 << 8) 8 else if (most < 1 << 16) 16 else 32);
}

fn casesIn(generator: *const Generator, id: u32) []const steps.EnumCase {
    return generator.program.enums[id].?.cases;
}

/// Whether some case carries something.
pub fn carries(generator: *const Generator, id: u32) bool {
    for (casesIn(generator, id)) |one| if (one.carries.len > 0) return true;
    return false;
}

/// What a case carries, as a struct.
fn caseType(generator: *Generator, case: steps.EnumCase) TypeRef {
    const inner = generator.arena.alloc(TypeRef, case.carries.len) catch @panic("out of memory");
    for (case.carries, inner) |carried, *made| made.* = generator.typeFor(carried.type);
    return core.LLVMStructTypeInContext(generator.context, inner.ptr, @intCast(inner.len), 0);
}

/// How many whole numbers of which size make the room for the largest case. Their size is what the case with the largest alignment needs.
const Room = struct { count: u64, alignment: u32 };

fn room(generator: *Generator, id: u32) Room {
    var size: u64 = 0;
    var alignment: u32 = 1;
    for (casesIn(generator, id)) |one| if (one.carries.len > 0) {
        const kind = caseType(generator, one);
        size = @max(size, llvm.target.LLVMABISizeOfType(generator.layout, kind));
        alignment = @max(alignment, llvm.target.LLVMABIAlignmentOfType(generator.layout, kind));
    };
    return .{ .count = std.math.divCeil(u64, size, alignment) catch unreachable, .alignment = alignment };
}

pub fn typeFor(generator: *Generator, id: u32) TypeRef {
    const first = numberType(generator, id);
    if (!carries(generator, id)) return first;
    const found = room(generator, id);
    var parts = [_]TypeRef{ first, core.LLVMArrayType(core.LLVMIntTypeInContext(generator.context, 8 * found.alignment), @intCast(found.count)) };
    return core.LLVMStructTypeInContext(generator.context, &parts, parts.len, 0);
}

/// How many registers a value would need.
pub fn countNumbers(generator: *Generator, id: u32) usize {
    return if (carries(generator, id)) 1 + room(generator, id).count else 1;
}

// ---- Values ----

/// A case that carries nothing, as a constant.
pub fn known(generator: *Generator, id: u32, case: u32) Value {
    const first = core.LLVMConstInt(numberType(generator, id), case, 0);
    if (!carries(generator, id)) return first;
    const kind = typeFor(generator, id);
    var parts = [_]Value{ first, core.LLVMGetUndef(core.LLVMStructGetTypeAtIndex(kind, 1)) };
    return core.LLVMConstStructInContext(generator.context, &parts, parts.len, 0);
}

/// The number of the case of a value, as a `uint`.
pub fn number(generator: *Generator, id: u32, value: Value) Value {
    const first = if (carries(generator, id)) core.LLVMBuildExtractValue(generator.builder, value, 0, "") else value;
    return core.LLVMBuildZExtOrBitCast(generator.builder, first, generator.typeFor(.uint), "");
}

/// Where a value lies that a case carries. `at` is the address of the enum.
pub fn place(generator: *Generator, id: u32, case: u32, position: u32, at: Value) Value {
    const inside = core.LLVMBuildStructGEP2(generator.builder, typeFor(generator, id), at, 1, "");
    return core.LLVMBuildStructGEP2(generator.builder, caseType(generator, casesIn(generator, id)[case]), inside, position, "");
}

/// Writes a case with what it carries to an address.
pub fn pack(generator: *Generator, id: u32, case: u32, values: []const Value, at: Value) void {
    for (values, 0..) |value, position| {
        _ = core.LLVMBuildStore(generator.builder, value, place(generator, id, case, @intCast(position), at));
    }
    // The number comes first in every enum.
    _ = core.LLVMBuildStore(generator.builder, core.LLVMConstInt(numberType(generator, id), case, 0), at);
}

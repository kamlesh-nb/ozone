//! How arrays lie in memory, and the steps `list`, `fill` and `end first`.
//!
//! The elements lie in a row and nothing else is stored, as in C (Z5), because the length is part of the type. An array is mostly
//! worked with as an object like every other, so only three things are left for this file: the way to an element, which stops the program if there is
//! none at the position (V7), the two steps that make a new array, and going through all elements for `heap.zig` and `texts.zig`.

const std = @import("std");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const numbers = @import("../types/numbers.zig");
const Type = @import("../types/table.zig").Type;
const texts = @import("texts.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const Error = error{OutOfMemory};

/// A position or a length as LLVM wants it for an address.
fn long(generator: *Generator, value: u64) Value {
    return core.LLVMConstInt(generator.typeFor(.long), value, 0);
}

/// The address of an element for which it is certain that it exists. `kind` is the type of the array, and `at` its address.
pub fn elementAt(generator: *Generator, kind: Type, at: Value, position: Value) Value {
    var indices = [_]Value{ long(generator, 0), position };
    return core.LLVMBuildInBoundsGEP2(generator.builder, generator.typeFor(kind), at, &indices, indices.len, "");
}

/// The address of `a[index]`. The program stops if the position is outside, for which one comparison is enough: a number below 0 is a very large one
/// without its sign. A position that is known has been checked by `types/arrays.zig`.
pub fn place(generator: *Generator, in: steps.Function, kind: Type, at: Value, index: steps.Operand) Error!Value {
    const count = generator.program.structs[kind.declaration().?].?.length.?;
    if (index == .known) return elementAt(generator, kind, at, long(generator, @intCast(index.known.value.whole)));
    const form = numbers.whole(index.kind(in.variables)).?;
    // `fast_loops.zig` has asked for all rounds together whether this position is there.
    const is_certain = generator.at_index != null and index == .copy and index.copy == generator.at_index.?;
    const value = try generator.operand(in, index);
    const wide = if (form.bits == 64) value else if (form.has_sign) core.LLVMBuildSExt(generator.builder, value, generator.typeFor(.long), "") else core.LLVMBuildZExt(generator.builder, value, generator.typeFor(.long), "");
    if (is_certain) return elementAt(generator, kind, at, wide);
    const is_outside = core.LLVMBuildICmp(generator.builder, .LLVMIntUGE, wide, long(generator, count), "");
    const text = try generator.print("position {s} is outside of an array with {d} value{s}", .{ if (form.has_sign) "%lld" else "%llu", count, if (count == 1) "" else "s" });
    try generator.stops.check(generator.at, is_outside, text, &.{wide});
    // A trial goes on, so it needs an element that exists.
    const inside = if (generator.stops.way == .note) core.LLVMBuildSelect(generator.builder, is_outside, long(generator, 0), wide, "") else wide;
    return elementAt(generator, kind, at, inside);
}

/// The step `list`: puts values into a new array.
pub fn list(generator: *Generator, in: steps.Function, to: steps.VariableId, values: []const steps.Operand) Error!void {
    if (values.len == 0) return;
    const kind = in.variables[to].type.bare();
    const element = generator.program.structs[kind.declaration().?].?.fields[0].type;
    if (element.bare().isObject()) {
        for (values, 0..) |value, position| {
            const index: steps.Operand = .{ .known = .{ .type = .int, .value = .{ .whole = @intCast(position) } } };
            try generator.move(in, .{ .of = to, .path = &.{0}, .index = index }, value.move);
        }
        return;
    }
    const at = generator.object(in, to);
    const all = try generator.arena.alloc(Value, values.len);
    var is_known = true;
    for (values, all) |value, *made| {
        made.* = try generator.operand(in, value);
        if (core.LLVMIsConstant(made.*) == 0) is_known = false;
    }
    // Values that are all known lie in the program, and are copied from there at once.
    if (is_known and values.len > 1) {
        const whole = generator.typeFor(kind);
        const known = core.LLVMAddGlobal(generator.module, whole, "array");
        core.LLVMSetInitializer(known, core.LLVMConstArray(generator.typeFor(element), all.ptr, @intCast(all.len)));
        core.LLVMSetGlobalConstant(known, 1);
        core.LLVMSetLinkage(known, .LLVMPrivateLinkage);
        core.LLVMSetUnnamedAddress(known, .LLVMGlobalUnnamedAddr);
        return generator.copyBytes(kind, at, known);
    }
    for (values, all, 0..) |value, made, position| {
        const target = elementAt(generator, kind, at, long(generator, position));
        _ = core.LLVMBuildStore(generator.builder, made, target);
        if (value == .copy) try texts.own(generator, element, target);
    }
}

/// The step `fill`: puts one value into every element of a new array.
pub fn fill(generator: *Generator, in: steps.Function, to: steps.VariableId, value: steps.Operand) Error!void {
    const kind = in.variables[to].type.bare();
    const structure = generator.program.structs[kind.declaration().?].?;
    const at = generator.object(in, to);
    const made = try generator.operand(in, value);
    if (core.LLVMIsConstant(made) != 0 and core.LLVMIsNull(made) != 0) {
        const whole = generator.typeFor(kind);
        const size = long(generator, llvm.target.LLVMABISizeOfType(generator.layout, whole));
        const zero = core.LLVMConstInt(generator.typeFor(.byte), 0, 0);
        _ = core.LLVMBuildMemSet(generator.builder, at, zero, size, llvm.target.LLVMABIAlignmentOfType(generator.layout, whole));
        return;
    }
    const round: Round = .begin(generator, long(generator, structure.length.?), .up);
    const target = elementAt(generator, kind, at, round.position);
    _ = core.LLVMBuildStore(generator.builder, made, target);
    if (value == .copy) try texts.own(generator, structure.fields[0].type, target);
    round.finish(generator);
}

/// The step `end first`: ends the elements in front of `count`, the last one first (M18).
pub fn endFirst(generator: *Generator, in: steps.Function, of: steps.VariableId, count: steps.VariableId) Error!void {
    const number = core.LLVMBuildSExt(generator.builder, generator.whole(in, count), generator.typeFor(.long), "");
    try endElements(generator, in.variables[of].type.bare(), generator.object(in, of), number);
}

/// Ends all elements of an array, for the function that ends the whole array.
pub fn end(generator: *Generator, kind: Type, at: Value) Error!void {
    try endElements(generator, kind, at, long(generator, generator.program.structs[kind.declaration().?].?.length.?));
}

fn endElements(generator: *Generator, kind: Type, at: Value, count: Value) Error!void {
    const element = generator.program.structs[kind.declaration().?].?.fields[0].type;
    const round: Round = .begin(generator, count, .down);
    const target = elementAt(generator, kind, at, round.position);
    try generator.heap.end(generator, element, generator.follow(element, target));
    round.finish(generator);
}

/// Code that runs once for each element, between `begin` and `finish`.
pub const Round = struct {
    /// The position of the element whose turn it is.
    position: Value,
    counter: Value,
    head: llvm.types.LLVMBasicBlockRef,
    behind: llvm.types.LLVMBasicBlockRef,
    way: Way,

    const Way = enum { up, down };

    /// Goes through `count` elements from the first one, or back from the last one.
    pub fn begin(generator: *Generator, count: Value, way: Way) Round {
        const builder = generator.builder;
        const number = generator.typeFor(.long);
        const start = core.LLVMGetInsertBlock(builder);
        const head = generator.newBlock("each");
        const inside = generator.newBlock("each");
        const behind = generator.newBlock("each");
        _ = core.LLVMBuildBr(builder, head);
        core.LLVMPositionBuilderAtEnd(builder, head);
        const counter = core.LLVMBuildPhi(builder, number, "");
        var first = [_]Value{if (way == .up) long(generator, 0) else count};
        var from = [_]llvm.types.LLVMBasicBlockRef{start};
        core.LLVMAddIncoming(counter, &first, &from, 1);
        const goes_on = core.LLVMBuildICmp(builder, .LLVMIntNE, counter, if (way == .up) count else long(generator, 0), "");
        _ = core.LLVMBuildCondBr(builder, goes_on, inside, behind);
        core.LLVMPositionBuilderAtEnd(builder, inside);
        const position = if (way == .up) counter else core.LLVMBuildSub(builder, counter, long(generator, 1), "");
        return .{ .position = position, .counter = counter, .head = head, .behind = behind, .way = way };
    }

    /// Goes on with the next element. What is built after this runs once all of them had their turn.
    pub fn finish(round: Round, generator: *Generator) void {
        const builder = generator.builder;
        var next = [_]Value{if (round.way == .up) core.LLVMBuildAdd(builder, round.counter, long(generator, 1), "") else round.position};
        var from = [_]llvm.types.LLVMBasicBlockRef{core.LLVMGetInsertBlock(builder)};
        core.LLVMAddIncoming(round.counter, &next, &from, 1);
        _ = core.LLVMBuildBr(builder, round.head);
        core.LLVMPositionBuilderAtEnd(builder, round.behind);
    }
};

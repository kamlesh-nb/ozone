//! The machine code for a `decimal`: what happens often is done in a few instructions, and everything else in `runtime.zig`.
//!
//! `numbers.zig` comes here for each step with a `decimal`. The number is a value with 128 bits: the low 6 are the digits behind the point, and the others are
//! all digits without the point (`decimal.zig`). Prices nearly always have the same places, and then adding and comparing them is adding and comparing
//! two whole numbers. For everything else, such as different places, rounding and dividing, a function of the runtime is called.

const std = @import("std");
const llvm = @import("llvm");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const types = @import("../types/numbers.zig");
const constants = @import("../types/constants.zig");
const Type = @import("../types/table.zig").Type;
const decimal = @import("decimal.zig");
const numbers = @import("numbers.zig");
const texts = @import("texts.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const Block = llvm.types.LLVMBasicBlockRef;
const Error = error{OutOfMemory};

fn number(generator: *Generator, value: i64) Value {
    return core.LLVMConstInt(generator.typeFor(.decimal), @bitCast(value), 1);
}

/// The digits behind the point, which stand in the low bits.
fn places(generator: *Generator, value: Value) Value {
    return core.LLVMBuildAnd(generator.builder, value, number(generator, (1 << decimal.place_bits) - 1), "");
}

/// The digits without their point.
fn size(generator: *Generator, value: Value) Value {
    return core.LLVMBuildAShr(generator.builder, value, number(generator, decimal.place_bits), "");
}

fn call(generator: *Generator, name: [*:0]const u8, result: Type, arguments: []const Value) Value {
    var parameters: [3]llvm.types.LLVMTypeRef = undefined;
    for (arguments, parameters[0..arguments.len]) |argument, *made| made.* = core.LLVMTypeOf(argument);
    return generator.stops.call(name, core.LLVMFunctionType(generator.typeFor(result), &parameters, @intCast(arguments.len), 0), arguments);
}

/// A value that is made in one of two ways. The fast one has been made already, and counts if `is_fast` is true. The builder stands in the other one until
/// `end` gets its result.
const Ways = struct {
    fast: Value,
    from: Block,
    behind: Block,

    fn begin(generator: *Generator, is_fast: Value, fast: Value) Ways {
        const from = core.LLVMGetInsertBlock(generator.builder);
        const slow = generator.newBlock("slow");
        const behind = generator.newBlock("done");
        branch(generator, is_fast, behind, slow);
        core.LLVMPositionBuilderAtEnd(generator.builder, slow);
        return .{ .fast = fast, .from = from, .behind = behind };
    }

    fn end(ways: Ways, generator: *Generator, slow: Value) Value {
        const last = core.LLVMGetInsertBlock(generator.builder);
        _ = core.LLVMBuildBr(generator.builder, ways.behind);
        core.LLVMPositionBuilderAtEnd(generator.builder, ways.behind);
        return either(generator, core.LLVMTypeOf(slow), .{ ways.fast, slow }, .{ ways.from, last });
    }
};

/// Goes to `yes` nearly always. LLVM puts that way in front, so that it runs without a jump.
fn branch(generator: *Generator, condition: Value, yes: Block, no: Block) void {
    const likely = numbers.intrinsic(generator, "llvm.expect", .bool, &.{ condition, core.LLVMConstInt(generator.typeFor(.bool), 1, 0) });
    _ = core.LLVMBuildCondBr(generator.builder, likely, yes, no);
}

/// The value of the block from which the program has come.
fn either(generator: *Generator, kind: llvm.types.LLVMTypeRef, values: [2]Value, blocks: [2]Block) Value {
    const result = core.LLVMBuildPhi(generator.builder, kind, "");
    var all = values;
    var from = blocks;
    core.LLVMAddIncoming(result, &all, &from, 2);
    return result;
}

/// Whether both numbers have the same places.
fn samePlaces(generator: *Generator, a: Value, b: Value) Value {
    const different = places(generator, core.LLVMBuildXor(generator.builder, a, b, ""));
    return core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, different, number(generator, 0), "");
}

/// `a <sign> b`.
pub fn between(generator: *Generator, at: files.Range, sign: tree.Sign, a: Value, b: Value) Error!Value {
    const builder = generator.builder;
    if (constants.compares(sign)) return compare(generator, sign, a, b);
    switch (sign) {
        .@"+", .@"-" => return sum(generator, at, sign, a, b),
        .@"*" => {
            // Two numbers with 64 bits have a product with 128, which can be made with two instructions.
            const long = generator.typeFor(.long);
            const x = size(generator, a);
            const y = size(generator, b);
            const x_low = core.LLVMBuildSExt(builder, core.LLVMBuildTrunc(builder, x, long, ""), generator.typeFor(.decimal), "");
            const y_low = core.LLVMBuildSExt(builder, core.LLVMBuildTrunc(builder, y, long, ""), generator.typeFor(.decimal), "");
            const product = core.LLVMBuildNSWMul(builder, x_low, y_low, "");
            const moved = core.LLVMBuildShl(builder, product, number(generator, decimal.place_bits), "");
            const both = core.LLVMBuildAdd(builder, places(generator, a), places(generator, b), "");
            const conditions = [_]Value{
                core.LLVMBuildICmp(builder, .LLVMIntEQ, x, x_low, ""),
                core.LLVMBuildICmp(builder, .LLVMIntEQ, y, y_low, ""),
                core.LLVMBuildICmp(builder, .LLVMIntEQ, size(generator, moved), product, ""),
                core.LLVMBuildICmp(builder, .LLVMIntULE, both, number(generator, decimal.most_places), ""),
            };
            var is_fast = conditions[0];
            for (conditions[1..]) |one| is_fast = core.LLVMBuildAnd(builder, is_fast, one, "");
            const ways: Ways = .begin(generator, is_fast, core.LLVMBuildOr(builder, moved, both, ""));
            return ways.end(generator, try calculate(generator, at, sign, a, b));
        },
        .@"/", .@"%" => {
            const is_zero = core.LLVMBuildICmp(builder, .LLVMIntEQ, size(generator, b), number(generator, 0), "");
            try generator.stops.check(at, is_zero, "division by zero", &.{});
            return calculate(generator, at, sign, a, b);
        },
        else => unreachable,
    }
}

/// `a + b` and `a - b`. It has two questions, one before and one behind the addition, so that a sum in a loop can stay in its registers. If the slow way
/// needed the old sum behind the addition, it would have to be copied in each round, which takes a quarter more time (as in fault 51).
fn sum(generator: *Generator, at: files.Range, sign: tree.Sign, a: Value, b: Value) Error!Value {
    const builder = generator.builder;
    const kind = generator.typeFor(.decimal);
    const near = generator.newBlock("near");
    const again = generator.newBlock("again");
    const slow = generator.newBlock("slow");
    const behind = generator.newBlock("done");
    // Without the places of `b`, the result has those of `a`, which are the same.
    const other = core.LLVMBuildAnd(builder, b, number(generator, -(1 << decimal.place_bits)), "");
    const first = core.LLVMGetInsertBlock(builder);
    branch(generator, samePlaces(generator, a, b), near, slow);

    core.LLVMPositionBuilderAtEnd(builder, near);
    const both = numbers.intrinsic(generator, if (sign == .@"+") "llvm.sadd.with.overflow" else "llvm.ssub.with.overflow", .decimal, &.{ a, other });
    const fast = core.LLVMBuildExtractValue(builder, both, 0, "");
    branch(generator, core.LLVMBuildNot(builder, core.LLVMBuildExtractValue(builder, both, 1, ""), ""), behind, again);

    // The result has wrapped around, so going back gives `a` again.
    core.LLVMPositionBuilderAtEnd(builder, again);
    const back = if (sign == .@"+") core.LLVMBuildSub(builder, fast, other, "") else core.LLVMBuildAdd(builder, fast, other, "");
    _ = core.LLVMBuildBr(builder, slow);

    core.LLVMPositionBuilderAtEnd(builder, slow);
    const left = either(generator, kind, .{ a, back }, .{ first, again });
    const found = try calculate(generator, at, sign, left, b);
    const last = core.LLVMGetInsertBlock(builder);
    _ = core.LLVMBuildBr(builder, behind);
    core.LLVMPositionBuilderAtEnd(builder, behind);
    return either(generator, kind, .{ fast, found }, .{ near, last });
}

/// Calls the runtime for a calculation, and stops the program if the result does not fit.
fn calculate(generator: *Generator, at: files.Range, sign: tree.Sign, a: Value, b: Value) Error!Value {
    const name = switch (sign) {
        .@"+" => "ozone_decimal_add",
        .@"-" => "ozone_decimal_subtract",
        .@"*" => "ozone_decimal_multiply",
        .@"/" => "ozone_decimal_divide",
        else => "ozone_decimal_remainder",
    };
    const out = texts.atBeginning(generator, generator.typeFor(.decimal));
    const fits = call(generator, name, .int, &.{ out, a, b });
    // A `%` in the text for `printf` has to be written twice.
    const text = try generator.print("%s {s} %s does not fit into a decimal", .{if (sign == .@"%") "%%" else @tagName(sign)});
    try stopUnless(generator, at, fits, text, &.{ a, b });
    return core.LLVMBuildLoad2(generator.builder, generator.typeFor(.decimal), out, "");
}

/// Stops the program if the runtime has said 0. Only then are the numbers written as texts for the message.
fn stopUnless(generator: *Generator, at: files.Range, fits: Value, text: []const u8, values: []const Value) Error!void {
    const wrong = core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, fits, core.LLVMConstNull(core.LLVMTypeOf(fits)), "");
    const go_on = generator.stops.begin(wrong);
    var written: [2]Value = undefined;
    for (values, written[0..values.len], 0..) |value, *made, position| made.* = call(generator, "ozone_decimal_text", .ptr, &.{ value, core.LLVMConstInt(generator.typeFor(.int), position, 0) });
    try generator.stops.finish(at, text, written[0..values.len], go_on);
}

/// With the same places, the whole numbers with their low bits have the same order as what they stand for.
fn compare(generator: *Generator, sign: tree.Sign, a: Value, b: Value) Value {
    const predicate = numbers.predicate(sign, true);
    const ways: Ways = .begin(generator, samePlaces(generator, a, b), core.LLVMBuildICmp(generator.builder, predicate, a, b, ""));
    const order = call(generator, "ozone_decimal_order", .int, &.{ a, b });
    return ways.end(generator, core.LLVMBuildICmp(generator.builder, predicate, order, core.LLVMConstNull(generator.typeFor(.int)), ""));
}

/// `-a`. Only the smallest number has no counterpart with the same places.
pub fn negative(generator: *Generator, at: files.Range, a: Value) Error!Value {
    const builder = generator.builder;
    const behind = places(generator, a);
    const digits = core.LLVMBuildSub(builder, a, behind, "");
    const both = numbers.intrinsic(generator, "llvm.ssub.with.overflow", .decimal, &.{ behind, digits });
    const ways: Ways = .begin(generator, core.LLVMBuildNot(builder, core.LLVMBuildExtractValue(builder, both, 1, ""), ""), core.LLVMBuildExtractValue(builder, both, 0, ""));
    const out = texts.atBeginning(generator, generator.typeFor(.decimal));
    try stopUnless(generator, at, call(generator, "ozone_decimal_subtract", .int, &.{ out, behind, a }), "-(%s) does not fit into a decimal", &.{a});
    return ways.end(generator, core.LLVMBuildLoad2(builder, generator.typeFor(.decimal), out, ""));
}

/// A whole number, which always fits.
pub fn fromWhole(generator: *Generator, has_sign: bool, a: Value) Value {
    const wanted = generator.typeFor(.decimal);
    const wide = if (has_sign) core.LLVMBuildSExt(generator.builder, a, wanted, "") else core.LLVMBuildZExt(generator.builder, a, wanted, "");
    return core.LLVMBuildShl(generator.builder, wide, number(generator, decimal.place_bits), "");
}

/// `x as decimal` for a number with a point (V6b).
pub fn fromReal(generator: *Generator, at: files.Range, from: Type, a: Value) Error!Value {
    const out = texts.atBeginning(generator, generator.typeFor(.decimal));
    const fits = call(generator, if (from == .float) "ozone_decimal_from_float" else "ozone_decimal_from_double", .int, &.{ out, a });
    const wrong = core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, fits, core.LLVMConstNull(core.LLVMTypeOf(fits)), "");
    try generator.stops.check(at, wrong, "%g does not fit into a decimal", &.{core.LLVMBuildFPCast(generator.builder, a, generator.typeFor(.double), "")});
    return core.LLVMBuildLoad2(generator.builder, generator.typeFor(.decimal), out, "");
}

/// `d as <to>` (V6b). To a type without a sign, the low bits count, as from a `double`.
pub fn cast(generator: *Generator, at: files.Range, to: Type, a: Value) Error!Value {
    const builder = generator.builder;
    if (to == .double) return call(generator, "ozone_decimal_to_double", .double, &.{a});
    if (to == .float) return call(generator, "ozone_decimal_to_float", .float, &.{a});
    const has_none = core.LLVMBuildICmp(builder, .LLVMIntEQ, places(generator, a), number(generator, 0), "");
    const ways: Ways = .begin(generator, has_none, size(generator, a));
    const whole = ways.end(generator, call(generator, "ozone_decimal_whole", .decimal, &.{a}));
    const form = types.whole(to).?;
    const low = core.LLVMBuildTrunc(builder, whole, generator.typeFor(to), "");
    const outside = if (form.has_sign)
        core.LLVMBuildICmp(builder, .LLVMIntNE, core.LLVMBuildSExt(builder, low, generator.typeFor(.decimal), ""), whole, "")
    else outside: {
        // It has to lie between the smallest `long` and the largest `ulong` (V6a).
        const below = core.LLVMBuildICmp(builder, .LLVMIntSLT, whole, number(generator, std.math.minInt(i64)), "");
        const above = core.LLVMBuildICmp(builder, .LLVMIntSGT, whole, core.LLVMConstInt(generator.typeFor(.decimal), std.math.maxInt(u64), 0), "");
        break :outside core.LLVMBuildOr(builder, below, above, "");
    };
    const fits = core.LLVMBuildNot(builder, outside, "");
    try stopUnless(generator, at, fits, try generator.print("%s does not fit into {s}", .{numbers.described(to)}), &.{a});
    return low;
}

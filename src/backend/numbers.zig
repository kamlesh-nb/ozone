//! Calculating with numbers in machine code, with the checks that the language wants.
//!
//! `generator.zig` calls one function for each kind of step, with values of LLVM and their types, and gets the result. What can go
//! wrong is checked here and ends the program by way of `stop.zig`. The same calculations with known values are in
//! `types/constants.zig`, and both have to agree for every number.

const std = @import("std");
const llvm = @import("llvm");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const types = @import("../types/numbers.zig");
const constants = @import("../types/constants.zig");
const Type = @import("../types/table.zig").Type;
const Generator = @import("generator.zig").Generator;
const fast_loops = @import("fast_loops.zig");
const decimals = @import("decimal_code.zig");

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const Error = error{OutOfMemory};

/// `a <sign> b`. Only for `<<` and `>>` can the two types differ. `replaces` says that the result takes the place of `a` in each
/// round of a loop, as in `for (x in xs) { a += x; }`.
pub fn between(generator: *Generator, at: files.Range, sign: tree.Sign, id: Type, a: Value, other: Type, b: Value, replaces: bool) Error!Value {
    const builder = generator.builder;
    if (id == .decimal) return decimals.between(generator, at, sign, a, b);
    if (constants.compares(sign)) return compare(generator, sign, id, a, b);
    if (types.isReal(id)) return core.LLVMBuildBinOp(builder, switch (sign) {
        .@"+" => .LLVMFAdd,
        .@"-" => .LLVMFSub,
        .@"*" => .LLVMFMul,
        .@"/" => .LLVMFDiv,
        .@"%" => .LLVMFRem,
        else => unreachable,
    }, a, b, "");
    const form = types.whole(id).?;
    switch (sign) {
        .@"+", .@"-", .@"*" => {
            if (form.has_sign) return checked(generator, at, sign, id, a, b, replaces);
            return core.LLVMBuildBinOp(builder, if (sign == .@"+") .LLVMAdd else if (sign == .@"-") .LLVMSub else .LLVMMul, a, b, "");
        },
        .@"/", .@"%" => return divide(generator, at, sign, id, a, b),
        .@"&" => return core.LLVMBuildBinOp(builder, .LLVMAnd, a, b, ""),
        .@"|" => return core.LLVMBuildBinOp(builder, .LLVMOr, a, b, ""),
        .@"^" => return core.LLVMBuildBinOp(builder, .LLVMXor, a, b, ""),
        .@"<<", .@">>" => {
            // Compared without a sign, a negative number is a very large one, so one check finds both.
            const wrong = core.LLVMBuildICmp(builder, .LLVMIntUGE, wide(generator, other, b), long(generator, form.bits), "");
            const text = try generator.print("{s} {t} {s} moves {s} by more bits than it has", .{ place(id), sign, place(other), described(id) });
            try generator.stops.check(at, wrong, text, &.{ wide(generator, id, a), wide(generator, other, b) });
            // For 64 bits, the type is already the right one, and LLVM gives the value back as it is.
            const count = core.LLVMBuildTrunc(builder, wide(generator, other, b), generator.typeFor(id), "");
            return core.LLVMBuildBinOp(builder, if (sign == .@"<<") .LLVMShl else if (form.has_sign) .LLVMAShr else .LLVMLShr, a, count, "");
        },
        else => unreachable,
    }
}

/// `+`, `-` and `*` for a type with a sign. LLVM gives the result together with a `bool` that says whether it is wrong.
fn checked(generator: *Generator, at: files.Range, sign: tree.Sign, id: Type, a: Value, b: Value, replaces: bool) Error!Value {
    if (generator.stops.way != .stop) return fast_loops.calculate(generator, sign, id, a, b);
    const name = switch (sign) {
        .@"+" => "llvm.sadd.with.overflow",
        .@"-" => "llvm.ssub.with.overflow",
        else => "llvm.smul.with.overflow",
    };
    const both = intrinsic(generator, name, id, &.{ a, b });
    const text = try generator.print("{s} {t} {s} does not fit into {s}", .{ place(id), sign, place(id), described(id) });
    const result = core.LLVMBuildExtractValue(generator.builder, both, 0, "");
    // The message needs the first number. If it had to be kept for that, each round of `sum += x` would take twice as long (fault 51), so it is worked
    // out from the result, which has wrapped around by then. Elsewhere, it would only keep the result longer than needed (fault 54).
    const first = if (!replaces) a else switch (sign) {
        .@"+" => core.LLVMBuildSub(generator.builder, result, b, ""),
        .@"-" => core.LLVMBuildAdd(generator.builder, result, b, ""),
        else => a,
    };
    try generator.stops.check(at, core.LLVMBuildExtractValue(generator.builder, both, 1, ""), text, &.{ wide(generator, id, first), wide(generator, id, b) });
    return result;
}

/// `/` and `%`. The processor itself says nothing about a division by zero or a result that does not fit: on some it gives any number,
/// and on others the program crashes.
fn divide(generator: *Generator, at: files.Range, sign: tree.Sign, id: Type, a: Value, b: Value) Error!Value {
    const builder = generator.builder;
    const form = types.whole(id).?;
    const number = generator.typeFor(id);
    const zero = core.LLVMConstInt(number, 0, 0);
    try generator.stops.check(at, core.LLVMBuildICmp(builder, .LLVMIntEQ, b, zero, ""), "division by zero", &.{});
    if (!form.has_sign) return core.LLVMBuildBinOp(builder, if (sign == .@"/") .LLVMUDiv else .LLVMURem, a, b, "");
    const minus_one = core.LLVMBuildICmp(builder, .LLVMIntEQ, b, core.LLVMConstInt(number, std.math.maxInt(u64), 1), "");
    if (sign == .@"%") {
        // For the smallest number, `% -1` is 0 like for every other one, but LLVM leaves it open. `% 1` gives the same.
        const divisor = core.LLVMBuildSelect(builder, minus_one, core.LLVMConstInt(number, 1, 0), b, "");
        return core.LLVMBuildBinOp(builder, .LLVMSRem, a, divisor, "");
    }
    const is_smallest = core.LLVMBuildICmp(builder, .LLVMIntEQ, a, smallest(generator, id), "");
    const text = try generator.print("{s} / -1 does not fit into {s}", .{ place(id), described(id) });
    try generator.stops.check(at, core.LLVMBuildBinOp(builder, .LLVMAnd, is_smallest, minus_one, ""), text, &.{wide(generator, id, a)});
    return core.LLVMBuildBinOp(builder, .LLVMSDiv, a, b, "");
}

/// `a * b + c` and its three other forms, for a type with a point (V4e). LLVM takes the one instruction for it if the processor has it, and
/// two others if not. Changing a sign never rounds, so a `-` can go to one of the numbers.
pub fn combined(generator: *Generator, sign: tree.Sign, product_first: bool, id: Type, a: Value, b: Value, c: Value) Value {
    const builder = generator.builder;
    const minus = sign == .@"-";
    const factor = if (minus and !product_first) core.LLVMBuildFNeg(builder, a, "") else a;
    const rest = if (minus and product_first) core.LLVMBuildFNeg(builder, c, "") else c;
    return intrinsic(generator, "llvm.fmuladd", id, &.{ factor, b, rest });
}

fn compare(generator: *Generator, sign: tree.Sign, id: Type, a: Value, b: Value) Value {
    // Each comparison with "no number" is false, except `!=`.
    if (types.isReal(id)) return core.LLVMBuildFCmp(generator.builder, switch (sign) {
        .@"==" => .LLVMRealOEQ,
        .@"!=" => .LLVMRealUNE,
        .@"<" => .LLVMRealOLT,
        .@">" => .LLVMRealOGT,
        .@"<=" => .LLVMRealOLE,
        else => .LLVMRealOGE,
    }, a, b, "");
    const has_sign = if (types.whole(id)) |form| form.has_sign else false;
    return core.LLVMBuildICmp(generator.builder, predicate(sign, has_sign), a, b, "");
}

/// The comparison of LLVM for two whole numbers.
pub fn predicate(sign: tree.Sign, has_sign: bool) llvm.types.LLVMIntPredicate {
    return switch (sign) {
        .@"==" => .LLVMIntEQ,
        .@"!=" => .LLVMIntNE,
        .@"<" => if (has_sign) .LLVMIntSLT else .LLVMIntULT,
        .@">" => if (has_sign) .LLVMIntSGT else .LLVMIntUGT,
        .@"<=" => if (has_sign) .LLVMIntSLE else .LLVMIntULE,
        else => if (has_sign) .LLVMIntSGE else .LLVMIntUGE,
    };
}

/// The next number, which is known to exist. LLVM hears that as well, since it can make more of a loop that never wraps around.
pub fn next(generator: *Generator, id: Type, a: Value) Value {
    const one = core.LLVMConstInt(generator.typeFor(id), 1, 0);
    return if (types.whole(id).?.has_sign) core.LLVMBuildNSWAdd(generator.builder, a, one, "") else core.LLVMBuildNUWAdd(generator.builder, a, one, "");
}

/// `-a`, `!a` and `~a`.
pub fn before(generator: *Generator, at: files.Range, sign: tree.Before, id: Type, a: Value) Error!Value {
    if (sign != .@"-") return core.LLVMBuildNot(generator.builder, a, "");
    if (id == .decimal) return decimals.negative(generator, at, a);
    if (types.isReal(id)) return core.LLVMBuildFNeg(generator.builder, a, "");
    const wrong = core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, a, smallest(generator, id), "");
    const text = try generator.print("-({s}) does not fit into {s}", .{ place(id), described(id) });
    try generator.stops.check(at, wrong, text, &.{wide(generator, id, a)});
    return core.LLVMBuildNeg(generator.builder, a, "");
}

/// A conversion to a type that has every value of the old one.
pub fn fit(generator: *Generator, from: Type, to: Type, a: Value) Value {
    const wanted = generator.typeFor(to);
    if (to == .decimal) return decimals.fromWhole(generator, types.whole(from).?.has_sign, a);
    if (types.whole(from)) |form| {
        if (types.isReal(to)) return if (form.has_sign) core.LLVMBuildSIToFP(generator.builder, a, wanted, "") else core.LLVMBuildUIToFP(generator.builder, a, wanted, "");
        return if (form.has_sign) core.LLVMBuildSExt(generator.builder, a, wanted, "") else core.LLVMBuildZExt(generator.builder, a, wanted, "");
    }
    return core.LLVMBuildFPExt(generator.builder, a, wanted, "");
}

/// `a as <to>` (V6, V6a).
pub fn cast(generator: *Generator, at: files.Range, from: Type, to: Type, a: Value) Error!Value {
    const builder = generator.builder;
    if (from == to) return a;
    if (from == .decimal) return decimals.cast(generator, at, to, a);
    if (to == .decimal and types.isReal(from)) return decimals.fromReal(generator, at, from, a);
    const wanted = generator.typeFor(to);
    const form = types.whole(to) orelse {
        return if (types.isReal(from)) core.LLVMBuildFPCast(builder, a, wanted, "") else fit(generator, from, to, a);
    };
    if (types.isReal(from)) return castReal(generator, at, from, to, a);
    if (types.holds(to, from)) return fit(generator, from, to, a);
    const old = types.whole(from).?;
    // The two sizes are the same if only the sign changes, and then all bits stay.
    const low = if (old.bits > form.bits) core.LLVMBuildTrunc(builder, a, wanted, "") else if (old.bits < form.bits) core.LLVMBuildSExt(builder, a, wanted, "") else a;
    if (!form.has_sign) return low;
    // It fits if nothing changes on the way there and back, and if no large number has become a negative one.
    const back = if (old.bits > form.bits) core.LLVMBuildSExt(builder, low, generator.typeFor(from), "") else low;
    var wrong = core.LLVMBuildICmp(builder, .LLVMIntNE, back, a, "");
    if (!old.has_sign) wrong = core.LLVMBuildBinOp(builder, .LLVMOr, wrong, core.LLVMBuildICmp(builder, .LLVMIntSLT, low, core.LLVMConstInt(wanted, 0, 0), ""), "");
    const text = try generator.print("{s} does not fit into {s}", .{ place(from), described(to) });
    try generator.stops.check(at, wrong, text, &.{wide(generator, from, a)});
    return low;
}

/// A number with a point to a whole one. LLVM leaves the result open if it does not fit, so the check comes first.
fn castReal(generator: *Generator, at: files.Range, from: Type, to: Type, a: Value) Error!Value {
    const builder = generator.builder;
    const form = types.whole(to).?;
    const real = generator.typeFor(from);
    const whole = intrinsic(generator, "llvm.trunc", from, &.{a});
    // Without a sign, only the low bits count, so everything is allowed that a `long` or a `ulong` holds (V6a). Both ends are powers
    // of two, which exist exactly in both types.
    const low: f64 = -std.math.ldexp(@as(f64, 1), if (form.has_sign) form.bits - 1 else 63);
    const high: f64 = std.math.ldexp(@as(f64, 1), if (form.has_sign) form.bits - 1 else 64);
    const above = core.LLVMBuildFCmp(builder, .LLVMRealOGE, whole, core.LLVMConstReal(real, low), "");
    const below = core.LLVMBuildFCmp(builder, .LLVMRealOLT, whole, core.LLVMConstReal(real, high), "");
    // Both comparisons are false for "no number".
    const wrong = core.LLVMBuildNot(builder, core.LLVMBuildBinOp(builder, .LLVMAnd, above, below, ""), "");
    const double = core.LLVMBuildFPCast(builder, a, generator.typeFor(.double), "");
    try generator.stops.check(at, wrong, try generator.print("%g does not fit into {s}", .{described(to)}), &.{double});
    const wanted = generator.typeFor(to);
    if (form.has_sign) return core.LLVMBuildFPToSI(builder, whole, wanted, "");
    const eight = generator.typeFor(.long);
    const is_negative = core.LLVMBuildFCmp(builder, .LLVMRealOLT, whole, core.LLVMConstReal(real, 0), "");
    const bits = core.LLVMBuildSelect(builder, is_negative, core.LLVMBuildFPToSI(builder, whole, eight, ""), core.LLVMBuildFPToUI(builder, whole, eight, ""), "");
    return if (form.bits == 64) bits else core.LLVMBuildTrunc(builder, bits, wanted, "");
}

// ---- Small helpers ----

/// Calls a function that LLVM itself provides, in its form for one type.
pub fn intrinsic(generator: *Generator, name: [:0]const u8, id: Type, arguments: []const Value) Value {
    var kind = [_]llvm.types.LLVMTypeRef{generator.typeFor(id)};
    const number = core.LLVMLookupIntrinsicID(name.ptr, name.len);
    const function = core.LLVMGetIntrinsicDeclaration(generator.module, number, &kind, 1);
    const form = core.LLVMIntrinsicGetType(generator.context, number, &kind, 1);
    return core.LLVMBuildCall2(generator.builder, form, function, @constCast(arguments.ptr), @intCast(arguments.len), "");
}

fn smallest(generator: *Generator, id: Type) Value {
    const value: i64 = @intCast(types.smallest(types.whole(id).?));
    return core.LLVMConstInt(generator.typeFor(id), @bitCast(value), 1);
}

fn long(generator: *Generator, value: u64) Value {
    return core.LLVMConstInt(generator.typeFor(.long), value, 0);
}

/// A whole number with 64 bits, as the messages print it.
fn wide(generator: *Generator, id: Type, a: Value) Value {
    const form = types.whole(id).?;
    if (form.bits == 64) return a;
    const eight = generator.typeFor(.long);
    return if (form.has_sign) core.LLVMBuildSExt(generator.builder, a, eight, "") else core.LLVMBuildZExt(generator.builder, a, eight, "");
}

/// The place for a whole number in a text for `printf`.
fn place(id: Type) []const u8 {
    return if (types.whole(id).?.has_sign) "%lld" else "%llu";
}

/// A type in the message of a running program: `an int`.
pub fn described(id: Type) []const u8 {
    return switch (id) {
        .int => "an int",
        inline .sbyte, .short, .long, .byte, .ushort, .uint, .ulong, .float, .double, .decimal => |one| "a " ++ @tagName(one),
        else => unreachable,
    };
}

/// Tells LLVM something that is always true here, but that it cannot find out by itself. It makes no instruction of it.
pub fn assume(generator: *Generator, fact: Value) void {
    const kind = core.LLVMFunctionType(core.LLVMVoidTypeInContext(generator.context), @constCast(&[_]llvm.types.LLVMTypeRef{core.LLVMInt1TypeInContext(generator.context)}), 1, 0);
    const name = "llvm.assume";
    const function = core.LLVMGetNamedFunction(generator.module, name) orelse core.LLVMAddFunction(generator.module, name, kind);
    _ = core.LLVMBuildCall2(generator.builder, kind, function, @constCast(&[_]Value{fact}), 1, "");
}

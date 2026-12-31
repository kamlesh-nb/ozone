//! What stands behind `extern("ozone")`: a few instructions with which the library reads and writes bytes.
//!
//! The library is written in Ozone, and a program cannot make a text byte by byte (V7a), nor go from one address to the next one. So the modules of the
//! library declare what they need as if it were a function of C, and all stages treat it like one, up to `generator.zig`, which comes here
//! in place of a call. Nothing is checked by them. A module that uses them has to do it, and offers functions with which nothing can go wrong.
//! `types/c_functions.zig` refuses them in every other file.

const std = @import("std");
const llvm = @import("llvm");
const texts = @import("texts.zig");
const numbers = @import("numbers.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;

/// All of them, by the names that the library uses.
const Instruction = enum {
    /// A new text with this many bytes, which somebody still has to write.
    blank,
    /// The address of the bytes of a text.
    address,
    /// The address so many bytes behind another one.
    ahead,
    /// Reads the byte at a position behind an address, and writes one there.
    load,
    store,
    /// Reads eight bytes at once.
    loadLong,
    /// Copies bytes to a place that does not overlap with the first one.
    copy,
    /// The same for places that can overlap.
    move,
    /// Writes the same byte many times.
    fill,
    /// Whether two places have the same bytes.
    same,
    /// The position of the first byte with this value, or -1.
    find,
    /// Memory in which every byte is 0. The system often has some ready, which costs less than writing it.
    zeros,
    /// More memory with the bytes of what was there, and the end of it. The number of bytes that it has so far is 0 if there is none.
    resize,
    release,
    /// Write the digits of a number, for which there have to be 40 bytes, and give their number.
    showLong,
    showDouble,
    /// The square root, for which the processor has an instruction.
    root,
    /// The bits of a `double` as a `long`, and back.
    bits,
    fromBits,
    /// Rounds a `decimal` to a number of places that is known to be right.
    roundDecimal,
    /// A number that is the same for each `decimal` with the same value, whatever its places are.
    hashDecimal,
    /// Ends the program with a message, for the line of the program that has called the library.
    stop,
};

/// Writes one of them. The result is null if it gives nothing.
pub fn call(generator: *Generator, name: []const u8, values: []const Value) Value {
    const builder = generator.builder;
    // The library is compiled with every change of the compiler, so a wrong name is seen at once.
    const instruction = std.meta.stringToEnum(Instruction, name) orelse std.debug.panic("there is no instruction `{s}`", .{name});
    switch (instruction) {
        .blank => return texts.blank(generator, values[0]),
        .address => return texts.bytes(generator, values[0]),
        .ahead => return ahead(generator, values[0], values[1]),
        .load => return core.LLVMBuildLoad2(builder, generator.typeFor(.byte), ahead(generator, values[0], values[1]), ""),
        .store => {
            _ = core.LLVMBuildStore(builder, values[2], ahead(generator, values[0], values[1]));
            return null;
        },
        .loadLong => {
            const value = core.LLVMBuildLoad2(builder, generator.typeFor(.ulong), ahead(generator, values[0], values[1]), "");
            // The address can be any one, also between two that are divisible by eight.
            core.LLVMSetAlignment(value, 1);
            return value;
        },
        .copy => {
            _ = core.LLVMBuildMemCpy(builder, values[0], 1, values[1], 1, values[2]);
            return null;
        },
        .move => {
            _ = core.LLVMBuildMemMove(builder, values[0], 1, values[1], 1, values[2]);
            return null;
        },
        .fill => {
            _ = core.LLVMBuildMemSet(builder, values[0], values[1], values[2], 1);
            return null;
        },
        .same => {
            const difference = outside(generator, "memcmp", generator.typeFor(.int), values);
            return core.LLVMBuildICmp(builder, .LLVMIntEQ, difference, core.LLVMConstNull(generator.typeFor(.int)), "");
        },
        .find => {
            const long = generator.typeFor(.long);
            const value = core.LLVMBuildZExt(builder, values[1], generator.typeFor(.int), "");
            const found = outside(generator, "memchr", generator.address(), &.{ values[0], value, values[2] });
            const first = core.LLVMBuildPtrToInt(builder, values[0], long, "");
            const position = core.LLVMBuildSub(builder, core.LLVMBuildPtrToInt(builder, found, long, ""), first, "");
            return core.LLVMBuildSelect(builder, generator.isAddress(found), position, core.LLVMConstInt(long, std.math.maxInt(u64), 1), "");
        },
        .zeros => return outside(generator, "ozone_zeros", generator.address(), values),
        .resize => return outside(generator, "ozone_resize", generator.address(), values),
        .release => {
            const is_there = core.LLVMBuildICmp(builder, .LLVMIntNE, values[1], core.LLVMConstNull(generator.typeFor(.long)), "");
            _ = outside(generator, "free", generator.typeFor(.void), &.{core.LLVMBuildSelect(builder, is_there, values[0], core.LLVMConstNull(generator.address()), "")});
            return null;
        },
        .showLong => return outside(generator, "ozone_show_long", generator.typeFor(.long), values),
        .showDouble => return outside(generator, "ozone_show_double", generator.typeFor(.long), values),
        .root => return numbers.intrinsic(generator, "llvm.sqrt", .double, &.{values[0]}),
        .bits => return core.LLVMBuildBitCast(builder, values[0], generator.typeFor(.long), ""),
        .fromBits => return core.LLVMBuildBitCast(builder, values[0], generator.typeFor(.double), ""),
        .roundDecimal => {
            const kind = generator.typeFor(.decimal);
            const out = texts.atBeginning(generator, kind);
            _ = outside(generator, "ozone_decimal_round", generator.typeFor(.void), &.{ out, values[0], values[1] });
            return core.LLVMBuildLoad2(builder, kind, out, "");
        },
        .hashDecimal => return outside(generator, "ozone_decimal_hash", generator.typeFor(.ulong), &.{values[0]}),
        .stop => {
            const made = outside(generator, "ozone_fail", generator.typeFor(.void), &.{ texts.bytes(generator, values[0]), texts.length(generator, values[0]) });
            // LLVM then knows that whatever was asked in front of it holds from here on, and that this way is never the usual one.
            for ([_][:0]const u8{ "noreturn", "cold" }) |mark| core.LLVMAddCallSiteAttribute(made, 0xFFFF_FFFF, generator.mark(mark));
            return null;
        },
    }
}

fn ahead(generator: *Generator, address: Value, count: Value) Value {
    var indices = [_]Value{count};
    return core.LLVMBuildInBoundsGEP2(generator.builder, generator.typeFor(.byte), address, &indices, 1, "");
}

/// Calls a function of the C library or of `runtime.zig`.
fn outside(generator: *Generator, name: [*:0]const u8, result: llvm.types.LLVMTypeRef, values: []const Value) Value {
    var parameters: [3]llvm.types.LLVMTypeRef = undefined;
    for (values, parameters[0..values.len]) |value, *made| made.* = core.LLVMTypeOf(value);
    return generator.stops.call(name, core.LLVMFunctionType(result, &parameters, @intCast(values.len), 0), values);
}

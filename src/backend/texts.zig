//! How texts lie in memory, how they are made and compared, and how they end.
//!
//! A text is the address of its bytes and their number. The sign of the number says whether somebody has to give the memory back: it is negative for a
//! text that is written in the program, and 0 for an empty one, which never has memory of its own. So everything that `middle/texts.zig` has decided
//! costs only one question here, and nothing at all for a written text. A 0 stands behind the bytes of each text and is not counted, so that C can get
//! their address (Z11).
//!
//! What a value with a text in it needs, a function does for each type: `ozone.+Shape` gives a copy its own bytes, and `ozone.~Shape` ends it. `heap.zig`
//! has the same for whole objects and comes here for their fields. The memory of a text comes
//! from `ozone.@take`, `ozone.@join` and `ozone.@grow`, which are written here in the instructions of LLVM and not in `runtime.zig`, so that LLVM can put them
//! into the functions that call them. Joining two short texts takes half as long again otherwise.

const std = @import("std");
const llvm = @import("llvm");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const Type = @import("../types/table.zig").Type;
const numbers = @import("../types/numbers.zig");
const calculations = @import("numbers.zig");
const digits = @import("digits.zig");
const enums = @import("enums.zig");
const arrays = @import("arrays.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const TypeRef = llvm.types.LLVMTypeRef;
const Error = error{OutOfMemory};

/// The bit that makes the number of bytes negative.
const is_written: u64 = 1 << 63;
extern fn LLVMSetNUW(instruction: Value, is_so: c_int) void;
extern fn LLVMSetNSW(instruction: Value, is_so: c_int) void;

/// `length` is an `int`, so no text can be longer.
const longest = std.math.maxInt(i32);

/// The address of the bytes, and their number. A `?string` is the same with the address 0.
pub fn typeFor(generator: *Generator) TypeRef {
    var parts = [_]TypeRef{ generator.address(), generator.typeFor(.long) };
    return core.LLVMStructTypeInContext(generator.context, &parts, parts.len, 0);
}

fn long(generator: *Generator, value: u64) Value {
    return core.LLVMConstInt(generator.typeFor(.long), value, 0);
}

/// The address of the bytes of a text.
pub fn bytes(generator: *Generator, value: Value) Value {
    return core.LLVMBuildExtractValue(generator.builder, value, 0, "");
}

/// The number of bytes as a `long`, without its sign.
pub fn length(generator: *Generator, value: Value) Value {
    const number = core.LLVMBuildExtractValue(generator.builder, value, 1, "");
    return core.LLVMBuildAnd(generator.builder, number, long(generator, ~is_written), "");
}

/// The same as an `int`. LLVM hears that nothing is cut off by it, and can then leave out the check of `s[i]` in a loop up to `s.length`.
pub fn shortLength(generator: *Generator, value: Value) Value {
    const number = core.LLVMBuildTrunc(generator.builder, length(generator, value), generator.typeFor(.int), "");
    // For a written text, the number is known already.
    if (core.LLVMIsAInstruction(number) != null) {
        LLVMSetNUW(number, 1);
        LLVMSetNSW(number, 1);
    }
    return number;
}

/// A text of these two.
fn text(generator: *Generator, address: Value, number: Value) Value {
    const with_address = core.LLVMBuildInsertValue(generator.builder, core.LLVMGetUndef(typeFor(generator)), address, 0, "");
    return core.LLVMBuildInsertValue(generator.builder, with_address, number, 1, "");
}

/// A text that is written in the program.
pub fn known(generator: *Generator, content: []const u8) Value {
    const constant = core.LLVMConstStringInContext(generator.context, @ptrCast(content.ptr), @intCast(content.len), 0);
    const global = core.LLVMAddGlobal(generator.module, core.LLVMTypeOf(constant), "ozone.text");
    core.LLVMSetInitializer(global, constant);
    core.LLVMSetLinkage(global, .LLVMPrivateLinkage);
    core.LLVMSetGlobalConstant(global, 1);
    core.LLVMSetUnnamedAddress(global, .LLVMGlobalUnnamedAddr);
    var parts = [_]Value{ global, long(generator, content.len | is_written) };
    return core.LLVMConstStructInContext(generator.context, &parts, parts.len, 0);
}

fn call(generator: *Generator, name: [*:0]const u8, result: TypeRef, arguments: []const Value) Value {
    var parameters: [5]TypeRef = undefined;
    for (arguments, parameters[0..arguments.len]) |argument, *made| made.* = core.LLVMTypeOf(argument);
    return generator.stops.call(name, core.LLVMFunctionType(result, &parameters, @intCast(arguments.len), 0), arguments);
}

// ---- Calculating ----

/// `a + b`. With `grows`, nobody else needs `a`, so that its memory can be used again. This is what makes `s = s + "x"` fast in a loop.
pub fn join(generator: *Generator, at: files.Range, a: Value, b: Value, grows: bool) Error!Value {
    const number = core.LLVMBuildAdd(generator.builder, length(generator, a), length(generator, b), "");
    const too_long = core.LLVMBuildICmp(generator.builder, .LLVMIntUGT, number, long(generator, longest), "");
    try generator.stops.check(at, too_long, "a text of %lld bytes is too long", &.{number});
    // The number with its sign says whether the memory of `a` can be used again.
    const first = if (grows) core.LLVMBuildExtractValue(generator.builder, a, 1, "") else length(generator, a);
    const made = callOwn(generator, if (grows) .grow else .join, &.{ bytes(generator, a), first, bytes(generator, b), length(generator, b) });
    return text(generator, made, number);
}

/// Puts any number of texts together. The memory is asked for once, with the length of all of them. With `grows`, nobody else needs the first one.
pub fn template(generator: *Generator, at: files.Range, parts: []const Value, grows: bool) Error!Value {
    const builder = generator.builder;
    if (parts.len == 2) return join(generator, at, parts[0], parts[1], grows);
    var number = length(generator, parts[0]);
    for (parts[1..]) |part| number = core.LLVMBuildAdd(builder, number, length(generator, part), "");
    const too_long = core.LLVMBuildICmp(builder, .LLVMIntUGT, number, long(generator, longest), "");
    try generator.stops.check(at, too_long, "a text of %lld bytes is too long", &.{number});
    const made = if (grows) callOwn(generator, .stretch, &.{ bytes(generator, parts[0]), core.LLVMBuildExtractValue(builder, parts[0], 1, ""), number }) else callOwn(generator, .begin, &.{number});
    var position = if (grows) length(generator, parts[0]) else long(generator, 0);
    for (parts[@intFromBool(grows)..]) |part| {
        _ = core.LLVMBuildMemCpy(builder, byteAt(generator, made, position), 1, bytes(generator, part), 1, length(generator, part));
        position = core.LLVMBuildAdd(builder, position, length(generator, part), "");
    }
    return text(generator, made, number);
}

// ---- Values as texts ----

/// The text of a value (V7g). The digits of a number lie in the function that needs them, so it can only be used until the same step is done again.
pub fn shown(generator: *Generator, kind: Type, value: Value) Error!Value {
    const builder = generator.builder;
    if (kind.isText()) return value;
    if (kind == .bool) return core.LLVMBuildSelect(builder, value, known(generator, "true"), known(generator, "false"), "");
    if (kind.enumeration()) |id| return caseText(generator, id, value);
    const out = atBeginning(generator, core.LLVMArrayType(generator.typeFor(.byte), @intCast(digits.room)));
    const form = numbers.whole(kind) orelse {
        const name = if (kind == .decimal) "ozone_show_decimal" else if (kind == .float) "ozone_show_float" else "ozone_show_double";
        return text(generator, out, call(generator, name, generator.typeFor(.long), &.{ out, value }));
    };
    const wide = if (form.bits == 64) value else if (form.has_sign) core.LLVMBuildSExt(builder, value, generator.typeFor(.long), "") else core.LLVMBuildZExt(builder, value, generator.typeFor(.long), "");
    return text(generator, out, call(generator, if (form.has_sign) "ozone_show_long" else "ozone_show_ulong", generator.typeFor(.long), &.{ out, wide }));
}

/// The text of a case, from a table with those of its enum.
fn caseText(generator: *Generator, id: u32, value: Value) Error!Value {
    const builder = generator.builder;
    const one = generator.program.enums[id].?;
    const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.cases.{d}", .{id}, 0);
    const kind = core.LLVMArrayType(typeFor(generator), @intCast(one.cases.len));
    const table = core.LLVMGetNamedGlobal(generator.module, name.ptr) orelse table: {
        const all = try generator.arena.alloc(Value, one.cases.len);
        for (one.cases, all) |case, *made| made.* = known(generator, case.text);
        const table = core.LLVMAddGlobal(generator.module, kind, name.ptr);
        core.LLVMSetInitializer(table, core.LLVMConstArray(typeFor(generator), all.ptr, @intCast(all.len)));
        core.LLVMSetLinkage(table, .LLVMPrivateLinkage);
        core.LLVMSetGlobalConstant(table, 1);
        break :table table;
    };
    const number = core.LLVMBuildZExt(builder, enums.number(generator, id, value), generator.typeFor(.long), "");
    var indices = [_]Value{ long(generator, 0), number };
    return core.LLVMBuildLoad2(builder, typeFor(generator), core.LLVMBuildInBoundsGEP2(builder, kind, table, &indices, 2, ""), "");
}

/// Room in a function that is there from its beginning, so that a loop does not take more of it in each round.
pub fn atBeginning(generator: *Generator, kind: TypeRef) Value {
    const builder = generator.builder;
    const now = core.LLVMGetInsertBlock(builder);
    const line = generator.lines.position();
    const first = core.LLVMGetEntryBasicBlock(core.LLVMGetBasicBlockParent(now));
    core.LLVMPositionBuilderBefore(builder, core.LLVMGetFirstInstruction(first));
    const made = core.LLVMBuildAlloca(builder, kind, "");
    core.LLVMPositionBuilderAtEnd(builder, now);
    generator.lines.goBack(line);
    return made;
}

/// `console.log` of these texts, one behind the other (V7k).
pub fn print(generator: *Generator, parts: []const Value) void {
    const builder = generator.builder;
    const kind = core.LLVMArrayType(typeFor(generator), @intCast(parts.len));
    const all = atBeginning(generator, kind);
    for (parts, 0..) |part, position| {
        var indices = [_]Value{ long(generator, 0), long(generator, position) };
        const place = core.LLVMBuildInBoundsGEP2(builder, kind, all, &indices, 2, "");
        _ = core.LLVMBuildStore(builder, text(generator, bytes(generator, part), length(generator, part)), place);
    }
    _ = call(generator, "ozone_print", generator.typeFor(.void), &.{ all, long(generator, parts.len) });
}

/// `a == b`, `a < b` and their like, by the bytes (V7i).
pub fn compare(generator: *Generator, sign: tree.Sign, a: Value, b: Value) Value {
    const builder = generator.builder;
    const first = length(generator, a);
    const second = length(generator, b);
    const int = generator.typeFor(.int);
    if (sign == .@"==" or sign == .@"!=") {
        // Most texts that are different have different lengths as well.
        const same_length = core.LLVMBuildICmp(builder, .LLVMIntEQ, first, second, "");
        const from = core.LLVMGetInsertBlock(builder);
        const look = generator.newBlock("bytes");
        const behind = generator.newBlock("compared");
        _ = core.LLVMBuildCondBr(builder, same_length, look, behind);
        core.LLVMPositionBuilderAtEnd(builder, look);
        const difference = call(generator, "memcmp", int, &.{ bytes(generator, a), bytes(generator, b), first });
        const same_bytes = core.LLVMBuildICmp(builder, .LLVMIntEQ, difference, core.LLVMConstNull(int), "");
        _ = core.LLVMBuildBr(builder, behind);
        core.LLVMPositionBuilderAtEnd(builder, behind);
        const result = core.LLVMBuildPhi(builder, generator.typeFor(.bool), "");
        var values = [_]Value{ core.LLVMConstNull(generator.typeFor(.bool)), same_bytes };
        var blocks = [_]llvm.types.LLVMBasicBlockRef{ from, look };
        core.LLVMAddIncoming(result, &values, &blocks, 2);
        return if (sign == .@"==") result else core.LLVMBuildNot(builder, result, "");
    }
    const shorter = core.LLVMBuildSelect(builder, core.LLVMBuildICmp(builder, .LLVMIntULT, first, second, ""), first, second, "");
    const difference = call(generator, "memcmp", int, &.{ bytes(generator, a), bytes(generator, b), shorter });
    const wanted: llvm.types.LLVMIntPredicate = switch (sign) {
        .@"<" => .LLVMIntSLT,
        .@"<=" => .LLVMIntSLE,
        .@">" => .LLVMIntSGT,
        .@">=" => .LLVMIntSGE,
        else => unreachable,
    };
    const by_bytes = core.LLVMBuildICmp(builder, wanted, difference, core.LLVMConstNull(int), "");
    const by_length = core.LLVMBuildICmp(builder, wanted, first, second, "");
    return core.LLVMBuildSelect(builder, core.LLVMBuildICmp(builder, .LLVMIntEQ, difference, core.LLVMConstNull(int), ""), by_length, by_bytes, "");
}

/// `s[i]` (V7j).
pub fn byte(generator: *Generator, at: files.Range, value: Value, kind: Type, position: Value) Error!Value {
    const builder = generator.builder;
    const form = numbers.whole(kind).?;
    const wide = if (form.bits == 64) position else if (form.has_sign) core.LLVMBuildSExt(builder, position, generator.typeFor(.long), "") else core.LLVMBuildZExt(builder, position, generator.typeFor(.long), "");
    const count = length(generator, value);
    // A number below 0 is a very large one without its sign.
    const is_outside = core.LLVMBuildICmp(builder, .LLVMIntUGE, wide, count, "");
    try generator.stops.check(at, is_outside, if (form.has_sign) "the position %lld is outside of a text with %lld bytes" else "the position %llu is outside of a text with %lld bytes", &.{ wide, count });
    var indices = [_]Value{wide};
    const place = core.LLVMBuildInBoundsGEP2(builder, generator.typeFor(.byte), bytes(generator, value), &indices, 1, "");
    return core.LLVMBuildLoad2(builder, generator.typeFor(.byte), place, "");
}

/// A new text with the bytes at an address, up to the first 0 (FF5).
pub fn fromC(generator: *Generator, at: files.Range, address: Value) Error!Value {
    const number = call(generator, "strlen", generator.typeFor(.long), &.{address});
    const too_long = core.LLVMBuildICmp(generator.builder, .LLVMIntUGT, number, long(generator, longest), "");
    try generator.stops.check(at, too_long, "a text of %lld bytes is too long", &.{number});
    return text(generator, callOwn(generator, .join, &.{ address, number, address, long(generator, 0) }), number);
}

/// A new text whose bytes nobody has written yet, for the library.
pub fn blank(generator: *Generator, count: Value) Value {
    const number = core.LLVMBuildZExt(generator.builder, count, generator.typeFor(.long), "");
    return text(generator, callOwn(generator, .begin, &.{number}), number);
}

// ---- Memory ----

/// The functions that get memory for a text. Each is made when the first one asks for it.
const Own = enum {
    /// Memory for a number of bytes that is not 0, with the 0 behind them already.
    take,
    /// The bytes of two texts in new memory.
    join,
    /// The same if nobody needs the first text any more. Its number of bytes still has the sign that says whether its memory can be used.
    grow,
    /// Memory for a number of bytes that can be 0.
    begin,
    /// Memory for more bytes with those of a text in front, for which nobody else needs that text any more. This is what `grow` begins with.
    stretch,
};

fn callOwn(generator: *Generator, what: Own, arguments: []const Value) Value {
    const address = generator.address();
    const number = generator.typeFor(.long);
    var parameters = [_]TypeRef{ address, number, address, number };
    if (what == .stretch) parameters[2] = number;
    const kind = switch (what) {
        .take, .begin => core.LLVMFunctionType(address, parameters[1..], 1, 0),
        .stretch => core.LLVMFunctionType(address, &parameters, 3, 0),
        .join, .grow => core.LLVMFunctionType(address, &parameters, 4, 0),
    };
    // No name of a program has an `@` in it, so this is never one of its functions.
    const name = switch (what) {
        inline else => |known_one| "ozone.@" ++ @tagName(known_one),
    };
    const made = core.LLVMGetNamedFunction(generator.module, name) orelse made: {
        const made = core.LLVMAddFunction(generator.module, name, kind);
        core.LLVMSetLinkage(made, .LLVMInternalLinkage);
        generator.watch(made);
        const outside = core.LLVMGetInsertBlock(generator.builder);
        const line = generator.lines.position();
        core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "text"));
        generator.lines.beginInside(made);
        switch (what) {
            .take => makeTake(generator, made),
            .join => makeJoin(generator, made),
            .grow => makeGrow(generator, made),
            .begin => makeBegin(generator, made),
            .stretch => makeStretch(generator, made),
        }
        core.LLVMPositionBuilderAtEnd(generator.builder, outside);
        generator.lines.goBack(line);
        break :made made;
    };
    return core.LLVMBuildCall2(generator.builder, kind, made, @constCast(arguments.ptr), @intCast(arguments.len), "");
}

/// How the memory of a text is divided: it goes in steps of 16 bytes, and from 128 bytes on in steps of a quarter of the largest power of two in the number
/// of bytes. Gives the number of bits of such a step. As this follows from the length alone, nobody has to remember how much memory a text has, and
/// one that grows by a byte after the other only seldom has to move.
fn stepBits(generator: *Generator, count: Value) Value {
    const builder = generator.builder;
    const least = core.LLVMBuildOr(builder, count, long(generator, 64), "");
    const zeros = calculations.intrinsic(generator, "llvm.ctlz", .long, &.{ least, core.LLVMConstInt(generator.typeFor(.bool), 1, 0) });
    return core.LLVMBuildSub(builder, long(generator, 61), zeros, "");
}

/// The memory for a number of bytes: the next step above it, so that there is always room for the 0.
fn room(generator: *Generator, count: Value) Value {
    const builder = generator.builder;
    const bits = stepBits(generator, count);
    const whole = core.LLVMBuildAdd(builder, core.LLVMBuildLShr(builder, count, bits, ""), long(generator, 1), "");
    return core.LLVMBuildShl(builder, whole, bits, "");
}

fn byteAt(generator: *Generator, address: Value, position: Value) Value {
    var indices = [_]Value{position};
    return core.LLVMBuildInBoundsGEP2(generator.builder, generator.typeFor(.byte), address, &indices, 1, "");
}

/// Stops the program if there was no memory, and otherwise goes on in a new block.
fn needMemory(generator: *Generator, made: Value) void {
    const builder = generator.builder;
    const nothing = generator.newBlock("nothing");
    const there = generator.newBlock("there");
    _ = core.LLVMBuildCondBr(builder, generator.isAddress(made), there, nothing);
    core.LLVMPositionBuilderAtEnd(builder, nothing);
    _ = call(generator, "ozone_no_memory", generator.typeFor(.void), &.{});
    _ = core.LLVMBuildUnreachable(builder);
    core.LLVMPositionBuilderAtEnd(builder, there);
}

fn endWithZero(generator: *Generator, address: Value, count: Value) void {
    _ = core.LLVMBuildStore(generator.builder, core.LLVMConstNull(generator.typeFor(.byte)), byteAt(generator, address, count));
}

fn makeTake(generator: *Generator, function: Value) void {
    const count = core.LLVMGetParam(function, 0);
    const made = call(generator, "malloc", generator.address(), &.{room(generator, count)});
    needMemory(generator, made);
    generator.heap.count(generator, .texts, 1);
    endWithZero(generator, made, count);
    _ = core.LLVMBuildRet(generator.builder, made);
}

/// An empty text has no memory of its own, but C still wants to find the 0.
fn makeBegin(generator: *Generator, function: Value) void {
    const builder = generator.builder;
    const count = core.LLVMGetParam(function, 0);
    const empty = generator.newBlock("empty");
    const some = generator.newBlock("some");
    _ = core.LLVMBuildCondBr(builder, core.LLVMBuildICmp(builder, .LLVMIntEQ, count, long(generator, 0), ""), empty, some);
    core.LLVMPositionBuilderAtEnd(builder, empty);
    _ = core.LLVMBuildRet(builder, bytes(generator, known(generator, "")));
    core.LLVMPositionBuilderAtEnd(builder, some);
    _ = core.LLVMBuildRet(builder, callOwn(generator, .take, &.{count}));
}

fn makeJoin(generator: *Generator, function: Value) void {
    const builder = generator.builder;
    const first = core.LLVMGetParam(function, 1);
    const second = core.LLVMGetParam(function, 3);
    const made = callOwn(generator, .begin, &.{core.LLVMBuildAdd(builder, first, second, "")});
    _ = core.LLVMBuildMemCpy(builder, made, 1, core.LLVMGetParam(function, 0), 1, first);
    _ = core.LLVMBuildMemCpy(builder, byteAt(generator, made, first), 1, core.LLVMGetParam(function, 2), 1, second);
    _ = core.LLVMBuildRet(builder, made);
}

fn makeGrow(generator: *Generator, function: Value) void {
    const builder = generator.builder;
    const first = core.LLVMGetParam(function, 1);
    const old = core.LLVMBuildAnd(builder, first, long(generator, ~is_written), "");
    const second = core.LLVMGetParam(function, 3);
    const made = callOwn(generator, .stretch, &.{ core.LLVMGetParam(function, 0), first, core.LLVMBuildAdd(builder, old, second, "") });
    _ = core.LLVMBuildMemCpy(builder, byteAt(generator, made, old), 1, core.LLVMGetParam(function, 2), 1, second);
    _ = core.LLVMBuildRet(builder, made);
}

fn makeStretch(generator: *Generator, function: Value) void {
    const builder = generator.builder;
    const a = core.LLVMGetParam(function, 0);
    const old = core.LLVMGetParam(function, 1);
    const count = core.LLVMGetParam(function, 2);
    const has_memory = generator.newBlock("stretch");
    const has_none = generator.newBlock("begin");
    const larger = generator.newBlock("larger");
    const there = generator.newBlock("there");
    _ = core.LLVMBuildCondBr(builder, core.LLVMBuildICmp(builder, .LLVMIntSGT, old, long(generator, 0), ""), has_memory, has_none);

    core.LLVMPositionBuilderAtEnd(builder, has_none);
    const begun = callOwn(generator, .begin, &.{count});
    _ = core.LLVMBuildMemCpy(builder, begun, 1, a, 1, core.LLVMBuildAnd(builder, old, long(generator, ~is_written), ""));
    _ = core.LLVMBuildRet(builder, begun);

    core.LLVMPositionBuilderAtEnd(builder, has_memory);
    const bits = stepBits(generator, old);
    // In the same step, the memory is the same as well.
    const difference = core.LLVMBuildLShr(builder, core.LLVMBuildXor(builder, old, count, ""), bits, "");
    const fits = core.LLVMBuildICmp(builder, .LLVMIntEQ, difference, long(generator, 0), "");
    _ = core.LLVMBuildCondBr(builder, fits, there, larger);

    core.LLVMPositionBuilderAtEnd(builder, larger);
    const moved = call(generator, "realloc", generator.address(), &.{ a, room(generator, count) });
    needMemory(generator, moved);
    const behind = core.LLVMGetInsertBlock(builder);
    _ = core.LLVMBuildBr(builder, there);

    core.LLVMPositionBuilderAtEnd(builder, there);
    const made = core.LLVMBuildPhi(builder, generator.address(), "");
    var values = [_]Value{ a, moved };
    var from = [_]llvm.types.LLVMBasicBlockRef{ has_memory, behind };
    core.LLVMAddIncoming(made, &values, &from, values.len);
    endWithZero(generator, made, count);
    _ = core.LLVMBuildRet(builder, made);
}

// ---- Having a text ----

/// What is done with every text in a value.
const Work = enum { own, end };

/// Gives what lies at an address its own bytes, after it was copied from somewhere else.
pub fn own(generator: *Generator, kind: Type, at: Value) Error!void {
    try work(generator, .own, kind, at);
}

/// Gives back the memory of every text in what lies at an address.
pub fn end(generator: *Generator, kind: Type, at: Value) Error!void {
    try work(generator, .end, kind, at);
}

/// Whether there is a text in values of this type, also in an object.
fn hasAny(generator: *const Generator, kind: Type) bool {
    if (kind.hasStar()) return false;
    if (kind.bare().declaration()) |id| return generator.program.structs[id].?.needs_end;
    return generator.program.hasText(kind);
}

fn work(generator: *Generator, what: Work, kind: Type, at: Value) Error!void {
    const builder = generator.builder;
    if (!hasAny(generator, kind)) return;
    if (kind.isText()) return workOnText(generator, what, at);
    if (kind.hasQuestion()) {
        const there = generator.newBlock("text");
        const behind = generator.newBlock("text");
        _ = core.LLVMBuildCondBr(builder, generator.hasByte(kind, at), there, behind);
        core.LLVMPositionBuilderAtEnd(builder, there);
        try work(generator, what, kind.withoutQuestion(), at);
        _ = core.LLVMBuildBr(builder, behind);
        core.LLVMPositionBuilderAtEnd(builder, behind);
        return;
    }
    var arguments = [_]Value{at};
    _ = core.LLVMBuildCall2(builder, workType(generator), try functionFor(generator, what, kind), &arguments, 1, "");
}

fn workOnText(generator: *Generator, what: Work, at: Value) void {
    const builder = generator.builder;
    const count_place = core.LLVMBuildStructGEP2(builder, typeFor(generator), at, 1, "");
    const count = core.LLVMBuildLoad2(builder, generator.typeFor(.long), count_place, "");
    const there = generator.newBlock("text");
    const behind = generator.newBlock("text");
    _ = core.LLVMBuildCondBr(builder, core.LLVMBuildICmp(builder, .LLVMIntSGT, count, long(generator, 0), ""), there, behind);
    core.LLVMPositionBuilderAtEnd(builder, there);
    const address = core.LLVMBuildLoad2(builder, generator.address(), at, "");
    switch (what) {
        .own => {
            const made = callOwn(generator, .take, &.{count});
            _ = core.LLVMBuildMemCpy(builder, made, 1, address, 1, count);
            _ = core.LLVMBuildStore(builder, made, at);
        },
        .end => {
            _ = call(generator, "free", generator.typeFor(.void), &.{address});
            generator.heap.count(generator, .texts, -1);
        },
    }
    _ = core.LLVMBuildBr(builder, behind);
    core.LLVMPositionBuilderAtEnd(builder, behind);
}

fn workType(generator: *Generator) TypeRef {
    var parameters = [_]TypeRef{generator.address()};
    return core.LLVMFunctionType(generator.typeFor(.void), &parameters, 1, 0);
}

/// The function that does this for an enum or a struct. It is made when the first one asks for it.
fn functionFor(generator: *Generator, what: Work, kind: Type) Error!Value {
    const word = if (kind.enumeration()) |id| generator.program.enums[id].?.name else generator.program.structs[kind.declaration().?].?.name;
    const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.{s}{s}", .{ if (what == .own) "+" else "~", word }, 0);
    if (core.LLVMGetNamedFunction(generator.module, name.ptr)) |made| return made;
    const made = core.LLVMAddFunction(generator.module, name.ptr, workType(generator));
    core.LLVMSetLinkage(made, .LLVMInternalLinkage);
    generator.watch(made);
    const outside = core.LLVMGetInsertBlock(generator.builder);
    const line = generator.lines.position();
    core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "texts"));
    generator.lines.beginInside(made);
    const at = core.LLVMGetParam(made, 0);
    if (kind.enumeration()) |id| try eachCase(generator, what, id, at) else if (generator.program.structs[kind.declaration().?].?.length) |count| {
        const round: arrays.Round = .begin(generator, long(generator, count), if (what == .own) .up else .down);
        try work(generator, what, generator.program.structs[kind.declaration().?].?.fields[0].type, arrays.elementAt(generator, kind, at, round.position));
        round.finish(generator);
    } else {
        const fields = generator.program.structs[kind.declaration().?].?.fields;
        for (fields, 0..) |field, position| {
            if (!hasAny(generator, field.type)) continue;
            try work(generator, what, field.type, core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), at, @intCast(position), ""));
        }
    }
    _ = core.LLVMBuildRetVoid(generator.builder);
    core.LLVMPositionBuilderAtEnd(generator.builder, outside);
    generator.lines.goBack(line);
    return made;
}

/// Goes to the texts of the case that is there.
fn eachCase(generator: *Generator, what: Work, id: u32, at: Value) Error!void {
    const builder = generator.builder;
    const cases = generator.program.enums[id].?.cases;
    const kind = enums.numberType(generator, id);
    const behind = generator.newBlock("text");
    // The number comes first in every enum.
    const choice = core.LLVMBuildSwitch(builder, core.LLVMBuildLoad2(builder, kind, at, ""), behind, @intCast(cases.len));
    for (cases, 0..) |case, number| {
        const has_text = for (case.carries) |carried| {
            if (hasAny(generator, carried.type)) break true;
        } else false;
        if (!has_text) continue;
        const inside = generator.newBlock("text");
        core.LLVMAddCase(choice, core.LLVMConstInt(kind, number, 0), inside);
        core.LLVMPositionBuilderAtEnd(builder, inside);
        for (case.carries, 0..) |carried, position| try work(generator, what, carried.type, enums.place(generator, id, @intCast(number), @intCast(position), at));
        _ = core.LLVMBuildBr(builder, behind);
    }
    core.LLVMPositionBuilderAtEnd(builder, behind);
}

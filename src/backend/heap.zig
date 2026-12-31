//! Objects from `new`, and what happens when an object ends.
//!
//! `generator.zig` comes here for the steps `new`, `end` and `replace`. The memory comes from `malloc` and goes back with `free`, as in C. What an end has
//! to do depends only on the type, so each struct that needs it gets one function `ozone.~User`: it runs the `deinit`, and then ends the fields from the
//! last to the first (M18), or the elements if it is an array. If a field leads to an object of the same struct, the function goes on with that one instead of calling itself
//! (M18a). It cannot be written out at each place, since a struct can lead back to itself by way of a `*User`.
//!
//! With `--leaks`, the program also counts: up for each `new`, down for each end. What is left when `main` returns was never deleted. It counts its texts
//! in the same way, for which nobody but the compiler is responsible.

const std = @import("std");
const llvm = @import("llvm");
const files = @import("../source/files.zig");
const Type = @import("../types/table.zig").Type;
const texts = @import("texts.zig");
const arrays = @import("arrays.zig");
const tables = @import("tables.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const Error = error{OutOfMemory};

/// What `--leaks` counts.
const Counted = enum { objects, texts };

pub const Heap = struct {
    /// Whether the program counts its objects.
    counts: bool,
    /// The variables with the number of objects and of texts, once they are needed.
    counters: std.EnumArray(Counted, Value) = .initFill(null),
    /// The function that ends an object, for each struct that has one so far.
    endings: std.AutoHashMapUnmanaged(Type, Value) = .empty,
    /// The same for objects from `new`, whose memory goes back as well. Only the tables of traits need these.
    endings_new: std.AutoHashMapUnmanaged(Type, Value) = .empty,

    /// Gets memory for an object without a value, and gives its address. The program stops if there is none (M4).
    pub fn make(heap: *Heap, generator: *Generator, at: files.Range, kind: Type) Error!Value {
        const long = generator.typeFor(.long);
        // `malloc(0)` may give no address, which would look as if there were no memory left.
        const size = @max(1, llvm.target.LLVMABISizeOfType(generator.layout, generator.typeFor(kind)));
        var parameters = [_]llvm.types.LLVMTypeRef{long};
        const made = generator.stops.call("malloc", core.LLVMFunctionType(generator.address(), &parameters, 1, 0), &.{core.LLVMConstInt(long, size, 0)});
        const is_missing = core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, made, core.LLVMConstNull(generator.address()), "");
        try generator.stops.check(at, is_missing, "no memory left", &.{});
        heap.count(generator, .objects, 1);
        return made;
    }

    /// Ends the object at an address. If its type has a `*`, it also gives the memory back. One that can be missing is asked for first: a `?*User` has
    /// the address 0 then, and a `?User` a byte behind it. For a `*Shape`, `at` is the whole value, with its table.
    pub fn end(heap: *Heap, generator: *Generator, kind: Type, at: Value) Error!void {
        if (generator.program.hasText(kind)) return texts.end(generator, kind, at);
        if (!kind.hasQuestion()) return heap.endThere(generator, kind, at);
        if (!kind.hasStar() and !generator.program.structs[kind.bare().declaration().?].?.needs_end) return;
        const is_there = if (kind.hasStar()) generator.isAddress(if (generator.program.isTrait(kind)) tables.object(generator, at) else at) else generator.hasByte(kind, at);
        const there = generator.newBlock("end");
        const behind = generator.newBlock("end");
        _ = core.LLVMBuildCondBr(generator.builder, is_there, there, behind);
        core.LLVMPositionBuilderAtEnd(generator.builder, there);
        try heap.endThere(generator, kind.withoutQuestion(), at);
        _ = core.LLVMBuildBr(generator.builder, behind);
        core.LLVMPositionBuilderAtEnd(generator.builder, behind);
    }

    /// Ends an object that is there for certain.
    fn endThere(heap: *Heap, generator: *Generator, kind: Type, at: Value) Error!void {
        if (generator.program.isTrait(kind)) return tables.end(generator, at);
        const object = kind.withoutStar();
        if (generator.program.structs[object.declaration().?].?.needs_end) {
            var arguments = [_]Value{at};
            _ = core.LLVMBuildCall2(generator.builder, endingType(generator), try heap.ending(generator, object), &arguments, 1, "");
        }
        if (kind.hasStar()) heap.giveBack(generator, at);
    }

    /// Gives back the memory of an object that has ended, or that was never made.
    pub fn giveBack(heap: *Heap, generator: *Generator, at: Value) void {
        _ = generator.stops.call("free", endingType(generator), &.{at});
        heap.count(generator, .objects, -1);
    }

    fn endingType(generator: *Generator) llvm.types.LLVMTypeRef {
        var parameters = [_]llvm.types.LLVMTypeRef{generator.address()};
        return core.LLVMFunctionType(core.LLVMVoidTypeInContext(generator.context), &parameters, 1, 0);
    }

    /// The function that ends an object from `new`, for somebody who does not know its type.
    pub fn endingNew(heap: *Heap, generator: *Generator, kind: Type) Error!Value {
        if (heap.endings_new.get(kind)) |made| return made;
        const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.~*{s}", .{generator.program.structs[kind.declaration().?].?.name}, 0);
        const made = core.LLVMAddFunction(generator.module, name.ptr, endingType(generator));
        core.LLVMSetLinkage(made, .LLVMInternalLinkage);
        generator.watch(made);
        try heap.endings_new.put(generator.arena, kind, made);
        const outside = core.LLVMGetInsertBlock(generator.builder);
        const line = generator.lines.position();
        defer generator.lines.goBack(line);
        core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "end"));
        generator.lines.beginInside(made);
        try heap.endThere(generator, kind.withStar(), core.LLVMGetParam(made, 0));
        _ = core.LLVMBuildRetVoid(generator.builder);
        core.LLVMPositionBuilderAtEnd(generator.builder, outside);
        return made;
    }

    /// The function that ends an object of this struct. It is made when the first one asks for it.
    fn ending(heap: *Heap, generator: *Generator, kind: Type) Error!Value {
        if (heap.endings.get(kind)) |made| return made;
        const structure = generator.program.structs[kind.declaration().?].?;
        const name = try std.fmt.allocPrintSentinel(generator.arena, "ozone.~{s}", .{structure.name}, 0);
        const made = core.LLVMAddFunction(generator.module, name.ptr, endingType(generator));
        core.LLVMSetLinkage(made, .LLVMInternalLinkage);
        generator.watch(made);
        // It is known before it has its content, as it can be needed in there.
        try heap.endings.put(generator.arena, kind, made);

        const outside = core.LLVMGetInsertBlock(generator.builder);
        const line = generator.lines.position();
        defer generator.lines.goBack(line);
        core.LLVMPositionBuilderAtEnd(generator.builder, core.LLVMAppendBasicBlockInContext(generator.context, made, "end"));
        generator.lines.beginInside(made);
        const first = core.LLVMGetParam(made, 0);
        // The field that leads to the next object of the same struct, if there is one (M18a).
        const next: ?usize = for (structure.fields, 0..) |field, position| {
            if (field.type.hasStar() and field.type.bare() == kind) break position;
        } else null;
        const start = core.LLVMGetInsertBlock(generator.builder);
        const round = if (next != null) generator.newBlock("end") else start;
        var object = first;
        if (next != null) {
            _ = core.LLVMBuildBr(generator.builder, round);
            core.LLVMPositionBuilderAtEnd(generator.builder, round);
            object = core.LLVMBuildPhi(generator.builder, generator.address(), "");
        }
        if (structure.deinit) |id| {
            const in_registers = generator.byValue(id, 0);
            var arguments = [_]Value{if (in_registers) core.LLVMBuildLoad2(generator.builder, generator.typeFor(kind), object, "") else object};
            const called = try generator.functionType(generator.program.functions[id], id);
            _ = core.LLVMBuildCall2(generator.builder, called, generator.functions[id], &arguments, 1, "");
        }
        // The only field of an array stands for all of its elements.
        if (structure.length != null) try arrays.end(generator, kind, object);
        var position = if (structure.length == null) structure.fields.len else 0;
        while (position > 0) {
            position -= 1;
            if (position == next) continue;
            const field = structure.fields[position].type;
            const needs_end = field.hasStar() or if (field.bare().declaration()) |inner| generator.program.structs[inner].?.needs_end else generator.program.hasText(field);
            if (!needs_end) continue;
            const place = core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), object, @intCast(position), "");
            try heap.end(generator, field, generator.follow(field, place));
        }
        if (next) |own| {
            const place = core.LLVMBuildStructGEP2(generator.builder, generator.typeFor(kind), object, @intCast(own), "");
            const following = core.LLVMBuildLoad2(generator.builder, generator.address(), place, "");
            // Whoever has called this gives the memory of the first one back.
            const again = generator.newBlock("end");
            const behind = generator.newBlock("end");
            _ = core.LLVMBuildCondBr(generator.builder, core.LLVMBuildICmp(generator.builder, .LLVMIntEQ, object, first, ""), behind, again);
            core.LLVMPositionBuilderAtEnd(generator.builder, again);
            heap.giveBack(generator, object);
            _ = core.LLVMBuildBr(generator.builder, behind);
            core.LLVMPositionBuilderAtEnd(generator.builder, behind);
            const last = generator.newBlock("end");
            _ = core.LLVMBuildCondBr(generator.builder, generator.isAddress(following), round, last);
            var values = [_]Value{ first, following };
            var from = [_]llvm.types.LLVMBasicBlockRef{ start, behind };
            core.LLVMAddIncoming(object, &values, &from, 2);
            core.LLVMPositionBuilderAtEnd(generator.builder, last);
        }
        _ = core.LLVMBuildRetVoid(generator.builder);
        core.LLVMPositionBuilderAtEnd(generator.builder, outside);
        return made;
    }

    // ---- `--leaks` ----

    pub fn count(heap: *Heap, generator: *Generator, what: Counted, change: i64) void {
        if (!heap.counts) return;
        const long = generator.typeFor(.long);
        const counter = heap.counterIn(generator, what);
        const old = core.LLVMBuildLoad2(generator.builder, long, counter, "");
        const new = core.LLVMBuildAdd(generator.builder, old, core.LLVMConstInt(long, @bitCast(change), 1), "");
        _ = core.LLVMBuildStore(generator.builder, new, counter);
    }

    fn counterIn(heap: *Heap, generator: *Generator, what: Counted) Value {
        const counter = heap.counters.getPtr(what);
        if (counter.* == null) {
            const long = generator.typeFor(.long);
            counter.* = core.LLVMAddGlobal(generator.module, long, if (what == .objects) "ozone.objects" else "ozone.texts");
            core.LLVMSetInitializer(counter.*, core.LLVMConstInt(long, 0, 0));
            core.LLVMSetLinkage(counter.*, .LLVMInternalLinkage);
        }
        return counter.*;
    }

    /// Stops the program behind `main` if an object is left.
    pub fn report(heap: *Heap, generator: *Generator) Error!void {
        if (!heap.counts) return;
        const long = generator.typeFor(.long);
        const left = core.LLVMBuildLoad2(generator.builder, long, heap.counterIn(generator, .objects), "");
        const is_wrong = core.LLVMBuildICmp(generator.builder, .LLVMIntNE, left, core.LLVMConstInt(long, 0, 0), "");
        try generator.stops.stopIf(is_wrong, "objects from `new` that were never deleted: %lld", &.{left});
        // Nobody deletes a text, so this can only be a fault of the compiler.
        const texts_left = core.LLVMBuildLoad2(generator.builder, long, heap.counterIn(generator, .texts), "");
        const is_lost = core.LLVMBuildICmp(generator.builder, .LLVMIntNE, texts_left, core.LLVMConstInt(long, 0, 0), "");
        try generator.stops.stopIf(is_lost, "a fault in the compiler, please report it: %lld texts were never freed", &.{texts_left});
    }
};

//! Ending a program with a message, when something happens in it that must not happen (P5).
//!
//! `numbers.zig` asks for a check, and gets a branch: in the good case, the program goes on, and in the other one, it writes a line
//! such as `shop.oz:42: 2147483647 + 1 does not fit into an int`. `runtime.zig` then prints the call stack and ends the program with the status 1.

const std = @import("std");
const llvm = @import("llvm");
const files = @import("../source/files.zig");

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;

pub const Stops = struct {
    arena: std.mem.Allocator,
    context: llvm.types.LLVMContextRef,
    module: llvm.types.LLVMModuleRef,
    builder: llvm.types.LLVMBuilderRef,
    source: files.Sources,
    /// The offset at which each line of each file begins. A program can have a check in every line, and counting the lines anew for each of
    /// them would take longer and longer.
    lines: []const u32,
    /// What a check does. Only `fast_loops.zig` changes it, and sets it back.
    way: enum { stop, note, skip } = .stop,
    /// Where a check with the way `note` remembers that something was wrong: the place of a `bool` in the function that is being made.
    noted: Value = null,

    /// Has to be called once for a module.
    pub fn prepare(arena: std.mem.Allocator, context: llvm.types.LLVMContextRef, module: llvm.types.LLVMModuleRef, builder: llvm.types.LLVMBuilderRef, source: files.Sources) error{OutOfMemory}!Stops {
        var lines: std.ArrayList(u32) = .empty;
        for (source.all) |one| {
            try lines.append(arena, one.start);
            for (one.text, one.start + 1..) |byte, next| if (byte == '\n') try lines.append(arena, @intCast(next));
        }
        return .{ .arena = arena, .context = context, .module = module, .builder = builder, .source = source, .lines = lines.items };
    }

    /// Stops the program if `wrong` is true. `text` is the message in the form of `printf` in C, and `values` are the numbers for
    /// it, as an `i64` or a `double`. Afterwards, the builder stands where the program goes on.
    pub fn check(stops: *Stops, at: files.Range, wrong: Value, text: []const u8, values: []const Value) error{OutOfMemory}!void {
        switch (stops.way) {
            .stop => {},
            .note => return stops.note(wrong),
            .skip => return,
        }
        const all = try stops.withFile(at, values);
        try stops.stopIf(wrong, try stops.withLine(at, text), all);
    }

    /// The text with the place in front of it. The name of the file is a value and not a part of the text, as it could contain a `%`.
    fn withLine(stops: *Stops, at: files.Range, text: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(stops.arena, "%s:{d}: {s}", .{ stops.lineAt(at.start), text });
    }

    fn withFile(stops: *Stops, at: files.Range, values: []const Value) error{OutOfMemory}![]const Value {
        const all = try stops.arena.alloc(Value, values.len + 1);
        all[0] = core.LLVMBuildGlobalStringPtr(stops.builder, (try stops.arena.dupeZ(u8, stops.source.at(at.start).name)).ptr, "");
        @memcpy(all[1..], values);
        return all;
    }

    /// Remembers that something is wrong, without stopping.
    pub fn note(stops: *Stops, wrong: Value) void {
        const kind = core.LLVMInt1TypeInContext(stops.context);
        const before = core.LLVMBuildLoad2(stops.builder, kind, stops.noted, "");
        _ = core.LLVMBuildStore(stops.builder, core.LLVMBuildOr(stops.builder, before, wrong, ""), stops.noted);
    }

    /// The same without a place in the source.
    pub fn stopIf(stops: *Stops, wrong: Value, text: []const u8, values: []const Value) error{OutOfMemory}!void {
        const go_on = stops.begin(wrong);
        try stops.end(text, values, go_on);
    }

    /// Makes the two ways of a check, and leaves the builder in the one that stops the program. It is for messages with values that take some work to
    /// make, which only this way should do. `finish` ends it.
    pub fn begin(stops: *Stops, wrong: Value) llvm.types.LLVMBasicBlockRef {
        const function = core.LLVMGetBasicBlockParent(core.LLVMGetInsertBlock(stops.builder));
        const stop = core.LLVMAppendBasicBlockInContext(stops.context, function, "stop");
        const go_on = core.LLVMAppendBasicBlockInContext(stops.context, function, "fine");
        _ = core.LLVMBuildCondBr(stops.builder, wrong, stop, go_on);
        core.LLVMPositionBuilderAtEnd(stops.builder, stop);
        return go_on;
    }

    /// Writes the message with its line, ends the program, and leaves the builder where it goes on.
    pub fn finish(stops: *Stops, at: files.Range, text: []const u8, values: []const Value, go_on: llvm.types.LLVMBasicBlockRef) error{OutOfMemory}!void {
        const all = try stops.withFile(at, values);
        try stops.end(try stops.withLine(at, text), all, go_on);
    }

    fn end(stops: *Stops, text: []const u8, values: []const Value, go_on: llvm.types.LLVMBasicBlockRef) error{OutOfMemory}!void {
        const int = core.LLVMInt32TypeInContext(stops.context);
        const address = core.LLVMPointerTypeInContext(stops.context, 0);
        const line = try std.fmt.allocPrintSentinel(stops.arena, "{s}\n", .{text}, 0);
        const arguments = try stops.arena.alloc(Value, values.len + 2);
        arguments[0] = core.LLVMConstInt(int, 2, 0);
        arguments[1] = core.LLVMBuildGlobalStringPtr(stops.builder, line.ptr, "");
        @memcpy(arguments[2..], values);
        var parameters = [_]llvm.types.LLVMTypeRef{ int, address };
        // What the program has printed so far comes before the reason why it ends (V7k).
        _ = stops.call("ozone_flush", core.LLVMFunctionType(core.LLVMVoidTypeInContext(stops.context), null, 0, 0), &.{});
        _ = stops.call("dprintf", core.LLVMFunctionType(int, &parameters, 2, 1), arguments);
        _ = stops.call("ozone_stop", core.LLVMFunctionType(core.LLVMVoidTypeInContext(stops.context), null, 0, 0), &.{});
        _ = core.LLVMBuildUnreachable(stops.builder);
        core.LLVMPositionBuilderAtEnd(stops.builder, go_on);
    }

    /// Calls a function of the C library.
    pub fn call(stops: *Stops, name: [*:0]const u8, kind: llvm.types.LLVMTypeRef, arguments: []const Value) Value {
        const function = core.LLVMGetNamedFunction(stops.module, name) orelse core.LLVMAddFunction(stops.module, name, kind);
        return core.LLVMBuildCall2(stops.builder, kind, function, @constCast(arguments.ptr), @intCast(arguments.len), "");
    }

    /// The line of an offset in its file, counted from 1.
    pub fn lineAt(stops: *const Stops, offset: u32) usize {
        return std.sort.upperBound(u32, stops.lines, offset, order) - std.sort.lowerBound(u32, stops.lines, stops.source.at(offset).start, order);
    }

    fn order(offset: u32, line: u32) std.math.Order {
        return std.math.order(offset, line);
    }
};

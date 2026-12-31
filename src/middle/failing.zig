//! The part of the builder that knows exceptions: `try f()`, `f() catch b`, and a `return` that gives one.
//!
//! A call that can fail is the last step of its block, and the block ends with `failed`, from where one way goes on with the result and the other one
//! with the exception. So the checks see both ways like those of an `if`, and `leaving.zig` writes out for each of them what ends there. In front of the
//! call, `passOn` or `orCatch` says in `Builder.handler` what has to happen on the second way.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const checking = @import("../types/checker.zig");
const expressions = @import("../types/expressions.zig");
const steps = @import("steps.zig");
const objects = @import("objects.zig");
const leaving = @import("leaving.zig");
const all_exceptions = @import("all_exceptions.zig");
const Type = @import("../types/table.zig").Type;
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// A `try` block that is being translated.
pub const Attempt = struct { block: steps.BlockId, exception: steps.VariableId, first: usize };

/// What happens if a call fails.
pub const Handler = union(enum) {
    /// The function gives the exception to its own caller: `try`.
    pass_on,
    /// The program goes on in this block, and the exception is in this variable: `catch`.
    caught: struct { block: steps.BlockId, exception: steps.VariableId },
    /// The same for the `catch` of a `try` block. What stands on the list behind the number `first` belongs to the block and ends before that (R8).
    attempt: Attempt,

    /// The variable that gets the exception from a call. In a `try` block with several types of them, the call needs one of its own type first.
    pub fn placeFor(handler: Handler, builder: *Builder, kind: Type) Error!steps.VariableId {
        const wanted = switch (handler) {
            .pass_on => builder.exception.?,
            .caught => |caught| caught.exception,
            .attempt => |attempt| attempt.exception,
        };
        return if (builder.variables.items[wanted].type == kind) wanted else builder.variable("exception", kind);
    }
};

/// Whether a value is a call that can fail. If there is no `catch` around it, it leaves the function or a `try` block then.
pub fn canFail(types: *const checking.Types, value: *const tree.Expression) bool {
    return switch (types.calls.get(expressions.withoutGroups(value)) orelse return false) {
        .function, .method, .init => |id| types.signatures[id].exception != null,
        .copy, .case, .given, .own, .from_c, .log => false,
    };
}

// ---- Behind the call ----

/// The variable for the result of a call that can fail. If it fails, a variable of the program has to keep what it had, which a `defer` can still use.
/// So it only gets the result where there is one, by way of another variable.
pub fn placeFor(builder: *Builder, id: declarations.FunctionId, to: ?steps.VariableId) Error!?steps.VariableId {
    const wanted = to orelse return null;
    const one = builder.variables.items[wanted];
    if (wanted >= builder.written or one.type.bare().isObject() and !one.is_name) return wanted;
    const place = try builder.variable("value", builder.program.types.signatures[id].result);
    builder.variables.items[place].is_name = one.is_name;
    return place;
}

/// Gives a variable of the program the result that `placeFor` has kept away from it.
pub fn keep(builder: *Builder, at: files.Range, to: steps.VariableId, from: steps.VariableId) Error!void {
    try builder.step(at, if (builder.variables.items[to].is_name)
        .{ .name = .{ .to = to, .from = .{ .of = from, .path = &.{} } } }
    else
        .{ .assign = .{ .to = to, .value = .{ .copy = from } } });
}

/// Ends the block behind the step of a call, writes out the way for its `exception`, and begins the block for the result. `memory` is the variable with
/// that of a `new` if the call was its `init`.
pub fn divide(builder: *Builder, at: files.Range, handler: Handler, exception: steps.VariableId, memory: ?steps.VariableId) Error!void {
    const failed = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.end(.{ .failed = .{ .yes = failed, .no = behind } });
    builder.begin(failed);
    if (memory) |id| try builder.step(at, .{ .free = id });
    try note(builder, at, .next);
    switch (handler) {
        .pass_on => try leaving.fail(builder, at),
        .caught => |caught| {
            // What a chain has made behind its first `?.` ends with the chain, and it does not come to its end here.
            if (builder.skip) |skip| if (skip.first) |first| try leaving.leaveFailed(builder, at, first);
            builder.end(.{ .goto = caught.block });
        },
        .attempt => |attempt| {
            // R9: `e` can be any of them.
            if (exception != attempt.exception) try all_exceptions.pack(builder, at, attempt.exception, .{ .copy = exception });
            try leaving.leaveFailed(builder, at, attempt.first);
            if (!builder.ended) builder.end(.{ .goto = attempt.block });
        },
    }
    builder.begin(behind);
}

/// What happens to an exception that no `catch` behind the call handles.
pub fn handlerAround(builder: *const Builder) Handler {
    return if (builder.attempt) |attempt| .{ .attempt = attempt } else .pass_on;
}

/// Translates a call that can fail. Without a `to`, it has no result, or nobody needs it.
fn handled(builder: *Builder, value: *const tree.Expression, to: ?steps.VariableId, handler: Handler) Error!void {
    const inner = expressions.withoutGroups(value);
    // The chain around this value has nothing to do with the call.
    const skip = builder.skip;
    builder.skip = null;
    defer builder.skip = skip;
    builder.handler = handler;
    const id = to orelse return builder.run(inner);
    const wanted = builder.variables.items[id].type;
    if (wanted.bare().isObject()) return objects.store(builder, id, inner);
    const found = builder.program.types.expressions.get(inner).?;
    if (found == wanted) return builder.calculate(inner, id);
    // `f() catch undefined` is a `?int`, although `f` gives an `int` (R4a).
    const result = try builder.variable("value", found);
    try builder.calculate(inner, result);
    try builder.step(value.at, .{ .fit = .{ .to = id, .value = .{ .copy = result } } });
}

// ---- The trace ----

/// Adds this line to the trace of the exception that is on its way (R12). Nothing is written if nobody can read it.
fn note(builder: *Builder, at: files.Range, how: steps.Note) Error!void {
    if (builder.program.has_traces) try builder.step(at, .{ .note = how });
}

/// Begins a `catch`, at the start of its block, and gives what `is_handling` was before. The trace of its exception goes away with everything else that ends
/// there, on each way out of the `catch`. So what the `catch` calls can have exceptions of its own, and each has its own trace (R14).
fn beginHandling(builder: *Builder, at: files.Range) Error!bool {
    const outer = builder.is_handling;
    builder.is_handling = true;
    if (builder.program.has_traces) try leaving.add(builder, at, .trace);
    return outer;
}

// ---- `try` and `catch` ----

/// `try f()` (R3). If `f` gives an exception, the function ends as with a `return` (M16), or the `try` block around it does (R3a).
pub fn passOn(builder: *Builder, value: *const tree.Expression, to: ?steps.VariableId) Error!void {
    try handled(builder, value, to, handlerAround(builder));
}

/// `f() catch (e) b` (R4). `b` is only calculated if `f` has given an exception. It can also leave, and then nothing comes from there.
pub fn orCatch(builder: *Builder, inner: *const tree.Expression, to: ?steps.VariableId) Error!void {
    const program = builder.program;
    const one = inner.kind.caught;
    const id = program.types.calls.get(expressions.withoutGroups(one.value)).?;
    const kind = switch (id) {
        .function, .method, .init => |function| program.types.signatures[function].exception.?,
        .copy, .case, .given, .own, .from_c, .log => unreachable,
    };
    const exception = program.meanings.caught.get(inner) orelse try builder.variable("exception", kind);
    const failed = try builder.newBlock();
    const behind = try builder.newBlock();
    try handled(builder, one.value, to, .{ .caught = .{ .block = failed, .exception = exception } });
    builder.end(.{ .goto = behind });
    builder.begin(failed);
    const first = builder.ends.items.len;
    const outer = try beginHandling(builder, inner.at);
    switch (one.otherwise) {
        .value => |other| if (to) |place| try builder.store(other.at, place, other) else try builder.run(other),
        .leave => |way| try builder.leaveBy(way.at, way),
    }
    try leaving.close(builder, first);
    builder.is_handling = outer;
    if (!builder.ended) builder.end(.{ .goto = behind });
    builder.begin(behind);
}

// ---- `return` ----

/// `return ShopException.NotFound;`, and an `if` with an exception in one of its branches, where each branch leaves for itself.
pub fn giveBack(builder: *Builder, at: files.Range, value: *const tree.Expression) Error!void {
    const inner = expressions.withoutGroups(value);
    if (inner.kind != .choice) {
        try builder.store(at, builder.exception.?, value);
        try note(builder, at, if (builder.is_handling) .again else .first);
        return leaving.fail(builder, at);
    }
    const choice = inner.kind.choice;
    const yes = try builder.newBlock();
    const no = try builder.newBlock();
    try builder.decide(choice.condition, yes, no);
    for ([_]steps.BlockId{ yes, no }, [_]*const tree.Expression{ choice.then, choice.otherwise }) |start, branch| {
        builder.begin(start);
        const count = builder.ends.items.len;
        try builder.giveBack(at, branch);
        // What the first branch has made does not exist in the second one.
        builder.ends.shrinkRetainingCapacity(count);
    }
}

// ---- `try` blocks ----

/// `try { } catch (e) { }` (R7). Every call in the block that can fail leads to the `catch`, where nothing of the block is left.
pub fn block(builder: *Builder, one: *const tree.Statement) Error!void {
    const parts = one.kind.attempt;
    const outer = builder.attempt;
    const failed = try builder.newBlock();
    const behind = try builder.newBlock();
    const exception = builder.program.meanings.attempts.get(one).?;
    builder.attempt = .{ .block = failed, .exception = exception, .first = builder.ends.items.len };
    try builder.block(parts.block);
    builder.attempt = outer;
    if (!builder.ended) builder.end(.{ .goto = behind });
    builder.begin(failed);
    const first = builder.ends.items.len;
    const around = try beginHandling(builder, one.at);
    try builder.block(parts.handler);
    try leaving.close(builder, first);
    builder.is_handling = around;
    if (!builder.ended) builder.end(.{ .goto = behind });
    builder.begin(behind);
}

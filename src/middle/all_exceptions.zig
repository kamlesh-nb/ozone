//! The steps for the type `Exception`: packing one exception into it, taking it out again with `as`, and `message` and `trace` of whichever it is.
//!
//! `types/all_exceptions.zig` has made an enum of all exceptions of the program, so the steps are those of any enum (`cases.zig`). A call of `e.message()`
//! leads to a function that `builder.zig` makes with `through`. It asks for the case, takes the exception out and calls its own function, which
//! costs one jump and no table.

const std = @import("std");
const files = @import("../source/files.zig");
const declarations = @import("../names/declarations.zig");
const types = @import("../types/all_exceptions.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const optional = @import("optional.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// Converts a value to the type of `to`, as `fit` does it. An exception that stands for any of them is packed for that.
pub fn fit(builder: *Builder, at: files.Range, to: steps.VariableId, value: steps.Operand) Error!void {
    const variables = builder.variables.items;
    const from = value.kind(variables);
    if (!types.isAny(builder.program.declared, variables[to].type) or types.isAny(builder.program.declared, from)) {
        return builder.step(at, .{ .fit = .{ .to = to, .value = value } });
    }
    if (!from.hasQuestion()) return pack(builder, at, to, value);
    // One that can be missing is only packed if it is there.
    const there = try builder.variable("has", .bool);
    try builder.step(at, .{ .has = .{ .to = there, .from = .{ .of = value.copy, .path = &.{} } } });
    const yes = try builder.newBlock();
    const no = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.end(.{ .branch = .{ .condition = .{ .copy = there }, .yes = yes, .no = no } });
    builder.begin(yes);
    const inner = try builder.variable("value", from.withoutQuestion());
    try builder.step(at, .{ .value = .{ .to = inner, .from = .{ .of = value.copy, .path = &.{} } } });
    try pack(builder, at, to, .{ .copy = inner });
    builder.end(.{ .goto = behind });
    builder.begin(no);
    try optional.setMissing(builder, at, to);
    builder.end(.{ .goto = behind });
    builder.begin(behind);
}

/// Puts an exception into the case that belongs to it.
pub fn pack(builder: *Builder, at: files.Range, to: steps.VariableId, value: steps.Operand) Error!void {
    const program = builder.program;
    const kind = builder.variables.items[to].type;
    const place = if (kind.hasQuestion()) try builder.variable("value", kind.withoutQuestion()) else to;
    const values = try program.arena.dupe(steps.Operand, &.{value});
    try builder.step(at, .{ .pack = .{ .to = place, .case = types.caseFor(program.types, program.declared.exception, value.kind(builder.variables.items)), .values = values } });
    if (place != to) try builder.step(at, .{ .fit = .{ .to = to, .value = .{ .copy = place } } });
}

/// `e as ShopException` (T5): the exception if it is one of these, and otherwise nothing.
pub fn cast(builder: *Builder, at: files.Range, to: steps.VariableId, value: steps.Operand) Error!void {
    const program = builder.program;
    const wanted = builder.variables.items[to].type.withoutQuestion();
    const case = types.caseFor(program.types, program.declared.exception, wanted);
    const number = try builder.variable("case", .uint);
    try builder.step(at, .{ .which = .{ .to = number, .value = value } });
    const is_this = try builder.variable("same", .bool);
    try builder.step(at, .{ .between = .{ .to = is_this, .sign = .@"==", .left = .{ .copy = number }, .right = .{ .known = .{ .type = .uint, .value = .{ .whole = case } } } } });
    const yes = try builder.newBlock();
    const no = try builder.newBlock();
    const behind = try builder.newBlock();
    builder.end(.{ .branch = .{ .condition = .{ .copy = is_this }, .yes = yes, .no = no } });
    builder.begin(yes);
    const inner = try builder.variable("value", wanted);
    try builder.step(at, .{ .unpack = .{ .to = inner, .from = value.copy, .case = case, .position = 0 } });
    try builder.step(at, .{ .fit = .{ .to = to, .value = .{ .copy = inner } } });
    builder.end(.{ .goto = behind });
    builder.begin(no);
    try optional.setMissing(builder, at, to);
    builder.end(.{ .goto = behind });
    builder.begin(behind);
}

/// The content of `message` or `trace` for an `Exception`: it calls the function of the exception that the value is. The first variable is `self`, and the
/// last block is ended.
pub fn through(builder: *Builder, source: declarations.Function, result: steps.VariableId) Error!void {
    const program = builder.program;
    const at = source.name.at;
    const cases = program.types.enums[program.declared.exception].?.cases;
    if (cases.len == 0) {
        // Without an exception in the program, nobody can call it.
        try builder.step(at, .{ .assign = .{ .to = result, .value = .{ .known = .{ .type = .string, .value = .{ .text = "" } } } } });
        return builder.end(.@"return");
    }
    const number = try builder.variable("case", .uint);
    try builder.step(at, .{ .which = .{ .to = number, .value = .{ .copy = 0 } } });
    const ways = try program.arena.alloc(steps.End.Case, cases.len - 1);
    for (ways, 0..) |*way, position| way.* = .{ .value = .{ .known = .{ .type = .uint, .value = .{ .whole = position } } }, .to = try builder.newBlock() };
    // One of the cases always fits, so the last one needs no question.
    const last = try builder.newBlock();
    builder.end(if (ways.len == 0) .{ .goto = last } else .{ .choose = .{ .value = .{ .copy = number }, .cases = ways, .otherwise = last } });
    for (cases, 0..) |case, position| {
        builder.begin(if (position < ways.len) ways[position].to else last);
        const kind: Type = case.carries[0].type;
        const inner = try builder.variable("exception", kind);
        try builder.step(at, .{ .unpack = .{ .to = inner, .from = 0, .case = @intCast(position), .position = 0 } });
        const own = program.types.enums[kind.enumeration().?].?.methods.get(source.name.text).?;
        const arguments = try program.arena.dupe(steps.Operand, &.{.{ .copy = inner }});
        try builder.step(at, .{ .call = .{ .to = result, .function = try program.number(.{ .function = own }), .arguments = arguments } });
        builder.end(.@"return");
    }
}

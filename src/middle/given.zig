//! The functions that every enum has by itself: `toString`, `name`, `value`, `from`, and the one behind `==` (G6, G9 to G12a).
//!
//! `builder.zig` comes here for a call of one of them. Each becomes a function of the middle form, like the `copy` of a struct in `copying.zig`, and only if
//! something calls it. It is made of the same steps as a function that somebody has written, so the checks and the machine code need to know nothing
//! about it.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const enums = @import("../types/enums.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const optional = @import("optional.zig");
const own_values = @import("values.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

/// One of the functions of an enum, as the builder keeps it on its list.
pub const Function = struct { enumeration: declarations.Id, what: enums.Given };

// ---- Using them ----

/// Calls one of the functions with these arguments.
pub fn call(builder: *Builder, at: files.Range, one: Function, arguments: []const steps.Operand, wanted: ?steps.VariableId) Error!steps.VariableId {
    const to = wanted orelse try builder.variable("value", enums.givenResult(builder.program.types, one.enumeration, one.what));
    const all = try builder.program.arena.dupe(steps.Operand, arguments);
    try builder.step(at, .{ .call = .{ .to = to, .function = try builder.program.number(.{ .given = one }), .arguments = all } });
    return to;
}

/// `a == b` and `a != b` for two values of an enum. If no case carries anything, only the numbers of the cases are compared.
pub fn compare(builder: *Builder, at: files.Range, to: steps.VariableId, sign: tree.Sign, id: declarations.Id, left: steps.Operand, right: steps.Operand) Error!void {
    if (!builder.program.types.enums[id].?.carries()) {
        const a = try caseIn(builder, at, left);
        const b = try caseIn(builder, at, right);
        return builder.step(at, .{ .between = .{ .to = to, .sign = sign, .left = a, .right = b } });
    }
    if (sign == .@"==") {
        _ = try call(builder, at, .{ .enumeration = id, .what = .same }, &.{ left, right }, to);
        return;
    }
    const is_same = try call(builder, at, .{ .enumeration = id, .what = .same }, &.{ left, right }, null);
    try builder.step(at, .{ .before = .{ .to = to, .sign = .@"!", .value = .{ .copy = is_same } } });
}

/// The number of the case that a value has.
fn caseIn(builder: *Builder, at: files.Range, value: steps.Operand) Error!steps.Operand {
    if (value == .known) return .{ .known = .{ .type = .uint, .value = .{ .whole = value.known.value.case } } };
    const number = try builder.variable("case", .uint);
    try builder.step(at, .{ .which = .{ .to = number, .value = value } });
    return .{ .copy = number };
}

// ---- Their content ----

/// Makes the steps of a function. Its parameters are the first variables, and `result` is the one for the result. The last block is ended.
pub fn content(builder: *Builder, at: files.Range, one: Function, result: steps.VariableId) Error!void {
    switch (one.what) {
        .toString, .name, .value => try perCase(builder, at, one, result),
        .from => try find(builder, at, one.enumeration, result),
        .same => try same(builder, at, one.enumeration, result),
        .hash => try hashed(builder, at, one.enumeration, result),
    }
}

/// Gives what belongs to the case of the value.
fn perCase(builder: *Builder, at: files.Range, one: Function, result: steps.VariableId) Error!void {
    const arena = builder.program.arena;
    const cases = builder.program.types.enums[one.enumeration].?.cases;
    const number = try caseIn(builder, at, .{ .copy = 0 });
    const ways = try arena.alloc(steps.End.Case, cases.len - 1);
    for (ways, 0..) |*way, position| way.* = .{ .value = whole(.uint, position), .to = try builder.newBlock() };
    // One of the cases always fits, so the last one needs no question.
    const last = try builder.newBlock();
    builder.end(if (ways.len == 0) .{ .goto = last } else .{ .choose = .{ .value = number, .cases = ways, .otherwise = last } });
    const kind = builder.variables.items[result].type;
    for (cases, 0..) |case, position| {
        builder.begin(if (position < ways.len) ways[position].to else last);
        const value: steps.Operand = switch (one.what) {
            .toString => .{ .known = .{ .type = kind, .value = .{ .text = case.text } } },
            .name => .{ .known = .{ .type = kind, .value = .{ .text = case.name.text } } },
            else => whole(kind, case.number.?),
        };
        try builder.step(at, .{ .assign = .{ .to = result, .value = value } });
        builder.end(.@"return");
    }
}

/// Finds the case with a number or a text. For a text, the length decides first, so that only few are compared.
fn find(builder: *Builder, at: files.Range, id: declarations.Id, result: steps.VariableId) Error!void {
    const arena = builder.program.arena;
    const cases = builder.program.types.enums[id].?.cases;
    const kind = builder.variables.items[0].type;
    const nothing = try builder.newBlock();
    const found = try arena.alloc(steps.BlockId, cases.len);
    for (found) |*block| block.* = try builder.newBlock();
    if (kind != .string) {
        const ways = try arena.alloc(steps.End.Case, cases.len);
        for (cases, ways, found) |case, *way, block| way.* = .{ .value = whole(kind, case.number.?), .to = block };
        builder.end(.{ .choose = .{ .value = .{ .copy = 0 }, .cases = ways, .otherwise = nothing } });
    } else {
        const length = try builder.variable("length", .int);
        try builder.step(at, .{ .length = .{ .to = length, .of = .{ .copy = 0 } } });
        var lengths: std.AutoArrayHashMapUnmanaged(usize, steps.BlockId) = .empty;
        for (cases) |case| {
            const entry = try lengths.getOrPut(arena, case.text.len);
            if (!entry.found_existing) entry.value_ptr.* = try builder.newBlock();
        }
        const ways = try arena.alloc(steps.End.Case, lengths.count());
        for (ways, lengths.keys(), lengths.values()) |*way, count, block| way.* = .{ .value = whole(.int, count), .to = block };
        builder.end(.{ .choose = .{ .value = .{ .copy = length }, .cases = ways, .otherwise = nothing } });
        for (lengths.keys(), lengths.values()) |count, block| {
            builder.begin(block);
            for (cases, found) |case, to| if (case.text.len == count) {
                const is_this = try builder.variable("same", .bool);
                try builder.step(at, .{ .between = .{ .to = is_this, .sign = .@"==", .left = .{ .copy = 0 }, .right = .{ .known = .{ .type = .string, .value = .{ .text = case.text } } } } });
                const next = try builder.newBlock();
                builder.end(.{ .branch = .{ .condition = .{ .copy = is_this }, .yes = to, .no = next } });
                builder.begin(next);
            };
            builder.end(.{ .goto = nothing });
        }
    }
    for (found, 0..) |block, position| {
        builder.begin(block);
        try builder.step(at, .{ .assign = .{ .to = result, .value = .{ .known = .{ .type = builder.variables.items[result].type, .value = .{ .case = @intCast(position) } } } } });
        builder.end(.@"return");
    }
    builder.begin(nothing);
    try optional.setMissing(builder, at, result);
    builder.end(.@"return");
}

/// Compares two values of an enum of which some case carries something: first the cases, and then what the case carries, one after the other.
fn same(builder: *Builder, at: files.Range, id: declarations.Id, result: steps.VariableId) Error!void {
    const arena = builder.program.arena;
    const cases = builder.program.types.enums[id].?.cases;
    const equal = try builder.newBlock();
    const differs = try builder.newBlock();
    const a = try caseIn(builder, at, .{ .copy = 0 });
    const b = try caseIn(builder, at, .{ .copy = 1 });
    const is_same = try builder.variable("same", .bool);
    try builder.step(at, .{ .between = .{ .to = is_same, .sign = .@"==", .left = a, .right = b } });
    const inside = try builder.newBlock();
    builder.end(.{ .branch = .{ .condition = .{ .copy = is_same }, .yes = inside, .no = differs } });
    builder.begin(inside);
    var ways: std.ArrayList(steps.End.Case) = .empty;
    for (cases, 0..) |case, position| if (case.carries.len > 0) try ways.append(arena, .{ .value = whole(.uint, position), .to = try builder.newBlock() });
    builder.end(.{ .choose = .{ .value = a, .cases = ways.items, .otherwise = equal } });
    for (ways.items) |way| {
        const number: u32 = @intCast(way.value.known.value.whole);
        builder.begin(way.to);
        for (cases[number].carries, 0..) |carried, position| {
            var sides: [2]steps.VariableId = undefined;
            for (&sides, 0..) |*side, from| {
                side.* = try builder.variable(carried.name.text, carried.type);
                try builder.step(at, .{ .unpack = .{ .to = side.*, .from = @intCast(from), .case = number, .position = @intCast(position) } });
            }
            try values(builder, at, carried.type, sides, differs);
        }
        builder.end(.{ .goto = equal });
    }
    for ([_]steps.BlockId{ equal, differs }, [_]bool{ true, false }) |block, is_equal| {
        builder.begin(block);
        try builder.step(at, .{ .assign = .{ .to = result, .value = .{ .known = .{ .type = .bool, .value = .{ .truth = is_equal } } } } });
        builder.end(.@"return");
    }
}

/// Compares two values that a case carries. If they are different, it goes to `differs`, and otherwise the block that is open afterwards goes on.
fn values(builder: *Builder, at: files.Range, kind: Type, sides: [2]steps.VariableId, differs: steps.BlockId) Error!void {
    const behind = try builder.newBlock();
    var plain = sides;
    if (kind.hasQuestion()) {
        // Both are there, or neither is.
        const first = try builder.newBlock();
        const neither = try builder.newBlock();
        const both = try builder.newBlock();
        try ask(builder, at, sides[0], first, neither);
        builder.begin(neither);
        try ask(builder, at, sides[1], differs, behind);
        builder.begin(first);
        try ask(builder, at, sides[1], both, differs);
        builder.begin(both);
        for (sides, &plain) |side, *value| {
            value.* = try builder.variable("value", kind.withoutQuestion());
            try builder.step(at, .{ .value = .{ .to = value.*, .from = .{ .of = side, .path = &.{} } } });
        }
    }
    const is_same = try builder.variable("same", .bool);
    const left: steps.Operand = .{ .copy = plain[0] };
    const right: steps.Operand = .{ .copy = plain[1] };
    if (kind.withoutQuestion().enumeration()) |id| {
        try compare(builder, at, is_same, .@"==", id, left, right);
    } else try builder.step(at, .{ .between = .{ .to = is_same, .sign = .@"==", .left = left, .right = right } });
    builder.end(.{ .branch = .{ .condition = .{ .copy = is_same }, .yes = behind, .no = differs } });
    builder.begin(behind);
}

/// Puts the hashes of the case and of what it carries together: each time the one so far, times 31, and the next one (N8).
fn hashed(builder: *Builder, at: files.Range, id: declarations.Id, result: steps.VariableId) Error!void {
    const cases = builder.program.types.enums[id].?.cases;
    const number = try caseIn(builder, at, .{ .copy = 0 });
    try own_values.hash(builder, at, .uint, number, result);
    var ways: std.ArrayList(steps.End.Case) = .empty;
    for (cases, 0..) |case, position| if (case.carries.len > 0) try ways.append(builder.program.arena, .{ .value = whole(.uint, position), .to = try builder.newBlock() });
    if (ways.items.len == 0) return builder.end(.@"return");
    const behind = try builder.newBlock();
    builder.end(.{ .choose = .{ .value = number, .cases = ways.items, .otherwise = behind } });
    for (ways.items) |way| {
        const which: u32 = @intCast(way.value.known.value.whole);
        builder.begin(way.to);
        for (cases[which].carries, 0..) |carried, position| {
            var value = try builder.variable(carried.name.text, carried.type);
            try builder.step(at, .{ .unpack = .{ .to = value, .from = 0, .case = which, .position = @intCast(position) } });
            try builder.step(at, .{ .between = .{ .to = result, .sign = .@"*", .left = .{ .copy = result }, .right = whole(.ulong, 31) } });
            const next = try builder.newBlock();
            const part = try builder.variable("hash", .ulong);
            const kind = carried.type.withoutQuestion();
            if (carried.type.hasQuestion()) {
                const there = try builder.newBlock();
                const missing = try builder.newBlock();
                try ask(builder, at, value, there, missing);
                // A missing value is not the same as a 0, whose hash is 0.
                builder.begin(missing);
                try builder.step(at, .{ .between = .{ .to = result, .sign = .@"+", .left = .{ .copy = result }, .right = whole(.ulong, 1) } });
                builder.end(.{ .goto = next });
                builder.begin(there);
                const from = value;
                value = try builder.variable("value", kind);
                try builder.step(at, .{ .value = .{ .to = value, .from = .{ .of = from, .path = &.{} } } });
            }
            try own_values.hash(builder, at, kind, .{ .copy = value }, part);
            try builder.step(at, .{ .between = .{ .to = result, .sign = .@"+", .left = .{ .copy = result }, .right = .{ .copy = part } } });
            builder.end(.{ .goto = next });
            builder.begin(next);
        }
        builder.end(.{ .goto = behind });
    }
    builder.begin(behind);
    builder.end(.@"return");
}

fn ask(builder: *Builder, at: files.Range, of: steps.VariableId, yes: steps.BlockId, no: steps.BlockId) Error!void {
    const is_there = try builder.variable("has", .bool);
    try builder.step(at, .{ .has = .{ .to = is_there, .from = .{ .of = of, .path = &.{} } } });
    builder.end(.{ .branch = .{ .condition = .{ .copy = is_there }, .yes = yes, .no = no } });
}

fn whole(kind: Type, value: i128) steps.Operand {
    return .{ .known = .{ .type = kind, .value = .{ .whole = value } } };
}

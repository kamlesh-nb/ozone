//! The part of the builder that knows cases: `switch`, over numbers and over enums, and the values of an enum.
//!
//! A `switch` becomes one `choose`, which goes to the block of the right `case`. For an enum, the step `which` asks for the number of its case first, so
//! that both kinds are the same from there on, and the block of a `case` begins with taking out what it has names for (G3).

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const expressions = @import("../types/expressions.zig");
const enums = @import("../types/enums.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const optional = @import("optional.zig");
const Builder = @import("builder.zig").Builder;

const Error = error{OutOfMemory};

// ---- `switch` ----

/// The way out of the block in front of the cases. A text is compared with one value after the other, and everything else goes to its block at once.
fn choose(builder: *Builder, at: files.Range, value: steps.Operand, all: []const steps.End.Case, otherwise: steps.BlockId) Error!void {
    if (value.kind(builder.variables.items) != .string) return builder.end(.{ .choose = .{ .value = value, .cases = all, .otherwise = otherwise } });
    for (all, 1..) |case, count| {
        const result = try builder.variable("value", .bool);
        try builder.step(at, .{ .between = .{ .to = result, .sign = .@"==", .left = value, .right = case.value } });
        const next = if (count == all.len) otherwise else try builder.newBlock();
        builder.end(.{ .branch = .{ .condition = .{ .copy = result }, .yes = case.to, .no = next } });
        if (count < all.len) builder.begin(next);
    }
    if (all.len == 0) builder.end(.{ .goto = otherwise });
}

/// A `switch`. Every `case` gets a block. If it has a condition that is not true, the next `case` with the same value is looked for (C19),
/// and only its own values have to be compared again for that.
pub fn switchOver(builder: *Builder, one: tree.Switch) Error!void {
    const arena = builder.program.arena;
    const whole = try builder.alone(one.value);
    const kind = whole.kind(builder.variables.items);
    const value: steps.Operand = if (kind.enumeration() == null) whole else value: {
        const number = try builder.variable("case", .uint);
        try builder.step(one.value.at, .{ .which = .{ .to = number, .value = whole } });
        break :value .{ .copy = number };
    };
    const entries = try arena.alloc(steps.BlockId, one.choices.len);
    for (entries) |*entry| entry.* = try builder.newBlock();
    // Without a `default`, the cases of an enum are all there (G4), and the last one that takes its values always needs no question.
    const last = if (kind.enumeration() != null and one.default == null) lastAlways(one.choices) else null;
    const otherwise = if (last) |position| entries[position] else try builder.newBlock();
    var behind: ?steps.BlockId = if (one.default == null and last == null) otherwise else null;

    // From the last one to the first, so that `next` always has the first `case` behind the one that is looked at.
    var next: std.AutoHashMapUnmanaged(i128, steps.BlockId) = .empty;
    const others = try arena.alloc([]const steps.End.Case, one.choices.len);
    var numbered: std.StringArrayHashMapUnmanaged(void) = .empty;
    var position = one.choices.len;
    while (position > 0) {
        position -= 1;
        const values = one.choices[position].values;
        const again = try arena.alloc(steps.End.Case, values.len);
        for (values, again) |written, *case| {
            const known = try numberFor(builder, written, kind);
            const found = try next.getOrPutValue(arena, try numberIn(builder, &numbered, known), otherwise);
            case.* = .{ .value = known, .to = found.value_ptr.* };
            found.value_ptr.* = entries[position];
        }
        others[position] = again;
    }
    // All values in the order of the source, each at the place where it stands first.
    var all: std.ArrayList(steps.End.Case) = .empty;
    for (one.choices, entries) |choice, entry| for (choice.values) |written| {
        const known = try numberFor(builder, written, kind);
        if (next.get(try numberIn(builder, &numbered, known)).? == entry) try all.append(arena, .{ .value = known, .to = entry });
    };
    try choose(builder, one.value.at, value, all.items, otherwise);

    const before = try builder.given.clone(arena);
    var given = try before.clone(arena);
    for (one.choices, entries, others) |choice, entry, again| {
        builder.begin(entry);
        builder.given = try before.clone(arena);
        if (kind.enumeration() != null) try takeOut(builder, whole, choice);
        if (choice.guard) |guard| {
            const yes = try builder.newBlock();
            const no = try builder.newBlock();
            try builder.decide(guard, yes, no);
            builder.begin(no);
            try choose(builder, one.value.at, value, again, otherwise);
            builder.begin(yes);
        }
        try builder.block(choice.body);
        given.setUnion(builder.given);
        if (!builder.ended) try builder.goTo(&behind);
    }
    builder.given = before;
    if (one.default) |default| {
        builder.begin(otherwise);
        try builder.block(default);
        if (!builder.ended) try builder.goTo(&behind);
    }
    builder.given.setUnion(given);
    if (behind) |id| builder.begin(id);
}

/// The last `case` without a condition. An enum without a `default` always has one.
fn lastAlways(choices: []const tree.Choice) ?usize {
    var left = choices.len;
    while (left > 0) {
        left -= 1;
        if (choices[left].guard == null) return left;
    }
    return null;
}

/// The value of a `case` as a number, by which equal ones are found. A text has the number of its place in `numbered`.
fn numberIn(builder: *Builder, numbered: *std.StringArrayHashMapUnmanaged(void), known: steps.Operand) Error!i128 {
    if (known.known.value != .text) return known.known.value.whole;
    return @intCast((try numbered.getOrPut(builder.program.arena, known.known.value.text)).index);
}

/// The value of a `case`, or the number of the case that it names.
fn numberFor(builder: *Builder, written: *const tree.Expression, kind: Type) Error!steps.Operand {
    if (kind.enumeration() == null) return builder.operand(written);
    return .{ .known = .{ .type = .uint, .value = .{ .whole = builder.program.types.known.get(written).?.case } } };
}

/// Gives the names of a `case` what its case carries.
fn takeOut(builder: *Builder, whole: steps.Operand, choice: tree.Choice) Error!void {
    for (choice.values) |written| {
        const inner = expressions.withoutGroups(written);
        if (inner.kind != .call) continue;
        const case = builder.program.types.known.get(written).?.case;
        for (inner.kind.call.arguments, 0..) |name, position| {
            // An `_` has no variable.
            const to = builder.program.meanings.names.get(name) orelse continue;
            const from = if (whole == .copy) whole.copy else from: {
                const kept = try builder.variable("value", whole.known.type);
                try builder.step(written.at, .{ .assign = .{ .to = kept, .value = whole } });
                break :from kept;
            };
            try builder.step(name.at, .{ .unpack = .{ .to = to.variable, .from = from, .case = case, .position = @intCast(position) } });
        }
    }
}

// ---- Values ----

/// `Shape.Circle(2)`: the values from left to right, and then the case with all of them.
pub fn make(builder: *Builder, at: files.Range, found: enums.Found, written: []const *tree.Expression, wanted: ?steps.VariableId) Error!void {
    const values = try builder.program.arena.alloc(steps.Operand, written.len);
    for (written, values) |value, *operand| operand.* = try builder.operand(value);
    const to = wanted orelse try builder.variable("value", .enumerated(found.enumeration));
    try builder.step(at, .{ .pack = .{ .to = to, .case = found.number, .values = values } });
}

/// The value in front of the point of a method. Behind a `?.`, the chain goes on only if there is one.
pub fn inFront(builder: *Builder, of: *const tree.Expression, is_optional: bool) Error!steps.Operand {
    builder.part = of;
    if (!is_optional) return builder.operand(of);
    const from = (try optional.find(builder, of)).place;
    try optional.ask(builder, of.at, from);
    const result = try builder.variable("value", builder.program.types.expressions.get(expressions.withoutGroups(of)).?.withoutQuestion());
    try builder.step(of.at, .{ .value = .{ .to = result, .from = from } });
    return .{ .copy = result };
}

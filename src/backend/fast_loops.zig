//! Loops that calculate several numbers at once, although every calculation is checked.
//!
//! A processor can add four or more numbers with one instruction, but not if the program could stop behind each of them. So a loop such as
//! `for (x in a) { sum += x; }` is made twice. The plain one is always there and does exactly what the language says. In front of it, up to 512 rounds
//! are tried without any effect that somebody could notice, and all that is asked is whether something in them would not fit. If everything fits,
//! their results count. If not, or if it cannot be said for certain, the plain loop does the same rounds one after the other, and stops where it has to.
//!
//! This is only done with `--release`, and only for loops of which it is clear that the rounds do not depend on each other. `generator.zig` asks here for
//! the loops of a function before it makes the blocks, and `Stops` in `stop.zig` knows whether a check stops the program or is only noted.

const std = @import("std");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const types = @import("../types/numbers.zig");
const Type = @import("../types/table.zig").Type;
const Generator = @import("generator.zig").Generator;
const numbers = @import("numbers.zig");

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const Block = llvm.types.LLVMBasicBlockRef;
const Error = error{OutOfMemory};
/// What making a step can report.
const Unmade = @import("generator.zig").Error;
const Between = @FieldType(@FieldType(steps.Step, "kind"), "between");

/// How many rounds are tried together. All they read should still be in the fastest memory when it is read again.
const most = 512;
/// With fewer rounds than this, asking costs more than the trial can gain.
const fewest = 32;
/// How many rounds the plain loop does after a trial that has failed. The next one often fails as well, and this makes the lost time small.
const pause = 2048;
/// The largest `long` that a sum may get in a trial, as a number of bits. Several sizes together can have one bit more, 512 rounds with sixteen numbers
/// each need another 13, and all of it has to fit into the 63 bits of a `long`.
const bits_of_long = 48;

/// A variable that each round changes by adding to it or taking away from it, such as `sum`.
const Sum = struct {
    id: steps.VariableId,
    /// How many steps of a round do that.
    count: u32 = 0,
    /// Whether everything that is added comes from a type with 32 bits or less, and the sum is a `long`. Then its size is known well enough.
    is_small: bool = false,
    /// All bits that occur in the size of an added number. So it is at least as large as the largest of them.
    sizes: Value = null,
};

pub const Loop = struct {
    /// The blocks of a round, in their order. The last one leads back to the head.
    body: []const steps.BlockId,
    index: steps.VariableId,
    /// The rounds go on as long as the index is smaller than this.
    until: steps.Operand,
    /// The length of the shortest array of which each round uses the element at the index.
    shortest: ?u32,
    sums: []Sum,
    /// The variables that a round changes.
    changed: []const steps.VariableId,
    stores: bool,
    /// Where the way into the loop leads, and the way from one round to the next.
    start: Block = null,
    next: Block = null,
    /// Up to which index the plain loop goes before the next trial, and never more than `until`.
    pause_until: Value = null,
    round: Value = null,
    /// Where the variables lie during a trial.
    places: []Value = &.{},
};

// ---- Finding them ----

/// How many ways lead to each block of a function.
fn countWays(arena: std.mem.Allocator, in: steps.Function) Error![]const u32 {
    const ways = try arena.alloc(u32, in.blocks.len);
    @memset(ways, 0);
    for (in.blocks) |block| switch (block.end) {
        .goto => |to| ways[to] += 1,
        .branch => |branch| for ([_]steps.BlockId{ branch.yes, branch.no }) |to| {
            ways[to] += 1;
        },
        .failed => |failed| for ([_]steps.BlockId{ failed.yes, failed.no }) |to| {
            ways[to] += 1;
        },
        .choose => |choose| {
            ways[choose.otherwise] += 1;
            for (choose.cases) |case| ways[case.to] += 1;
        },
        .@"return", .fail => {},
    };
    return ways;
}

/// The blocks that belong to a loop with only one way through its rounds, so that each round does all that is in them.
pub fn straight(generator: *Generator, in: steps.Function) Error!std.DynamicBitSetUnmanaged {
    const arena = generator.arena;
    const ways = try countWays(arena, in);
    var found: std.DynamicBitSetUnmanaged = try .initEmpty(arena, in.blocks.len);
    for (in.blocks, 0..) |block, head| {
        if (block.end != .branch) continue;
        const body = try chain(arena, in, ways, @intCast(head), block.end.branch.yes) orelse continue;
        for (body) |id| found.set(id);
    }
    return found;
}

/// The loops of a function that can be made in this way, by the blocks that are their heads.
pub fn find(generator: *Generator, in: steps.Function) Error!std.AutoHashMapUnmanaged(steps.BlockId, *Loop) {
    const arena = generator.arena;
    var found: std.AutoHashMapUnmanaged(steps.BlockId, *Loop) = .empty;
    const ways = try countWays(arena, in);
    for (in.blocks, 0..) |block, number| {
        const head: steps.BlockId = @intCast(number);
        if (block.steps.len != 1 or block.steps[0].kind != .between or block.end != .branch) continue;
        const compared = block.steps[0].kind.between;
        const condition = block.end.branch.condition;
        if (compared.sign != .@"<" or compared.left != .copy or condition != .copy or condition.copy != compared.to) continue;
        const body = try chain(arena, in, ways, head, block.end.branch.yes) orelse continue;
        var reader: Reader = .{ .generator = generator, .in = in, .index = compared.left.copy, .until = compared.right, .changed = try .initEmpty(arena, in.variables.len) };
        if (!try reader.fits(body)) continue;
        const loop = try arena.create(Loop);
        loop.* = .{ .body = body, .index = reader.index, .until = reader.until, .shortest = reader.shortest, .sums = reader.sums.items, .changed = try reader.changedOnes(), .stores = reader.stored != null };
        try found.put(arena, head, loop);
    }
    return found;
}

/// The blocks of a round, if there is only one way through it.
fn chain(arena: std.mem.Allocator, in: steps.Function, ways: []const u32, head: steps.BlockId, first: steps.BlockId) Error!?[]const steps.BlockId {
    var all: std.ArrayList(steps.BlockId) = .empty;
    var at = first;
    while (at != head) {
        if (ways[at] != 1 or in.blocks[at].end != .goto) return null;
        try all.append(arena, at);
        at = in.blocks[at].end.goto;
    }
    return if (all.items.len > 0) all.items else null;
}

/// Finds out whether the rounds of a loop can be tried together. It accepts only what it knows, so a new kind of step makes a loop slow and never wrong.
const Reader = struct {
    generator: *Generator,
    in: steps.Function,
    index: steps.VariableId,
    until: steps.Operand,
    shortest: ?u32 = null,
    sums: std.ArrayList(Sum) = .empty,
    /// The type of the elements that a round changes.
    stored: ?Type = null,
    /// Whether a round has something that keeps LLVM from calculating several numbers at once.
    has_check: bool = false,
    changed: std.DynamicBitSetUnmanaged,

    fn fits(reader: *Reader, body: []const steps.BlockId) Error!bool {
        const arena = reader.generator.arena;
        const form = types.whole(reader.in.variables[reader.index].type) orelse return false;
        if (form.bits == 64 and !form.has_sign) return false;
        if (reader.until == .known and reader.until.known.value.whole < fewest) return false;
        var all: std.ArrayList(steps.Step) = .empty;
        for (body) |id| try all.appendSlice(arena, reader.in.blocks[id].steps);
        if (all.items.len == 0 or !reader.countsOn(all.items[all.items.len - 1])) return false;
        const round = all.items[0 .. all.items.len - 1];
        for (round) |one| if (target(one)) |id| reader.changed.set(id);
        if (reader.changed.isSet(reader.index)) return false;
        reader.changed.set(reader.index);
        if (reader.until == .copy and reader.changed.isSet(reader.until.copy) or reader.until == .move) return false;
        for (round) |one| if (one.kind == .set) {
            const kind = reader.kindAt(one.kind.set.to);
            // With two types of elements it would only be harder to say what cannot meet.
            if (reader.stored != null and reader.stored.? != kind) return false;
            reader.stored = kind;
        };
        var known: std.DynamicBitSetUnmanaged = try .initEmpty(arena, reader.in.variables.len);
        known.set(reader.index);
        var is_stored = false;
        for (round) |one| {
            if (!reader.stepFits(one, is_stored)) return false;
            if (one.kind == .set) is_stored = true;
            if (try reader.isSum(one, round)) continue;
            if (!reader.hasAll(one, &known)) return false;
            if (target(one)) |id| known.set(id);
        }
        return reader.has_check or reader.shortest != null and !(reader.until == .known and reader.until.known.value.whole <= reader.shortest.?);
    }

    /// Whether the last step of a round is `i = next i`, or the `i += 1` that means the same behind `i < n`.
    fn countsOn(reader: *const Reader, one: steps.Step) bool {
        return switch (one.kind) {
            .count => |count| count.to == reader.index,
            .between => |between| between.to == reader.index and between.sign == .@"+" and isCopy(between.left, reader.index) and between.right == .known and between.right.known.value == .whole and between.right.known.value.whole == 1,
            else => false,
        };
    }

    /// Whether a step can be tried: it has no effect but on its variable or on the element at the index, and nothing but a check can go wrong.
    fn stepFits(reader: *Reader, one: steps.Step, is_stored: bool) bool {
        const variables = reader.in.variables;
        switch (one.kind) {
            .assign => |assign| return isPlain(variables[assign.to].type),
            .between => |between| {
                const kind = between.left.kind(variables);
                if (!isPlain(kind) or !isPlain(between.right.kind(variables))) return false;
                switch (between.sign) {
                    .@"/", .@"%" => if (!types.isReal(kind)) {
                        // The processor could stop at a division by zero by itself.
                        if (between.right != .known) return false;
                        const by = between.right.known.value.whole;
                        if (by == 0 or by == -1) return false;
                    },
                    .@"<<", .@">>" => if (between.right != .known) return false,
                    .@"+", .@"-", .@"*" => if (types.whole(kind)) |form| {
                        if (form.has_sign) reader.has_check = true;
                        // Two of these at once are more than most processors can do, so a second pass would cost more than it gives.
                        if (between.sign == .@"*" and form.bits == 64 and reader.stored != null) return false;
                    },
                    else => {},
                }
                return true;
            },
            .before => |before| {
                const kind = before.value.kind(variables);
                if (before.sign == .@"-" and types.whole(kind) != null) reader.has_check = true;
                return isPlain(kind);
            },
            .combined, .drop => return true,
            .fit => |fit| return isPlain(fit.value.kind(variables)) and isPlain(variables[fit.to].type),
            // A number with a point that does not fit has no result that one could work with.
            .cast => |cast| {
                const from = cast.value.kind(variables);
                return isPlain(from) and isPlain(variables[cast.to].type) and !(types.isReal(from) and !types.isReal(variables[cast.to].type));
            },
            .read => |read| return isPlain(reader.kindAt(read.from)) and reader.placeFits(read.from, is_stored),
            .name => |name| return !reader.kindAt(name.from).hasQuestion() and !variables[name.to].type.hasQuestion() and reader.placeFits(name.from, is_stored),
            .set => |set| return isPlain(reader.kindAt(set.to)) and !set.ends_old and set.to.index != null and isCopy(set.to.index.?, reader.index) and reader.placeFits(set.to, false),
            else => return false,
        }
    }

    /// Whether a round can read this place before the rounds in front of it have stored anything.
    fn placeFits(reader: *Reader, place: steps.Place, is_stored: bool) bool {
        const kind = reader.kindAt(place);
        const index = place.index orelse return true;
        const length = reader.lengthAt(place);
        if (length == 0 or index == .move) return false;
        const is_at_index = isCopy(index, reader.index);
        // Two names can mean the same array. As long as each round only uses the element with its own number, and reads it first, that does not matter.
        if (kind == reader.stored and (!is_at_index or is_stored)) return false;
        if (is_at_index) {
            reader.shortest = @min(length, reader.shortest orelse length);
        } else if (index == .copy) {
            // One that changes from round to round would have to be looked at in each of them.
            if (reader.changed.isSet(index.copy)) return false;
            reader.has_check = true;
        }
        return true;
    }

    /// Whether a step adds to a sum, or does something like it for which no check is needed: `sum += x`, `bits ^= x`. Such a variable may be used for
    /// nothing else in a round.
    fn isSum(reader: *Reader, one: steps.Step, round: []const steps.Step) Error!bool {
        const between = if (one.kind == .between) one.kind.between else return false;
        const id = between.to;
        if (added(between) == null) return false;
        const form = types.whole(reader.in.variables[id].type) orelse return false;
        const is_checked = form.has_sign and (between.sign == .@"+" or between.sign == .@"-");
        if (!is_checked) switch (between.sign) {
            .@"&", .@"|", .@"^" => {},
            .@"+", .@"-", .@"*" => if (form.has_sign) return false,
            else => return false,
        };
        var count: u32 = 0;
        for (round) |other| {
            if (!mentions(other, id)) continue;
            if (other.kind != .between or other.kind.between.to != id or added(other.kind.between) == null) return false;
            const sign = other.kind.between.sign;
            const is_same = sign == between.sign or isTurn(sign) and isTurn(between.sign);
            if (!is_same) return false;
            count += 1;
        }
        if (!is_checked) return true;
        if (count > 16) return false;
        const is_small = form.bits == 64 and reader.comesFromSmall(added(between).?, round);
        for (reader.sums.items) |*sum| if (sum.id == id) {
            sum.is_small = sum.is_small and is_small;
            return true;
        };
        try reader.sums.append(reader.generator.arena, .{ .id = id, .count = count, .is_small = is_small });
        return true;
    }

    /// Whether a number was made from one with 32 bits or less in this round, and nothing else.
    fn comesFromSmall(reader: *const Reader, value: steps.Operand, round: []const steps.Step) bool {
        const id = if (value == .copy or value == .move) (if (value == .copy) value.copy else value.move) else return false;
        var is_small = false;
        for (round) |one| {
            if (target(one) != id) continue;
            if (one.kind != .fit) return false;
            const from = types.whole(one.kind.fit.value.kind(reader.in.variables)) orelse return false;
            if (from.bits > 32) return false;
            is_small = true;
        }
        return is_small;
    }

    /// Whether everything that a step uses comes from this round, or from the time before the loop. Otherwise the rounds could only be calculated one after
    /// the other, so that the trial would give the right result, and cost time instead of saving it.
    fn hasAll(reader: *const Reader, one: steps.Step, known: *const std.DynamicBitSetUnmanaged) bool {
        var id = reader.changed.iterator(.{});
        while (id.next()) |variable| {
            if (!known.isSet(variable) and uses(one, @intCast(variable))) return false;
        }
        return true;
    }

    fn changedOnes(reader: *const Reader) Error![]const steps.VariableId {
        var all: std.ArrayList(steps.VariableId) = .empty;
        var id = reader.changed.iterator(.{});
        while (id.next()) |variable| try all.append(reader.generator.arena, @intCast(variable));
        return all.items;
    }

    fn kindAt(reader: *const Reader, place: steps.Place) Type {
        return reader.generator.typeAt(reader.in, place);
    }

    /// The length of the array whose element a place is.
    fn lengthAt(reader: *const Reader, place: steps.Place) u32 {
        const array = reader.kindAt(.{ .of = place.of, .path = place.path[0 .. place.path.len - 1] });
        return reader.generator.program.structs[array.bare().declaration().?].?.length.?;
    }
};

/// Numbers and `bool`, which are all that a processor calculates with at once.
fn isPlain(kind: Type) bool {
    return kind == .bool or types.whole(kind) != null or types.isReal(kind);
}

fn isCopy(operand: steps.Operand, id: steps.VariableId) bool {
    return operand == .copy and operand.copy == id;
}

fn isTurn(sign: @FieldType(Between, "sign")) bool {
    return sign == .@"+" or sign == .@"-";
}

/// The `x` of `sum = sum + x`, or null if the step is something else.
fn added(between: Between) ?steps.Operand {
    if (isCopy(between.left, between.to) and !isCopy(between.right, between.to)) return between.right;
    if (isCopy(between.right, between.to) and !isCopy(between.left, between.to) and between.sign != .@"-") return between.left;
    return null;
}

/// The variable that a step changes.
fn target(one: steps.Step) ?steps.VariableId {
    return switch (one.kind) {
        inline .assign, .between, .before, .combined, .fit, .cast, .read, .name, .count => |inner| inner.to,
        else => null,
    };
}

fn mentions(one: steps.Step, id: steps.VariableId) bool {
    return target(one) == id or uses(one, id);
}

/// Whether a step reads a variable.
fn uses(one: steps.Step, id: steps.VariableId) bool {
    if (steps.placeIn(one)) |place| if (place.of == id or place.index != null and isCopy(place.index.?, id)) return true;
    return switch (one.kind) {
        inline .assign, .before, .fit, .cast, .set => |inner| isCopy(inner.value, id),
        .between => |inner| isCopy(inner.left, id) or isCopy(inner.right, id),
        .combined => |inner| isCopy(inner.a, id) or isCopy(inner.b, id) or isCopy(inner.c, id),
        else => false,
    };
}

// ---- Making them ----

/// Makes the places in which the trials of a function remember what was wrong.
pub fn begin(generator: *Generator) void {
    generator.stops.noted = core.LLVMBuildAlloca(generator.builder, generator.typeFor(.bool), "noted");
    for (&generator.signs, 0..) |*signs, i| signs.* = core.LLVMBuildAlloca(generator.builder, signType(generator, i), "signs");
}

/// Makes the blocks and the places that a loop needs beside those of the function. The builder stands at the beginning of the function.
pub fn prepare(generator: *Generator, in: steps.Function, loop: *Loop) Error!void {
    loop.start = generator.newBlock("fast");
    loop.next = generator.newBlock("next");
    loop.pause_until = core.LLVMBuildAlloca(generator.builder, generator.typeFor(in.variables[loop.index].type), "pause");
    loop.round = core.LLVMBuildAlloca(generator.builder, generator.typeFor(.long), "round");
    loop.places = try generator.arena.dupe(Value, generator.places);
    for (loop.changed) |id| loop.places[id] = core.LLVMBuildAlloca(generator.builder, generator.variableType(in.variables[id]), "try");
    for (loop.sums) |*sum| sum.sizes = core.LLVMBuildAlloca(generator.builder, generator.typeFor(in.variables[sum.id].type), "sizes");
}

fn long(generator: *Generator, value: i64) Value {
    return core.LLVMConstInt(generator.typeFor(.long), @bitCast(value), 1);
}

fn smaller(generator: *Generator, a: Value, b: Value) Value {
    return core.LLVMBuildSelect(generator.builder, core.LLVMBuildICmp(generator.builder, .LLVMIntSLT, a, b, ""), a, b, "");
}

/// Everything around the plain loop, which has the blocks `head` and `first`, where a round begins.
pub fn make(generator: *Generator, in: steps.Function, loop: *const Loop, head: Block, first: Block) Unmade!void {
    const builder = generator.builder;
    const kind = in.variables[loop.index].type;
    const again = generator.newBlock("again");
    const tries = generator.newBlock("try");

    core.LLVMPositionBuilderAtEnd(builder, loop.start);
    _ = core.LLVMBuildBr(builder, again);
    // The plain loop comes by here after each round. One comparison says that there is another round and that no trial is due, because a second one
    // would make a loop in which every trial fails much slower.
    core.LLVMPositionBuilderAtEnd(builder, loop.next);
    const own_kind = generator.typeFor(kind);
    const goes_on = core.LLVMBuildICmp(builder, if (types.whole(kind).?.has_sign) .LLVMIntSLT else .LLVMIntULT, generator.whole(in, loop.index), core.LLVMBuildLoad2(builder, own_kind, loop.pause_until, ""), "");
    _ = core.LLVMBuildCondBr(builder, goes_on, first, again);

    // LLVM no longer sees that each round begins with an index in front of the end. It has to know that to leave out the check of a position.
    core.LLVMPositionBuilderBefore(builder, core.LLVMGetFirstInstruction(first));
    const before_end = core.LLVMBuildICmp(builder, if (types.whole(kind).?.has_sign) .LLVMIntSLT else .LLVMIntULT, generator.whole(in, loop.index), try generator.operand(in, loop.until), "");
    numbers.assume(generator, before_end);

    // How many rounds can be tried: there have to be so many, and all arrays that they use have to be long enough.
    core.LLVMPositionBuilderAtEnd(builder, again);
    const index = wide(generator, kind, generator.whole(in, loop.index));
    const until = wide(generator, kind, try generator.operand(in, loop.until));
    // Most loops are short, so the first question is only whether there are enough rounds, and everything else waits behind it.
    const last = core.LLVMBuildTrunc(builder, until, own_kind, "");
    _ = core.LLVMBuildStore(builder, last, loop.pause_until);
    const rest = core.LLVMBuildSub(builder, until, index, "");
    const long_enough = generator.newBlock("long");
    _ = core.LLVMBuildCondBr(builder, core.LLVMBuildICmp(builder, .LLVMIntSLT, rest, long(generator, fewest), ""), head, long_enough);

    // Asked in this way, nothing can become too large, although the index can be close to the end of its type.
    core.LLVMPositionBuilderAtEnd(builder, long_enough);
    const is_far = core.LLVMBuildICmp(builder, .LLVMIntUGT, rest, long(generator, pause), "");
    const until_then = core.LLVMBuildSelect(builder, core.LLVMBuildAnd(builder, core.LLVMBuildICmp(builder, .LLVMIntSLT, index, until, ""), is_far, ""), core.LLVMBuildAdd(builder, index, long(generator, pause), ""), until, "");
    _ = core.LLVMBuildStore(builder, core.LLVMBuildTrunc(builder, until_then, own_kind, ""), loop.pause_until);
    const end = if (loop.shortest) |shortest| smaller(generator, until, long(generator, shortest)) else until;
    const is_inside = core.LLVMBuildAnd(builder, core.LLVMBuildICmp(builder, .LLVMIntSGE, index, long(generator, 0), ""), core.LLVMBuildICmp(builder, .LLVMIntSLT, index, end, ""), "");
    const count = smaller(generator, core.LLVMBuildSub(builder, end, index, ""), long(generator, most));
    const is_enough = core.LLVMBuildICmp(builder, .LLVMIntSGE, count, long(generator, fewest), "");
    _ = core.LLVMBuildCondBr(builder, core.LLVMBuildAnd(builder, is_inside, is_enough, ""), tries, head);

    // The trial has variables of its own.
    core.LLVMPositionBuilderAtEnd(builder, tries);
    for (loop.changed) |id| copy(generator, in, id, loop.places[id], generator.places[id]);
    for (loop.sums) |sum| _ = core.LLVMBuildStore(builder, core.LLVMConstNull(generator.typeFor(in.variables[sum.id].type)), sum.sizes);
    _ = core.LLVMBuildStore(builder, core.LLVMConstInt(generator.typeFor(.bool), 0, 0), generator.stops.noted);
    const own = generator.places;
    generator.places = loop.places;
    generator.stops.way = .note;
    try rounds(generator, in, loop, count, true);
    generator.stops.way = .stop;
    generator.places = own;
    for (loop.sums) |sum| try sumFits(generator, in, sum, count);
    const is_wrong = core.LLVMBuildLoad2(builder, generator.typeFor(.bool), generator.stops.noted, "");
    const fine = generator.newBlock("fits");
    _ = core.LLVMBuildCondBr(builder, is_wrong, head, fine);

    core.LLVMPositionBuilderAtEnd(builder, fine);
    if (loop.stores) {
        // Everything is known to fit, so the same rounds run without a check, and store what they have to.
        generator.stops.way = .skip;
        try rounds(generator, in, loop, count, false);
        generator.stops.way = .stop;
    } else for (loop.changed) |id| copy(generator, in, id, generator.places[id], loop.places[id]);
    _ = core.LLVMBuildBr(builder, again);
}

/// Copies what lies in a variable: a number, or the address behind a name.
fn copy(generator: *Generator, in: steps.Function, id: steps.VariableId, to: Value, from: Value) void {
    const value = core.LLVMBuildLoad2(generator.builder, generator.variableType(in.variables[id]), from, "");
    _ = core.LLVMBuildStore(generator.builder, value, to);
}

fn wide(generator: *Generator, kind: Type, value: Value) Value {
    const form = types.whole(kind).?;
    if (form.bits == 64) return value;
    return if (form.has_sign) core.LLVMBuildSExt(generator.builder, value, generator.typeFor(.long), "") else core.LLVMBuildZExt(generator.builder, value, generator.typeFor(.long), "");
}

/// `count` rounds one after the other. There is no branch in them, so LLVM can turn several into one.
fn rounds(generator: *Generator, in: steps.Function, loop: *const Loop, count: Value, is_trial: bool) Unmade!void {
    const builder = generator.builder;
    if (is_trial) for (generator.signs, 0..) |signs, i| {
        _ = core.LLVMBuildStore(builder, core.LLVMConstNull(signType(generator, i)), signs);
    };
    const inside = generator.newBlock("round");
    const behind = generator.newBlock("behind");
    _ = core.LLVMBuildStore(builder, long(generator, 0), loop.round);
    _ = core.LLVMBuildBr(builder, inside);
    core.LLVMPositionBuilderAtEnd(builder, inside);
    generator.at_index = loop.index;
    defer generator.at_index = null;
    for (loop.body) |id| for (in.blocks[id].steps) |one| {
        if (is_trial and one.kind == .set) continue;
        if (is_trial and one.kind == .between) if (sumOf(loop, one.kind.between)) |sum| {
            try add(generator, in, sum, one.kind.between);
            continue;
        };
        try generator.step(in, one);
    };
    const next = core.LLVMBuildNUWAdd(builder, core.LLVMBuildLoad2(builder, generator.typeFor(.long), loop.round, ""), long(generator, 1), "");
    _ = core.LLVMBuildStore(builder, next, loop.round);
    _ = core.LLVMBuildCondBr(builder, core.LLVMBuildICmp(builder, .LLVMIntULT, next, count, ""), inside, behind);
    core.LLVMPositionBuilderAtEnd(builder, behind);
    if (is_trial) for (generator.signs, 0..) |signs, i| {
        const kind = signType(generator, i);
        generator.stops.note(core.LLVMBuildICmp(builder, .LLVMIntSLT, core.LLVMBuildLoad2(builder, kind, signs, ""), core.LLVMConstNull(kind), ""));
    };
}

/// The type with one, two, four or eight bytes, by its position in `Generator.signs`.
fn signType(generator: *Generator, position: usize) llvm.types.LLVMTypeRef {
    return core.LLVMIntTypeInContext(generator.context, @as(c_uint, 8) << @intCast(position));
}

fn sumOf(loop: *const Loop, between: Between) ?Sum {
    for (loop.sums) |sum| if (sum.id == between.to) return sum;
    return null;
}

/// Adds to a sum in a trial. Asking after each number whether it still fits would bring back what the trial is there to avoid. So it only remembers how
/// large the numbers are.
fn add(generator: *Generator, in: steps.Function, sum: Sum, between: Between) Error!void {
    const builder = generator.builder;
    const kind = in.variables[sum.id].type;
    const form = types.whole(kind).?;
    const value = try generator.operand(in, added(between).?);
    const old = generator.whole(in, sum.id);
    const new = if (between.sign == .@"+") core.LLVMBuildAdd(builder, old, value, "") else core.LLVMBuildSub(builder, old, value, "");
    _ = core.LLVMBuildStore(builder, new, generator.places[sum.id]);
    if (sum.is_small) return;
    const zero = core.LLVMConstNull(generator.typeFor(kind));
    // The smallest number has no positive counterpart, but without a sign its bits are right.
    const size = core.LLVMBuildSelect(builder, core.LLVMBuildICmp(builder, .LLVMIntSLT, value, zero, ""), core.LLVMBuildSub(builder, zero, value, ""), value, "");
    if (form.bits == 64) generator.stops.note(core.LLVMBuildICmp(builder, .LLVMIntUGT, size, long(generator, 1 << bits_of_long), ""));
    const sizes = core.LLVMBuildLoad2(builder, generator.typeFor(kind), sum.sizes, "");
    _ = core.LLVMBuildStore(builder, core.LLVMBuildOr(builder, sizes, size, ""), sum.sizes);
}

/// Notes whether a sum could have left its type somewhere on the way, if all numbers had been as large as the largest one and had the same sign.
fn sumFits(generator: *Generator, in: steps.Function, sum: Sum, count: Value) Error!void {
    const builder = generator.builder;
    const kind = in.variables[sum.id].type;
    const before = wide(generator, kind, generator.whole(in, sum.id));
    const sizes = if (sum.is_small) long(generator, 1 << 32) else core.LLVMBuildLoad2(builder, generator.typeFor(kind), sum.sizes, "");
    const size = core.LLVMBuildZExtOrBitCast(builder, sizes, generator.typeFor(.long), "");
    const all = core.LLVMBuildMul(builder, size, core.LLVMBuildMul(builder, count, long(generator, sum.count), ""), "");
    const form = types.whole(kind).?;
    const highest = core.LLVMBuildSub(builder, long(generator, @intCast(types.largest(form))), all, "");
    const lowest = core.LLVMBuildAdd(builder, long(generator, @intCast(types.smallest(form))), all, "");
    generator.stops.note(core.LLVMBuildICmp(builder, .LLVMIntSGT, before, highest, ""));
    generator.stops.note(core.LLVMBuildICmp(builder, .LLVMIntSLT, before, lowest, ""));
}

/// `+`, `-` and `*` with a sign, in a round that does not stop. Several numbers can be asked at once in this form, but not with the function of
/// LLVM that `numbers.zig` uses otherwise. If in doubt, it notes a fault that is none.
pub fn calculate(generator: *Generator, sign: @FieldType(Between, "sign"), kind: Type, a: Value, b: Value) Value {
    const builder = generator.builder;
    if (generator.stops.way == .skip) return switch (sign) {
        .@"+" => core.LLVMBuildNSWAdd(builder, a, b, ""),
        .@"-" => core.LLVMBuildNSWSub(builder, a, b, ""),
        else => core.LLVMBuildNSWMul(builder, a, b, ""),
    };
    const own = generator.typeFor(kind);
    if (sign == .@"*") {
        const bits = types.whole(kind).?.bits;
        const result = core.LLVMBuildMul(builder, a, b, "");
        if (bits == 64) {
            // The product of two numbers with 32 bits always fits.
            const half = generator.typeFor(.int);
            for ([_]Value{ a, b }) |value| {
                const same = core.LLVMBuildSExt(builder, core.LLVMBuildTrunc(builder, value, half, ""), own, "");
                generator.stops.note(core.LLVMBuildICmp(builder, .LLVMIntNE, same, value, ""));
            }
            return result;
        }
        const double = core.LLVMIntTypeInContext(generator.context, 2 * bits);
        const exact = core.LLVMBuildNSWMul(builder, core.LLVMBuildSExt(builder, a, double, ""), core.LLVMBuildSExt(builder, b, double, ""), "");
        generator.stops.note(core.LLVMBuildICmp(builder, .LLVMIntNE, exact, core.LLVMBuildSExt(builder, result, double, ""), ""));
        return result;
    }
    // A sum is wrong if both numbers have the same sign and the result has the other one.
    const result = if (sign == .@"+") core.LLVMBuildAdd(builder, a, b, "") else core.LLVMBuildSub(builder, a, b, "");
    const one = core.LLVMBuildXor(builder, a, result, "");
    const other = core.LLVMBuildXor(builder, if (sign == .@"+") b else a, if (sign == .@"+") result else b, "");
    // Only the bit with the sign counts here. All of them are collected, and `rounds` looks at them once.
    const signs = generator.signs[std.math.log2_int(u32, types.whole(kind).?.bits / 8)];
    const collected = core.LLVMBuildOr(builder, core.LLVMBuildLoad2(builder, own, signs, ""), core.LLVMBuildAnd(builder, one, other, ""), "");
    _ = core.LLVMBuildStore(builder, collected, signs);
    return result;
}

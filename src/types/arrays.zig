//! Arrays: `int[3]`, `[1, 2, 3]`, `[0; 512]` and `a[i]` (V7, V7m to V7q).
//!
//! A program can use any number of array types without declaring one. Each of them gets an entry in the table of structs, behind those of the
//! declarations, with one field that stands for all of its elements. So an array is an object like every other: it has names, `copy()` copies it, a
//! `const` protects it, and a check cannot tell one element from another (V7q). This file makes the entries, finds the types that are written with a
//! length, and checks everything that only an array has.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const scopes = @import("../names/scopes.zig");
const copies = @import("../names/copies.zig");
const rounds = @import("rounds.zig");
const generics = @import("generics.zig");
const expressions = @import("expressions.zig");
const structs = @import("structs.zig");
const traits = @import("traits.zig");
const numbers = @import("numbers.zig");
const texts = @import("texts.zig");
const calls = @import("calls.zig");
const checked = @import("checked.zig");
const responsible = @import("responsible.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// What makes two arrays the same type.
pub const Shape = struct { element: Type, length: u32 };

/// The largest length. `a.length` is an `int`.
const longest = std.math.maxInt(i32);

/// The type of an array with these elements.
pub fn kind(checker: *Checker, shape: Shape) Error!Type {
    if (shape.element == .broken) return .broken;
    const arena = checker.arena;
    const found = try checker.arrays.getOrPut(arena, shape);
    if (found.found_existing) return found.value_ptr.*;
    const number: u32 = @intCast(checker.declared.all.len);
    const id: Type = .declared(number);
    found.value_ptr.* = id;
    const fields = try arena.alloc(structs.Field, 1);
    fields[0] = .{ .name = .{ .at = .{ .start = 0, .end = 0 }, .text = "[]" }, .type = shape.element, .default = null };
    try copies.withoutName(arena, checker.declared);
    try rounds.makeRoom(checker);
    checker.structs[number] = .{ .fields = fields, .array = shape };
    settle(checker, &checker.structs[number].?);
    const word = checker.typeText(shape.element);
    // `?int[3]` is an array that can be missing.
    const name = try checker.print("{s}{s}{s}[{d}]", .{ if (shape.element.hasQuestion()) "(" else "", word, if (shape.element.hasQuestion()) ")" else "", shape.length });
    for ([_][]const u8{ "", "*", "?", "?*" }, checker.type_names.items[4 * number ..][0..4]) |sign, *to| to.* = try checker.print("{s}{s}", .{ sign, name });
    return id;
}

/// Finds out whether something has to happen when an array of this type ends. For an array that a field or a parameter has, the structs and enums are
/// not complete when it gets its entry, so `structs.zig` asks again later, and `texts.find` looks for its texts.
pub fn settle(checker: *const Checker, one: *structs.Struct) void {
    const inner = one.array.?.element;
    one.has_text = isComplete(checker, inner) and texts.isIn(checker, inner);
    one.needs_end = inner.hasStar() or if (inner.bare().declaration()) |id| (checker.structs[id] orelse return).needs_end else false;
}

fn isComplete(checker: *const Checker, inner: Type) bool {
    if (inner.bare().enumeration()) |id| return id < checker.enums.len and checker.enums[id] != null;
    return if (inner.bare().declaration()) |id| checker.structs[id] != null else true;
}

/// The array behind a type, or null for every other type.
pub fn behind(checker: *const Checker, id: Type) ?Shape {
    return (checker.structs[id.bare().declaration() orelse return null] orelse return null).array;
}

// ---- Written types ----

/// The type that is written somewhere. `names/scopes.zig` has found all of them except those with an array in it.
pub fn written(checker: *Checker, one: *const tree.Type) Error!Type {
    if (checker.meanings.types.get(one)) |known| return known;
    switch (one.kind) {
        .group => |inner| return written(checker, inner),
        .named, .pointer => |named| return generics.written(checker, one, named),
        .failing => |failing| return written(checker, failing.value),
        .optional => |inner| {
            const id = try written(checker, inner);
            if (id == .broken) return .broken;
            if (!id.hasQuestion()) return id.withQuestion();
            try checker.faults.add(.expected_other, one.at, "there is no `??T`", .{}, "a value is there or it is not, so one `?` is enough");
            return .broken;
        },
        .array => |array| {
            const element_type = try traits.withRoom(checker, array.element, try checker.valueType(array.element), "an element");
            const name = array.length;
            const count = if (std.ascii.isDigit(name.text[0])) try writtenLength(checker, name.at, name.text) else try namedLength(checker, name, checker.meanings.lengths.get(one) orelse return .broken);
            return kind(checker, .{ .element = element_type, .length = count orelse return .broken });
        },
        // The others have a type or a message.
        else => return .broken,
    }
}

/// The same for the stages in front of the check, which only want to know what kind of type it is. They make no messages, and a length that is not
/// known yet counts as 0.
pub fn guessed(checker: *Checker, one: *const tree.Type) Error!Type {
    if (checker.meanings.types.get(one)) |known| return known;
    const before = checker.faults.items.items.len;
    checker.only_guesses = true;
    defer checker.only_guesses = false;
    const found = try written(checker, one);
    checker.faults.items.items.len = before;
    return found;
}

fn writtenLength(checker: *Checker, at: files.Range, text: []const u8) Error!?u32 {
    if (expressions.kindWritten(text) != .whole) {
        try checker.faults.add(.position_outside, at, "a length is a whole number", .{}, "");
        return null;
    }
    return fitting(checker, at, expressions.numberValue(text) orelse std.math.maxInt(u64));
}

/// The length behind the name of a constant (V7n).
fn namedLength(checker: *Checker, name: tree.Name, meaning: scopes.Meaning) Error!?u32 {
    const value = switch (meaning) {
        .variable => |id| value: {
            if (checker.only_guesses) return 0;
            if (!checker.names[id].is_constant or checker.names[id].in_loop != .no) return notKnown(checker, name, "write a number, or the name of a `const`");
            // A value with a message has no type.
            if (checker.variables[id] == .broken) return null;
            break :value checker.fixed[id];
        },
        .declaration => |id| value: {
            if (checker.declared.all[id].kind != .constant) return notKnown(checker, name, "write a number, or the name of a `const`");
            if (checker.only_guesses and checker.constants[id].state != .done) return 0;
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            if (!try isPlain(checker, checker.declared.all[id].kind.constant.value, &seen)) return notKnown(checker, name, "write a number, or a `const` that is calculated only from numbers");
            const constant = try checker.constant(id);
            if (constant.type == .broken) return null;
            break :value constant.value;
        },
    } orelse return notKnown(checker, name, "write a number, or a `const` whose value is known while compiling");
    if (value == .whole) return fitting(checker, name.at, value.whole);
    try checker.faults.add(.position_outside, name.at, "a length is a whole number, and `{s}` is not", .{name.text}, "");
    return null;
}

fn notKnown(checker: *Checker, name: tree.Name, help: []const u8) Error!?u32 {
    try checker.faults.add(.position_outside, name.at, "a length has to be known while compiling, and `{s}` is not", .{name.text}, help);
    return null;
}

fn fitting(checker: *Checker, at: files.Range, value: i128) Error!?u32 {
    if (value >= 0 and value <= longest) return @intCast(value);
    const text = if (value < 0) "a length cannot be negative" else try checker.print("the largest length is {d}", .{longest});
    try checker.faults.add(.position_outside, at, "{s}", .{text}, "");
    return null;
}

/// Whether a constant outside of functions can be worked out before anything is known about functions and structs: their parameters and fields can have
/// arrays with this length.
fn isPlain(checker: *const Checker, value: *const tree.Expression, seen: *std.AutoHashMapUnmanaged(u32, void)) Error!bool {
    return switch (value.kind) {
        .number, .character, .truth, .text => true,
        .group => |inner| isPlain(checker, inner, seen),
        .name => {
            const meaning = checker.meanings.names.get(value) orelse return true;
            if (meaning != .declaration or checker.declared.all[meaning.declaration].kind != .constant) return false;
            // One that depends on itself has a message as soon as it is worked out.
            if ((try seen.getOrPut(checker.arena, meaning.declaration)).found_existing) return true;
            return isPlain(checker, checker.declared.all[meaning.declaration].kind.constant.value, seen);
        },
        .before => |before| before.sign != .@"try" and try isPlain(checker, before.value, seen),
        .between => |between| try isPlain(checker, between.left, seen) and try isPlain(checker, between.right, seen),
        .choice => |choice| try isPlain(checker, choice.condition, seen) and try isPlain(checker, choice.then, seen) and try isPlain(checker, choice.otherwise, seen),
        .cast => |cast| try isPlain(checker, cast.value, seen),
        .member => |member| try isPlain(checker, member.of, seen),
        else => false,
    };
}

// ---- Making an array ----

/// The array that is written here, or null for every other value.
pub fn literal(value: *const tree.Expression) ?*const tree.Expression {
    const one = expressions.withoutGroups(value);
    return if (one.kind == .array or one.kind == .filled) one else null;
}

/// The values that are written in it: `x` stands there once in `[x; 3]`.
pub fn valuesIn(one: *const tree.Expression) []const *tree.Expression {
    return if (one.kind == .array) one.kind.array else (&one.kind.filled.value)[0..1];
}

/// How many elements it has. Null if there is a message about that.
fn lengthIn(checker: *Checker, one: *const tree.Expression) Error!?u32 {
    if (one.kind == .array) return @intCast(one.kind.array.len);
    const count = expressions.withoutGroups(one.kind.filled.count);
    switch (count.kind) {
        .number => |digits| return writtenLength(checker, count.at, digits),
        .name => |name| return namedLength(checker, .{ .at = count.at, .text = name }, checker.meanings.names.get(count) orelse return null),
        else => {
            const is_negative = count.kind == .before and count.kind.before.sign == .@"-" and count.kind.before.value.kind == .number;
            if (is_negative) return fitting(checker, count.at, -1);
            try checker.faults.add(.position_outside, count.at, "a length is a number or the name of a `const`", .{}, "put this into a `const` first");
            return null;
        },
    }
}

/// Checks an array that is written where the type `wanted` is needed (V7m, E0314). `place` and `values` say in a message what needs it.
pub fn expect(checker: *Checker, value: *const tree.Expression, wanted: Type, comptime place: []const u8, values: anytype) Error!void {
    const one = literal(value).?;
    const shape = behind(checker, wanted).?;
    if (try lengthIn(checker, one)) |count| if (count != shape.length) {
        try checker.faults.add(.other_array, one.at, place ++ " has {d} value{s}, and this array has {d}", values ++ .{ shape.length, if (shape.length == 1) "" else "s", count }, "");
    };
    var needed = shape.element;
    for (valuesIn(one)) |inner| {
        const before = checker.faults.items.items.len;
        try expressions.expect(checker, inner, needed, "an element", .{});
        if (needed != .broken and needed.isObjectOrMissing()) try calls.keep(checker, inner, "an array");
        for (checker.faults.items.items[before..]) |*fault| if (fault.number == .other_type and fault.at.start == inner.at.start and fault.at.end == inner.at.end) {
            fault.number = .other_array;
            // One message about the types is enough for a long list.
            needed = .broken;
        };
    }
    try expressions.everywhere(checker, value, wanted.bare(), null);
}

/// Finds the type of an array that nobody has written: the smallest one that holds all of its elements (V7m). The elements are looked at twice, once to
/// find it and once to compare them with it, and only the second time counts.
pub fn infer(checker: *Checker, one: *const tree.Expression) Error!Type {
    const values = valuesIn(one);
    if (values.len == 0) {
        try checker.faults.add(.empty_array, one.at, "the type of `[]` is not known here", .{}, "write it after the name, such as `let a: int[0] = [];`");
        return .broken;
    }
    const state = checker.state;
    const before = checker.faults.items.items.len;
    var found: ?Type = null;
    var is_broken = false;
    var can_miss = false;
    var open: expressions.Open = .no;
    for (values) |value| {
        if (expressions.withoutGroups(value).kind == .missing) {
            can_miss = true;
            continue;
        }
        const own_open = expressions.open(value);
        if (own_open != .no) {
            open = open.with(own_open);
            continue;
        }
        var own = try expressions.expression(checker, value, null);
        // M10: one that has a name is not handed on.
        if (own.hasStar() and !calls.makesObject(checker, value)) own = own.withoutStar();
        if (!try joins(checker, value, &found, own)) is_broken = true;
    }
    if (!is_broken and open != .no) {
        // A written number takes the type of the others if it fits (C3a).
        const others = found;
        for (values) |value| if (expressions.open(value) != .no) {
            const wanted: Type = if (others) |other| other.withoutQuestion() else open.plain();
            if (!try joins(checker, value, &found, try expressions.beside(checker, value, wanted))) is_broken = true;
        };
    }
    if (is_broken) return .broken;
    checker.faults.items.items.len = before;
    checker.state = state;
    const element_type = found orelse {
        try checker.faults.add(.empty_array, one.at, "the type of these elements is not known here", .{}, "write it after the name, such as `let a: (?int)[2] = [undefined, undefined];`");
        return .broken;
    };
    const count = try lengthIn(checker, one) orelse return .broken;
    const id = try kind(checker, .{ .element = if (can_miss) element_type.withQuestion() else element_type, .length = count });
    try expect(checker, one, id, "this", .{});
    return id;
}

/// Lets the type of one more element join the type so far. Gives false if there is a message.
fn joins(checker: *Checker, value: *const tree.Expression, so_far: *?Type, own: Type) Error!bool {
    if (own == .broken) return false;
    if (own == .void) {
        try checker.faults.add(.other_type, value.at, "this gives no value for the array", .{}, "a function gives a value if its result is written: `fn f(): int`");
        return false;
    }
    const other = so_far.* orelse {
        so_far.* = own;
        return true;
    };
    so_far.* = common(other, own) orelse {
        try checker.faults.add(.other_array, value.at, "one element is {s} and another one {s}", .{ try checker.described(other), try checker.described(own) }, "convert one of them, or write the type that is wanted");
        return false;
    };
    return true;
}

/// The smallest type that holds the values of both.
fn common(a: Type, b: Type) ?Type {
    if (a.hasQuestion() or b.hasQuestion()) return (common(a.withoutQuestion(), b.withoutQuestion()) orelse return null).withQuestion();
    if (a.bare().isObject()) return if (a.bare() != b.bare()) null else if (a.hasStar() and b.hasStar()) a else a.withoutStar();
    if (a == b) return a;
    if (a.isText() and b.isText()) return .string;
    return if (numbers.isNumber(a) and numbers.isNumber(b)) numbers.common(a, b) else null;
}

// ---- What an array can be asked ----

/// `a[i]`, for an array and for a text (V7, V7j).
pub fn element(checker: *Checker, one: *const tree.Expression) Error!Type {
    const of = one.kind.element.of;
    const position = one.kind.element.position;
    const found = try expressions.expression(checker, of, null);
    const place = try expressions.expression(checker, position, null);
    if (place.hasQuestion()) {
        try checked.needsValue(checker, position, "a position needs a value", .{});
    } else if (place != .broken and numbers.whole(place) == null) {
        try checker.faults.add(.other_type, position.at, "a position is a whole number, and this is {s}", .{try checker.described(place)}, "");
    }
    if (found == .broken) return .broken;
    if (found.hasQuestion()) {
        try checked.needsValue(checker, of, "`[ ]` needs a value in front of it", .{});
        return .broken;
    }
    if (found.isText()) return .byte;
    const shape = behind(checker, found) orelse {
        try checker.faults.add(.wrong_operator, one.at, "`[ ]` does not work with {s}", .{try checker.described(found)}, "");
        return .broken;
    };
    // V7p: nobody has to wait for the program to stop.
    if (checker.known.get(position)) |value| if (value == .whole and (value.whole < 0 or value.whole >= shape.length)) {
        const help = if (shape.length == 0) "" else if (shape.length == 1) "its only position is 0" else try checker.print("its positions go from 0 to {d}", .{shape.length - 1});
        try checker.faults.add(.position_outside, position.at, "position {d} is outside of an array with {d} value{s}", .{ value.whole, shape.length, if (shape.length == 1) "" else "s" }, help);
        return .broken;
    };
    return shape.element;
}

/// `a.length`, which is known. Only a call in front of it still has to run.
pub fn length(checker: *Checker, one: *const tree.Expression, of: *const tree.Expression, name: tree.Name, shape: Shape, own: Type) Error!Type {
    if (!std.mem.eql(u8, name.text, "length")) return calls.noMember(checker, name, own, "field");
    if (!calls.isChain(one) and isNamed(of)) try checker.known.put(checker.arena, one, .{ .whole = shape.length });
    return .int;
}

/// The type of a value that is looked at once more later, and gets its messages then.
pub fn typeQuietly(checker: *Checker, value: *const tree.Expression) Error!Type {
    const before = checker.faults.items.items.len;
    const found = try expressions.expression(checker, value, null);
    checker.faults.items.items.len = before;
    return found;
}

/// Whether a value is a variable or a field of one, so that nothing happens when it is looked at.
fn isNamed(value: *const tree.Expression) bool {
    const one = expressions.withoutGroups(value);
    return one.kind == .name or one.kind == .member and isNamed(one.kind.member.of);
}

/// The type of `x` in `for (x in xs)` (C9, C10): a value, or a name for the object in the array.
pub fn goesThrough(checker: *Checker, from: *const tree.Expression) Error!Type {
    const found = try expressions.expression(checker, from, null);
    if (found == .broken) return .broken;
    if (found.hasQuestion()) {
        try checked.needsValue(checker, from, "a loop needs something to go through", .{});
        return .broken;
    }
    if (behind(checker, found)) |shape| {
        try responsible.nobodyHas(checker, from, found);
        return shape.element.withoutStar();
    }
    const help = if (numbers.whole(found) != null) try checker.print("write `for (i in 0..{s})` to count", .{checker.source.slice(from.at)}) else if (found.isText()) "write `for (i in 0..s.length)`, and `s[i]` for each byte" else "";
    try checker.faults.add(.wrong_operator, from.at, "a loop cannot go through {s}", .{try checker.described(found)}, help);
    return .broken;
}

test "the smallest type for the elements" {
    const user: Type = .declared(0);
    try std.testing.expectEqual(Type.long, common(.uint, .int));
    try std.testing.expectEqual(null, common(.ulong, .int));
    try std.testing.expectEqual(null, common(.bool, .int));
    try std.testing.expectEqual(Type.string, common(.str, .string));
    try std.testing.expectEqual(Type.double.withQuestion(), common(Type.int.withQuestion(), .double));
    try std.testing.expectEqual(user.withStar(), common(user.withStar(), user.withStar()));
    try std.testing.expectEqual(user.withQuestion(), common(user.withStar(), user.withQuestion()));
    try std.testing.expectEqual(null, common(user, .declared(1)));
}

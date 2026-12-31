//! Texts: the values of the types `string` and `str`, and what a program can ask of them (V7a, V7e, V7i, V7j).
//!
//! A text behaves like a number: `expressions.zig` gives it a type, and nobody has to think about its memory (M7). The difference comes later, in
//! `middle/texts.zig`. This file has what is special about the values themselves: what stands between the `"` of the source, `+` and the
//! comparisons, `length` and `string.fromC`. A `str` is a text that is written in the program, and it fits wherever a `string` is wanted
//! (F1a), but not the other way round (E0319).

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const constants = @import("constants.zig");
const expressions = @import("expressions.zig");
const numbers = @import("numbers.zig");
const digits = @import("../backend/digits.zig");
const decimal = @import("../backend/decimal.zig");
const checked = @import("checked.zig");
const arrays = @import("arrays.zig");
const Type = @import("table.zig").Type;
const traits = @import("traits.zig");
const all_exceptions = @import("all_exceptions.zig");
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

// ---- What is written ----

/// The bytes that a text of the source stands for (V7e). `source` has its signs at both ends.
pub fn bytes(arena: std.mem.Allocator, source: []const u8) Error![]const u8 {
    return withoutEscapes(arena, source[1 .. source.len - 1]);
}

/// The bytes with every `\n` and its like replaced by the character for which it stands.
pub fn withoutEscapes(arena: std.mem.Allocator, source: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, source, '\\') == null) return source;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < source.len) : (at += 1) {
        if (source[at] != '\\' or at + 1 == source.len) {
            try out.append(arena, source[at]);
            continue;
        }
        at += 1;
        try out.append(arena, switch (source[at]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            else => |other| other,
        });
    }
    return out.items;
}

/// Writes a text as it could stand in a program, for a message and for the printed steps.
pub fn write(content: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll("\"");
    for (content) |byte| switch (byte) {
        '\n' => try out.writeAll("\\n"),
        '\t' => try out.writeAll("\\t"),
        '\r' => try out.writeAll("\\r"),
        '"', '\\' => try out.print("\\{c}", .{byte}),
        else => try out.writeByte(byte),
    };
    try out.writeAll("\"");
}

/// The number of the character between two `'` (V7d), with its digits, so that it is from here on the same as a number that is written with them.
pub fn character(arena: std.mem.Allocator, source: []const u8) Error![]const u8 {
    const inner = try bytes(arena, source);
    const number = std.unicode.utf8Decode(inner) catch inner[0];
    return std.fmt.allocPrint(arena, "{d}", .{number});
}

// ---- Which types have one ----

/// Whether values of a type have a text in them that can need memory: a `string`, and an enum of which some case carries one. For a struct, this asks
/// for its fields, and an address does not count. `types` is the checker or what comes of it.
pub fn isIn(types: anytype, kind: Type) bool {
    if (kind.hasStar()) return false;
    const inner = kind.withoutQuestion();
    if (inner.enumeration()) |id| return types.enums[id].?.has_text;
    if (inner.declaration()) |id| return types.structs[id].?.has_text;
    return inner == .string;
}

/// Finds out for each enum and each struct whether it has a text in it. One that contains itself has a message and never comes to an end otherwise, so
/// this only goes on as long as something is new.
pub fn find(checker: *Checker) void {
    var is_new = true;
    while (is_new) {
        is_new = false;
        for (checker.enums) |*found| if (found.*) |*one| if (!one.has_text) {
            for (one.cases) |case| for (case.carries) |carried| if (isIn(checker, carried.type)) {
                one.has_text = true;
                is_new = true;
            };
        };
        for (checker.structs) |*found| if (found.*) |*one| if (!one.has_text) {
            for (one.fields) |field| if (isIn(checker, field.type)) {
                one.has_text = true;
                is_new = true;
            };
        };
    }
}

// ---- Operators ----

/// Checks an operator of which at least one side is a text, and gives the type of its result. Both sides become a `string`.
pub fn calculate(checker: *Checker, at: files.Range, sign: tree.Sign, left: *const tree.Expression, a: Type, right: *const tree.Expression, b: Type) Error!Type {
    const compares = constants.compares(sign);
    const result: Type = if (compares) .bool else .string;
    if (a.isText() and b.isText() and (compares or sign == .@"+")) {
        try expressions.convert(checker, left, a, .string);
        try expressions.convert(checker, right, b, .string);
        return result;
    }
    if (a.isText() != b.isText() and sign == .@"+") {
        const other, const found = if (a.isText()) .{ right, b } else .{ left, a };
        // V7i: nothing becomes a text by itself.
        const help = if (hasText(found)) try checker.print("write {s}", .{try joined(checker, left, right)}) else "";
        try checker.faults.add(.other_type, other.at, "`+` joins two texts, and this is {s}", .{try checker.described(found)}, help);
        return result;
    }
    if (a == b) {
        try checker.faults.add(.wrong_operator, at, "`{t}` does not work with {s}", .{ sign, try checker.described(a) }, "`+` joins two texts, and `==` and `<` compare them");
    } else {
        try checker.faults.add(.wrong_operator, at, "`{t}` does not work with {s} and {s}", .{ sign, try checker.described(a), try checker.described(b) }, "");
    }
    return if (compares) .bool else .broken;
}

/// Whether `${ }` takes a value of this type (V7g).
fn hasText(kind: Type) bool {
    return kind.enumeration() != null or kind == .bool or kind.isText() or numbers.isNumber(kind);
}

/// Both sides of a `+` in one template: `` `a${1}` `` for `"a" + 1`.
fn joined(checker: *Checker, left: *const tree.Expression, right: *const tree.Expression) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(checker.arena, '`');
    for ([_]*const tree.Expression{ left, right }) |side| {
        const inner = expressions.withoutGroups(side);
        const source = checker.source.slice(inner.at);
        if (inner.kind == .text and std.mem.indexOfAny(u8, source, "`$") == null) {
            try out.appendSlice(checker.arena, source[1 .. source.len - 1]);
        } else try out.print(checker.arena, "${{{s}}}", .{source});
    }
    try out.append(checker.arena, '`');
    return out.items;
}

/// What an operator gives for two texts that are known.
pub fn known(arena: std.mem.Allocator, sign: tree.Sign, a: []const u8, b: []const u8) Error!constants.Value {
    if (sign == .@"+") return .{ .text = try std.mem.concat(arena, u8, &.{ a, b }) };
    const order = std.mem.order(u8, a, b);
    return .{ .truth = switch (sign) {
        .@"==" => order == .eq,
        .@"!=" => order != .eq,
        .@"<" => order == .lt,
        .@">" => order == .gt,
        .@"<=" => order != .gt,
        .@">=" => order != .lt,
        else => unreachable,
    } };
}

// ---- Values as texts ----

/// Checks `` `..${a}..` `` (V7c). If all of its values are known, the text is known too.
pub fn template(checker: *Checker, one: *const tree.Expression, wanted: ?Type) Error!Type {
    var content: ?std.ArrayList(u8) = .empty;
    for (one.kind.template.parts) |part| switch (part) {
        .text => |source| if (content) |*all| try all.appendSlice(checker.arena, try withoutEscapes(checker.arena, source)),
        .value => |value| {
            try needsText(checker, value);
            const found = expressions.converted(checker, value) orelse {
                content = null;
                continue;
            };
            if (content) |*all| try all.appendSlice(checker.arena, try shown(checker.arena, checker, checker.expressions.get(value).?, found));
        },
    };
    const all = content orelse return .string;
    try checker.known.put(checker.arena, one, .{ .text = all.items });
    return if (wanted == .str) .str else .string;
}

/// Checks a value in `${ }` or `console.log` (V7g).
pub fn needsText(checker: *Checker, value: *const tree.Expression) Error!void {
    const found = try expressions.expression(checker, value, null);
    if (found == .broken) return;
    if (found.hasQuestion()) return checked.needsValue(checker, value, "a value is needed here", .{});
    const is_parameter = checker.declared.isParameter(found);
    if (hasText(found) and !all_exceptions.isAny(checker.declared, found) and !is_parameter) return;
    const source = checker.source.slice(value.at);
    if (is_parameter) return checker.faults.add(.no_text, value.at, "not every `{s}` has a text", .{checker.typeText(found.bare())}, "let whoever knows the type make the text");
    if (found == .void) return checker.faults.add(.no_text, value.at, "`{s}` gives no value", .{source}, "");
    const help: []const u8 = if (traits.isTrait(checker, found))
        "call one of its functions that gives a text"
    else if (arrays.behind(checker, found) != null)
        "go through it with `for (x in xs)`, and put its elements into texts"
    else if (all_exceptions.isAny(checker.declared, found))
        "call its `message()`"
    else if (found.bare().declaration()) |id|
        if (checker.structs[id].?.fields.len > 0 and (value.kind == .name or value.kind == .member))
            try checker.print("put its fields into a text, such as `${{{s}.{s}}}`", .{ source, checker.structs[id].?.fields[0].name.text })
        else
            "put its fields into a text"
    else
        "";
    try checker.faults.add(.no_text, value.at, "{s} has no text", .{try checker.described(found)}, help);
}

/// How a known value looks as a text. `types` is the checker or what comes of it.
pub fn shown(arena: std.mem.Allocator, types: anytype, kind: Type, value: constants.Value) Error![]const u8 {
    var out: [digits.room]u8 = undefined;
    const count = switch (value) {
        .text => |content| return content,
        .truth => |yes| return if (yes) "true" else "false",
        .case => |number| return types.enums[kind.enumeration().?].?.cases[number].text,
        .decimal => |number| decimal.show(&out, number),
        .whole => |number| digits.whole(&out, @intCast(@abs(number)), number < 0),
        .real => |number| if (kind == .float) digits.real(f32, &out, @floatCast(number)) else digits.real(f64, &out, number),
        else => unreachable,
    };
    return arena.dupe(u8, out[0..count]);
}

// ---- What a text can be asked ----

/// `s.length` (V7j). Null if the name is something else, about which the caller has a message.
pub fn length(checker: *Checker, one: *const tree.Expression, of: *const tree.Expression, name: tree.Name) Error!?Type {
    if (!std.mem.eql(u8, name.text, "length")) return null;
    if (checker.known.get(of)) |value| if (value == .text) try checker.known.put(checker.arena, one, .{ .whole = value.text.len });
    return .int;
}

/// Whether it is `string.fromC` (FF5), which is a step of its own.
pub fn isFromC(target: *const tree.Expression) bool {
    return isPart(target, "string", "fromC");
}

/// The same for `console.log` (V7k).
pub fn isLog(target: *const tree.Expression) bool {
    return isPart(target, "console", "log");
}

fn isPart(target: *const tree.Expression, name: []const u8, part: []const u8) bool {
    if (target.kind != .member or target.kind.member.optional) return false;
    const of = expressions.withoutGroups(target.kind.member.of);
    return of.kind == .name and std.mem.eql(u8, of.kind.name, name) and std.mem.eql(u8, target.kind.member.name.text, part);
}

test "V7e: the characters behind a `\\`" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a\tb\n\"c\"\\", try bytes(arena.allocator(), "\"a\\tb\\n\\\"c\\\"\\\\\""));
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try write("a\tb\n\"c\"\\", &out.writer);
    try std.testing.expectEqualStrings("\"a\\tb\\n\\\"c\\\"\\\\\"", out.written());
}

test "V7d: the number of a character" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("47", try character(arena.allocator(), "'/'"));
    try std.testing.expectEqualStrings("10", try character(arena.allocator(), "'\\n'"));
    try std.testing.expectEqualStrings("39", try character(arena.allocator(), "'\\''"));
    try std.testing.expectEqualStrings("8364", try character(arena.allocator(), "'€'"));
}

test "V7i: texts that are known are joined and compared by their bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("ab", (try known(arena.allocator(), .@"+", "a", "b")).text);
    try std.testing.expect((try known(arena.allocator(), .@"<", "Z", "a")).truth);
    try std.testing.expect((try known(arena.allocator(), .@"<", "a", "ab")).truth);
    try std.testing.expect(!(try known(arena.allocator(), .@">=", "a", "ab")).truth);
}

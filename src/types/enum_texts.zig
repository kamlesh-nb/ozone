//! The text and the number of each case of an enum: `file_not_found` is shown as `File Not Found`, and `High = 10` has a number (G9 to G12a).
//!
//! `enums.zig` calls `settle` once for each enum, as soon as its cases are known. What is found here is known while compiling, so the running program only
//! picks a text out of a table. `middle/given.zig` makes the functions `toString`, `from` and `value` of it.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const constants = @import("constants.zig");
const expressions = @import("expressions.zig");
const numbers = @import("numbers.zig");
const enums = @import("enums.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// Gives each case its text and its number. It reports values that do not fit together (E0214), and those that two cases have (E0206).
pub fn settle(checker: *Checker, one: *enums.Enum, written: []const tree.Case) Error!void {
    const arena = checker.arena;
    var texts: std.StringHashMapUnmanaged(usize) = .empty;
    var values: std.AutoHashMapUnmanaged(i128, usize) = .empty;
    // The first case with a number, and the first one without.
    var with: ?usize = null;
    var without: ?usize = null;
    for (one.cases, written, 0..) |*case, source, position| {
        const value = if (source.value) |value| try valueBeside(checker, value) else null;
        const number: ?i128 = if (value != null and value.? == .whole) value.?.whole else null;
        case.text = if (value != null and value.? == .text) value.?.text else try fromName(arena, case.name.text);
        case.number = number;
        if (number == null) without = without orelse position else with = with orelse position;

        const same_text = try texts.getOrPut(arena, case.text);
        if (!same_text.found_existing) same_text.value_ptr.* = position else {
            const other = one.cases[same_text.value_ptr.*].name.text;
            // The same name twice has a message already.
            if (!std.mem.eql(u8, other, case.name.text)) try checker.faults.add(.declared_twice, case.name.at, "`{s}` and `{s}` both have the text `{s}`", .{ other, case.name.text, case.text }, "rename one, or write another text beside it");
        }
        const same_number = try values.getOrPut(arena, number orelse continue);
        if (!same_number.found_existing) same_number.value_ptr.* = position else {
            try checker.faults.add(.declared_twice, source.value.?.at, "`{s}` and `{s}` both have the number {d}", .{ one.cases[same_number.value_ptr.*].name.text, case.name.text, number.? }, "give one of them another number");
        }
    }
    const first = with orelse return;
    if (without) |position| {
        const case = one.cases[position];
        // A value of another kind has a message already.
        if (written[position].value) |value| if (value.kind != .text) return;
        return checker.faults.add(.values_differ, case.name.at, "`{s}` has no number", .{case.name.text}, try checker.print("`{s}` has one, and then every case needs its own", .{one.cases[first].name.text}));
    }
    one.number = .int;
    for (one.cases) |case| if (case.number.? < numbers.smallest(numbers.whole(.int).?) or case.number.? > numbers.largest(numbers.whole(.int).?)) {
        one.number = .long;
    };
}

/// The value that stands beside a case. Null if there is a message about it.
fn valueBeside(checker: *Checker, value: *const tree.Expression) Error!?constants.Value {
    const before = checker.faults.items.items.len;
    const wanted: ?Type = switch (value.kind) {
        .number, .character, .before => .long,
        else => null,
    };
    _ = try expressions.expression(checker, value, wanted);
    if (checker.faults.items.items.len > before) return null;
    const found = expressions.converted(checker, value);
    if (found) |known| if (known == .whole or known == .text) return known;
    try checker.faults.add(.values_differ, value.at, "a case can only have a whole number or a text beside it", .{}, "");
    return null;
}

/// The text that is made from a name (G9): `file_not_found`, `FileNotFound` and `FILE_NOT_FOUND` all become `File Not Found`.
fn fromName(arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var has_small = false;
    for (name) |c| has_small = has_small or std.ascii.isLower(c);
    const is_loud = !has_small and std.mem.indexOfScalar(u8, name, '_') != null;
    var before: u8 = '_';
    for (name, 0..) |c, position| {
        defer before = c;
        if (c == '_') continue;
        const next = if (position + 1 < name.len) name[position + 1] else '_';
        // In `HTTPError`, the `E` begins a word because of the small letter behind it.
        const is_first = before == '_' or !is_loud and std.ascii.isUpper(c) and (!std.ascii.isUpper(before) or std.ascii.isLower(next));
        if (is_first and out.items.len > 0) try out.append(arena, ' ');
        try out.append(arena, if (is_first) std.ascii.toUpper(c) else if (is_loud) std.ascii.toLower(c) else c);
    }
    // A name can consist of nothing but `_`.
    return if (out.items.len > 0) out.items else name;
}

test "G9: the text of a name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "file_not_found", "File Not Found" }, .{ "FileNotFound", "File Not Found" },          .{ "fileNotFound", "File Not Found" },
        .{ "FILE_NOT_FOUND", "File Not Found" }, .{ "File_NotFound", "File Not Found" },         .{ "active", "Active" },
        .{ "HTTPError", "HTTP Error" },          .{ "OK", "OK" },                                .{ "error_404", "Error 404" },
        .{ "Http2Error", "Http2 Error" },        .{ "HTTP_ERROR", "Http Error" },                .{ "__a__b_", "A B" },
        .{ "_", "_" },                           .{ "x", "X" },                                  .{ "getHTTPCode", "Get HTTP Code" },
        .{ "OAuthToken", "O Auth Token" },       .{ "http_Error404Page", "Http Error404 Page" },
    }) |pair| try std.testing.expectEqualStrings(pair[1], try fromName(arena.allocator(), pair[0]));
}

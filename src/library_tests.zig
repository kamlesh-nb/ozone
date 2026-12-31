//! Tests with the real library: whether its modules can be compiled, and what the compiler says about programs that use them.
//!
//! The other tests give no library to the compiler, because most of them compare all functions of a program.

const std = @import("std");
const files = @import("source/files.zig");
const pipeline = @import("pipeline.zig");

const library = [_]files.Source{
    .{ .name = "std/string.oz", .text = @embedFile("lib/std/string.oz") },
    .{ .name = "std/decimal.oz", .text = @embedFile("lib/std/decimal.oz") },
    .{ .name = "std/buffer.oz", .text = @embedFile("lib/std/buffer.oz") },
    .{ .name = "std/math.oz", .text = @embedFile("lib/std/math.oz") },
};

fn check(arena: std.mem.Allocator, text: []const u8) !pipeline.Result {
    var sources: files.Sources = undefined;
    return pipeline.check(arena, .{ .name = "main.oz", .text = text }, .{ .memory = &library }, &sources);
}

test "every module of the library is right, and a program only gets the functions that it uses" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try check(arena.allocator(), "import std.buffer; import std.math; fn main(): void { console.log(\" a \".trimEnd()); }");
    if (result == .faults) for (result.faults) |fault| std.debug.print("{s}\n", .{fault.what});
    const program = result.program.steps;
    try std.testing.expectEqual(0, result.program.warnings.len);
    var found = false;
    for (program.functions[0..program.used]) |one| {
        found = found or std.mem.eql(u8, one.name, "trimEnd");
        try std.testing.expect(!std.mem.eql(u8, one.name, "replace"));
    }
    try std.testing.expect(found);
}

/// Expects one message with this text and help.
fn expectMessage(text: []const u8, what: []const u8, help: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try std.fmt.allocPrint(arena.allocator(), "fn main(): void {{ let s = \"abc\"; {s} }}", .{text});
    const faults = (try check(arena.allocator(), program)).faults;
    try std.testing.expectEqual(1, faults.len);
    try std.testing.expectEqualStrings(what, faults[0].what);
    try std.testing.expectEqualStrings(help, faults[0].help);
}

test "V7b: the functions of a text" {
    try expectMessage("s.trimm();", "a `string` has no method `trimm`", "did you mean `trim`?");
    try expectMessage("let t = s.trim;", "a `string` has no field `trim`", "write `trim(..)` to call it");
    try expectMessage("let n = s.length();", "`length` is a number and no function", "write it without the brackets");
    try expectMessage("s.parseInt();", "`parseInt` is not called on a text", "write `string.parseInt(..)`");
    try expectMessage("string.trim(s);", "`trim` is called on a text", "write the text in front of the point: `name.trim(..)`");
    try expectMessage("1.5m.rond(1);", "a `decimal` has no method `rond`", "did you mean `round`?");
    try expectMessage("string.pasreInt(s);", "there is no `string.pasreInt`", "did you mean `parseInt`?");
}

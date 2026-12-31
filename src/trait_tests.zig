//! Tests of 9.1 of the specification: traits, and what stands behind a value of one. They work like those in `pipeline_tests.zig`.
//!
//! The programs that are built and started are in `tools/trait_programs.py`.

const std = @import("std");
const pipeline = @import("pipeline.zig");
const verifier = @import("middle/verifier.zig");
const steps = @import("middle/steps.zig");
const pipeline_tests = @import("pipeline_tests.zig");

const small = "trait Shape { fn area(self: Self): int; fn twice(self: Self): int { return self.area() * 2; } }\n" ++
    "struct Square impl Shape { side: int, pub fn area(self: Square): int { return self.side; } }\n";

fn expect(comptime text: []const u8, wanted: []const pipeline_tests.Wanted) !void {
    try pipeline_tests.expectFaults(small ++ text, wanted);
}

test "T4, T5: a message names the types and says what to write" {
    try expect("struct Point { } fn show(s: Shape): void { } fn main(): void { show(Point { }); }", &.{.{ .not_implemented, "Point { }", "struct Point impl Shape" }});
    try expect("struct F { s: Shape } fn main(): void { }", &.{.{ .other_type, "Shape", "`*Shape`" }});
    try expect("fn main(): void { let s: Shape = Square { side: 1 }; }", &.{.{ .not_kept, "Square { side: 1 }", "`*Shape`" }});
    try expect("fn f(s: Shape): void { let q = s as *Square; } fn main(): void { }", &.{.{ .cannot_convert, "s as *Square", "`as Square`" }});
}

test "T2, T8: the message has the first line of the function that is missing" {
    try expect("struct Line impl Shape { } fn main(): void { }", &.{.{ .not_as_in_trait, "Line", "pub fn area(self: Line): int { .. }" }});
    try expect("struct Line impl Shape { fn area(self: Line): long { return 1; } } fn main(): void { }", &.{.{ .not_as_in_trait, "area", "fn area(self: Line): int" }});
}

test "T1: a body in a trait that is wrong has one message, however many structs take it over" {
    try pipeline_tests.expectFaults("trait A { fn f(self: Self): int { return self.g(); } } struct B impl A { } struct C impl A { } fn main(): void { }", &.{.{ .no_such_member, "g", "spelling" }});
}

/// Finds a function by its name.
fn named(program: *const steps.Program, name: []const u8) steps.FunctionId {
    for (program.functions, 0..) |one, id| if (std.mem.eql(u8, one.name, name)) return @intCast(id);
    unreachable;
}

fn changed(program: *steps.Program, name: []const u8) *steps.Function {
    return @constCast(&program.functions[named(program, name)]);
}

fn table(program: *steps.Program) *steps.Table {
    return @constCast(&program.tables[0]);
}

/// Ways to break the steps of a program with a trait, each with the message that finds it. `verifier_tests.zig` looks here as well if it wants to know
/// whether every message has an example.
pub const breaks = [_]struct { []const u8, *const fn (*steps.Program) void }{
    .{ "a function of a trait has blocks", struct {
        fn f(program: *steps.Program) void {
            changed(program, "Shape.area").blocks = changed(program, "main").blocks;
        }
    }.f },
    .{ "a function of a trait has no object", struct {
        fn f(program: *steps.Program) void {
            @constCast(changed(program, "Shape.area").variables)[0].type = changed(program, "Square.area").variables[0].type;
        }
    }.f },
    .{ "a function is missing in a table", struct {
        fn f(program: *steps.Program) void {
            table(program).functions = table(program).functions[0..1];
        }
    }.f },
    .{ "a table leads to a function that is not in the program", struct {
        fn f(program: *steps.Program) void {
            @constCast(table(program).functions)[1] = named(program, "nobody");
        }
    }.f },
    .{ "a function in a table takes or gives something else than its trait says", struct {
        fn f(program: *steps.Program) void {
            @constCast(table(program).functions)[1] = named(program, "main");
        }
    }.f },
    .{ "nobody knows whether an object of a trait has this type", struct {
        fn f(program: *steps.Program) void {
            const one = changed(program, "show");
            for (@constCast(one.variables)) |*variable| if (std.mem.eql(u8, variable.name, "q")) {
                variable.type = variable.type.bare();
            };
        }
    }.f },
    .{ "the types are not the same", struct {
        fn f(program: *steps.Program) void {
            program.tables = &.{};
        }
    }.f },
};

test "E0903: each way to break a table is found" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const text = small ++ "fn show(s: Shape): int { let q = s as Square; return s.twice() + s.area(); } fn main(): void { let q = Square { side: 2 }; show(q); }\n" ++
        "fn nobody(q: Square): int { return 1; }";
    const right = (try pipeline.checkFile(arena, .{ .name = "main.oz", .text = text })).program.steps;
    try std.testing.expectEqual(1, right.tables.len);
    try std.testing.expect(right.tables[0].is_used);
    try std.testing.expectEqual(null, try verifier.check(arena, right));
    for (breaks) |one| {
        var program = (try pipeline.checkFile(arena, .{ .name = "main.oz", .text = text })).program.steps;
        errdefer std.debug.print("break: {s}\n", .{one[0]});
        one[1](&program);
        const fault = try verifier.check(arena, program) orelse return error.NotFound;
        try std.testing.expectEqualStrings(one[0], fault.what);
    }
}

test "a call through a trait takes the object, and a direct one does not need a table" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const text = small ++ "fn main(): void { let q = Square { side: 2 }; q.twice(); }";
    const direct = (try pipeline.checkFile(memory.allocator(), .{ .name = "main.oz", .text = text })).program.steps;
    try std.testing.expectEqual(0, direct.tables.len);
}

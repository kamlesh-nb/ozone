//! Tests of the stages behind the parser, from names to the middle form. A program goes in as text, and the printed steps or the
//! messages are compared. What a finished program does is checked by `tools/check-programs.py`.

const std = @import("std");
const builtin = @import("builtin");
const messages = @import("source/messages.zig");
const pipeline = @import("pipeline.zig");
const printer = @import("middle/printer.zig");
const functions = @import("summaries/functions.zig");

pub fn expectSteps(text: []const u8, wanted: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = switch (try pipeline.checkFile(arena.allocator(), .{ .name = "main.oz", .text = text })) {
        .program => |right| right.steps,
        .faults => |faults| {
            for (faults) |fault| std.debug.print("{t}: {s}\n", .{ fault.number, fault.what });
            return error.Refused;
        },
        .broken => |fault| {
            std.debug.print("{s}: {s}: {s}\n", .{ fault.function, fault.step, fault.what });
            return error.Broken;
        },
    };
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try printer.program(&out.writer, program);
    try std.testing.expectEqualStrings(wanted, out.written());
}

/// What a message has to be: its number, the text at its place, and a part of what it says.
pub const Wanted = struct { messages.Number, []const u8, []const u8 };

pub fn expectFaults(text: []const u8, wanted: []const Wanted) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try pipeline.checkFile(arena.allocator(), .{ .name = "main.oz", .text = text });
    // A warning alone does not refuse the program, but it is a message like the others.
    const found = switch (result) {
        .program => |right| right.warnings,
        .faults => |faults| faults,
        .broken => return error.Broken,
    };
    if (found.len == 0) return error.Accepted;
    errdefer for (found) |fault| std.debug.print("{t} at `{s}`: {s} ({s})\n", .{ fault.number, text[fault.at.start..fault.at.end], fault.what, fault.help });
    try std.testing.expectEqual(wanted.len, found.len);
    for (found, wanted) |fault, one| {
        try std.testing.expectEqual(one[0], fault.number);
        try std.testing.expectEqualStrings(one[1], text[fault.at.start..fault.at.end]);
        try std.testing.expect(std.mem.indexOf(u8, fault.what, one[2]) != null or std.mem.indexOf(u8, fault.help, one[2]) != null);
    }
}

/// The same for statements in `main`.
fn expectInMain(comptime text: []const u8, wanted: []const Wanted) !void {
    try expectFaults("fn one(): int { return 1; } fn show(n: int): void { } const LIMIT = 9; fn main(): void { " ++ text ++ " }", wanted);
}

test "P1, F2: only what `main` can reach is translated, in any order" {
    try expectSteps("fn unused(): void { } fn main(): void { show(); } fn show(): void { }",
        \\fn main(): void
        \\b0: call show()
        \\    return
        \\
        \\fn show(): void
        \\b0: return
        \\
    );
}

test "F6: arguments are calculated from left to right, and a result in between has a variable" {
    try expectSteps(
        \\fn pick(a: int, b: int): int { return b; }
        \\fn main(): int { let x = pick(pick(1, 2), pick(3, 4)); x = pick(x, (5)); return x; }
    ,
        \\fn main(): int
        \\b0: value = call pick(1, 2)
        \\    value#2 = call pick(3, 4)
        \\    x = call pick(value, value#2)
        \\    x = call pick(x, 5)
        \\    result = x
        \\    return
        \\
        \\fn pick(a: int, b: int): int
        \\b0: result = b
        \\    return
        \\
    );
}

test "P4: an inner block can use a name again, and the outer variable stays" {
    try expectSteps("fn main(): int { let a = 1; { let a = a; a = 3; } let result = a; return result; }",
        \\fn main(): int
        \\b0: a = 1
        \\    a#2 = a
        \\    a#2 = 3
        \\    result = a
        \\    result#2 = result
        \\    return
        \\
    );
}

test "nothing behind a `return` is translated" {
    try expectSteps("fn main(): int { { return 1; } main(); return 2; }",
        \\fn main(): int
        \\b0: result = 1
        \\    return
        \\
    );
}

test "constants outside of functions can use each other in any order" {
    try expectSteps("fn main(): int { return LAST; } const LAST = (FIRST); const FIRST: int = 0x1_0;",
        \\fn main(): int
        \\b0: result = 16
        \\    return
        \\
    );
    try expectFaults("const A = B; const B = A; fn main(): void { }", &.{.{ .type_not_known, "A", "depends on itself" }});
    try expectFaults("const A: int = A; fn main(): void { }", &.{.{ .type_not_known, "A", "depends on itself" }});
}

test "E0201: unknown names, with the most likely reason" {
    try expectInMain("shwo(1);", &.{.{ .unknown_name, "shwo", "did you mean `show`?" }});
    try expectInMain("let count = 1; cuont = 2;", &.{.{ .unknown_name, "cuont", "did you mean `count`?" }});
    try expectInMain("show(later); let later = 1;", &.{.{ .unknown_name, "later", "before it is declared" }});
    try expectInMain("let a = a;", &.{.{ .unknown_name, "a", "there is no `a`" }});
    try expectInMain("{ let inner = 1; } show(inner);", &.{.{ .unknown_name, "inner", "there is no `inner`" }});
    try expectInMain("let a = null;", &.{.{ .expected_other, "null", "`undefined`" }});
}

test "E0206: names that are declared twice" {
    try expectInMain("let a = 1; let a = 2;", &.{.{ .declared_twice, "a", "in line 1" }});
    try expectFaults("fn f(a: int, a: int): void { let a = 1; } fn main(): void { }", &.{ .{ .declared_twice, "a", "" }, .{ .declared_twice, "a", "" } });
    // F3: also with other parameters.
    try expectFaults("fn f(): void { } fn f(a: int): void { } fn main(): void { }", &.{.{ .declared_twice, "f", "`f` is already" }});
    try expectFaults("const main = 1; fn main(): void { }", &.{ .{ .no_main, "main", "not a function" }, .{ .declared_twice, "main", "" } });
}

test "E0208 and E0209: unknown types and members" {
    try expectFaults("fn f(a: itn): Price { } fn main(): void { }", &.{ .{ .unknown_type, "itn", "did you mean `int`?" }, .{ .unknown_type, "Price", "there is no type" } });
    try expectFaults("fn f(a: f): void { } fn main(): void { }", &.{.{ .unknown_type, "f", "is not a type" }});
    try expectInMain("LIMIT.foo(); show(one().size);", &.{ .{ .no_such_member, "foo", "no method `foo`" }, .{ .no_such_member, "size", "no field `size`" } });
}

test "type parameters are not unknown" {
    try expectSteps("fn first<A>(a: A): A { let b: A = a; return b; } fn main(): void { }", "fn main(): void\nb0: return\n");
}

test "E0212: the forms of `main`" {
    try expectFaults("fn mian(): void { }", &.{.{ .no_main, "", "has no `main`" }});
    try expectFaults("", &.{.{ .no_main, "", "has no `main`" }});
    try expectFaults("fn main(a: int): void { }", &.{.{ .no_main, "a", "no parameters" }});
}

test "E0301: a number that is too large" {
    try expectInMain("show(2147483647); show(2147483648);", &.{.{ .number_too_large, "2147483648", "does not fit" }});
    try expectInMain("show(99999999999999999999999);", &.{.{ .number_too_large, "99999999999999999999999", "the largest `int`" }});
}

test "E0304: another type is needed" {
    try expectInMain("let a = show(1);", &.{.{ .other_type, "show(1)", "no value for `a`" }});
    try expectInMain("let a: int = show(1);", &.{.{ .other_type, "show(1)", "`a` needs an `int`" }});
    try expectInMain("show(show(1));", &.{.{ .other_type, "show(1)", "argument 1 of `show`" }});
    try expectInMain("let a = 1; a = show(a);", &.{.{ .other_type, "show(a)", "`a` needs" }});
    try expectInMain("return 5;", &.{.{ .other_type, "5", "gives nothing back" }});
    try expectInMain("let a: void = show(1);", &.{.{ .other_type, "void", "only the result" }});
    try expectInMain("let a: int = undefined;", &.{.{ .other_type, "undefined", "cannot be `undefined`" }});
    try expectFaults("fn main(): int { return; }", &.{.{ .other_type, "return", "has no value" }});
}

test "V1, V1a, V2, V4a: numbers become another type where they stand" {
    try expectSteps("fn f(b: byte, i: int): long { let c = b + 1; let d = b + 300; return c * i; } fn main(): void { f(255, 1); }",
        \\fn main(): void
        \\b0: call f(255, 1)
        \\    return
        \\
        \\fn f(b: byte, i: int): long
        \\b0: c = b + 1
        \\    value = fit b
        \\    d = value + 300
        \\    value#3 = fit c
        \\    value#2 = value#3 * i
        \\    result = fit value#2
        \\    return
        \\
    );
}

test "V4d: `a += b` is a step like `a = a + b`" {
    try expectSteps("fn main(): void { let i = 0; i += 1; i <<= 2; let b: byte = 1; b |= 128; let d = 1.5; d *= i; d -= 2; }",
        \\fn main(): void
        \\b0: i = 0
        \\    i = i + 1
        \\    i = i << 2
        \\    b = 1
        \\    b = b | 128
        \\    d = 1.5
        \\    value = fit i
        \\    d = d * value
        \\    d = d - 2.0
        \\    return
        \\
    );
}

test "V4e: `a * b + c` with a point is one step, but only in one expression" {
    try expectSteps(
        \\fn main(): void { let d = 0.1; let f: float = 2; let a = (d * 10) - 1; a += d * d; a = 1 - d * d; let b = d * d; a = b + 1; a = f * f + d; let i = 2; i = i * i + 1; }
    ,
        \\fn main(): void
        \\b0: d = 0.1
        \\    f = 2.0
        \\    a = d * 10.0 - 1.0
        \\    a = a + d * d
        \\    a = 1.0 - d * d
        \\    b = d * d
        \\    a = b + 1.0
        \\    value = f * f
        \\    value#2 = fit value
        \\    a = value#2 + d
        \\    i = 2
        \\    value#3 = i * i
        \\    i = value#3 + 1
        \\    return
        \\
    );
}

test "`&&` goes to the right block at once" {
    try expectSteps("fn ask(n: int): bool { return n > 0; } fn main(): void { let a = ask(1) && !ask(2); let b = (a || !ask(3)) && a; }",
        \\fn main(): void
        \\b0: value#2 = call ask(1)
        \\    if value#2 goto b1 else b2
        \\b1: value#3 = call ask(2)
        \\    value = !value#3
        \\    goto b3
        \\b2: value = false
        \\    goto b3
        \\b3: a = value
        \\    if a goto b4 else b7
        \\b4: value#4 = a
        \\    goto b6
        \\b5: value#4 = false
        \\    goto b6
        \\b6: b = value#4
        \\    return
        \\b7: value#5 = call ask(3)
        \\    if value#5 goto b5 else b4
        \\
        \\fn ask(n: int): bool
        \\b0: result = n > 0
        \\    return
        \\
    );
}

test "V3: what is known is calculated while compiling" {
    try expectSteps("const A = -2147483648; const B: double = A * 1.0; const C = !(A < 0) || true; fn main(): int { const n = ~A; let b: bool = C; return n - 7 % 4; }",
        \\fn main(): int
        \\b0: n = 2147483647
        \\    b = true
        \\    result = 2147483644
        \\    return
        \\
    );
    // Without a sign, only written numbers alone may not wrap around.
    try expectSteps("fn main(): void { const most: byte = 255; let d = most + 1; let e = 0 - most; }",
        \\fn main(): void
        \\b0: most = 255
        \\    d = 0
        \\    e = 1
        \\    return
        \\
    );
    try expectInMain("let a: byte = 5 - 6; let b: uint = 65536 * 65536;", &.{ .{ .number_too_large, "5 - 6", "" }, .{ .number_too_large, "65536 * 65536", "" } });
    try expectInMain("let a: int = 2147483647 + 1;", &.{.{ .number_too_large, "2147483647 + 1", "2147483647 + 1 does not fit into an `int`" }});
    try expectInMain("const a = 2147483647; let b = a + LIMIT;", &.{.{ .number_too_large, "a + LIMIT", "2147483647 + 9 does not fit" }});
    try expectInMain("let a: sbyte = -128; a = -129; a = 128;", &.{ .{ .number_too_large, "-129", "the smallest `sbyte` is -128" }, .{ .number_too_large, "128", "the largest `sbyte` is 127" } });
    try expectInMain("let a = 300 as sbyte; let b = 300 as byte;", &.{.{ .number_too_large, "300 as sbyte", "300 does not fit into a `sbyte`" }});
    try expectInMain("let a: byte = 200 + 100; let f: float = 1e39;", &.{ .{ .number_too_large, "200 + 100", "from 0 to 255" }, .{ .number_too_large, "1e39", "a `float`" } });
}

test "E0302: a conversion that could lose something" {
    try expectInMain("let l: long = 1; show(l);", &.{.{ .could_lose, "l", "write `as int` behind it" }});
    try expectInMain("let d: double = 1 / 2; let i = 1; d = i / 2 + 1; d = i / 2.0;", &.{ .{ .could_lose, "1 / 2", "drops the rest" }, .{ .could_lose, "i / 2 + 1", "drops the rest" } });
    try expectInMain("let b: byte = 1; let n = 300; b += n; b += n * 2;", &.{ .{ .could_lose, "n", "write `b += n as byte`" }, .{ .could_lose, "n * 2", "write `b += (n * 2) as byte`" } });
}

test "E0303, E0309 and E0310: `as`, operators and comparisons" {
    try expectInMain("let a = true as int; let b = 1 as bool;", &.{ .{ .cannot_convert, "true as int", "a `bool` cannot become an `int`" }, .{ .cannot_convert, "1 as bool", "`n != 0`" } });
    try expectInMain("let u: ulong = 1; let l: long = 1; let c = u + l; let n = -u;", &.{ .{ .wrong_operator, "u + l", "with `as`" }, .{ .wrong_operator, "-u", "has no sign" } });
    try expectInMain("let a = 1 && true; let b = !5; let c = true + 1; let d = 1.5 & 1; c = show(1) + 1;", &.{
        .{ .wrong_operator, "1", "`n != 0`" },
        .{ .wrong_operator, "!5", "`n == 0`" },
        .{ .wrong_operator, "true + 1", "a `bool` and an `int`" },
        .{ .wrong_operator, "1.5 & 1", "whole numbers" },
        .{ .wrong_operator, "show(1) + 1", "nothing and an `int`" },
    });
    try expectInMain("let b: byte = 1; let c = b < 0; c = 300 > b; c = b == 5; c = LIMIT > 10;", &.{ .{ .always_the_same, "b < 0", "always gives `false`" }, .{ .always_the_same, "300 > b", "always gives `true`" } });
}

test "F4: a call leaves out arguments with a default" {
    try expectSteps(
        \\const SIZE = 20;
        \\fn count(): int { return 3; }
        \\fn page(number: int, size: long = SIZE, more: long = count() + 1): long { return size; }
        \\fn main(): void { page(1); page(count(), 2); page(1, 2, 3); }
    ,
        \\fn main(): void
        \\b0: value = call page.more()
        \\    call page(1, 20, value)
        \\    value#2 = call count()
        \\    value#3 = call page.more()
        \\    call page(value#2, 2, value#3)
        \\    call page(1, 2, 3)
        \\    return
        \\
        \\fn page.more(): long
        \\b0: value#2 = call count()
        \\    value = value#2 + 1
        \\    result = fit value
        \\    return
        \\
        \\fn page(number: int, size: long, more: long): long
        \\b0: result = size
        \\    return
        \\
        \\fn count(): int
        \\b0: result = 3
        \\    return
        \\
    );
    // A default can call its own function, and the compiler still comes to an end.
    try expectSteps("fn next(n: int = next()): int { return n; } fn main(): void { next(1); }",
        \\fn main(): void
        \\b0: call next(1)
        \\    return
        \\
        \\fn next(n: int): int
        \\b0: result = n
        \\    return
        \\
    );
}

test "F4a and F4b: what a default can be" {
    try expectFaults("fn f(a: int = 1, b: int, c: int = 2, d: int): void { } fn main(): void { }", &.{ .{ .missing_default, "b", "`b` stands behind" }, .{ .missing_default, "d", "in front of `a`" } });
    try expectFaults("const c = 1; fn f(a: int, b: int = a, c: int = c): void { let d = a; } fn main(): void { }", &.{ .{ .unknown_name, "a", "cannot use the parameter `a`" }, .{ .unknown_name, "c", "" } });
    try expectFaults("fn f(a: byte = 300, b: bool = 1, c: int = undefined, d: int = main()): void { } fn main(): void { }", &.{
        .{ .number_too_large, "300", "" },
        .{ .other_type, "1", "`b` needs a `bool`" },
        .{ .other_type, "undefined", "" },
        .{ .other_type, "main()", "" },
    });
    try expectFaults("fn f(a: int, b: int = 1): void { } fn main(): void { f(); f(1, 2, 3); }", &.{ .{ .wrong_number_of_arguments, "f()", "takes 1 to 2" }, .{ .wrong_number_of_arguments, "f(1, 2, 3)", "write `f(int)`, or up to `f(int, int)`" } });
}

test "C21, C21a: one warning for each block with code that never runs" {
    try expectFaults("fn main(): void { return; main(); { return; main(); } main(); }", &.{.{ .never_runs, "main();", "in line 1" }});
    try expectFaults("fn main(): void {\n{ main();\nreturn; }\nlet a = 1; }", &.{.{ .never_runs, "let a = 1;", "in line 3" }});
    try expectFaults("fn main(): void { { return; let a = 1; } let b = 2; }", &.{ .{ .never_runs, "let a = 1;", "" }, .{ .never_runs, "let b = 2;", "" } });
    // What never runs has to be right all the same.
    try expectFaults("fn main(): void { return; let a: int = true; }", &.{ .{ .never_runs, "let a: int = true;", "" }, .{ .other_type, "true", "" } });
}

test "C1 to C8: loops as steps" {
    try expectSteps("fn main(): int { let n = 9; for (let i = 0; i < n; i += 2) { if (i == 4) continue; n -= 1; } while (true) { if (n < 0) { break; } n -= 5; } return n; }",
        \\fn main(): int
        \\b0: n = 9
        \\    i = 0
        \\    goto b1
        \\b1: value = i < n
        \\    if value goto b2 else b3
        \\b2: value#2 = i == 4
        \\    if value#2 goto b4 else b5
        \\b3: goto b7
        \\b4: goto b6
        \\b5: n = n - 1
        \\    goto b6
        \\b6: i = i + 2
        \\    goto b1
        \\b7: value#3 = n < 0
        \\    if value#3 goto b8 else b9
        \\b8: goto b10
        \\b9: n = n - 5
        \\    goto b7
        \\b10: result = n
        \\    return
        \\
    );
    // The end is calculated once. No number stands behind the largest one of a type, so a loop up to it asks before it counts.
    try expectSteps("fn main(): void { let n: byte = 3; for (i in 0..n) n = i; for (i in n..=255) { } }",
        \\fn main(): void
        \\b0: n = 3
        \\    i = 0
        \\    last = n
        \\    goto b1
        \\b1: value = i < last
        \\    if value goto b2 else b3
        \\b2: n = i
        \\    i = next i
        \\    goto b1
        \\b3: i#2 = n
        \\    isLargest = 255 == 255
        \\    goto b4
        \\b4: value#2 = i#2 <= 255
        \\    if value#2 goto b5 else b6
        \\b5: if isLargest goto b7 else b8
        \\b6: return
        \\b7: value#3 = i#2 == 255
        \\    if value#3 goto b6 else b8
        \\b8: i#2 = next i#2
        \\    goto b4
        \\
    );
    try expectSteps("fn main(): int { let sum = 0; for (i in 1..=3) sum += i; return sum; }",
        \\fn main(): int
        \\b0: sum = 0
        \\    i = 1
        \\    goto b1
        \\b1: value = i < 4
        \\    if value goto b2 else b3
        \\b2: sum = sum + i
        \\    i = next i
        \\    goto b1
        \\b3: result = sum
        \\    return
        \\
    );
}

test "C15 to C19: `switch` as steps" {
    try expectSteps("fn main(): int { let n = 6; let a = false; switch (n) { case 5, 6 if a: { return 1; } case 6: { n = 2; } default: { } } return if (a) n else 4; }",
        \\fn main(): int
        \\b0: n = 6
        \\    a = false
        \\    case n of 5 goto b1, 6 goto b1, else b3
        \\b1: if a goto b4 else b5
        \\b2: n = 2
        \\    goto b6
        \\b3: goto b6
        \\b4: result = 1
        \\    return
        \\b5: case n of 5 goto b3, 6 goto b2, else b3
        \\b6: if a goto b7 else b8
        \\b7: result = n
        \\    goto b9
        \\b8: result = 4
        \\    goto b9
        \\b9: return
        \\
    );
}

test "C1, C3, C3a: conditions and `if` as a value" {
    try expectInMain("if (LIMIT) { } while (one()) { } for (; 1.5; ) { } let a = if (show(1)) 1 else 2; let b = !(if (1) true else false);", &.{
        .{ .not_a_condition, "LIMIT", "`n != 0`" },
        .{ .not_a_condition, "one()", "an `int`" },
        .{ .not_a_condition, "1.5", "" },
        .{ .not_a_condition, "show(1)", "nothing" },
        .{ .not_a_condition, "1", "" },
    });
    try expectInMain("let x = true; let l: long = 1; let a = if (x) l else one(); show(if (x) 1 else l); let b: byte = (if (x) 300 else true); let c = if (x) 1 else show(1);", &.{
        .{ .different_branches, "if (x) l else one()", "is a `long` and the other one an `int`" },
        .{ .could_lose, "l", "argument 1 of `show`" },
        .{ .number_too_large, "300", "" },
        .{ .other_type, "true", "" },
        .{ .different_branches, "if (x) 1 else show(1)", "nothing" },
    });
    try expectInMain("let x = true; let b: byte = 1; let c = if (x) b else 0; b = c; let d: double = if (x) 1 / 2 else 1.5; let e = if (x) 1 else 2.5; e = 0.5;", &.{.{ .could_lose, "1 / 2", "drops the rest" }});
    try expectSteps("const SIZE = if (1 < 2) (if (false) 1 else 7) else 2; fn main(): int { return SIZE; }",
        \\fn main(): int
        \\b0: result = 7
        \\    return
        \\
    );
}

test "C5a, C13, C17, C20, C21: ways that never go on" {
    try expectFaults("fn f(n: int): int { while (true) { if (n > 0) { return 1; } } } fn g(n: int): int { if (n > 0) { return 1; } else return 2; } fn h(n: int): int { switch (n) { case 1: { return 1; } default: { return 2; } } } fn i(): int { for (;;) { break; } } fn main(): void { }", &.{.{ .path_without_value, "i", "" }});
    try expectFaults("fn f(n: int): int { if (n > 0) { return 1; } } fn g(n: int): int { switch (n) { case 1: { return 1; } } } fn h(): int { while (1 < 2) { } } fn main(): void { }", &.{ .{ .path_without_value, "f", "" }, .{ .path_without_value, "g", "" }, .{ .path_without_value, "h", "" } });
    try expectInMain("while (true) { } show(1);", &.{.{ .never_runs, "show(1);", "never ends" }});
    try expectInMain("while (true) { break; show(1); } for (i in 0..3) { if (i == 1) { continue; show(2); } }", &.{ .{ .never_runs, "show(1);", "the `break` in line 1" }, .{ .never_runs, "show(2);", "the `continue`" } });
    try expectInMain("while (true) { return; break; } show(1);", &.{ .{ .never_runs, "break;", "" }, .{ .never_runs, "show(1);", "never ends" } });
    try expectInMain("break; { continue; }", &.{ .{ .misplaced_leave, "break", "no loop" }, .{ .never_runs, "{ continue; }", "" }, .{ .misplaced_leave, "continue", "" } });
    try expectInMain("while (LIMIT > 1) { switch (LIMIT) { case 1: { continue; } case 2: { if (true) { break; } } case 3: { while (true) { break; } } } } switch (1) { default: { continue; } }", &.{ .{ .misplaced_leave, "break", "in a `case`" }, .{ .misplaced_leave, "continue", "" } });
}

test "C8a, C10: what a loop counts" {
    try expectInMain("for (i in 0..3) { i = 9; i += 1; }", &.{ .{ .cannot_change, "i", "the loop counts `i`" }, .{ .cannot_change, "i", "" } });
    try expectInMain("for (i in 0..1.5) { } for (i in true..false) { } let u: ulong = 1; let l: long = 1; for (i in l..u) { show(i); }", &.{ .{ .wrong_operator, "1.5", "whole numbers" }, .{ .wrong_operator, "true", "" }, .{ .wrong_operator, "for (i in l..u) { show(i); }", "from a `long` to a `ulong`" } });
    try expectInMain("let l: long = 5; for (i in 0..l) { show(i); } i = 1; if (LIMIT > 3) let z = 1; show(z);", &.{ .{ .could_lose, "i", "a `long`" }, .{ .unknown_name, "i", "" }, .{ .unknown_name, "z", "" } });
    try expectInMain("for (x in one()) { } ", &.{.{ .wrong_operator, "one()", "a loop cannot go through an `int`" }});
}

test "C15a, C18, C18a: the values of a `case`" {
    try expectInMain("let b: byte = 1; let n = 5; switch (b) { case 300: { } case n: { } case true: { } case -1: { } case 1, 2, 1: { } case 2 if n > 1: { } case 3 if n > 1: { } case 3 if n > 2: { } case 3: { } case 3: { } }", &.{
        .{ .number_too_large, "300", "" },
        .{ .could_lose, "n", "" },
        .{ .other_type, "true", "this `case` needs a `byte`" },
        .{ .number_too_large, "-1", "" },
        .{ .same_case, "1", "in line 1" },
        .{ .same_case, "2", "" },
        .{ .same_case, "3", "" },
    });
    try expectInMain("let n = 5; const m = 6; switch (n) { case n: { } case m, LIMIT + 1, nobody: { } case 10 if n: { } }", &.{ .{ .unknown_case, "n", "write an `if`" }, .{ .unknown_name, "nobody", "" }, .{ .same_case, "10", "" }, .{ .not_a_condition, "n", "" } });
    try expectInMain("switch (true) { case true: { } } switch (1.5) { default: { } }", &.{ .{ .wrong_operator, "true", "write an `if`" }, .{ .wrong_operator, "1.5", "" } });
}

test "faults of calls, constants and results" {
    try expectInMain("one(1); show();", &.{ .{ .wrong_number_of_arguments, "one(1)", "takes 0 arguments" }, .{ .wrong_number_of_arguments, "show()", "write `show(int)`" } });
    try expectInMain("LIMIT(); 5();", &.{ .{ .not_a_function, "LIMIT", "" }, .{ .not_a_function, "5", "" } });
    try expectInMain("const a = 1; a = 2; LIMIT = 3; one() = 4;", &.{ .{ .cannot_change, "a", "use `let`" }, .{ .cannot_change, "LIMIT", "" }, .{ .cannot_change, "one()", "" } });
    try expectFaults("fn main(): int { let a = 1; { a = 2; } }", &.{.{ .path_without_value, "main", "add a `return`" }});
    try expectInMain("let a = undefined;", &.{.{ .type_not_known, "undefined", "write it after the name" }});
}

test "one fault gives one message" {
    try expectInMain("let a = undefined; let b = a; show(b); a = 1; a.x = 2;", &.{.{ .type_not_known, "undefined", "" }});
}

test "errors in names do not hide those of the types" {
    try expectInMain("prcie(one(1)); let a = b; a = 3; c = one(2); show(a.size); let d: Price = show();", &.{
        .{ .unknown_name, "prcie", "" },
        .{ .wrong_number_of_arguments, "one(1)", "" },
        .{ .unknown_name, "b", "" },
        .{ .unknown_name, "c", "" },
        .{ .wrong_number_of_arguments, "one(2)", "" },
        .{ .unknown_type, "Price", "" },
        .{ .wrong_number_of_arguments, "show()", "" },
    });
    try expectFaults("fn f(): int { return x; } fn f(): Y { return 1; } const A = x; const B: int = A; const C: Y = f();", &.{
        .{ .no_main, "", "" },
        .{ .unknown_name, "x", "" },
        .{ .declared_twice, "f", "" },
        .{ .unknown_type, "Y", "" },
        .{ .unknown_name, "x", "" },
        .{ .unknown_type, "Y", "" },
    });
}

test "a wrong value of a constant" {
    try expectFaults("const A: int = undefined; const B: int = (A); fn main(): void { }", &.{.{ .other_type, "undefined", "`A` cannot be" }});
    try expectFaults("const A: int = 3000000000; fn main(): void { }", &.{.{ .number_too_large, "3000000000", "" }});
    try expectFaults("const A: int = 5.size; fn main(): void { }", &.{.{ .no_such_member, "size", "" }});
    try expectFaults("const A: int = main(); fn main(): void { }", &.{.{ .other_type, "main()", "`A` needs" }});
}

test "X13, AB16 to AB18, E0109: only what is meant for this computer exists (fault 6)" {
    const here = if (builtin.target.os.tag == .linux) "linux" else "darwin";
    const other = if (builtin.target.os.tag == .linux) "darwin" else "linux";
    try expectFaults("@os(" ++ other ++ ") { fn main(): void { let a: Nobody = nothing; } }", &.{.{ .no_main, "", "no `main`" }});
    try expectSteps(
        \\@os(windows) { const A = 1; fn f(): int { return nothing; } }
        \\@os(posix) { const A = 2; fn f(): int { return A; } @arch(aarch64, x86_64) { const B = 3; } }
        \\@arch(not x86_64, aarch64) { const B = 4; }
        \\fn main(): int { @os(windows) { return true; } @os(posix) { @arch(aarch64, x86_64) { return f() + B; } } }
    ,
        \\fn main(): int
        \\b0: value = call f()
        \\    result = value + 3
        \\    return
        \\
        \\fn f(): int
        \\b0: result = 2
        \\    return
        \\
    );
    try expectFaults("@os(" ++ other ++ ") { const A = 1; } fn main(): int { return A; }", &.{.{ .unknown_name, "A", "" }});
    try expectFaults("@os(posix) { const A = 1; } @os(" ++ here ++ ") { const A = 1; } fn main(): void { }", &.{.{ .declared_twice, "A", "" }});
    try expectFaults("@os(macos) { } fn main(): void { @arch(arm64) { } }", &.{ .{ .unknown_target, "macos", "`darwin` for macOS" }, .{ .unknown_target, "arm64", "`aarch64` for ARM" } });
    try expectInMain("@arch(not x86_64, aarch64) { return true; } @os(posix) { let a = 1; } show(a);", &.{.{ .unknown_name, "a", "" }});
}

test "what is not built yet is named, but only if nothing is wrong" {
    try expectFaults("enum Light { Red(n: int = 5) } fn main(): void { }", &.{.{ .not_built, "5", "a default in a case" }});
    try expectInMain("let f = show;", &.{.{ .not_built, "show", "a function as a value" }});
    try expectInMain("show(1 + 2); show(b);", &.{.{ .unknown_name, "b", "" }});
}

// ---- Structs ----

const structs_of_tests =
    \\struct Point { x: int, y: int = 7, init(x: int) { self.x = x; } pub fn sum(self: Point): int { return self.x + self.y; } pub fn at(x: int): Point { return Point(x); } }
    \\struct Pair { a: int, b: byte = 1 }
    \\struct Line { start: Point, name: Pair, init() { self.start = Point(1); self.name = Pair { a: 1 }; } }
    \\fn one(): int { return 1; } fn show(n: int): void { }
    \\
;

fn expectWithStructs(comptime text: []const u8, wanted: []const Wanted) !void {
    try expectFaults(structs_of_tests ++ "fn main(): void { " ++ text ++ " }", wanted);
}

test "S1, S3, M12c: objects as steps" {
    try expectSteps("struct P { x: int, y: byte = 7, init(x: int, z: int = 3) { self.x += x; } } struct L { a: P, b: P, init() { self.a = P(1); self.b = at(self.a.x); } } fn at(n: int): P { let p = P(n); let q = p; q.x = n; return p; } fn main(): int { let l = L(); let a = l.a; return a.copy().x; }",
        \\fn main(): int
        \\b0: call L.init(name l)
        \\    a = name l.a
        \\    object = copy a
        \\    result = object.x
        \\    return
        \\
        \\fn L.init(self: L): void
        \\b0: object = room self.a
        \\    call P.init(name object, 1, 3)
        \\    full self.a
        \\    object#2 = room self.b
        \\    value = self.a.x
        \\    object#2 = call at(value)
        \\    full self.b
        \\    return
        \\
        \\fn P.init(self: P, x: int, z: int): void
        \\b0: set self.x = 0
        \\    set self.y = 7
        \\    value = self.x
        \\    value#2 = value + x
        \\    set self.x = value#2
        \\    return
        \\
        \\fn at(n: int): P
        \\b0: call P.init(name p, n, 3)
        \\    q = name p
        \\    set q.x = n
        \\    return
        \\
    );
}

test "F6, S2b, S4: values in the order of the source, then the defaults" {
    try expectSteps("struct A { n: int = f(1) } struct B { a: A, b: A = A { n: 5 }, c: int, init() { self.b = A { n: self.b.n }; } } fn f(n: int): int { return n; } struct C { x: int = f(2), y: int, z: int } fn main(): void { let c = C { z: f(3), y: f(4) }; B(); }",
        \\fn main(): void
        \\b0: value = call f(3)
        \\    set c.z = value
        \\    value#2 = call f(4)
        \\    set c.y = value#2
        \\    value#3 = call C.x()
        \\    set c.x = value#3
        \\    call B.init(name object)
        \\    return
        \\
        \\fn f(n: int): int
        \\b0: result = n
        \\    return
        \\
        \\fn C.x(): int
        \\b0: result = call f(2)
        \\    return
        \\
        \\fn B.init(self: B): void
        \\b0: object = room self.a
        \\    value = call A.n()
        \\    set object.n = value
        \\    full self.a
        \\    object#2 = room self.b
        \\    object#2 = call B.b()
        \\    full self.b
        \\    set self.c = 0
        \\    value#2 = self.b.n
        \\    set object#3.n = value#2
        \\    self.b = move object#3, end old
        \\    return
        \\
        \\fn A.n(): int
        \\b0: result = call f(1)
        \\    return
        \\
        \\fn B.b(): A
        \\b0: set result.n = 5
        \\    return
        \\
    );
}

test "S2a, S2b, S7: the two ways to make an object" {
    try expectWithStructs("Point { x: 1 }; Pair(1); Pair { }; Pair { a: 1, c: 2, a: 3 }; Pair { a: true }; Point(); Point(1, 2);", &.{
        .{ .other_form, "Point { x: 1 }", "write `Point(int)`" },
        .{ .other_form, "Pair", "write `Pair { a: int }`" },
        .{ .field_missing, "Pair { }", "`a` is missing" },
        .{ .no_such_member, "c", "a `Pair` has no field" },
        .{ .declared_twice, "a", "has a value already" },
        .{ .other_type, "true", "`a` needs an `int`" },
        .{ .wrong_number_of_arguments, "Point()", "takes 1 argument" },
        .{ .wrong_number_of_arguments, "Point(1, 2)", "" },
    });
    try expectWithStructs("let p = Point(1); p.init(2); p.deinit(); int { a: 1 }; Nobody { a: 1 }; let q = Point; let r = Point + 1;", &.{
        .{ .init_called, "init", "write `Point(..)`" },
        .{ .init_called, "deinit", "when the object ends" },
        .{ .unknown_type, "int", "not a struct" },
        .{ .unknown_type, "Nobody", "" },
        .{ .other_type, "Point", "is a type" },
        .{ .other_type, "Point", "is a type" },
    });
    try expectFaults("struct A { fn init() { } init(self: A) { } init() { } } fn main(): void { }", &.{ .{ .wrong_init, "init", "without `fn`" }, .{ .wrong_init, "self", "" }, .{ .declared_twice, "init", "" } });
    try expectFaults("struct A { pub init() { } } fn main(): void { }", &.{.{ .wrong_init, "pub", "" }});
    try expectFaults("struct A { deinit(self: A) { } } fn main(): void { }", &.{.{ .wrong_init, "self", "" }});
    try expectFaults("struct A { deinit() { } init(): int { } } fn main(): void { }", &.{.{ .wrong_init, "int", "gives nothing back except an exception" }});
}

test "F8a, F11, E0209: fields and methods" {
    try expectWithStructs("let p = Point(1); p.sun(); p.x(); p.sum; p.z; p.z = 1; one().x; Point.sum(); p.at(1); Point.x; Point.at(1).x = 5; p.sum() = 1; Point.none();", &.{
        .{ .no_such_member, "sun", "did you mean `sum`?" },
        .{ .not_a_function, "x", "is a field" },
        .{ .no_such_member, "sum", "is a method" },
        .{ .no_such_member, "z", "a `Point` has no field" },
        .{ .no_such_member, "z", "" },
        .{ .no_such_member, "x", "an `int` has no field" },
        .{ .no_such_member, "sum", "called on an object" },
        .{ .no_such_member, "at", "write `Point.at(..)`" },
        .{ .no_such_member, "x", "is a type" },
        .{ .cannot_change, "p.sum()", "only a variable or a field" },
        .{ .no_such_member, "none", "" },
    });
    try expectFaults("struct A { a: int, a: int, fn a(): void { } fn b(): void { } fn b(): void { } fn c(self: int): void { } fn d(): int { return self.a; } fn delete(self: A): void { } } fn main(): void { let a = A { a: 1 }; a.delete(); }", &.{
        .{ .declared_twice, "a", "" },
        .{ .declared_twice, "a", "" },
        .{ .declared_twice, "b", "" },
        .{ .other_type, "int", "write `self: A`" },
        .{ .unknown_name, "self", "first parameter" },
    });
}

test "S8: a struct that contains itself" {
    try expectFaults("struct A { a: A } struct B { x: int, c: C } struct C { d: D } struct D { b: B } struct E { b: B, f: F } struct F { } fn main(): void { }", &.{
        .{ .contains_itself, "a", "write `a: ?*A`" },
        .{ .contains_itself, "b", "`B` contains itself, by way of `D`" },
    });
}

test "S4, S6, S6a: `init` gives each field a value before it is used" {
    try expectWithStructs("}\nstruct A { p: Point, q: Point, n: Line, k: int, init(a: bool) { self.k = self.p.x; if (a) { self.p = Point(1); return; } let me = self; self.p.x = 1; for (;;) { if (a) { break; } } while (a) { self.q = Point(1); break; } self.q.sum(); } }\nfn nobody(): void {", &.{
        .{ .field_not_set, "p", "does not set `p` on every path" },
        .{ .field_not_set, "q", "on every path" },
        .{ .field_too_early, "self.p.x", "has no value yet" },
        .{ .field_too_early, "self", "uses all of `self`" },
        .{ .field_too_early, "self.p.x = 1;", "" },
        .{ .field_too_early, "self.q", "on every path" },
    });
    try expectWithStructs("}\nstruct A { p: Point, q: Pair, init(a: int) { switch (a) { case 1: { self.p = Point(1); } case 2: { while (true) { } } default: { self.p = Point.at(2); } } } }\nstruct B { p: Point, init() { while (true) { } } }\nfn nobody(): void {", &.{.{ .field_not_set, "q", "does not set `q`" }});
    // M23: a second object is no reason to complain, but the field still needs a first one on every way.
    try expectWithStructs("}\nstruct A { p: Point, init() { while (one() < 2) { self.p = Point(1); } } }\nstruct B { p: Point, init() { while (one() < 2) { self.p = Point(1); } self.p = Point(2); } }\nfn nobody(): void {", &.{.{ .field_not_set, "p", "on every path" }});
}

test "C3b, M5, M19: whose object it is" {
    try expectWithStructs("let p = Point(1); let q = if (p.x > 0) p else Point(2); let l = Line(); let c = if (p.x > 0) p else l.start; if (p == p) { } p + 1; let n: int = p; p as int; show(p); let w: Point = 1; Point { }; ", &.{
        .{ .new_and_old, "if (p.x > 0) p else Point(2)", ".copy()" },
        .{ .no_equal, "p == p", "`Point`" },
        .{ .wrong_operator, "p + 1", "" },
        .{ .other_type, "p", "needs an `int`, and this is a `Point`" },
        .{ .cannot_convert, "p as int", "" },
        .{ .other_type, "p", "" },
        .{ .other_type, "1", "" },
        .{ .other_form, "Point { }", "" },
    });
    try expectWithStructs("}\nstruct A { p: Point, init(p: Point) { self.p = p; } }\nstruct B { p: Point }\nfn nobody(): void { let p = Point(1); B { p: p }; B { p: p.copy() }; B { p: (if (p.x > 1) p else p) };", &.{
        .{ .not_kept, "p", "write `p.copy()`" },
        .{ .not_kept, "p", "" },
        .{ .not_kept, "(if (p.x > 1) p else p)", "" },
    });
    try expectWithStructs("}\nfn f(p: Point): Point { return p; }\nfn g(l: Line): Point { return l.start; }\nfn h(): Point { let p = Point(1); let q = p; return q; }\nfn nobody(): void {", &.{.{ .ends_too_early, "q", "`return p;`" }});
}

test "V9, V11: a `const` protects the whole object" {
    try expectWithStructs("const l = Line(); l.start.x = 1; (l.start).y += 1; l = Line(); let s = l.start; const t = Point(1); t.x = 1; for (i in 0..2) { i.x = 1; }", &.{
        .{ .cannot_change, "l.start.x", "protects the whole object" },
        .{ .cannot_change, "(l.start).y", "" },
        .{ .cannot_change, "l", "use `let`" },
        .{ .cannot_change, "t.x", "" },
        .{ .no_such_member, "x", "" },
    });
}

test "M5: which arguments a function changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try pipeline.checkFile(arena.allocator(), .{ .name = "main.oz", .text = structs_of_tests ++
        \\fn main(): void { }
        \\fn reads(a: Point, n: int): int { let b = a; n = 5; return b.x + a.sum() + a.copy().y; }
        \\fn sets(a: Point, b: Point): void { b.x = 1; }
        \\fn byName(a: Line, b: Line): void { let c = a.start; let d = c; d.y += 1; }
        \\fn byChoice(a: Point, b: Point, c: Point): void { let d = if (a.x > 0) b else c; d.x = 1; }
        \\fn byCall(a: Line, b: Point): void { sets(b, a.start); }
        \\fn even(a: Point, b: Point, n: int): void { if (n > 0) odd(b, a, n - 1); }
        \\fn odd(a: Point, b: Point, n: int): void { if (n == 0) a.x = 1; even(a, b, n); }
        \\fn ownOnly(a: Point): Point { let b = a.copy(); b.x = 2; sets(a, b); return b; }
    });
    const program = result.program.steps;
    const found = try functions.find(arena.allocator(), program);
    const Expected = struct { []const u8, []const bool };
    for ([_]Expected{
        .{ "reads", &.{ false, false } },
        .{ "sets", &.{ false, true } },
        .{ "byName", &.{ true, false } },
        .{ "byChoice", &.{ false, true, true } },
        .{ "byCall", &.{ true, false } },
        .{ "even", &.{ true, true, false } },
        .{ "odd", &.{ true, true, false } },
        .{ "ownOnly", &.{false} },
        .{ "Point.init", &.{ true, false } },
        .{ "Point.sum", &.{false} },
    }) |wanted| {
        const id = for (program.functions, 0..) |function, id| {
            if (std.mem.eql(u8, function.name, wanted[0])) break id;
        } else return error.NoSuchFunction;
        errdefer std.debug.print("{s}: {any}\n", .{ wanted[0], found[id].changes });
        try std.testing.expectEqualSlices(bool, wanted[1], found[id].changes);
    }
}

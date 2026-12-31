//! Tests of arrays (V7, V7m to V7q, C9 to C11). They work like those in `pipeline_tests.zig`.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const Wanted = pipeline_tests.Wanted;
const expectSteps = pipeline_tests.expectSteps;

const beside =
    \\struct P { x: int = 0 } struct D { n: int, init(n: int) { self.n = n; } deinit() { } } struct Row { cells: int[SIZE], next: (?*Row)[2] }
    \\const SIZE = HALF * 2; const HALF = 1 + 1; const REAL = 1.5; const BELOW = -1;
    \\fn one(): int { return 1; } fn make(): P { return P { x: 1 }; } fn close(d: *D): void { delete d; } fn show(n: int): void { } fn four(a: int[4]): void { }
    \\
;

/// Checks statements in `main`.
fn expect(comptime text: []const u8, wanted: []const Wanted) !void {
    try pipeline_tests.expectFaults(beside ++ "fn main(): void { " ++ text ++ " }", wanted);
}

fn expectRight(comptime text: []const u8) !void {
    try std.testing.expectError(error.Accepted, expect(text, &.{}));
}

test "V7m, V7o: how an array of plain values is made" {
    try expectSteps("fn next(): int { return 1; } fn main(): void { let s = \"a\" + \"b\"; let a = [1, 2]; let b = [s, s]; let c = [0; 512]; let d: (?int)[2] = [next(), undefined]; let e: int[0] = []; }",
        \\fn main(): void
        \\b0: s = "ab"
        \\    a = [1, 2]
        \\    b = [copy s, copy s]
        \\    c = [0; 512]
        \\    value = call next()
        \\    value#2 = fit value
        \\    d = [value#2, undefined]
        \\    e = []
        \\    end b
        \\    return
        \\
        \\fn next(): int
        \\b0: result = 1
        \\    return
        \\
    );
}

test "V7m: the type of an array that nobody has written" {
    try expect("let a: bool = [1, 2]; let b: bool = [1, 2.5]; let c: bool = [undefined, 1]; let d: bool = [[1], [2]]; let e: bool = [\"a\", \"b\" + \"c\"]; let f: bool = [new D(1), new D(2)]; let l: long = 1; let g: bool = [1, l];", &.{
        .{ .other_type, "[1, 2]", "this is an `int[2]`" },
        .{ .other_type, "[1, 2.5]", "this is a `double[2]`" },
        .{ .other_type, "[undefined, 1]", "this is a `(?int)[2]`" },
        .{ .other_type, "[[1], [2]]", "this is an `int[1][2]`" },
        .{ .other_type, "[\"a\", \"b\" + \"c\"]", "this is a `string[2]`" },
        .{ .other_type, "[new D(1), new D(2)]", "this is a `*D[2]`" },
        .{ .other_type, "[1, l]", "this is a `long[2]`" },
    });
    try expect("let a = []; let b = [undefined]; let c = [1, true]; let d = [show(1)]; let e = [P { }, new D(1)];", &.{
        .{ .empty_array, "[]", "let a: int[0] = [];" },
        .{ .empty_array, "[undefined]", "(?int)[2]" },
        .{ .other_array, "1", "one element is a `bool` and another one an `int`" },
        .{ .other_type, "show(1)", "gives no value" },
        .{ .other_array, "new D(1)", "" },
    });
}

test "V7: another length and other elements" {
    try expect("let a: int[2] = [1, 2, 3]; let b: byte[2] = [1, 300]; let c: string[2] = [1, \"a\"]; let d = [1, 2]; d = [1]; let e: int[3] = d; four([0; 3]); let f: P[1] = [undefined];", &.{
        .{ .other_array, "[1, 2, 3]", "`a` has 2 values, and this array has 3" },
        .{ .number_too_large, "300", "" },
        .{ .other_array, "1", "an element needs a `string`" },
        .{ .other_array, "[1]", "`d` has 2 values, and this array has 1" },
        .{ .other_type, "d", "needs an `int[3]`, and this is an `int[2]`" },
        .{ .other_array, "[0; 3]", "" },
        .{ .other_array, "undefined", "" },
    });
}

test "V7n: a length is known while compiling" {
    try expectRight("const n = 2; let a: int[SIZE] = [1, 2, 3, 4]; let b: int[n] = [0; n]; four(a); let c = [0; HALF]; let r = Row { cells: a.copy(), next: [undefined, undefined] };");
    try expect("let n = 2; let a = [0; n]; let b: int[n] = [1, 2]; let c = [0; -1]; let d: int[REAL] = [1]; let e: int[BELOW] = [1]; let g = [0; one()]; let h: int[3000000000] = [0; 1]; for (k in 0..2) { let l = [0; k]; }", &.{
        .{ .position_outside, "n", "`n` is not" },
        .{ .position_outside, "n", "" },
        .{ .position_outside, "-1", "cannot be negative" },
        .{ .position_outside, "REAL", "whole number" },
        .{ .position_outside, "BELOW", "cannot be negative" },
        .{ .position_outside, "one()", "`const` first" },
        .{ .position_outside, "3000000000", "2147483647" },
        .{ .position_outside, "k", "" },
    });
}

test "V7n: a constant that needs a function is no length" {
    try expect("let i = [0; NONE]; let k: int[OTHER] = i;", &.{ .{ .unknown_name, "NONE", "" }, .{ .unknown_name, "OTHER", "" } });
    try pipeline_tests.expectFaults("const MADE = one(); fn one(): int { return 1; } fn main(): void { let f: int[MADE] = [1]; }", &.{.{ .position_outside, "MADE", "only from numbers" }});
}

test "V7p: a position that is known" {
    try expect("let a = [1, 2]; show(a[2]); a[-1] = 1; let e: int[0] = []; show(e[0]); const n = 5; show(a[n]); show(a[1.5]); show(a[true]); show(5[0]); let m: ?int[2] = a.copy(); show(m[0]);", &.{
        .{ .position_outside, "2", "from 0 to 1" },
        .{ .position_outside, "-1", "" },
        .{ .position_outside, "0", "0 values" },
        .{ .position_outside, "n", "position 5" },
        .{ .other_type, "1.5", "a position is a whole number" },
        .{ .other_type, "true", "" },
        .{ .wrong_operator, "5[0]", "" },
        .{ .can_be_missing, "m", "" },
    });
}

test "what an array has, and what it has not" {
    try expect("let a = [1, 2]; a.push(1); show(a.size); a.length = 3; if (a == a.copy()) { } let d = [new D(1)]; let c = d.copy(); a.init(); let t = `${a}`;", &.{
        .{ .no_such_member, "push", "`int[2]` has no method" },
        .{ .no_such_member, "size", "" },
        .{ .cannot_change, "a.length", "never changes" },
        .{ .no_equal, "a == a.copy()", "" },
        .{ .no_copy, "copy", "its elements belong to it" },
        .{ .no_such_member, "init", "" },
        .{ .no_text, "a", "for (x in xs)" },
    });
}

test "V8, V9, C10: what cannot change" {
    try expect("const a = [1, 2]; a[0] = 2; const p = [P { }]; p[0].x = 1; p[0] = P { }; let c = [1]; for (x in c) { x = 2; }", &.{
        .{ .cannot_change, "a[0]", "`a` is a constant" },
        .{ .cannot_change, "p[0].x", "" },
        .{ .cannot_change, "p[0]", "" },
        .{ .cannot_change, "x", "the loop gives `x` its values" },
    });
    // Under another name, the check that follows the objects finds it.
    try expect("const p = [P { }]; let b = p; b[0].x = 1; for (x in p) { x.x = 2; }", &.{ .{ .cannot_change, "b[0].x = 1;", "this is a part of the constant `p`" }, .{ .cannot_change, "x.x = 2;", "`x` is a part" } });
}

test "C9: a loop goes through the elements" {
    try expectSteps("fn show(n: int): void { } fn main(): void { let a = [1, 2]; for (x in a) { show(x); } }",
        \\fn main(): void
        \\b0: a = [1, 2]
        \\    array = name a
        \\    index = 0
        \\    goto b1
        \\b1: value = index < 2
        \\    if value goto b2 else b3
        \\b2: x = array[index]
        \\    call show(x)
        \\    index = next index
        \\    goto b1
        \\b3: return
        \\
        \\fn show(n: int): void
        \\b0: return
        \\
    );
    try expect("for (x in 5) { } for (x in \"a\") { } let m: ?int[1] = [1]; for (x in m) { } for (x in show(1)) { }", &.{
        .{ .wrong_operator, "5", "for (i in 0..5)" },
        .{ .wrong_operator, "\"a\"", "s[i]" },
        .{ .can_be_missing, "m", "" },
        .{ .wrong_operator, "show(1)", "" },
    });
}

test "M10, M19, V7m: whose an object in an array is" {
    try expect("let d = new D(1); let a = [d]; close(d); let p = P { }; let b = [p; 2]; b[0] = p; let e = [new D(1)]; close(e[0]); delete e[0]; let f: *D = e[0];", &.{
        .{ .not_kept, "d", "in an array" },
        .{ .not_kept, "p", "" },
        .{ .not_kept, "p", "" },
        .{ .not_yours, "e[0]", "" },
        .{ .not_yours, "e[0]", "" },
        .{ .not_yours, "e[0]", "" },
    });
    try expect("let a = [make(), make()]; let p = a[0]; a[1] = make(); show(p.x);", &.{.{ .ended_on_one_path, "p.x", "all elements of an array count as one" }});
    try expectRight("let a = [make(), make()]; let p = a[0]; a[1].x = 5; show(p.x); let d: (*D)[2] = [new D(1), new D(2)]; d[0] = new D(3);");
}

test "V7o: `[x; N]` with an `x` that can fail ends what it has made" {
    try expectSteps("exception E1Exception impl Exception { A, pub fn message(self: E1Exception): string { return \"\"; } } struct D { n: int, init(n: int) { self.n = n; } deinit() { } } fn may(): E1Exception!int { return 1; } fn all(): E1Exception!void { let a = [new D(try may()); 3]; } fn main(): E1Exception!void { try all(); }",
        \\fn main(): E1Exception!void
        \\b0: call all() or exception
        \\    if failed goto b1 else b2
        \\b1: note
        \\    fail
        \\b2: return
        \\
        \\fn E1Exception.message(self: E1Exception): string
        \\b0: result = ""
        \\    return
        \\
        \\fn all(): E1Exception!void
        \\b0: index = 0
        \\    goto b1
        \\b1: value = index < 3
        \\    if value goto b2 else b3
        \\b2: value#2 = call may() or exception
        \\    if failed goto b4 else b5
        \\b3: full a
        \\    end a
        \\    return
        \\b4: note
        \\    end first index of a
        \\    fail
        \\b5: object = new D
        \\    call D.init(name object, value#2)
        \\    a[index] = move object
        \\    index = next index
        \\    goto b1
        \\
        \\fn D.deinit(self: D): void
        \\b0: return
        \\
        \\fn may(): E1Exception!int
        \\b0: result = 1
        \\    return
        \\
        \\fn D.init(self: D, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
    );
}

test "Z5: a struct cannot lie in its own array" {
    try pipeline_tests.expectFaults("struct T { rows: T[2] } fn main(): void { }", &.{.{ .contains_itself, "rows", "(?*T)[..]" }});
}

test "S4: an array in a field begins with its elements" {
    try expectSteps("struct S { n: int[3], o: (?P)[2], init() { } } struct P { x: int } fn main(): void { let s = S(); }",
        \\fn main(): void
        \\b0: call S.init(name s)
        \\    return
        \\
        \\fn S.init(self: S): void
        \\b0: object = room self.n
        \\    object = [0; 3]
        \\    full self.n
        \\    object#2 = room self.o
        \\    index = 0
        \\    goto b1
        \\b1: value = index < 2
        \\    if value goto b2 else b3
        \\b2: set object#2[index] = undefined
        \\    index = next index
        \\    goto b1
        \\b3: full object#2
        \\    full self.o
        \\    return
        \\
    );
    try pipeline_tests.expectFaults(beside ++ "enum E { A, B } struct S { e: E[2], init() { } } struct R { d: D[2], init() { } } struct Q { p: P[2], r: (*D)[0], init() { } } fn main(): void { }", &.{
        .{ .field_not_set, "e", "" },
        .{ .field_not_set, "d", "" },
    });
}

test "E0311: two objects are not compared" {
    try expect("let p = make(); let q = make(); let b = p == q; let c = [1] != [2]; let e: ?P = undefined; let f = e == p; let g = e == undefined;", &.{
        .{ .no_equal, "p == q", "such as `p.x == q.x`" },
        .{ .no_equal, "[1] != [2]", "compare the elements" },
        .{ .no_equal, "e == p", "" },
    });
}

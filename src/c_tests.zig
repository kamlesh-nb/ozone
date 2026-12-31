//! Tests of section 13.3 of the specification: C functions in the middle form. They work like those in `pipeline_tests.zig`.
//!
//! The programs that are built and started, together with a C file, are in `tools/c_programs.py`.

const pipeline_tests = @import("pipeline_tests.zig");

const expectSteps = pipeline_tests.expectSteps;

test "Z10, FF2, Z14: a call of a C function is like every other one" {
    try expectSteps("extern(\"c\") fn printf(format: string, ...): int; extern(\"m\") fn twice(work: (int) -> int, n: int): int; fn next(n: int): int { return n + 1; } fn main(): int { printf(\"%d\", 5); return twice(next, 3); }",
        \\fn main(): int
        \\b0: call printf("%d", 5)
        \\    result = call twice(next, 3)
        \\    return
        \\
        \\extern("c") fn printf(format: string, ...): int
        \\
        \\fn next(n: int): int
        \\b0: result = n + 1
        \\    return
        \\
        \\extern("m") fn twice(work: ptr, n: int): int
        \\
    );
}

test "FF4, FF7: an address of an object, and an object at an address" {
    try expectSteps("struct P { n: int } extern(\"c\") fn find(p: ptr): ?ptr; fn main(): int { let p = P { n: 1 }; let a = find(p as ptr); if (a == undefined) return 0; let q = a as P; return q.n; }",
        \\fn main(): int
        \\b0: set p.n = 1
        \\    value = address of p
        \\    a = call find(value)
        \\    value#2 = has a
        \\    if value#2 goto b2 else b1
        \\b1: result = 0
        \\    return
        \\b2: value#3 = value a
        \\    q = object at value#3
        \\    result = q.n
        \\    return
        \\
        \\extern("c") fn find(p: ptr): ?ptr
        \\
    );
}

test "V6, FF7: what `as` refuses" {
    const wrong = [_][]const u8{ "p as P", "E.A as E", "there as ?int", "p as ptr as long" };
    inline for (wrong) |one| {
        const text = "struct P { n: int } enum E { A, B } fn main(): void { let p = P { n: 1 }; let there: ?int = 4; let a = " ++ one ++ "; }";
        try pipeline_tests.expectFaults(text, &.{.{ .cannot_convert, one, "" }});
    }
}

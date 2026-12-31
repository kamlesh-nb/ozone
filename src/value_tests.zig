//! Tests of `Equal`, `Order`, `Hash` and `Copy` (9.3): the steps behind an operator between two objects, and the messages.
//!
//! What finished programs print, and which values are equal, is in `tools/value_programs.py`.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const expectSteps = pipeline_tests.expectSteps;
const expect = pipeline_tests.expectFaults;

const point = "struct P impl Equal, Order { x: int, pub fn equals(self: P, o: P): bool { return self.x == o.x; } pub fn less(self: P, o: P): bool { return self.x < o.x; } }\n";
const generic = "fn same<T>(a: T, b: T): bool where T: Equal { return a == b; } fn low<T>(a: T, b: T): bool where T: Order { return a < b; } fn key<T>(a: T): ulong where T: Hash { return a.hash(); } fn twice<T>(a: T): void where T: Copy { let b = a.copy(); }\n";

test "N7, N7a: an operator between two objects calls their function" {
    try expectSteps(point ++ "fn f(a: P, b: P): bool { return a > b; } fn g(a: P, b: P): bool { return a != b; } fn main(): void { let p = P { x: 1 }; f(p, p); g(p, p); }",
        \\fn main(): void
        \\b0: set p.x = 1
        \\    call f(name p, name p)
        \\    call g(name p, name p)
        \\    return
        \\
        \\fn f(a: P, b: P): bool
        \\b0: result = call P.less(name b, name a)
        \\    return
        \\
        \\fn g(a: P, b: P): bool
        \\b0: value = call P.equals(name a, name b)
        \\    result = !value
        \\    return
        \\
        \\fn P.less(self: P, o: P): bool
        \\b0: value = self.x
        \\    value#2 = o.x
        \\    result = value < value#2
        \\    return
        \\
        \\fn P.equals(self: P, o: P): bool
        \\b0: value = self.x
        \\    value#2 = o.x
        \\    result = value == value#2
        \\    return
        \\
    );
}

test "N6: a value needs no function to be compared" {
    try expectSteps(generic ++ "fn main(): void { same(1, 2); 1.less(2); }",
        \\fn main(): void
        \\b0: call same<int>(1, 2)
        \\    value = 1 < 2
        \\    return
        \\
        \\fn same<int>(a: int, b: int): bool
        \\b0: result = a == b
        \\    return
        \\
    );
}

test "N7: without the trait, objects cannot be compared" {
    try expect("struct P { x: int } fn main(): void { let p = P { x: 1 }; let b = p == p; }", &.{.{ .no_equal, "p == p", "`struct P impl Equal`" }});
    try expect("struct P { pub fn equals(self: P, o: P): bool { return true; } } fn main(): void { let p = P { }; let b = p != p; }", &.{.{ .no_equal, "p != p", "`struct P impl Equal`" }});
    try expect("fn f<T>(a: T, b: T): bool { return a < b; } fn main(): void { }", &.{.{ .wrong_operator, "a < b", "`where T: Order`" }});
    try expect("fn f<T>(a: T, b: T): bool where T: Order { return a == b; } fn main(): void { }", &.{.{ .no_equal, "a == b", "`where T: Equal`" }});
    try expect(point ++ "fn f(a: ?P, b: P): bool { return a == b; } fn main(): void { }", &.{.{ .can_be_missing, "a", "check it first" }});
}

test "N6: what has none of the traits" {
    try expect("struct P impl Copy { x: int } fn main(): void { }", &.{.{ .no_traits, "Copy", "everything with a `copy()` has it" }});
    try expect(generic ++ "enum Light { red, green } fn main(): void { low(Light.red, Light.green); twice(true); }", &.{ .{ .not_implemented, "low(Light.red, Light.green)", "only `Equal` and `Hash`" }, .{ .not_implemented, "twice(true)", "only `Equal` and `Hash`" } });
    try expect(generic ++ "enum Place { At(p: ptr), None } fn main(): void { same(Place.None, Place.None); }", &.{.{ .not_implemented, "same(Place.None, Place.None)", "`p` is an address" }});
    try expect(generic ++ "struct File { deinit() { } } fn main(): void { twice(File { }); }", &.{.{ .not_implemented, "twice(File { })", "it has a `deinit`" }});
    try expect(generic ++ "exception XException impl Exception { A, fn message(self: XException): string { return \"a\"; } } fn main(): void { let e: XException = XException.A; same(e, e); }", &.{.{ .not_implemented, "same(e, e)", "an exception has none of these" }});
    // Where the struct is not known yet, the question waits (fault 83).
    try expect("struct C<T> where T: Copy { v: T, fn dup(self: C<T>): T { return self.v.copy(); } } fn f(c: C<File>): void { } fn main(): void { } struct File { deinit() { } }", &.{.{ .not_implemented, "C<File>", "it has a `deinit`" }});
    try expect("enum M<T> { None, Some(x: T), fn key(self: M<T>): ulong { return self.hash(); } fn is(self: M<T>, o: M<T>): bool where T: Equal { return self == o; } } fn main(): void { }", &.{.{ .no_such_member, "hash", "`where T: Hash`" }});
    try expect("enum E { a, fn hash(self: E): ulong { return 1; } } fn main(): void { }", &.{.{ .declared_twice, "hash", "has a function `hash` already" }});
}

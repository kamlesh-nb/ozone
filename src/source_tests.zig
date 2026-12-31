//! Tests of traits with type parameters (9.1, T9): the steps behind a call, and what follows from a `where`.
//!
//! What finished programs print is in `tools/source_programs.py`, together with the messages about wrong ones.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const expectSteps = pipeline_tests.expectSteps;
const expect = pipeline_tests.expectFaults;

const source =
    \\trait Source<T> { fn next(self: Self): ?T; }
    \\struct One impl Source<int> { n: int, pub fn next(self: One): ?int { return self.n; } }
    \\
;

test "T9: `T` follows from the trait, and the call goes straight to the function of the struct" {
    try expectSteps(source ++ "fn take<S, T>(from: S): ?T where S: Source<T> { return from.next(); } fn main(): void { let o = One { n: 1 }; take(o); }",
        \\fn main(): void
        \\b0: set o.n = 1
        \\    call take<One, int>(name o)
        \\    return
        \\
        \\fn take<One, int>(from: One): ?int
        \\b0: result = call One.next(name from)
        \\    return
        \\
        \\fn One.next(self: One): ?int
        \\b0: value = self.n
        \\    result = fit value
        \\    return
        \\
    );
}

test "T9: a trait with its types can stand behind a name" {
    try expectSteps(source ++ "fn use(from: Source<int>): void { from.next(); } fn main(): void { let o = One { n: 1 }; use(o); }",
        \\fn main(): void
        \\b0: set o.n = 1
        \\    object = name o
        \\    call use(name object)
        \\    return
        \\
        \\fn One.next(self: One): ?int
        \\b0: value = self.n
        \\    result = fit value
        \\    return
        \\
        \\fn use(from: Source<int>): void
        \\b0: call Source<int>.next(name from)
        \\    return
        \\
        \\fn Source<int>.next(self: Source<int>): ?int
        \\    function 0 of the table
        \\
    );
}

test "T9: a struct has a trait only once, and the message says which one it has" {
    try expect(source ++ "fn f<S>(s: S): void where S: Source<string> { } fn main(): void { f(One { n: 1 }); }", &.{.{ .not_implemented, "f(One { n: 1 })", "`One` does not have the trait `Source<string>`, which `f` needs" }});
    try expect(source ++ "struct A impl Source<int>, Source<string> { pub fn next(self: A): ?int { return 1; } } fn main(): void { }", &.{.{ .declared_twice, "Source<string>", "`Source` stands here twice" }});
}

test "N4a: without a body in the trait, a function only uses its `T`" {
    try expect("trait Sink<T> { fn put(self: Self, x: T): void; } struct K<T> impl Sink<T> { v: T, pub fn put(self: K<T>, x: T): void { self.v = x; } } fn main(): void { }", &.{.{ .not_as_in_trait, "put", "`put` keeps `x`, and without a body in the trait `Sink<T>` it can only use it" }});
}

test "fault 85: a function of a trait cannot have type parameters of its own yet" {
    try expect("trait R { fn a<A>(self: Self, x: A): A; } fn main(): void { }", &.{.{ .not_built, "A", "type parameters" }});
    try expect("trait R { fn a<A>(self: Self, x: A): A { return x; } } struct X impl R { } fn f<T>(x: T): void where T: R { } fn main(): void { }", &.{.{ .not_built, "A", "type parameters" }});
}

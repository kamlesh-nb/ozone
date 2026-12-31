//! Tests of 9.2 of the specification: functions, structs and enums with type parameters. They work like those in `pipeline_tests.zig`.
//!
//! The programs that are built and started are in `tools/generic_programs.py`, and `tools/every-value.py` puts every kind of value into a `T`.

const std = @import("std");
const pipeline = @import("pipeline.zig");
const verifier = @import("middle/verifier.zig");
const steps = @import("middle/steps.zig");
const pipeline_tests = @import("pipeline_tests.zig");
const expectSteps = pipeline_tests.expectSteps;

const box = "struct Box<T> { value: T }\n";

fn expect(comptime text: []const u8, wanted: []const pipeline_tests.Wanted) !void {
    try pipeline_tests.expectFaults(box ++ text, wanted);
}

/// The same for a program that is right.
fn expectRight(comptime text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    switch (try pipeline.checkFile(arena.allocator(), .{ .name = "main.oz", .text = box ++ text })) {
        .program => {},
        .faults => |faults| {
            for (faults) |fault| std.debug.print("{t}: {s}\n", .{ fault.number, fault.what });
            return error.Refused;
        },
        .broken => return error.Broken,
    }
}

test "N4: each type has a function of its own, and the same types share one" {
    try expectSteps("fn pick<T>(a: T, b: T): T { return b; } fn main(): int { pick(true, false); return pick(pick(1, 2), 3); }",
        \\fn main(): int
        \\b0: call pick<bool>(true, false)
        \\    value = call pick<int>(1, 2)
        \\    result = call pick<int>(value, 3)
        \\    return
        \\
        \\fn pick<bool>(a: bool, b: bool): bool
        \\b0: result = b
        \\    return
        \\
        \\fn pick<int>(a: int, b: int): int
        \\b0: result = b
        \\    return
        \\
    );
}

/// `keep` gets an object that `main` has made in a place of its own.
const taking = "struct R { n: int, deinit() { } }\n" ++ box ++
    "trait Q { fn q(self: Self): void; }\nfn ask<T>(x: T): void where T: Q { x.q(); }\n" ++
    "fn keep<T>(b: Box<T>, x: T): void { b.value = x; }\nfn main(): void { let b = Box<R> { value: R { n: 1 } }; keep(b, R { n: 2 }); }";

test "N4a: the caller makes the object, and the function moves it to its place" {
    try expectSteps(taking,
        \\fn main(): void
        \\b0: object = room b.value
        \\    set object.n = 1
        \\    full object
        \\    full b.value
        \\    set object#2.n = 2
        \\    full object#2
        \\    call keep<R>(name b, move object#2)
        \\    end b
        \\    return
        \\
        \\fn R.deinit(self: R): void
        \\b0: return
        \\
        \\fn keep<R>(b: Box<R>, x: R): void
        \\b0: b.value = move x, end old
        \\    return
        \\
    );
}

fn named(program: *steps.Program, name: []const u8) *steps.Function {
    for (program.functions) |*one| if (std.mem.eql(u8, one.name, name)) return @constCast(one);
    unreachable;
}

fn parameter(program: *steps.Program) *steps.Variable {
    return @constCast(&named(program, "keep<R>").variables[1]);
}

/// Ways to break the steps of a program with an object that a function keeps, each with the message that finds it. `verifier_tests.zig` looks here as well.
pub const breaks = [_]struct { []const u8, *const fn (*steps.Program) void }{
    .{ "a function keeps something that is no object of the caller", struct {
        fn f(program: *steps.Program) void {
            parameter(program).is_name = true;
        }
    }.f },
    .{ "a function keeps an object that nobody has given to it", struct {
        fn f(program: *steps.Program) void {
            for (named(program, "main").blocks) |block| for (block.steps) |*one| {
                if (one.kind != .call or one.kind.call.arguments.len != 2) continue;
                const last = &@constCast(one.kind.call.arguments)[1];
                if (last.* != .move) continue;
                const id = last.move;
                last.* = .{ .copy = id };
            };
        }
    }.f },
    .{ "a function of a type parameter is in the program", struct {
        fn f(program: *steps.Program) void {
            program.used = program.functions.len;
        }
    }.f },
    .{ "a parameter has an object of its own", struct {
        fn f(program: *steps.Program) void {
            parameter(program).is_taken = false;
        }
    }.f },
};

test "E0903: an object goes to a function that keeps it, and nowhere else" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const source: @import("source/files.zig").Source = .{ .name = "main.oz", .text = taking };
    const right = (try pipeline.checkFile(arena, source)).program.steps;
    try std.testing.expectEqual(null, try verifier.check(arena, right));
    for (breaks) |one| {
        var program = (try pipeline.checkFile(arena, source)).program.steps;
        errdefer std.debug.print("break: {s}\n", .{one[0]});
        one[1](&program);
        const fault = try verifier.check(arena, program) orelse return error.NotFound;
        try std.testing.expectEqualStrings(one[0], fault.what);
    }
}

test "N2, N3: a fault has one message where it is written, however many types use the code" {
    try expect("fn f<T>(x: T): int { return x.size; } fn main(): void { f(1); f(\"a\"); f(Box<int> { value: 1 }); }", &.{.{ .no_such_member, "size", "`where T: ..`" }});
    try expect("fn f<T>(x: T): bool { return x == x; } fn main(): void { f(1); }", &.{.{ .no_equal, "x == x", "every `T`" }});
    try expect("fn f<A, B>(a: A, b: B): A { return b; } fn main(): void { f(1, 2); }", &.{.{ .other_type, "b", "needs an `A`" }});
}

test "N1: a call finds its types, or says that they have to be written" {
    try expect("fn f<T>(): int { return 1; } fn main(): void { f(); }", &.{.{ .types_not_known, "f()", "`f<int>(..)`" }});
    try expect("fn f<T>(x: T): void { } fn main(): void { f<int, int>(1); Box { value: 1 }; }", &.{ .{ .wrong_number_of_types, "f<int, int>", "there are 2" }, .{ .wrong_number_of_types, "Box", "`Box<int>`" } });
    // A written number takes the type of its place, so the text decides.
    try expect("fn f<T>(a: T, b: T): void { } fn main(): void { f(1, \"a\"); }", &.{.{ .other_type, "1", "needs a `string`" }});
}

test "N4a: whether a function keeps an object decides what its caller has to do" {
    const functions = "struct R { n: int, deinit() { } } fn keep<T>(x: T): *Box<T> { return new Box<T> { value: x }; } fn use<T>(x: T): void { }\n";
    try expect(functions ++ "fn main(): void { let r = R { n: 1 }; use(r); delete keep(r); }", &.{.{ .not_kept, "r", "`keep`" }});
    try expect(functions ++ "fn main(): void { let r = new R { n: 1 }; use(r); }", &.{.{ .never_deleted, "r", "never deleted" }});
    // Also if it only hands it on to another one that keeps it, in whatever order they stand.
    try expect(functions ++ "fn main(): void { let r = R { n: 1 }; hand(r); } fn hand<T>(x: T): void { let b = keep(x); delete b; }", &.{.{ .not_kept, "r", "`hand`" }});
}

test "N4b to N4e: what a type parameter cannot do" {
    try expect("fn f<T>(b: Box<T>, x: T, ok: bool): void { if (ok) { b.value = x; } } fn main(): void { }", &.{.{ .kept_on_one_path, "b.value = x;", "`x` is kept on one path only" }});
    try expect("fn main(): void { let b = Box<?int> { value: 1 }; }", &.{.{ .not_for_parameter, "?int", "write `int`" }});
    try expect("fn f<T>(x: *T): void { } fn main(): void { }", &.{.{ .unknown_type, "*T", "`Box<*User>`" }});
    try expect("fn f<T>(x: T): void { f(Box<T> { value: x }); } fn main(): void { f(1); }", &.{.{ .endless_types, "f(Box<T> { value: x })", "larger type" }});
    try expect("enum M<T> { None, Some(x: T) } fn main(): void { let m = M<Box<int>>.None; }", &.{.{ .not_for_parameter, "Box<int>", "only carries values" }});
}

test "a method with a type parameter of its own can use it for its struct" {
    // Each copy would otherwise need one for another `A`.
    try expectSteps("struct S<T> { x: T, fn with<A>(self: S<T>, o: S<A>): int { return 1; } } fn main(): void { }", "fn main(): void\nb0: return\n");
    try expect("struct S<T> { fn f<T>(x: T): void { } } fn main(): void { }", &.{.{ .declared_twice, "T", "type parameter of `S`" }});
}

const with_named = "trait Named { fn name(self: Self): int; }\nstruct X impl Named { n: int, pub fn name(self: X): int { return self.n; } }\nstruct Door { open: bool }\n";

test "N3: a call on a `T` leads to the function of its type, and not through a table" {
    try expectSteps(with_named ++ "fn ask<T>(x: T): int where T: Named { return x.name(); } fn main(): void { ask(X { n: 1 }); }",
        \\fn main(): void
        \\b0: set object.n = 1
        \\    call ask<X>(name object)
        \\    return
        \\
        \\fn ask<X>(x: X): int
        \\b0: result = call X.name(name x)
        \\    return
        \\
        \\fn X.name(self: X): int
        \\b0: result = self.n
        \\    return
        \\
    );
}

test "N3: what a `where` says counts for its own function" {
    try expect(with_named ++ "fn f<T>(x: T): int { return x.name(); } fn main(): void { }", &.{.{ .no_such_member, "name", "`where T: ..`" }});
    try expect(with_named ++ "fn f<A, B>(a: A, b: B): int where A: Named { return b.name(); } fn main(): void { }", &.{.{ .no_such_member, "name", "every `B`" }});
    try expect(with_named ++ "fn g<T>(x: T): int where T: Named { return x.name(); } fn f<T>(x: T): int { return g(x); } fn main(): void { }", &.{.{ .not_implemented, "g(x)", "`where T: Named` here as well" }});
    try expect(with_named ++ "fn f<T>(x: T): void where T: Named { } fn main(): void { f(Door { open: true }); f(X { n: 1 }); }", &.{.{ .not_implemented, "f(Door { open: true })", "`struct Door impl Named`" }});
    try expect(with_named ++ "fn f<T>(x: T): void where U: Named, T: Door { } fn main(): void { }", &.{ .{ .unknown_type, "U", "no type parameter `U`" }, .{ .unknown_type, "Door", "not a trait" } });
}

test "N3a, N3b: a `where` at a struct is for all of it, and one at a method only for the method" {
    const cell = with_named ++ "struct Cell<T> { v: T, pub fn ask(self: Cell<T>): int where T: Named { return self.v.name(); } pub fn put(self: Cell<T>, x: T): void { self.v = x; } }\n";
    try expect(cell ++ "fn main(): void { let c = Cell<Door> { v: Door { open: true } }; c.put(Door { open: false }); c.ask(); }", &.{.{ .not_implemented, "c.ask()", "`Door` does not have the trait `Named`, which `ask` needs" }});
    // `boxed` knows nothing about its `T`, so there is a `Cell` of it without `ask`.
    try expectRight(cell ++ "fn boxed<T>(x: T): *Cell<T> { return new Cell<T> { v: x }; } fn main(): void { delete boxed(X { n: 1 }); }");
    try expect(with_named ++ "struct Best<T> where T: Named { top: T } fn main(): void { let b = Best<Door> { top: Door { open: true } }; }", &.{.{ .not_implemented, "Best<Door>", "which `Best` needs" }});
    // The `T` of an enum is a value.
    try expect(with_named ++ "enum M<T> { None, Some(x: T), fn ask(self: M<T>): int where T: Named { return 1; } } fn main(): void { M<int>.None.ask(); }", &.{.{ .not_implemented, "M<int>.None.ask()", "`int` does not have" }});
    // Without its function, the copy does not have the trait either.
    try expect(with_named ++ "struct W<T> impl Named { v: T, pub fn name(self: W<T>): int where T: Named { return self.v.name(); } } fn see(x: Named): void { } fn main(): void { see(W<X> { v: X { n: 1 } }); see(W<Door> { v: Door { open: true } }); }", &.{.{ .not_implemented, "W<Door> { v: Door { open: true } }", "`W<Door>` does not have" }});
}

test "T7, N4a: a new `T` lies in its place, and a `*Self` comes from `new`" {
    const again = "trait Again { fn again(self: Self): Self; } struct Y impl Again { pub fn again(self: Y): Y { return Y { }; } }\n";
    try expectRight(again ++ "fn f<T>(x: T): *Box<T> where T: Again { return new Box<T> { value: x.again() }; } fn main(): void { delete f(Y { }); }");
    try expect(again ++ "fn f<T>(x: T): *Box<T> where T: Again { let y = x.again(); return new Box<T> { value: y }; } fn main(): void { }", &.{.{ .not_yours, "y", "without a variable" }});
    try expect(again ++ "struct C<T> where T: Again { v: T } fn main(): void { let c = C<*Y> { v: new Y { } }; }", &.{.{ .not_implemented, "C<*Y>", "use `Y`" }});
    try expect("trait Gone { fn gone(self: *Self): void; } struct G impl Gone { pub fn gone(self: *G): void { delete self; } } fn f<T>(x: T): void where T: Gone { x.gone(); } fn main(): void { f(new G { }); f(G { }); }", &.{.{ .not_implemented, "f(G { })", "use `*G`" }});
}

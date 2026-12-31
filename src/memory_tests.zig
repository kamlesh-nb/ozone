//! Tests of chapter 4 of the specification: how objects are made, handed on and ended. They work like those in `pipeline_tests.zig`.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const expectError = std.testing.expectError;
const Wanted = pipeline_tests.Wanted;
const expectSteps = pipeline_tests.expectSteps;

const structs_of_tests =
    \\struct User { n: int, init(n: int) { self.n = n; } pub fn age(self: User): int { return self.n; } pub fn finish(self: *User): void { delete self; } }
    \\struct File { n: int, init(n: int) { self.n = n; } deinit() { show(self.n); } pub fn at(self: File): int { return self.n; } }
    \\struct Team { lead: *User, log: File, init(lead: *User) { self.lead = lead; self.log = File(1); } }
    \\fn show(n: int): void { } fn yes(): bool { return true; } fn look(u: User): void { } fn close(u: *User): void { delete u; } fn make(): *User { return new User(1); }
    \\
;

/// Checks functions beside those above.
fn expectFunctions(comptime text: []const u8, wanted: []const Wanted) !void {
    try pipeline_tests.expectFaults(structs_of_tests ++ text ++ "\nfn main(): void { }", wanted);
}

/// Checks statements in `main`.
fn expect(comptime text: []const u8, wanted: []const Wanted) !void {
    try pipeline_tests.expectFaults(structs_of_tests ++ "fn main(): void { " ++ text ++ " }", wanted);
}

fn expectRight(comptime text: []const u8) !void {
    try std.testing.expectError(error.Accepted, expect(text, &.{}));
}

test "S2, M1, M16: every end is a step, the last one first" {
    try expectSteps("struct F { n: int, init(n: int) { self.n = n; } deinit() { } } fn main(): int { let a = F(1); for (i in 0..3) { let b = F(i); if (i == 1) continue; if (i == 2) return b.n; let c = new F(4); delete c; } return F(5).n; }",
        \\fn main(): int
        \\b0: call F.init(name a, 1)
        \\    i = 0
        \\    goto b1
        \\b1: value = i < 3
        \\    if value goto b2 else b3
        \\b2: call F.init(name b, i)
        \\    value#2 = i == 1
        \\    if value#2 goto b4 else b5
        \\b3: call F.init(name object, 5)
        \\    result = object.n
        \\    end object
        \\    goto b9
        \\b4: end b
        \\    goto b6
        \\b5: value#3 = i == 2
        \\    if value#3 goto b7 else b8
        \\b6: i = next i
        \\    goto b1
        \\b7: result = b.n
        \\    end b
        \\    end a
        \\    return
        \\b8: c = new F
        \\    call F.init(name c, 4)
        \\    end c
        \\    drop c
        \\    end b
        \\    goto b6
        \\b9: end a
        \\    return
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
        \\fn F.deinit(self: F): void
        \\b0: return
        \\
    );
}

test "M17: a `defer` runs on every way out, the last one first" {
    try expectSteps("fn a(): void { } fn b(): void { } fn main(): void { defer a(); { defer b(); } if (one() > 0) { return; } defer b(); } fn one(): int { return 1; }",
        \\fn main(): void
        \\b0: call b()
        \\    value#2 = call one()
        \\    value = value#2 > 0
        \\    if value goto b1 else b2
        \\b1: call a()
        \\    return
        \\b2: call b()
        \\    call a()
        \\    return
        \\
        \\fn b(): void
        \\b0: return
        \\
        \\fn one(): int
        \\b0: result = 1
        \\    return
        \\
        \\fn a(): void
        \\b0: return
        \\
    );
}

test "M1a, M5b: what has no name ends early, and a new object is there before the old one ends" {
    try expectSteps("struct F { n: int, init(n: int) { self.n = n; } deinit() { } pub fn ok(self: F): bool { return true; } } fn main(): void { let a = F(1); if (F(2).ok() && F(3).ok()) { a = F(a.n); } }",
        \\fn main(): void
        \\b0: call F.init(name a, 1)
        \\    call F.init(name object, 2)
        \\    value = call F.ok(name object)
        \\    end object
        \\    if value goto b3 else b2
        \\b1: value#3 = a.n
        \\    call F.init(name object#3, value#3)
        \\    a = move object#3, end old
        \\    goto b2
        \\b2: end a
        \\    return
        \\b3: call F.init(name object#2, 3)
        \\    value#2 = call F.ok(name object#2)
        \\    end object#2
        \\    if value#2 goto b1 else b2
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
        \\fn F.deinit(self: F): void
        \\b0: return
        \\
        \\fn F.ok(self: F): bool
        \\b0: result = true
        \\    return
        \\
    );
}

test "M2, E0501: an object that is never deleted" {
    try expect("let u = new User(1); let v = make(); { let w = new User(2); }", &.{
        .{ .never_deleted, "u", "`defer delete u;`" },
        .{ .never_deleted, "v", "" },
        .{ .never_deleted, "w", "" },
    });
    try expect("let u = new User(1); if (yes()) return; delete u;", &.{.{ .never_deleted, "return;", "`u` is never deleted on this path" }});
    try expect("let u = new User(1); if (yes()) { delete u; }", &.{.{ .never_deleted, "u", "" }});
    try expect("while (yes()) { let u = new User(1); if (yes()) break; if (yes()) continue; delete u; }", &.{ .{ .never_deleted, "break;", "" }, .{ .never_deleted, "continue;", "" } });
    try expectFunctions("fn f(u: *User): void { look(u); }", &.{.{ .never_deleted, "u", "leave the `*` out" }});
    // Both are lost at the same place, and each has its message (fault 31).
    try expectFunctions("fn f(a: *User, b: *User): *User { let r: *User = if (yes()) a else b; return r; }", &.{ .{ .never_deleted, "return r;", "`b`" }, .{ .never_deleted, "return r;", "`a`" } });
    try expectFunctions("struct A { init() { } pub fn f(self: *A): void { } }", &.{.{ .never_deleted, "self", "" }});
    try expectRight("let u = new User(1); defer delete u; if (yes()) return; while (yes()) { let w = make(); close(w); }");
    // Nothing leads to the end of the function.
    try expectRight("let u = new User(1); while (true) { }");
}

test "M4, F8, E0502: a new object that nobody has" {
    try expect("new User(1); make(); look(new User(2)); let n = make().n; make().age(); let u: User = new User(3); let c = make().copy(); defer make();", &.{
        .{ .nobody_has_it, "new User(1)", "without `new`" },
        .{ .nobody_has_it, "make()", "put it into a variable" },
        .{ .nobody_has_it, "new User(2)", "" },
        .{ .nobody_has_it, "make()", "" },
        .{ .nobody_has_it, "make()", "" },
        .{ .nobody_has_it, "new User(3)", "" },
        .{ .nobody_has_it, "make()", "" },
        .{ .nobody_has_it, "make()", "" },
    });
    try expectRight("close(new User(1)); make().finish(); delete make(); close(if (yes()) make() else new User(2));");
}

test "M10, M14, E0503, E0504, E0510: an object that has ended" {
    try expect("let u = new User(1); close(u); show(u.n); look(u); u.n = 2; u.age(); close(u);", &.{
        .{ .no_longer_exists, "u.n", "`close(u)` in line 5 deleted it" },
        .{ .no_longer_exists, "look(u)", "`u` no longer exists here" },
        .{ .no_longer_exists, "u.n = 2;", "" },
        .{ .no_longer_exists, "u.age()", "" },
        .{ .no_longer_exists, "close(u)", "" },
    });
    try expect("let u = new User(1); delete u; delete u;", &.{.{ .deleted_twice, "delete u;", "`delete u` in line 5 deleted it" }});
    try expect("let u = new User(1); let t = Team(u); delete u;", &.{.{ .no_longer_exists, "delete u;", "`Team(u)` in line 5 handed it on" }});
    try expect("let u = new User(1); if (yes()) { close(u); } show(u.n); delete u;", &.{
        .{ .ended_on_one_path, "u.n", "not on every path" },
        .{ .ended_on_one_path, "delete u;", "may no longer exist" },
    });
    // The second round of a loop.
    try expect("let u = new User(1); while (yes()) { delete u; }", &.{ .{ .never_deleted, "u", "" }, .{ .ended_on_one_path, "delete u;", "" } });
    // A `defer` has steps on every way out, but one message.
    try expect("let u = new User(1); defer delete u; if (yes()) { delete u; return; } delete u;", &.{.{ .deleted_twice, "delete u", "" }});
    try expectFunctions("fn two(a: *User, b: *User): void { delete a; delete b; } fn f(u: *User): void { two(u, u); }", &.{.{ .no_longer_exists, "two(u, u)", "" }});
    try expectFunctions("fn f(u: *User): *User { defer delete u; return u; }", &.{.{ .no_longer_exists, "return u;", "`delete u` in line 5" }});
    try expectRight("let u = new User(1); let w: *User = u; let v = w; show(v.n); close(w); u = new User(2); delete u;");
}

test "E0506, M21, F10: an object that is not yours" {
    try expect("let p = User(1); delete p; let u = make(); let v = u; delete v; close(v); v.finish(); p.finish(); let t = Team(u); delete t.lead; close(t.lead); t.lead.finish(); let w: *User = t.lead;", &.{
        .{ .not_yours, "p", "made without `new`" },
        .{ .not_yours, "v", "only used here" },
        .{ .not_yours, "v", "cannot be handed on" },
        .{ .not_yours, "v", "" },
        .{ .not_yours, "p", "" },
        .{ .not_yours, "t.lead", "ends with it" },
        .{ .not_yours, "t.lead", "belongs to the object around it" },
        .{ .not_yours, "t.lead", "" },
        .{ .not_yours, "t.lead", "" },
    });
    try expectFunctions("struct A { u: *User, init() { self.u = new User(1); } deinit() { delete self.u; } } fn f(u: User): void { delete u; } fn g(n: int): void { delete n; }", &.{
        .{ .not_yours, "self.u", "remove the `delete`" },
        .{ .not_yours, "u", "as a `*User`" },
        .{ .other_type, "n", "this is an `int`" },
    });
    try expect("close(User(1)); close(1); let n: *int = 1; let m = new int(1);", &.{
        .{ .other_type, "User(1)", "write `new User(1)`" },
        .{ .other_type, "1", "needs a `*User`" },
        .{ .unknown_type, "*int", "belongs to an object" },
        .{ .unknown_type, "int", "not a struct" },
    });
}

test "M5a, M19, M1a, E0508, E0513: what a variable or a field can get" {
    try expect("let a = User(1); let b = a; b = User(2); a = b; b = a; b = Team(make()).lead; let s = Team(make()).log; let t = Team(make()); t.log = File(2); t.log = t.log; look(if (yes()) Team(make()).lead else a);", &.{
        .{ .not_kept, "User(2)", "`b` is only a name" },
        .{ .not_kept, "b", "write `b.copy()`" },
        .{ .ends_too_early, "Team(make()).lead", "`Team(make())` ends here" },
        .{ .ends_too_early, "Team(make()).log", "put it into a variable first" },
        .{ .not_kept, "t.log", "" },
        .{ .ends_too_early, "Team(make()).lead", "" },
    });
    try expectFunctions("fn f(): File { return Team(make()).log; }", &.{.{ .ends_too_early, "Team(make()).log", "" }});
    try expectFunctions("struct A { n: int, init() { self.n = 1; self = A(); } }", &.{.{ .cannot_change, "self", "made or ended here" }});
}

test "M23, E0511: a variable that still has an object" {
    try expect("let u = new User(1); u = new User(2); delete u;", &.{.{ .would_get_lost, "u = new User(2);", "write `delete u;`" }});
    try expect("let u = new User(1); if (yes()) { delete u; } u = make(); delete u;", &.{.{ .would_get_lost, "u = make();", "" }});
    try expectRight("let u = new User(1); let t = Team(u); t.lead = new User(2); u = new User(3); t.lead = u;");
}

test "M10a, C3b: naming hands on only where a `*` is wanted" {
    try expectRight("let u = make(); let w = make(); let v = if (yes()) u else w; show(v.n); delete u; delete w;");
    try expect("let u = make(); let v = if (yes()) u else make(); delete u;", &.{.{ .new_and_old, "if (yes()) u else make()", "write the type `*User`" }});
    try expect("let u = make(); let v: *User = if (yes()) u else make(); delete v; delete u;", &.{.{ .ended_on_one_path, "delete u;", "it was handed on in line 5" }});
}

test "M6, E0523: an object that cannot be copied" {
    try expect("let f = File(1); let g = f.copy(); let t = Team(make()); t.copy(); let c = User(1).copy();", &.{
        .{ .no_copy, "copy", "it has a `deinit`" },
        .{ .no_copy, "copy", "its field `lead` is a `*User`" },
    });
    try expectFunctions("struct A { f: File, init() { self.f = File(1); } } struct B { f: File, init(n: int) { self.f = File(n); } pub fn copy(self: B): B { return B(self.f.n); } } fn f(a: A, b: B): void { a.copy(); b.copy(); }", &.{.{ .no_copy, "copy", "`f` cannot be copied" }});
}

test "S7: one `deinit`" {
    try expectFunctions("struct A { deinit() { } deinit() { } }", &.{.{ .declared_twice, "deinit", "" }});
}

const parts_of_tests =
    \\struct P { x: int, init(x: int) { self.x = x; } pub fn me(self: P): P { return self; } }
    \\struct T { a: P, b: *P, init() { self.a = P(1); self.b = new P(2); } pub fn first(self: T): P { return self.a; } pub fn reset(self: T): void { self.b = new P(9); } }
    \\fn move(p: P): void { p.x += 1; } fn both(t: T, p: P): int { t.reset(); return p.x; }
    \\
;

/// Checks statements in a function that gets a `t: T`, with the structs above.
fn expectParts(comptime text: []const u8, wanted: []const Wanted) !void {
    try expectFunctions(parts_of_tests ++ "fn test1(t: T, yes: bool): void { " ++ text ++ " }", wanted);
}

test "M12, E0513: a function gives a part of an argument" {
    try expectSteps("struct P { x: int } struct T { a: P } fn main(): int { let t = T { a: P { x: 1 } }; let p = first(t); return p.x; } fn first(t: T): P { let a = t.a; return a; }",
        \\fn main(): int
        \\b0: object = room t.a
        \\    set object.x = 1
        \\    full t.a
        \\    p = call first(name t)
        \\    result = p.x
        \\    return
        \\
        \\fn first(t: T): P
        \\b0: a = name t.a
        \\    result = name a
        \\    return
        \\
    );
    try expectFunctions(parts_of_tests ++ "fn f(): P { let t = T(); return t.first(); }", &.{.{ .ends_too_early, "t.first()", ".copy()" }});
    try expectFunctions(parts_of_tests ++ "fn f(p: P = T().first()): void { }", &.{.{ .ends_too_early, "T().first()", ".copy()" }});
    try expectParts("let p = T().first(); p.x = 1;", &.{.{ .ends_too_early, "p.x = 1;", "without a name" }});
}

test "M12b, E0515: new on one path and a part on another" {
    try expectFunctions(parts_of_tests ++ "fn f(t: T, n: int): P { if (n > 1) return P(1); if (n > 2) return t.a; return t.a; } fn g(t: T): P { return f(t, 1); }", &.{.{ .new_and_old, "t.a", ".copy()" }});
    // A circle of functions has one answer.
    try expectError(error.Accepted, expectFunctions(parts_of_tests ++ "fn f(t: T, n: int): P { if (n > 1) return g(t, n); return t.a; } fn g(t: T, n: int): P { let p = f(t, n - 1); return p.me(); }", &.{}));
}

test "M13, M13b, M23: names of an object that has ended" {
    try expectParts("let b = t.b; t.b = new P(3); b.x = 1;", &.{.{ .no_longer_exists, "b.x = 1;", "`t.b`" }});
    try expectParts("let b = t.b; t.reset(); b.x = 1;", &.{.{ .no_longer_exists, "b.x = 1;", "`t.reset()`" }});
    try expectParts("let b = t.b.me(); if (yes) t.reset(); b.x = 1;", &.{.{ .ended_on_one_path, "b.x = 1;", "not on every path" }});
    try expectParts("let b = t.a; { let o = P(1); b = o; } b.x = 1;", &.{.{ .ends_too_early, "b.x = 1;", "`o`" }});
    try expectParts("let u = new P(1); let v = u; delete u; v.x = 1;", &.{.{ .no_longer_exists, "v.x = 1;", "deleted it" }});
    // Another part of the same object, and a name that nobody uses any more.
    try expectError(error.Accepted, expectParts("let a = t.a; let b = t.b; t.reset(); a.x = 1; b = t.b; b.x = 2;", &.{}));
}

test "M13a, E0507: a call that gets an object twice" {
    try expectParts("both(t, t.b);", &.{.{ .still_in_use, "both(t, t.b)", "a copy" }});
    try expectError(error.Accepted, expectParts("both(t, t.a);", &.{}));
}

test "V11a: a `const` under other names" {
    try expectParts("const p = P(1); let q = p; q.x = 2; move(p); q.me().x = 3;", &.{
        .{ .cannot_change, "q.x = 2;", "`let`" },
        .{ .cannot_change, "move(p)", "`let`" },
        .{ .cannot_change, "q.me().x = 3;", "`let`" },
    });
    // The statements of the sample (fault 32).
    try expectError(error.Accepted, expectParts("const p = P(1); let q = p; let other = P(5); q = other; q.x = 6; let r = p.copy(); move(r);", &.{}));
}

test "S6b, E0704: a second object in a field that has one on some paths only" {
    try expectFunctions("struct S { f: File, init(a: bool) { if (a) { self.f = File(1); } self.f = File(2); } }", &.{.{ .field_too_early, "self.f = File(2);", "`else`" }});
}

//! Tests of section 7.1 of the specification: values that can be missing. They work like those in `pipeline_tests.zig`.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const Wanted = pipeline_tests.Wanted;
const expectSteps = pipeline_tests.expectSteps;

const beside =
    \\struct S { age: ?int, init(age: ?int) { self.age = age; } pub fn reset(self: S): void { self.age = undefined; } }
    \\fn find(n: int): ?int { return if (n > 0) n else undefined; } fn asked(): ?bool { return true; } fn show(n: int): void { }
    \\fn wipe(s: S): void { let same = s; same.reset(); }
    \\
;

/// Checks statements in a function, with a variable `a` and an object `s`.
fn expect(comptime text: []const u8, wanted: []const Wanted) !void {
    try pipeline_tests.expectFaults(beside ++ "fn main(): void { let a = find(1); let s = S(2); " ++ text ++ " }", wanted);
}

fn expectRight(comptime text: []const u8) !void {
    try std.testing.expectError(error.Accepted, expect(text, &.{}));
}

test "O1, C2: a `?int` is two values, and a check is a question for the second one" {
    try expectSteps("fn main(): int { let a: ?int = 5; if (a != undefined) a += 1; return a ?? 7; }",
        \\fn main(): int
        \\b0: a = 5
        \\    value = has a
        \\    if value goto b1 else b2
        \\b1: value#3 = value a
        \\    value#2 = value#3 + 1
        \\    a = fit value#2
        \\    goto b2
        \\b2: value#4 = has a
        \\    if value#4 goto b3 else b4
        \\b3: result = value a
        \\    goto b5
        \\b4: result = 7
        \\    goto b5
        \\b5: return
        \\
    );
}

test "E0401: `+=` says only once that its left side can be missing" {
    const object = "struct A { n: int, s: string } struct B { a: ?*A, init() { } } fn main(): void { let b = B(); ";
    try pipeline_tests.expectFaults(object ++ "b.a.n += 1; }", &.{.{ .can_be_missing, "b.a", "b.a != undefined" }});
    try pipeline_tests.expectFaults(object ++ "b.a.s += \"x\"; }", &.{.{ .can_be_missing, "b.a", "b.a != undefined" }});
    try pipeline_tests.expectFaults(object ++ "b.zz += 1; }", &.{.{ .no_such_member, "zz", "" }});
    // What is wrong on the right side is still said.
    try pipeline_tests.expectFaults(object ++ "b.a.n += b.a.n; }", &.{ .{ .can_be_missing, "b.a", "" }, .{ .can_be_missing, "b.a", "" } });
}

test "O1, O2a, E0401: a value that can be missing where one is needed" {
    try expect("show(a);", &.{.{ .can_be_missing, "a", "a != undefined" }});
    try expect("let b = a + 1;", &.{.{ .can_be_missing, "a", "a ?? .." }});
    try expect("if (a == 3) { }", &.{.{ .can_be_missing, "a", "a ?? .." }});
    try expect("if (asked()) { }", &.{.{ .can_be_missing, "asked()", "put it into a variable" }});
    try expect("if (!asked() && asked()) { }", &.{ .{ .can_be_missing, "asked()", "" }, .{ .can_be_missing, "asked()", "" } });
    try expect("for (i in 0..a) { } switch (a) { default: { } } let b = -a; let c = a as long;", &.{ .{ .can_be_missing, "a", "" }, .{ .can_be_missing, "a", "" }, .{ .can_be_missing, "a", "" }, .{ .can_be_missing, "a", "" } });
    try expect("let n: int = undefined;", &.{.{ .other_type, "undefined", "`int`" }});
    try expect("let b = undefined;", &.{.{ .type_not_known, "undefined", "?int" }});
}

test "O2, E0304, E0310: a question for something that is always there" {
    try expect("let n = 0; if (n == undefined) { }", &.{.{ .always_the_same, "n == undefined", "always has a value" }});
    try expect("let n = 0; let m = n ?? 1;", &.{.{ .other_type, "n", "remove the `??`" }});
    try expect("while (let n = 5) { }", &.{.{ .other_type, "5", "`?`" }});
}

test "O3, E0405: the value behind a `??`" {
    try expect("let n = a ?? 1.5;", &.{.{ .other_fallback, "1.5", "convert" }});
    try expect("let n = a ?? true;", &.{.{ .other_fallback, "true", "convert" }});
    try expectRight("let n: int = a ?? find(2) ?? 0; let m: long = a ?? 3; let k: ?byte = 200; let b = k ?? 7;");
    try expectRight("for (i in 0..3) { show(find(i) ?? continue); show(find(i) ?? break); } show(a ?? return);");
}

test "O5a: what counts as a check, and for how long" {
    try expectRight("if (a != undefined && a > 1) show(a); if (a == undefined || a < 1) return; show(a);");
    try expectRight("if (!(a == undefined)) show(a); let n = if (undefined != a) a else 0; let ok = a == undefined || a > 1;");
    try expectRight("if (a == undefined) return; a = 5; show(a); while (a > 0) { a = find(a - 1); if (a == undefined) break; }");
    try expectRight("if (a == undefined) { a = 2; } while (a == undefined) { a = find(2); } show(a);");
    try expect("if (a == undefined && a > 1) { }", &.{.{ .can_be_missing, "a", "" }});
    try expect("if (a != undefined) { } show(a);", &.{.{ .can_be_missing, "a", "" }});
    try expect("if (a == undefined) return; a = find(2); show(a);", &.{.{ .can_be_missing, "a", "" }});
    try expect("let n = if (a == undefined) 2 else 7; a = 5; show(a);", &.{.{ .can_be_missing, "a", "a != undefined" }});
    // The second round begins without the check, also in a loop in a loop.
    try expect("if (a == undefined) return; for (i in 0..3) { for (k in 0..3) { show(a); } a = find(i); }", &.{.{ .can_be_missing, "a", "" }});
    // A `defer` stands behind the check and runs behind the change.
    try expect("if (a == undefined) return; defer show(a); a = undefined;", &.{.{ .can_be_missing, "a", "`a = undefined`" }});
}

test "O5: the check of a field ends when its object could change" {
    try expectRight("if (s.age != undefined) { s.age += 1; show(s.age); }");
    try expectRight("if (s.age != undefined) { s.reset(); let now = s.age; if (now == undefined) return; }");
    try expect("if (s.age != undefined) { wipe(s); show(s.age); }", &.{.{ .can_be_missing, "s.age", "" }});
    try expect("if (s.age != undefined) { s = S(1); show(s.age); }", &.{.{ .can_be_missing, "s.age", "" }});
    // The checker does not know that both names mean the same object, but the steps show it.
    try expect("let t = s; if (s.age != undefined) { wipe(t); show(s.age); }", &.{.{ .can_be_missing, "s.age", "`wipe(t)`" }});
    try expect("let t = s; if (s.age != undefined) { t.age = undefined; show(s.age); }", &.{.{ .can_be_missing, "s.age", "`t.age = undefined`" }});
    try expectRight("let t = s; if (s.age != undefined) { t.reset(); let now: ?int = s.age; a = s.age; }");
    try expectRight("let t = S(3); if (s.age != undefined) { wipe(t); t.age = undefined; show(s.age); }");
}

test "O5a: a `defer` ends a check behind its block" {
    try expectRight("if (a == undefined) return; for (i in 0..3) { let b: ?int = a; defer a = undefined; if (i == 1) continue; }");
    try expect("if (a == undefined) return; { defer a = undefined; show(a); } show(a);", &.{.{ .can_be_missing, "a", "a != undefined" }});
    try expect("if (a == undefined) return; while (true) { defer a = undefined; if (a > 1) break; return; } show(a);", &.{.{ .can_be_missing, "a", "a != undefined" }});
}

test "O5: a part that a function gives back" {
    const parts = beside ++ "struct T { s: S, k: ?int, init() { self.s = S(1); } pub fn part(self: T): S { return self.s; } }\n";
    try std.testing.expectError(error.Accepted, pipeline_tests.expectFaults(parts ++ "fn main(): void { let t = T(); if (t.k != undefined) { t.part().reset(); show(t.k); } }", &.{}));
    try pipeline_tests.expectFaults(parts ++ "fn main(): void { let t = T(); if (t.s.age != undefined) { t.part().reset(); show(t.s.age); } }", &.{.{ .can_be_missing, "t.s.age", "t.s.age ??" }});
}

test "O5: two arguments can be the same object" {
    try pipeline_tests.expectFaults(beside ++ "fn both(s: S, t: S): void { if (s.age != undefined) { t.reset(); show(s.age); } } fn main(): void { }", &.{.{ .can_be_missing, "s.age", "`t.reset()`" }});
}

const objects =
    \\struct F { n: int, k: ?int, init(n: int) { self.n = n; } deinit() { } pub fn may(self: F): ?F { return self; } pub fn eat(self: *F): void { delete self; } }
    \\struct S { u: ?*F, f: ?F, o: F, init() { self.o = F(9); } pub fn wipe(self: S): void { self.u = undefined; } }
    \\fn find(n: int): ?*F { return if (n > 0) new F(n) else undefined; } fn maybe(n: int): ?F { return if (n > 0) F(n) else undefined; }
    \\fn look(f: ?F): int { return f?.n ?? 0; } fn give(f: ?*F): void { if (f != undefined) delete f; }
    \\
;

/// Checks statements with an object `s` whose fields can be missing.
fn expectWith(comptime text: []const u8, wanted: []const Wanted) !void {
    try pipeline_tests.expectFaults(objects ++ "fn main(): void { let s = S(); " ++ text ++ " }", wanted);
}

fn expectRightWith(comptime text: []const u8) !void {
    try std.testing.expectError(error.Accepted, expectWith(text, &.{}));
}

test "O4, M18a: a list is built, walked through and ended" {
    try expectSteps("struct N { next: ?*N, init() { } } fn main(): void { let n = new N(); n.next = new N(); let at = n.next; while (at != undefined) at = at.next; delete n; }",
        \\fn main(): void
        \\b0: n = new N
        \\    call N.init(name n)
        \\    object = new N
        \\    call N.init(name object)
        \\    n.next = move object, end old
        \\    at = name n.next
        \\    goto b1
        \\b1: value = has at
        \\    if value goto b2 else b3
        \\b2: at = name at.next
        \\    goto b1
        \\b3: end n
        \\    drop n
        \\    return
        \\
        \\fn N.init(self: N): void
        \\b0: set self.next = undefined
        \\    return
        \\
    );
}

test "O4a: a chain is skipped as a whole, and what it made in front of the first `?.` lives on" {
    try expectSteps("struct F { n: int, init(n: int) { self.n = n; } } fn make(): ?F { return F(1); } fn main(): void { let n = make()?.n; }",
        \\fn main(): void
        \\b0: object = call make()
        \\    value#2 = has object
        \\    if value#2 goto b3 else b1
        \\b1: n = undefined
        \\    goto b2
        \\b2: return
        \\b3: value = object.n
        \\    n = fit value
        \\    goto b2
        \\
        \\fn make(): ?F
        \\b0: object = room result
        \\    call F.init(name object, 1)
        \\    full result
        \\    return
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
    );
    try expectRightWith("if (maybe(1)?.may() != undefined) { } let n = look(maybe(1)?.may() ?? s.o); s.f?.may()?.may();");
    try expectWith("let n = s.f?.n + 1;", &.{.{ .can_be_missing, "s.f?.n", "" }});
    try expectWith("s.f?.n = 1;", &.{.{ .can_be_missing, "s.f?.n", "write `.`" }});
    try expectWith("let n = s.o?.n;", &.{.{ .other_type, "s.o", "write `.`" }});
    try expectWith("let n = F?.n;", &.{.{ .other_type, "F", "write `.`" }});
    try expectWith("let n = F?.may();", &.{.{ .other_type, "F", "write `.`" }});
    try expectWith("let m = maybe(3)?.may(); look(m);", &.{.{ .ends_too_early, "look(m)", "into a variable" }});
}

test "O3a, E0515, E0405: both sides of a `??` with objects" {
    try expectRightWith("let a = maybe(1) ?? F(2); let b = s.f ?? s.o; let c = s.u ?? s.o; let d: *F = find(1) ?? new F(2); delete d;");
    try expectWith("let a = s.f ?? F(1);", &.{.{ .new_and_old, "F(1)", ".copy()" }});
    try expectWith("let a = maybe(1) ?? S();", &.{.{ .other_fallback, "S()", "same type" }});
    try expectWith("let a: *F = s.u ?? new F(1); delete a;", &.{.{ .not_yours, "s.u", "" }});
}

test "O7: a `?*User` is deleted wherever there can be one" {
    try expectRightWith("let u = find(1); if (u == undefined) return; delete u;");
    try expectRightWith("let u = find(1); if (u != undefined) delete u; u = find(2); s.u = u; let v: ?*F = undefined; v = find(3); v?.eat();");
    try expectWith("let u = find(1);", &.{.{ .never_deleted, "u", "if (u != undefined) delete u;" }});
    try expectWith("let u = find(1); u = undefined; give(u);", &.{.{ .would_get_lost, "u = undefined;", "if (u != undefined) delete u;" }});
    try expectWith("let u = find(1); delete u;", &.{.{ .can_be_missing, "u", "u != undefined" }});
    try expectWith("find(1);", &.{.{ .nobody_has_it, "find(1)", "" }});
    try expectWith("while (let u = find(1)) { }", &.{.{ .never_deleted, "u", "" }});
}

test "O8: a name that begins with nothing" {
    try expectRightWith("let a: ?F = undefined; look(a); a = s.o; look(a); a = undefined; if (a == undefined) a = s.f; look(a);");
    try expectWith("let a: ?F = undefined; { let b = F(1); a = b; } look(a);", &.{.{ .ends_too_early, "look(a)", "`b`" }});
    try expectWith("let a: ?F = undefined; a = F(1);", &.{.{ .not_kept, "F(1)", "?*F" }});
}

test "O5: an object is checked, and goes away under another name" {
    try expectRightWith("let t = s; if (s.u != undefined) { let n = s.u.n; t.f = undefined; n = s.u.n; s.u = new F(2); n = s.u.n; }");
    try expectWith("let t = s; if (s.u != undefined) { t.wipe(); let n = s.u.n; }", &.{.{ .can_be_missing, "s.u.n", "`t.wipe()`" }});
    try expectWith("let u = s.u; s.wipe(); look(u);", &.{.{ .no_longer_exists, "look(u)", "`s.u`" }});
}

test "O6, C5: other forms" {
    try pipeline_tests.expectFaults("fn main(): void { let a: ?void = undefined; }", &.{.{ .unknown_type, "?void", "" }});
    try expectRight("let n = 0; while (let x = find(3 - n)) { x += 1; n += x; }");
}

test "O3, M1: what a `??` leaves behind when it leaves" {
    // The memory of the `new` comes only when the argument is known, and the user that is made already ends on both ways.
    try expectSteps("struct F { n: int, init(n: int) { self.n = n; } } fn eat(f: *F, g: *F): void { delete f; delete g; } fn main(): void { let a: ?int = 1; eat(new F(1), new F(a ?? return)); }",
        \\fn main(): void
        \\b0: a = 1
        \\    object = new F
        \\    call F.init(name object, 1)
        \\    value#2 = has a
        \\    if value#2 goto b1 else b2
        \\b1: value = value a
        \\    goto b3
        \\b2: end object
        \\    return
        \\b3: object#2 = new F
        \\    call F.init(name object#2, value)
        \\    call eat(move object, move object#2)
        \\    return
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
        \\fn eat(f: *F, g: *F): void
        \\b0: end f
        \\    end g
        \\    drop g
        \\    drop f
        \\    return
        \\
    );
}

test "O3, M12: a `return` behind `??` counts when a function is looked at in advance" {
    // The only other result is new, so both cannot stand in one function (fault 37).
    try pipeline_tests.expectFaults(objects ++ "fn pick(s: S, n: ?int): F { let k = n ?? return s.o; return F(k); } fn main(): void { }", &.{.{ .new_and_old, "F(k)", "" }});
    try std.testing.expectError(error.Accepted, pipeline_tests.expectFaults(objects ++ "fn pick(s: S, n: ?int): F { while (true) { look(maybe(n ?? return s.o)); } } fn main(): void { let s = S(); let o = pick(s, undefined); o.n = 3; }", &.{}));
}

test "O4, M6: a chain that makes a new object" {
    try expectSteps("struct P { x: int } fn main(): void { let a: ?P = P { x: 1 }; let b = a?.copy(); }",
        \\fn main(): void
        \\b0: object = room a
        \\    set object.x = 1
        \\    full a
        \\    value = has a
        \\    if value goto b3 else b1
        \\b1: b = undefined
        \\    goto b2
        \\b2: return
        \\b3: object#2 = copy a
        \\    b = move object#2
        \\    goto b2
        \\
    );
}

test "O3, C3a: an `if` with written values behind a `??`" {
    try expectRight("let b: ?byte = undefined; let y = b == undefined; let c: byte = b ?? (if (y) 1 else 2); let w: ?str = undefined; let t: str = w ?? (if (y) \"a\" else if (c > 1) \"b\" else \"c\"); let d: ?double = 1; let e: double = d ?? if (y) 1 else 2.5;");
    try expect("let b: ?byte = undefined; let y = b == undefined; let c = b ?? (if (y) 1 else 300);", &.{.{ .other_fallback, "(if (y) 1 else 300)", "is a `byte`" }});
}

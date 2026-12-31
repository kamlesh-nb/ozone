//! Tests of section 7.2 and chapter 8 of the specification: exceptions, and the cases of enums. They work like those in `pipeline_tests.zig`.
//!
//! The programs that are built and started are in `tools/exception_programs.py`.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const Wanted = pipeline_tests.Wanted;
const expectSteps = pipeline_tests.expectSteps;

const beside =
    \\struct F { n: int, init(n: int) { self.n = n; } deinit() { } }
    \\exception AException impl Exception { Red, Few(left: int, far: long), pub fn message(self: AException): string { return "a"; } }
    \\exception BException impl Exception { Full, pub fn message(self: BException): string { return "b"; } }
    \\enum Light { Red, Green } enum Shape { Dot, Rect(w: int, h: int) }
    \\fn fail(n: int): AException!int { if (n == 0) return AException.Red; return n; }
    \\fn check(n: int): AException!void { if (n == 0) return AException.Red; }
    \\fn make(n: int): AException!*F { if (n == 0) return AException.Red; return new F(n); }
    \\fn show(n: int): void { }
    \\fn other(): BException!void { }
    \\
;

/// Checks statements in a function that can give an `AException`.
fn expect(comptime text: []const u8, wanted: []const Wanted) !void {
    try pipeline_tests.expectFaults(beside ++ "fn go(n: int): AException!void { " ++ text ++ " } fn main(): void { }", wanted);
}

fn expectRight(comptime text: []const u8) !void {
    try std.testing.expectError(error.Accepted, expect(text, &.{}));
}

const small = "exception AException impl Exception { Red, Few(left: int), pub fn message(self: AException): string { return \"a\"; } } ";

test "R2, R3: a call that can fail has two ways behind it" {
    try expectSteps(small ++ "fn main(): int { return twice(3) catch 9; } fn twice(n: int): AException!int { let a = try half(n); return a * 2; } fn half(n: int): AException!int { if (n == 1) return AException.Few(n); return n; }",
        \\fn main(): int
        \\b0: result = call twice(3) or exception
        \\    if failed goto b3 else b4
        \\b1: result = 9
        \\    goto b2
        \\b2: return
        \\b3: goto b1
        \\b4: goto b2
        \\
        \\fn twice(n: int): AException!int
        \\b0: value = call half(n) or exception
        \\    if failed goto b1 else b2
        \\b1: fail
        \\b2: a = value
        \\    result = a * 2
        \\    return
        \\
        \\fn half(n: int): AException!int
        \\b0: value = n == 1
        \\    if value goto b1 else b2
        \\b1: exception = AException.Few(n)
        \\    fail
        \\b2: result = n
        \\    return
        \\
    );
}

test "M16, M17: what ends if there is an exception" {
    try expectSteps(small ++ "struct F { n: int, init(n: int) { self.n = n; } } fn main(): void { let f = make(3) catch return; delete f; } fn make(n: int): AException!*F { let f = new F(n); errdefer delete f; try check(n); return f; } fn check(n: int): AException!void { if (n == 1) return AException.Red; }",
        \\fn main(): void
        \\b0: f = call make(3) or exception
        \\    if failed goto b3 else b4
        \\b1: return
        \\b2: end f
        \\    drop f
        \\    return
        \\b3: goto b1
        \\b4: goto b2
        \\
        \\fn make(n: int): AException!*F
        \\b0: f = new F
        \\    call F.init(name f, n)
        \\    call check(n) or exception
        \\    if failed goto b1 else b2
        \\b1: end f
        \\    drop f
        \\    fail
        \\b2: result = move f
        \\    return
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
        \\fn check(n: int): AException!void
        \\b0: value = n == 1
        \\    if value goto b1 else b2
        \\b1: exception = AException.Red
        \\    fail
        \\b2: return
        \\
    );
}

test "G3, G4: a `switch` over all cases asks nothing for the last one" {
    try expectSteps("enum Shape { Dot, Rect(w: int, h: int) } fn main(): int { return area(Shape.Rect(2, 3)); } fn area(s: Shape): int { switch (s) { case Shape.Dot: { return 0; } case Shape.Rect(w, h): { return w * h; } } }",
        \\fn main(): int
        \\b0: value = Shape.Rect(2, 3)
        \\    result = call area(value)
        \\    return
        \\
        \\fn area(s: Shape): int
        \\b0: case = case of s
        \\    case case of 0 goto b1, 1 goto b2, else b2
        \\b1: result = 0
        \\    return
        \\b2: w = s.Rect.w
        \\    h = s.Rect.h
        \\    result = w * h
        \\    return
        \\
    );
}

test "E0402, E0403, R5: nobody can overlook an exception" {
    try expect("let a = fail(n);", &.{.{ .can_fail, "fail(n)", "write `try fail(n)`, or `fail(n) catch ..`" }});
    try expect("check(n);", &.{.{ .exception_lost, "check(n)", "an `AException` would get lost here" }});
    try expect("check(n);", &.{.{ .exception_lost, "check(n)", "write `try check(n)`" }});
    try expect("show(fail(n));", &.{.{ .can_fail, "fail(n)", "" }});
    try expect("return check(n);", &.{.{ .can_fail, "check(n)", "" }});
    // `try` would not help here.
    try pipeline_tests.expectFaults(beside ++ "fn main(): void { let a = fail(1); }", &.{.{ .can_fail, "fail(1)", "write `fail(1) catch ..`" }});
    try expectRight("let a = try fail(try fail(n)); try check(a); check(n) catch return; fail(n) catch 0;");
}

test "E0404, R3, R3a: where `try` cannot pass an exception on" {
    try pipeline_tests.expectFaults(beside ++ "fn f(): int { return try fail(1); } fn main(): void { }", &.{.{ .other_exception, "try fail(1)", "`AException!int`" }});
    try pipeline_tests.expectFaults(beside ++ "fn f(): BException!int { return try fail(1); } fn main(): void { }", &.{.{ .other_exception, "try fail(1)", "fail(1) catch (e) return BException.Case(..)" }});
    try expect("defer try check(n);", &.{.{ .other_exception, "try check(n)", "write `check(n) catch ..`" }});
}

test "E0114, R3b: a `defer` cannot leave (fault 41)" {
    try expect("defer check(n) catch return;", &.{.{ .misplaced_leave, "return", "in a `defer`" }});
    try expect("errdefer check(n) catch return; try check(n);", &.{.{ .misplaced_leave, "return", "in a `defer`" }});
    try expect("let a: ?int = n; let x = 1; for (i in 0..3) { defer x = a ?? break; defer x = a ?? continue; } defer x = a ?? return;", &.{ .{ .misplaced_leave, "break", "`break`" }, .{ .misplaced_leave, "continue", "`continue`" }, .{ .misplaced_leave, "return", "`return`" } });
}

test "E0405, E0406, R4: what stands behind a `catch`" {
    try expect("let a = fail(n) catch true;", &.{.{ .other_fallback, "true", "in front of `catch`" }});
    try expect("check(n) catch 5;", &.{.{ .other_fallback, "5", "gives nothing" }});
    try expect("let a = n catch 5;", &.{.{ .cannot_fail, "n", "remove the `catch`" }});
    try expect("let a = try n;", &.{.{ .cannot_fail, "n", "remove the `try`" }});
    try expectRight("let a = fail(n) catch (e) return e; let b = fail(n) catch undefined; let c = b ?? 1;");
}

test "E0208, R2a: `E!T` is only the type of a result" {
    try expect("let a: AException!int = 5;", &.{.{ .unknown_type, "AException!int", "handle the exception where the function is called" }});
    try pipeline_tests.expectFaults(beside ++ "fn f(): Light!int { return 1; } fn main(): void { }", &.{.{ .unknown_type, "Light", "" }});
}

test "E0408, W0202, R1, R1a: an exception and its `message`" {
    try pipeline_tests.expectFaults("exception AException { Red } fn main(): void { }", &.{.{ .exception_without_trait, "AException", "impl Exception" }});
    try pipeline_tests.expectFaults("exception AException impl Exception { Red } fn main(): void { }", &.{.{ .exception_without_trait, "AException", "pub fn message(self: AException): string" }});
    try pipeline_tests.expectFaults("exception Lost impl Exception { Red, pub fn message(self: Lost): string { return \"\"; } } fn main(): void { }", &.{.{ .exception_name, "Lost", "LostException" }});
}

test "E0501, W0301, M17: `errdefer`" {
    try expect("let f = new F(1); try check(n); delete f;", &.{.{ .never_deleted, "check(n)", "write `errdefer delete f;`" }});
    try expect("let f = new F(1); defer delete f; errdefer delete f; try check(n);", &.{.{ .deleted_twice, "delete f", "" }});
    try expectRight("let f = new F(1); errdefer delete f; try check(n); delete f;");
    try pipeline_tests.expectFaults(beside ++ "fn main(): void { errdefer show(1); }", &.{.{ .never_runs, "errdefer show(1);", "this function cannot fail" }});
}

test "E0210, E0305, E0317, G2: the cases of an enum" {
    try expect("let a = Light.Rad;", &.{.{ .no_such_case, "Rad", "did you mean `Red`?" }});
    try expect("let a = Light.Red();", &.{.{ .not_a_function, "Red", "remove the brackets" }});
    try expect("let a = Shape.Rect;", &.{.{ .wrong_number_of_arguments, "Shape.Rect", "write `Shape.Rect(w, h)`" }});
    try expect("let a = AException.Few(1, 2); let b = a.left;", &.{.{ .no_such_member, "left", "only a `switch`" }});
}

test "E0321, E0322, G3, G4: a `switch` over an enum" {
    try expect("let a = Light.Red; switch (a) { case Light.Red: { } }", &.{.{ .case_missing, "a", "`Light.Green`" }});
    try expect("let a = Light.Red; switch (a) { case Light.Red: { } case Light.Green if n > 1: { } }", &.{.{ .case_missing, "a", "`Light.Green`" }});
    try expect("let a = Light.Red; switch (a) { case Light.Red: { } case Light.Red: { } default: { } }", &.{.{ .same_case, "Light.Red", "" }});
    try expect("let a = Shape.Dot; switch (a) { case Shape.Rect(w): { } default: { } }", &.{.{ .wrong_number_of_arguments, "Shape.Rect(w)", "`Shape.Rect(w, h)`" }});
    try expect("let a = Shape.Dot; switch (a) { case Light.Red: { } default: { } }", &.{.{ .other_type, "Light.Red", "a `Shape`" }});
}

test "R7, R8: a `try` block" {
    try expectSteps(small ++ "struct F { n: int, init(n: int) { self.n = n; } deinit() { } } fn main(): void { try { let f = F(1); errdefer show(2); check(3); try check(4); } catch (e) { show(5); } } fn show(n: int): void { } fn check(n: int): AException!void { if (n == 1) return AException.Red; }",
        \\fn main(): void
        \\b0: call F.init(name f, 1)
        \\    call check(3) or e
        \\    if failed goto b3 else b4
        \\b1: call show(5)
        \\    goto b2
        \\b2: return
        \\b3: call show(2)
        \\    end f
        \\    goto b1
        \\b4: call check(4) or e
        \\    if failed goto b5 else b6
        \\b5: call show(2)
        \\    end f
        \\    goto b1
        \\b6: end f
        \\    goto b2
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
        \\fn F.deinit(self: F): void
        \\b0: return
        \\
        \\fn check(n: int): AException!void
        \\b0: value = n == 1
        \\    if value goto b1 else b2
        \\b1: exception = AException.Red
        \\    fail
        \\b2: return
        \\
        \\fn show(n: int): void
        \\b0: return
        \\
    );
    try expect("try { show(1); } catch (e) { }", &.{.{ .cannot_fail, "try", "nothing in this block can fail" }});
    try expect("try { check(1); } catch (e) { check(2); }", &.{.{ .exception_lost, "check(2)", "`try check(2)`" }});
    try expect("try { defer check(1); check(1); } catch (e) { }", &.{.{ .exception_lost, "check(1)", "write `check(1) catch (e) ..`" }});
    try expect("try { let f = make(1); check(2); delete f; } catch (e) { }", &.{.{ .never_deleted, "check(2)", "write `errdefer delete f;`" }});
    try expect("let a: ?int = 5; try { a = undefined; check(2); } catch (e) { show(a); }", &.{.{ .can_be_missing, "a", "" }});
    try expectRight("try { return check(1); } catch (e) { return e; }");
    try expectRight("try { show(fail(1) + try fail(2)); try { check(3); } catch (e) { check(4); } } catch (e) { return AException.Red; }");
    try expectRight("try { check(1); other(); } catch (e) { }");
}

test "R17, S6c: an `init` that can fail" {
    try expectSteps(small ++ "struct F { n: int, init(n: int) { self.n = n; } deinit() { } } struct G { a: F, b: F, init(n: int): AException!void { self.a = F(1); try check(n); self.b = F(2); if (n == 3) return AException.Red; } } fn main(): void { let g = new G(1) catch return; delete g; } fn check(n: int): AException!void { if (n == 1) return AException.Red; }",
        \\fn main(): void
        \\b0: g = new G
        \\    call G.init(name g, 1) or exception
        \\    if failed goto b3 else b4
        \\b1: return
        \\b2: end g
        \\    drop g
        \\    return
        \\b3: free g
        \\    goto b1
        \\b4: goto b2
        \\
        \\fn G.init(self: G, n: int): AException!void
        \\b0: object = room self.a
        \\    call F.init(name object, 1)
        \\    full self.a
        \\    call check(n) or exception
        \\    if failed goto b1 else b2
        \\b1: end self.a
        \\    fail
        \\b2: object#2 = room self.b
        \\    call F.init(name object#2, 2)
        \\    full self.b
        \\    value = n == 3
        \\    if value goto b3 else b4
        \\b3: exception = AException.Red
        \\    end self.b
        \\    end self.a
        \\    fail
        \\b4: return
        \\
        \\fn F.deinit(self: F): void
        \\b0: return
        \\
        \\fn F.init(self: F, n: int): void
        \\b0: set self.n = 0
        \\    set self.n = n
        \\    return
        \\
        \\fn check(n: int): AException!void
        \\b0: value = n == 1
        \\    if value goto b1 else b2
        \\b1: exception = AException.Red
        \\    fail
        \\b2: return
        \\
    );
    const before = "struct G { f: ?*F, init(n: int): AException!void { try check(n); } } ";
    try pipeline_tests.expectFaults(beside ++ before ++ "fn main(): void { let g = G(1); }", &.{.{ .init_can_fail, "G(1)", "write `G(1) catch ..`" }});
    try pipeline_tests.expectFaults(beside ++ before ++ "fn f(): AException!void { new G(1); } fn main(): void { }", &.{.{ .init_can_fail, "new G(1)", "write `try new G(1)`, or `new G(1) catch ..`" }});
    try pipeline_tests.expectFaults(beside ++ "struct K { f: F, init(n: int): AException!void { if (n == 1) self.f = F(1); try check(n); self.f = F(2); } } fn main(): void { }", &.{ .{ .field_too_early, "check(n)", "has an object on some paths only" }, .{ .field_too_early, "self.f = F(2);", "not on every path" } });
    try pipeline_tests.expectFaults(beside ++ "struct K { init(): int { } } fn main(): void { }", &.{.{ .wrong_init, "int", "an `init` gives nothing back except an exception" }});
    // R17a.
    try pipeline_tests.expectFaults(beside ++ "struct Z { n: int, init(): AException!void { } } struct K { z: Z, init() { } } fn main(): void { }", &.{.{ .field_not_set, "z", "" }});
}

test "R12, R13, R16: the trace is only written if `main` can fail, and a `catch` ends it" {
    try expectSteps(
        \\struct F { n: int, init(n: int) { self.n = n; } deinit() { } }
        \\exception AException impl Exception { Red, Few(left: int, far: long), pub fn message(self: AException): string { return "a"; } }
        \\fn fail(n: int): AException!int { let f = F(n); if (n == 0) return AException.Red; return n; }
        \\fn main(): AException!int { let a = fail(1) catch 2; try { return try fail(a); } catch (e) { return e; } }
    ,
        \\fn main(): AException!int
        \\b0: value = call fail(1) or exception#2
        \\    if failed goto b3 else b4
        \\b1: a = 2
        \\    end trace
        \\    goto b2
        \\b2: result = call fail(a) or e
        \\    if failed goto b7 else b8
        \\b3: note
        \\    goto b1
        \\b4: a = value
        \\    goto b2
        \\b5: exception = e
        \\    note again
        \\    end trace beneath
        \\    fail
        \\b6: return
        \\b7: note
        \\    goto b5
        \\b8: return
        \\
        \\fn AException.message(self: AException): string
        \\b0: result = "a"
        \\    return
        \\
        \\fn fail(n: int): AException!int
        \\b0: call F.init(name f, n)
        \\    value = n == 0
        \\    if value goto b1 else b2
        \\b1: exception = AException.Red
        \\    note first
        \\    end f
        \\    fail
        \\b2: result = n
        \\    end f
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
    // P1: the result is still an `int`.
    try pipeline_tests.expectFaults(beside ++ "fn main(): AException!bool { return true; }", &.{.{ .no_main, "main", "cannot give a `bool`" }});
}

test "a case at a place that is not built yet" {
    try expect("let a = Shape.Dot; switch (a) { case Shape.Rect(w, _), Shape.Rect(_, w): { show(w); } default: { } }", &.{ .{ .not_built, "w", "beside other values" }, .{ .not_built, "w", "beside other values" } });
}

test "G9, G12a: the functions of an enum in steps" {
    try expectSteps("enum Level { Low = 1, High = 10 } fn main(): int { return Level.High.value(); }",
        \\fn main(): int
        \\b0: result = call Level.value(Level.High)
        \\    return
        \\
        \\fn Level.value(self: Level): int
        \\b0: case = case of self
        \\    case case of 0 goto b1, else b2
        \\b1: result = 1
        \\    return
        \\b2: result = 10
        \\    return
        \\
    );
}

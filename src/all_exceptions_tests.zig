//! Tests of 7.3 and 7.4 of the specification: the type `Exception`, a `try` block with several types of exceptions, and `trace()`. They work like those in
//! `pipeline_tests.zig`.
//!
//! The programs that are built and started are in `tools/all_exceptions_programs.py`.

const std = @import("std");
const pipeline_tests = @import("pipeline_tests.zig");

const small = "exception AException impl Exception { Red, pub fn message(self: AException): string { return \"a\"; } }\n" ++
    "exception BException impl Exception { Full, pub fn message(self: BException): string { return \"b\"; } }\n" ++
    "enum Light { Green } fn a(): AException!void { return AException.Red; } fn b(): BException!void { }\n";

fn expect(comptime text: []const u8, wanted: []const pipeline_tests.Wanted) !void {
    try pipeline_tests.expectFaults(small ++ text ++ " fn main(): void { }", wanted);
}

test "R9, R14: `e` is any of the exceptions, and its trace is written and ends" {
    try pipeline_tests.expectSteps(small ++ "fn main(): void { try { a(); b(); } catch (e) { e.trace(); } }",
        \\fn main(): void
        \\b0: call a() or exception
        \\    if failed goto b3 else b4
        \\b1: lost#t3 = call Exception.trace(e)
        \\    end lost#t3
        \\    end trace
        \\    goto b2
        \\b2: return
        \\b3: note
        \\    e = Exception.AException(exception)
        \\    goto b1
        \\b4: call b() or exception#2
        \\    if failed goto b5 else b6
        \\b5: note
        \\    e = Exception.BException(exception#2)
        \\    goto b1
        \\b6: goto b2
        \\
        \\fn a(): AException!void
        \\b0: exception = AException.Red
        \\    note first
        \\    fail
        \\
        \\fn b(): BException!void
        \\b0: return
        \\
        \\fn Exception.trace(self: Exception): string
        \\b0: case = case of self
        \\    case case of 0 goto b1, else b2
        \\b1: exception = self.AException.AException
        \\    result = call AException.trace(exception)
        \\    return
        \\b2: exception#2 = self.BException.BException
        \\    result = call BException.trace(exception#2)
        \\    return
        \\
        \\fn AException.trace(self: AException): string
        \\b0: result = trace of self
        \\    return
        \\
        \\fn BException.trace(self: BException): string
        \\b0: result = trace of self
        \\    return
        \\
    );
}

test "R11, T5: `as` gives one exception, and only a call of the library reads a trace" {
    try pipeline_tests.expectSteps("exception AException impl Exception { Red, pub fn message(self: AException): string { return \"a\"; } } fn main(): void { is(AException.Red); } fn is(e: Exception): void { let x = e as AException; }",
        \\fn main(): void
        \\b0: value = Exception.AException(AException.Red)
        \\    call is(value)
        \\    return
        \\
        \\fn is(e: Exception): void
        \\b0: case = case of e
        \\    same = case == 0
        \\    if same goto b1 else b2
        \\b1: value = e.AException.AException
        \\    x = fit value
        \\    goto b3
        \\b2: x = undefined
        \\    goto b3
        \\b3: return
        \\
    );
}

test "R2, T4, T4a: where an `Exception` cannot stand" {
    try expect("fn f(): Exception!int { return 1; }", &.{.{ .unknown_type, "Exception", "ShopException!int" }});
    try expect("fn f(): Exception { return AException.Red; }", &.{.{ .other_type, "Exception", "keep the text" }});
    try expect("struct S { e: Exception }", &.{.{ .other_type, "Exception", "keep the text" }});
    try expect("fn f(e: Exception[2]): void { }", &.{.{ .other_type, "Exception", "keep the text" }});
    try expect("enum X { P(e: Exception) }", &.{.{ .other_type, "Exception", "keep the text" }});
    try expect("fn f(e: *Exception): void { }", &.{.{ .unknown_type, "*Exception", "this is a value" }});
}

test "R11, T5, G11: what an `Exception` can do" {
    try expect("fn f(e: Exception): void { switch (e) { default: { } } }", &.{.{ .wrong_operator, "e", "`e as AException`" }});
    try expect("fn f(e: Exception): void { e.name(); }", &.{.{ .no_such_member, "name", "`message()`" }});
    try expect("fn f(e: AException): void { e.name(); }", &.{.{ .no_such_member, "name", "`message()`" }});
    try expect("fn f(e: Exception): void { console.log(e); }", &.{.{ .no_text, "e", "`message()`" }});
    try expect("fn f(e: Exception): void { let x: AException = e; }", &.{.{ .other_type, "e", "`e as AException`" }});
    try expect("fn f(e: Exception): void { let x = e as Light; }", &.{.{ .cannot_convert, "e as Light", "one of the exceptions" }});
    try expect("fn f(e: AException): void { let x = e as Exception; }", &.{.{ .cannot_convert, "e as Exception", "remove the `as`" }});
    try expect("fn f(e: ?Exception): void { let x = e as AException; }", &.{.{ .can_be_missing, "e", "" }});
    try expect("fn f(e: Exception): void { } fn g(): void { f(Light.Green); }", &.{.{ .other_type, "Light.Green", "" }});
    try expect("fn f(): AException!int { try { a(); b(); } catch (e) { return e; } return 1; }", &.{.{ .other_type, "e", "`e as AException`" }});
}

test "T1, T2: an exception can write a `trace` of its own, with the form of the trait" {
    try expect("exception CException impl Exception { P, pub fn message(self: CException): string { return \"\"; } pub fn trace(self: CException): int { return 1; } }", &.{.{ .exception_without_trait, "trace", "or leave it out" }});
    try expect("exception CException impl Exception { trace, pub fn message(self: CException): string { return \"\"; } }", &.{.{ .declared_twice, "trace", "another name for the case" }});
}

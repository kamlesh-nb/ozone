//! Tests of the parser, for all files of the grammar together. What a program becomes is compared as text, in the form of
//! `tree_text.zig`. The comparison with `docs/ozone.ebnf` itself is made by `tools/check-parser.py`.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const parser = @import("parser.zig");
const tree = @import("tree.zig");
const tree_text = @import("tree_text.zig");

const Arena = std.heap.ArenaAllocator;

fn parse(arena: *Arena, text: []const u8) !parser.Result {
    return parser.parse(arena.allocator(), .{ .name = "main.kx", .text = text });
}

/// Parses `text` and checks the printed tree, and that the printed text gives the same tree again.
fn expectTree(text: []const u8, wanted: []const u8) !void {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const printed = try print(&arena, text);
    try std.testing.expectEqualStrings(wanted, printed);
    try std.testing.expectEqualStrings(wanted, try print(&arena, printed));
}

fn print(arena: *Arena, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    switch (try parse(arena, text)) {
        .file => |file| try tree_text.file(&out.writer, file),
        .fault => |fault| {
            std.debug.print("{s}\n    at {d}: {s}\n", .{ text, fault.at.start, fault.what });
            return error.Refused;
        },
    }
    return out.written();
}

/// The same for statements, which are put into a function.
fn expectStatements(comptime text: []const u8, comptime wanted: []const u8) !void {
    try expectTree("fn f(): void { " ++ text ++ " }", "fn f(): void { " ++ wanted ++ " }");
}

fn expectValue(comptime text: []const u8, comptime wanted: []const u8) !void {
    try expectStatements("let a = " ++ text ++ ";", "let a = " ++ wanted ++ ";");
}

/// Checks the number, the first word of the refused place and a part of the message.
fn expectFault(text: []const u8, number: messages.Number, place: []const u8, what: []const u8) !void {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try parse(&arena, text);
    if (result == .file) {
        std.debug.print("accepted: {s}\n", .{text});
        return error.Accepted;
    }
    const fault = result.fault;
    errdefer std.debug.print("{s}\n    at `{s}`: {s} ({s})\n", .{ text, text[fault.at.start..], fault.what, fault.help });
    try std.testing.expectEqual(number, fault.number);
    try std.testing.expect(std.mem.startsWith(u8, text[fault.at.start..], place));
    try std.testing.expect(std.mem.indexOf(u8, fault.what, what) != null or std.mem.indexOf(u8, fault.help, what) != null);
}

fn expectStatementFault(comptime text: []const u8, number: messages.Number, place: []const u8, what: []const u8) !void {
    try expectFault("fn f(): void { " ++ text ++ " }", number, place, what);
}

test "GA1: operators of the same line go from left to right" {
    try expectValue("10 - 3 - 2", "((10 - 3) - 2)");
    try expectValue("a / b * c % d", "(((a / b) * c) % d)");
    try expectValue("b ?? c ?? d", "((b ?? c) ?? d)");
}

test "GA2: `as` binds tightly" {
    try expectValue("a + b as long", "(a + (b as long))");
    try expectValue("-a as long", "(-(a as long))");
    try expectValue("a as int < 5", "((a as int) < 5)");
    try expectValue("a as List<int>", "(a as List<int>)");
    try expectValue("a as byte[i + 1]", "(a as byte)[(i + 1)]");
    try expectValue("a as byte[4]", "(a as byte[4])");
}

test "GA3: assigning is a statement and has no value" {
    try expectStatements("a.b[1] = c; a <<= 1; a >>= b >> 2;", "a.b[1] = c; a <<= 1; a >>= (b >> 2);");
    try expectStatementFault("if (a = b) { }", .expected_other, "= b", "assigning has no value");
    try expectStatementFault("let a = b = c;", .expected_other, "= c", "assigning has no value");
    try expectStatementFault("a + b = c;", .expected_other, "= c", "assigning has no value");
}

test "GA4: a statement without a block ends with `;`, and a missing one is reported behind it" {
    try expectStatementFault("let a = b\n    c();", .missing_semicolon, "\n", "behind `b`");
    try expectStatementFault("return a", .missing_semicolon, " }", "behind `a`");
    try expectStatementFault("break", .missing_semicolon, " }", "behind `break`");
    try expectStatementFault(";", .expected_other, ";", "remove it");
}

test "V7d and V7f: characters and comments" {
    try expectValue("path[0] == '/' || c == '\\n' // a comment\n", "((path[0] == '/') || (c == '\\n'))");
    try expectStatementFault("let a = 'abc';", .several_characters, "'abc'", "use `\"`");
    try expectStatementFault("let a = \"abc;\n", .text_not_closed, "\"abc", "does not end");
    try expectStatementFault("let a = 1; /* b */", .expected_other, "/*", "//");

    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "// no\n/// What it is.\npub struct A { /// One.\n x: int, y: int }";
    const item = (try parse(&arena, text)).file.items[0];
    try std.testing.expectEqualStrings("/// What it is.", text[item.description.?.start..item.description.?.end]);
    const members = item.kind.structure.members;
    try std.testing.expectEqualStrings("/// One.", text[members[0].description.?.start..members[0].description.?.end]);
    try std.testing.expectEqual(null, members[1].description);
}

test "the lines of the table of operators" {
    try expectValue("a && b || !c && d == e", "((a && b) || ((!c) && (d == e)))");
    try expectValue("a | b ^ c & ~d << 2 >> 1 + 3", "(a | (b ^ (c & (((~d) << 2) >> (1 + 3)))))");
    try expectValue("a < b == c >= d", "((a < b) == (c >= d))");
    try expectValue("try a.b() catch (e) c + 1", "((try a.b()) catch (e) (c + 1))");
    try expectValue("await a() catch return b", "((await a()) catch return b)");
    try expectValue("a ?? return", "(a ?? return)");
    try expectValue("a ?? return (b)", "(a ?? return b)");
    try expectValue("if (a) b else c ?? return (d, e)", "(if (a) b else (c ?? return))(d, e)");
    try expectStatementFault("let a = b ?? return (c d);", .expected_other, "d);", "`)` is expected");
    try expectStatementFault("let a = if (b) c else d ?? return (e, f); let g = 1 2;", .missing_semicolon, " 2", "behind `1`");
    try expectStatementFault("let a = b ?? c || d;", .expected_other, "||", "(a ?? b) || c");
    try expectStatementFault("let a = b || c ?? d;", .expected_other, "??", "(a ?? b) || c");
}

test "`catch` with a name for the exception, and with a value in brackets" {
    try expectValue("a catch (e) -1", "(a catch (e) (-1))");
    try expectValue("a catch (b)", "(a catch b)");
    try expectValue("a catch (b) + 1", "(a catch (b + 1))");
    try expectStatementFault("a() catch (e) { };", .expected_other, "{", "try { .. } catch (e)");
    try expectStatementFault("a() catch (e) b = e;", .expected_other, "= e", "assigning has no value");
}

test "a `<` compares or begins types" {
    try expectValue("a < b && c > (d)", "((a < b) && (c > d))");
    try expectValue("parse<List<int>>(a)", "parse<List<int>>(a)");
    try expectValue("a.b<int>.c", "a.b<int>.c");
    try expectValue("Box<int> { value: 1 }", "Box<int> { value: 1 }");
    try expectValue("a[0].b<int> { c: 1 }", "a[0].b<int> { c: 1 }");
    try expectValue("a >> b > c", "((a >> b) > c)");
}

test "values" {
    try expectValue("new shop.Cart<int>(1, 2,)", "new shop.Cart<int>(1, 2)");
    try expectValue("new Point { x: 1, y: [0; 4], }", "new Point { x: 1, y: [0; 4] }");
    try expectValue("[1, \"a\", undefined,]", "[1, \"a\", undefined]");
    try expectValue("if (a) b else if (c) d else e + 1", "(if (a) b else (if (c) d else (e + 1)))");
    try expectValue("(a, b: int) => a + b", "((a, b: int) => (a + b))");
    try expectValue("async () => { return; }", "(async () => { return; })");
    try expectValue("a?.delete(b).new", "a?.delete(b).new");
    try expectValue("sql`select ${a + 1} \\${b}`", "sql`select ${(a + 1)} \\${b}`");
    try expectValue("`a ${b(`c ${d}`)}`", "`a ${b(`c ${d}`)}`");
    try expectValue("@size(a)", "@size(a)");
    try expectStatementFault("let a = `b;", .text_not_closed, "`b", "does not end");
}

test "an `if` is a statement or a value, which only its end shows" {
    try expectStatements("if (a) b(); else if (c) { d(); }", "if (a) b(); else if (c) { d(); }");
    try expectStatements("if (a) b else c;", "(if (a) b else c);");
    try expectStatements("if (a) if (b) c else d;", "if (a) (if (b) c else d);");
    try expectStatements("if (a) if (b) c else d else e;", "(if (a) (if (b) c else d) else e);");
    // No sense, but the grammar allows it, and it is the types that know what can be assigned to.
    try expectStatements("if (a) b else c = d;", "(if (a) b else c) = d;");
    try expectStatements("if (a) b else c ?? return as int;", "((if (a) b else (c ?? return)) as int);");
    try expectStatements("if (a) b = 1; else return;", "if (a) b = 1; else return;");
}

test "loops and choices" {
    try expectStatements("for (x in xs) f(x);", "for (x in xs) f(x);");
    try expectStatements("for ((k, v) in map) { } for (i in 0..5) { } for (i in 0..=n) { }", "for ((k, v) in map) { } for (i in 0 .. 5) { } for (i in 0 ..= n) { }");
    try expectStatements("for (let i = 0; i < 5; i += 1) { } for (;;) { }", "for (let i = 0; (i < 5); i += 1) { } for (; ; ) { }");
    try expectStatements("while (let a = b()) { } while (a) break;", "while (let a = b()) { } while (a) break;");
    try expectStatements("switch (a) { case 1, 2 if b: { } default: { } }", "switch (a) { case 1, 2 if b: { } default: { } }");
    try expectStatements("switch (a) { case b ?? return if c: { } }", "switch (a) { case (b ?? return) if c: { } }");
    try expectStatements("try { a(); } catch (e) { } errdefer delete a; defer b = 1;", "try { a(); } catch (e) { } errdefer delete a; defer b = 1;");
}

test "declarations" {
    try expectTree("import a.b; pub import { C as D, E, } from f; import * as g from h.i;", "import a.b; pub import { C as D, E } from f; import * as g from h.i;");
    try expectTree("struct S<T> impl A, B<T> where T: X + Y { t: T }", "struct S<T> impl A, B<T> where T: X + Y { t: T, }");
    try expectTree("fn f<A, B>(a: A, b: ?B = undefined): void where A: X + Y<int>, B: Z { }", "fn f<A, B>(a: A, b: ?B = undefined): void where A: X + Y<int>, B: Z { }");
    try expectTree("extern(\"c\") fn puts(a: ptr,): int;", "extern(\"c\") fn puts(a: ptr): int;");
    try expectTree("extern(\"c\") fn printf(a: string, ...): int;", "extern(\"c\") fn printf(a: string, ...): int;");
    try expectFault("extern(\"c\") fn f(...): int;", .expected_other, "...", "`)` is expected");
    try expectFault("fn f(a: int, ...): int { }", .expected_other, "...", "`)` is expected");
    try expectTree(
        "struct A<T> impl B, C<T> { init: int = 1, @skip x: T init(): E!void { } deinit() { } @inline pub async fn delete(self: A): void { } }",
        "struct A<T> impl B, C<T> { init: int = 1, @skip() x: T, init(): E!void { } deinit() { } @inline() pub async fn delete(self: A): void { } }",
    );
    try expectTree("enum A { B, @x C(r: int), D = -1, @y fn f(): void { } }", "enum A { B, @x() C(r: int), D = -1 @y() fn f(): void { } }");
    try expectTree("exception A impl Exception { B fn message(self: A): string { } }", "exception A impl Exception { B fn message(self: A): string { } }");
    try expectTree("trait A { fn f(): int; async fn g(): void { } } union U { a: int b: float, }", "trait A { fn f(): int; async fn g(): void { } } union U { a: int, b: float, }");
    try expectTree("@os(not windows) { @arch(arm64, x86_64) { const A: int = 1; } fn f(): void { @os(linux) { a(); @arch(arm64) { b(); } } } }", "@os(not windows) { @arch(arm64, x86_64) { const A: int = 1; } fn f(): void { @os(linux) { a(); @arch(arm64) { b(); } } } }");
    try expectTree("@arch(x86_64) { const A: int = 1; } fn f(): void { @arch(not aarch64) { b(); } }", "@arch(x86_64) { const A: int = 1; } fn f(): void { @arch(not aarch64) { b(); } }");
}

test "types" {
    try expectTree("const A: ?*a.B<int, ?C> = b;", "const A: ?*a.B<int, ?C> = b;");
    try expectTree("const A: E!?(async (int, int[SIZE]) -> void)[2][3] = b;", "const A: E!?(async (int, int[SIZE]) -> void)[2][3] = b;");
    // That there is no `??T` (O6) is a question of the types; the grammar only knows that `??` is another sign.
    try expectTree("const A: ? ?int = b;", "const A: ? ?int = b;");
    try expectTree("const A: () -> (int) = b;", "const A: () -> (int) = b;");
}

test "markup" {
    try expectValue("<my-a b=\"c\" d e:f={g} {h}>it's // {i} &amp;</my-a>", "<my-a b=\"c\" d e:f={g} {h}>it's // {i} &amp;</my-a>");
    try expectValue("<><br/> = 5</>", "<><br></br> = 5</>");
    try expectValue("<p>= 5</p>", "<p>= 5</p>");
    try expectValue("<b>{if (a) c else d}{if (a) { <i>x</i> }}{for (x in xs) <a.B/>}</b>", "<b>{(if (a) c else d)}{if (a) { <i>x</i> }}{for (x in xs) <a.B></a.B>}</b>");
    try expectStatements("<p>a</p> <b/> <i/>; return;", "<p>a</p>; <b></b>; <i></i>; return;");
    try expectStatements("<p/>.a = 1; <p/> + b;", "<p></p>.a = 1; (<p></p> + b);");
    try expectStatementFault("return <p>a;", .markup_not_closed, "p>", "`<p>` is not closed");
    try expectStatementFault("return <p>x</b>;", .markup_not_closed, "</b>", "`</b>` does not close `<p>`");
    try expectStatementFault("return <><b></></b>;", .markup_not_closed, "b>", "`<b>` is not closed");
}

test "habits from other languages" {
    try expectFault("class A { }", .expected_other, "class", "write `struct`");
    try expectFault("export fn f(): void { }", .expected_other, "export", "write `pub`");
    try expectFault("function f() { }", .expected_other, "function", "write `fn");
    try expectFault("import { a } from \"./b\";", .expected_other, "\"./b\"", "without quotes");
    try expectFault("async pub fn f(): void { }", .expected_other, "pub", "pub async fn");
    try expectFault("struct A { pub x: int }", .expected_other, "pub", "a field has no `pub`");
    try expectFault("struct A { constructor() { } }", .expected_other, "() { }", "write `init");
    try expectFault("fn f(a: mut B): void { }", .expected_other, "B)", "no `mut`");
    try expectFault("fn f(): (int) => int { }", .expected_other, "=>", "(int) -> int");
    try expectFault("@arch(x86_64) const A = 1;", .misused_attribute, "const", "and a block");
    try expectFault("fn f(): void { let a = @arch(x86_64) { }; }", .misused_attribute, "@arch", "around declarations or statements");
    try expectFault("@os() { }", .misused_attribute, ")", "need names");
    try expectFault("@os(linux) fn f(): void { }", .misused_attribute, "fn", "and a block");
    try expectFault("exception A { B }", .exception_without_trait, "A {", "needs `impl Exception`");
    try expectStatementFault("throw x;", .expected_other, "x;", "an exception is returned");
    try expectStatementFault("throw new Error(\"a\");", .expected_other, "new", "an exception is returned");
    try expectStatementFault("var a = 1;", .expected_other, "a =", "write `let`");
    try expectStatementFault("i++;", .expected_other, "+", "write `i += 1`");
    try expectStatementFault("i--;", .expected_other, ";", "write `i -= 1`");
    try expectStatementFault("let a = b ? c : d;", .expected_other, "?", "if (a) b else c");
    try expectStatementFault("let a = b === c;", .expected_other, "= c", "write `==`");
    try expectStatementFault("let a = &b;", .expected_other, "&b", "no `&x`");
    try expectStatementFault("let a = { x: 1 };", .expected_other, "{", "Point { x: 1 }");
    try expectStatementFault("return { x: 1 };", .expected_other, "{", "Point { x: 1 }");
    try expectStatementFault("let a = b!;", .expected_other, "!;", "x ?? 0");
    try expectStatementFault("for (const x of xs) { }", .expected_other, "of", "for (x in xs)");
    try expectStatementFault("for (let x in xs) { }", .expected_other, "let", "for (x in xs)");
    try expectStatementFault("if a { }", .expected_other, "a", "need brackets");
    try expectStatementFault("switch (a) { case 1: f(); }", .expected_other, "f();", "a `case` needs a block");
    try expectStatementFault("let a = 12abc;", .expected_other, "abc", "ends with its digits");
    try expectStatementFault("let a;", .variable_without_value, "a;", "has no value");
    try expectStatementFault("let a: int[] = b;", .expected_other, "[", "List<int>");
}

test "a value that can be missing has a `?` in its type" {
    try expectFault("fn f(a: string | undefined): void { }", .expected_other, "|", "`?string`");
    try expectFault("fn f(a: string | null): void { }", .expected_other, "|", "`?string`");
    try expectFault("fn f(a?: string): void { }", .expected_other, "?", "`name: ?string`");
    try expectFault("struct A { name?: string }", .expected_other, "?", "`name: ?string`");
    try expectFault("fn f(a: string?): void { }", .expected_other, "?", "`?string`");
    try expectFault("fn f(a: ??string): void { }", .expected_other, "??", "one `?` is enough");
}

test "E0103: a word of the language is no name" {
    const words = [_][]const u8{ "as", "async", "case", "delete", "fn", "in", "new", "undefined", "while" };
    for (words) |word| {
        var buffer: [60]u8 = undefined;
        try expectFault(try std.fmt.bufPrint(&buffer, "fn f(): void {{ let {s} = 1; }}", .{word}), .reserved_word, word, "belongs to the language");
    }
    // Behind a dot and as the name of a function, each of them is allowed (F8a).
    try expectTree("fn delete(): void { a.case = b.new(); }", "fn delete(): void { a.case = b.new(); }");
}

test "E0105: programs that are too deep or too long are refused, and never use up the stack" {
    const allocator = std.testing.allocator;
    const shapes = [_][3][]const u8{
        .{ "let a = ", "(", "1" },
        .{ "let a = ", "[", "1" },
        .{ "let a = ", "-", "1" },
        .{ "let a = ", "a(() => ", "1" },
        .{ "let a = ", "b catch (e) (", "1" },
        .{ "let a = ", "1 + ", "1" },
        .{ "let a = b", ".b", "" },
        .{ "let a = ", "`${", "1" },
        .{ "let a: ", "(", "int" },
        .{ "let a: ", "A!", "int" },
        .{ "", "{", "" },
        .{ "", "if (a) ", "b;" },
        .{ "", "if (a) b; else ", "b;" },
        .{ "", "<b>", "" },
    };
    for (shapes) |shape| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, "fn f(): void { ");
        try text.appendSlice(allocator, shape[0]);
        for (0..100_000) |_| try text.appendSlice(allocator, shape[1]);
        try text.appendSlice(allocator, shape[2]);
        errdefer std.debug.print("the shape `{s}`\n", .{shape[1]});
        try expectFault(text.items, .too_deep, "", "");
    }
}

test "an expression that begins with markup begins where the markup does" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "fn f(): void { <p/> + b; }";
    const found = (try parse(&arena, text)).file.items[0].kind.function.body.statements[0];
    try std.testing.expectEqualStrings("<p/> + b;", text[found.at.start..found.at.end]);
    try std.testing.expectEqualStrings("<p/> + b", text[found.kind.expression.at.start..found.kind.expression.at.end]);
}

test "every node lies inside of the one around it" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "fn f(): void { let a = b.c(1 + 2)[3] as int; }";
    const file = (try parse(&arena, text)).file;
    const declared = file.items[0].kind.function.body.statements[0];
    try std.testing.expectEqualStrings("let a = b.c(1 + 2)[3] as int;", text[declared.at.start..declared.at.end]);
    const cast = declared.kind.variable.value;
    try std.testing.expectEqualStrings("b.c(1 + 2)[3] as int", text[cast.at.start..cast.at.end]);
    const element = cast.kind.cast.value;
    try std.testing.expectEqualStrings("b.c(1 + 2)[3]", text[element.at.start..element.at.end]);
    const sum = element.kind.element.of.kind.call.arguments[0];
    try std.testing.expectEqualStrings("1 + 2", text[sum.at.start..sum.at.end]);
}

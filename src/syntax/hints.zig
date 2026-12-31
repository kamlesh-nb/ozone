//! What to say when somebody writes a form from another language.
//!
//! The parser asks here whenever a token does not fit. Most readers of its messages come from TypeScript, and "`)` expected"
//! helps nobody who has just written `a ? b : c`. So this file knows the habits, and names the form of Ozone for each.
//!
//! A hint never decides whether a program is right. It is only looked for after the grammar has refused the program.

const std = @import("std");
const lexer = @import("lexer.zig");

/// The two lines of a message, as in `messages.Message`.
pub const Hint = struct { what: []const u8, help: []const u8 };

/// What the parser was looking for when a token did not fit.
pub const Expected = enum { value, type, name, block, semicolon, sign };

/// Words that begin something in other languages and are ordinary names in Ozone, with what is written instead.
const habits: std.StaticStringMap(Hint) = .initComptime(.{
    .{ "class", Hint{ .what = "there is no `class`", .help = "write `struct`, with `init` in place of `constructor` and `self` in place of `this`" } },
    .{ "interface", Hint{ .what = "there is no `interface`", .help = "write `trait`, and `struct A impl B` for a type that has it" } },
    .{ "function", Hint{ .what = "there is no `function`", .help = "write `fn add(a: int, b: int): int { .. }`" } },
    .{ "constructor", Hint{ .what = "there is no `constructor`", .help = "write `init(..) { .. }`" } },
    .{ "extends", Hint{ .what = "there is no `extends`", .help = "a struct can have traits: `struct A impl B { .. }`" } },
    .{ "implements", Hint{ .what = "there is no `implements`", .help = "write `impl`: `struct A impl B { .. }`" } },
    .{ "var", Hint{ .what = "there is no `var`", .help = "write `let` for a variable that changes, and `const` for one that does not" } },
    .{ "throw", Hint{ .what = "there is no `throw`", .help = "an exception is returned: `return ShopException.NotFound;`" } },
    .{ "finally", Hint{ .what = "there is no `finally`", .help = "write `defer` in front of what has to happen at the end of the block" } },
    .{ "export", Hint{ .what = "there is no `export`", .help = "write `pub` for what other files may use" } },
    .{ "do", Hint{ .what = "there is no `do`", .help = "write `while (true) { .. }`, with a `break` at its end" } },
    .{ "of", Hint{ .what = "there is no `of`", .help = "write `for (x in xs) { .. }`" } },
    .{ "mut", Hint{ .what = "there is no `mut`", .help = "write only the type; whatever is no `const` can be changed" } },
});

/// Looks for a habit at the place where the parser stopped: `token` does not fit, and `before` is the token in front of it.
pub fn find(text: []const u8, before: lexer.Token, token: lexer.Token, expected: Expected) ?Hint {
    if (token.kind == .name) {
        if (habits.get(textOf(text, token))) |hint| return hint;
    }
    // `throw x;` is only refused at the `x`, as `throw` could be a variable until then.
    const could_follow = token.kind == .name or token.kind == .@"{" or token.kind == .new or token.kind == .@"(";
    if (before.kind == .name and could_follow) {
        if (habits.get(textOf(text, before))) |hint| return hint;
    }
    if (expected == .type) {
        if (inType(token)) |hint| return hint;
    }
    return atSign(text, before, token, expected);
}

/// Habits that only exist where a type is written.
fn inType(token: lexer.Token) ?Hint {
    return switch (token.kind) {
        .@"??" => .{ .what = "there is no `??T`", .help = "a value is there or it is not, so one `?` is enough" },
        .@"[" => .{ .what = "an array has a fixed length, as in `int[3]`", .help = "for one that grows, use `List<int>`" },
        .@"{" => .{ .what = "a type is written by its name", .help = "declare a struct: `struct Point { x: int, y: int }`" },
        .text => .{ .what = "a text is no type", .help = "for one of several values, declare an enum: `enum Tone { Plain, Loud }`" },
        else => null,
    };
}

/// Habits that show in a sign, such as `i++`, `===` and `a ? b : c`.
fn atSign(text: []const u8, before: lexer.Token, token: lexer.Token, expected: Expected) ?Hint {
    const next = lexer.code(text, token.at.end);
    const touches = before.at.end == token.at.start;
    switch (token.kind) {
        .@"?" => return switch (next.kind) {
            .@":" => .{ .what = "a name has no `?` behind it", .help = "the type says that a value can be missing: `name: ?string`" },
            .@"=", .@";", .@",", .@")", .@"{", .@">", .end => .{ .what = "the `?` stands in front of the type", .help = "write `?string` for a text that can be missing" },
            else => .{ .what = "there is no `a ? b : c`", .help = "write `if (a) b else c`" },
        },
        .@"|" => return .{ .what = "there is no type `A | B`", .help = "a value that can be missing has the type `?string`; for one of several types, declare an enum" },
        .@"??", .@"||", .@"&&" => return .{ .what = "`??` and `||` or `&&` are not mixed without brackets", .help = "write `(a ?? b) || c` or `a ?? (b || c)`" },
        .@"=" => {
            if (touches and before.kind == .@"==") return .{ .what = "there is no `===`", .help = "write `==`, which never converts" };
            if (touches and before.kind == .@"!=") return .{ .what = "there is no `!==`", .help = "write `!=`, which never converts" };
            return assigned(expected);
        },
        .@"+=", .@"-=", .@"*=", .@"/=", .@"%=", .@"&=", .@"|=", .@"^=", .@"<<=", .@">>=" => return assigned(expected),
        .@"+" => if ((touches and before.kind == .@"+") or (next.kind == .@"+" and next.at.start == token.at.end)) {
            return .{ .what = "there is no `i++`", .help = "write `i += 1`" };
        },
        .@"!" => if (expected != .value) return .{ .what = "there is no `x!`", .help = "check for the missing value: `x ?? 0`, or `if (x != undefined) { .. }`" },
        .@"&" => if (expected == .value) return .{ .what = "there is no `&x`", .help = "write only `x`, as an object is never copied by a call" },
        .@"*", .@"/" => if (isBlockComment(text, before, token)) {
            return .{ .what = "there are no comments with `/* */`", .help = "write `//` in front of each line" };
        },
        .@"[" => if (next.kind == .@"]") return inType(token),
        .@"=>" => return .{ .what = "`=>` belongs to a function without a name", .help = "a type of functions is written `(int) -> int`" },
        .@"{" => if (expected == .value or before.kind == .@"return") {
            return .{ .what = "the name of the struct is missing", .help = "write it in front of the fields: `Point { x: 1 }`" };
        },
        .text => if (expected == .name) return .{ .what = "a module is written without quotes", .help = "write `import { price } from shop.price;`" },
        .name => if (touches and before.kind == .number) {
            return .{ .what = "a number ends with its digits", .help = "only `m` can follow, for a `decimal`" };
        },
        else => {},
    }
    // `i--` is two signs in front of a value until nothing follows.
    if (before.kind == .@"-" and before.at.start > 0 and text[before.at.start - 1] == '-') {
        return .{ .what = "there is no `i--`", .help = "write `i -= 1`" };
    }
    return switch (before.kind) {
        .@"if", .@"while", .@"for", .@"switch" => .{ .what = "`(` is missing", .help = "`if`, `while`, `for` and `switch` need brackets: `if (ready) { .. }`" },
        else => null,
    };
}

fn assigned(expected: Expected) ?Hint {
    if (expected == .name or expected == .type) return null;
    return .{ .what = "assigning has no value", .help = "write it as a statement of its own, or `==` to compare" };
}

fn isBlockComment(text: []const u8, before: lexer.Token, token: lexer.Token) bool {
    if (token.kind == .@"*") return before.kind == .@"/" and before.at.end == token.at.start;
    return token.at.end < text.len and text[token.at.end] == '*';
}

fn textOf(text: []const u8, token: lexer.Token) []const u8 {
    return text[token.at.start..token.at.end];
}

test "a word is a habit also if the parser only stops behind it" {
    const text = "throw x";
    const first = lexer.code(text, 0);
    const second = lexer.code(text, first.at.end);
    try std.testing.expectEqualStrings("there is no `throw`", find(text, first, second, .semicolon).?.what);
    try std.testing.expectEqual(null, find("a b", lexer.code("a b", 0), lexer.code("a b", 1), .semicolon));
}

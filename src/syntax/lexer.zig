//! Text to tokens: the first stage of the compiler, in front of the parser.
//!
//! The lexer has no state. Each function gets the text and an offset and returns the one token that begins there, so the parser
//! can go back to an earlier place by remembering a number. It is also the parser that chooses the function, because the same
//! characters mean different things in different places: `it's` is a fault in code and an ordinary text between two tags.
//!
//! `docs/ozone.ebnf` says what the tokens look like. A mistake is a token as well, of a kind that says what is wrong, and it is
//! the parser that makes a message of it.

const std = @import("std");
const files = @import("../source/files.zig");

/// What a token is. A word or a sign of the language has its own text as its name, so `@tagName` gives what stands in the
/// source and messages need no second table.
pub const Kind = enum {
    // The words that cannot be names, as they are listed at the end of the grammar.
    as,
    async,
    await,
    @"break",
    case,
    @"catch",
    @"const",
    @"continue",
    default,
    @"defer",
    delete,
    @"else",
    @"enum",
    @"errdefer",
    @"extern",
    false,
    @"fn",
    @"for",
    @"if",
    impl,
    import,
    in,
    let,
    new,
    @"pub",
    @"return",
    spawn,
    @"struct",
    @"switch",
    trait,
    true,
    @"try",
    undefined,
    where,
    @"while",

    // Signs. There is no `>>`: see `sign`.
    @"{",
    @"}",
    @"(",
    @")",
    @"[",
    @"]",
    @",",
    @";",
    @":",
    @"@",
    @"~",
    @".",
    @"..",
    @"...",
    @"..=",
    @"?",
    @"??",
    @"?.",
    @"=",
    @"==",
    @"=>",
    @"!",
    @"!=",
    @"+",
    @"+=",
    @"-",
    @"-=",
    @"->",
    @"*",
    @"*=",
    @"/",
    @"/=",
    @"/>",
    @"%",
    @"%=",
    @"&",
    @"&&",
    @"&=",
    @"|",
    @"||",
    @"|=",
    @"^",
    @"^=",
    @"<",
    @"<=",
    @"<<",
    @"<<=",
    @"</",
    @"<>",
    @">",
    @">=",
    @">>=",
    @"`",
    @"${",

    // Tokens whose text differs from one to the next.
    name,
    number,
    text,
    character,
    template_text,
    tag,
    property,

    // What is no token of the language.
    open_text,
    wrong_character,
    unknown,
    end,

    /// Whether this is a word of the language, which cannot be the name of anything.
    pub fn isWord(kind: Kind) bool {
        return @intFromEnum(kind) <= @intFromEnum(Kind.@"while");
    }
};

/// A kind and the piece of the source it was read from. The text is not stored, since the range already gives it.
pub const Token = struct {
    kind: Kind,
    at: files.Range,
};

/// The words of the language, filled from `Kind` while the compiler itself is compiled.
const words = blk: {
    const fields = std.meta.fields(Kind)[0 .. @intFromEnum(Kind.@"while") + 1];
    var pairs: [fields.len]struct { []const u8, Kind } = undefined;
    for (fields, &pairs) |field, *pair| pair.* = .{ field.name, @field(Kind, field.name) };
    break :blk std.StaticStringMap(Kind).initComptime(pairs);
};

/// Reads the next token of ordinary code at or behind `from`. Blanks and comments in front of it are skipped, so the parser
/// never has to think about them.
pub fn code(text: []const u8, from: u32) Token {
    const start = skipBlanks(text, from);
    if (start >= text.len) return token(.end, start, start);
    return switch (text[start]) {
        'a'...'z', 'A'...'Z', '_' => word(text, start),
        '0'...'9' => token(.number, start, numberEnd(text, start)),
        '"' => quoted(text, start),
        '\'' => character(text, start),
        else => sign(text, start),
    };
}

/// Reads the next piece of a template, whose code parts the parser reads with `code`. The result is a run of text, the `${`
/// in front of a value, the closing `` ` ``, or the end of the file. Nothing is skipped, as every blank belongs to the text.
pub fn template(text: []const u8, from: u32) Token {
    var at = from;
    while (at < text.len) {
        switch (text[at]) {
            '`' => break,
            '$' => if (peek(text, at + 1) == '{') break else {
                at += 1;
            },
            '\\' => {
                // A `\` in front of a line break, or at the end, stands for no character. What comes before it is still text.
                const next = peek(text, at + 1);
                if (next == 0 or next == '\n') break;
                at += 1 + characterLength(text, at + 1);
            },
            else => at += 1,
        }
    }
    if (at > from) return token(.template_text, from, at);
    if (at >= text.len) return token(.end, at, at);
    return switch (text[at]) {
        '`' => token(.@"`", at, at + 1),
        '$' => token(.@"${", at, at + 2),
        else => token(.unknown, at, at + 1),
    };
}

/// Where the text between two tags ends that begins at `from`: at the next `<`, `{` or `}`. The result is `from` itself if
/// there is no text.
pub fn contentEnd(text: []const u8, from: u32) u32 {
    var at = from;
    while (at < text.len and text[at] != '<' and text[at] != '{' and text[at] != '}') at += 1;
    return at;
}

/// Reads the name of an element or a component, such as `my-button` or `forms.Input`. If there is none, the result is the
/// ordinary token at this place, which the parser then names in its message.
pub fn tag(text: []const u8, from: u32) Token {
    const start = skipBlanks(text, from);
    if (!isLetter(peek(text, start))) return code(text, start);
    var at = start;
    while (isLetterOrDigit(peek(text, at)) or peek(text, at) == '-') at += 1;
    while (peek(text, at) == '.' and isLetter(peek(text, at + 1))) {
        at += 1;
        while (isLetterOrDigit(peek(text, at))) at += 1;
    }
    return token(.tag, start, at);
}

/// Reads the name of an attribute in a tag, such as `aria-label` or `hx-on:click`, under the same conditions as `tag`.
pub fn property(text: []const u8, from: u32) Token {
    const start = skipBlanks(text, from);
    if (!isLetter(peek(text, start)) and peek(text, start) != '_') return code(text, start);
    var at = start;
    while (isNamePart(peek(text, at)) or peek(text, at) == ':' or peek(text, at) == '.' or peek(text, at) == '-') at += 1;
    return token(.property, start, at);
}

/// Finds the comment with `///` that describes what begins at `to`, somewhere behind `from`. Lines that follow each other are
/// one description. An empty line or an ordinary comment between two of them begins a new one, and the last one counts.
pub fn description(text: []const u8, from: u32, to: u32) ?files.Range {
    var found: ?files.Range = null;
    var at = from;
    var line_breaks: u32 = 0;
    while (at < to) {
        if (text[at] != '/') {
            if (text[at] == '\n') line_breaks += 1;
            at += 1;
            continue;
        }
        const end = lineEnd(text, at);
        if (std.mem.startsWith(u8, text[at..end], "///")) {
            const goes_on = found != null and line_breaks <= 1;
            found = .{ .start = if (goes_on) found.?.start else at, .end = end };
        } else {
            found = null;
        }
        line_breaks = 0;
        at = end;
    }
    return found;
}

/// Skips blanks, line breaks and comments. A single `/` is left alone, because it can be a division.
fn skipBlanks(text: []const u8, from: u32) u32 {
    var at = from;
    while (at < text.len) switch (text[at]) {
        ' ', '\t', '\r', '\n' => at += 1,
        '/' => if (peek(text, at + 1) == '/') {
            at = lineEnd(text, at);
        } else return at,
        else => return at,
    };
    return at;
}

/// Reads a whole word and looks it up afterwards, so that `letter` is a name although it begins with `let`.
fn word(text: []const u8, start: u32) Token {
    var end = start;
    while (isNamePart(peek(text, end))) end += 1;
    return token(words.get(text[start..end]) orelse .name, start, end);
}

/// Where the number ends that begins at `start`. The form is that of the grammar: `0xff`, `0b101`, `1_000`, `0.5`, `1e9` or
/// `19.99m`. Whether the value fits into a type is decided where the types are known.
fn numberEnd(text: []const u8, start: u32) u32 {
    var at = start;
    if (text[start] == '0' and (peek(text, start + 1) == 'x' or peek(text, start + 1) == 'b')) {
        at += 2;
        const hexadecimal = text[start + 1] == 'x';
        while (if (hexadecimal) std.ascii.isHex(peek(text, at)) or peek(text, at) == '_' else isOneOf(peek(text, at), "01_")) at += 1;
        if (at > start + 2) return at;
        return start + 1;
    }
    at = digitsEnd(text, at);
    // `1.abs()` and `1..5` have a point that does not belong to the number.
    if (peek(text, at) == '.' and std.ascii.isDigit(peek(text, at + 1))) at = digitsEnd(text, at + 1);
    if (isOneOf(peek(text, at), "eE")) {
        const digits = at + @as(u32, if (isOneOf(peek(text, at + 1), "+-")) 2 else 1);
        if (std.ascii.isDigit(peek(text, digits))) {
            at = digits;
            while (std.ascii.isDigit(peek(text, at))) at += 1;
        }
    }
    return if (peek(text, at) == 'm') at + 1 else at;
}

fn digitsEnd(text: []const u8, from: u32) u32 {
    var at = from;
    while (std.ascii.isDigit(peek(text, at)) or peek(text, at) == '_') at += 1;
    return at;
}

/// Reads a text between `"`. It ends with its line at the latest (V7c), so a forgotten `"` cannot turn the rest of the file
/// inside out.
fn quoted(text: []const u8, start: u32) Token {
    var at = start + 1;
    while (at < text.len and text[at] != '\n') {
        if (text[at] == '"') return token(.text, start, at + 1);
        at += if (text[at] == '\\' and peek(text, at + 1) != '\n') 2 else 1;
    }
    return token(.open_text, start, @intCast(@min(at, text.len)));
}

/// Reads one character between `'` (V7d). Everything else that stands between two `'` on one line becomes a single faulty
/// token, so that `'abc'` gives one message for the whole word.
fn character(text: []const u8, start: u32) Token {
    const escaped = peek(text, start + 1) == '\\';
    const first = start + @as(u32, if (escaped) 2 else 1);
    const alone = escaped or !isOneOf(peek(text, first), "'");
    if (alone and first < text.len and text[first] != '\n') {
        const end = first + characterLength(text, first);
        if (peek(text, end) == '\'') return token(.character, start, end + 1);
    }
    const line = text[start + 1 .. lineEnd(text, start)];
    const closing = std.mem.indexOfScalar(u8, line, '\'') orelse return token(.wrong_character, start, start + 1);
    return token(.wrong_character, start, start + @as(u32, @intCast(closing)) + 2);
}

/// Reads a sign, always the longest that fits. The one exception is `>>`, which comes as two tokens: in `List<List<int>>` it
/// closes two lists of types, and only the parser knows whether it is reading a type or a calculation.
fn sign(text: []const u8, start: u32) Token {
    // The signs are tried from the longest to the shortest.
    inline for (.{ 3, 2, 1 }) |length| {
        if (start + length <= text.len) {
            if (signs[length - 1].get(text[start..][0..length])) |kind| return token(kind, start, start + length);
        }
    }
    return token(.unknown, start, start + characterLength(text, start));
}

/// The signs with one, two and three characters, filled from `Kind`. `${` is missing, as it only means something in a template.
const signs = blk: {
    @setEvalBranchQuota(20_000);
    const first = @intFromEnum(Kind.@"while") + 1;
    const fields = std.meta.fields(Kind)[first..@intFromEnum(Kind.@"${")];
    var maps: [3]std.StaticStringMap(Kind) = undefined;
    for (&maps, 1..) |*map, length| {
        var pairs: []const struct { []const u8, Kind } = &.{};
        for (fields) |field| {
            if (field.name.len == length) pairs = pairs ++ .{.{ field.name, @field(Kind, field.name) }};
        }
        map.* = .initComptime(pairs);
    }
    break :blk maps;
};

fn token(kind: Kind, start: u32, end: u32) Token {
    return .{ .kind = kind, .at = .{ .start = start, .end = end } };
}

/// The byte at `at`, or 0 behind the end. No token contains a 0, so no caller has to ask for the end separately.
fn peek(text: []const u8, at: u32) u8 {
    return if (at < text.len) text[at] else 0;
}

/// How many bytes the character at `at` has, so that a message can show `€` as a whole. A byte that begins no character
/// counts as one.
fn characterLength(text: []const u8, at: u32) u32 {
    const length = std.unicode.utf8ByteSequenceLength(text[at]) catch return 1;
    if (at + length > text.len or !std.unicode.utf8ValidateSlice(text[at..][0..length])) return 1;
    return length;
}

fn lineEnd(text: []const u8, from: u32) u32 {
    return @intCast(std.mem.indexOfScalarPos(u8, text, from, '\n') orelse text.len);
}

fn isLetter(byte: u8) bool {
    return std.ascii.isAlphabetic(byte);
}

fn isLetterOrDigit(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte);
}

fn isNamePart(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn isOneOf(byte: u8, comptime set: []const u8) bool {
    return std.mem.indexOfScalar(u8, set, byte) != null;
}

/// Checks the kinds of all tokens of `text`, without the one for the end.
fn expectKinds(text: []const u8, kinds: []const Kind) !void {
    var at: u32 = 0;
    for (kinds) |kind| {
        const next = code(text, at);
        try std.testing.expectEqual(kind, next.kind);
        at = next.at.end;
    }
    try std.testing.expectEqual(Kind.end, code(text, at).kind);
}

test "blanks and comments are left out" {
    try expectKinds("let age = 42; // years\n", &.{ .let, .name, .@"=", .number, .@";" });
    try expectKinds("a / b // c / d", &.{ .name, .@"/", .name });
    try expectKinds("/// for people\nfn", &.{.@"fn"});
    try expectKinds("", &.{});
}

test "the longest sign wins, except for two closing brackets of types" {
    try expectKinds("a <= b << c <<= d", &.{ .name, .@"<=", .name, .@"<<", .name, .@"<<=", .name });
    try expectKinds(". .. ... ..= ?. ?? ?", &.{ .@".", .@"..", .@"...", .@"..=", .@"?.", .@"??", .@"?" });
    try expectKinds("List<List<int>>", &.{ .name, .@"<", .name, .@"<", .name, .@">", .@">" });
    try expectKinds("a >>= b >= c", &.{ .name, .@">>=", .name, .@">=", .name });
    try expectKinds("=== => ->", &.{ .@"==", .@"=", .@"=>", .@"->" });
}

test "only a whole word is a word of the language" {
    try expectKinds("let letter _let let2", &.{ .let, .name, .name, .name });
    try std.testing.expectEqual(@as(usize, 35), words.keys().len);
}

test "numbers have the form of the grammar" {
    for ([_][]const u8{ "0", "1_000_000", "0xFF_ff", "0b1010", "0.5", "1e9", "1.5e-3", "19.99m", "2m" }) |text| {
        try expectKinds(text, &.{.number});
    }
    try expectKinds("1..5", &.{ .number, .@"..", .number });
    try expectKinds("1.abs", &.{ .number, .@".", .name });
    try expectKinds("12abc", &.{ .number, .name });
    try expectKinds("0x", &.{ .number, .name });
    try expectKinds("1e", &.{ .number, .name });
}

test "texts and characters, whole and broken ones" {
    try expectKinds("\"say \\\"hi\\\"\" \"\"", &.{ .text, .text });
    try expectKinds("\"open\nlet", &.{ .open_text, .let });
    try expectKinds("\"open\\\nlet", &.{ .open_text, .let });
    try expectKinds("\"open\\", &.{.open_text});
    try expectKinds("'/' '\\n' '\\'' 'é'", &.{ .character, .character, .character, .character });
    try expectKinds("'abc' '' ;", &.{ .wrong_character, .wrong_character, .@";" });
    try expectKinds("' ;", &.{ .wrong_character, .@";" });
    // One message for a sign of several bytes, not one for each byte.
    try expectKinds("5 € 3", &.{ .number, .unknown, .number });
}

test "the pieces of a template" {
    const text = "a $ \\${b}${c}`";
    const first = template(text, 0);
    try std.testing.expectEqual(Kind.template_text, first.kind);
    try std.testing.expectEqualStrings("a $ \\${b}", text[first.at.start..first.at.end]);
    try std.testing.expectEqual(Kind.@"${", template(text, first.at.end).kind);
    try std.testing.expectEqual(Kind.@"`", template(text, 13).kind);
    try std.testing.expectEqual(Kind.end, template(text, 14).kind);
}

test "names in markup" {
    const text = "my-button forms.Input hx-on:click";
    try std.testing.expectEqual(@as(u32, 9), tag(text, 0).at.end);
    try std.testing.expectEqual(@as(u32, 21), tag(text, 9).at.end);
    try std.testing.expectEqual(@as(u32, 33), property(text, 21).at.end);
    try std.testing.expectEqual(Kind.@">", tag(">", 0).kind);
    try std.testing.expectEqual(@as(u32, 4), contentEnd("it's<b>", 0));
}

test "a description stands directly in front of what it describes" {
    const text = "/// old\n\n/// one\n/// two\nfn";
    const found = description(text, 0, 25).?;
    try std.testing.expectEqualStrings("/// one\n/// two", text[found.start..found.end]);
    try std.testing.expectEqual(null, description("/// a\n// b\nfn", 0, 11));
    try std.testing.expectEqual(null, description("  fn", 0, 2));
}

test "random input: tokens never overlap, and the lexer always comes to an end" {
    const alphabet = "a1 \n\"'`\\/<>=.${}?!-_xeme\xe2\x82\xac";
    var random: std.Random.DefaultPrng = .init(1);
    for (0..20_000) |_| {
        var text: [24]u8 = undefined;
        for (&text) |*byte| byte.* = alphabet[random.random().uintLessThan(usize, alphabet.len)];
        inline for (.{ code, template, tag, property }) |read| {
            var at: u32 = 0;
            while (true) {
                const next = read(&text, at);
                try std.testing.expect(next.at.start >= at and next.at.end <= text.len);
                if (next.kind == .end) break;
                try std.testing.expect(next.at.end > next.at.start);
                at = next.at.end;
            }
        }
    }
}

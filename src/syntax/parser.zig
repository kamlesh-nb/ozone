//! Tokens to a tree: the core of the parser, and the only file that others call.
//!
//! `parse` reads a whole file and gives its tree, or the first message. The grammar itself is spread over
//! `declarations.zig`, `written_types.zig`, `statements.zig`, `expressions.zig` and `markup.zig`, with a function for each rule
//! of `docs/ozone.ebnf`. What all of them need is here: the token that comes next, the ways to take it or to refuse it, trying
//! something and going back, and the limit of depth.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const lexer = @import("lexer.zig");
const hints = @import("hints.zig");
const tree = @import("tree.zig");
const declarations = @import("declarations.zig");
const expressions = @import("expressions.zig");

/// `Refused` says that the program does not fit the grammar. The message is then in `Parser.fault`, unless the parser is
/// only trying something.
pub const Error = error{ Refused, OutOfMemory };

/// How deep a program can be nested. All later stages walk down the tree by calling themselves, so without a limit a strange
/// program would use up their stack.
const most_levels = 1000;
/// How many parts one expression can have. `a + b + c + ..` is not nested for a reader, but each part makes its tree deeper.
const most_parts = 5000;

/// What `parse` gives back.
pub const Result = union(enum) { file: tree.File, fault: messages.Message };

/// Reads a file. The tree and the text of a message are made with `arena`, and are valid as long as it and the source are.
pub fn parse(arena: std.mem.Allocator, source: files.Source) error{OutOfMemory}!Result {
    const text = source.counted();
    const nothing: lexer.Token = .{ .kind = .end, .at = .{ .start = source.start, .end = source.start } };
    var parser: Parser = .{ .arena = arena, .text = text, .token = lexer.code(text, source.start), .before = nothing };
    const file = declarations.file(&parser) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return .{ .fault = parser.bestFault() },
    };
    return .{ .file = file };
}

pub const Parser = struct {
    arena: std.mem.Allocator,
    /// See `files.Source.counted`: nothing may be read in front of the place where the file begins.
    text: []const u8,
    /// The token that comes next. It has been read, but not taken.
    token: lexer.Token,
    /// The last token that was taken. A missing `;` is reported at its end.
    before: lexer.Token,
    /// How many statements, expressions, types and tags are open around this place.
    levels: u32 = 0,
    /// How many parts the expression has that is being read.
    parts: u32 = 0,
    /// Above 0 while something is only tried. No messages are made then, as another way may still fit.
    trying: u32 = 0,
    /// What is wrong with the program, once a function has returned `Refused`.
    fault: ?messages.Message = null,
    /// The expressions that were read while trying, by the offset where they begin. Without it, each level of nesting could
    /// double the work.
    known: std.AutoHashMapUnmanaged(u32, Known) = .empty,
    /// Where a value behind `?? return` was tried and did not fit. See `bestFault`.
    doubtful: ?Place = null,
    /// Markup or an `if` that a statement has already read, and that the next expression begins with.
    given: ?*tree.Expression = null,
    /// Whether a type behind `as` is being read. Only there can a `<` behind its name also be a comparison.
    in_cast: bool = false,
    /// The last result of the grammar's rule `suffixed`. Only such a value can stand in front of a `=`.
    assignable: ?*tree.Expression = null,

    /// What is known about an expression that was read before: the place behind it, or null if there is none.
    pub const Known = struct { found: ?struct { expression: *tree.Expression, behind: Place, assignable: ?*tree.Expression } };
    /// A place in the source to which the parser can go back.
    pub const Place = struct { token: lexer.Token, before: lexer.Token };

    // ---- Taking tokens ----

    /// Takes the next token, whatever it is.
    pub fn take(parser: *Parser) lexer.Token {
        const taken = parser.token;
        parser.before = taken;
        parser.token = lexer.code(parser.text, taken.at.end);
        return taken;
    }

    pub fn at(parser: *const Parser, kind: lexer.Kind) bool {
        return parser.token.kind == kind;
    }

    /// Takes the next token if it is a `kind`, and says whether it did.
    pub fn takeIf(parser: *Parser, kind: lexer.Kind) bool {
        if (parser.token.kind != kind) return false;
        _ = parser.take();
        return true;
    }

    /// Takes a sign or word that has to stand here.
    pub fn need(parser: *Parser, kind: lexer.Kind) Error!lexer.Token {
        if (parser.token.kind == kind) return parser.take();
        return parser.unexpected(if (kind == .@"{") .block else .sign, "`{s}`", .{@tagName(kind)});
    }

    /// Takes the `;` that ends a statement (GA4). A missing one is reported behind the statement, and not where the next one
    /// begins, which is often another line.
    pub fn needSemicolon(parser: *Parser) Error!void {
        if (parser.takeIf(.@";")) return;
        if (parser.trying > 0) return error.Refused;
        if (hints.find(parser.text, parser.before, parser.token, .semicolon)) |hint| return parser.refuse(.expected_other, parser.token.at, "{s}", .{hint.what}, hint.help);
        const end = parser.before.at.end;
        return parser.refuse(.missing_semicolon, .{ .start = end, .end = end }, "a `;` is missing behind {s}", .{try parser.describe(parser.before)}, "every statement without a block ends with `;`");
    }

    /// Takes a name that the program chose. `what` says what it is for, such as "the name of the struct".
    pub fn name(parser: *Parser, what: []const u8) Error!tree.Name {
        if (parser.at(.name)) return parser.nameFrom(parser.take());
        if (parser.token.kind.isWord()) {
            const range = parser.token.at;
            return parser.refuse(.reserved_word, range, "`{s}` belongs to the language and cannot be {s}", .{ parser.slice(range), what }, "choose another name");
        }
        return parser.unexpected(.name, "{s}", .{what});
    }

    /// Takes a name where every word is allowed: behind a dot, and as the name of a function (F8a).
    pub fn anyWord(parser: *Parser, what: []const u8) Error!tree.Name {
        if (parser.token.kind.isWord()) return parser.nameFrom(parser.take());
        return parser.name(what);
    }

    /// Whether the next token is the name `word`. Words such as `from`, `init` and `union` only mean something in one place and
    /// are ordinary names everywhere else.
    pub fn atName(parser: *const Parser, word: []const u8) bool {
        return parser.at(.name) and std.mem.eql(u8, parser.slice(parser.token.at), word);
    }

    pub fn nameFrom(parser: *const Parser, token: lexer.Token) tree.Name {
        return .{ .text = parser.slice(token.at), .at = token.at };
    }

    /// Whether `@os` or `@arch` comes next. Both are one word of the grammar, although the lexer gives two tokens.
    pub fn atTarget(parser: *const Parser, comptime word: []const u8) bool {
        if (!parser.at(.@"@")) return false;
        const next = lexer.code(parser.text, parser.token.at.end);
        return next.kind == .name and next.at.start == parser.token.at.end and std.mem.eql(u8, parser.slice(next.at), word);
    }

    /// The kind of the token behind the next one.
    pub fn second(parser: *const Parser) lexer.Kind {
        return lexer.code(parser.text, parser.token.at.end).kind;
    }

    // ---- Places ----

    pub fn place(parser: *const Parser) Place {
        return .{ .token = parser.token, .before = parser.before };
    }

    pub fn goTo(parser: *Parser, to: Place) void {
        parser.token = to.token;
        parser.before = to.before;
    }

    /// Goes on with ordinary code at the end of a token that `lexer.template`, `lexer.tag` or `lexer.property` has read.
    pub fn continueBehind(parser: *Parser, token: lexer.Token) void {
        parser.before = token;
        parser.token = lexer.code(parser.text, token.at.end);
    }

    /// Where the next expression begins: at the next token, or at what is in `given` and has been read already.
    pub fn startOfNext(parser: *const Parser) u32 {
        return if (parser.given) |given| given.at.start else parser.token.at.start;
    }

    /// The range from `start` to the end of the last token that was taken.
    pub fn from(parser: *const Parser, start: u32) files.Range {
        return .{ .start = start, .end = @max(start, parser.before.at.end) };
    }

    pub fn slice(parser: *const Parser, range: files.Range) []const u8 {
        return parser.text[range.start..range.end];
    }

    /// The comment with `///` in front of the next token.
    pub fn description(parser: *const Parser) ?files.Range {
        return lexer.description(parser.text, parser.before.at.end, parser.token.at.start);
    }

    /// Tries `rule`. If it does not fit, the parser goes back to where it was and the result is null. The grammar needs this in
    /// a few places where the beginning does not show what follows, as in `a < b` and `a<b>(c)`.
    pub fn attempt(parser: *Parser, comptime T: type, rule: *const fn (*Parser) Error!T) error{OutOfMemory}!?T {
        const start = parser.place();
        const levels = parser.levels;
        const parts = parser.parts;
        parser.trying += 1;
        defer parser.trying -= 1;
        return rule(parser) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => {
                parser.goTo(start);
                parser.levels = levels;
                parser.parts = parts;
                parser.given = null;
                return null;
            },
        };
    }

    // ---- Depth ----

    /// Goes one level down. Each call has a `parser.up()` after it.
    pub fn down(parser: *Parser) Error!void {
        if (parser.levels >= most_levels) {
            return parser.refuse(.too_deep, parser.token.at, "this is nested more than {d} times", .{most_levels}, "move a part into a function of its own");
        }
        parser.levels += 1;
    }

    pub fn up(parser: *Parser) void {
        parser.levels -= 1;
    }

    /// Counts one more part of the expression that is being read.
    pub fn countPart(parser: *Parser) Error!void {
        parser.parts += 1;
        if (parser.parts > most_parts) {
            return parser.refuse(.too_deep, parser.token.at, "this expression has more than {d} parts", .{most_parts}, "move a part into a variable or a function of its own");
        }
    }

    // ---- Refusing ----

    /// Refuses the next token. `what` names what should stand there instead. A hint for a habit from another language goes first,
    /// as it says more.
    pub fn unexpected(parser: *Parser, expected: hints.Expected, comptime what: []const u8, args: anytype) Error {
        if (parser.trying > 0) return error.Refused;
        const token = parser.token;
        switch (token.kind) {
            .open_text => return parser.refuse(.text_not_closed, token.at, "this text does not end on its line", .{}, "add the `\"`, or use `` ` `` for a text over several lines"),
            .wrong_character => return parser.refuse(.several_characters, token.at, "one character has to stand between two `'`", .{}, "use `\"` for a text"),
            else => {},
        }
        if (hints.find(parser.text, parser.before, token, expected)) |hint| return parser.refuse(.expected_other, token.at, "{s}", .{hint.what}, hint.help);
        const found = try parser.describe(token);
        return parser.refuse(.expected_other, token.at, what ++ " is expected here, not {s}", args ++ .{found}, "");
    }

    /// Ends the parsing with a message, or only ends the attempt if something is being tried.
    pub fn refuse(parser: *Parser, number: messages.Number, range: files.Range, comptime what: []const u8, args: anytype, help: []const u8) Error {
        if (parser.trying == 0) {
            parser.fault = .{ .number = number, .at = range, .what = try std.fmt.allocPrint(parser.arena, what, args), .help = help };
        }
        return error.Refused;
    }

    /// The message for a program that was refused. If a `return` behind `??` or `catch` was read without the value that seemed to
    /// follow, that value was most likely meant, and its own message says more than the one about what came later.
    fn bestFault(parser: *Parser) messages.Message {
        const last = parser.fault.?;
        const start = parser.doubtful orelse return last;
        parser.goTo(start);
        parser.levels = 0;
        _ = expressions.expression(parser) catch {};
        // A fault further on has nothing to do with that value.
        return if (parser.fault.?.at.start > last.at.start) parser.fault.? else last;
    }

    /// A token as a message names it.
    fn describe(parser: *const Parser, token: lexer.Token) error{OutOfMemory}![]const u8 {
        return switch (token.kind) {
            .end => "the end of the file",
            .text, .open_text => "a text",
            .template_text => "the text of a template",
            else => std.fmt.allocPrint(parser.arena, "`{s}`", .{parser.slice(token.at)}),
        };
    }

    // ---- Nodes ----

    /// Puts a node into the arena.
    pub fn make(parser: *Parser, value: anytype) error{OutOfMemory}!*@TypeOf(value) {
        const node = try parser.arena.create(@TypeOf(value));
        node.* = value;
        return node;
    }
};

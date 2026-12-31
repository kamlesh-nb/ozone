//! KYX, the markup in files that end with `.kx`: the part "KYX" of the grammar.
//!
//! This is where the parser chooses how the lexer reads. The name of a tag can have a `-`, and between two tags everything up to
//! the next `<` or `{` is text, also a `'` or `//`. What the elements mean, and which components exist, is no question of the
//! grammar and is answered in `expand/`.

const std = @import("std");
const files = @import("../source/files.zig");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const statements = @import("statements.zig");
const expressions = @import("expressions.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;

/// `markup`: an element with everything in it, or a group between `<>` and `</>`.
pub fn element(parser: *Parser) Error!*tree.Markup {
    try parser.down();
    defer parser.up();
    const start = parser.token.at.start;
    if (parser.at(.@"<>")) {
        const inside = try children(parser, null);
        return parser.make(tree.Markup{ .at = parser.from(start), .tag = null, .properties = &.{}, .children = inside });
    }
    if (!parser.at(.@"<")) return parser.unexpected(.sign, "a tag", .{});
    const name = try tagName(parser, "the name of a tag");
    var properties: std.ArrayList(tree.Property) = .empty;
    while (true) {
        if (parser.takeIf(.@"/>")) return parser.make(tree.Markup{ .at = parser.from(start), .tag = name, .properties = properties.items, .children = &.{} });
        if (closesTag(parser)) break;
        try properties.append(parser.arena, try property(parser));
    }
    const inside = try children(parser, name);
    return parser.make(tree.Markup{ .at = parser.from(start), .tag = name, .properties = properties.items, .children = inside });
}

/// Whether the next character is the `>` of a tag. A text such as `= 5` can follow directly, which the lexer would join to `>=`,
/// so the token is cut down to its first character.
fn closesTag(parser: *Parser) bool {
    const at = parser.token.at;
    if (parser.text.len <= at.start or parser.text[at.start] != '>') return false;
    parser.token = .{ .kind = .@">", .at = .{ .start = at.start, .end = at.start + 1 } };
    return true;
}

/// Reads the name behind the `<` or `</` that comes next.
fn tagName(parser: *Parser, comptime what: []const u8) Error!tree.Name {
    const sign = parser.token;
    const name = lexer.tag(parser.text, sign.at.end);
    if (name.kind != .tag) {
        _ = parser.take();
        return parser.unexpected(.name, what, .{});
    }
    parser.continueBehind(name);
    return parser.nameFrom(name);
}

/// `property`: `disabled`, `class="wide"`, `value={name}` or `{rest}`.
fn property(parser: *Parser) Error!tree.Property {
    if (parser.takeIf(.@"{")) {
        const all = try expressions.expression(parser);
        _ = try parser.need(.@"}");
        return .{ .all = all };
    }
    const token = lexer.property(parser.text, parser.token.at.start);
    if (token.kind != .property) return parser.unexpected(.sign, "an attribute, `>` or `/>`", .{});
    parser.continueBehind(token);
    const name = parser.nameFrom(token);
    if (!parser.takeIf(.@"=")) return .{ .alone = name };
    if (parser.at(.text)) return .{ .text = .{ .name = name, .text = parser.slice(parser.take().at) } };
    if (!parser.takeIf(.@"{")) return parser.unexpected(.sign, "a text or a value in `{{ }}`", .{});
    const value = try expressions.expression(parser);
    _ = try parser.need(.@"}");
    return .{ .value = .{ .name = name, .value = value } };
}

/// Reads everything between a tag and its closing tag, and that one as well. The next token is the `>` or `<>` in front of it.
fn children(parser: *Parser, name: ?tree.Name) Error![]const tree.Child {
    var found: std.ArrayList(tree.Child) = .empty;
    const opening = parser.take();
    while (true) {
        const start = parser.before.at.end;
        const end = lexer.contentEnd(parser.text, start);
        if (end > start) {
            const range: files.Range = .{ .start = start, .end = end };
            parser.continueBehind(.{ .kind = .template_text, .at = range });
            try found.append(parser.arena, .{ .text = parser.slice(range) });
        }
        switch (parser.token.kind) {
            .@"</" => {
                try closingTag(parser, name);
                return found.items;
            },
            .@"<", .@"<>" => try found.append(parser.arena, .{ .markup = try element(parser) }),
            .@"{" => try found.append(parser.arena, try codeChild(parser)),
            // A `}` cannot stand in a text, so it nearly always belongs to the code around an element that was left open.
            .end, .@"}" => return notClosed(parser, name, if (name) |tag| tag.at else opening.at),
            else => return parser.unexpected(.sign, "a tag or a text", .{}),
        }
    }
}

/// `{ .. }` between two tags: a value, or a statement that makes markup.
fn codeChild(parser: *Parser) Error!tree.Child {
    _ = parser.take();
    const child: tree.Child = switch (parser.token.kind) {
        .@"if" => switch (try statements.ifStatementOrValue(parser)) {
            .statement => |found| .{ .statement = found },
            .value => |found| .{ .value = found },
        },
        .@"for" => .{ .statement = try statements.forLoop(parser) },
        .@"while" => .{ .statement = try statements.whileLoop(parser) },
        .@"switch" => .{ .statement = try statements.switchOver(parser) },
        else => .{ .value = try expressions.expression(parser) },
    };
    // The text behind the `}` begins at once, so nothing may be read as code there before `children` has looked at it.
    _ = try parser.need(.@"}");
    return child;
}

/// `</p>` or `</>`. The grammar cannot say that the names are the same, so it is checked here: only the parser knows which
/// element is open.
fn closingTag(parser: *Parser, name: ?tree.Name) Error!void {
    const wanted = name orelse {
        const sign = parser.token;
        _ = parser.take();
        if (!closesTag(parser)) return parser.refuse(.markup_not_closed, sign.at, "`<>` is closed by `</>`", .{}, "write `</>` here, or close the inner element first");
        _ = parser.take();
        return;
    };
    const start = parser.token.at;
    const found = lexer.tag(parser.text, start.end);
    if (found.kind != .tag) return notClosed(parser, name, wanted.at);
    parser.continueBehind(found);
    if (!std.mem.eql(u8, parser.slice(found.at), wanted.text)) {
        return parser.refuse(.markup_not_closed, start, "`</{s}>` does not close `<{s}>`", .{ parser.slice(found.at), wanted.text }, "close the inner element first, or write `/>` if it is empty");
    }
    if (!closesTag(parser)) return parser.unexpected(.sign, "`>`", .{});
    _ = parser.take();
}

fn notClosed(parser: *Parser, name: ?tree.Name, range: files.Range) Error {
    const tag = if (name) |given| given.text else "";
    return parser.refuse(.markup_not_closed, range, "`<{s}>` is not closed", .{tag}, "add the closing tag, or write `/>` if the element is empty; a `}` in its text is written `{\"}\"}`");
}

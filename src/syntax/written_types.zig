//! Types as they are written in a program: the part "Types" of the grammar.
//!
//! The name of the file says "written" because the folder `types/` works with something else, the table of the types that a
//! program really has. Here, `Usr` is as good a type as `User`.

const std = @import("std");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;

/// `type`: everything that can stand behind a `:`.
pub fn written(parser: *Parser) Error!*tree.Type {
    try parser.down();
    defer parser.up();
    const start = parser.token.at.start;
    if (parser.takeIf(.@"?")) {
        const inner = try written(parser);
        return parser.make(tree.Type{ .at = parser.from(start), .kind = .{ .optional = inner } });
    }
    const first = try plain(parser);
    if (!parser.takeIf(.@"!")) return first;
    const value = try written(parser);
    return parser.make(tree.Type{ .at = parser.from(start), .kind = .{ .failing = .{ .exception = first, .value = value } } });
}

/// `: type`, or null if there is no `:`.
pub fn behindColon(parser: *Parser) Error!?*tree.Type {
    return if (parser.takeIf(.@":")) try written(parser) else null;
}

/// `plain_type`: a type without `?` and `!`, with the lengths of arrays behind it.
fn plain(parser: *Parser) Error!*tree.Type {
    const start = parser.token.at.start;
    var result = switch (parser.token.kind) {
        .async, .@"(" => try functionOrGroup(parser),
        .@"*" => blk: {
            _ = parser.take();
            const pointed = try named(parser);
            break :blk try parser.make(tree.Type{ .at = parser.from(start), .kind = .{ .pointer = pointed } });
        },
        .name => try parser.make(tree.Type{ .at = parser.token.at, .kind = .{ .named = try named(parser) } }),
        else => return parser.unexpected(.type, "a type", .{}),
    };
    result.at = parser.from(start);
    while (arrayLengthFollows(parser)) {
        _ = parser.take();
        const length = parser.nameFrom(parser.take());
        _ = parser.take();
        result = try parser.make(tree.Type{ .at = parser.from(start), .kind = .{ .array = .{ .element = result, .length = length } } });
    }
    return result;
}

/// Whether `[N]` follows. All three tokens are looked at before the first is taken, because `x as T[i + 1]` reads an element of
/// `x as T`.
fn arrayLengthFollows(parser: *const Parser) bool {
    if (!parser.at(.@"[")) return false;
    const length = lexer.code(parser.text, parser.token.at.end);
    if (length.kind != .number and length.kind != .name) return false;
    return lexer.code(parser.text, length.at.end).kind == .@"]";
}

/// `(int) -> int` or `(int)`. The two begin alike, so the brackets are read once, and the sign behind them decides.
fn functionOrGroup(parser: *Parser) Error!*tree.Type {
    const start = parser.token.at.start;
    const is_async = parser.takeIf(.async);
    _ = try parser.need(.@"(");
    var inside: std.ArrayList(*tree.Type) = .empty;
    if (!parser.at(.@")")) {
        try inside.append(parser.arena, try written(parser));
        while (parser.takeIf(.@",")) try inside.append(parser.arena, try written(parser));
    }
    _ = try parser.need(.@")");
    if (!is_async and inside.items.len == 1 and !parser.at(.@"->") and !parser.at(.@"=>")) {
        return parser.make(tree.Type{ .at = parser.from(start), .kind = .{ .group = inside.items[0] } });
    }
    _ = try parser.need(.@"->");
    const result = try written(parser);
    return parser.make(tree.Type{ .at = parser.from(start), .kind = .{ .function = .{ .is_async = is_async, .parameters = inside.items, .result = result } } });
}

/// `named_type`: `shop.Cart<int>`.
pub fn named(parser: *Parser) Error!tree.NamedType {
    const start = parser.token.at.start;
    var path: std.ArrayList(tree.Name) = .empty;
    if (!parser.at(.name)) return parser.unexpected(.type, "the name of a type", .{});
    try path.append(parser.arena, parser.nameFrom(parser.take()));
    while (parser.at(.@".") and parser.second() == .name) {
        _ = parser.take();
        try path.append(parser.arena, parser.nameFrom(parser.take()));
    }
    const arguments: []const *tree.Type = if (!parser.at(.@"<"))
        &.{}
    else if (parser.in_cast)
        // Here the `<` can also compare, as in `x as int < 5`.
        try parser.attempt([]const *tree.Type, list) orelse &.{}
    else
        try list(parser);
    return .{ .at = parser.from(start), .path = path.items, .arguments = arguments };
}

/// `<int, string>`
pub fn list(parser: *Parser) Error![]const *tree.Type {
    _ = try parser.need(.@"<");
    var types: std.ArrayList(*tree.Type) = .empty;
    try types.append(parser.arena, try written(parser));
    while (parser.takeIf(.@",")) try types.append(parser.arena, try written(parser));
    _ = try parser.need(.@">");
    return types.items;
}

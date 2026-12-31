//! Values: the part "Expressions" of the grammar.
//!
//! The grammar has a rule for each line of the table in chapter 16 of the specification, from `catch` down to `*`. Here, the
//! ten lines of ordinary operators are one function with a number for each line, and the ones that work differently have
//! functions of their own.

const std = @import("std");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const declarations = @import("declarations.zig");
const statements = @import("statements.zig");
const written_types = @import("written_types.zig");
const markup = @import("markup.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;

const Expression = tree.Expression;

/// `expression`. What was read while trying something is remembered, so that the parser never reads the same expression again
/// after it has gone back.
pub fn expression(parser: *Parser) Error!*Expression {
    const start = parser.token.at.start;
    const remembers = parser.given == null;
    if (remembers) if (parser.known.get(start)) |known| {
        if (known.found) |found| {
            parser.goTo(found.behind);
            parser.assignable = found.assignable;
            return found.expression;
        }
        // The message is still missing, so what does not fit is read again once nothing is being tried any more.
        if (parser.trying > 0) return error.Refused;
    };
    const result = whole(parser) catch |err| {
        if (err == error.Refused and remembers and parser.trying > 0) try parser.known.put(parser.arena, start, .{ .found = null });
        return err;
    };
    if (remembers and parser.trying > 0) {
        try parser.known.put(parser.arena, start, .{ .found = .{ .expression = result, .behind = parser.place(), .assignable = parser.assignable } });
    }
    return result;
}

/// Reads an expression, with the `catch` that can stand at its end.
fn whole(parser: *Parser) Error!*Expression {
    try parser.down();
    defer parser.up();
    // The parts are counted for each expression alone: an argument is one part of the call around it, however long it is.
    const parts_outside = parser.parts;
    parser.parts = 0;
    defer parser.parts = parts_outside;

    const start = parser.startOfNext();
    const value = try withFallback(parser);
    if (!parser.takeIf(.@"catch")) return value;
    if (parser.at(.@"(")) {
        const behind_catch = parser.place();
        if (try parser.attempt(Caught, namedHandler)) |caught| return finishCatch(parser, start, value, caught);
        // `a catch (b)` gives `b`, and the brackets hold no name for the exception.
        if (try parser.attempt(tree.Otherwise, otherwise)) |other| {
            // No value has a `{` behind it. Somebody wanted `catch (e) { .. }`, about which `namedHandler` has a message.
            if (!parser.at(.@"{")) return finishCatch(parser, start, value, .{ .name = null, .otherwise = other });
        }
        // Neither fits. The first is far more common, so its message is the one to give.
        parser.goTo(behind_catch);
        return finishCatch(parser, start, value, try namedHandler(parser));
    }
    return finishCatch(parser, start, value, .{ .name = null, .otherwise = try otherwise(parser) });
}

const Caught = struct { name: ?tree.Name, otherwise: tree.Otherwise };

/// `(e) ..` behind `catch`.
fn namedHandler(parser: *Parser) Error!Caught {
    _ = try parser.need(.@"(");
    const name = try parser.name("the name for the exception");
    _ = try parser.need(.@")");
    if (parser.at(.@"{")) return parser.refuse(.expected_other, parser.token.at, "`catch` behind a call gives a value and has no block", .{}, "for several statements, write `try { .. } catch (e) { .. }`");
    return .{ .name = name, .otherwise = try otherwise(parser) };
}

fn finishCatch(parser: *Parser, start: u32, value: *Expression, caught: Caught) Error!*Expression {
    return make(parser, start, .{ .caught = .{ .value = value, .name = caught.name, .otherwise = caught.otherwise } });
}

/// `otherwise`: a value, or a way to leave.
fn otherwise(parser: *Parser) Error!tree.Otherwise {
    if (statements.atLeave(parser)) return .{ .leave = try statements.leave(parser, true) };
    return .{ .value = try expression(parser) };
}

fn make(parser: *Parser, start: u32, kind: @FieldType(Expression, "kind")) Error!*Expression {
    return parser.make(Expression{ .at = parser.from(start), .kind = kind });
}

/// Whether an expression can begin with this token. Faulty texts and characters count as well, as the message about them is
/// better than one about a missing `;`.
pub fn canBegin(kind: lexer.Kind) bool {
    return switch (kind) {
        .name, .number, .text, .character, .true, .false, .undefined, .open_text, .wrong_character => true,
        .@"(", .@"[", .@"`", .@"<", .@"<>", .@"@", .@"-", .@"!", .@"~" => true,
        .new, .@"if", .async, .@"try", .await, .spawn => true,
        else => false,
    };
}

// ---- Operators ----

/// `choice_value`: `a ?? b ?? c`, or a chain with `||` and `&&`. The two are not mixed, so whatever follows the first value
/// decides which one it is.
fn withFallback(parser: *Parser) Error!*Expression {
    const start = parser.startOfNext();
    const first = try operators(parser, 3);
    if (!parser.at(.@"??")) return operatorsBehind(parser, start, first, 1);
    var value = first;
    while (parser.takeIf(.@"??")) {
        try parser.countPart();
        const other: tree.Otherwise = if (statements.atLeave(parser)) .{ .leave = try statements.leave(parser, true) } else .{ .value = try operators(parser, 3) };
        value = try make(parser, start, .{ .fallback = .{ .value = value, .otherwise = other } });
    }
    return value;
}

const Operator = struct { sign: tree.Sign, level: u8, tokens: u8 = 1 };

/// The operator that comes next, with its line in the table of the specification: 1 for `||`, which binds loosest, up to 10
/// for `*`.
fn operator(parser: *const Parser) ?Operator {
    return switch (parser.token.kind) {
        .@"||" => .{ .sign = .@"||", .level = 1 },
        .@"&&" => .{ .sign = .@"&&", .level = 2 },
        .@"|" => .{ .sign = .@"|", .level = 3 },
        .@"^" => .{ .sign = .@"^", .level = 4 },
        .@"&" => .{ .sign = .@"&", .level = 5 },
        .@"==" => .{ .sign = .@"==", .level = 6 },
        .@"!=" => .{ .sign = .@"!=", .level = 6 },
        .@"<=" => .{ .sign = .@"<=", .level = 7 },
        .@">=" => .{ .sign = .@">=", .level = 7 },
        .@"<" => .{ .sign = .@"<", .level = 7 },
        // The lexer gives `>>` as two tokens, which touch each other.
        .@">" => if (parser.token.at.end < parser.text.len and parser.text[parser.token.at.end] == '>')
            .{ .sign = .@">>", .level = 8, .tokens = 2 }
        else
            .{ .sign = .@">", .level = 7 },
        .@"<<" => .{ .sign = .@"<<", .level = 8 },
        .@"+" => .{ .sign = .@"+", .level = 9 },
        .@"-" => .{ .sign = .@"-", .level = 9 },
        .@"*" => .{ .sign = .@"*", .level = 10 },
        .@"/" => .{ .sign = .@"/", .level = 10 },
        .@"%" => .{ .sign = .@"%", .level = 10 },
        else => null,
    };
}

/// Reads a value and all operators behind it that bind at least as tightly as `level`.
fn operators(parser: *Parser, level: u8) Error!*Expression {
    const start = parser.startOfNext();
    return operatorsBehind(parser, start, try withSignBefore(parser), level);
}

/// Goes on behind a value that has been read already. The right side takes only operators that bind tighter, so those of the
/// same line go from left to right (GA1).
fn operatorsBehind(parser: *Parser, start: u32, first: *Expression, level: u8) Error!*Expression {
    var left = first;
    while (operator(parser)) |found| {
        if (found.level < level) break;
        try parser.countPart();
        for (0..found.tokens) |_| _ = parser.take();
        const right = try operators(parser, found.level + 1);
        left = try make(parser, start, .{ .between = .{ .sign = found.sign, .left = left, .right = right } });
    }
    return left;
}

/// `unary`: `try`, `await`, `spawn`, `-`, `!` and `~` in front of a value.
fn withSignBefore(parser: *Parser) Error!*Expression {
    if (parser.given != null) return withSuffixes(parser);
    const sign: tree.Before = switch (parser.token.kind) {
        .@"try" => .@"try",
        .await => .await,
        .spawn => .spawn,
        .@"-" => .@"-",
        .@"!" => .@"!",
        .@"~" => .@"~",
        else => return withSuffixes(parser),
    };
    try parser.down();
    defer parser.up();
    const start = parser.take().at.start;
    const value = try withSignBefore(parser);
    return make(parser, start, .{ .before = .{ .sign = sign, .value = value } });
}

/// `suffixed`: a value with calls, positions, fields and casts behind it. They bind tighter than everything else (GA2).
fn withSuffixes(parser: *Parser) Error!*Expression {
    const start = parser.startOfNext();
    var value = try primary(parser);
    while (true) {
        switch (parser.token.kind) {
            .@"(" => {
                const given = try arguments(parser);
                value = try make(parser, start, .{ .call = .{ .function = value, .arguments = given } });
            },
            .@"[" => {
                _ = parser.take();
                const position = try expression(parser);
                _ = try parser.need(.@"]");
                value = try make(parser, start, .{ .element = .{ .of = value, .position = position } });
            },
            .@".", .@"?." => {
                const optional = parser.take().kind == .@"?.";
                const name = try parser.anyWord("the name of a field or method");
                value = try make(parser, start, .{ .member = .{ .of = value, .name = name, .optional = optional } });
            },
            .as => {
                _ = parser.take();
                const outside = parser.in_cast;
                parser.in_cast = true;
                defer parser.in_cast = outside;
                const kind = try written_types.written(parser);
                value = try make(parser, start, .{ .cast = .{ .value = value, .type = kind } });
            },
            .@"<" => {
                const types = try parser.attempt([]const *tree.Type, typesOfCall) orelse break;
                value = try make(parser, start, .{ .with_types = .{ .of = value, .types = types } });
                if (parser.at(.@"{")) {
                    const values = try fieldValues(parser);
                    value = try make(parser, start, .{ .fields = .{ .of = .{ .value = value }, .values = values } });
                }
            },
            else => break,
        }
        try parser.countPart();
    }
    parser.assignable = value;
    return value;
}

/// `<int, string>` in front of `(`, `{` or `.`. Without one of these, the `<` compares two values.
fn typesOfCall(parser: *Parser) Error![]const *tree.Type {
    const outside = parser.in_cast;
    parser.in_cast = false;
    defer parser.in_cast = outside;
    const types = try written_types.list(parser);
    const second = parser.second();
    const fits = parser.at(.@"(") or parser.at(.@"{") or (parser.at(.@".") and (second == .name or second.isWord()));
    return if (fits) types else parser.unexpected(.sign, "`(`", .{});
}

/// `( a, b )`, where a `,` can stand behind the last one.
fn arguments(parser: *Parser) Error![]const *Expression {
    _ = try parser.need(.@"(");
    const given = try listUntil(parser, .@")");
    _ = try parser.need(.@")");
    return given;
}

fn listUntil(parser: *Parser, end: lexer.Kind) Error![]const *Expression {
    var values: std.ArrayList(*Expression) = .empty;
    while (!parser.at(end)) {
        try values.append(parser.arena, try expression(parser));
        if (!parser.takeIf(.@",")) break;
    }
    return values.items;
}

/// `{ x: 1, y: 2 }` behind the name of a struct.
fn fieldValues(parser: *Parser) Error![]const tree.FieldValue {
    _ = try parser.need(.@"{");
    var values: std.ArrayList(tree.FieldValue) = .empty;
    while (!parser.at(.@"}")) {
        const name = try parser.name("the name of a field");
        _ = try parser.need(.@":");
        try values.append(parser.arena, .{ .name = name, .value = try expression(parser) });
        if (!parser.takeIf(.@",")) break;
    }
    _ = try parser.need(.@"}");
    return values.items;
}

// ---- Values without an operator ----

fn primary(parser: *Parser) Error!*Expression {
    if (parser.given) |given| {
        parser.given = null;
        return given;
    }
    const start = parser.token.at.start;
    switch (parser.token.kind) {
        .name => {
            if (parser.atName("sql") and parser.second() == .@"`") {
                _ = parser.take();
                return template(parser, start, true);
            }
            if (try parser.attempt(tree.NamedType, typeWithFields)) |made| {
                const values = try fieldValues(parser);
                return make(parser, start, .{ .fields = .{ .of = .{ .type = made }, .values = values } });
            }
            const name = parser.slice(parser.take().at);
            return make(parser, start, .{ .name = name });
        },
        .number, .character, .text, .true, .false, .undefined => return literal(parser),
        .@"`" => return template(parser, start, false),
        .@"(", .async => {
            if (try parser.attempt(ClosureHead, closureHead)) |head| return closure(parser, start, head);
            _ = try parser.need(.@"(");
            const inside = try expression(parser);
            _ = try parser.need(.@")");
            return make(parser, start, .{ .group = inside });
        },
        .@"[" => return array(parser),
        .@"if" => {
            _ = parser.take();
            _ = try parser.need(.@"(");
            const condition = try expression(parser);
            _ = try parser.need(.@")");
            const then = try expression(parser);
            _ = try parser.need(.@"else");
            const other = try expression(parser);
            return make(parser, start, .{ .choice = .{ .condition = condition, .then = then, .otherwise = other } });
        },
        .new => {
            _ = parser.take();
            const made = try written_types.named(parser);
            const content: tree.Content = if (parser.at(.@"{")) .{ .fields = try fieldValues(parser) } else .{ .arguments = try arguments(parser) };
            return make(parser, start, .{ .make = .{ .type = made, .content = content } });
        },
        .@"@" => {
            try declarations.refuseTarget(parser);
            _ = parser.take();
            const name = try parser.name("the name of an attribute");
            const given = try arguments(parser);
            return make(parser, start, .{ .attribute = .{ .at = parser.from(start), .name = name, .arguments = given } });
        },
        .@"<", .@"<>" => {
            const page = try markup.element(parser);
            return make(parser, start, .{ .markup = page });
        },
        else => return parser.unexpected(.value, "a value", .{}),
    }
}

/// The name of a type in front of `{`, as in `Point { x: 1 }` or `Box<int> { value: 1 }`.
fn typeWithFields(parser: *Parser) Error!tree.NamedType {
    const outside = parser.in_cast;
    parser.in_cast = false;
    defer parser.in_cast = outside;
    const made = try written_types.named(parser);
    return if (parser.at(.@"{")) made else parser.unexpected(.sign, "`{{`", .{});
}

/// `literal`: a value that is written as it is. A `-` can only stand in front of it where no calculation is allowed, as in the
/// cases of an enum; everywhere else it is an operator.
pub fn literal(parser: *Parser) Error!*Expression {
    const start = parser.token.at.start;
    if (parser.at(.@"-") and parser.second() == .number) {
        _ = parser.take();
        const number = parser.slice(parser.take().at);
        const value = try make(parser, parser.before.at.start, .{ .number = number });
        return make(parser, start, .{ .before = .{ .sign = .@"-", .value = value } });
    }
    const word = parser.slice(parser.token.at);
    const kind: @FieldType(Expression, "kind") = switch (parser.token.kind) {
        .number => .{ .number = word },
        .character => .{ .character = word },
        .text => .{ .text = word },
        .true => .{ .truth = true },
        .false => .{ .truth = false },
        .undefined => .missing,
        else => return parser.unexpected(.value, "a number or a text", .{}),
    };
    _ = parser.take();
    return make(parser, start, kind);
}

const ClosureHead = struct { is_async: bool, parameters: []const tree.ClosureName };

/// `(a, b: int) =>`. This is tried first, since `(a)` alone could also be a value in brackets.
fn closureHead(parser: *Parser) Error!ClosureHead {
    const is_async = parser.takeIf(.async);
    _ = try parser.need(.@"(");
    var parameters: std.ArrayList(tree.ClosureName) = .empty;
    if (!parser.at(.@")")) while (true) {
        const name = try parser.name("the name of a parameter");
        try parameters.append(parser.arena, .{ .name = name, .type = try written_types.behindColon(parser) });
        if (!parser.takeIf(.@",")) break;
    };
    _ = try parser.need(.@")");
    _ = try parser.need(.@"=>");
    return .{ .is_async = is_async, .parameters = parameters.items };
}

fn closure(parser: *Parser, start: u32, head: ClosureHead) Error!*Expression {
    const body: @FieldType(tree.Closure, "body") = if (parser.at(.@"{")) .{ .block = try statements.block(parser) } else .{ .value = try expression(parser) };
    return make(parser, start, .{ .closure = .{ .is_async = head.is_async, .parameters = head.parameters, .body = body } });
}

/// `[1, 2, 3]` or `[0; 512]`
fn array(parser: *Parser) Error!*Expression {
    const start = parser.take().at.start;
    if (parser.takeIf(.@"]")) return make(parser, start, .{ .array = &.{} });
    const first = try expression(parser);
    if (parser.takeIf(.@";")) {
        const count = try expression(parser);
        _ = try parser.need(.@"]");
        return make(parser, start, .{ .filled = .{ .value = first, .count = count } });
    }
    var values: std.ArrayList(*Expression) = .empty;
    try values.append(parser.arena, first);
    if (parser.takeIf(.@",")) try values.appendSlice(parser.arena, try listUntil(parser, .@"]"));
    _ = try parser.need(.@"]");
    return make(parser, start, .{ .array = values.items });
}

/// `` `Hello ${name}` ``. The lexer reads the text, and each value is ordinary code up to its `}`.
fn template(parser: *Parser, start: u32, is_sql: bool) Error!*Expression {
    const opening = parser.token;
    var parts: std.ArrayList(tree.Template.Part) = .empty;
    var at = opening.at.end;
    while (true) {
        const piece = lexer.template(parser.text, at);
        parser.continueBehind(piece);
        at = piece.at.end;
        switch (piece.kind) {
            .template_text => try parts.append(parser.arena, .{ .text = parser.slice(piece.at) }),
            .@"`" => return make(parser, start, .{ .template = .{ .is_sql = is_sql, .parts = parts.items } }),
            .@"${" => {
                try parts.append(parser.arena, .{ .value = try expression(parser) });
                at = (try parser.need(.@"}")).at.end;
            },
            .end => return parser.refuse(.text_not_closed, opening.at, "this text does not end", .{}, "add the closing `` ` ``"),
            else => return parser.refuse(.expected_other, piece.at, "a `\\` stands in front of a character", .{}, "write `\\\\` for the sign itself; a line break needs none"),
        }
    }
}

//! What stands in a function: the part "Statements" of the grammar.

const std = @import("std");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const declarations = @import("declarations.zig");
const written_types = @import("written_types.zig");
const expressions = @import("expressions.zig");
const markup = @import("markup.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;

/// `block`: `{ .. }`
pub fn block(parser: *Parser) Error!tree.Block {
    const start = (try parser.need(.@"{")).at.start;
    var statements: std.ArrayList(*tree.Statement) = .empty;
    while (!parser.at(.@"}")) try statements.append(parser.arena, try statement(parser));
    _ = parser.take();
    return .{ .at = parser.from(start), .statements = statements.items };
}

/// `statement`. The first token says which one it is, except that an `if` can also begin a value.
pub fn statement(parser: *Parser) Error!*tree.Statement {
    try parser.down();
    defer parser.up();
    const start = parser.token.at.start;
    switch (parser.token.kind) {
        .@"{" => {
            const inner = try block(parser);
            return finish(parser, start, .{ .block = inner });
        },
        .let, .@"const" => {
            const declared = try variable(parser);
            try parser.needSemicolon();
            return finish(parser, start, .{ .variable = declared });
        },
        .@"if" => switch (try ifStatementOrValue(parser)) {
            .statement => |found| return found,
            .value => |value| {
                const found = try assignmentBehind(parser, start, value);
                try parser.needSemicolon();
                found.at = parser.from(start);
                return found;
            },
        },
        .@"while" => return whileLoop(parser),
        .@"for" => return forLoop(parser),
        .@"switch" => return switchOver(parser),
        .@"try" => if (parser.second() == .@"{") return tryBlock(parser),
        .@"defer", .@"errdefer" => {
            const only_after_exception = parser.take().kind == .@"errdefer";
            const action = if (parser.at(.delete)) try deleteObject(parser) else try expressionOrAssignment(parser);
            try parser.needSemicolon();
            return finish(parser, start, .{ .later = .{ .only_after_exception = only_after_exception, .action = action } });
        },
        .delete => {
            const deleted = try deleteObject(parser);
            try parser.needSemicolon();
            deleted.at = parser.from(start);
            return deleted;
        },
        .@"return", .@"break", .@"continue" => {
            const way = try leave(parser, false);
            try parser.needSemicolon();
            return finish(parser, start, .{ .leave = way });
        },
        .@"@" => if (try declarations.target(parser)) |found| {
            return finish(parser, start, .{ .only = .{ .target = found, .block = try block(parser) } });
        },
        .@"<", .@"<>" => return pageOrExpression(parser),
        .@";" => return parser.refuse(.expected_other, parser.token.at, "there is no statement in front of this `;`", .{}, "remove it"),
        else => {},
    }
    return simpleStatement(parser);
}

/// Makes a statement that begins at `start` and ends with the last token.
fn finish(parser: *Parser, start: u32, kind: @FieldType(tree.Statement, "kind")) Error!*tree.Statement {
    return parser.make(tree.Statement{ .at = parser.from(start), .kind = kind });
}

/// `let` and `const`, without the `;`. Every variable has a value from the start (P2).
pub fn variable(parser: *Parser) Error!tree.Variable {
    const is_constant = parser.take().kind == .@"const";
    const name = try parser.name("the name of a variable");
    const kind = try written_types.behindColon(parser);
    if (parser.at(.@";")) {
        return parser.refuse(.variable_without_value, name.at, "`{s}` has no value", .{name.text}, "give it one where it is declared; if it can be missing, use `?T` and `undefined`");
    }
    _ = try parser.need(.@"=");
    return .{ .is_constant = is_constant, .name = name, .type = kind, .value = try expressions.expression(parser) };
}

/// `assignment` or `expression`, without the `;`. Both begin with a value, so it is read first, and the next sign decides.
fn expressionOrAssignment(parser: *Parser) Error!*tree.Statement {
    const start = parser.startOfNext();
    return assignmentBehind(parser, start, try expressions.expression(parser));
}

/// Makes a statement of a value that has been read already: an assignment if a sign such as `=` or `+=` follows.
fn assignmentBehind(parser: *Parser, start: u32, value: *tree.Expression) Error!*tree.Statement {
    const sign: tree.Sign = switch (parser.token.kind) {
        .@"=" => .@"=",
        .@"+=" => .@"+",
        .@"-=" => .@"-",
        .@"*=" => .@"*",
        .@"/=" => .@"/",
        .@"%=" => .@"%",
        .@"&=" => .@"&",
        .@"|=" => .@"|",
        .@"^=" => .@"^",
        .@"<<=" => .@"<<",
        .@">>=" => .@">>",
        else => return finish(parser, start, .{ .expression = value }),
    };
    // `a + b = c` is refused by the caller, who finds no `;` in front of the `=`.
    if (parser.assignable != value) return finish(parser, start, .{ .expression = value });
    _ = parser.take();
    const new_value = try expressions.expression(parser);
    return finish(parser, start, .{ .assignment = .{ .target = value, .sign = sign, .value = new_value } });
}

/// `delete user`, without the `;`.
fn deleteObject(parser: *Parser) Error!*tree.Statement {
    const start = (try parser.need(.delete)).at.start;
    const object = try expressions.expression(parser);
    return finish(parser, start, .{ .delete = object });
}

/// `leave`: `return`, `break` or `continue`, which can also stand behind `??` and `catch`. There, some tokens do not
/// always begin the value of the `return`: a `(` or `<` can belong to the value around it, an `if` to a `case`, and an `@` to the next
/// field of a struct.
pub fn leave(parser: *Parser, in_value: bool) Error!tree.Leave {
    const word = parser.take();
    return switch (word.kind) {
        .@"break" => .{ .at = word.at, .kind = .stop },
        .@"continue" => .{ .at = word.at, .kind = .next },
        else => {
            const is_unclear = in_value and switch (parser.token.kind) {
                .@"(", .@"<", .@"if", .@"@" => true,
                else => false,
            };
            const behind = parser.place();
            const result = if (!expressions.canBegin(parser.token.kind))
                null
            else if (is_unclear)
                try parser.attempt(*tree.Expression, expressions.expression)
            else
                try expressions.expression(parser);
            if (is_unclear and result == null and parser.trying == 0) parser.doubtful = parser.doubtful orelse behind;
            return .{ .at = parser.from(word.at.start), .kind = .{ .result = result } };
        },
    };
}

pub fn atLeave(parser: *const Parser) bool {
    return parser.at(.@"return") or parser.at(.@"break") or parser.at(.@"continue");
}

/// What an `if` turned out to be.
pub const StatementOrValue = union(enum) { statement: *tree.Statement, value: *tree.Expression };

/// Reads `if (a) b; else c;` as well as `if (a) b else c`. They are the same up to the `;` behind `b`, so this is found out on
/// the way. Reading the beginning twice would double the work with each `if` inside of another one.
pub fn ifStatementOrValue(parser: *Parser) Error!StatementOrValue {
    try parser.down();
    defer parser.up();
    const start = (try parser.need(.@"if")).at.start;
    _ = try parser.need(.@"(");
    const condition = try expressions.expression(parser);
    _ = try parser.need(.@")");
    switch (try branch(parser)) {
        .value => |then| {
            _ = try parser.need(.@"else");
            const otherwise = try expressions.expression(parser);
            // A value like every other one: more can follow, such as a `=`. The statement goes on where the value ends.
            parser.given = try parser.make(tree.Expression{
                .at = parser.from(start),
                .kind = .{ .choice = .{ .condition = condition, .then = then, .otherwise = otherwise } },
            });
            return .{ .value = try expressions.expression(parser) };
        },
        .statement => |then| {
            const otherwise = if (parser.takeIf(.@"else")) try statement(parser) else null;
            return .{ .statement = try finish(parser, start, .{ .condition = .{ .value = condition, .then = then, .otherwise = otherwise } }) };
        },
    }
}

/// What stands behind the condition of an `if`. It is a value if `else` follows without a `;`.
fn branch(parser: *Parser) Error!StatementOrValue {
    const start = parser.token.at.start;
    const found: StatementOrValue = if (parser.at(.@"if"))
        try ifStatementOrValue(parser)
    else if (parser.at(.@"<") or parser.at(.@"<>") or parser.atTarget("os") or parser.atTarget("arch") or !expressions.canBegin(parser.token.kind) or (parser.at(.@"try") and parser.second() == .@"{"))
        .{ .statement = try statement(parser) }
    else blk: {
        const simple = try expressionOrAssignment(parser);
        if (simple.kind == .expression) break :blk .{ .value = simple.kind.expression };
        try parser.needSemicolon();
        simple.at = parser.from(start);
        break :blk .{ .statement = simple };
    };
    if (found == .statement or parser.at(.@"else")) return found;
    const alone = try assignmentBehind(parser, start, found.value);
    try parser.needSemicolon();
    alone.at = parser.from(start);
    return .{ .statement = alone };
}

/// A statement that begins with markup. `<p>a</p>` stands alone and becomes a part of the page; with a `;`, or in front of an
/// operator, it is an expression.
fn pageOrExpression(parser: *Parser) Error!*tree.Statement {
    const start = parser.token.at.start;
    const page = try markup.element(parser);
    if (!parser.at(.@";")) {
        parser.given = try parser.make(tree.Expression{ .at = page.at, .kind = .{ .markup = page } });
        if (try parser.attempt(*tree.Statement, simpleStatement)) |found| return found;
        return finish(parser, start, .{ .markup = page });
    }
    _ = parser.take();
    const value = try parser.make(tree.Expression{ .at = page.at, .kind = .{ .markup = page } });
    return finish(parser, start, .{ .expression = value });
}

/// `expressionOrAssignment` with its `;`, for `attempt`.
fn simpleStatement(parser: *Parser) Error!*tree.Statement {
    const start = parser.startOfNext();
    const found = try expressionOrAssignment(parser);
    try parser.needSemicolon();
    found.at = parser.from(start);
    return found;
}

// ---- Loops and choices ----

/// `while (condition)` and `while (let next = steps.next())`
pub fn whileLoop(parser: *Parser) Error!*tree.Statement {
    const start = parser.take().at.start;
    _ = try parser.need(.@"(");
    var name: ?tree.Name = null;
    if (parser.takeIf(.let)) {
        name = try parser.name("the name of a variable");
        _ = try parser.need(.@"=");
    }
    const value = try expressions.expression(parser);
    _ = try parser.need(.@")");
    const body = try statement(parser);
    return finish(parser, start, .{ .repeat = .{ .name = name, .value = value, .body = body } });
}

/// Both forms of `for`. Only the one that goes through something has an `in`, and it stands behind one name or behind two in
/// brackets.
pub fn forLoop(parser: *Parser) Error!*tree.Statement {
    const start = parser.take().at.start;
    _ = try parser.need(.@"(");
    if (try parser.attempt(EachNames, eachNames)) |names| {
        const from = try expressions.expression(parser);
        const with_last = parser.at(.@"..=");
        const until = if (parser.takeIf(.@"..=") or parser.takeIf(.@"..")) try expressions.expression(parser) else null;
        _ = try parser.need(.@")");
        const body = try statement(parser);
        return finish(parser, start, .{ .each = .{ .first = names.first, .second = names.second, .from = from, .until = until, .with_last = with_last, .body = body } });
    }
    const first = if (parser.at(.@";")) null else try loopStart(parser);
    _ = try parser.need(.@";");
    const condition = if (parser.at(.@";")) null else try expressions.expression(parser);
    _ = try parser.need(.@";");
    const step = if (parser.at(.@")")) null else try expressionOrAssignment(parser);
    _ = try parser.need(.@")");
    const body = try statement(parser);
    return finish(parser, start, .{ .count = .{ .start = first, .condition = condition, .step = step, .body = body } });
}

const EachNames = struct { first: tree.Name, second: ?tree.Name };

/// `name in` or `(key, value) in`
fn eachNames(parser: *Parser) Error!EachNames {
    var names: EachNames = undefined;
    if (parser.takeIf(.@"(")) {
        names.first = try parser.name("the name for the key");
        _ = try parser.need(.@",");
        names.second = try parser.name("the name for the value");
        _ = try parser.need(.@")");
    } else {
        names = .{ .first = try parser.name("the name of a variable"), .second = null };
    }
    _ = try parser.need(.in);
    return names;
}

/// `let i = 0` or `i = 0` at the beginning of a counting loop.
fn loopStart(parser: *Parser) Error!*tree.Statement {
    const start = parser.token.at.start;
    if (parser.at(.let) or parser.at(.@"const")) {
        const word = parser.token;
        const declared = parser.second() == .name;
        if (declared) {
            const name = lexer.code(parser.text, lexer.code(parser.text, word.at.end).at.end);
            if (name.kind == .in) return parser.refuse(.expected_other, word.at, "`for .. in` has no `{s}`", .{@tagName(word.kind)}, "write `for (x in xs) { .. }`");
        }
        const counter = try variable(parser);
        return finish(parser, start, .{ .variable = counter });
    }
    const first = try expressionOrAssignment(parser);
    if (first.kind != .assignment) return parser.unexpected(.sign, "`in` or `=`", .{});
    return first;
}

pub fn switchOver(parser: *Parser) Error!*tree.Statement {
    const start = parser.take().at.start;
    _ = try parser.need(.@"(");
    const value = try expressions.expression(parser);
    _ = try parser.need(.@")");
    _ = try parser.need(.@"{");
    var choices: std.ArrayList(tree.Choice) = .empty;
    while (parser.at(.case)) try choices.append(parser.arena, try choice(parser));
    var default: ?tree.Block = null;
    if (parser.takeIf(.default)) {
        _ = try parser.need(.@":");
        default = try caseBlock(parser);
        if (parser.at(.case)) return parser.refuse(.expected_other, parser.token.at, "`default` is the last one in a `switch`", .{}, "put this `case` in front of it");
    }
    if (!parser.at(.@"}")) return parser.unexpected(.sign, "`case`, `default` or `}}`", .{});
    _ = parser.take();
    return finish(parser, start, .{ .choice = .{ .value = value, .choices = choices.items, .default = default } });
}

/// `case 1, 2 if (ready): { .. }`
fn choice(parser: *Parser) Error!tree.Choice {
    const start = parser.take().at.start;
    var values: std.ArrayList(*tree.Expression) = .empty;
    try values.append(parser.arena, try expressions.expression(parser));
    while (parser.takeIf(.@",")) try values.append(parser.arena, try expressions.expression(parser));
    const guard = if (parser.takeIf(.@"if")) try expressions.expression(parser) else null;
    _ = try parser.need(.@":");
    const body = try caseBlock(parser);
    return .{ .at = parser.from(start), .values = values.items, .guard = guard, .body = body };
}

fn caseBlock(parser: *Parser) Error!tree.Block {
    if (!parser.at(.@"{")) return parser.refuse(.expected_other, parser.token.at, "a `case` needs a block", .{}, "write `case 1: { .. }`; it ends by itself, without `break`");
    return block(parser);
}

fn tryBlock(parser: *Parser) Error!*tree.Statement {
    const start = parser.take().at.start;
    const tried = try block(parser);
    _ = try parser.need(.@"catch");
    _ = try parser.need(.@"(");
    const name = try parser.name("the name for the exception");
    _ = try parser.need(.@")");
    const handler = try block(parser);
    return finish(parser, start, .{ .attempt = .{ .block = tried, .name = name, .handler = handler } });
}

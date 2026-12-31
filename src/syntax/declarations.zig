//! What stands at the top of a file: imports, functions, structs and the like. The parts "Files", "Functions" and "Types that
//! a program declares" of the grammar.

const std = @import("std");
const Range = @import("../source/files.zig").Range;
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const written_types = @import("written_types.zig");
const statements = @import("statements.zig");
const expressions = @import("expressions.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;

/// `file`: everything up to the end of the text.
pub fn file(parser: *Parser) Error!tree.File {
    var items: std.ArrayList(tree.TopItem) = .empty;
    while (!parser.at(.end)) try items.append(parser.arena, try topItem(parser));
    return .{ .items = items.items };
}

/// `top_item`. The attributes and `pub` are read first, as they can stand in front of most declarations.
fn topItem(parser: *Parser) Error!tree.TopItem {
    const description = parser.description();
    const start = parser.token.at.start;
    if (try target(parser)) |found| {
        try parser.down();
        defer parser.up();
        _ = parser.take();
        var items: std.ArrayList(tree.TopItem) = .empty;
        while (!parser.at(.@"}")) try items.append(parser.arena, try topItem(parser));
        _ = parser.take();
        return .{ .at = parser.from(start), .description = description, .kind = .{ .only = .{ .target = found, .items = items.items } } };
    }
    const attributes = try attributeList(parser);
    const is_public = parser.takeIf(.@"pub");
    const kind: tree.TopItem.Kind = switch (parser.token.kind) {
        .import => if (attributes.len == 0) .{ .import = try import(parser) } else return parser.unexpected(.sign, "a declaration", .{}),
        .async, .@"fn" => .{ .function = try function(parser) },
        .@"extern" => .{ .c_function = try cFunction(parser) },
        .@"struct" => .{ .structure = try structure(parser) },
        .@"enum" => .{ .enumeration = try enumeration(parser, false) },
        .trait => .{ .trait = try traitDeclaration(parser) },
        .@"const" => .{ .constant = try constant(parser) },
        else => if (parser.atName("exception"))
            .{ .enumeration = try enumeration(parser, true) }
        else if (parser.atName("union"))
            .{ .c_union = try cUnion(parser) }
        else if (parser.atName("component"))
            .{ .component = try component(parser) }
        else
            return noDeclaration(parser, is_public),
    };
    return .{ .at = parser.from(start), .description = description, .attributes = attributes, .is_public = is_public, .kind = kind };
}

/// The message for something that begins no declaration.
fn noDeclaration(parser: *Parser, is_public: bool) Error {
    if (parser.before.kind == .async) return parser.unexpected(.sign, "`fn`", .{});
    if (is_public) return parser.unexpected(.sign, "a declaration such as `fn` or `struct`", .{});
    if (parser.at(.let)) return parser.refuse(.expected_other, parser.token.at, "a variable stands inside of a function", .{}, "outside of functions, write `const`");
    return parser.unexpected(.sign, "a declaration such as `fn`, `struct` or `import`", .{});
}

/// `import std.mem;`, `import { List } from std.containers;` and `import * as m from std.mem;`
fn import(parser: *Parser) Error!tree.Import {
    _ = try parser.need(.import);
    if (parser.takeIf(.@"{")) {
        var names: std.ArrayList(tree.ImportName) = .empty;
        while (true) {
            const name = try parser.name("a name to import");
            const as = if (parser.takeIf(.as)) try parser.name("the new name") else null;
            try names.append(parser.arena, .{ .name = name, .as = as });
            if (!parser.takeIf(.@",") or parser.at(.@"}")) break;
        }
        _ = try parser.need(.@"}");
        const from = try fromPath(parser);
        return .{ .path = from, .what = .{ .names = names.items } };
    }
    if (parser.takeIf(.@"*")) {
        _ = try parser.need(.as);
        const name = try parser.name("the name for the module");
        const from = try fromPath(parser);
        return .{ .path = from, .what = .{ .module_as = name } };
    }
    const module = try path(parser);
    try parser.needSemicolon();
    return .{ .path = module, .what = .module };
}

/// `from path ;`
fn fromPath(parser: *Parser) Error![]const tree.Name {
    if (!parser.atName("from")) return parser.unexpected(.sign, "`from`", .{});
    _ = parser.take();
    const module = try path(parser);
    try parser.needSemicolon();
    return module;
}

fn path(parser: *Parser) Error![]const tree.Name {
    var names: std.ArrayList(tree.Name) = .empty;
    try names.append(parser.arena, try parser.name("the name of a module"));
    while (parser.takeIf(.@".")) try names.append(parser.arena, try parser.name("the name of a module"));
    return names.items;
}

/// `{ attribute }`: any number of `@name` and `@name(..)`.
fn attributeList(parser: *Parser) Error![]const tree.Attribute {
    var found: std.ArrayList(tree.Attribute) = .empty;
    while (parser.at(.@"@")) {
        try refuseTarget(parser);
        const start = parser.take().at.start;
        const name = try parser.name("the name of an attribute");
        var arguments: std.ArrayList(*tree.Expression) = .empty;
        if (parser.takeIf(.@"(")) {
            if (!parser.at(.@")")) {
                try arguments.append(parser.arena, try expressions.expression(parser));
                while (parser.takeIf(.@",")) try arguments.append(parser.arena, try expressions.expression(parser));
            }
            _ = try parser.need(.@")");
        }
        try found.append(parser.arena, .{ .at = parser.from(start), .name = name, .arguments = arguments.items });
    }
    return found.items;
}

/// Refuses `@os` and `@arch` where only an ordinary attribute can stand.
pub fn refuseTarget(parser: *Parser) Error!void {
    if (parser.atTarget("arch")) return parser.refuse(.misused_attribute, parser.token.at, "`@arch` stands around declarations or statements", .{}, "write `@arch(x86_64) { .. }` around them");
    if (parser.atTarget("os")) return parser.refuse(.misused_attribute, parser.token.at, "`@os` stands around declarations or statements", .{}, "write `@os(linux) { .. }` around them");
}

/// Reads `@os(linux, darwin)` or `@arch(not aarch64)` up to the `{` of its block. Null if none of them comes next. Whether there is such a system is not
/// asked here.
pub fn target(parser: *Parser) Error!?tree.Target {
    const word: tree.Target.Word = if (parser.atTarget("os")) .os else if (parser.atTarget("arch")) .arch else return null;
    _ = parser.take();
    _ = parser.take();
    if (!parser.takeIf(.@"(")) return wrongTarget(parser);
    const excluded = parser.atName("not");
    if (excluded) _ = parser.take();
    var names: std.ArrayList(tree.Name) = .empty;
    while (true) {
        if (!parser.at(.name)) return wrongTarget(parser);
        try names.append(parser.arena, parser.nameFrom(parser.take()));
        if (!parser.takeIf(.@",")) break;
    }
    if (!parser.takeIf(.@")")) return wrongTarget(parser);
    if (!parser.at(.@"{")) return wrongTarget(parser);
    return .{ .word = word, .excluded = excluded, .names = names.items };
}

/// The message for everything that is wrong between `@os` and the `{` of its block.
fn wrongTarget(parser: *Parser) Error {
    return parser.refuse(.misused_attribute, parser.token.at, "`@os` and `@arch` need names in brackets and a block", .{}, "write `@os(linux, darwin) { .. }` or `@os(not windows) { .. }`");
}

/// `const LIMIT: int = 10;`
fn constant(parser: *Parser) Error!tree.Variable {
    const variable = try statements.variable(parser);
    try parser.needSemicolon();
    return variable;
}

// ---- Functions ----

pub fn function(parser: *Parser) Error!tree.Function {
    const head = try signature(parser);
    return .{ .signature = head, .body = try statements.block(parser) };
}

/// `signature`: everything of a function up to its body.
fn signature(parser: *Parser) Error!tree.Signature {
    const start = parser.token.at.start;
    const is_async = parser.takeIf(.async);
    if (parser.at(.@"pub")) return parser.refuse(.expected_other, parser.token.at, "`pub` stands in front of `async`", .{}, "write `pub async fn`");
    _ = try parser.need(.@"fn");
    const name = try parser.anyWord("the name of the function");
    const type_parameters = try typeParameters(parser);
    const parameters = try parameterList(parser);
    const result = try written_types.behindColon(parser);
    return .{
        .at = parser.from(start),
        .is_async = is_async,
        .name = name,
        .type_parameters = type_parameters,
        .parameters = parameters,
        .result = result,
        .bounds = try bounds(parser),
    };
}

/// `where A: Named + Shape, B: Equal`, or nothing.
fn bounds(parser: *Parser) Error![]const tree.Bound {
    if (!parser.takeIf(.where)) return &.{};
    var all: std.ArrayList(tree.Bound) = .empty;
    while (true) {
        const name = try parser.name("the name of a type parameter");
        _ = try parser.need(.@":");
        var traits: std.ArrayList(tree.NamedType) = .empty;
        try traits.append(parser.arena, try written_types.named(parser));
        while (parser.takeIf(.@"+")) try traits.append(parser.arena, try written_types.named(parser));
        try all.append(parser.arena, .{ .name = name, .traits = traits.items });
        if (!parser.takeIf(.@",")) return all.items;
    }
}

/// `<A, B>`, or nothing.
fn typeParameters(parser: *Parser) Error![]const tree.Name {
    if (!parser.takeIf(.@"<")) return &.{};
    var names: std.ArrayList(tree.Name) = .empty;
    try names.append(parser.arena, try parser.name("the name of a type parameter"));
    while (parser.takeIf(.@",")) try names.append(parser.arena, try parser.name("the name of a type parameter"));
    _ = try parser.need(.@">");
    return names.items;
}

/// `( [ parameters ] )`
fn parameterList(parser: *Parser) Error![]const tree.Parameter {
    _ = try parser.need(.@"(");
    const found = try parametersUntil(parser, .@")");
    _ = try parser.need(.@")");
    return found;
}

/// The parameters in front of `end`, or in front of the `...` of a component or a C function. A `,` can stand behind the last one.
fn parametersUntil(parser: *Parser, end: lexer.Kind) Error![]const tree.Parameter {
    var found: std.ArrayList(tree.Parameter) = .empty;
    while (!parser.at(end) and !parser.at(.@"...")) {
        const name = try parser.name("the name of a parameter");
        _ = try parser.need(.@":");
        const kind = try written_types.written(parser);
        const default = if (parser.takeIf(.@"=")) try expressions.expression(parser) else null;
        try found.append(parser.arena, .{ .name = name, .type = kind, .default = default });
        if (!parser.takeIf(.@",")) break;
    }
    return found.items;
}

/// `extern("c") fn printf(format: string, ...): int;`
fn cFunction(parser: *Parser) Error!tree.CFunction {
    _ = try parser.need(.@"extern");
    _ = try parser.need(.@"(");
    const library = parser.nameFrom(try parser.need(.text));
    _ = try parser.need(.@")");
    _ = try parser.need(.@"fn");
    const name = try parser.name("the name of the function");
    _ = try parser.need(.@"(");
    const parameters = try parametersUntil(parser, .@")");
    // In C, too, at least one parameter stands in front of the `...` (FF2).
    const takes_more = parameters.len > 0 and parser.before.kind == .@"," and parser.takeIf(.@"...");
    _ = try parser.need(.@")");
    const result = try written_types.behindColon(parser);
    try parser.needSemicolon();
    return .{ .library = library, .name = name, .parameters = parameters, .takes_more = takes_more, .result = result };
}

// ---- Structs and the like ----

fn structure(parser: *Parser) Error!tree.Struct {
    _ = try parser.need(.@"struct");
    const name = try parser.name("the name of the struct");
    const type_parameters = try typeParameters(parser);
    const traits = try implements(parser);
    const wanted = try bounds(parser);
    _ = try parser.need(.@"{");
    var members: std.ArrayList(tree.Member) = .empty;
    while (!parser.at(.@"}")) try members.append(parser.arena, try member(parser));
    _ = parser.take();
    return .{ .name = name, .type_parameters = type_parameters, .traits = traits, .bounds = wanted, .members = members.items };
}

/// `impl A, B<int>`, or nothing.
fn implements(parser: *Parser) Error![]const tree.NamedType {
    if (!parser.takeIf(.impl)) return &.{};
    var traits: std.ArrayList(tree.NamedType) = .empty;
    try traits.append(parser.arena, try written_types.named(parser));
    while (parser.takeIf(.@",")) try traits.append(parser.arena, try written_types.named(parser));
    return traits.items;
}

/// `member`: a field, a method, `init` or `deinit`. The last two are only special in front of a `(`, so a field can have
/// their names.
fn member(parser: *Parser) Error!tree.Member {
    const description = parser.description();
    const start = parser.token.at.start;
    if (parser.atName("init") and parser.second() == .@"(") {
        _ = parser.take();
        const parameters = try parameterList(parser);
        const result = try written_types.behindColon(parser);
        const body = try statements.block(parser);
        return .{ .at = parser.from(start), .description = description, .kind = .{ .constructor = .{ .parameters = parameters, .result = result, .body = body } } };
    }
    if (parser.atName("deinit") and parser.second() == .@"(") {
        _ = parser.take();
        _ = parser.take();
        if (!parser.at(.@")")) return parser.refuse(.wrong_init, parser.token.at, "`deinit` has no parameters", .{}, "write `deinit() { }`; it can use `self` all the same");
        _ = parser.take();
        const body = try statements.block(parser);
        return .{ .at = parser.from(start), .description = description, .kind = .{ .destructor = body } };
    }
    const attributes = try attributeList(parser);
    // `readonly` is only a special word in front of a name, so a field can be called that as well.
    const is_read_only = parser.atName("readonly") and parser.second() != .@":";
    if (is_read_only) _ = parser.take();
    if (atMethod(parser)) {
        if (is_read_only) return parser.refuse(.expected_other, parser.before.at, "only a field can be `readonly`", .{}, "remove it here");
        return method(parser, start, description, attributes);
    }
    var one = try field(parser, start, description, attributes);
    one.kind.field.is_read_only = is_read_only;
    return one;
}

fn atMethod(parser: *const Parser) bool {
    return parser.at(.@"pub") or parser.at(.async) or parser.at(.@"fn");
}

fn method(parser: *Parser, start: u32, description: ?Range, attributes: []const tree.Attribute) Error!tree.Member {
    const is_public = parser.takeIf(.@"pub");
    if (is_public and parser.at(.name) and parser.second() == .@":") {
        return parser.refuse(.expected_other, parser.before.at, "a field has no `pub`", .{}, "remove it; only functions and types have one");
    }
    if (is_public and (parser.atName("init") or parser.atName("deinit")) and parser.second() == .@"(") {
        return parser.refuse(.wrong_init, parser.before.at, "`{s}` stands without `pub`", .{parser.slice(parser.token.at)}, "remove it; only the compiler calls `init` and `deinit`");
    }
    const inner = try function(parser);
    return .{ .at = parser.from(start), .description = description, .attributes = attributes, .kind = .{ .method = .{ .is_public = is_public, .function = inner } } };
}

fn field(parser: *Parser, start: u32, description: ?Range, attributes: []const tree.Attribute) Error!tree.Member {
    const name = try parser.name("the name of a field");
    _ = try parser.need(.@":");
    const kind = try written_types.written(parser);
    const default = if (parser.takeIf(.@"=")) try expressions.expression(parser) else null;
    const range = parser.from(start);
    _ = parser.takeIf(.@",");
    return .{ .at = range, .description = description, .attributes = attributes, .kind = .{ .field = .{ .name = name, .type = kind, .default = default } } };
}

fn cUnion(parser: *Parser) Error!tree.Union {
    _ = parser.take();
    const name = try parser.name("the name of the union");
    _ = try parser.need(.@"{");
    var fields: std.ArrayList(tree.Member) = .empty;
    while (!parser.at(.@"}")) {
        const description = parser.description();
        const start = parser.token.at.start;
        const attributes = try attributeList(parser);
        try fields.append(parser.arena, try field(parser, start, description, attributes));
    }
    _ = parser.take();
    return .{ .name = name, .fields = fields.items };
}

/// `enum` and `exception`. The cases come first and are separated by `,`; the methods follow without one.
fn enumeration(parser: *Parser, is_exception: bool) Error!tree.Enum {
    _ = parser.take();
    const name = try parser.name(if (is_exception) "the name of the exception" else "the name of the enum");
    const type_parameters = if (is_exception) &.{} else try typeParameters(parser);
    if (is_exception and !parser.at(.impl)) {
        return parser.refuse(.exception_without_trait, name.at, "`{s}` needs `impl Exception`", .{name.text}, "every exception has the trait `Exception` and a `message` of its own");
    }
    const traits = try implements(parser);
    _ = try parser.need(.@"{");
    var cases: std.ArrayList(tree.Case) = .empty;
    var methods: std.ArrayList(tree.Member) = .empty;
    var more_cases = true;
    while (more_cases or !parser.at(.@"}")) {
        // Behind the last `,`, only the word after the attributes shows whether a case or a method follows.
        if (cases.items.len > 0 and parser.at(.@"}")) break;
        const description = parser.description();
        const start = parser.token.at.start;
        const attributes = try attributeList(parser);
        if (cases.items.len > 0 and (!more_cases or atMethod(parser))) {
            more_cases = false;
            if (!atMethod(parser)) return parser.unexpected(.sign, "`fn` or `}}`", .{});
            try methods.append(parser.arena, try method(parser, start, description, attributes));
            continue;
        }
        try cases.append(parser.arena, try case(parser, start, description, attributes));
        more_cases = parser.takeIf(.@",");
    }
    _ = parser.take();
    return .{ .is_exception = is_exception, .name = name, .type_parameters = type_parameters, .traits = traits, .cases = cases.items, .methods = methods.items };
}

fn case(parser: *Parser, start: u32, description: ?Range, attributes: []const tree.Attribute) Error!tree.Case {
    const name = try parser.name("the name of a case");
    var carries: []const tree.Parameter = &.{};
    var value: ?*tree.Expression = null;
    if (parser.takeIf(.@"(")) {
        carries = try parametersUntil(parser, .@")");
        if (carries.len == 0) return parser.unexpected(.name, "the name of what the case carries", .{});
        _ = try parser.need(.@")");
    } else if (parser.takeIf(.@"=")) {
        value = try expressions.literal(parser);
    }
    return .{ .at = parser.from(start), .description = description, .attributes = attributes, .name = name, .carries = carries, .value = value };
}

fn traitDeclaration(parser: *Parser) Error!tree.Trait {
    _ = parser.take();
    const name = try parser.name("the name of the trait");
    const type_parameters = try typeParameters(parser);
    _ = try parser.need(.@"{");
    var functions: std.ArrayList(tree.TraitFunction) = .empty;
    while (!parser.at(.@"}")) {
        const description = parser.description();
        const head = try signature(parser);
        const body = if (parser.at(.@"{")) try statements.block(parser) else null;
        if (body == null) try parser.needSemicolon();
        try functions.append(parser.arena, .{ .description = description, .signature = head, .body = body });
    }
    _ = parser.take();
    return .{ .name = name, .type_parameters = type_parameters, .functions = functions.items };
}

/// `component Card(title: string, ...rest) { }`
fn component(parser: *Parser) Error!tree.Component {
    _ = parser.take();
    const name = try parser.name("the name of the component");
    _ = try parser.need(.@"(");
    const parameters = try parametersUntil(parser, .@")");
    // A `...rest` that stands behind parameters needs a `,` in front of it.
    if (parser.at(.@"...") and parameters.len > 0 and parser.before.kind != .@",") return parser.unexpected(.sign, "`,` or `)`", .{});
    const rest = if (parser.takeIf(.@"...")) try parser.name("the name for the other attributes") else null;
    if (rest != null and parameters.len > 0) _ = parser.takeIf(.@",");
    _ = try parser.need(.@")");
    return .{ .name = name, .parameters = parameters, .rest = rest, .body = try statements.block(parser) };
}

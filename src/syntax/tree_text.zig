//! A tree as a line of text: for tests and for looking at what the parser has understood.
//!
//! The text is Ozone again, but with brackets around everything that has an operator, so that `10 - 3 - 2` becomes
//! `((10 - 3) - 2)`. Because it is Ozone, it can be parsed once more and has to give the same text. That finds each part that the
//! parser reads but forgets to put into the tree.

const std = @import("std");
const tree = @import("tree.zig");

const Writer = std.Io.Writer;
const Error = Writer.Error;

pub fn file(out: *Writer, given: tree.File) Error!void {
    for (given.items, 0..) |item, i| {
        if (i > 0) try out.writeByte(' ');
        try topItem(out, item);
    }
}

// ---- Declarations ----

fn topItem(out: *Writer, item: tree.TopItem) Error!void {
    try attributes(out, item.attributes);
    if (item.is_public) try out.writeAll("pub ");
    switch (item.kind) {
        .import => |import| {
            try out.writeAll("import ");
            switch (import.what) {
                .module => {},
                .module_as => |name| try out.print("* as {s} from ", .{name.text}),
                .names => |names| {
                    try out.writeAll("{ ");
                    for (names, 0..) |one, i| {
                        try comma(out, i);
                        try out.writeAll(one.name.text);
                        if (one.as) |as| try out.print(" as {s}", .{as.text});
                    }
                    try out.writeAll(" } from ");
                },
            }
            try path(out, import.path);
            try out.writeByte(';');
        },
        .only => |inner| {
            try target(out, inner.target);
            try out.writeAll("{ ");
            for (inner.items) |one| {
                try topItem(out, one);
                try out.writeByte(' ');
            }
            try out.writeByte('}');
        },
        .function => |inner| try function(out, inner),
        .c_function => |inner| {
            try out.print("extern({s}) fn {s}(", .{ inner.library.text, inner.name.text });
            try parameters(out, inner.parameters);
            try out.writeAll(if (inner.takes_more) ", ...)" else ")");
            try behindColon(out, inner.result);
            try out.writeByte(';');
        },
        .structure => |inner| {
            try out.print("struct {s}", .{inner.name.text});
            try typeParameters(out, inner.type_parameters);
            try implements(out, inner.traits);
            try bounds(out, inner.bounds);
            try members(out, inner.members);
        },
        .c_union => |inner| {
            try out.print("union {s}", .{inner.name.text});
            try members(out, inner.fields);
        },
        .enumeration => |inner| try enumeration(out, inner),
        .trait => |inner| {
            try out.print("trait {s}", .{inner.name.text});
            try typeParameters(out, inner.type_parameters);
            try out.writeAll(" { ");
            for (inner.functions) |one| {
                try signature(out, one.signature);
                if (one.body) |body| {
                    try out.writeByte(' ');
                    try block(out, body);
                } else try out.writeByte(';');
                try out.writeByte(' ');
            }
            try out.writeByte('}');
        },
        .component => |inner| {
            try out.print("component {s}(", .{inner.name.text});
            try parameters(out, inner.parameters);
            if (inner.rest) |rest| {
                try comma(out, inner.parameters.len);
                try out.print("...{s}", .{rest.text});
            }
            try out.writeAll(") ");
            try block(out, inner.body);
        },
        .constant => |inner| {
            try variable(out, inner);
            try out.writeByte(';');
        },
    }
}

fn target(out: *Writer, given: tree.Target) Error!void {
    try out.print("@{t}{s}", .{ given.word, if (given.excluded) "(not " else "(" });
    for (given.names, 0..) |name, i| {
        try comma(out, i);
        try out.writeAll(name.text);
    }
    try out.writeAll(") ");
}

fn attributes(out: *Writer, given: []const tree.Attribute) Error!void {
    for (given) |one| {
        try attribute(out, one);
        try out.writeByte(' ');
    }
}

fn attribute(out: *Writer, given: tree.Attribute) Error!void {
    try out.print("@{s}(", .{given.name.text});
    try expressions(out, given.arguments);
    try out.writeByte(')');
}

fn function(out: *Writer, given: tree.Function) Error!void {
    try signature(out, given.signature);
    try out.writeByte(' ');
    try block(out, given.body);
}

fn signature(out: *Writer, given: tree.Signature) Error!void {
    if (given.is_async) try out.writeAll("async ");
    try out.print("fn {s}", .{given.name.text});
    try typeParameters(out, given.type_parameters);
    try out.writeByte('(');
    try parameters(out, given.parameters);
    try out.writeByte(')');
    try behindColon(out, given.result);
    try bounds(out, given.bounds);
}

fn bounds(out: *Writer, given: []const tree.Bound) Error!void {
    for (given, 0..) |bound, i| {
        try out.writeAll(if (i == 0) " where " else ", ");
        try out.print("{s}: ", .{bound.name.text});
        for (bound.traits, 0..) |one, k| {
            if (k > 0) try out.writeAll(" + ");
            try named(out, one);
        }
    }
}

fn parameters(out: *Writer, given: []const tree.Parameter) Error!void {
    for (given, 0..) |one, i| {
        try comma(out, i);
        try field(out, .{ .name = one.name, .type = one.type, .default = one.default });
    }
}

fn field(out: *Writer, given: tree.Field) Error!void {
    if (given.is_read_only) try out.writeAll("readonly ");
    try out.print("{s}: ", .{given.name.text});
    try written(out, given.type);
    if (given.default) |default| {
        try out.writeAll(" = ");
        try expression(out, default);
    }
}

fn typeParameters(out: *Writer, given: []const tree.Name) Error!void {
    for (given, 0..) |name, i| try out.print("{s}{s}", .{ if (i == 0) "<" else ", ", name.text });
    if (given.len > 0) try out.writeByte('>');
}

fn implements(out: *Writer, given: []const tree.NamedType) Error!void {
    for (given, 0..) |one, i| {
        try out.writeAll(if (i == 0) " impl " else ", ");
        try named(out, one);
    }
}

fn members(out: *Writer, given: []const tree.Member) Error!void {
    try out.writeAll(" { ");
    for (given) |one| {
        try member(out, one);
        try out.writeByte(' ');
    }
    try out.writeByte('}');
}

fn member(out: *Writer, given: tree.Member) Error!void {
    try attributes(out, given.attributes);
    switch (given.kind) {
        .field => |inner| {
            try field(out, inner);
            try out.writeByte(',');
        },
        .constructor => |inner| {
            try out.writeAll("init(");
            try parameters(out, inner.parameters);
            try out.writeByte(')');
            try behindColon(out, inner.result);
            try out.writeByte(' ');
            try block(out, inner.body);
        },
        .destructor => |body| {
            try out.writeAll("deinit() ");
            try block(out, body);
        },
        .method => |inner| {
            if (inner.is_public) try out.writeAll("pub ");
            try function(out, inner.function);
        },
    }
}

fn enumeration(out: *Writer, given: tree.Enum) Error!void {
    try out.print("{s} {s}", .{ if (given.is_exception) "exception" else "enum", given.name.text });
    try typeParameters(out, given.type_parameters);
    try implements(out, given.traits);
    try out.writeAll(" { ");
    for (given.cases, 0..) |one, i| {
        try comma(out, i);
        try attributes(out, one.attributes);
        try out.writeAll(one.name.text);
        if (one.carries.len > 0) {
            try out.writeByte('(');
            try parameters(out, one.carries);
            try out.writeByte(')');
        }
        if (one.value) |value| {
            try out.writeAll(" = ");
            // A number with a `-` has no brackets here, as the grammar allows no calculation in this place.
            if (value.kind == .before) try out.print("-{s}", .{value.kind.before.value.kind.number}) else try expression(out, value);
        }
    }
    try out.writeByte(' ');
    for (given.methods) |one| {
        try member(out, one);
        try out.writeByte(' ');
    }
    try out.writeByte('}');
}

// ---- Types ----

fn behindColon(out: *Writer, given: ?*tree.Type) Error!void {
    if (given) |one| {
        try out.writeAll(": ");
        try written(out, one);
    }
}

pub fn written(out: *Writer, given: *const tree.Type) Error!void {
    switch (given.kind) {
        .named => |inner| try named(out, inner),
        .pointer => |inner| {
            try out.writeByte('*');
            try named(out, inner);
        },
        .optional => |inner| {
            // `??` would be another sign.
            try out.writeAll(if (inner.kind == .optional) "? " else "?");
            try written(out, inner);
        },
        .failing => |inner| {
            try written(out, inner.exception);
            try out.writeByte('!');
            try written(out, inner.value);
        },
        .array => |inner| {
            try written(out, inner.element);
            try out.print("[{s}]", .{inner.length.text});
        },
        .function => |inner| {
            try out.writeAll(if (inner.is_async) "async (" else "(");
            for (inner.parameters, 0..) |one, i| {
                try comma(out, i);
                try written(out, one);
            }
            try out.writeAll(") -> ");
            try written(out, inner.result);
        },
        .group => |inner| {
            try out.writeByte('(');
            try written(out, inner);
            try out.writeByte(')');
        },
    }
}

fn named(out: *Writer, given: tree.NamedType) Error!void {
    try path(out, given.path);
    if (given.arguments.len > 0) try types(out, given.arguments);
}

fn types(out: *Writer, given: []const *tree.Type) Error!void {
    for (given, 0..) |one, i| {
        try out.writeAll(if (i == 0) "<" else ", ");
        try written(out, one);
    }
    try out.writeByte('>');
}

fn path(out: *Writer, given: []const tree.Name) Error!void {
    for (given, 0..) |name, i| {
        if (i > 0) try out.writeByte('.');
        try out.writeAll(name.text);
    }
}

// ---- Statements ----

fn block(out: *Writer, given: tree.Block) Error!void {
    try out.writeAll("{ ");
    for (given.statements, 0..) |one, i| {
        try statement(out, one);
        if (i + 1 < given.statements.len) try endMarkup(out, one);
        try out.writeByte(' ');
    }
    try out.writeByte('}');
}

/// Writes a `;` behind markup that stands alone, if another statement follows. The brackets around that one would otherwise turn
/// `<p/> !a;` into a call. This is the only thing that the text does not show as it is in the tree.
fn endMarkup(out: *Writer, given: *const tree.Statement) Error!void {
    switch (given.kind) {
        .markup => try out.writeByte(';'),
        // The markup can also be the last part of a longer statement, as in `if (a) <p/>`.
        .condition => |inner| try endMarkup(out, inner.otherwise orelse inner.then),
        .repeat => |inner| try endMarkup(out, inner.body),
        .each => |inner| try endMarkup(out, inner.body),
        .count => |inner| try endMarkup(out, inner.body),
        else => {},
    }
}

/// A statement with the `;` that belongs to it.
pub fn statement(out: *Writer, given: *tree.Statement) Error!void {
    switch (given.kind) {
        .block => |inner| return block(out, inner),
        .condition => |inner| {
            try out.writeAll("if (");
            try expression(out, inner.value);
            try out.writeAll(") ");
            try statement(out, inner.then);
            if (inner.otherwise) |other| {
                try out.writeAll(" else ");
                try statement(out, other);
            }
            return;
        },
        .repeat => |inner| {
            try out.writeAll("while (");
            if (inner.name) |name| try out.print("let {s} = ", .{name.text});
            try expression(out, inner.value);
            try out.writeAll(") ");
            return statement(out, inner.body);
        },
        .each => |inner| {
            if (inner.second) |second| {
                try out.print("for (({s}, {s}) in ", .{ inner.first.text, second.text });
            } else try out.print("for ({s} in ", .{inner.first.text});
            try expression(out, inner.from);
            if (inner.until) |until| {
                try out.writeAll(if (inner.with_last) " ..= " else " .. ");
                try expression(out, until);
            }
            try out.writeAll(") ");
            return statement(out, inner.body);
        },
        .count => |inner| {
            try out.writeAll("for (");
            if (inner.start) |one| try simple(out, one);
            try out.writeAll("; ");
            if (inner.condition) |one| try expression(out, one);
            try out.writeAll("; ");
            if (inner.step) |one| try simple(out, one);
            try out.writeAll(") ");
            return statement(out, inner.body);
        },
        .choice => |inner| {
            try out.writeAll("switch (");
            try expression(out, inner.value);
            try out.writeAll(") { ");
            for (inner.choices) |one| {
                try out.writeAll("case ");
                try expressions(out, one.values);
                if (one.guard) |guard| {
                    try out.writeAll(" if ");
                    try expression(out, guard);
                }
                try out.writeAll(": ");
                try block(out, one.body);
                try out.writeByte(' ');
            }
            if (inner.default) |default| {
                try out.writeAll("default: ");
                try block(out, default);
                try out.writeByte(' ');
            }
            return out.writeByte('}');
        },
        .attempt => |inner| {
            try out.writeAll("try ");
            try block(out, inner.block);
            try out.print(" catch ({s}) ", .{inner.name.text});
            return block(out, inner.handler);
        },
        .only => |inner| {
            try target(out, inner.target);
            return block(out, inner.block);
        },
        .markup => |inner| return markup(out, inner),
        else => try simple(out, given),
    }
    try out.writeByte(';');
}

/// The statements that end with a `;`, without it, as they also stand in the head of a `for`.
fn simple(out: *Writer, given: *const tree.Statement) Error!void {
    switch (given.kind) {
        .variable => |inner| try variable(out, inner),
        .later => |inner| {
            try out.writeAll(if (inner.only_after_exception) "errdefer " else "defer ");
            try simple(out, inner.action);
        },
        .delete => |inner| {
            try out.writeAll("delete ");
            try expression(out, inner);
        },
        .leave => |inner| try leave(out, inner),
        .assignment => |inner| {
            try expression(out, inner.target);
            try out.print(" {s}{s} ", .{ if (inner.sign == .@"=") "" else @tagName(inner.sign), "=" });
            try expression(out, inner.value);
        },
        .expression => |inner| try expression(out, inner),
        // The parser makes only the ones above in such a place.
        else => unreachable,
    }
}

fn variable(out: *Writer, given: tree.Variable) Error!void {
    try out.print("{s} {s}", .{ if (given.is_constant) "const" else "let", given.name.text });
    try behindColon(out, given.type);
    try out.writeAll(" = ");
    try expression(out, given.value);
}

fn leave(out: *Writer, given: tree.Leave) Error!void {
    switch (given.kind) {
        .stop => try out.writeAll("break"),
        .next => try out.writeAll("continue"),
        .result => |result| {
            try out.writeAll("return");
            if (result) |value| {
                try out.writeByte(' ');
                try expression(out, value);
            }
        },
    }
}

// ---- Expressions ----

fn expressions(out: *Writer, given: []const *tree.Expression) Error!void {
    for (given, 0..) |one, i| {
        try comma(out, i);
        try expression(out, one);
    }
}

pub fn expression(out: *Writer, given: *const tree.Expression) Error!void {
    switch (given.kind) {
        .number, .character, .text, .name => |text| try out.writeAll(text),
        .truth => |value| try out.writeAll(if (value) "true" else "false"),
        .missing => try out.writeAll("undefined"),
        .template => |inner| {
            try out.writeAll(if (inner.is_sql) "sql`" else "`");
            for (inner.parts) |part| switch (part) {
                .text => |text| try out.writeAll(text),
                .value => |value| {
                    try out.writeAll("${");
                    try expression(out, value);
                    try out.writeByte('}');
                },
            };
            try out.writeByte('`');
        },
        .closure => |inner| {
            try out.writeAll(if (inner.is_async) "(async (" else "((");
            for (inner.parameters, 0..) |one, i| {
                try comma(out, i);
                try out.writeAll(one.name.text);
                try behindColon(out, one.type);
            }
            try out.writeAll(") => ");
            switch (inner.body) {
                .block => |body| try block(out, body),
                .value => |value| try expression(out, value),
            }
            try out.writeByte(')');
        },
        .choice => |inner| {
            try out.writeAll("(if (");
            try expression(out, inner.condition);
            try out.writeAll(") ");
            try expression(out, inner.then);
            try out.writeAll(" else ");
            try expression(out, inner.otherwise);
            try out.writeByte(')');
        },
        .make => |inner| {
            try out.writeAll("new ");
            try named(out, inner.type);
            switch (inner.content) {
                .arguments => |values| try arguments(out, values),
                .fields => |values| try fieldValues(out, values),
            }
        },
        .fields => |inner| {
            switch (inner.of) {
                .type => |one| try named(out, one),
                .value => |one| try expression(out, one),
            }
            try fieldValues(out, inner.values);
        },
        // What has an operator writes its own brackets, and what has none needs none.
        .group => |inner| try expression(out, inner),
        .array => |values| {
            try out.writeByte('[');
            try expressions(out, values);
            try out.writeByte(']');
        },
        .filled => |inner| {
            try out.writeByte('[');
            try expression(out, inner.value);
            try out.writeAll("; ");
            try expression(out, inner.count);
            try out.writeByte(']');
        },
        .attribute => |inner| try attribute(out, inner),
        .markup => |inner| try markup(out, inner),
        .call => |inner| {
            try expression(out, inner.function);
            try arguments(out, inner.arguments);
        },
        .with_types => |inner| {
            try expression(out, inner.of);
            try types(out, inner.types);
        },
        .element => |inner| {
            try expression(out, inner.of);
            try out.writeByte('[');
            try expression(out, inner.position);
            try out.writeByte(']');
        },
        .member => |inner| {
            try expression(out, inner.of);
            try out.print("{s}{s}", .{ if (inner.optional) "?." else ".", inner.name.text });
        },
        .cast => |inner| {
            try out.writeByte('(');
            try expression(out, inner.value);
            try out.writeAll(" as ");
            try written(out, inner.type);
            try out.writeByte(')');
        },
        .before => |inner| {
            const is_word = std.ascii.isAlphabetic(@tagName(inner.sign)[0]);
            try out.print("({s}{s}", .{ @tagName(inner.sign), if (is_word) " " else "" });
            try expression(out, inner.value);
            try out.writeByte(')');
        },
        .between => |inner| {
            try out.writeByte('(');
            try expression(out, inner.left);
            try out.print(" {s} ", .{@tagName(inner.sign)});
            try expression(out, inner.right);
            try out.writeByte(')');
        },
        .fallback => |inner| {
            try out.writeByte('(');
            try expression(out, inner.value);
            try out.writeAll(" ?? ");
            try otherwise(out, inner.otherwise);
            try out.writeByte(')');
        },
        .caught => |inner| {
            try out.writeByte('(');
            try expression(out, inner.value);
            try out.writeAll(" catch ");
            if (inner.name) |name| try out.print("({s}) ", .{name.text});
            try otherwise(out, inner.otherwise);
            try out.writeByte(')');
        },
    }
}

fn otherwise(out: *Writer, given: tree.Otherwise) Error!void {
    switch (given) {
        .leave => |way| try leave(out, way),
        .value => |value| try expression(out, value),
    }
}

fn arguments(out: *Writer, given: []const *tree.Expression) Error!void {
    try out.writeByte('(');
    try expressions(out, given);
    try out.writeByte(')');
}

fn fieldValues(out: *Writer, given: []const tree.FieldValue) Error!void {
    try out.writeAll(" { ");
    for (given, 0..) |one, i| {
        try comma(out, i);
        try out.print("{s}: ", .{one.name.text});
        try expression(out, one.value);
    }
    try out.writeAll(" }");
}

// ---- Markup ----

fn markup(out: *Writer, given: *const tree.Markup) Error!void {
    const name = if (given.tag) |tag| tag.text else "";
    try out.print("<{s}", .{name});
    for (given.properties) |one| switch (one) {
        .alone => |alone| try out.print(" {s}", .{alone.text}),
        .text => |inner| try out.print(" {s}={s}", .{ inner.name.text, inner.text }),
        .value => |inner| {
            try out.print(" {s}={{", .{inner.name.text});
            try expression(out, inner.value);
            try out.writeByte('}');
        },
        .all => |inner| {
            try out.writeAll(" {");
            try expression(out, inner);
            try out.writeByte('}');
        },
    };
    try out.writeByte('>');
    for (given.children) |one| switch (one) {
        .text => |text| try out.writeAll(text),
        .markup => |inner| try markup(out, inner),
        .value => |inner| {
            try out.writeByte('{');
            try expression(out, inner);
            try out.writeByte('}');
        },
        .statement => |inner| {
            try out.writeByte('{');
            try statement(out, inner);
            try out.writeByte('}');
        },
    };
    try out.print("</{s}>", .{name});
}

fn comma(out: *Writer, position: usize) Error!void {
    if (position > 0) try out.writeAll(", ");
}

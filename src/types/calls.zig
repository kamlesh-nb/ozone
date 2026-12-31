//! Calls, making objects, and what stands behind a point: `add(1, 2)`, `Point(1)`, `Point { x: 1 }`, `p.sum()` and `p.x`.
//!
//! `expressions.zig` comes here for these kinds of values. What a point means depends on the type in front of it, so this is the first
//! stage that can look up a field or a method. The answers go into the tables `calls` and `fields` of the checker, and the middle form
//! does not look anything up again.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const similar = @import("../names/similar.zig");
const expressions = @import("expressions.zig");
const structs = @import("structs.zig");
const checked = @import("checked.zig");
const responsible = @import("responsible.zig");
const copying = @import("copying.zig");
const generics = @import("generics.zig");
const wants = @import("wants.zig");
const own_values = @import("values.zig");
const enums = @import("enums.zig");
const arrays = @import("arrays.zig");
const texts = @import("texts.zig");
const library = @import("library.zig");
const exceptions = @import("exceptions.zig");
const c_functions = @import("c_functions.zig");
const Type = @import("table.zig").Type;
const checking = @import("checker.zig");

const Checker = checking.Checker;
const Error = error{OutOfMemory};

/// What a call does.
pub const Called = union(enum) {
    /// Calls a function, or a method that has no `self`.
    function: declarations.FunctionId,
    /// Calls a method on the object in front of the point.
    method: declarations.FunctionId,
    /// Makes an object with this `init`.
    init: declarations.FunctionId,
    /// `p.copy()`, for a struct that has no `copy` of its own (M6).
    copy,
    /// `Shape.Circle(2)`: makes a value and calls nothing.
    case: enums.Found,
    /// `status.toString()`: one of the functions that every enum has by itself.
    given: Given,
    /// `5.hash()`: one of the functions that values have because of the traits of the language (N6).
    own: own_values.Call,
    /// `string.fromC(p)`: makes a text of the bytes at an address (FF5).
    from_c,
    /// `console.log(v)`: writes a line (V7k).
    log,
};

pub const Given = struct { enumeration: declarations.Id, what: enums.Given };

/// Whether an object is new or exists already. `undefined` is neither, and can stand beside both (O3a).
pub const Origin = enum {
    new,
    old,
    nothing,

    /// Whether one is new and the other one is not.
    pub fn isOther(a: Origin, b: Origin) bool {
        return a != b and a != .nothing and b != .nothing;
    }
};

/// Where the object behind a value comes from. For a call, this depends on the function, which can also give a part of its arguments (M12). For
/// `if (a) b else c` and `a ?? b`, both sides are alike (C3b, O3a). `types` is the checker or what comes of it: both have the tables `calls` and
/// `results`.
pub fn origin(types: anytype, value: *const tree.Expression) Origin {
    const one = expressions.withoutGroups(value);
    return switch (one.kind) {
        .fields, .make, .array, .filled => .new,
        .call => switch (types.calls.get(one) orelse return .new) {
            .function, .method => |id| if (types.results[id].gives_part) .old else .new,
            .init, .copy, .case, .given, .own, .from_c, .log => .new,
        },
        // The exception is no value, so only the call counts.
        .before => |before| if (before.sign == .@"try") origin(types, before.value) else .old,
        .caught => |caught| origin(types, caught.value),
        .choice => |choice| if (origin(types, choice.then) == .nothing) origin(types, choice.otherwise) else origin(types, choice.then),
        .fallback => |fallback| origin(types, fallback.value),
        .missing => .nothing,
        else => .old,
    };
}

/// Whether a value is a new object, and not one that somebody has already.
pub fn makesObject(types: anytype, value: *const tree.Expression) bool {
    return origin(types, value) == .new;
}

// ---- Calls ----

/// The type of the result of a call. It reports what is wrong with the function and with the arguments.
pub fn result(checker: *Checker, one: *const tree.Expression, function: *const tree.Expression, arguments: []const *tree.Expression) Error!Type {
    const target = expressions.withoutGroups(function);
    // The arguments can have a `try` of their own.
    const is_handled = checker.handled == one;
    // In `first<int>(..)`, the types stand between the function and the brackets, and in `Box<int>(..)` they belong to the name.
    try generics.settle(checker, target);
    const typed = if (target.kind == .with_types and !checker.meanings.names.contains(target)) checker.meanings.typed.get(target) else null;
    const named = if (typed != null) expressions.withoutGroups(target.kind.with_types.of) else target;
    if (named.kind == .member) try generics.settle(checker, expressions.withoutGroups(named.kind.member.of));
    const name = if (named.kind == .member) named.kind.member.name.text else if (named.kind == .name) named.kind.name else checker.source.slice(named.at);
    const called = called: {
        if (target.kind == .with_types and typed == null and !checker.meanings.names.contains(target)) break :called null;
        break :called try generics.chosen(checker, one, try find(checker, named) orelse break :called null, typed, name, arguments);
    } orelse {
        // The arguments can have faults of their own.
        for (arguments) |argument| if (expressions.withoutGroups(argument).kind != .missing) {
            _ = try expressions.expression(checker, argument, null);
        };
        return .broken;
    };
    try checker.calls.put(checker.arena, one, called);
    try checker.targets.put(checker.arena, target, called);
    switch (called) {
        .function => |id| {
            try compare(checker, one, name, checker.signatures[id], 0, arguments);
            try checked.handed(checker, id, null, arguments);
            return exceptions.resultHere(checker, one, checker.signatures[id], is_handled);
        },
        .method => |id| {
            try compare(checker, one, name, checker.signatures[id], 1, arguments);
            try checked.handed(checker, id, named.kind.member.of, arguments);
            return exceptions.resultHere(checker, one, checker.signatures[id], is_handled);
        },
        .init => |id| {
            try compare(checker, one, name, checker.signatures[id], 1, arguments);
            try checked.handed(checker, id, null, arguments);
            return madeHere(checker, one, id, checker.signatures[id].parameters[0], is_handled);
        },
        .copy => {
            try compare(checker, one, name, .{ .parameters = &.{}, .result = .void, .needed = 0 }, 0, arguments);
            return checker.expressions.get(target.kind.member.of).?.withoutStar();
        },
        .case => |found| {
            const carries = checker.enums[found.enumeration].?.cases[found.number].carries;
            const types = try checker.arena.alloc(Type, carries.len);
            for (carries, types) |carried, *kind| kind.* = carried.type;
            const own: Type = .enumerated(found.enumeration);
            try compare(checker, one, name, .{ .parameters = types, .result = own, .needed = types.len }, 0, arguments);
            return own;
        },
        .given => |given| {
            const parameters: []const Type = if (given.what == .from) &.{enums.givenParameter(checker, given.enumeration)} else &.{};
            const found = enums.givenResult(checker, given.enumeration, given.what);
            try compare(checker, one, name, .{ .parameters = parameters, .result = found, .needed = parameters.len }, 0, arguments);
            return found;
        },
        .own => |own| {
            const parameters = try own_values.parametersFor(checker, own);
            try compare(checker, one, name, .{ .parameters = parameters, .result = own_values.resultFor(own), .needed = parameters.len }, 0, arguments);
            return own_values.resultFor(own);
        },
        .from_c => {
            try compare(checker, one, name, .{ .parameters = &.{.ptr}, .result = .string, .needed = 1 }, 0, arguments);
            return .string;
        },
        .log => {
            for (arguments) |argument| try texts.needsText(checker, argument);
            if (arguments.len != 1) {
                const help = if (arguments.len == 0) "write `console.log(\"\")` for an empty line" else try checker.print("put them into one text, such as `${{{s}}} ${{{s}}}`", .{ checker.source.slice(arguments[0].at), checker.source.slice(arguments[1].at) });
                try checker.faults.add(.wrong_number_of_arguments, one.at, "`console.log` takes one value, and this call has {d}", .{arguments.len}, help);
            }
            return .void;
        },
    }
}

/// The type of the object that an `init` makes, which may be one that can fail (R17).
fn madeHere(checker: *Checker, one: *const tree.Expression, init: declarations.FunctionId, kind: Type, is_handled: bool) Error!Type {
    return exceptions.resultHere(checker, one, .{ .parameters = &.{}, .result = kind, .exception = checker.signatures[init].exception, .needed = 0 }, is_handled);
}

/// Compares the arguments with the parameters (E0305, F1a). The first `skipped` parameters are not written in the brackets: `self`.
fn compare(checker: *Checker, one: *const tree.Expression, name: []const u8, types: checking.Signature, skipped: usize, arguments: []const *tree.Expression) Error!void {
    const parameters = types.parameters[skipped..];
    const needed = types.needed - skipped;
    const most = parameters.len;
    const takes_more = types.c != null and types.c.?.takes_more;
    const is_wrong = arguments.len < needed or arguments.len > most and !takes_more;
    if (arguments.len < needed or arguments.len > most and !takes_more) {
        const all = try example(checker, name, parameters);
        if (takes_more) {
            const help = try checker.print("write `{s}, ..)`", .{all[0 .. all.len - 1]});
            try checker.faults.add(.wrong_number_of_arguments, one.at, "`{s}` takes at least {d} argument{s}, and this call has {d}", .{ name, needed, if (needed == 1) "" else "s", arguments.len }, help);
        } else if (needed == most) {
            const help = try checker.print("write `{s}`", .{all});
            try checker.faults.add(.wrong_number_of_arguments, one.at, "`{s}` takes {d} argument{s}, and this call has {d}", .{ name, most, if (most == 1) "" else "s", arguments.len }, help);
        } else {
            const help = try checker.print("write `{s}`, or up to `{s}`", .{ try example(checker, name, parameters[0..needed]), all });
            try checker.faults.add(.wrong_number_of_arguments, one.at, "`{s}` takes {d} to {d} arguments, and this call has {d}", .{ name, needed, most, arguments.len }, help);
        }
    }
    for (arguments, 0..) |argument, position| {
        if (types.c) |c| if (try c_functions.argument(checker, argument, position, name, c)) continue;
        // Without the right number of arguments, nobody has worked out what a `T` is.
        const wanted = if (position < most and !(is_wrong and types.takes.len > 0)) parameters[position] else .broken;
        try expressions.expect(checker, argument, wanted, "argument {d} of `{s}`", .{ position + 1, name });
        if (wanted != .broken and types.takes.len > 0 and types.takes[skipped + position]) try keep(checker, argument, try checker.print("`{s}`", .{name}));
    }
}

/// A call as it should be, with the types in place of the arguments: `add(int, int)`.
fn example(checker: *Checker, name: []const u8, parameters: []const Type) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(checker.arena, "{s}(", .{name});
    for (parameters, 0..) |one, i| try out.print(checker.arena, "{s}{s}", .{ if (i == 0) "" else ", ", checker.typeText(one) });
    try out.append(checker.arena, ')');
    return out.items;
}

/// Finds what is called. Null if there is a message about it, here or from the names.
fn find(checker: *Checker, target: *const tree.Expression) Error!?Called {
    if (target.kind == .member) return behindPoint(checker, target);
    if (declarationBehind(checker, target)) |id| switch (checker.declared.all[id].kind) {
        .function => |function| return .{ .function = function },
        .structure => return if (try initIn(checker, target.at, id)) |init| .{ .init = init } else null,
        else => {},
    };
    if (try expressions.expression(checker, target, null) != .broken) {
        try checker.faults.add(.not_a_function, target.at, "`{s}` is not a function", .{checker.source.slice(target.at)}, "remove the brackets behind it");
    }
    return null;
}

/// The `init` of a struct. Null if it has none, with a message.
fn initIn(checker: *Checker, at: files.Range, id: declarations.Id) Error!?declarations.FunctionId {
    if (checker.structs[id].?.init) |init| return init;
    const name = checker.declared.all[id].name.text;
    try checker.faults.add(.other_form, at, "`{s}` has no `init`", .{name}, try checker.print("write `{s}`", .{try form(checker, id)}));
    return null;
}

/// The method in `counter.up()` or `Counter.from(5)`.
fn behindPoint(checker: *Checker, target: *const tree.Expression) Error!?Called {
    const of = target.kind.member.of;
    const name = target.kind.member.name;
    // A program can have something of its own with the name `string` or `console`, and then the name has a meaning.
    if (target.kind == .member and !checker.meanings.names.contains(expressions.withoutGroups(target.kind.member.of))) {
        if (texts.isFromC(target)) return .from_c;
        if (library.isOfString(target)) return library.alone(checker, name);
        if (texts.isLog(target)) return .log;
    }
    if (enums.behind(checker, of)) |id| {
        if (try typeInFront(checker, target, .enumerated(id)) == .broken) return null;
        return enums.called(checker, target, id, true);
    }
    const by_type = structBehind(checker, of);
    const found: Type = if (by_type) |id| try typeInFront(checker, target, .declared(id)) else try inFront(checker, target);
    if (found.enumeration()) |id| return enums.called(checker, target, id, false);
    const id = found.withoutStar().declaration() orelse {
        if (try own_values.called(checker, target, found)) |own| return own;
        if (found.isText() or found == .decimal) return library.method(checker, target, found);
        _ = try noMember(checker, name, found, "method");
        return null;
    };
    // All that every array has is its `copy`.
    if (checker.structs[id].?.array != null and !std.mem.eql(u8, name.text, "copy")) {
        _ = try noMember(checker, name, found, "method");
        return null;
    }
    const word = checker.typeText(.declared(id));
    // S7, also if there is none of them.
    if (std.mem.eql(u8, name.text, "init") or std.mem.eql(u8, name.text, "deinit")) {
        const help = if (name.text[0] == 'i') try checker.print("write `{s}(..)`, which makes an object and calls it", .{word}) else "it runs by itself when the object ends";
        try checker.faults.add(.init_called, name.at, "only the compiler calls `{s}`", .{name.text}, help);
        return null;
    }
    const one = checker.structs[id].?;
    const method = if (one.methods.get(name.text)) |function| if (checker.declared.isParameter(found)) wants.known(checker, found, function) else function else null;
    if (method) |function| {
        const uses_object = checker.declared.functions[function].usesObject();
        try canBeCalled(checker, name, word, function);
        if (uses_object == (by_type == null)) {
            if (!uses_object) return .{ .function = function };
            // F10: `self: *Counter` hands the object on to the method.
            const self = checker.signatures[function].parameters[0];
            if (!self.hasStar()) {
                try responsible.nobodyHas(checker, of, found);
            } else if (found.hasStar()) {
                try responsible.handOn(checker, of);
            } else try responsible.onlyUsed(checker, of, self);
            return .{ .method = function };
        }
        try wrongSide(checker, name, word, uses_object);
        return null;
    }
    if (by_type == null and std.mem.eql(u8, name.text, "copy") and !checker.declared.isParameter(found)) {
        try responsible.nobodyHas(checker, of, found);
        const why = try copying.whyNot(checker, id) orelse return .copy;
        const help = if (one.array == null and found.hasStar()) try checker.print("hand it on, or {s}", .{why.help}) else why.help;
        try checker.faults.add(.no_copy, name.at, "a `{s}` cannot be copied: {s}", .{ word, why.text }, help);
        return null;
    }
    if (one.field(name.text) != null) {
        try checker.faults.add(.not_a_function, name.at, "`{s}` is a field of `{s}`, and not a method", .{ name.text, word }, "remove the brackets behind it");
        return null;
    }
    _ = try noMember(checker, name, .declared(id), "method");
    return null;
}

/// Reports a method of another file that is not `pub` (X4). The offsets say in which file the call stands.
pub fn canBeCalled(checker: *Checker, name: tree.Name, word: []const u8, function: declarations.FunctionId) Error!void {
    const one = checker.declared.functions[function];
    // What a trait has brought along only calls the functions of the trait.
    if (checker.brought != null or one.is_public or one.module == checker.source.index(name.at.start)) return;
    try checker.faults.add(.not_public, name.at, "`{s}` of `{s}` is not `pub`", .{ name.text, word }, try checker.print("write `pub` in front of it in `{s}`, if other files may use it", .{checker.declared.modules.all[one.module].path}));
}

/// Reports a method that is called on a type although it needs an object, or the other way round (S7). `word` is the name of the type.
pub fn wrongSide(checker: *Checker, name: tree.Name, word: []const u8, uses_object: bool) Error!void {
    if (uses_object) {
        try checker.faults.add(.no_such_member, name.at, "`{s}` is called on an object, and `{s}` is a type", .{ name.text, word }, "write the name of the object in front of the point");
    } else {
        try checker.faults.add(.no_such_member, name.at, "`{s}` has no `self`, so it belongs to the type", .{name.text}, try checker.print("write `{s}.{s}(..)`", .{ word, name.text }));
    }
}

/// The declaration that a name means, or null if it means something else.
pub fn declarationBehind(checker: *const Checker, one: *const tree.Expression) ?declarations.Id {
    const meaning = checker.meanings.names.get(one) orelse return null;
    return if (meaning == .declaration) meaning.declaration else null;
}

/// The struct whose name stands here, as in `Counter.from(5)`.
pub fn structBehind(checker: *const Checker, value: *const tree.Expression) ?declarations.Id {
    const one = expressions.withoutGroups(value);
    if (one.kind != .name and one.kind != .with_types) return null;
    const id = declarationBehind(checker, one) orelse return null;
    return if (checker.declared.all[id].kind == .structure) id else null;
}

// ---- `?.` ----

/// Whether a value is a chain with a `?.` in it, such as `a?.b.c`. If `a` is missing, all of it is skipped (O4). Brackets end a chain.
pub fn isChain(value: *const tree.Expression) bool {
    var one = value;
    while (true) switch (one.kind) {
        .call => |call| one = call.function,
        .with_types => |typed| one = typed.of,
        .member => |member| if (member.optional) return true else {
            one = member.of;
        },
        else => return false,
    };
}

/// The type of the last part of a chain by itself, as it would be with only points: an `int` for `user?.age`, which is a `?int` as a whole.
pub fn typeAlone(types: anytype, value: *const tree.Expression) Type {
    if (value.kind == .member) {
        // The only thing that is no field is the `length` of a text or an array.
        const id = types.expressions.get(expressions.withoutGroups(value.kind.member.of)).?.bare().declaration() orelse return .int;
        return types.structs[id].?.fields[types.fields.get(value) orelse return .int].type;
    }
    return switch (types.calls.get(value).?) {
        .function, .method => |id| types.signatures[id].result,
        .init, .copy, .case, .given, .own, .from_c, .log => types.expressions.get(value).?.withoutQuestion(),
    };
}

/// The type of what stands in front of a point, which has to be an object that is there. With a `?.`, it may be missing (O4).
fn inFront(checker: *Checker, one: *const tree.Expression) Error!Type {
    const member = one.kind.member;
    checker.in_chain = member.of;
    if (!member.optional) {
        const found = try expressions.expression(checker, member.of, null);
        if (!found.hasQuestion()) return found;
        try checked.needsValue(checker, member.of, "`.{s}` needs a value in front of it", .{member.name.text});
        return .broken;
    }
    const found = try checked.declaredType(checker, member.of);
    if (found == .broken or found.hasQuestion()) return found.withoutQuestion();
    try checker.faults.add(.other_type, member.of.at, "`?.` needs something that can be `undefined`, and this is {s}", .{try checker.described(found)}, "write `.` instead");
    return .broken;
}

/// A struct or enum whose name stands in front of a point. It is always there.
pub fn typeInFront(checker: *Checker, one: *const tree.Expression, id: Type) Error!Type {
    if (!one.kind.member.optional) return id;
    try checker.faults.add(.other_type, one.kind.member.of.at, "`?.` needs something that can be `undefined`, and `{s}` is a type", .{checker.typeText(id)}, "write `.` instead");
    return .broken;
}

// ---- Fields ----

/// The type of `a.x`.
pub fn field(checker: *Checker, one: *const tree.Expression, of: *const tree.Expression, name: tree.Name) Error!Type {
    try generics.settle(checker, expressions.withoutGroups(of));
    if (enums.behind(checker, of)) |id| return enums.caseAlone(checker, one, id);
    const found: Type = if (structBehind(checker, of)) |id| try typeInFront(checker, one, .declared(id)) else try inFront(checker, one);
    if (found.isText()) if (try texts.length(checker, one, of, name)) |kind| return kind;
    const id = found.withoutStar().declaration() orelse return noMember(checker, name, found, "field");
    try responsible.nobodyHas(checker, of, found);
    const structure = checker.structs[id].?;
    if (structure.array) |shape| return arrays.length(checker, one, of, name, shape, found);
    if (structBehind(checker, of) != null) {
        try checker.faults.add(.no_such_member, name.at, "`{s}` is a type, and only its objects have fields", .{checker.typeText(found)}, "write the name of an object in front of the point");
        return .broken;
    }
    if (structure.field(name.text)) |position| {
        try checker.fields.put(checker.arena, one, position);
        return structure.fields[position].type;
    }
    if (structure.methods.contains(name.text)) {
        try checker.faults.add(.no_such_member, name.at, "`{s}` is a method", .{name.text}, try checker.print("write `{s}(..)` to call it", .{name.text}));
        return .broken;
    }
    return noMember(checker, name, found, "field");
}

/// Reports a field or method that the type `of` does not have.
pub fn noMember(checker: *Checker, name: tree.Name, of: Type, what: []const u8) Error!Type {
    if (of == .broken) return .broken;
    if (checker.declared.isParameter(of)) {
        try checker.faults.add(.no_such_member, name.at, "not every `{s}` has `{s}`", .{ checker.typeText(of.bare()), name.text }, try checker.print("add `where {s}: ..` with a trait that has it", .{checker.typeText(of.bare())}));
        return .broken;
    }
    var help: []const u8 = "check the spelling";
    if (of.withoutStar().declaration()) |id| {
        const one = checker.structs[id].?;
        var search: similar.Search = .start(name.text);
        for (one.fields) |other| search.look(other.name.text);
        var methods = one.methods.keyIterator();
        while (methods.next()) |other| search.look(other.*);
        if (search.best) |word| help = try checker.print("did you mean `{s}`?", .{word});
    }
    if (of.isText() or of == .decimal) {
        if (try library.nearest(checker, of, name.text)) |word| help = try checker.print("did you mean `{s}`?", .{word});
        if (what[0] == 'f' and library.function(checker, of, name.text) != null) help = try checker.print("write `{s}(..)` to call it", .{name.text});
    }
    if (of.enumeration()) |id| if (checker.enums[id].?.is_exception) {
        help = "`message()` says what happened, and `trace()` where";
    };
    if (of.enumeration()) |id| for (checker.enums[id].?.cases) |case| for (case.carries) |carried| {
        if (std.mem.eql(u8, carried.name.text, name.text)) help = "only a `switch` gets out what a case carries";
    };
    try checker.faults.add(.no_such_member, name.at, "{s} has no {s} `{s}`", .{ try checker.described(of), what, name.text }, help);
    return .broken;
}

/// The variable at the beginning of `a.b[i].c`, or whatever else stands there.
pub fn root(value: *const tree.Expression) *const tree.Expression {
    var one = expressions.withoutGroups(value);
    while (true) one = expressions.withoutGroups(switch (one.kind) {
        .member => |member| member.of,
        .element => |element| element.of,
        else => return one,
    });
}

// ---- Making an object ----

/// Checks `Point { x: 1 }` (S2a, S2b).
pub fn make(checker: *Checker, one: *const tree.Expression, values: []const tree.FieldValue) Error!Type {
    try generics.settle(checker, one);
    const id = declarationBehind(checker, one) orelse {
        for (values) |value| if (expressions.withoutGroups(value.value).kind != .missing) {
            _ = try expressions.expression(checker, value.value, null);
        };
        return .broken;
    };
    const name = checker.declared.all[id].name.text;
    const structure = checker.structs[id].?;
    if (structure.init) |init| {
        const parameters = checker.signatures[init].parameters[1..];
        try checker.faults.add(.other_form, one.at, "`{s}` has an `init`, which would not run", .{name}, try checker.print("write `{s}`", .{try example(checker, name, parameters)}));
    }
    const given = try checker.arena.alloc(?files.Range, structure.fields.len);
    @memset(given, null);
    for (values) |value| {
        const position = structure.field(value.name.text) orelse {
            _ = try noMember(checker, value.name, .declared(id), "field");
            try expressions.expect(checker, value.value, .broken, "", .{});
            continue;
        };
        if (given[position]) |first| {
            const line = checker.source.place(first.start).line;
            try checker.faults.add(.declared_twice, value.name.at, "`{s}` has a value already, in line {d}", .{ value.name.text, line }, "remove one of them");
        }
        given[position] = value.name.at;
        const wanted = structure.fields[position].type;
        try expressions.expect(checker, value.value, wanted, "`{s}`", .{value.name.text});
        if (wanted.isObjectOrMissing()) try keep(checker, value.value, try checker.print("`{s}`", .{value.name.text}));
    }
    if (structure.init != null) return .declared(id);
    var missing: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (structure.fields, given, 0..) |one_field, at, position| if (at == null and one_field.default == null) {
        // The second field of the same name has a message of its own.
        if (structure.field(one_field.name.text).? != position) continue;
        try missing.print(checker.arena, "{s}`{s}`", .{ if (count == 0) "" else ", ", one_field.name.text });
        count += 1;
    };
    if (count > 0) try checker.faults.add(.field_missing, one.at, "{s} {s} missing", .{ missing.items, if (count == 1) "is" else "are" }, "give each field a value here, or a default in the struct");
    return .declared(id);
}

/// Checks `new Point(1)` and `new Point { x: 1 }`, which are the same as without `new`, except that somebody is responsible (S2).
pub fn makeNew(checker: *Checker, one: *const tree.Expression, named: tree.NamedType, content: tree.Content) Error!Type {
    try generics.settle(checker, one);
    const arguments = switch (content) {
        .fields => |values| {
            const found = try make(checker, one, values);
            return if (found == .broken) .broken else found.withStar();
        },
        .arguments => |arguments| arguments,
    };
    // The arguments can have a `try` of their own.
    const is_handled = checker.handled == one;
    const id = declarationBehind(checker, one) orelse {
        // The type has its message, but the arguments can have faults of their own.
        for (arguments) |argument| if (expressions.withoutGroups(argument).kind != .missing) {
            _ = try expressions.expression(checker, argument, null);
        };
        return .broken;
    };
    if (try initIn(checker, named.at, id)) |init| {
        try checker.calls.put(checker.arena, one, .{ .init = init });
        try compare(checker, one, checker.declared.all[id].name.text, checker.signatures[init], 1, arguments);
        try checked.handed(checker, init, null, arguments);
        return madeHere(checker, one, init, Type.declared(id).withStar(), is_handled);
    }
    return Type.declared(id).withStar();
}

/// `Point { x: int, y: int }`, as somebody would write it.
fn form(checker: *Checker, id: declarations.Id) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(checker.arena, "{s} {{", .{checker.declared.all[id].name.text});
    var count: usize = 0;
    for (checker.structs[id].?.fields) |one| if (one.default == null) {
        try out.print(checker.arena, "{s} {s}: {s}", .{ if (count == 0) "" else ",", one.name.text, checker.typeText(one.type) });
        count += 1;
    };
    try out.appendSlice(checker.arena, " }");
    return out.items;
}

/// Makes sure that an object that goes into a field is a new one (M19). Another one would belong to its variable and to the field.
/// `place` is the name of the field, or `an array`.
pub fn keep(checker: *Checker, value: *const tree.Expression, place: []const u8) Error!void {
    if (origin(checker, value) != .old or checker.expressions.get(value) == .broken or generics.isTaken(checker, value)) return;
    const text = checker.source.slice(value.at);
    try checker.faults.add(.not_kept, value.at, "`{s}` cannot be kept in {s}, as it belongs to somebody else", .{ text, place }, try checker.print("write `{s}.copy()`", .{text}));
}

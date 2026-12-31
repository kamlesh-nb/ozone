//! What an enum or an exception consists of, and the values that are made of it and taken out of it: `Shape.Circle(2)` and `case Shape.Circle(r)`.
//!
//! An exception is an enum with a `message`, so there is one form for both. `checker.zig` calls `collect` before it looks at any function. `calls.zig`
//! comes here if the name of an enum, or a value of one, stands in front of a point, and `checker.zig` for each `case` of a `switch` over one.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const similar = @import("../names/similar.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const structs = @import("structs.zig");
const enum_texts = @import("enum_texts.zig");
const all_exceptions = @import("all_exceptions.zig");
const wants = @import("wants.zig");
const own_values = @import("values.zig");
const generics = @import("generics.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};

/// One of the values that a case carries.
pub const Carried = struct { name: tree.Name, type: Type };
pub const Case = struct {
    name: tree.Name,
    carries: []const Carried,
    /// What `toString` gives, and the number beside the case, if it has one. `enum_texts.zig` finds both.
    text: []const u8 = "",
    number: ?i128 = null,
};

/// The functions that every enum has by itself (G9 to G12a). A program cannot call `same`, which stands behind `==`.
pub const Given = enum { toString, name, value, from, same, hash };

pub const Enum = struct {
    is_exception: bool,
    cases: []Case,
    /// The type of the numbers beside the cases, if they have some.
    number: ?Type = null,
    /// Its functions by their names, with and without `self`.
    methods: std.StringHashMapUnmanaged(declarations.FunctionId) = .empty,
    /// Whether some case carries a text, or another enum that does.
    has_text: bool = false,

    /// The position of a case.
    pub fn case(one: *const Enum, name: []const u8) ?u32 {
        for (one.cases, 0..) |other, position| if (std.mem.eql(u8, other.name.text, name)) return @intCast(position);
        return null;
    }

    /// Whether some case carries something.
    pub fn carries(one: *const Enum) bool {
        for (one.cases) |other| if (other.carries.len > 0) return true;
        return false;
    }
};

/// A case, as the result of looking up what stands behind a point.
pub const Found = struct { enumeration: declarations.Id, number: u32 };

// ---- Declarations ----

/// Makes the entry of an enum or an exception, with the types that its cases carry.
pub fn entry(checker: *Checker, id: declarations.Id) Error!void {
    const made: Enum = switch (checker.declared.all[id].kind) {
        .enumeration => |enumeration| .{ .is_exception = enumeration.is_exception, .cases = try cases(checker, enumeration) },
        // The `T` of an enum is a value. It can be a text.
        .parameter => .{ .is_exception = false, .cases = &.{}, .has_text = true },
        .trait => if (id == checker.declared.exception) try all_exceptions.entry(checker) else return,
        else => return,
    };
    checker.enums[id] = made;
}

/// Whether an enum has a function with this name by itself, and an exception cannot have one of its own (G11a).
fn isOwn(name: []const u8) bool {
    return switch (std.meta.stringToEnum(Given, name) orelse return false) {
        .toString, .name, .value, .from => true,
        .same, .hash => false,
    };
}

/// Adds the functions to the enums and exceptions behind the first `known`. It reports names that are there twice (E0206), an exception without its `message`
/// (E0408), and an enum that carries itself (E0707).
pub fn complete(checker: *Checker, known: usize, first_function: usize) Error!void {
    const enums = checker.enums;
    for (checker.declared.functions[first_function..], first_function..) |function, id| {
        const owner = function.owner orelse continue;
        if (owner < known) continue;
        const one = if (enums[owner]) |*one| one else continue;
        const name = function.name;
        if (function.part) |part| {
            // What the trait of every exception brings along. The other parts are only compared or checked.
            if (part.role == .open or part.role == .brought or part.role == .known) try one.methods.put(checker.arena, name.text, @intCast(id));
            if (part.role == .brought) if (one.case(name.text)) |number| {
                try checker.faults.add(.declared_twice, one.cases[number].name.at, "every exception has a function `{s}` already", .{name.text}, "choose another name for the case");
            };
            continue;
        }
        // An enum has these two because of `Equal` and `Hash` (N6).
        const is_trait = !one.is_exception and (std.mem.eql(u8, name.text, "equals") or std.mem.eql(u8, name.text, "hash"));
        if (isOwn(name.text) or is_trait) {
            const help = "choose another name for this one";
            if (one.is_exception) try checker.faults.add(.declared_twice, name.at, "an exception cannot have a function `{s}`", .{name.text}, help) else try checker.faults.add(.declared_twice, name.at, "every enum has a function `{s}` already", .{name.text}, help);
            continue;
        }
        if (one.case(name.text)) |number| {
            try structs.declaredTwice(checker, name, one.cases[number].name);
            continue;
        }
        const other = try one.methods.getOrPut(checker.arena, name.text);
        if (other.found_existing) try structs.declaredTwice(checker, name, checker.declared.functions[other.value_ptr.*].name) else other.value_ptr.* = @intCast(id);
    }
    const states = try checker.arena.alloc(State, enums.len);
    @memset(states, .new);
    @memset(states[0..known], .done);
    for (enums[known..], known..) |found, id| {
        const one = found orelse continue;
        if (checker.declared.all[id].kind != .enumeration) continue;
        try enum_texts.settle(checker, &enums[id].?, checker.declared.all[id].kind.enumeration.cases);
        if (one.is_exception) try all_exceptions.compare(checker, one, @intCast(id));
        try follow(checker, states, @intCast(id));
    }
}

fn cases(checker: *Checker, enumeration: *const tree.Enum) Error![]Case {
    const all = try checker.arena.alloc(Case, enumeration.cases.len);
    for (enumeration.cases, all, 0..) |one, *made, position| {
        for (all[0..position]) |other| if (std.mem.eql(u8, other.name.text, one.name.text)) {
            try structs.declaredTwice(checker, one.name, other.name);
            break;
        };
        const carries = try checker.arena.alloc(Carried, one.carries.len);
        for (one.carries, carries, 0..) |parameter, *carried, place| {
            for (carries[0..place]) |other| if (std.mem.eql(u8, other.name.text, parameter.name.text)) {
                try structs.declaredTwice(checker, parameter.name, other.name);
                break;
            };
            carried.* = .{ .name = parameter.name, .type = try checker.valueType(parameter.type) };
            if (all_exceptions.isAny(checker.declared, carried.type)) carried.type = try all_exceptions.cannotStay(checker, parameter.type, "carried by a case");
            if (!carried.type.bare().isObject()) continue;
            try checker.faults.add(.object_in_case, parameter.type.at, "`{s}` is {s}, and a case only carries values", .{ parameter.name.text, try checker.described(carried.type.bare()) }, "put it into a struct, with this enum beside it");
            carried.type = .broken;
        }
        made.* = .{ .name = one.name, .carries = carries };
    }
    return all;
}

const State = enum { new, working, done };

/// Follows the enums that the cases carry. If that leads back, a value would have to be larger than itself.
fn follow(checker: *Checker, states: []State, id: declarations.Id) Error!void {
    if (states[id] == .done) return;
    states[id] = .working;
    defer states[id] = .done;
    for (checker.enums[id].?.cases) |one| for (one.carries) |carried| {
        const inner = carried.type.bare().enumeration() orelse continue;
        if (states[inner] != .working) {
            try follow(checker, states, inner);
            continue;
        }
        const name = checker.declared.all[inner].name.text;
        const way = if (inner == id) "" else try checker.print(", by way of `{s}`", .{checker.declared.all[id].name.text});
        try checker.faults.add(.contains_itself, carried.name.at, "`{s}` contains itself{s}", .{ name, way }, "a value would have to be larger than itself; carry something else");
    };
}

// ---- A case as a value ----

/// The enum or exception whose name stands here, as in `Light.Red`.
pub fn behind(checker: *const Checker, value: *const tree.Expression) ?declarations.Id {
    const one = expressions.withoutGroups(value);
    if (one.kind != .name and one.kind != .with_types) return null;
    const id = calls.declarationBehind(checker, one) orelse return null;
    return if (checker.declared.all[id].kind == .enumeration) id else null;
}

/// Finds a case by its name, and reports one that does not exist (E0210).
fn lookUp(checker: *Checker, id: declarations.Id, name: tree.Name) Error!?u32 {
    const one = &checker.enums[id].?;
    if (one.case(name.text)) |number| return number;
    var search: similar.Search = .start(name.text);
    for (one.cases) |other| search.look(other.name.text);
    const help = if (search.best) |word| try checker.print("did you mean `{s}`?", .{word}) else help: {
        var out: std.ArrayList(u8) = .empty;
        for (one.cases, 0..) |other, position| {
            const sign = if (position == 0) "" else if (position + 1 == one.cases.len) " and " else ", ";
            try out.print(checker.arena, "{s}`{s}`", .{ sign, other.name.text });
        }
        break :help try checker.print("it has {s}", .{out.items});
    };
    try checker.faults.add(.no_such_case, name.at, "`{s}` has no case `{s}`", .{ checker.declared.all[id].name.text, name.text }, help);
    return null;
}

/// Checks `Light.Red`, which is known while compiling. A case that carries something needs its values.
pub fn caseAlone(checker: *Checker, one: *const tree.Expression, id: declarations.Id) Error!Type {
    const name = one.kind.member.name;
    if (try calls.typeInFront(checker, one, .enumerated(id)) == .broken) return .broken;
    if (checker.enums[id].?.methods.contains(name.text)) {
        try checker.faults.add(.no_such_member, name.at, "`{s}` is a method", .{name.text}, try checker.print("write `{s}(..)` to call it", .{name.text}));
        return .broken;
    }
    const number = try lookUp(checker, id, name) orelse return .broken;
    if (try isWithout(checker, one.at, id, number)) return .broken;
    try checker.known.put(checker.arena, one, .{ .case = number });
    return .enumerated(id);
}

/// Reports a case that stands without the values that it carries.
fn isWithout(checker: *Checker, at: files.Range, id: declarations.Id, number: u32) Error!bool {
    const case = checker.enums[id].?.cases[number];
    const count = case.carries.len;
    if (count == 0) return false;
    const help = try checker.print("write `{s}`", .{try form(checker, id, number)});
    try checker.faults.add(.wrong_number_of_arguments, at, "`{s}` carries {d} value{s}", .{ case.name.text, count, if (count == 1) "" else "s" }, help);
    return true;
}

/// A case with the names of what it carries: `ShopException.TooFew(left)`.
fn form(checker: *Checker, id: declarations.Id, number: u32) Error![]const u8 {
    const case = checker.enums[id].?.cases[number];
    var out: std.ArrayList(u8) = .empty;
    try out.print(checker.arena, "{s}.{s}(", .{ checker.declared.all[id].name.text, case.name.text });
    for (case.carries, 0..) |one, position| try out.print(checker.arena, "{s}{s}", .{ if (position == 0) "" else ", ", one.name.text });
    try out.append(checker.arena, ')');
    return out.items;
}

/// Finds what `Shape.Circle(2)` or `e.message()` calls. `by_type` says that the name of the enum stands in front of the point. Null if there is a message.
pub fn called(checker: *Checker, target: *const tree.Expression, id: declarations.Id, by_type: bool) Error!?calls.Called {
    const name = target.kind.member.name;
    const one = &checker.enums[id].?;
    const method = if (one.methods.get(name.text)) |function| if (checker.declared.all[id].kind == .parameter) wants.known(checker, .enumerated(id), function) else function else null;
    if (method) |function| {
        const uses_object = checker.declared.functions[function].usesObject();
        try calls.canBeCalled(checker, name, checker.declared.all[id].full, function);
        if (uses_object != by_type) {
            all_exceptions.called(checker, function);
            return if (uses_object) .{ .method = function } else .{ .function = function };
        }
        try calls.wrongSide(checker, name, checker.declared.all[id].name.text, uses_object);
        return null;
    }
    if (std.meta.stringToEnum(Given, name.text)) |given| if (hasGiven(checker, id, given) and (given == .from) == by_type) return .{ .given = try canGive(checker, name, id, given) orelse return null };
    if (!by_type) {
        if (checker.declared.all[id].kind != .parameter) if (try own_values.called(checker, target, .enumerated(id))) |own| return own;
        if (std.mem.eql(u8, name.text, "from")) {
            try calls.wrongSide(checker, name, checker.declared.all[id].name.text, false);
            return null;
        }
        _ = try calls.noMember(checker, name, .enumerated(id), "method");
        return null;
    }
    const number = try lookUp(checker, id, name) orelse return null;
    if (one.cases[number].carries.len > 0) return .{ .case = .{ .enumeration = id, .number = number } };
    try carriesNothing(checker, name);
    return null;
}

/// Whether it is a function that a program can call. An exception has no `name` (G11) and no `hash` (N6), and an `Exception` only what is in the trait (R11).
fn hasGiven(checker: *const Checker, id: declarations.Id, given: Given) bool {
    if (given == .same or checker.declared.all[id].kind != .enumeration) return false;
    return given != .name and given != .hash or !checker.enums[id].?.is_exception;
}

/// Whether an enum has one of the functions that depend on its cases. Null if there is a message.
fn canGive(checker: *Checker, name: tree.Name, id: declarations.Id, given: Given) Error!?calls.Given {
    const one = &checker.enums[id].?;
    const word = checker.declared.all[id].name.text;
    if (given == .hash) if (addressIn(checker, id)) |carried| {
        try checker.faults.add(.no_such_member, name.at, "a `{s}` has no hash", .{word}, try whyAddress(checker, carried, "Hash"));
        return null;
    };
    if (given == .value and one.number == null) {
        try checker.faults.add(.no_such_member, name.at, "the cases of `{s}` have no numbers", .{word}, "write one beside each case, as in `Low = 1`; `toString()` gives the text");
        return null;
    }
    if (given == .from and one.carries()) {
        try checker.faults.add(.no_such_member, name.at, "`{s}` has no `from`, as its cases carry values", .{word}, "write a function with a `switch`");
        return null;
    }
    return .{ .enumeration = id, .what = given };
}

/// What `from` gets: a number if the cases have numbers, and a text otherwise. `types` is the checker or what comes of it.
pub fn givenParameter(types: anytype, id: declarations.Id) Type {
    return types.enums[id].?.number orelse .string;
}

/// The type of the result of such a function.
pub fn givenResult(types: anytype, id: declarations.Id, what: Given) Type {
    return switch (what) {
        .toString, .name => .string,
        .value => types.enums[id].?.number.?,
        .from => Type.enumerated(id).withQuestion(),
        .same => .bool,
        .hash => .ulong,
    };
}

/// The first value of an enum that cannot be compared: an address (G6), or a `T` that could be one, as long as no `where` says something else.
pub fn addressIn(checker: *const Checker, id: declarations.Id) ?*const Carried {
    for (checker.enums[id].?.cases) |one| for (one.carries) |*carried| {
        const kind = carried.type.bare();
        if (kind == .ptr) return carried;
        if (checker.declared.isParameter(kind)) {
            if (!wants.isFact(checker, kind, checker.declared.language.equal) and !wants.isFact(checker, kind, checker.declared.language.hash)) return carried;
        } else if (kind.enumeration()) |inner| if (inner != id) if (addressIn(checker, inner)) |found| return found;
    };
    return null;
}

/// Why this value cannot be compared. `trait` is the one that a `T` would need.
pub fn whyAddress(checker: *Checker, carried: *const Carried, trait: []const u8) Error![]const u8 {
    if (!checker.declared.isParameter(carried.type)) return checker.print("`{s}` is an address, which cannot be compared", .{carried.name.text});
    const word = checker.typeText(carried.type.bare());
    return checker.print("not every `{s}` can be compared; add `where {s}: {s}`", .{ word, word, trait });
}

fn carriesNothing(checker: *Checker, name: tree.Name) Error!void {
    try checker.faults.add(.not_a_function, name.at, "`{s}` carries nothing", .{name.text}, "remove the brackets behind it");
}

// ---- A case in a `switch` ----

/// Checks the value of a `case` and gives the number of its case, which it also writes down as the known value. Null if there is a message about it.
pub fn caseValue(checker: *Checker, one: *const tree.Expression, id: declarations.Id) Error!?i128 {
    const number = try pattern(checker, one, id) orelse return null;
    try checker.known.put(checker.arena, one, .{ .case = number });
    return number;
}

/// Finds the case that a value of a `case` names. What it takes out gets the types of what the case carries (G3).
fn pattern(checker: *Checker, one: *const tree.Expression, id: declarations.Id) Error!?u32 {
    const inner = expressions.withoutGroups(one);
    const target = if (inner.kind == .call) expressions.withoutGroups(inner.kind.call.function) else inner;
    if (target.kind == .member) try generics.settle(checker, expressions.withoutGroups(target.kind.member.of));
    const other = (if (target.kind == .member) behind(checker, target.kind.member.of) else null) orelse {
        if (inner.kind != .call) {
            const before = checker.faults.items.items.len;
            try expressions.expect(checker, one, .enumerated(id), "this `case`", .{});
            if (checker.faults.items.items.len > before) return null;
            if (expressions.converted(checker, one)) |known| return known.case;
            if (checker.expressions.get(one) == .broken) return null;
        }
        try checker.faults.add(.unknown_case, one.at, "the value of a `case` has to be known while compiling", .{}, try checker.print("write a case of `{s}`", .{checker.declared.all[id].name.text}));
        return null;
    };
    if (other != id) {
        const needed = try checker.described(.enumerated(id));
        try checker.faults.add(.other_type, one.at, "this `case` needs {s}, and this is {s}", .{ needed, try checker.described(.enumerated(other)) }, "");
        return null;
    }
    if (try calls.typeInFront(checker, target, .enumerated(id)) == .broken) return null;
    const number = try lookUp(checker, id, target.kind.member.name) orelse return null;
    if (inner.kind != .call) return if (try isWithout(checker, one.at, id, number)) null else number;
    const case = checker.enums[id].?.cases[number];
    if (case.carries.len == 0) {
        try carriesNothing(checker, target.kind.member.name);
        return null;
    }
    const names = inner.kind.call.arguments;
    if (names.len != case.carries.len) {
        const help = try checker.print("write `{s}`, with a name or `_` for each value", .{try form(checker, id, number)});
        try checker.faults.add(.wrong_number_of_arguments, one.at, "`{s}` carries {d} value{s}, and this takes out {d}", .{ case.name.text, case.carries.len, if (case.carries.len == 1) "" else "s", names.len }, help);
        return null;
    }
    // An `_` has no variable.
    for (names, case.carries) |name, carried| if (checker.variableBehind(name)) |variable| {
        checker.variables[variable] = carried.type;
    };
    return number;
}

/// Reports the cases that a `switch` without a `default` leaves out (G4). `taken` has those that some `case` always takes.
pub fn allTaken(checker: *Checker, at: files.Range, id: declarations.Id, taken: *const std.AutoHashMapUnmanaged(i128, u32)) Error!void {
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (checker.enums[id].?.cases, 0..) |one, number| if (!taken.contains(@intCast(number))) {
        try out.print(checker.arena, "{s}`{s}.{s}`", .{ if (count == 0) "" else ", ", checker.declared.all[id].name.text, one.name.text });
        count += 1;
    };
    if (count > 0) try checker.faults.add(.case_missing, at, "this `switch` does not handle {s}", .{out.items}, "add a `case` for it, or a `default`; a `case` with a condition does not count");
}

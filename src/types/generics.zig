//! Generic code: which copies of it there are, for which types, and what a function does with a `T` (9.2).
//!
//! A function or a struct with type parameters is checked as it is written. Its `T` is a type of its own there, about which nobody knows anything, and which
//! counts as an object from `new`, so that nothing is allowed that is not allowed for every type (N2). All messages come from there. Whoever uses it with
//! `int` gets a copy in which `T` stands for `int`, and the later stages treat that copy like code that somebody has written (N4).
//!
//! Whether a function keeps a `T` cannot be seen in its first line (N4a). `rounds.zig` therefore begins with the assumption that it keeps none. If the checker
//! then finds a parameter in a place that has to be responsible for it, `keeps` notes that, and the next round knows it.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const copies = @import("../names/copies.zig");
const scopes = @import("../names/scopes.zig");
const Type = @import("table.zig").Type;
const checking = @import("checker.zig");
const rounds = @import("rounds.zig");
const arrays = @import("arrays.zig");
const calls = @import("calls.zig");
const expressions = @import("expressions.zig");
const all_exceptions = @import("all_exceptions.zig");
const wants = @import("wants.zig");
const trait_types = @import("trait_types.zig");

const Checker = checking.Checker;
const Error = error{OutOfMemory};

/// A piece of generic code, or a copy of one.
pub const Code = union(enum) { type: declarations.Id, function: declarations.FunctionId };

/// What is known about the generic code of a program.
pub const State = struct {
    /// Whether there is any. If not, one round is enough for the whole program.
    is_used: bool = false,
    /// The copies so far, by what was copied and the types.
    copies: std.StringHashMapUnmanaged(Code) = .empty,
    /// The parameters that a function keeps, by the function that the program has written and the number of the variable.
    kept: std.AutoHashMapUnmanaged(struct { declarations.FunctionId, u32 }, void) = .empty,
    /// The functions with the result `T` that make it or hand it on, by the function that the program has written.
    hands: std.AutoHashMapUnmanaged(declarations.FunctionId, void) = .empty,
    /// The structs whose traits with type parameters are known (see `trait_types.zig`).
    settled: std.AutoHashMapUnmanaged(declarations.Id, void) = .empty,
    /// For what a struct has written for a trait with type parameters, the function that the trait wants there.
    wanted: std.AutoHashMapUnmanaged(declarations.FunctionId, declarations.FunctionId) = .empty,
    /// Whether this round has found something that the ones before did not know.
    is_new: bool = false,
    /// The same for what a function keeps or hands on, which can make an earlier answer about its result wrong.
    keeps_more: bool = false,
    /// The code that is being looked at, and for each copy the code that has asked for it.
    current: ?Code = null,
    parents: std.AutoHashMapUnmanaged(Code, Code) = .empty,
    /// Where the types never come to an end (N4e).
    endless: ?struct { at: files.Range, name: []const u8 } = null,
    /// The copies that need a `Copy` of their types, from the time when nobody could tell yet.
    waiting: std.ArrayList(Waiting) = .empty,
};

/// The place that asks for a copy, and the code around it.
const Waiting = struct { at: files.Range, head: declarations.Id, made: declarations.Id, given: []const Type, current: ?Code };

/// How often the types of the same code can grow, each time within the one before, until this counts as endless.
const most_growths = 4;

// ---- The copy for some types ----

/// The type behind `Box<int>`, where it is written as a type.
pub fn written(checker: *Checker, one: *const tree.Type, named: tree.NamedType) Error!Type {
    const head = checker.meanings.generics.get(one) orelse return .broken;
    const found = try withTypes(checker, head, named.at, named.arguments);
    return if (one.kind == .pointer) checkStar(checker, one, found) else found;
}

/// `*Box<int>` is right, and an enum is a value, to which no `*` belongs.
fn checkStar(checker: *Checker, one: *const tree.Type, found: Type) Error!Type {
    if (found == .broken or found.isObject()) return if (found == .broken) found else found.withStar();
    try checker.faults.add(.unknown_type, one.at, "there is no type `*{s}`", .{checker.typeText(found)}, "a `*` belongs to an object from `new`, and this is a value");
    return .broken;
}

/// The same for the types behind a name in an expression. The name gets the copy as its meaning, so that from here on it is one like any other.
pub fn settle(checker: *Checker, one: *const tree.Expression) Error!void {
    const typed = checker.meanings.typed.get(one) orelse return;
    const head = typed.declaration orelse return;
    if (checker.declared.all[head].kind == .function) return;
    const found = try withTypes(checker, head, typed.at, typed.types);
    _ = checker.meanings.names.remove(one);
    const id = found.declaration() orelse found.enumeration() orelse return;
    try checker.meanings.names.put(checker.arena, one, .{ .declaration = id });
}

/// The copy of a declaration for the types in a `<..>`, or `broken` with a message.
pub fn withTypes(checker: *Checker, head: declarations.Id, at: files.Range, types: []const *tree.Type) Error!Type {
    const given = try checker.arena.alloc(Type, types.len);
    var is_right = true;
    for (types, given, 0..) |inner, *to, position| {
        to.* = try checker.valueType(inner);
        if (to.* == .broken or !try fitsParameter(checker, inner.at, .{ .type = head }, position, to.*)) is_right = false;
    }
    return if (is_right) typeFor(checker, head, given, at) else .broken;
}

/// The copy of a struct, an enum or a trait for these types. The first time that somebody asks for it, it is made.
pub fn typeFor(checker: *Checker, head: declarations.Id, given: []const Type, at: files.Range) Error!Type {
    const id: declarations.Id = id: {
        // Inside of `struct Box<T>`, a `Box<T>` is the struct itself.
        if (std.mem.eql(Type, checker.declared.all[head].given, given)) break :id head;
        try trait_types.settle(checker, head);
        const waits = checker.is_completing and wants.needsFields(checker, checker.declared.all[head].wants, .{ .own = given });
        if (!waits and !try wants.check(checker, at, checker.declared.all[head].wants, .{ .own = given, .from = checker.declared.all[head].given }, checker.declared.all[head].name.text)) return .broken;
        const key = try keyFor(checker, .{ .type = head }, given);
        if (checker.generics.copies.get(key)) |known| {
            if (waits) try checker.generics.waiting.append(checker.arena, .{ .at = at, .head = head, .made = known.type, .given = given, .current = checker.generics.current });
            break :id known.type;
        }
        // Whoever only guesses could have a wrong length in it.
        if (checker.only_guesses or try isEndless(checker, .{ .type = head }, given, at)) return .broken;
        const full = try nameWith(checker, checker.declared.all[head].full, given);
        const before = checker.faults.items.items.len;
        const known = checker.declared.all.len;
        const first = checker.declared.functions.len;
        const made = try copies.ofType(checker.arena, checker.declared, checker.faults, head, given, full);
        try scopes.resolveFrom(checker.arena, checker.source, checker.declared, checker.meanings, checker.faults, known);
        // What is wrong with the names has a message about the code that was copied.
        checker.faults.items.items.len = before;
        try checker.generics.copies.put(checker.arena, key, .{ .type = made });
        if (checker.generics.current) |current| try checker.generics.parents.put(checker.arena, .{ .type = made }, current);
        checker.generics.is_new = true;
        try rounds.makeRoom(checker);
        // The functions of the copy are at the end of the list, and those that its traits bring come behind them.
        const count = checker.declared.functions.len;
        for (first..count) |number| try trait_types.settleCopy(checker, @intCast(number), checker.declared.all[head].given, given);
        try trait_types.settle(checker, made);
        if (waits) try checker.generics.waiting.append(checker.arena, .{ .at = at, .head = head, .made = made, .given = given, .current = checker.generics.current });
        try rounds.complete(checker);
        break :id made;
    };
    return if (checker.declared.all[head].kind == .enumeration) .enumerated(id) else .declared(id);
}

/// Asks again for each copy that had to wait for the fields of its types. A copy that should not exist has a message, and loses its functions, as they would
/// only say the same again.
pub fn askAgain(checker: *Checker) Error!void {
    for (checker.generics.waiting.items) |one| {
        // The copy names itself, as in its `self: C<File>`. Whoever has asked for it gets the message.
        const inside = if (one.current) |code| switch (code) {
            .type => |id| id,
            .function => |id| checker.declared.functions[id].owner,
        } else null;
        if (inside == one.made) continue;
        checker.generics.current = one.current;
        const head = checker.declared.all[one.head];
        if (try wants.check(checker, one.at, head.wants, .{ .own = one.given, .from = head.given }, head.name.text)) continue;
        for (checker.declared.function_list.items) |*function| {
            if (function.owner == one.made) function.is_left_out = true;
        }
    }
    checker.generics.waiting.clearRetainingCapacity();
}

/// The same for a function.
fn functionFor(checker: *Checker, head: declarations.FunctionId, given: []const Type, at: files.Range) Error!?declarations.FunctionId {
    const one = checker.declared.functions[head];
    if (std.mem.eql(Type, one.given, given)) return head;
    const key = try keyFor(checker, .{ .function = head }, given);
    if (checker.generics.copies.get(key)) |known| return known.function;
    if (checker.only_guesses or try isEndless(checker, .{ .function = head }, given, at)) return null;
    const before = checker.faults.items.items.len;
    const made = try copies.ofFunction(checker.arena, checker.declared, head, given, try nameWith(checker, one.name.text, given));
    try scopes.resolveFrom(checker.arena, checker.source, checker.declared, checker.meanings, checker.faults, checker.declared.all.len);
    checker.faults.items.items.len = before;
    try checker.generics.copies.put(checker.arena, key, .{ .function = made });
    if (checker.generics.current) |current| try checker.generics.parents.put(checker.arena, .{ .function = made }, current);
    checker.generics.is_new = true;
    try trait_types.settleCopy(checker, made, one.given, given);
    try rounds.complete(checker);
    return made;
}

fn keyFor(checker: *Checker, head: Code, given: []const Type) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(checker.arena, "{t}{d}", .{ head, switch (head) {
        inline else => |id| id,
    } });
    for (given) |one| try out.print(checker.arena, ",{d}", .{@intFromEnum(one)});
    return out.items;
}

/// `Box<int>` for `Box<T>`, and `first<int>` for `first`.
fn nameWith(checker: *Checker, name: []const u8, given: []const Type) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(checker.arena, name[0 .. std.mem.indexOfScalar(u8, name, '<') orelse name.len]);
    for (given, 0..) |one, position| try out.print(checker.arena, "{s}{s}", .{ if (position == 0) "<" else ", ", checker.typeText(one) });
    try out.append(checker.arena, '>');
    return out.items;
}

/// Checks whether a type can stand for a type parameter (N4c, G8, T4). There is a message if not.
fn fitsParameter(checker: *Checker, at: files.Range, head: Code, position: usize, kind: Type) Error!bool {
    const name = switch (head) {
        .function => |id| checker.declared.functions[id].type_parameters[position].text,
        .type => |id| switch (checker.declared.all[id].kind) {
            .structure => |structure| structure.type_parameters[position].text,
            .enumeration => |enumeration| enumeration.type_parameters[position].text,
            .trait => |trait| trait.type_parameters[position].text,
            else => unreachable,
        },
    };
    const help: []const u8 = help: {
        if (kind.hasQuestion()) break :help try checker.print("write `{s}`; where something can be missing, the generic code itself has a `?{s}`", .{ checker.typeText(kind.withoutQuestion()), name });
        if (all_exceptions.isAny(checker.declared, kind)) break :help "`Exception` can be any of them, and only the type of a single one can be kept";
        if (!kind.hasStar()) if (kind.declaration()) |id| if (checker.declared.all[id].kind == .trait) {
            break :help try checker.print("write `*{s}`, as the objects of a trait differ in size", .{checker.typeText(kind)});
        };
        if (head == .type and checker.declared.all[head.type].kind == .enumeration and kind.bare().isObject()) {
            break :help if (checker.declared.isParameter(kind)) "it could be an object, and an enum only carries values" else "it is an object, and an enum only carries values; a struct can have it";
        }
        return true;
    };
    try checker.faults.add(.not_for_parameter, at, "`{s}` cannot stand for the `{s}` of `{s}`", .{ checker.typeText(kind), name, switch (head) {
        .function => |id| checker.declared.functions[id].name.text,
        .type => |id| checker.declared.all[id].name.text,
    } }, help);
    return false;
}

// ---- Types without end ----

/// Whether this copy is one of a row in which each needs a larger one (N4e). The copies of a finite program can grow within each other as well, but not again
/// and again.
fn isEndless(checker: *Checker, head: Code, given: []const Type, at: files.Range) Error!bool {
    var smallest = depthIn(checker, given);
    var growths: usize = 0;
    var next = checker.generics.current;
    while (next) |one| : (next = checker.generics.parents.get(one)) {
        if (!std.meta.eql(origin(checker, one), head)) continue;
        const depth = depthIn(checker, switch (one) {
            .type => |id| checker.declared.all[id].given,
            .function => |id| checker.declared.functions[id].given,
        });
        if (depth >= smallest) continue;
        smallest = depth;
        growths += 1;
    }
    if (growths < most_growths) return false;
    if (checker.generics.endless == null) checker.generics.endless = .{ .at = at, .name = switch (head) {
        .type => |id| checker.declared.all[id].name.text,
        .function => |id| checker.declared.functions[id].name.text,
    } };
    return true;
}

/// What the program has written, for a copy of it.
fn origin(checker: *const Checker, one: Code) Code {
    return switch (one) {
        .type => |id| .{ .type = checker.declared.all[id].like orelse id },
        .function => |id| .{ .function = checker.declared.functions[id].like orelse id },
    };
}

/// How many types stand in each other: 2 for `Box<Box<int>>`.
fn depthIn(checker: *const Checker, given: []const Type) usize {
    var most: usize = 0;
    for (given) |one| {
        const id = one.bare().declaration() orelse one.bare().enumeration() orelse continue;
        const inner = if (arrays.behind(checker, one)) |shape| 1 + depthIn(checker, &.{shape.element}) else if (checker.declared.all[id].given.len > 0) 1 + depthIn(checker, checker.declared.all[id].given) else 0;
        most = @max(most, inner);
    }
    return most;
}

/// Reports it, once the rounds are over. Each copy has the same place in the source, so this is the one that the program has written.
pub fn reportEndless(checker: *Checker) Error!void {
    const found = checker.generics.endless orelse return;
    try checker.faults.add(.endless_types, found.at, "each `{s}` needs another one with a larger type", .{found.name}, "the compiler would never come to an end; do not put the type parameter into a larger type here");
}

/// Remembers what is being looked at, so that the copies for which it asks know where they come from.
pub fn lookAt(checker: *Checker, id: declarations.FunctionId) Error!void {
    const own: Code = .{ .function = id };
    checker.generics.current = own;
    if (checker.declared.functions[id].owner) |owner| if (checker.declared.all[owner].like != null) {
        const found = try checker.generics.parents.getOrPut(checker.arena, own);
        if (!found.found_existing) found.value_ptr.* = .{ .type = owner };
    };
}

// ---- Calls ----

/// The function that a call leads to, if the one that it names is generic: the copy for the types that somebody has written, or that follow from the arguments
/// (N1). `typed` has the types that are written. Null if there is a message.
pub fn chosen(checker: *Checker, one: *const tree.Expression, called: calls.Called, typed: ?scopes.Typed, name: []const u8, arguments: []const *tree.Expression) Error!?calls.Called {
    const id, const skipped: usize = switch (called) {
        .function => |id| .{ id, 0 },
        .method => |id| .{ id, 1 },
        else => .{ null, 0 },
    };
    const names: []const tree.Name = if (id) |number| checker.declared.functions[number].type_parameters else &.{};
    if (typed) |own| if (own.types.len != names.len) {
        // Behind the name of a function, `scopes.zig` has compared them already.
        const help = if (names.len == 0) "remove the `<..>`" else "write as many as its declaration has";
        if (names.len == 0) try checker.faults.add(.wrong_number_of_types, own.at, "`{s}` takes no types", .{name}, help) else {
            try checker.faults.add(.wrong_number_of_types, own.at, "`{s}` needs {d} type{s}, and there {s} {d}", .{ name, names.len, if (names.len == 1) "" else "s", if (own.types.len == 1) "is" else "are", own.types.len }, help);
        }
        return null;
    };
    if (names.len == 0) return if (id == null or try canUse(checker, one, id.?, &.{})) called else null;
    const head = id.?;
    const given = if (typed) |own| given: {
        const all = try checker.arena.alloc(Type, own.types.len);
        for (own.types, all) |inner, *to| {
            to.* = try checker.valueType(inner);
            if (to.* == .broken) return null;
        }
        break :given all;
    } else given: {
        const signature = checker.signatures[head];
        // The number of the arguments has a message of its own, which says more.
        if (arguments.len + skipped < signature.needed or arguments.len + skipped > signature.parameters.len) return called;
        break :given try follow(checker, one, head, skipped, name, arguments) orelse return null;
    };
    for (given, 0..) |kind, position| {
        if (!try fitsParameter(checker, if (typed) |own| own.types[position].at else one.at, .{ .function = head }, position, kind)) return null;
    }
    if (!try canUse(checker, one, head, given)) return null;
    const found = try functionFor(checker, head, given, one.at) orelse return null;
    return if (called == .method) .{ .method = found } else .{ .function = found };
}

/// Checks the `where` of a function that is called with the types `given` (N3, N3b).
fn canUse(checker: *Checker, call: *const tree.Expression, id: declarations.FunctionId, given: []const Type) Error!bool {
    const one = checker.declared.functions[id];
    if (one.wants.len == 0) return true;
    const outer = if (one.owner) |owner| checker.declared.all[owner].given else &.{};
    return wants.check(checker, call.at, one.wants, .{ .own = given, .outer = outer, .from = one.given }, one.name.text);
}

/// Finds the types from the arguments. A written number comes last, since it takes the type of its place if there is one (V1).
fn follow(checker: *Checker, one: *const tree.Expression, head: declarations.FunctionId, skipped: usize, name: []const u8, arguments: []const *tree.Expression) Error!?[]const Type {
    const function = checker.declared.functions[head];
    const parameters = checker.signatures[head].parameters[skipped..];
    const found = try checker.arena.alloc(?Type, function.given.len);
    @memset(found, null);
    for ([_]bool{ false, true }) |is_open| {
        try trait_types.follow(checker, head, found);
        for (arguments, parameters[0..arguments.len]) |argument, pattern| {
            if ((expressions.open(argument) != .no) != is_open or expressions.withoutGroups(argument).kind == .missing) continue;
            if (!hasOpen(checker, pattern, function.given, found)) continue;
            const own = try typeEarly(checker, argument);
            // Checking the argument once more brings its message.
            if (own == .broken or own == .void) {
                _ = try expressions.expression(checker, argument, null);
                if (own == .void) try checker.faults.add(.other_type, argument.at, "this gives no value for `{s}`", .{name}, "a function gives a value if its result is written: `fn f(): int`");
                return null;
            }
            match(checker, pattern, own, function.given, found, true);
        }
    }
    try trait_types.follow(checker, head, found);
    const all = try checker.arena.alloc(Type, found.len);
    for (found, all, function.type_parameters) |kind, *to, parameter| to.* = kind orelse {
        const help = try checker.print("write {s}, as in `{s}<{s}>(..)`", .{ if (found.len == 1) "it" else "all types", name, if (found.len == 1) "int" else "int, .." });
        try checker.faults.add(.types_not_known, one.at, "the type `{s}` of `{s}` does not follow from the arguments", .{ parameter.text, name }, help);
        return null;
    };
    return all;
}

/// Whether a type has a type parameter in it that could still become another type through one more argument.
fn hasOpen(checker: *const Checker, pattern: Type, given: []const Type, found: []const ?Type) bool {
    for (given, found) |own, kind| if (own.bare() == pattern.bare()) return kind == null or !kind.?.hasStar() and pattern.hasStar();
    if (arrays.behind(checker, pattern)) |shape| return hasOpen(checker, shape.element, given, found);
    const id = pattern.bare().declaration() orelse pattern.bare().enumeration() orelse return false;
    for (checker.declared.all[id].given) |inner| if (hasOpen(checker, inner, given, found)) return true;
    return false;
}

/// The type of an argument before anybody knows what it has to be. Within a statement, each is only worked out once, since the arguments of the arguments
/// would be read again and again otherwise.
fn typeEarly(checker: *Checker, argument: *const tree.Expression) Error!Type {
    if (checker.early.get(argument)) |known| return known;
    const state = checker.state;
    const handled = checker.handled;
    const found = try arrays.typeQuietly(checker, argument);
    checker.handled = handled;
    checker.state = state;
    checker.ways = null;
    try checker.early.put(checker.arena, argument, found);
    return found;
}

/// Compares the type of a parameter with that of its argument, and notes what stands in the place of a type parameter. What does not fit together is left for
/// the comparison of the arguments, which has the better messages. `is_whole` says that this is the type of the argument itself, and not one within a `<..>`.
pub fn match(checker: *const Checker, pattern: Type, own: Type, given: []const Type, found: []?Type, is_whole: bool) void {
    for (given, found) |parameter, *slot| if (parameter.bare() == pattern.bare()) {
        var kind = if (pattern.hasQuestion()) own.withoutQuestion() else own;
        // Whoever only uses a `*User` needs no code of its own for it. A trait has only objects behind an address.
        const is_trait = if (kind.bare().declaration()) |id| checker.declared.all[id].kind == .trait else false;
        if (is_whole and is_trait) kind = kind.withStar() else if (is_whole and !pattern.hasStar()) kind = kind.withoutStar();
        // The unknown type of the function around it is passed on as the one that it is.
        if (kind.isObject() and checker.declared.isParameter(kind)) kind = kind.withStar();
        const before = slot.* orelse {
            slot.* = kind;
            return;
        };
        if (kind.hasStar() and before == kind.withoutStar()) slot.* = kind;
        return;
    };
    if (arrays.behind(checker, pattern)) |shape| {
        if (arrays.behind(checker, own)) |other| match(checker, shape.element, other.element, given, found, false);
        return;
    }
    const a = checker.declared.all[pattern.bare().declaration() orelse pattern.bare().enumeration() orelse return];
    const b = checker.declared.all[own.bare().declaration() orelse own.bare().enumeration() orelse return];
    if (a.given.len == 0 or a.given.len != b.given.len) return;
    // Two copies of the same struct have the same declaration in the source.
    if (a.module != b.module or a.name.at.start != b.name.at.start) return;
    for (a.given, b.given) |inner, other| match(checker, inner, other, given, found, false);
}

// ---- What a function keeps ----

/// Whether a value is a parameter of the type `T` that goes to a place which is responsible for it. Then the function keeps it (N4a), and the next round knows.
pub fn keeps(checker: *Checker, value: *const tree.Expression) Error!bool {
    const inner = expressions.withoutGroups(value);
    if (inner.kind != .name) return false;
    const id = checker.variableBehind(inner) orelse return false;
    const function = checker.declared.functions[checker.function_id orelse return false];
    const skipped = @intFromBool(function.hasOwnSelf());
    if (id < skipped or id - skipped >= function.parameters.len) return false;
    if (!checker.meanings.parameters.contains(function.parameters[id - skipped].type)) return false;
    const found = try checker.generics.kept.getOrPut(checker.arena, .{ decides(checker, checker.function_id.?) orelse return false, id });
    if (!found.found_existing) noteNew(checker);
    return true;
}

/// The function whose body says what happens to a `T` (N4a). For everything that belongs to a function of a trait, it is the body in the trait, so that whoever calls
/// it through the trait knows it too. Null if the trait has none: then the function only uses what it gets.
fn decides(checker: *const Checker, id: declarations.FunctionId) ?declarations.FunctionId {
    const function = checker.declared.functions[id];
    const own = if (function.part) |part| part.checked orelse return null else own: {
        // If the trait has no body, `traits.zig` has the message about a function that keeps something.
        const wanted = checker.generics.wanted.get(id) orelse break :own id;
        break :own checker.declared.functions[wanted].part.?.checked orelse id;
    };
    return checker.declared.functions[own].like orelse own;
}

/// Notes that a function with the result `T` gives an object for which the caller is responsible from then on, as `pop` does (N4a).
pub fn noteHandedOn(checker: *Checker, value: *const tree.Expression) Error!void {
    const id = checker.function_id orelse return;
    const function = checker.declared.functions[id];
    if (followsTrait(checker, id) or !isParameterResult(checker, function) or checker.result.hasStar()) return;
    if (!try handsOn(checker, value) or checker.generics.hands.contains(function.like orelse id)) return;
    if (!(try checker.generics.hands.getOrPut(checker.arena, function.like orelse id)).found_existing) noteNew(checker);
}

fn noteNew(checker: *Checker) void {
    checker.generics.is_new = true;
    checker.generics.keeps_more = true;
}

/// Whether a value is a new `*T`, or the variable of one. If one side of a `??` is, the other one has to be it too.
fn handsOn(checker: *Checker, value: *const tree.Expression) Error!bool {
    const inner = expressions.withoutGroups(value);
    const left, const right: ?*const tree.Expression = switch (inner.kind) {
        .choice => |choice| .{ choice.then, choice.otherwise },
        .fallback => |fallback| .{ fallback.value, if (fallback.otherwise == .value) fallback.otherwise.value else null },
        .caught => |caught| .{ caught.value, if (caught.otherwise == .value) caught.otherwise.value else null },
        else => {
            const variable = if (inner.kind == .name) checker.variableBehind(inner) orelse return false else null;
            // A parameter that somebody else keeps can still be shown.
            if (variable) |id| return id >= checker.signatures[checker.function_id.?].parameters.len and checker.variables[id].hasStar();
            return (try arrays.typeQuietly(checker, inner)).hasStar() and calls.makesObject(checker, inner);
        },
    };
    return try handsOn(checker, left) or if (right) |other| try handsOn(checker, other) else false;
}

/// Whether a trait says what the function gives, so that its body does not decide it.
fn followsTrait(checker: *const Checker, id: declarations.FunctionId) bool {
    return checker.declared.functions[id].part != null or checker.generics.wanted.contains(id);
}

/// The `T` of a result `T`, `?T` or `OddException!T`.
fn parameterInResult(function: declarations.Function) ?*const tree.Type {
    const result = function.result orelse return null;
    return if (result.kind == .failing) result.kind.failing.value else result;
}

fn isParameterResult(checker: *const Checker, function: declarations.Function) bool {
    return checker.meanings.parameters.contains(parameterInResult(function) orelse return false);
}

/// Gives each parameter that is a `T` the type that the function needs: `*User` if it keeps the object, and `User` if it only uses it. A result shows
/// something that lies in an argument, or it is a new `T` from a function with a `Self`, which never comes from `new` (see `wants.zig`), unless `noteHandedOn` has
/// seen something else.
pub fn fitSignature(checker: *Checker, id: declarations.FunctionId, signature: *checking.Signature) Error!void {
    const function = checker.declared.functions[id];
    if (function.c != null) return;
    const keeper = decides(checker, id);
    const skipped = signature.parameters.len - function.parameters.len;
    for (function.parameters, skipped..) |parameter, position| {
        if (!checker.meanings.parameters.contains(parameter.type)) continue;
        if (signature.takes.len == 0) {
            // They are given anew in each round, and nobody else may see that.
            signature.parameters = try checker.arena.dupe(Type, signature.parameters);
            signature.takes = try checker.arena.alloc(bool, signature.parameters.len);
            @memset(signature.takes, false);
        }
        const kind = checker.meanings.types.get(parameter.type) orelse continue;
        const is_kept = checker.generics.kept.contains(.{ keeper orelse id, @intCast(position) }) and keeper != null;
        @constCast(signature.parameters)[position] = if (is_kept) kind else kind.withoutStar();
        signature.takes[position] = is_kept and kind.isObjectOrMissing();
    }
    // M12a: what a function of a trait gives is always made for the caller, so it is a `*User` for a `T` that is one.
    if (followsTrait(checker, id) or !isParameterResult(checker, function) or signature.result == .broken) return;
    // For `OddException!T`, the type stands at the whole.
    const kind = checker.meanings.types.get(function.result.?) orelse return;
    signature.result = if (checker.generics.hands.contains(function.like orelse id)) kind else kind.withoutStar();
}

/// Whether a value is a parameter that lies in the place of the caller and belongs to this function: the `x` of `fn wrap<T>(x: T): Box<T>` for `T = User`. It
/// can go to a field, although it is a name.
pub fn isTaken(checker: *const Checker, value: *const tree.Expression) bool {
    const inner = expressions.withoutGroups(value);
    if (inner.kind != .name) return false;
    const takes = checker.signatures[checker.function_id orelse return false].takes;
    const id = checker.variableBehind(inner) orelse return false;
    return id < takes.len and takes[id];
}

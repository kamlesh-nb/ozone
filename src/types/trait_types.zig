//! Traits with type parameters: `Source<int>`, and the `T` that follows from `S: Source<T>` (9.1, T9).
//!
//! `Source<int>` is a copy of the trait `Source<T>`, just as `Box<int>` is one of `Box<T>`, with a number and functions of its own. So everybody who compares
//! two traits compares two numbers and does not have to think about types. This file makes sure that these numbers are there: `settle` finds out which trait stands
//! behind the `impl Source<int>` of a struct, and behind each `where S: Source<T>`. The stage of the names cannot do that, as it does not know what a
//! `Box<[3]int>` between the brackets is.
//!
//! A `where` with a `T` in it means another trait for each `T`. `putIn` puts the types of a copy in the place of the type parameters, and `follow` goes
//! the other way: a struct has the trait only once, so the types behind its `impl` say what the `T` is.

const std = @import("std");
const files = @import("../source/files.zig");
const declarations = @import("../names/declarations.zig");
const copies = @import("../names/copies.zig");
const parts = @import("../names/traits.zig");
const scopes = @import("../names/scopes.zig");
const arrays = @import("arrays.zig");
const generics = @import("generics.zig");
const wants = @import("wants.zig");
const Type = @import("table.zig").Type;
const Checker = @import("checker.zig").Checker;

const Error = error{OutOfMemory};
const Want = parts.Want;

/// Settles everything that the program has written. The tables come after it, since they contain the functions that a struct gets from its traits.
pub fn settleAll(checker: *Checker) Error!void {
    if (!checker.generics.is_used) return;
    var id: declarations.Id = 0;
    while (id < checker.declared.all.len) : (id += 1) try settle(checker, id);
    var number: declarations.FunctionId = 0;
    while (number < checker.declared.functions.len) : (number += 1) try settleFunction(checker, number);
}

/// Finds out which traits with type parameters a struct has and what its `where` asks for, unless that is known already. `wants.zig` comes here before it looks at
/// the traits of a struct, as the types behind one `impl` can ask for the traits of another struct.
pub fn settle(checker: *Checker, id: declarations.Id) Error!void {
    if (checker.declared.all[id].kind != .structure) return;
    if ((try checker.generics.settled.getOrPut(checker.arena, id)).found_existing) return;
    const current = checker.generics.current;
    const only_guesses = checker.only_guesses;
    defer {
        checker.generics.current = current;
        checker.only_guesses = only_guesses;
    }
    checker.only_guesses = false;
    // The copy of a trait that is made here must not bring this struct into the tables, which still lacks some of its functions.
    const is_completing = checker.is_completing;
    checker.is_completing = true;
    defer checker.is_completing = is_completing;
    checker.generics.current = .{ .type = id };
    const one = checker.declared.all[id];
    const found = if (one.like) |from|
        try replaced(checker, one.wants, checker.declared.all[from].given, one.given)
    else
        try written(checker, one.wants, one.given, &.{});
    checker.declared.all_list.items[id].wants = found;
    for (one.kind.structure.traits) |named| {
        const head = try copies.traitBehind(checker.arena, checker.declared, checker.faults, one.module, named) orelse continue;
        if (checker.declared.all[head].given.len == 0 or named.arguments.len != checker.declared.all[head].given.len) continue;
        const trait = (try generics.withTypes(checker, head, named.at, named.arguments)).declaration() orelse continue;
        // Two of them have a message, and only the first one counts.
        const has_other = for (checker.declared.all[id].traits) |other| {
            if (checker.declared.all[other].like == head) break true;
        } else false;
        if (has_other) continue;
        const first = checker.declared.functions.len;
        try copies.giveTrait(checker.arena, checker.declared, checker.faults, id, trait);
        try resolve(checker, first);
        for (checker.declared.functions[first..], first..) |wanted, number| {
            if (wanted.part.?.role != .wanted) continue;
            for (checker.declared.functions[0..first], 0..) |own, written_by_struct| {
                if (own.owner != id or own.part != null or own.kind != .method or !std.mem.eql(u8, own.name.text, wanted.name.text)) continue;
                try checker.generics.wanted.put(checker.arena, @intCast(written_by_struct), @intCast(number));
            }
        }
    }
}

/// The same for the `where` of a function.
pub fn settleFunction(checker: *Checker, id: declarations.FunctionId) Error!void {
    const one = checker.declared.functions[id];
    if (one.wants.len == 0) return;
    const current = checker.generics.current;
    defer checker.generics.current = current;
    checker.generics.current = .{ .function = id };
    const outer = if (one.owner) |owner| checker.declared.all[owner].given else &.{};
    // The list can grow meanwhile, so its place is looked up afterwards.
    const found = try written(checker, one.wants, one.given, outer);
    checker.declared.function_list.items[id].wants = found;
}

/// Gives a copy of a function, or a method in the copy of a struct, what its `where` means for its types.
pub fn settleCopy(checker: *Checker, id: declarations.FunctionId, from: []const Type, given: []const Type) Error!void {
    const one = checker.declared.functions[id];
    if (one.wants.len == 0) return;
    const is_completing = checker.is_completing;
    checker.is_completing = true;
    defer checker.is_completing = is_completing;
    const found = try replaced(checker, one.wants, from, given);
    checker.declared.function_list.items[id].wants = found;
    // The type parameters that a method still has can do now what the new trait says.
    for (checker.declared.functions[id].wants) |want| {
        if (want.of == .own and want.position < one.given.len and isGeneric(checker, want.trait)) try know(checker, one.given[want.position], want.trait);
    }
}

fn isGeneric(checker: *const Checker, trait: declarations.Id) bool {
    return checker.declared.all[trait].given.len > 0;
}

/// Reads the types behind the traits of a `where`, and gives each type parameter the functions that it has because of them.
fn written(checker: *Checker, all: []const Want, own: []const Type, outer: []const Type) Error![]const Want {
    const made = try checker.arena.dupe(Want, all);
    for (made) |*want| {
        if (want.arguments.len == 0) continue;
        const trait = (try generics.withTypes(checker, want.trait, want.at, want.arguments)).declaration() orelse continue;
        want.trait = trait;
        want.arguments = &.{};
        try know(checker, if (want.of == .own) own[want.position] else outer[want.position], trait);
    }
    return made;
}

fn replaced(checker: *Checker, all: []const Want, from: []const Type, to: []const Type) Error![]const Want {
    const made = try checker.arena.dupe(Want, all);
    for (made) |*want| want.trait = try traitFor(checker, want.trait, from, to, want.at) orelse want.trait;
    return made;
}

fn know(checker: *Checker, parameter: Type, trait: declarations.Id) Error!void {
    // For a copy with `int` in the place of the `T`, nothing has to be known.
    if (!checker.declared.isParameter(parameter)) return;
    const first = checker.declared.functions.len;
    try copies.knowTrait(checker.arena, checker.declared, checker.faults, parameter, trait);
    try resolve(checker, first);
}

/// Finds the names in new functions. A fault in them has its message at the trait.
fn resolve(checker: *Checker, first: usize) Error!void {
    if (first == checker.declared.functions.len or checker.meanings.functions.len < first) return;
    const before = checker.faults.items.items.len;
    try scopes.resolveFrom(checker.arena, checker.source, checker.declared, checker.meanings, checker.faults, checker.declared.all.len);
    checker.faults.items.items.len = before;
}

// ---- One type in the place of another ----

/// The trait that a `where` means if the types `to` stand in the place of the type parameters `from`. Null if there is a message.
pub fn traitFor(checker: *Checker, trait: declarations.Id, from: []const Type, to: []const Type, at: files.Range) Error!?declarations.Id {
    if (!isGeneric(checker, trait) or from.len == 0) return trait;
    return (try putIn(checker, .declared(trait), from, to, at)).declaration();
}

/// `Box<T>` with `int` for `T` is `Box<int>`.
fn putIn(checker: *Checker, kind: Type, from: []const Type, to: []const Type, at: files.Range) Error!Type {
    for (from, to) |parameter, given| if (parameter.bare() == kind.bare()) {
        const found = if (parameter.hasStar() and !kind.hasStar()) given.withoutStar() else given;
        return if (kind.hasQuestion() and !found.hasQuestion()) found.withQuestion() else found;
    };
    const inner = if (arrays.behind(checker, kind)) |shape| inner: {
        const element = try putIn(checker, shape.element, from, to, at);
        if (element == shape.element) return kind;
        break :inner try arrays.kind(checker, .{ .element = element, .length = shape.length });
    } else inner: {
        const id = kind.bare().declaration() orelse kind.bare().enumeration() orelse return kind;
        const one = checker.declared.all[id];
        if (one.given.len == 0) return kind;
        const types = try checker.arena.alloc(Type, one.given.len);
        for (one.given, types) |before, *now| {
            now.* = try putIn(checker, before, from, to, at);
            if (now.* == .broken) return .broken;
        }
        break :inner try generics.typeFor(checker, one.like orelse id, types, at);
    };
    if (inner == .broken) return .broken;
    const whole = if (kind.hasStar()) inner.withStar() else inner;
    return if (kind.hasQuestion()) whole.withQuestion() else whole;
}

// ---- What follows from a trait ----

/// Finds more of the types of a call: if `S` is a `Countdown` and `where S: Source<T>` stands at the function, then `T` is what `Countdown` has behind its `impl`.
/// One type can lead to the next, so this goes on for as long as something is found.
pub fn follow(checker: *Checker, head: declarations.FunctionId, found: []?Type) Error!void {
    const function = checker.declared.functions[head];
    for (function.wants) |_| for (function.wants) |want| {
        if (want.of != .own or !isGeneric(checker, want.trait)) continue;
        const own = try same(checker, found[want.position] orelse continue, want.trait) orelse continue;
        const exact = try checker.arena.alloc(?Type, found.len);
        @memset(exact, null);
        for (checker.declared.all[want.trait].given, checker.declared.all[own].given) |pattern, kind| generics.match(checker, pattern, kind, function.given, exact, false);
        // No other type can be right, whatever the arguments have said.
        for (exact, found) |kind, *slot| slot.* = kind orelse slot.*;
    };
}

/// The trait that a type has of the same declaration as `trait`: `Source<int>`, if the question is about a `Source<T>`.
pub fn same(checker: *Checker, kind: Type, trait: declarations.Id) Error!?declarations.Id {
    const id = kind.bare().declaration() orelse return null;
    const head = checker.declared.all[trait].like orelse trait;
    if ((checker.declared.all[id].like orelse id) == head) return id;
    try settle(checker, id);
    for (checker.declared.all[id].traits) |one| {
        if ((checker.declared.all[one].like orelse one) != head) continue;
        if (!checker.declared.isParameter(kind) or wants.isFact(checker, kind, one)) return one;
    }
    return null;
}

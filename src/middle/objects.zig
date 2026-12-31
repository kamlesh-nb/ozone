//! The part of the builder that knows objects: where they lie, how they are made, and how their fields get their first values.
//!
//! `builder.zig` comes here for each value whose type is a struct, and for each field. An object is made directly where it is needed (S1): in
//! its variable, in the field of another object, or in the place of the caller. A value that exists already is never moved or copied. It
//! gets another name, which is its address.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const expressions = @import("../types/expressions.zig");
const structs = @import("../types/structs.zig");
const calls = @import("../types/calls.zig");
const traits = @import("../types/traits.zig");
const isReal = @import("../types/numbers.zig").isReal;
const Shape = @import("../types/arrays.zig").Shape;
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const Builder = @import("builder.zig").Builder;
const leaving = @import("leaving.zig");
const optional = @import("optional.zig");
const failing = @import("failing.zig");
const arrays = @import("arrays.zig");

const Error = error{OutOfMemory};

// ---- Where an object is ----

/// The variable that has an object or is a name for it. A new object gets a variable of its own, and ends with the statement (M1a).
pub fn object(builder: *Builder, value: *const tree.Expression) Error!steps.VariableId {
    const inner = expressions.withoutGroups(value);
    if (inner.kind == .name) return builder.program.meanings.names.get(inner).?.variable;
    const result = try made(builder, inner, calls.origin(builder.program.types, inner) != .new);
    try leaving.addVariable(builder, inner.at, result);
    return result;
}

/// The parameter that a value names, if its object belongs to this function and lies in the place of the caller.
fn taken(builder: *const Builder, inner: *const tree.Expression) ?steps.VariableId {
    if (inner.kind != .name) return null;
    const id = builder.program.meanings.names.get(inner).?.variable;
    return if (builder.variables.items[id].is_taken) id else null;
}

/// The variable with an object for a parameter that keeps it. It has exactly the type of the parameter, which matters for a `?User`.
pub fn forTaking(builder: *Builder, value: *const tree.Expression, kind: Type) Error!steps.VariableId {
    const inner = expressions.withoutGroups(value);
    if (taken(builder, inner)) |id| if (builder.variables.items[id].type == kind) return id;
    _ = try builder.program.needsEnd(kind);
    const result = try builder.variable("object", kind);
    try store(builder, result, inner);
    return result;
}

/// The same without its end. If the object goes on to somewhere else at once, the variable is no name, also for `undefined`.
fn made(builder: *Builder, inner: *const tree.Expression, is_name: bool) Error!steps.VariableId {
    if (!is_name) if (taken(builder, inner)) |id| return id;
    const kind = builder.program.types.expressions.get(inner).?;
    const result = try builder.variable("object", if (is_name) kind.withoutStar() else kind);
    builder.variables.items[result].is_name = is_name;
    try store(builder, result, inner);
    return result;
}

/// The variable whose `*User` is handed on, which is one that has a name or a new one. The next step has to take it from there.
pub fn handOn(builder: *Builder, value: *const tree.Expression) Error!steps.VariableId {
    const inner = expressions.withoutGroups(value);
    if (inner.kind == .name) return builder.program.meanings.names.get(inner).?.variable;
    // Its deletion can be the only place where the `deinit` is needed.
    const kind = builder.program.types.expressions.get(inner).?.withStar();
    _ = try builder.program.needsEnd(kind);
    const result = try builder.variable("object", kind);
    try store(builder, result, inner);
    return result;
}

/// The same for a place with the type `kind`, which can be that of a trait.
fn handOnAs(builder: *Builder, value: *const tree.Expression, kind: Type) Error!steps.VariableId {
    const result = try handOn(builder, value);
    try builder.program.table(builder.variables.items[result].type, kind);
    return result;
}

/// The variable with an object that somebody else is going to have, without its end: an element of a new array, or a field.
pub fn forGood(builder: *Builder, value: *const tree.Expression, kind: Type) Error!steps.VariableId {
    if (kind.hasStar() and expressions.withoutGroups(value).kind != .missing) return handOnAs(builder, value, kind);
    const inner = expressions.withoutGroups(value);
    // `undefined` has the type of its place.
    return made(builder, inner, false);
}

/// The place of `a.b[i].c`, or of an object.
pub fn place(builder: *Builder, value: *const tree.Expression) Error!steps.Place {
    const inner = expressions.withoutGroups(value);
    if (inner.kind == .element) {
        const outer = try withoutIndex(builder, inner.kind.element.of, try place(builder, inner.kind.element.of));
        var element = try field(builder, outer, 0);
        element.index = try builder.operand(inner.kind.element.position);
        // One that is known fits into an `int`, whatever its type is.
        if (element.index.? == .known) element.index.?.known.type = .int;
        return element;
    }
    if (inner.kind != .member or builder.isWholeChain(inner)) return .{ .of = try object(builder, inner), .path = &.{} };
    const member = inner.kind.member;
    builder.part = member.of;
    const outer = try withoutIndex(builder, member.of, try place(builder, member.of));
    if (member.optional) try optional.ask(builder, member.of.at, outer);
    return field(builder, outer, builder.program.types.fields.get(inner).?);
}

/// The same place without an index. For what lies in an element, the element gets a name.
fn withoutIndex(builder: *Builder, value: *const tree.Expression, one: steps.Place) Error!steps.Place {
    if (one.index == null) return one;
    const kind = builder.program.types.expressions.get(expressions.withoutGroups(value)).?;
    const result = try builder.variable("object", kind.withoutStar());
    builder.variables.items[result].is_name = true;
    try builder.step(value.at, .{ .name = .{ .to = result, .from = one } });
    return .{ .of = result, .path = &.{} };
}

/// The variable with the object in front of the point of a method. Behind a `?.`, the chain goes on only if there is one.
pub fn inFront(builder: *Builder, of: *const tree.Expression, is_optional: bool) Error!steps.VariableId {
    builder.part = of;
    if (!is_optional) return object(builder, of);
    const from = try withoutIndex(builder, of, try place(builder, of));
    try optional.ask(builder, of.at, from);
    if (from.path.len == 0) return from.of;
    const result = try builder.variable("object", builder.program.types.expressions.get(expressions.withoutGroups(of)).?.bare());
    builder.variables.items[result].is_name = true;
    try builder.step(of.at, .{ .name = .{ .to = result, .from = from } });
    return result;
}

fn field(builder: *Builder, of: steps.Place, position: u32) Error!steps.Place {
    const path = try builder.program.arena.alloc(u32, of.path.len + 1);
    @memcpy(path[0..of.path.len], of.path);
    path[of.path.len] = position;
    return .{ .of = of.of, .path = path };
}

/// Makes a new object in the one that `to` has or names. If the object exists already, `to` becomes another name for it, or gets it if `to`
/// is a variable for a `*User`.
pub fn store(builder: *Builder, to: steps.VariableId, inner: *const tree.Expression) Error!void {
    if (inner.kind == .missing) return optional.setMissing(builder, inner.at, to);
    if (builder.isWholeChain(inner)) return optional.chain(builder, inner, to);
    const own = builder.variables.items[to];
    const kind = builder.program.types.expressions.get(inner).?;
    if (kind.bare() != own.type.bare() and traits.isTrait(builder.program.types, own.type)) {
        // An object of another type goes to a `Shape`. It is made as what it is, and then handed on or named.
        try builder.program.table(kind, own.type);
        if (own.type.hasStar()) return builder.step(inner.at, .{ .move = .{ .to = .{ .of = to, .path = &.{} }, .from = try handOn(builder, inner) } });
        return builder.step(inner.at, .{ .name = .{ .to = to, .from = try place(builder, inner) } });
    }
    if (own.type.hasQuestion() and !own.type.hasStar() and !own.is_name and isPlainlyMade(builder, inner)) {
        const whole: steps.Place = .{ .of = to, .path = &.{} };
        const room = try roomIn(builder, inner.at, whole, own.type.bare());
        try store(builder, room, inner);
        return builder.step(inner.at, .{ .full = whole });
    }
    switch (inner.kind) {
        .call => try builder.call(inner, to),
        .fields => |fields| try make(builder, inner, to, fields.values),
        .array, .filled => try arrays.make(builder, inner, to),
        .make => |new| {
            // If something in the brackets can leave, the memory has to wait, because nobody would give it back.
            const waits = switch (new.content) {
                .fields => |values| leaving.anyFieldLeaves(builder, values),
                .arguments => |arguments| leaving.anyLeaves(builder, arguments),
            };
            if (!waits) try builder.step(inner.at, .{ .new = .{ .to = to } });
            switch (new.content) {
                .fields => |values| try make(builder, inner, to, values),
                .arguments => |arguments| {
                    const handler = builder.handler;
                    builder.handler = null;
                    try builder.callFunction(inner.at, builder.program.types.calls.get(inner).?.init, .{ .copy = to }, arguments, null, handler);
                },
            }
        },
        .choice => try builder.branches(inner, to),
        .fallback => try optional.orElse(builder, inner, to),
        .before => |before| try failing.passOn(builder, before.value, to),
        .caught => try failing.orCatch(builder, inner, to),
        .cast => |cast| if (builder.program.types.expressions.get(cast.value).?.bare().isObject()) {
            try narrow(builder, inner.at, to, cast.value);
        } else try builder.step(inner.at, .{ .at_address = .{ .to = to, .address = try builder.operand(cast.value) } }),
        else => if (if (own.is_name) null else taken(builder, inner)) |from| {
            try builder.step(inner.at, .{ .move = .{ .to = .{ .of = to, .path = &.{} }, .from = from } });
        } else if (builder.variables.items[to].type.hasStar()) {
            try builder.step(inner.at, .{ .move = .{ .to = .{ .of = to, .path = &.{} }, .from = try handOn(builder, inner) } });
        } else try builder.step(inner.at, .{ .name = .{ .to = to, .from = try place(builder, inner) } }),
    }
}

/// `s as Square`: `to` becomes a name for the same object if it is one, and has nothing otherwise (T5). In a function that a struct takes over from a trait,
/// the type of `self` is known, and so is the answer.
fn narrow(builder: *Builder, at: files.Range, to: steps.VariableId, value: *const tree.Expression) Error!void {
    const kind = builder.program.types.expressions.get(value).?;
    const from = try place(builder, value);
    if (!traits.isTrait(builder.program.types, kind) and kind.bare() != builder.variables.items[to].type.bare()) return optional.setMissing(builder, at, to);
    try builder.step(at, .{ .name = .{ .to = to, .from = from } });
}

/// Whether a value makes a `User` that is always there. It can be made directly in a `?User`, which has the object in front and a byte behind it.
/// What can be missing brings a byte of its own.
fn isPlainlyMade(builder: *const Builder, inner: *const tree.Expression) bool {
    const types = builder.program.types;
    if (inner.kind == .fields or inner.kind == .array or inner.kind == .filled) return true;
    return inner.kind == .call and !(if (builder.part == inner) calls.typeAlone(types, inner) else types.expressions.get(inner).?).hasQuestion();
}

// ---- Fields ----

/// `p.x = v` and `p.x += v`. The object in front of the field is found first, and only once (V4d).
pub fn assign(builder: *Builder, at: files.Range, target: *const tree.Expression, one: tree.Assignment) Error!void {
    const to = try place(builder, target);
    const kind = builder.program.types.expressions.get(target).?;
    if (kind.bare().isObject()) return giveField(builder, at, to, kind, one.value);
    const ends_old = try builder.program.needsEnd(kind);
    if (one.sign == .@"=") return builder.step(at, .{ .set = .{ .to = to, .value = try builder.operand(one.value), .ends_old = ends_old } });
    const old = try builder.variable("value", kind);
    const is_taken = builder.program.types.taken.contains(target);
    try builder.step(target.at, if (is_taken) .{ .value = .{ .to = old, .from = to } } else .{ .read = .{ .to = old, .from = to } });
    const result = try builder.variable("value", kind);
    try builder.between(at, result, one.sign, .{ .made = .{ .copy = old } }, one.value);
    const new = if (is_taken) try optional.fitted(builder, at, result, kind.withQuestion()) else result;
    try builder.step(at, .{ .set = .{ .to = to, .value = .{ .copy = new }, .ends_old = ends_old } });
}

/// Gives a field another object, `p.start = Point(1)`. The new one is made first, since it can still use the old one, which ends then (M5b, M23).
/// Only the first object of a field in an `init` is made directly in it, if the field could not start by itself. In a loop, or behind another
/// assignment, it cannot be seen here whether it is the first one, and `checks/fields.zig` decides.
fn giveField(builder: *Builder, at: files.Range, to: steps.Place, kind: Type, value: *const tree.Expression) Error!void {
    _ = try builder.program.needsEnd(kind);
    if (isFirst(builder, to)) return fill(builder, at, to, kind, value);
    const from = if (kind.hasStar()) try handOnAs(builder, value, kind) else try made(builder, expressions.withoutGroups(value), false);
    try builder.step(at, .{ .replace = .{ .to = to, .from = from } });
}

/// Whether nothing can have given this field an object before.
fn isFirst(builder: *Builder, to: steps.Place) bool {
    const types = builder.program.types;
    if (builder.makes == null or to.of != 0 or to.path.len != 1) return false;
    const one = types.structs[builder.makes.?].?.fields[to.path[0]];
    // One that can be missing is so from the beginning (S4).
    if (one.default != null or one.type.hasQuestion()) return false;
    if (one.type.declaration()) |inner| if (structs.startsAlone(types, inner)) return false;
    if (builder.given.isSet(to.path[0]) or builder.loops.items.len > 0) return false;
    builder.given.set(to.path[0]);
    return true;
}

/// `a = Point(a.x + 1)`, and `u = new User("Eve")` for a `*User`. A `*User` never ends by this: `checks/ends.zig` makes sure that `u` has none.
pub fn giveVariable(builder: *Builder, at: files.Range, id: steps.VariableId, value: *const tree.Expression) Error!void {
    const to: steps.Place = .{ .of = id, .path = &.{} };
    // Its own object has gone, since a function keeps a `T` on every way.
    if (builder.variables.items[id].is_taken) return builder.step(at, .{ .move = .{ .to = to, .from = try made(builder, expressions.withoutGroups(value), false) } });
    if (!builder.variables.items[id].type.hasStar()) return builder.step(at, .{ .replace = .{ .to = to, .from = try made(builder, expressions.withoutGroups(value), false) } });
    const from = try handOnAs(builder, value, builder.variables.items[id].type);
    // `u = u` changes nothing.
    if (from != id) try builder.step(at, .{ .move = .{ .to = to, .from = from } });
}

/// Makes an object directly in a field that is empty.
fn fill(builder: *Builder, at: files.Range, to: steps.Place, kind: Type, value: *const tree.Expression) Error!void {
    const inner = expressions.withoutGroups(value);
    if (inner.kind == .missing) return startMissing(builder, at, to, kind);
    if (kind.hasStar()) return builder.step(at, .{ .move = .{ .to = to, .from = try handOnAs(builder, value, kind) } });
    if (kind.hasQuestion() and !isPlainlyMade(builder, inner) or canBeFound(inner)) return builder.step(at, .{ .move = .{ .to = to, .from = try made(builder, inner, false) } });
    const room = try roomIn(builder, at, to, kind);
    try builder.store(value.at, room, value);
    try builder.step(at, .{ .full = to });
}

/// Whether a value can come from the left side of a `??`. Such an object exists before the field gets it, so it can only be moved there.
fn canBeFound(value: *const tree.Expression) bool {
    const inner = expressions.withoutGroups(value);
    return switch (inner.kind) {
        .fallback => true,
        // The only name that can come here is that of a parameter that the function keeps.
        .name => true,
        .choice => |choice| canBeFound(choice.then) or canBeFound(choice.otherwise),
        .caught => |caught| caught.otherwise == .value and canBeFound(caught.otherwise.value),
        else => false,
    };
}

/// Lets an empty field begin as `undefined`.
pub fn startMissing(builder: *Builder, at: files.Range, to: steps.Place, kind: Type) Error!void {
    try builder.step(at, .{ .set = .{ .to = to, .value = .{ .known = .{ .type = kind, .value = .missing } } } });
}

/// A name for a place whose object is going to be made.
pub fn roomIn(builder: *Builder, at: files.Range, to: steps.Place, kind: Type) Error!steps.VariableId {
    const room = try builder.variable("object", kind.bare());
    builder.variables.items[room].is_name = true;
    try builder.step(at, .{ .room = .{ .to = room, .in = to } });
    return room;
}

// ---- Making an object ----

/// `Point { x: 1 }`: first the values that are written, in their order, and then the defaults of the other fields.
fn make(builder: *Builder, inner: *const tree.Expression, to: steps.VariableId, values: []const tree.FieldValue) Error!void {
    const program = builder.program;
    const id = program.meanings.names.get(inner).?.declaration;
    const one = program.types.structs[id].?;
    const given = try program.arena.alloc(bool, one.fields.len);
    @memset(given, false);
    const whole: steps.Place = .{ .of = to, .path = &.{} };
    if (leaving.anyFieldLeaves(builder, values)) {
        try fillLater(builder, inner, to, one, values, given);
    } else for (values) |value| {
        const position = one.field(value.name.text).?;
        given[position] = true;
        const at = value.value.at;
        const inside = try field(builder, whole, position);
        const kind = one.fields[position].type;
        if (kind.bare().isObject()) try fill(builder, at, inside, kind, value.value) else try builder.step(at, .{ .set = .{ .to = inside, .value = try builder.operand(value.value) } });
    }
    for (given, 0..) |is_given, position| if (!is_given) try startField(builder, inner.at, whole, id, @intCast(position));
    if (one.deinit != null) try builder.step(inner.at, .{ .full = whole });
}

/// Calculates all values first and puts them into the fields behind that. If one of them leaves, there is no half of an object that nobody could end.
fn fillLater(builder: *Builder, inner: *const tree.Expression, to: steps.VariableId, one: structs.Struct, values: []const tree.FieldValue, given: []bool) Error!void {
    const Later = struct { value: steps.Operand, held: ?usize };
    const all = try builder.program.arena.alloc(Later, values.len);
    for (values, all) |value, *later| {
        const position = one.field(value.name.text).?;
        given[position] = true;
        const kind = one.fields[position].type;
        if (!kind.bare().isObject()) {
            later.* = .{ .value = try builder.operand(value.value), .held = null };
            continue;
        }
        const needs_end = try builder.program.needsEnd(kind);
        const from = if (kind.hasStar()) try handOnAs(builder, value.value, kind) else try made(builder, expressions.withoutGroups(value.value), false);
        // What has a name is on the list already.
        const held = if (needs_end and from >= builder.written) try leaving.hold(builder, value.value.at, from) else null;
        later.* = .{ .value = .{ .move = from }, .held = held };
    }
    if (builder.variables.items[to].type.hasStar()) try builder.step(inner.at, .{ .new = .{ .to = to } });
    for (values, all) |value, later| {
        const inside = try field(builder, .{ .of = to, .path = &.{} }, one.field(value.name.text).?);
        try builder.step(value.value.at, if (later.value == .move) .{ .move = .{ .to = inside, .from = later.value.move } } else .{ .set = .{ .to = inside, .value = later.value } });
    }
    var left = all.len;
    while (left > 0) {
        left -= 1;
        if (all[left].held) |position| leaving.handedOn(builder, position);
    }
}

/// The beginning of every `init`: each field that can start by itself does so (S3, S4).
pub fn startFields(builder: *Builder, at: files.Range, id: declarations.Id) Error!void {
    for (0..builder.program.types.structs[id].?.fields.len) |position| try startField(builder, at, .{ .of = 0, .path = &.{} }, id, @intCast(position));
}

/// Puts the fields that need an end on the list, for the case that the `init` fails (R17). Which of them have an object then is found out by
/// `checks/fields.zig`, which takes out the other steps.
pub fn endFields(builder: *Builder, at: files.Range, id: declarations.Id) Error!void {
    const fields = builder.program.types.structs[id].?.fields;
    var positions: std.ArrayList(u32) = .empty;
    var left = fields.len;
    while (left > 0) {
        left -= 1;
        if (try builder.program.needsEnd(fields[left].type)) try positions.append(builder.program.arena, @intCast(left));
    }
    if (positions.items.len > 0) try leaving.add(builder, at, .{ .fields = positions.items });
}

/// Gives a field its default, or the empty value of its type. An object that needs to be told something stays away, and
/// `checks/fields.zig` makes sure that the `init` makes it.
fn startField(builder: *Builder, at: files.Range, of: steps.Place, id: declarations.Id, position: u32) Error!void {
    const types = builder.program.types;
    const one = types.structs[id].?.fields[position];
    const to = try field(builder, of, position);
    if (one.type.hasQuestion() and (one.default == null or expressions.withoutGroups(one.default.?).kind == .missing)) return startMissing(builder, at, to, one.type);
    if (one.type.hasStar()) {
        const default = one.default orelse return;
        const value = try builder.defaultValue(at, one.type, default, .{ .field = .{ .structure = id, .position = position } });
        return builder.step(at, .{ .move = .{ .to = to, .from = value.move } });
    }
    if (one.type.hasQuestion() and one.type.bare().isObject()) {
        const value = try builder.variable("value", one.type);
        const number = try builder.program.number(.{ .field = .{ .structure = id, .position = position } });
        try builder.step(at, .{ .call = .{ .to = value, .function = number, .arguments = &.{} } });
        return builder.step(at, .{ .move = .{ .to = to, .from = value } });
    }
    // An enum and an address have no empty value, so the `init` has to choose one.
    if (one.default == null and (one.type.enumeration() != null or one.type == .ptr)) return;
    const inner = one.type.declaration() orelse {
        const value: steps.Operand = if (one.default) |default|
            try builder.defaultValue(at, one.type, default, .{ .field = .{ .structure = id, .position = position } })
        else
            nothing(one.type);
        return builder.step(at, .{ .set = .{ .to = to, .value = value } });
    };
    if (one.default == null and !structs.startsAlone(types, inner)) return;
    const room = try roomIn(builder, at, to, one.type);
    if (one.default != null) {
        const number = try builder.program.number(.{ .field = .{ .structure = id, .position = position } });
        try builder.step(at, .{ .call = .{ .to = room, .function = number, .arguments = &.{} } });
    } else try startAlone(builder, at, room, inner);
    try builder.step(at, .{ .full = to });
}

/// The value of a number, a `bool` or a text that nobody has set.
fn nothing(kind: Type) steps.Operand {
    return .{ .known = .{ .type = kind, .value = if (kind.isText()) .{ .text = "" } else if (kind == .bool) .{ .truth = false } else if (isReal(kind)) .{ .real = 0 } else if (kind == .decimal) .{ .decimal = 0 } else .{ .whole = 0 } } };
}

/// Makes an array whose elements all begin by themselves.
fn startElements(builder: *Builder, at: files.Range, to: steps.VariableId, shape: Shape) Error!void {
    const kind = shape.element;
    if (shape.length == 0) return builder.step(at, .{ .list = .{ .to = to, .values = &.{} } });
    if (!kind.bare().isObject()) {
        const value: steps.Operand = if (kind.hasQuestion()) .{ .known = .{ .type = kind, .value = .missing } } else nothing(kind);
        return builder.step(at, .{ .fill = .{ .to = to, .value = value } });
    }
    const round = try arrays.beginRound(builder, at, shape.length);
    const inside: steps.Place = .{ .of = to, .path = try builder.program.arena.dupe(u32, &.{0}), .index = .{ .copy = round.index } };
    if (kind.hasQuestion()) try startMissing(builder, at, inside, kind) else {
        // An element is made alone and then moved, as in `[x; N]`. The verifier counts complete elements, and not rooms for them.
        const made_alone = try builder.variable("object", kind);
        try startAlone(builder, at, made_alone, kind.declaration().?);
        try builder.step(at, .{ .move = .{ .to = inside, .from = made_alone } });
    }
    try arrays.endRound(builder, at, round);
    try builder.step(at, .{ .full = .{ .of = to, .path = &.{} } });
}

/// Makes an object that needs to be told nothing.
fn startAlone(builder: *Builder, at: files.Range, to: steps.VariableId, id: declarations.Id) Error!void {
    const program = builder.program;
    const one = program.types.structs[id].?;
    if (one.array) |shape| return startElements(builder, at, to, shape);
    const init = one.init orelse {
        for (0..one.fields.len) |position| try startField(builder, at, .{ .of = to, .path = &.{} }, id, @intCast(position));
        return;
    };
    const arguments = try program.arena.alloc(steps.Operand, program.types.signatures[init].parameters.len);
    arguments[0] = .{ .copy = to };
    for (arguments[1..], 1..) |*argument, position| argument.* = try builder.leftOut(at, init, position);
    try builder.step(at, .{ .call = .{ .to = null, .function = try program.number(.{ .function = init }), .arguments = arguments } });
}

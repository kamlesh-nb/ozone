//! What a struct consists of: its fields with their types, its methods, and whether an object can be made without being told anything.
//!
//! `checker.zig` calls `collect` before it looks at any function, because functions and structs can stand in any order. The
//! result is a `Struct` for each declaration that is one. `calls.zig` looks up fields and methods in it, and the middle form takes the
//! order of the fields from it.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const declarations = @import("../names/declarations.zig");
const expressions = @import("expressions.zig");
const Type = @import("table.zig").Type;
const responsible = @import("responsible.zig");
const arrays = @import("arrays.zig");
const traits = @import("traits.zig");
const checking = @import("checker.zig");
const Checker = checking.Checker;

const Error = error{OutOfMemory};

pub const Field = struct {
    name: tree.Name,
    type: Type,
    default: ?*const tree.Expression,
    /// Whether only the functions of the struct give it a value (S9).
    is_read_only: bool = false,
};

pub const Struct = struct {
    fields: []const Field = &.{},
    /// Its methods by their names, with and without `self`.
    methods: std.StringHashMapUnmanaged(declarations.FunctionId) = .empty,
    /// Its `init`, or null if its objects are made with `{ .. }` (S2a).
    init: ?declarations.FunctionId = null,
    /// Its `deinit`, if it has one.
    deinit: ?declarations.FunctionId = null,
    /// Whether something has to happen when one of its objects ends, apart from giving back its texts.
    needs_end: bool = false,
    /// Whether it has a text in it. Then something has to happen at the end of an object as well, but it can be copied together with its texts.
    has_text: bool = false,
    /// For an array, its elements and its length. Its only field stands for all elements then.
    array: ?arrays.Shape = null,
    /// For a trait, its functions. It has no fields.
    trait: ?traits.Trait = null,
    /// The traits that the struct has.
    traits: []const declarations.Id = &.{},

    /// The position of a field.
    pub fn field(one: Struct, name: []const u8) ?u32 {
        for (one.fields, 0..) |other, position| if (std.mem.eql(u8, other.name.text, name)) return @intCast(position);
        return null;
    }
};

/// Makes the entry of a struct or a trait, with the types of its fields. A field can bring a new array or a copy of generic code, for which the tables grow.
pub fn entry(checker: *Checker, id: declarations.Id) Error!void {
    const declaration = checker.declared.all[id];
    const made: Struct = switch (declaration.kind) {
        .structure => |structure| .{ .fields = try fields(checker, structure), .traits = declaration.traits },
        .trait => |trait| if (id == checker.declared.exception) return else try traits.entry(checker, trait),
        // Nobody knows what a `T` does at its end, so it counts as one that needs it.
        .parameter => .{ .needs_end = true, .traits = declaration.traits },
        else => return,
    };
    checker.structs[id] = made;
}

/// Adds the methods to the structs behind the first `known`, and finds out what has to happen at their end. It reports names that are there twice (E0206), a second
/// `init`, and a struct that contains itself (E0707). All fields are known by now, so nothing grows any more.
pub fn complete(checker: *Checker, known: usize, first_function: usize) Error!void {
    const structs = checker.structs;
    for (checker.declared.functions[first_function..], first_function..) |function, id| {
        const owner = function.owner orelse continue;
        // A copy of a method with type parameters of its own belongs to a struct that has it already.
        if (owner < known) continue;
        // The other owners are enums, which `enums.zig` looks after.
        const one = if (structs[owner]) |*one| one else continue;
        if (function.part != null) try traits.add(checker, one, function, @intCast(id)) else try addFunction(checker, one, function, @intCast(id));
    }
    const states = try checker.arena.alloc(State, structs.len);
    @memset(states, .new);
    @memset(states[0..known], .done);
    for (structs[known..], known..) |one, id| if (one != null and one.?.array == null) try follow(checker, structs, states, @intCast(id));
    // An array of arrays stands behind the array that it consists of.
    for (structs) |*one| if (one.* != null and one.*.?.array != null) arrays.settle(checker, &one.*.?);
}

fn fields(checker: *Checker, structure: *const tree.Struct) Error![]const Field {
    var all: std.ArrayList(Field) = .empty;
    for (structure.members) |member| {
        if (member.kind != .field) continue;
        const one = member.kind.field;
        for (all.items) |other| if (std.mem.eql(u8, other.name.text, one.name.text)) {
            try declaredTwice(checker, one.name, other.name);
            break;
        };
        try all.append(checker.arena, .{ .name = one.name, .type = try traits.withRoom(checker, one.type, try checker.valueType(one.type), "the type of a field"), .default = one.default, .is_read_only = one.is_read_only });
    }
    return all.items;
}

fn addFunction(checker: *Checker, one: *Struct, function: declarations.Function, id: declarations.FunctionId) Error!void {
    switch (function.kind) {
        .init => {
            if (one.init) |other| return declaredTwice(checker, function.name, checker.declared.functions[other].name);
            one.init = id;
        },
        .deinit => {
            if (one.deinit) |other| return declaredTwice(checker, function.name, checker.declared.functions[other].name);
            one.deinit = id;
        },
        .method => {
            if (one.field(function.name.text)) |position| return declaredTwice(checker, function.name, one.fields[position].name);
            const found = try one.methods.getOrPut(checker.arena, function.name.text);
            if (found.found_existing) return declaredTwice(checker, function.name, checker.declared.functions[found.value_ptr.*].name);
            found.value_ptr.* = id;
        },
        .free => unreachable,
    }
}

/// Reports a field that is assigned to, if only the functions of its struct can do that and this is none of them (S9). `target` has been checked, so its
/// field is known.
pub fn onlyRead(checker: *Checker, target: *const tree.Expression) Error!void {
    const position = checker.fields.get(target) orelse return;
    const id = checker.expressions.get(target.kind.member.of).?.withoutStar().declaration().?;
    const one = checker.structs[id].?.fields[position];
    if (!one.is_read_only) return;
    // For its own functions, `Box<int>` and `Box<string>` are the same struct.
    if (checker.owner) |own| if (own == id or (checker.declared.all[own].like orelse own) == (checker.declared.all[id].like orelse id)) return;
    const owner = checker.typeText(.declared(id));
    try checker.faults.add(.cannot_change, target.at, "only `{s}` changes `{s}`", .{ owner, one.name.text }, try checker.print("the field is `readonly`; call a method of `{s}` that does it", .{owner}));
}

pub fn declaredTwice(checker: *Checker, name: tree.Name, first: tree.Name) Error!void {
    const line = checker.source.place(first.at.start).line;
    try checker.faults.add(.declared_twice, name.at, "`{s}` is already declared in line {d}", .{ name.text, line }, "choose another name for one of them");
}

const State = enum { new, working, done };

/// Follows the fields into the structs that lie in this one. If that leads back, an object would have to be larger than itself (S8). On the
/// way back, it is known for every inner struct whether its objects need something at their end, and so also for this one.
fn follow(checker: *Checker, structs: []?Struct, states: []State, id: declarations.Id) Error!void {
    states[id] = .working;
    defer states[id] = .done;
    const own = &structs[id].?;
    if (own.deinit != null) own.needs_end = true;
    for (own.fields) |*field| {
        const lying = inside(structs, field.type);
        if (lying.hasStar()) continue;
        const inner = lying.bare().declaration() orelse continue;
        switch (states[inner]) {
            .new => try follow(checker, structs, states, inner),
            .done => {},
            .working => {
                // The struct that the program has written contains itself as well.
                if (checker.declared.all[inner].like != null and checker.declared.all[id].like != null and checker.faults.stops()) continue;
                const name = checker.declared.all[inner].name.text;
                const way = if (inner == id) "" else try checker.print(", by way of `{s}`", .{checker.declared.all[id].name.text});
                const help = if (lying == field.type) try checker.print("write `{s}: ?*{s}`, which holds only the address of another one", .{ field.name.text, name }) else try checker.print("write `(?*{s})[..]`, which holds only the addresses of others", .{name});
                try checker.faults.add(.contains_itself, field.name.at, "`{s}` contains itself{s}", .{ name, way }, help);
            },
        }
    }
    for (own.fields) |field| {
        const lying = inside(structs, field.type);
        if (lying.hasStar() or if (lying.bare().declaration()) |inner| structs[inner].?.needs_end else false) own.needs_end = true;
    }
}

/// What lies in a field: for an array, its elements, and those of the arrays in it.
pub fn inside(structs: []const ?Struct, kind: Type) Type {
    var found = kind;
    while (!found.hasStar()) found = (structs[found.bare().declaration() orelse break].?.array orelse break).element;
    return found;
}

/// Whether an object of this struct can be made without being told anything (S4): by an `init` that needs no arguments, or
/// because each field has a default.
pub fn startsAlone(types: *const checking.Types, id: declarations.Id) bool {
    const one = types.structs[id].?;
    if (one.array) |shape| return shape.length == 0 or elementStarts(types, shape.element);
    // Its `self` is a parameter too.
    if (one.init) |init| return types.signatures[init].needed == 1 and types.signatures[init].exception == null;
    for (one.fields) |field| if (field.default == null) return false;
    return true;
}

/// Whether an element has a value without being told anything, by the same table as a field.
fn elementStarts(types: *const checking.Types, kind: Type) bool {
    if (kind.hasQuestion()) return true;
    if (kind.hasStar() or kind.enumeration() != null or kind == .ptr) return false;
    return if (kind.declaration()) |id| startsAlone(types, id) else true;
}

/// Checks the defaults of the fields of a struct. This needs the signatures of the functions that they call.
pub fn defaults(checker: *Checker, id: declarations.Id) Error!void {
    const one = checker.structs[id] orelse return;
    for (one.fields) |field| {
        const default = field.default orelse continue;
        try expressions.expect(checker, default, field.type, "`{s}`", .{field.name.text});
        try responsible.alone(checker, default, field.type);
    }
}

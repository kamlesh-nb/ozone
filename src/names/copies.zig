//! Makes the copy of a struct, an enum, a trait or a function that belongs to one set of types: `Box<int>` of `struct Box<T>` (N4).
//!
//! The later stages keep what they find out about a piece of the program under its address in the tree. In `Box<int>` and in `Box<string>`, the same
//! `self.value` has two types, so each of them gets a tree of its own, with a declaration and functions of its own. They stand behind those that the program
//! has written, and from there on nothing tells them apart from a struct that somebody has written by hand. `types/generics.zig` decides which copies there
//! are, and `scopes.zig` reads their names with the given types in the place of the type parameters.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const copy = @import("../syntax/copy.zig");
const messages = @import("../source/messages.zig");
const declarations = @import("declarations.zig");
const traits = @import("traits.zig");
const Type = @import("../types/table.zig").Type;

const Error = error{OutOfMemory};
const Declarations = declarations.Declarations;

/// Adds the copy of a struct, an enum or a trait, and gives its number. `full` is its name with the types: `Box<int>`.
pub fn ofType(arena: std.mem.Allocator, declared: *Declarations, faults: *messages.List, from: declarations.Id, given: []const Type, full: []const u8) Error!declarations.Id {
    var collector = collectorFor(arena, declared, faults, declared.all[from].module);
    const id: declarations.Id = @intCast(declared.all.len);
    const first: declarations.FunctionId = @intCast(declared.functions.len);
    var one = declared.all[from];
    one.full = full;
    one.given = given;
    one.like = from;
    switch (declared.all[from].kind) {
        .structure => |structure| {
            const made = try arena.create(tree.Struct);
            made.* = try copy.deep(arena, structure.*);
            one.kind = .{ .structure = made };
            try collector.all.append(arena, one);
            try collector.members(made, id);
            try collector.traitsFor(id);
        },
        .enumeration => |enumeration| {
            const made = try arena.create(tree.Enum);
            made.* = try copy.deep(arena, enumeration.*);
            one.kind = .{ .enumeration = made };
            try collector.all.append(arena, one);
            try collector.cases(made, id);
        },
        .trait => |trait| {
            const made = try arena.create(tree.Trait);
            made.* = try copy.deep(arena, trait.*);
            one.kind = .{ .trait = made };
            try collector.all.append(arena, one);
            try traits.collect(arena, faults, made, id, one.module, &collector.functions);
        },
        else => unreachable,
    }
    // Both have been collected in the same order, so the functions belong together one by one.
    var next = first;
    for (declared.functions, 0..) |function, number| {
        // A method with type parameters of its own can have copies already.
        if (function.owner != from or function.like != null) continue;
        // The functions of a `Source<int>` come later, once the types of this copy are known.
        if (function.part) |part| if (part.trait != from and declared.all[part.trait].given.len > 0) continue;
        collector.functions.items[next].like = @intCast(number);
        // Its own type parameters stay the same. In `struct Box<T> { fn with<A>(self: Box<T>, o: Box<A>) }`, each copy would need one for another `A` otherwise.
        collector.functions.items[next].given = function.given;
        collector.functions.items[next].wants = function.wants;
        next += 1;
    }
    std.debug.assert(next == collector.functions.items.len);
    keepLists(declared, collector);
    return id;
}

/// The trait behind a name in `impl ..`, or null if it is none.
pub fn traitBehind(arena: std.mem.Allocator, declared: *Declarations, faults: *messages.List, module: @FieldType(declarations.Declaration, "module"), named: tree.NamedType) Error!?declarations.Id {
    const collector = collectorFor(arena, declared, faults, module);
    return traits.behind(&collector, module, named);
}

/// Gives a struct a trait such as `Source<int>`, with what it has to write for it and what it takes over.
pub fn giveTrait(arena: std.mem.Allocator, declared: *Declarations, faults: *messages.List, id: declarations.Id, trait: declarations.Id) Error!void {
    var collector = collectorFor(arena, declared, faults, declared.all[id].module);
    const own = &collector.all.items[id];
    const first = collector.functions.items.len;
    own.traits = try std.mem.concat(arena, declarations.Id, &.{ own.traits, &.{trait} });
    try traits.give(arena, own.kind.structure.members, id, declared.all[trait].kind.trait, trait, declared.all[trait].module, &collector.functions);
    for (first..collector.functions.items.len) |number| try traits.needWhatOthersNeed(&collector, number);
    keepLists(declared, collector);
}

/// Gives a type parameter the functions of such a trait, because a `where` says that it has it.
pub fn knowTrait(arena: std.mem.Allocator, declared: *Declarations, faults: *messages.List, parameter: Type, trait: declarations.Id) Error!void {
    var collector = collectorFor(arena, declared, faults, declared.all[trait].module);
    try traits.know(&collector, parameter, trait);
    keepLists(declared, collector);
}

fn keepLists(declared: *Declarations, collector: declarations.Collector) void {
    declared.all_list = collector.all;
    declared.function_list = collector.functions;
    declared.all = collector.all.items;
    declared.functions = collector.functions.items;
}

/// The same for a function: `first<string, int>`.
pub fn ofFunction(arena: std.mem.Allocator, declared: *Declarations, from: declarations.FunctionId, given: []const Type, name: []const u8) Error!declarations.FunctionId {
    var one = declared.functions[from];
    one.name.text = name;
    one.parameters = try copy.deep(arena, one.parameters);
    one.result = try copy.deep(arena, one.result);
    one.body = try copy.deep(arena, one.body);
    one.given = given;
    one.like = one.like orelse from;
    try declared.function_list.append(arena, one);
    declared.functions = declared.function_list.items;
    return @intCast(declared.functions.len - 1);
}

fn collectorFor(arena: std.mem.Allocator, declared: *const Declarations, faults: *messages.List, module: @FieldType(declarations.Declaration, "module")) declarations.Collector {
    return .{
        .arena = arena,
        .source = declared.modules.sources,
        .faults = faults,
        .modules = declared.modules,
        .all = declared.all_list,
        .functions = declared.function_list,
        .names = @constCast(declared.names),
        .offered = @constCast(declared.offered),
        .module = module,
    };
}

/// Adds an entry for a type that nobody has declared: an array.
pub fn withoutName(arena: std.mem.Allocator, declared: *Declarations) Error!void {
    try declared.all_list.append(arena, .{ .name = .{ .at = .{ .start = 0, .end = 0 }, .text = "" }, .kind = .other, .module = 0 });
    declared.all = declared.all_list.items;
}

//! What a trait consists of, and which functions a struct gets from it (9.1).
//!
//! `declarations.zig` comes here when it knows all names of all modules. A function of a trait is several things at once, and each of them becomes an
//! entry in the list of functions, so that the later stages need no other way to handle it:
//!
//! - what is called through a `Shape`, which has no body, because only the running program knows which type it is (`open`),
//! - its body, which is checked once with a `Shape` as `self` (`checked`),
//! - the same body for a struct that does not write the function itself (`brought`),
//! - what a struct has to write, with the struct in the place of `Self` (`wanted`),
//! - what a `T` can do of which a `where` says that it has the trait, with the `T` in the place of `Self` (`known`).
//!
//! `brought` and `wanted` are made for each struct that has the trait, from a copy of the tree. So the body is fast code for that struct, which calls the other
//! functions directly, and nobody has to put one type in the place of another later on.

const std = @import("std");
const tree = @import("../syntax/tree.zig");
const copy = @import("../syntax/copy.zig");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const declarations = @import("declarations.zig");
const modules = @import("modules.zig");
const Growing = @import("growing.zig").Growing;
const Type = @import("../types/table.zig").Type;

const Error = error{OutOfMemory};
const Function = declarations.Function;

/// Which of the five a function is, and to which function of which trait it belongs.
pub const Part = struct {
    trait: declarations.Id,
    /// The position among the functions of the trait, which is also that in the table of a type.
    position: u32,
    role: Role,
    /// The number of the one that is `checked`, if the trait has a body for it. What this body does with a `T` counts for all of them (N4a).
    checked: ?declarations.FunctionId = null,

    /// For one that is `known`, the type parameter as a type.
    self: ?Type = null,

    pub const Role = enum { open, checked, brought, wanted, known };
};

/// One trait that a `where` asks of one type parameter. It names the parameter by its position, so that a copy for `int` can have the same.
pub const Want = struct {
    /// Where the trait is written.
    at: files.Range,
    /// Whether the parameter belongs to the declaration itself, or to the struct or enum around the function.
    of: enum { own, outer },
    position: u32,
    trait: declarations.Id,
    /// What stands in the `<..>` behind the trait, until `types/trait_types.zig` has read it. Then `trait` is the one for these types.
    arguments: []const *tree.Type = &.{},
};

/// Adds the functions of a trait: one to call for each, and one to check for each body. `add` puts a function on the list.
pub fn collect(arena: std.mem.Allocator, faults: *messages.List, trait: *const tree.Trait, id: declarations.Id, module: modules.Id, functions: *Growing(Function)) Error!void {
    for (trait.functions, 0..) |one, position| {
        const signature = one.signature;
        for (trait.functions[0..position]) |other| if (std.mem.eql(u8, other.signature.name.text, signature.name.text)) {
            try faults.add(.declared_twice, signature.name.at, "`{s}` is already declared in this trait", .{signature.name.text}, "choose another name for one of them");
            break;
        };
        if (selfIn(signature)) |self| if (!isSelf(self.type)) {
            try faults.add(.other_type, self.type.at, "in a trait, `self` can be of any type that has it", .{}, "write `self: Self`");
        };
        const checked: ?declarations.FunctionId = if (one.body == null) null else @intCast(functions.items.len + 1);
        const part: Part = .{ .trait = id, .position = @intCast(position), .role = .open, .checked = checked };
        try functions.append(arena, try function(arena, signature, null, id, module, part));
        if (one.body) |body| try functions.append(arena, try function(arena, signature, body, id, module, .{ .trait = id, .position = @intCast(position), .role = .checked, .checked = checked }));
    }
}

/// Adds what a struct or an exception gets from one of its traits, and what it has to write itself. `members` is what stands in it.
pub fn give(arena: std.mem.Allocator, members: []const tree.Member, owner: declarations.Id, trait: *const tree.Trait, id: declarations.Id, module: modules.Id, functions: *Growing(Function)) Error!void {
    for (trait.functions, 0..) |one, position| {
        const is_written = writes(members, one.signature.name.text);
        var part: Part = .{ .trait = id, .position = @intCast(position), .role = if (is_written or one.body == null) .wanted else .brought };
        part.checked = checkedFor(functions.items, id, position);
        var signature = try copy.deep(arena, one.signature);
        if (part.role == .wanted) {
            // The defaults have been checked with the trait, and only the types count here.
            const parameters = try arena.dupe(tree.Parameter, signature.parameters);
            for (parameters) |*parameter| parameter.default = null;
            signature.parameters = parameters;
        }
        const body = if (part.role == .brought) try copy.deep(arena, one.body.?) else null;
        try functions.append(arena, try function(arena, signature, body, owner, module, part));
    }
}

fn checkedFor(functions: []const Function, trait: declarations.Id, position: usize) ?declarations.FunctionId {
    for (functions) |one| if (one.part) |part| {
        if (part.trait == trait and part.position == position and part.role == .open) return part.checked;
    };
    return null;
}

/// Finds out what each `where` of the program asks, and gives each type parameter the functions that it has because of that. What is wrong with the names in a
/// `where` is a matter for `scopes.zig`.
pub fn collectWants(collector: *declarations.Collector, exception: declarations.Id) Error!void {
    for (collector.all.items, 0..) |one, id| if (one.kind == .structure) {
        const structure = one.kind.structure;
        const made = try wants(collector, exception, one.module, structure.bounds, .{ .names = structure.type_parameters, .given = one.given }, .{});
        collector.all.items[id].wants = made;
    };
    // The functions of the type parameters join the list on the way.
    for (collector.functions.items, 0..) |one, id| {
        if (one.bounds.len == 0) continue;
        const outer: Parameters = if (one.owner) |owner| switch (collector.all.items[owner].kind) {
            .structure => |structure| .{ .names = structure.type_parameters, .given = collector.all.items[owner].given },
            .enumeration => |enumeration| .{ .names = enumeration.type_parameters, .given = collector.all.items[owner].given },
            else => .{},
        } else .{};
        const made = try wants(collector, exception, one.module, one.bounds, .{ .names = one.type_parameters, .given = one.given }, outer);
        collector.functions.items[id].wants = made;
    }
    // What a trait brings along calls the functions that the struct has written for it, so it needs whatever these need.
    for (0..collector.functions.items.len) |id| try needWhatOthersNeed(collector, id);
}

/// Gives a function that is `brought` the `where` of those that the struct has written for the same trait.
pub fn needWhatOthersNeed(collector: *declarations.Collector, id: usize) Error!void {
    const one = collector.functions.items[id];
    const part = one.part orelse return;
    if (part.role != .brought) return;
    var all: std.ArrayList(Want) = .empty;
    for (collector.functions.items) |own| {
        if (own.owner != one.owner or own.part != null or own.kind != .method) continue;
        for (collector.all.items[part.trait].kind.trait.functions) |open| {
            if (std.mem.eql(u8, open.signature.name.text, own.name.text)) try all.appendSlice(collector.arena, own.wants);
        }
    }
    collector.functions.items[id].wants = all.items;
}

const Parameters = struct {
    names: []const tree.Name = &.{},
    given: []const Type = &.{},

    fn position(parameters: Parameters, name: []const u8) ?usize {
        for (parameters.names, 0..) |one, i| if (std.mem.eql(u8, one.text, name)) return i;
        return null;
    }
};

fn wants(collector: *declarations.Collector, exception: declarations.Id, module: modules.Id, bounds: []const tree.Bound, own: Parameters, outer: Parameters) Error![]const Want {
    var all: std.ArrayList(Want) = .empty;
    for (bounds) |bound| {
        const inside = own.position(bound.name.text);
        const position = inside orelse outer.position(bound.name.text) orelse continue;
        const parameter = if (inside != null) own.given[position] else outer.given[position];
        for (bound.traits) |named| {
            const is_exception = named.path.len == 1 and std.mem.eql(u8, named.path[0].text, "Exception");
            const trait = if (is_exception) exception else behind(collector, module, named) orelse continue;
            // `scopes.zig` has the message.
            if (named.arguments.len != collector.all.items[trait].kind.trait.type_parameters.len) continue;
            try all.append(collector.arena, .{ .at = named.at, .of = if (inside != null) .own else .outer, .position = @intCast(position), .trait = trait, .arguments = named.arguments });
            // One with type parameters has to wait until somebody knows what stands in the `<..>`.
            if (collector.all.items[trait].kind.trait.type_parameters.len == 0) try know(collector, parameter, trait);
        }
    }
    return all.items;
}

/// Gives a type parameter the functions of a trait, unless another `where` has done so already.
pub fn know(collector: *declarations.Collector, parameter: Type, trait: declarations.Id) Error!void {
    const id = parameter.bare().declaration() orelse parameter.bare().enumeration().?;
    const before = collector.all.items[id].traits;
    if (std.mem.indexOfScalar(declarations.Id, before, trait) != null) return;
    collector.all.items[id].traits = try std.mem.concat(collector.arena, declarations.Id, &.{ before, &.{trait} });
    const declaration = collector.all.items[trait];
    for (declaration.kind.trait.functions, 0..) |one, position| {
        var signature = try copy.deep(collector.arena, one.signature);
        // The defaults belong to the trait, and have been checked there.
        signature.bounds = &.{};
        const part: Part = .{ .trait = trait, .position = @intCast(position), .role = .known, .self = parameter.bare(), .checked = checkedFor(collector.functions.items, trait, position) };
        try collector.functions.append(collector.arena, try function(collector.arena, signature, null, id, declaration.module, part));
    }
}

/// `module` is that of the trait, whose names its functions use.
fn function(arena: std.mem.Allocator, signature: tree.Signature, body: ?tree.Block, owner: declarations.Id, module: modules.Id, part: Part) Error!Function {
    const nothing: tree.Block = .{ .at = signature.name.at, .statements = &.{} };
    // Type parameters of its own are not built yet, which has a message, so that nothing else has to be said about them.
    const given = try arena.alloc(Type, signature.type_parameters.len);
    @memset(given, .broken);
    return .{ .name = signature.name, .kind = .method, .owner = owner, .type_parameters = signature.type_parameters, .given = given, .parameters = signature.parameters, .result = signature.result, .body = body orelse nothing, .module = module, .is_public = true, .part = part };
}

fn writes(members: []const tree.Member, name: []const u8) bool {
    for (members) |member| {
        if (member.kind == .method and std.mem.eql(u8, member.kind.method.function.signature.name.text, name)) return true;
    }
    return false;
}

fn selfIn(signature: tree.Signature) ?tree.Parameter {
    if (signature.parameters.len == 0) return null;
    const first = signature.parameters[0];
    return if (std.mem.eql(u8, first.name.text, "self")) first else null;
}

/// Whether a type is `Self` or `*Self`.
fn isSelf(written: *const tree.Type) bool {
    return switch (written.kind) {
        .group => |inner| isSelf(inner),
        .named, .pointer => |named| named.path.len == 1 and named.arguments.len == 0 and std.mem.eql(u8, named.path[0].text, "Self"),
        else => false,
    };
}

/// Why a trait can only stand behind `where`, or null if it can be the type of a value (T7).
pub const Reason = struct {
    function: []const u8,
    what: enum { without_self, other_self },
};

pub fn onlyBehindWhere(trait: *const tree.Trait) ?Reason {
    for (trait.functions) |one| {
        const signature = one.signature;
        const name = signature.name.text;
        const rest = if (selfIn(signature) != null) signature.parameters[1..] else return .{ .function = name, .what = .without_self };
        for (rest) |parameter| if (mentionsSelf(parameter.type)) return .{ .function = name, .what = .other_self };
        if (signature.result) |result| if (mentionsSelf(result)) return .{ .function = name, .what = .other_self };
    }
    return null;
}

/// Whether a type is `Self` or has it in it.
pub fn mentionsSelf(written: *const tree.Type) bool {
    return switch (written.kind) {
        .named, .pointer => |named| isSelf(written) or for (named.arguments) |inner| {
            if (mentionsSelf(inner)) break true;
        } else false,
        .group, .optional => |inner| mentionsSelf(inner),
        .failing => |failing| mentionsSelf(failing.value),
        .array => |array| mentionsSelf(array.element),
        .function => |closure| mentionsSelf(closure.result) or for (closure.parameters) |inner| {
            if (mentionsSelf(inner)) break true;
        } else false,
    };
}

/// The trait behind a name in `impl ..`, as the module knows it. Null if it is none: `scopes.zig` has the message then.
pub fn behind(collector: *const declarations.Collector, module: modules.Id, named: tree.NamedType) ?declarations.Id {
    const names = collector.names;
    const offered = collector.offered;
    const all = collector.all.items;
    const last = named.path[named.path.len - 1].text;
    const known = switch (named.path.len) {
        // A program can have something of its own with the name `Order`.
        1 => names[module].get(last) orelse offered[collector.modules.traits.?].get(last) orelse return null,
        2 => known: {
            const outer = names[module].get(named.path[0].text) orelse return null;
            if (outer.means != .module) return null;
            break :known offered[outer.means.module].get(last) orelse return null;
        },
        else => return null,
    };
    if (known.means != .declaration) return null;
    return if (all[known.means.declaration].kind == .trait) known.means.declaration else null;
}

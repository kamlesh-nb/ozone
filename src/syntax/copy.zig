//! Copies a part of the tree, for a piece of the program that is read more than once with different types.
//!
//! The later stages write down what they find out about an expression, a type or a statement under its address in the tree. The function `describe` of a
//! trait means something else for each struct that takes it over, because its `self` has another type there. So each of them gets a copy with addresses
//! of its own, before anybody has looked at the names. The names and the ranges stay the same, and a message still points to the line in the trait.
//!
//! The tree has about thirty kinds of nodes, and a function for each of them would have to be changed whenever one gets a new field. Instead, the
//! compiler of Zig goes through the fields of each type by itself.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("tree.zig");

const Error = error{OutOfMemory};

/// A copy of a node with everything below it. Texts are not copied, as they lie in the source.
pub fn deep(arena: std.mem.Allocator, value: anytype) Error!@TypeOf(value) {
    return node(@TypeOf(value), arena, value);
}

fn node(comptime Node: type, arena: std.mem.Allocator, value: Node) Error!Node {
    switch (@typeInfo(Node)) {
        .pointer => |pointer| {
            if (pointer.size == .one) {
                const made = try arena.create(pointer.child);
                made.* = try node(pointer.child, arena, value.*);
                return made;
            }
            if (pointer.child == u8) return value;
            const made = try arena.alloc(pointer.child, value.len);
            for (value, made) |inner, *to| to.* = try node(pointer.child, arena, inner);
            return made;
        },
        .optional => |optional| return if (value) |inner| try node(optional.child, arena, inner) else null,
        .@"struct" => |structure| {
            var made: Node = undefined;
            inline for (structure.fields) |field| @field(made, field.name) = try node(field.type, arena, @field(value, field.name));
            return made;
        },
        .@"union" => switch (value) {
            inline else => |inner, tag| return @unionInit(Node, @tagName(tag), try node(@TypeOf(inner), arena, inner)),
        },
        // Numbers, `bool` and the plain enums.
        else => return value,
    }
}

test "a copy looks the same and has its own addresses" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const at: files.Range = .{ .start = 3, .end = 4 };
    var name: tree.Expression = .{ .at = at, .kind = .{ .name = "a" } };
    var whole: tree.Expression = .{ .at = at, .kind = .{ .between = .{ .sign = .@"+", .left = &name, .right = &name } } };
    const made = try deep(arena, @as(*tree.Expression, &whole));
    try std.testing.expect(made != &whole and made.kind.between.left != &name and made.kind.between.left != made.kind.between.right);
    try std.testing.expectEqualStrings("a", made.kind.between.right.kind.name);
    try std.testing.expectEqual(3, made.at.start);
}

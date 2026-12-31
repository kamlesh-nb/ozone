//! A list that can grow while somebody goes through it.
//!
//! The compiler finds out only while it checks a function that somebody needs a `Box<int>`, and then the tables of declarations, functions and structs get
//! new entries. A list of the library of Zig gives its old memory back when it moves to a larger one, so that whoever is just going through it would read
//! rubbish. This one leaves the old memory alone. It belongs to the arena anyway, and all the memory that is left behind is together no larger than the list.

const std = @import("std");

pub fn Growing(comptime Item: type) type {
    return struct {
        const Self = @This();

        items: []Item = &.{},
        room: usize = 0,

        pub fn append(list: *Self, arena: std.mem.Allocator, item: Item) error{OutOfMemory}!void {
            const count = list.items.len;
            if (count == list.room) {
                const room = @max(16, 2 * list.room);
                const all = try arena.alloc(Item, room);
                @memcpy(all[0..count], list.items);
                list.items = all[0..count];
                list.room = room;
            }
            list.items = list.items.ptr[0 .. count + 1];
            list.items[count] = item;
        }

        /// Adds entries until there are `count` of them.
        pub fn fill(list: *Self, arena: std.mem.Allocator, count: usize, item: Item) error{OutOfMemory}!void {
            while (list.items.len < count) try list.append(arena, item);
        }
    };
}

test "what somebody has in hand stays as it is" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var list: Growing(u32) = .{};
    try list.append(memory.allocator(), 7);
    const old = list.items;
    try list.fill(memory.allocator(), 100, 1);
    try std.testing.expect(old.len == 1 and old[0] == 7 and list.items.len == 100 and list.items[0] == 7 and list.items[99] == 1);
}

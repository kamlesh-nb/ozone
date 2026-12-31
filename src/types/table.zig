//! The types of a program. Each has a number, and all later stages compare only these numbers and never a name.
//!
//! The first numbers belong to the types that are there without a declaration. Behind them, each declaration of the file has one, so
//! that the number of a struct follows from its declaration and nobody has to look it up. The arrays of the program come last, as `arrays.zig` finds
//! them only while the program is checked. `names/scopes.zig` asks here whether a word is a type, and `checker.zig` gives every expression one.

const std = @import("std");

pub const Type = enum(u32) {
    /// The type of something about which a message has been made. It fits everywhere, so that one fault gives one message.
    broken,
    /// The result of a function that gives nothing.
    void,
    bool,
    // The whole numbers with 8, 16, 32 and 64 bits, first those with a sign.
    sbyte,
    short,
    int,
    long,
    byte,
    ushort,
    uint,
    ulong,
    float,
    double,
    /// An exact number for money, with up to 36 digits (V5a).
    decimal,
    /// A text. It is a value like a number, although its bytes lie somewhere else (M7).
    string,
    /// A text that is written in the program, so that it is always there.
    str,
    /// An address, for C and the system. Nobody knows what lies there. As a `?ptr`, it has the same size, and the address 0 means `undefined` (FF4).
    ptr,
    /// The types that the program declares, and its arrays.
    _,

    const first_declared = 100;
    /// The bit that says that a type has a `*`.
    const star = 0x8000_0000;
    /// The bit that says that a type has a `?`.
    const question = 0x4000_0000;
    /// The bit that says that the declaration is an enum or an exception. Its values are no objects.
    const cases = 0x2000_0000;

    /// The type that is declared as the declaration with this number. The numbers behind the last declaration belong to arrays.
    pub fn declared(number: u32) Type {
        return @enumFromInt(first_declared + number);
    }

    /// The type of an enum or an exception that is the declaration with this number.
    pub fn enumerated(number: u32) Type {
        return @enumFromInt((first_declared + number) | cases);
    }

    /// The number of the declaration of a struct, or the number behind all declarations that an array has. Null for every other type.
    pub fn declaration(id: Type) ?u32 {
        const number = @intFromEnum(id);
        return if (number >= first_declared and number < cases) number - first_declared else null;
    }

    /// The number of the declaration of an enum or an exception, or null for every other type.
    pub fn enumeration(id: Type) ?u32 {
        const number = @intFromEnum(id);
        return if (number >= cases and number < question) (number & ~@as(u32, cases)) - first_declared else null;
    }

    /// `?int` for `int`: a value that can be missing (O1). There is no `??int` (O6).
    pub fn withQuestion(id: Type) Type {
        return @enumFromInt(@intFromEnum(id) | question);
    }

    pub fn hasQuestion(id: Type) bool {
        return @intFromEnum(id) & question != 0;
    }

    /// `int` for `?int`, and every other type as it is.
    pub fn withoutQuestion(id: Type) Type {
        return @enumFromInt(@intFromEnum(id) & ~@as(u32, question));
    }

    /// Whether its values are objects: a variable can be another name for one, and only `copy()` copies it (4.2). This is so for
    /// structs and arrays. An enum never changes (G5), so nobody can tell one from its copy, and it is handled like a number.
    pub fn isObject(id: Type) bool {
        return id.declaration() != null;
    }

    /// `*User` for `User`: an object from `new`, for which whoever has the value is responsible (4.3).
    pub fn withStar(id: Type) Type {
        return @enumFromInt(@intFromEnum(id) | star);
    }

    /// Whether it is a `ptr` or a `?ptr`: both are only an address in memory.
    pub fn isAddress(id: Type) bool {
        return id.withoutQuestion() == .ptr;
    }

    /// Whether it is a `string` or a `str`, also with a `?`.
    pub fn isText(id: Type) bool {
        return id.withoutQuestion() == .string or id.withoutQuestion() == .str;
    }

    pub fn hasStar(id: Type) bool {
        return @intFromEnum(id) & star != 0;
    }

    /// `User` for `*User`, and every other type as it is. Whoever only uses an object does not need to know how it was made.
    pub fn withoutStar(id: Type) Type {
        return @enumFromInt(@intFromEnum(id) & ~@as(u32, star));
    }

    /// `User` for `*User`, `?User` and `?*User`: the type of the object itself, for whoever wants to know its fields.
    pub fn bare(id: Type) Type {
        return id.withoutStar().withoutQuestion();
    }

    /// Whether it is a `User` or a `?User`. A variable of such a type has an object of its own or is a name for one, and nobody has to delete it.
    pub fn isObjectOrMissing(id: Type) bool {
        return !id.hasStar() and id.bare().isObject();
    }

    /// The type as it is written in a program. `names` has four names for each declaration and each array: as it is, with a `*`, with a `?`, and with `?*`.
    pub fn text(id: Type, names: []const []const u8) []const u8 {
        if (id.bare().declaration() orelse id.bare().enumeration()) |number| {
            return names[4 * @as(usize, number) + @intFromBool(id.hasStar()) + 2 * @as(usize, @intFromBool(id.hasQuestion()))];
        }
        // There are only a few types of the language, so every such text is known in advance.
        if (id.hasQuestion()) inline for (std.meta.fields(Type)) |one| {
            if (@intFromEnum(id.withoutQuestion()) == one.value) return "?" ++ one.name;
        };
        return if (id == .broken) "?" else @tagName(id);
    }

    /// The type in a sentence.
    pub fn described(id: Type, arena: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
        switch (id) {
            .broken => return "something unknown",
            .void => return "nothing",
            else => {},
        }
        const word = id.text(names);
        const article = if (std.mem.indexOfScalar(u8, "aeioAEIO", word[0]) != null) "an" else "a";
        return std.fmt.allocPrint(arena, "{s} `{s}`", .{ article, word });
    }
};

/// What a word means as a type, if it belongs to the language.
pub fn builtIn(word: []const u8) ?Type {
    const id = std.meta.stringToEnum(Type, word) orelse return null;
    return if (id == .broken) null else id;
}

/// All words that are types of the language, for finding a similar one.
pub const words = std.meta.fieldNames(Type)[1..].*;

test "every word of the language that is a type is known" {
    for (words) |word| try std.testing.expect(builtIn(word) != null);
    try std.testing.expectEqual(Type.int, builtIn("int").?);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a `long`", try Type.long.described(arena.allocator(), &.{}));
    try std.testing.expectEqualStrings("an `Address`", try Type.declared(1).described(arena.allocator(), &.{ "User", "", "", "", "Address", "", "", "" }));
    const user: Type = .declared(0);
    try std.testing.expect(user.withStar().hasStar() and !user.hasStar() and !user.withStar().isObject());
    try std.testing.expectEqual(user, user.withStar().withoutStar());
    try std.testing.expectEqualStrings("a `*User`", try user.withStar().described(arena.allocator(), &.{ "User", "*User", "?User", "?*User" }));
    const missing = user.withStar().withQuestion();
    try std.testing.expectEqualStrings("a `?*User`", try missing.described(arena.allocator(), &.{ "User", "*User", "?User", "?*User" }));
    try std.testing.expect(missing.hasStar() and missing.bare() == user and !missing.isObjectOrMissing() and missing.withoutStar().isObjectOrMissing() and !missing.withoutStar().isObject());
    const maybe = Type.int.withQuestion();
    try std.testing.expect(maybe.hasQuestion() and maybe != .int and maybe.withoutQuestion() == .int and !maybe.isObject() and !maybe.hasStar());
    try std.testing.expectEqualStrings("a `?int`", try maybe.described(arena.allocator(), &.{}));
    const light: Type = .enumerated(1);
    try std.testing.expect(light.enumeration() == 1 and light.declaration() == null and !light.isObject() and light.withQuestion().bare() == light);
    try std.testing.expect(user.enumeration() == null and Type.int.enumeration() == null and light.withQuestion().enumeration() == null);
    try std.testing.expectEqualStrings("a `?Light`", try light.withQuestion().described(arena.allocator(), &.{ "User", "*User", "?User", "?*User", "Light", "*Light", "?Light", "?*Light" }));
    // V0: there is no second name for a type.
    try std.testing.expectEqual(null, builtIn("i32"));
    try std.testing.expectEqual(null, builtIn("broken"));
}

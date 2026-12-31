//! The source files in memory, and the way from a position in them to the file, line and column that a person can look up.
//!
//! This is the very beginning of the compiler: all later stages say where something stands by a `Range`, which is a pair of
//! offsets into the text of a `Source`. Lines and columns are worked out only when a message is printed, because a program
//! without faults never needs them.

const std = @import("std");

/// All files of a program together have fewer bytes than this, as offsets have 32 bits.
pub const most_bytes = std.math.maxInt(u32);

/// A piece of a source: from the byte `start` up to, but not including, the byte `end`.
pub const Range = struct {
    start: u32,
    end: u32,
};

/// A line and a column as an editor shows them, both counted from 1.
pub const Place = struct { line: u32, column: u32 };

/// One file of a program. The text has to stay in memory for as long as anything that was made from it is used, because
/// tokens and tree point into it instead of copying it.
pub const Source = struct {
    /// The name as it appears in messages, usually the path that was given to the compiler.
    name: []const u8,
    /// The whole content of the file, in UTF-8.
    text: []const u8,
    /// The offset of its first byte. The files of a program are counted through as if they were one long text, so that an offset alone says in which file
    /// it lies, and no stage has to carry the file along.
    start: u32 = 0,
    /// The folder in which it lies. It is not always a part of the name: that of a library file is short.
    folder: []const u8 = ".",

    /// The offset behind its last byte.
    pub fn end(source: Source) u32 {
        return source.start + @as(u32, @intCast(source.text.len));
    }

    /// The characters that belong to `range`.
    pub fn slice(source: Source, range: Range) []const u8 {
        return source.text[range.start - source.start .. range.end - source.start];
    }

    /// The text for the parser, in which the first byte of the file stands at `start`. The bytes in front of that do not exist, and nobody may read
    /// them. The parser never looks at what is in front of the place where it begins.
    pub fn counted(source: Source) []const u8 {
        const nothing: [*]const u8 = @ptrFromInt(@intFromPtr(source.text.ptr) -% source.start);
        return nothing[0..source.end()];
    }

    /// Finds the line and column of an offset by reading the text from its beginning. That is slow for a large file, but it
    /// happens once for each message and not once for each token.
    pub fn place(source: Source, offset: u32) Place {
        var result: Place = .{ .line = 1, .column = 1 };
        for (source.text[0..@min(offset - source.start, source.text.len)]) |byte| {
            if (byte == '\n') {
                result.line += 1;
                result.column = 1;
            } else if (!continuesCharacter(byte)) {
                result.column += 1;
            }
        }
        return result;
    }
};

/// All files of a program, in the order of their offsets.
pub const Sources = struct {
    all: []const Source,

    /// The file in which an offset lies.
    pub fn at(sources: Sources, offset: u32) Source {
        return sources.all[sources.index(offset)];
    }

    /// The number of the file in which an offset lies. It is also the number of the module.
    pub fn index(sources: Sources, offset: u32) u32 {
        return @intCast(std.sort.upperBound(Source, sources.all, offset, beginsBehind) - 1);
    }

    pub fn slice(sources: Sources, range: Range) []const u8 {
        return sources.at(range.start).slice(range);
    }

    pub fn place(sources: Sources, offset: u32) Place {
        return sources.at(offset).place(offset);
    }

    fn beginsBehind(offset: u32, source: Source) std.math.Order {
        return std.math.order(offset, source.start);
    }
};

/// Whether this byte is the second, third or fourth one of a character. Such a byte takes no column of its own, as an editor
/// counts characters and not bytes.
fn continuesCharacter(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

test "lines and columns count characters, not bytes" {
    const source: Source = .{ .name = "a.oz", .text = "ab\n\"é\" b\n" };
    try std.testing.expectEqual(Place{ .line = 1, .column = 1 }, source.place(0));
    try std.testing.expectEqual(Place{ .line = 2, .column = 1 }, source.place(3));
    // The `b` is the ninth byte, but the fifth character of its line.
    try std.testing.expectEqual(Place{ .line = 2, .column = 5 }, source.place(8));
    try std.testing.expectEqual(Place{ .line = 3, .column = 1 }, source.place(10));
    // A position behind the end is that of the end, so a message about a missing sign can always be printed.
    try std.testing.expectEqual(Place{ .line = 3, .column = 1 }, source.place(99));
}

test "an offset leads to its file" {
    const sources: Sources = .{ .all = &.{ .{ .name = "a.oz", .text = "ab" }, .{ .name = "b.oz", .text = "", .start = 3 }, .{ .name = "c.oz", .text = "x\nyz", .start = 4 } } };
    try std.testing.expectEqualStrings("a.oz", sources.at(0).name);
    // The end of a file still belongs to it.
    try std.testing.expectEqualStrings("a.oz", sources.at(2).name);
    try std.testing.expectEqualStrings("b.oz", sources.at(3).name);
    try std.testing.expectEqual(Place{ .line = 2, .column = 2 }, sources.place(7));
    try std.testing.expectEqualStrings("yz", sources.slice(.{ .start = 6, .end = 8 }));
    try std.testing.expectEqualStrings("yz", sources.all[2].counted()[6..8]);
}

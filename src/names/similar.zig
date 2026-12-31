//! Finds the name that somebody probably meant, for the messages about unknown names and types.
//!
//! It is used by `scopes.zig` only after a name has not been found, and knows nothing about programs: words come in, and one of
//! them goes out, or null.

const std = @import("std");

/// Longer names are not compared, so that the row of numbers below has a fixed size.
const longest = 64;

/// Keeps the best of all words that it is shown, so that the caller can go through several lists.
pub const Search = struct {
    wanted: []const u8,
    best: ?[]const u8 = null,
    /// How many changes the best word needs. At the beginning, it is one more than what still counts as similar: one change for
    /// a name of up to five letters, and one more for each further three.
    changes: usize,

    pub fn start(wanted: []const u8) Search {
        return .{ .wanted = wanted, .changes = @max(1, wanted.len / 3) + 1 };
    }

    /// Looks at one word. Of two that are equally close, the first one stays.
    pub fn look(search: *Search, word: []const u8) void {
        // In a name of one letter, one change makes any other one, which would be a guess and no help.
        if (search.wanted.len < 2 or word.len < 2) return;
        const needed = distance(search.wanted, word) orelse return;
        if (needed >= search.changes) return;
        search.changes = needed;
        search.best = word;
    }
};

/// How many changes make `b` of `a`: a letter that is added, left out or replaced, or two neighbours that change places. Large and
/// small letters count as the same. Null if one of the words is too long.
fn distance(a: []const u8, b: []const u8) ?usize {
    if (a.len > longest or b.len > longest) return null;
    // `now[j]` is the answer for the letters of `a` that were read so far and the first `j` letters of `b`. The other two rows are
    // those for one and for two letters less of `a`.
    var before: [longest + 1]usize = undefined;
    var last: [longest + 1]usize = undefined;
    var now: [longest + 1]usize = undefined;
    for (0..b.len + 1) |j| now[j] = j;
    for (1..a.len + 1) |i| {
        before = last;
        last = now;
        now[0] = i;
        for (1..b.len + 1) |j| {
            const replaced = last[j - 1] + @intFromBool(!same(a[i - 1], b[j - 1]));
            now[j] = @min(replaced, @min(last[j], now[j - 1]) + 1);
            if (i > 1 and j > 1 and same(a[i - 1], b[j - 2]) and same(a[i - 2], b[j - 1])) now[j] = @min(now[j], before[j - 2] + 1);
        }
    }
    return now[b.len];
}

fn same(a: u8, b: u8) bool {
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

test "a similar name is found, and a very different one is not" {
    var search: Search = .start("lenght");
    for ([_][]const u8{ "limit", "length", "last" }) |word| search.look(word);
    try std.testing.expectEqualStrings("length", search.best.?);

    search = .start("Total");
    search.look("total");
    try std.testing.expectEqualStrings("total", search.best.?);

    search = .start("shwo");
    search.look("show");
    try std.testing.expectEqualStrings("show", search.best.?);

    search = .start("price");
    search.look("order");
    try std.testing.expectEqual(null, search.best);

    search = .start("a");
    search.look("b");
    try std.testing.expectEqual(null, search.best);
}

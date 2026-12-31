//! The errors of the compiler: their numbers, and the form in which they are printed.
//!
//! ```text
//! main.oz:10:5: error E0318: 'price' is a constant
//!     use `let` for a variable that changes
//! ```
//!
//! The first line says where and what, the second why or what to do. A stage only makes a `Message` and never prints one, so
//! that a test or the language server can use the same stage and look at the result.

const std = @import("std");
const files = @import("files.zig");

/// What is added to the number of a warning, to tell W0301 from E0301.
const warnings = 10_000;

/// The numbers of chapter 17 of the specification that some stage can report by now. The name says what is wrong, and the
/// value is what stands behind the `E`. A number never changes its meaning, so none is ever used again for something else.
pub const Number = enum(u16) {
    /// No error of the language: the program is right as far as we know, but uses a part of Ozone that this compiler cannot
    /// translate yet. It has no number of its own when it is printed, and disappears together with the last step of the plan.
    not_built = 0,
    expected_other = 101,
    missing_semicolon = 102,
    reserved_word = 103,
    too_deep = 105,
    misused_attribute = 108,
    unknown_target = 109,
    misplaced_leave = 114,
    markup_not_closed = 111,
    text_not_closed = 116,
    several_characters = 117,
    unknown_name = 201,
    not_imported = 202,
    no_module = 203,
    not_in_module = 204,
    not_public = 205,
    declared_twice = 206,
    unknown_type = 208,
    no_such_member = 209,
    no_such_case = 210,
    no_main = 212,
    module_circle = 213,
    values_differ = 214,
    object_in_case = 215,
    number_too_large = 301,
    could_lose = 302,
    cannot_convert = 303,
    other_type = 304,
    wrong_number_of_arguments = 305,
    wrong_number_of_types = 306,
    types_not_known = 307,
    not_implemented = 308,
    wrong_operator = 309,
    always_the_same = 310,
    no_equal = 311,
    not_a_condition = 312,
    different_branches = 313,
    other_array = 314,
    empty_array = 315,
    not_a_function = 317,
    cannot_change = 318,
    no_text = 316,
    not_written = 319,
    path_without_value = 320,
    case_missing = 321,
    same_case = 322,
    unknown_case = 323,
    type_not_known = 324,
    missing_default = 325,
    position_outside = 326,
    not_for_parameter = 327,
    endless_types = 328,
    can_be_missing = 401,
    can_fail = 402,
    exception_lost = 403,
    other_exception = 404,
    other_fallback = 405,
    cannot_fail = 406,
    variable_without_value = 407,
    exception_without_trait = 408,
    never_deleted = 501,
    nobody_has_it = 502,
    deleted_twice = 503,
    no_longer_exists = 504,
    not_yours = 506,
    still_in_use = 507,
    not_kept = 508,
    ended_on_one_path = 510,
    would_get_lost = 511,
    ends_too_early = 513,
    new_and_old = 515,
    no_copy = 523,
    kept_on_one_path = 524,
    wrong_init = 701,
    init_called = 702,
    field_not_set = 703,
    field_too_early = 704,
    init_can_fail = 705,
    field_missing = 706,
    contains_itself = 707,
    other_form = 708,
    not_as_in_trait = 709,
    no_traits = 715,
    only_behind_where = 716,
    not_for_c = 902,
    wrong_link_line = 904,
    no_library = 905,
    /// W0202 and W0301. An error can have the same number as a warning, so those of the warnings begin behind all errors.
    exception_name = warnings + 202,
    never_runs = warnings + 301,
};

/// One thing that is wrong with a program.
pub const Message = struct {
    number: Number,
    /// The piece of the source that is meant. Its beginning is the place that is printed.
    at: files.Range,
    /// The end of the first line: what is wrong, in the names of the program.
    what: []const u8,
    /// The second line: why, or what to do. Empty if the first line already says everything.
    help: []const u8 = "",
    /// Whether it is about a copy of generic code, which nobody has written in this form.
    in_copy: bool = false,

    /// A warning does not stop the build.
    pub fn isWarning(message: Message) bool {
        return @intFromEnum(message.number) > warnings;
    }

    /// Writes the message in the form that the specification shows.
    pub fn write(message: Message, source: files.Source, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const place = source.place(message.at.start);
        try writer.print("{s}:{d}:{d}: ", .{ source.name, place.line, place.column });
        const number = @intFromEnum(message.number);
        if (message.number == .not_built) {
            try writer.writeAll("not built yet: ");
        } else if (message.isWarning()) {
            try writer.print("warning W{d:0>4}: ", .{number - warnings});
        } else {
            try writer.print("error E{d:0>4}: ", .{number});
        }
        try writer.print("{s}\n", .{message.what});
        if (message.help.len > 0) try writer.print("    {s}\n", .{message.help});
    }
};

/// The messages of a stage that goes on after a fault, as all stages behind the parser do. They can, because the tree is complete
/// by then, and one wrong name does not make the rest of the program unreadable.
pub const List = struct {
    arena: std.mem.Allocator,
    items: std.ArrayList(Message) = .empty,
    /// Whether a copy of generic code is being checked. Its faults have a message where the code is written, so its own are only shown if there is no other.
    in_copy: bool = false,

    /// Adds a message. `what` and `values` make its first line, as in `std.fmt`.
    pub fn add(list: *List, number: Number, at: files.Range, comptime what: []const u8, values: anytype, help: []const u8) error{OutOfMemory}!void {
        try list.items.append(list.arena, .{ .number = number, .at = at, .what = try std.fmt.allocPrint(list.arena, what, values), .help = help, .in_copy = list.in_copy });
    }

    pub fn has(list: *const List, number: Number) bool {
        for (list.items.items) |message| if (message.number == number) return true;
        return false;
    }

    /// Whether something stops the build: an error, or a part that is not built yet.
    pub fn stops(list: *const List) bool {
        for (list.items.items) |message| if (!message.isWarning()) return true;
        return false;
    }

    /// The messages in the order of the source. Real errors hide the parts that are not built yet: those say nothing about the
    /// program, and whoever has made a mistake wants to see only that.
    pub fn inOrder(list: *List) []const Message {
        const is_written = for (list.items.items) |message| {
            if (!message.in_copy and !message.isWarning()) break true;
        } else false;
        var count: usize = 0;
        for (list.items.items) |message| {
            if (message.in_copy and (is_written or message.isWarning())) continue;
            list.items.items[count] = message;
            count += 1;
        }
        list.items.items.len = count;
        var errors: usize = 0;
        for (list.items.items) |message| {
            if (message.number == .not_built) continue;
            list.items.items[errors] = message;
            errors += 1;
        }
        if (errors > 0) list.items.items.len = errors;
        std.mem.sort(Message, list.items.items, {}, before);
        // The body of a function in a trait is read once for each type that takes it over, and a fault in it is only one.
        var kept: usize = 0;
        for (list.items.items) |message| {
            const is_new = for (list.items.items[0..kept]) |other| {
                if (other.at.start == message.at.start and other.number == message.number and std.mem.eql(u8, other.what, message.what)) break false;
            } else true;
            if (!is_new) continue;
            list.items.items[kept] = message;
            kept += 1;
        }
        list.items.items.len = kept;
        return list.items.items;
    }

    fn before(_: void, a: Message, b: Message) bool {
        return a.at.start < b.at.start;
    }
};

test "real errors come in the order of the source and hide what is not built yet" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var list: List = .{ .arena = arena.allocator() };
    try list.add(.not_built, .{ .start = 1, .end = 2 }, "`{s}`", .{"struct"}, "");
    try std.testing.expectEqual(1, list.inOrder().len);
    try list.add(.unknown_name, .{ .start = 9, .end = 10 }, "there is no `b`", .{}, "");
    try list.add(.unknown_name, .{ .start = 5, .end = 6 }, "there is no `a`", .{}, "");
    const messages = list.inOrder();
    try std.testing.expectEqual(2, messages.len);
    try std.testing.expectEqualStrings("there is no `a`", messages[0].what);
}

test "a warning is no error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var list: List = .{ .arena = arena.allocator() };
    try list.add(.never_runs, .{ .start = 0, .end = 1 }, "this never runs", .{}, "");
    try std.testing.expect(!list.stops());
    var buffer: [200]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try list.inOrder()[0].write(.{ .name = "main.oz", .text = "x" }, &writer);
    try std.testing.expectEqualStrings("main.oz:1:1: warning W0301: this never runs\n", writer.buffered());
    try list.add(.not_built, .{ .start = 0, .end = 1 }, "", .{}, "");
    try std.testing.expect(list.stops());
}

test "a message has the form of the specification" {
    const source: files.Source = .{ .name = "main.oz", .text = "let a = 1;\nprice = 6m;\n" };
    const message: Message = .{ .number = .missing_semicolon, .at = .{ .start = 11, .end = 16 }, .what = "a `;` is missing", .help = "add it" };
    var buffer: [200]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try message.write(source, &writer);
    try std.testing.expectEqualStrings("main.oz:2:1: error E0102: a `;` is missing\n    add it\n", writer.buffered());
}

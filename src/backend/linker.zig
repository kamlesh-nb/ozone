//! From an object file to a program that can be started.
//!
//! `generator.zig` has written the machine code. It still lacks what the system needs to start a program, and the C library. The
//! linker of the system adds both, and the C compiler of the system knows how to call it, so this file only calls `clang`.

const std = @import("std");
const builtin = @import("builtin");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const steps = @import("../middle/steps.zig");
const native = @import("native.zig");
const Said = @import("../pipeline.zig").Said;

/// `Wrong` means that there is a message: a library or a C function does not exist.
pub const Error = error{ OutOfMemory, NoLinker, NotLinked, Wrong };

/// The oldest macOS on which a program runs: the first one for processors of Apple. `generator.zig` needs it as well, since the
/// linker warns if the two do not agree.
pub const oldest_macos = "11.0";

/// The machine code of `runtime.zig`.
const runtime = @embedFile("runtime");

/// What becomes a program: its object files, and what its C functions need.
pub const Parts = struct {
    objects: *const [3][:0]const u8,
    program: steps.Program,
    source: files.Sources,
    native: native.Found,
    asan: bool,
};

/// Makes the program `output` of three object files: the one of the program, the table of its lines, and the runtime, which this function writes itself. What the
/// linker says comes back in `said`, as a message if it is about a library or a C function (E0905).
pub fn link(arena: std.mem.Allocator, io: std.Io, parts: Parts, output: []const u8, said: *Said) Error!void {
    const objects = parts.objects;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = objects[2], .data = runtime }) catch return error.NotLinked;
    var words: std.ArrayList([]const u8) = .empty;
    // `-S` leaves out the table for debuggers, which has only been a means to make our own.
    try words.appendSlice(arena, &.{ driver(io), objects[0], objects[1], objects[2], "-Wl,-S", "-o", output });
    if (builtin.target.os.tag == .macos) try words.append(arena, "-mmacosx-version-min=" ++ oldest_macos);
    if (parts.asan) try words.append(arena, "-fsanitize=address");
    // On some systems, a library only gives what the words in front of it have asked for, so they stand behind all files.
    try words.appendSlice(arena, parts.native.files);
    var libraries: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (parts.program.functions[0..parts.program.used]) |one| if (one.c) |c| if (!c.isInstruction()) try libraries.put(arena, c.library, {});
    for (parts.native.libraries) |library| try libraries.put(arena, library.name, {});
    // `%` for numbers with a point is a function of the C library, which is in a library of its own on other systems.
    if (builtin.target.os.tag != .macos) try libraries.put(arena, "m", {});
    for (libraries.keys()) |name| if (!std.mem.eql(u8, name, "c")) try words.append(arena, try std.fmt.allocPrint(arena, "-l{s}", .{name}));
    const result = std.process.run(arena, io, .{ .argv = words.items }) catch return error.NoLinker;
    said.reason = result.stderr;
    if (result.term == .exited and result.term.exited == 0) return;
    said.fault = try missing(arena, parts, result.stderr) orelse return error.NotLinked;
    return error.Wrong;
}

/// The library or the C function that the linker has not found, or null if it says something else. Each linker has words of its own, so this only looks for
/// the name in a line that says that something is missing.
fn missing(arena: std.mem.Allocator, parts: Parts, text: []const u8) error{OutOfMemory}!?native.Fault {
    const used = parts.program.functions[0..parts.program.used];
    const help = "install it, correct its name, or add it to `link.conf`";
    for (used) |one| if (one.c) |c| if (try isMissing(arena, text, c.library)) {
        const message: messages.Message = .{ .number = .no_library, .at = c.at, .what = try std.fmt.allocPrint(arena, "the library `{s}` is not on this computer", .{c.library}), .help = help };
        return .{ .source = parts.source.at(c.at.start), .message = message };
    };
    for (parts.native.libraries) |library| if (try isMissing(arena, text, library.name)) {
        const message: messages.Message = .{ .number = .no_library, .at = library.at, .what = try std.fmt.allocPrint(arena, "the library `{s}` is not on this computer", .{library.name}), .help = help };
        return .{ .source = library.source, .message = message };
    };
    for (used) |one| if (one.c) |c| if (isUndefined(text, one.name)) {
        const message: messages.Message = .{ .number = .no_library, .at = c.at, .what = try std.fmt.allocPrint(arena, "there is no C function `{s}`", .{one.name}), .help = "correct its name, name its library in `extern(..)`, or add its file to `link.conf`" };
        return .{ .source = parts.source.at(c.at.start), .message = message };
    };
    return null;
}

/// Whether the linker has not found a library: `library 'x' not found`, `cannot find -lx` or `unable to find library -lx`.
fn isMissing(arena: std.mem.Allocator, text: []const u8, name: []const u8) error{OutOfMemory}!bool {
    if (containsWord(text, try std.fmt.allocPrint(arena, "library '{s}' not found", .{name}))) return true;
    if (containsWord(text, try std.fmt.allocPrint(arena, "cannot find -l{s}", .{name}))) return true;
    return containsWord(text, try std.fmt.allocPrint(arena, "find library -l{s}", .{name}));
}

/// Whether the linker has not found a function. It says so with `Undefined symbols` in front of `"_x", referenced from`, with `undefined reference to `x'`,
/// or with `undefined symbol: x`.
fn isUndefined(text: []const u8, name: []const u8) bool {
    const first = std.ascii.indexOfIgnoreCase(text, "undefined") orelse return false;
    var lines = std.mem.splitScalar(u8, text[first..], '\n');
    while (lines.next()) |line| {
        const is_named = std.ascii.indexOfIgnoreCase(line, "undefined ") != null or std.mem.indexOf(u8, line, "\", referenced from") != null;
        if (is_named and containsWord(line, name)) return true;
    }
    return false;
}

/// Whether a text contains a name that is not a part of a longer one. In front of it, there can be the `_` that every name of C has on a Mac.
fn containsWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |found| : (from = found + 1) {
        const behind = found + word.len;
        if (behind < text.len and isPart(text[behind])) continue;
        const start = if (found > 0 and text[found - 1] == '_') found - 1 else found;
        if (start == 0 or !isPart(text[start - 1])) return true;
    }
    return false;
}

fn isPart(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// The name of the C compiler. On a Mac, it has to be the one of Apple: the memory checks of another one can hang before `main`
/// on a new version of the system.
pub fn driver(io: std.Io) []const u8 {
    const apple = "/usr/bin/clang";
    if (builtin.target.os.tag != .macos) return "clang";
    std.Io.Dir.cwd().access(io, apple, .{}) catch return "clang";
    return apple;
}

test "what the linkers say about something that is missing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "ld: library 'foo' not found", "/usr/bin/ld: cannot find -lfoo: No such file or directory", "ld.lld: error: unable to find library -lfoo" }) |text| {
        try std.testing.expect(try isMissing(arena.allocator(), text, "foo") and !try isMissing(arena.allocator(), text, "fo"));
    }
    for ([_][]const u8{ "Undefined symbols for architecture arm64:\n  \"_twice\", referenced from:\n      _ozone.main in x.o", "x.o: in function `ozone.main':\n(.text+0x8): undefined reference to `twice'", "ld.lld: error: undefined symbol: twice\n>>> referenced by x.o" }) |text| {
        try std.testing.expect(isUndefined(text, "twice") and !isUndefined(text, "wice") and !isUndefined(text, "main"));
    }
}

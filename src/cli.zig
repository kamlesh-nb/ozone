//! The commands of `ozone`. So far there is one, `ozone build`.
//!
//! This file reads what somebody has typed, reads the source from the disk, and prints what comes out. All the work between that is
//! done by `pipeline.zig`.

const std = @import("std");
const files = @import("source/files.zig");
const pipeline = @import("pipeline.zig");
const printer = @import("middle/printer.zig");
const generator = @import("backend/generator.zig");

const usage =
    \\ozone build --file <file.oz> [-o <program>] [--release] [--asan] [--leaks] [--steps]
    \\
    \\    -o <program>   where the program goes; without it, the name of the file without `.oz`
    \\    --release      makes the program faster, which takes longer
    \\    --asan         the program checks how it uses memory while it runs
    \\    --leaks        the program says at its end if an object from `new` was never deleted
    \\    --steps        prints the middle form and makes no program
    \\
;

/// The status with which `ozone` ends.
pub const Status = enum(u8) {
    fine = 0,
    /// Something is wrong with the program.
    wrong_program = 1,
    /// Something is wrong with the command, a file or the compiler itself.
    failed = 2,
};

/// What `ozone build` should do.
pub const Request = struct {
    file: []const u8,
    output: []const u8,
    options: generator.Options = .{},
    only_steps: bool = false,
};

/// What somebody has typed: a request, or what is wrong with it.
pub const Parsed = union(enum) { request: Request, wrong: []const u8 };

/// Runs a command. `home` is the home of the user, `library` the folder of the library, and `words` is what follows the name `ozone`. The middle form goes to `out`, and messages to `err`.
pub fn run(arena: std.mem.Allocator, io: std.Io, home: ?[]const u8, library: []const u8, words: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !Status {
    const request = switch (try parse(arena, words)) {
        .request => |request| request,
        .wrong => |what| {
            try err.print("ozone: {s}\n\n{s}", .{ what, usage });
            return .failed;
        },
    };
    const text = std.Io.Dir.cwd().readFileAlloc(io, request.file, arena, .limited(files.most_bytes)) catch |reason| {
        try err.print("ozone: `{s}` cannot be read ({t})\n", .{ request.file, reason });
        return .failed;
    };
    const folder = std.fs.path.dirname(request.file) orelse ".";
    var sources: files.Sources = undefined;
    const program = switch (try pipeline.check(arena, .{ .name = request.file, .text = text, .folder = folder }, .{ .disk = .{ .io = io, .folder = folder, .library = library } }, &sources)) {
        .program => |right| program: {
            for (right.warnings) |warning| try warning.write(sources.at(warning.at.start), err);
            break :program right.steps;
        },
        .faults => |faults| {
            for (faults) |fault| try fault.write(sources.at(fault.at.start), err);
            return .wrong_program;
        },
        .broken => |fault| {
            try fault.write(sources, err);
            return .failed;
        },
    };
    if (request.only_steps) {
        try printer.program(out, program);
        return .fine;
    }
    var said: pipeline.Said = .{};
    pipeline.finish(arena, io, home, program, sources, request.options, request.output, &said) catch |failed| {
        switch (failed) {
            error.Wrong => {
                try said.fault.?.message.write(said.fault.?.source, err);
                return .wrong_program;
            },
            error.NoCache => try err.writeAll("ozone: `~/ozone/cache` cannot be written, and the C code of the program has to go there\n"),
            error.OutOfMemory => return error.OutOfMemory,
            error.NoLinker => try err.writeAll("ozone: `clang` is needed to finish a program, and it is not on this computer\n"),
            error.NotLinked => try err.print("ozone: `{s}` could not be linked\n{s}", .{ request.output, said.reason }),
            error.NotWritten => try err.print("ozone: `{s}` cannot be written: {s}\n", .{ request.output, said.reason }),
            error.NoTarget, error.WrongCode, error.NotOptimised => try err.print("error E0903: a fault in the compiler, please report it with the program ({t})\n{s}\n", .{ failed, said.reason }),
        }
        return .failed;
    };
    // The linker can have a warning.
    try err.writeAll(said.reason);
    return .fine;
}

/// Reads the words of a command.
pub fn parse(arena: std.mem.Allocator, words: []const []const u8) error{OutOfMemory}!Parsed {
    if (words.len == 0) return .{ .wrong = "a command is missing" };
    if (!std.mem.eql(u8, words[0], "build")) return .{ .wrong = try std.fmt.allocPrint(arena, "there is no command `{s}` yet", .{words[0]}) };
    var file: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var request: Request = .{ .file = "", .output = "" };
    var at: usize = 1;
    while (at < words.len) : (at += 1) {
        const word = words[at];
        const target = if (std.mem.eql(u8, word, "--file")) &file else if (std.mem.eql(u8, word, "-o")) &output else null;
        if (target) |value| {
            at += 1;
            if (at == words.len) return .{ .wrong = try std.fmt.allocPrint(arena, "a name is missing behind `{s}`", .{word}) };
            value.* = words[at];
        } else if (std.mem.eql(u8, word, "--release")) {
            request.options.release = true;
        } else if (std.mem.eql(u8, word, "--asan")) {
            request.options.asan = true;
        } else if (std.mem.eql(u8, word, "--leaks")) {
            request.options.leaks = true;
        } else if (std.mem.eql(u8, word, "--steps")) {
            request.only_steps = true;
        } else {
            return .{ .wrong = try std.fmt.allocPrint(arena, "`{s}` is not known here", .{word}) };
        }
    }
    request.file = file orelse return .{ .wrong = "`--file` is missing" };
    const end = std.fs.path.extension(request.file);
    if (!std.mem.eql(u8, end, ".oz") and !std.mem.eql(u8, end, ".kx")) return .{ .wrong = "the name of a source ends with `.oz` or `.kx`" };
    request.output = output orelse std.fs.path.stem(request.file);
    // Nobody wants to lose a source because of a slip.
    const written = std.fs.path.extension(request.output);
    if (std.mem.eql(u8, written, ".oz") or std.mem.eql(u8, written, ".kx")) return .{ .wrong = "`-o` would overwrite a source" };
    return .{ .request = request };
}

test "the words of a command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = (try parse(a, &.{ "build", "--file", "src/shop.oz", "--release" })).request;
    try std.testing.expectEqualStrings("src/shop.oz", request.file);
    try std.testing.expectEqualStrings("shop", request.output);
    try std.testing.expect(request.options.release and !request.options.asan and !request.only_steps);
    try std.testing.expectEqualStrings("x", (try parse(a, &.{ "build", "-o", "x", "--file", "a.oz" })).request.output);
    for ([_][]const []const u8{ &.{}, &.{"run"}, &.{"build"}, &.{ "build", "--file" }, &.{ "build", "--file", "a.txt" }, &.{ "build", "--file", "a.oz", "-o", "b.oz" }, &.{ "build", "a.oz" } }) |words| {
        try std.testing.expect(try parse(a, words) == .wrong);
    }
}

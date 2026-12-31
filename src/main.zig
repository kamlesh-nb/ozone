//! The program `ozone`: hands what was typed to `cli.zig`, and ends with the status that comes back.

const std = @import("std");
const ozone = @import("ozone");

/// The stages walk down the tree by calling themselves, and an expression can have 5,000 parts. The usual stack is too small for
/// that, so all work is done on a thread with a larger one. The system gives it real memory only for what is used.
const stack_size = 512 << 20;

pub fn main(init: std.process.Init) !void {
    var status: u8 = @intFromEnum(ozone.cli.Status.failed);
    const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, work, .{ init, &status });
    thread.join();
    std.process.exit(status);
}

fn work(init: std.process.Init, status: *u8) void {
    status.* = run(init) catch |reason| {
        std.debug.print("ozone: {t}\n", .{reason});
        return;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const words = try init.minimal.args.toSlice(arena);
    // `writer` would begin at the start of a file into which others have written before.
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var err_buffer: [4096]u8 = undefined;
    var err = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);
    // The library lies beside the folder of the compiler: `~/ozone/bin/ozone` and `~/ozone/std`.
    const library = try std.fs.path.join(arena, &.{ std.process.executableDirPathAlloc(init.io, arena) catch ".", "..", "std" });
    const status = try ozone.cli.run(arena, init.io, init.environ_map.get("HOME"), library, words[1..], &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return @intFromEnum(status);
}

test "the program can use the compiler" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try ozone.pipeline.checkFile(arena.allocator(), .{ .name = "main.oz", .text = "fn main(): void { }" });
    try std.testing.expectEqual(1, result.program.steps.used);
}

//! The order of the stages.
//!
//! ```text
//! source -> parser (modules) -> declarations -> scopes -> checker -> builder -> fields -> ends -> names -> missing -> texts -> verifier -> generator -> linker
//!           `--------------------------------------------------------- check ---------------------------------------------------------'
//! ```
//!
//! Only a fault in the text itself ends everything at once. The names and the types report together, so that one run shows all
//! faults. What comes behind them starts only if there is none, and can rely on what the others have made sure of. `check`
//! does everything that needs no file and no LLVM, which is also what the tests use.

const std = @import("std");
const files = @import("source/files.zig");
const messages = @import("source/messages.zig");
const modules = @import("names/modules.zig");
const declarations = @import("names/declarations.zig");
const scopes = @import("names/scopes.zig");
const rounds = @import("types/rounds.zig");
const builder = @import("middle/builder.zig");
const steps = @import("middle/steps.zig");
const fields = @import("checks/fields.zig");
const ends = @import("checks/ends.zig");
const names = @import("checks/names.zig");
const missing = @import("checks/missing.zig");
const functions = @import("summaries/functions.zig");
const texts = @import("middle/texts.zig");
const verifier = @import("middle/verifier.zig");
const generator = @import("backend/generator.zig");
const native = @import("backend/native.zig");
const linker = @import("backend/linker.zig");

/// What comes of a program: its middle form if it is right, or what is wrong with it.
pub const Result = union(enum) {
    /// The warnings, if there are any, stop nothing.
    program: struct { steps: steps.Program, warnings: []const messages.Message },
    /// At least one message, in the order of the source. Warnings can be among them.
    faults: []const messages.Message,
    /// The program is right, but the compiler has made wrong steps of it.
    broken: verifier.Fault,
};

/// The same for a program that is a single file.
pub fn checkFile(arena: std.mem.Allocator, source: files.Source) error{OutOfMemory}!Result {
    var sources: files.Sources = undefined;
    return check(arena, source, .{ .memory = &.{} }, &sources);
}

/// Takes a program through all stages up to the middle form. `first` is the file with its `main`, and `place` says where the others are. Everything that comes back
/// lives in `arena` and in the sources. In `sources` come all files that were read, which whoever prints a message needs.
pub fn check(arena: std.mem.Allocator, first: files.Source, place: modules.Place, sources: *files.Sources) error{OutOfMemory}!Result {
    var faults: messages.List = .{ .arena = arena };
    const all = try modules.load(arena, first, place, sources, &faults) orelse return .{ .faults = faults.inOrder() };
    const source = all.sources;
    var declared = try declarations.collect(arena, all, &faults);
    var meanings = try scopes.resolve(arena, source, &declared, &faults);
    // The types handle a name without a meaning, but not a part of the language that they do not know.
    if (faults.has(.not_built)) return .{ .faults = faults.inOrder() };
    const types = try rounds.check(arena, source, &declared, &meanings, &faults);
    if (faults.stops()) return .{ .faults = faults.inOrder() };
    const checked = try fields.check(arena, try builder.build(arena, &declared, &meanings, &types), types.structs, &faults);
    try ends.check(arena, source, checked, &faults);
    const summaries = try functions.find(arena, checked);
    try names.check(arena, source, checked, summaries, &faults);
    try missing.check(arena, source, checked, summaries, &faults);
    if (faults.stops()) return .{ .faults = faults.inOrder() };
    const program = try texts.settle(arena, checked, summaries);
    if (try verifier.check(arena, program)) |fault| return .{ .broken = fault };
    return .{ .program = .{ .steps = program, .warnings = faults.inOrder() } };
}

/// What can be said about an error while a program is finished: what LLVM or the linker says, or a message if the program itself is wrong.
pub const Said = struct { reason: []const u8 = "", fault: ?native.Fault = null };

/// Makes a program that can be started from the middle form, and writes it to `output`. `home` is the home of the user.
pub fn finish(arena: std.mem.Allocator, io: std.Io, home: ?[]const u8, program: steps.Program, source: files.Sources, options: generator.Options, output: []const u8, said: *Said) (generator.Error || linker.Error || native.Error)!void {
    const calls_c = for (program.functions[0..program.used]) |function| {
        if (function.c) |c| if (!c.isInstruction()) break true;
    } else false;
    const found: native.Found = if (calls_c) try native.find(arena, io, source, home, options.asan, &said.fault) else .{};
    // They lie beside the program, where we may write for certain, and under names that nobody else uses.
    var objects: [3][:0]const u8 = undefined;
    for (&objects, [_][]const u8{ "ozone", "table", "runtime" }) |*object, part| object.* = try std.fmt.allocPrintSentinel(arena, "{s}.{s}.o", .{ output, part }, 0);
    defer for (objects) |object| std.Io.Dir.cwd().deleteFile(io, object) catch {};
    try generator.writeObject(arena, program, source, options, objects[0], objects[1], &said.reason);
    try linker.link(arena, io, .{ .objects = &objects, .program = program, .source = source, .native = found, .asan = options.asan }, output, said);
}

//! The files of a program: beginning with the first one, every file that is reached by an `import`.
//!
//! This stands between the parser and the stage for names, and calls the parser for each file. What goes out is a list of modules, each with its
//! tree, and the text of all of them as one long row of `files.Sources`. The stages behind it do not notice how many files there were: a position in
//! the source leads to its file, and a declaration has a number that is its own in the whole program.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const parser = @import("../syntax/parser.zig");
const tree = @import("../syntax/tree.zig");
const systems = @import("systems.zig");

/// The number of a module: its position in `Modules.all`. 0 is the file with which the program begins.
pub const Id = u32;

/// One file, once it has been read.
pub const Module = struct {
    /// Its name with dots, such as `shop.price`.
    path: []const u8,
    source: files.Source,
    file: tree.File = .{ .items = &.{} },
};

pub const Modules = struct {
    all: []const Module,
    /// The same modules in another order: each one stands behind those that it imports. It exists because there are no circles (X7).
    in_order: []const Id,
    /// To which module each `import` leads.
    imported: std.AutoHashMapUnmanaged(*const tree.Import, Id),
    sources: files.Sources,
    /// The modules `std.string` and `std.decimal` with the functions of these types (V7b, V5e), which every program knows without an import (X8). They are
    /// null in a test without a library.
    string: ?Id = null,
    decimal: ?Id = null,
    /// The module `std.exception` with the trait of every exception, which is known in the same way. A test without a library has it as well.
    exception: ?Id = null,
    /// The same for `std.traits` with `Equal`, `Order`, `Hash` and `Copy` (N7b).
    traits: ?Id = null,

    /// Whether a module belongs to the library, which can do more than a program (`backend/instructions.zig`).
    pub fn inLibrary(modules: Modules, id: Id) bool {
        return std.mem.startsWith(u8, modules.all[id].path, "std.");
    }
};

/// Where the files come from. The tests have no disk, and give the files themselves.
pub const Place = union(enum) {
    disk: struct {
        io: std.Io,
        /// The folder of the first file, from which the paths of the program are read.
        folder: []const u8,
        /// The folder of the library, whose paths begin with `std.`.
        library: []const u8,
    },
    /// The name of each file is its path, such as `shop/price.oz`.
    memory: []const files.Source,

    /// Finds the file of a module. Null if there is none.
    fn read(from: Place, arena: std.mem.Allocator, path: []const tree.Name) error{OutOfMemory}!?files.Source {
        const words = try arena.alloc([]const u8, path.len);
        for (path, words) |name, *word| word.* = name.text;
        const is_library = isLibrary(path);
        for ([_][]const u8{ ".oz", ".kx" }) |ending| {
            const name = try std.mem.concat(arena, u8, &.{ try std.mem.join(arena, "/", words), ending });
            switch (from) {
                .memory => |all| for (all) |one| if (std.mem.eql(u8, one.name, name)) return one,
                .disk => |disk| {
                    // The folder of the library has the name `std`, so its parent is what is left of the path.
                    const folder = if (is_library) disk.library else disk.folder;
                    const rest = if (is_library) name["std/".len..] else name;
                    const whole = if (std.mem.eql(u8, folder, ".")) rest else try std.fs.path.join(arena, &.{ folder, rest });
                    const text = std.Io.Dir.cwd().readFileAlloc(disk.io, whole, arena, .limited(files.most_bytes)) catch |failed| switch (failed) {
                        error.OutOfMemory => return error.OutOfMemory,
                        // A file that exists and cannot be read is as good as none, and the message names it.
                        else => continue,
                    };
                    return .{ .name = if (is_library) name else whole, .text = text, .folder = std.fs.path.dirname(whole) orelse "." };
                },
            }
        }
        return null;
    }
};

/// Whether a path leads into the library.
pub fn isLibrary(path: []const tree.Name) bool {
    return path.len > 1 and std.mem.eql(u8, path[0].text, "std");
}

/// Reads the first file and all that it needs. It reports what a parser says about any of them, a module that does not exist (E0203) and a circle
/// (E0213). Null if there is a message, as nobody could say then what the names of the missing file mean. The files that were
/// read come in `given` in any case, because the messages point into them.
pub fn load(arena: std.mem.Allocator, first: files.Source, place: Place, given: *files.Sources, faults: *messages.List) error{OutOfMemory}!?Modules {
    var loader: Loader = .{ .arena = arena, .place = place, .faults = faults };
    const stem = std.fs.path.stem(first.name);
    _ = try loader.add(stem, first);
    const string = try loader.known("string");
    const decimal = try loader.known("decimal");
    const exception = try loader.known("exception");
    const traits = try loader.known("traits");
    const sources = try arena.alloc(files.Source, loader.all.items.len);
    for (loader.all.items, sources) |module, *source| source.* = module.source;
    given.* = .{ .all = sources };
    if (faults.items.items.len > 0) return null;
    return .{ .all = loader.all.items, .in_order = loader.in_order.items, .imported = loader.imported, .sources = given.*, .string = string, .decimal = decimal, .exception = exception, .traits = traits };
}

const Loader = struct {
    arena: std.mem.Allocator,
    place: Place,
    faults: *messages.List,
    all: std.ArrayList(Module) = .empty,
    in_order: std.ArrayList(Id) = .empty,
    imported: std.AutoHashMapUnmanaged(*const tree.Import, Id) = .empty,
    by_path: std.StringHashMapUnmanaged(Id) = .empty,
    /// The modules that are being read, each one imported by the one in front of it.
    open: std.ArrayList(Id) = .empty,

    /// Reads a module of the library that every program knows. It comes behind the files of the program, unless one of them has imported it.
    fn known(loader: *Loader, comptime name: []const u8) error{OutOfMemory}!?Id {
        if (loader.by_path.get("std." ++ name)) |id| return id;
        const nowhere: files.Range = .{ .start = 0, .end = 0 };
        const source = try loader.place.read(loader.arena, &.{ .{ .at = nowhere, .text = "std" }, .{ .at = nowhere, .text = name } }) orelse {
            // The compiler itself needs these two, so a test does not have to name them.
            if (loader.place == .memory) inline for (.{ "exception", "traits" }) |always| {
                if (comptime std.mem.eql(u8, name, always)) return try loader.add("std." ++ always, .{ .name = "std/" ++ always ++ ".oz", .text = @embedFile("../lib/std/" ++ always ++ ".oz") });
            };
            if (loader.place == .disk) try loader.faults.add(.no_module, nowhere, "the library of Ozone is not complete: `std.{s}` is missing in `{s}`", .{ name, loader.place.disk.library }, "install Ozone again");
            return null;
        };
        return try loader.add("std." ++ name, source);
    }

    /// Reads a file and everything that it imports.
    fn add(loader: *Loader, path: []const u8, source: files.Source) error{OutOfMemory}!Id {
        const id: Id = @intCast(loader.all.items.len);
        var placed = source;
        // One byte lies between two files, so that a message about the end of one is not taken for the beginning of the next.
        placed.start = if (id == 0) 0 else loader.all.items[id - 1].source.end() + 1;
        try loader.all.append(loader.arena, .{ .path = path, .source = placed });
        try loader.by_path.put(loader.arena, path, id);
        switch (try parser.parse(loader.arena, placed)) {
            .fault => |fault| try loader.faults.items.append(loader.arena, fault),
            .file => |file| {
                loader.all.items[id].file = file;
                try loader.open.append(loader.arena, id);
                try loader.imports(file.items);
                _ = loader.open.pop();
            },
        }
        try loader.in_order.append(loader.arena, id);
        return id;
    }

    fn imports(loader: *Loader, items: []const tree.TopItem) error{OutOfMemory}!void {
        for (items) |*item| switch (item.kind) {
            .import => |*import| if (try loader.find(import)) |id| try loader.imported.put(loader.arena, import, id),
            .only => |only| if (systems.unknown(only.target) == null and systems.counts(only.target)) try loader.imports(only.items),
            else => {},
        };
    }

    fn find(loader: *Loader, import: *const tree.Import) error{OutOfMemory}!?Id {
        const at: files.Range = .{ .start = import.path[0].at.start, .end = import.path[import.path.len - 1].at.end };
        const words = try loader.arena.alloc([]const u8, import.path.len);
        for (import.path, words) |name, *word| word.* = name.text;
        const path = try std.mem.join(loader.arena, ".", words);
        if (loader.by_path.get(path)) |id| {
            for (loader.open.items, 0..) |one, from| if (one == id) {
                try loader.circle(at, loader.open.items[from..]);
                return null;
            };
            return id;
        }
        const source = try loader.place.read(loader.arena, import.path) orelse {
            if (isLibrary(import.path)) {
                // Until the library is complete, this says more about us than about the program.
                try loader.faults.add(.not_built, at, "the module `{s}`", .{path}, "");
            } else {
                const file = try std.mem.join(loader.arena, "/", words);
                try loader.faults.add(.no_module, at, "there is no module `{s}`", .{path}, try std.fmt.allocPrint(loader.arena, "it would be the file `{s}.oz`, seen from the folder of the first file", .{file}));
            }
            return null;
        };
        if (files.most_bytes - loader.all.getLast().source.end() <= source.text.len) {
            try loader.faults.add(.too_deep, at, "the program is larger than 4 GiB with this file", .{}, "");
            return null;
        }
        return try loader.add(path, source);
    }

    /// Reports that a module imports one that is still being read (X7).
    fn circle(loader: *Loader, at: files.Range, ring: []const Id) !void {
        var way: std.ArrayList(u8) = .empty;
        for (ring) |id| try way.print(loader.arena, "`{s}` imports ", .{loader.all.items[id].path});
        try way.print(loader.arena, "`{s}`", .{loader.all.items[ring[0]].path});
        try loader.faults.add(.module_circle, at, "modules import each other in a circle: {s}", .{way.items}, "move what both need into a third module");
    }
};

test "each module stands behind those that it imports" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var faults: messages.List = .{ .arena = arena.allocator() };
    var sources: files.Sources = undefined;
    const main: files.Source = .{ .name = "main.oz", .text = "import a.b; import c;" };
    const found = (try load(arena.allocator(), main, .{ .memory = &.{ .{ .name = "a/b.oz", .text = "import c;" }, .{ .name = "c.oz", .text = "" } } }, &sources, &faults)).?;
    // The last two are those of the exceptions and the traits, which every program has.
    try std.testing.expectEqualSlices(Id, &.{ 2, 1, 0, 3, 4 }, found.in_order);
    try std.testing.expectEqual(3, found.exception);
    try std.testing.expectEqualStrings("a.b", found.all[1].path);
    // The three texts lie behind each other, so a position leads to its file.
    const name = found.all[1].file.items[0].kind.import.path[0];
    try std.testing.expectEqualStrings("a/b.oz", found.sources.at(name.at.start).name);
    try std.testing.expectEqualStrings("c", found.sources.slice(name.at));
}

test "a module that is missing, and a circle" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var faults: messages.List = .{ .arena = arena.allocator() };
    var sources: files.Sources = undefined;
    const all = [_]files.Source{ .{ .name = "a.oz", .text = "import b;" }, .{ .name = "b.oz", .text = "import a; import x.y;" } };
    try std.testing.expectEqual(null, try load(arena.allocator(), .{ .name = "main.oz", .text = "import a;" }, .{ .memory = &all }, &sources, &faults));
    try std.testing.expectEqual(2, faults.items.items.len);
    try std.testing.expectEqualStrings("modules import each other in a circle: `a` imports `b` imports `a`", faults.items.items[0].what);
    try std.testing.expectEqualStrings("there is no module `x.y`", faults.items.items[1].what);
}

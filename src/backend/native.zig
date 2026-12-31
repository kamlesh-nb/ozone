//! C code, assembly and libraries that belong to a program: what the files `link.conf` say (FF3).
//!
//! `pipeline.zig` calls this before the machine code is made, and only if the program calls a C function. What comes back are the words for the
//! linker. The object files of the C code stay in `~/ozone/cache/native`, because a library such as SQLite takes much longer to compile than most
//! programs, and hardly ever changes.

const std = @import("std");
const builtin = @import("builtin");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const systems = @import("../names/systems.zig");
const linker = @import("linker.zig");

const Io = std.Io;
const Hash = std.crypto.hash.sha2.Sha256;

/// `Wrong` means that there is a message about a line of a `link.conf`.
pub const Error = error{ OutOfMemory, Wrong, NoLinker, NoCache };

/// A message about a file that is not the source.
pub const Fault = struct { source: files.Source, message: messages.Message };

/// A library of the system, and the line of the `link.conf` that names it.
pub const Library = struct { name: []const u8, source: files.Source, at: files.Range };

/// What the linker gets in addition to the program.
pub const Found = struct {
    /// Object files and finished libraries.
    files: []const []const u8 = &.{},
    libraries: []const Library = &.{},
};

const Section = enum { native, @"asm", lib };

const Reader = struct {
    arena: std.mem.Allocator,
    io: Io,
    /// The home of the user, in which `ozone/cache` lies.
    home: ?[]const u8,
    asan: bool,
    fault: *?Fault,
    /// The folders whose `link.conf` has been read.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    files: std.ArrayList([]const u8) = .empty,
    libraries: std.ArrayList(Library) = .empty,

    /// Reports what is wrong with a line.
    fn wrong(reader: *Reader, source: files.Source, at: files.Range, comptime what: []const u8, values: anytype, help: []const u8) Error {
        reader.fault.* = .{ .source = source, .message = .{ .number = .wrong_link_line, .at = at, .what = try std.fmt.allocPrint(reader.arena, what, values), .help = help } };
        return error.Wrong;
    }

    fn exists(reader: *const Reader, path: []const u8) bool {
        Io.Dir.cwd().access(reader.io, path, .{}) catch return false;
        return true;
    }

    /// Reads one `link.conf` line by line.
    fn file(reader: *Reader, folder: []const u8, source: files.Source) Error!void {
        var section: ?Section = null;
        var start: u32 = 0;
        var lines = std.mem.splitScalar(u8, source.text, '\n');
        while (lines.next()) |whole| : (start += @intCast(whole.len + 1)) {
            const line = std.mem.trim(u8, whole, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const first = start + @as(u32, @intCast(std.mem.indexOf(u8, whole, line).?));
            const at: files.Range = .{ .start = first, .end = first + @as(u32, @intCast(line.len)) };
            if (line[0] == '[') {
                section = if (line[line.len - 1] == ']') std.meta.stringToEnum(Section, line[1 .. line.len - 1]) else null;
                if (section == null) return reader.wrong(source, at, "there is no section `{s}`", .{line}, "there are `[native]` for C, `[asm]` for assembly and `[lib]` for libraries");
                continue;
            }
            const own = section orelse return reader.wrong(source, at, "this line belongs to no section", .{}, "write `[native]`, `[asm]` or `[lib]` in front of it");
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse return reader.wrong(source, at, "a `=` is missing", .{}, "write the systems in front of it and the file or library behind it, such as `* = sqlite3.c`");
            const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
            if (value.len == 0) return reader.wrong(source, at, "nothing stands behind the `=`", .{}, "write the name of a file or a library there");
            if (try reader.counts(source, at, line[0..equals])) try reader.add(folder, source, at, own, value);
        }
    }

    /// Reads each `link.conf` from a folder up to the main folder of its project.
    fn above(reader: *Reader, first: []const u8) Error!void {
        var folders: std.ArrayList([]const u8) = .empty;
        try folders.append(reader.arena, first);
        var has_project = reader.exists(try std.fs.path.join(reader.arena, &.{ first, "project.json" }));
        if (!has_project) {
            var parent: ?[]const u8 = Io.Dir.cwd().realPathFileAlloc(reader.io, first, reader.arena) catch null;
            while (!has_project) {
                parent = std.fs.path.dirname(parent orelse break);
                const folder = parent orelse break;
                try folders.append(reader.arena, folder);
                has_project = reader.exists(try std.fs.path.join(reader.arena, &.{ folder, "project.json" }));
            }
        }
        for (folders.items[0..if (has_project) folders.items.len else 1]) |folder| {
            // Two files of the program can lie in the same folder, or have the same one above them.
            const real = Io.Dir.cwd().realPathFileAlloc(reader.io, folder, reader.arena) catch folder;
            if ((try reader.seen.getOrPut(reader.arena, real)).found_existing) continue;
            const name = if (std.mem.eql(u8, folder, ".")) "link.conf" else try std.fs.path.join(reader.arena, &.{ folder, "link.conf" });
            const text = Io.Dir.cwd().readFileAlloc(reader.io, name, reader.arena, .limited(1 << 20)) catch |failed| switch (failed) {
                error.FileNotFound => continue,
                error.OutOfMemory => return error.OutOfMemory,
                else => return reader.wrong(.{ .name = name, .text = "" }, .{ .start = 0, .end = 0 }, "the file cannot be read", .{}, ""),
            };
            try reader.file(folder, .{ .name = name, .text = text });
        }
    }

    /// Whether everything in front of the `=` is true here. Each name is looked at, so that a wrong one is found on every system.
    fn counts(reader: *Reader, source: files.Source, at: files.Range, names: []const u8) Error!bool {
        const all = std.mem.trim(u8, names, " \t");
        if (std.mem.eql(u8, all, "*")) return true;
        var is_here = true;
        var parts = std.mem.splitScalar(u8, all, '+');
        while (parts.next()) |part| {
            const name = std.mem.trim(u8, part, " \t");
            const counts_here = systems.countsAlone(name) orelse return reader.wrong(source, at, "there is no system or processor `{s}`", .{name}, "there are `windows`, `linux`, `darwin`, `posix`, `x86_64` and `aarch64`, and `*` for all of them");
            if (!counts_here) is_here = false;
        }
        return is_here;
    }

    /// Does what a line says that counts here.
    fn add(reader: *Reader, folder: []const u8, source: files.Source, at: files.Range, section: Section, value: []const u8) Error!void {
        const ending = std.fs.path.extension(value);
        if (section == .lib and !std.mem.eql(u8, ending, ".a")) {
            if (std.mem.indexOfAny(u8, value, "/ \t") != null) return reader.wrong(source, at, "`{s}` is no library", .{value}, "write the name of a library of the system, or a file that ends with `.a`");
            return reader.libraries.append(reader.arena, .{ .name = value, .source = source, .at = at });
        }
        const path = try std.fs.path.join(reader.arena, &.{ folder, value });
        const wanted: []const u8 = switch (section) {
            .native => ".c",
            .@"asm" => ".S",
            .lib => ".a",
        };
        if (!std.mem.eql(u8, ending, wanted)) return reader.wrong(source, at, "`{s}` does not end with `{s}`", .{ value, wanted }, "`[native]` is for `.c` files, `[asm]` for `.S` files, and `[lib]` for libraries");
        if (!reader.exists(path)) return reader.wrong(source, at, "the file `{s}` does not exist", .{value}, "a file is looked for from the folder of the `link.conf`");
        try reader.files.append(reader.arena, if (section == .lib) path else try reader.compile(source, at, path, value));
    }

    // ---- Compiling ----

    /// The object file of a `.c` or `.S` file. It is made only if nothing in the cache was made from the same content.
    fn compile(reader: *Reader, source: files.Source, at: files.Range, path: []const u8, name: []const u8) Error![]const u8 {
        const arena = reader.arena;
        const cache = try std.fs.path.join(arena, &.{ reader.home orelse return error.NoCache, "ozone/cache/native" });
        Io.Dir.cwd().createDirPath(reader.io, cache) catch return error.NoCache;
        // A header can lie beside the file, so the same content in another folder is another file.
        const real = Io.Dir.cwd().realPathFileAlloc(reader.io, path, arena) catch return reader.wrong(source, at, "the file `{s}` cannot be read", .{name}, "");
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(arena, &.{ linker.driver(reader.io), "-c", "-O2", "-fPIC", "-fno-omit-frame-pointer", "-funwind-tables" });
        if (builtin.target.os.tag == .macos) try words.append(arena, "-mmacosx-version-min=" ++ linker.oldest_macos);
        if (reader.asan) try words.append(arena, "-fsanitize=address");
        var hash: Hash = .init(.{});
        for (words.items) |word| hashPart(&hash, word);
        hashPart(&hash, @tagName(builtin.target.cpu.arch) ++ "-" ++ @tagName(builtin.target.os.tag));
        hashPart(&hash, real);
        const list = try std.fs.path.join(arena, &.{ cache, try std.fmt.allocPrint(arena, "{s}.d", .{&std.fmt.bytesToHex(hash.finalResult(), .lower)}) });
        if (try reader.objectFor(cache, list)) |object| if (reader.exists(object)) return object;

        // Two compilers can work at the same time, so each one writes under a name of its own first.
        var random: [8]u8 = undefined;
        reader.io.random(&random);
        const own = try std.fmt.allocPrint(arena, "{s}/{s}", .{ cache, &std.fmt.bytesToHex(random, .lower) });
        const made = try std.fmt.allocPrint(arena, "{s}.o", .{own});
        const made_list = try std.fmt.allocPrint(arena, "{s}.d", .{own});
        try words.appendSlice(arena, &.{ "-MD", "-MF", made_list, "-o", made, real });
        var child = std.process.spawn(reader.io, .{ .argv = words.items }) catch return error.NoLinker;
        const ended = child.wait(reader.io) catch return error.NoLinker;
        if (ended != .exited or ended.exited != 0) {
            for ([_][]const u8{ made, made_list }) |left| Io.Dir.cwd().deleteFile(reader.io, left) catch {};
            return reader.wrong(source, at, "`{s}` cannot be compiled", .{name}, "what the C compiler says about it stands in front of this message");
        }
        Io.Dir.cwd().rename(made_list, Io.Dir.cwd(), list, reader.io) catch return error.NoCache;
        const object = try reader.objectFor(cache, list) orelse return error.NoCache;
        Io.Dir.cwd().rename(made, Io.Dir.cwd(), object, reader.io) catch return error.NoCache;
        return object;
    }

    /// The name of the object file for the content that all files have now. `list` names them, as the C compiler has written it down the last time: the
    /// file itself and every header. Null if it has never seen the file, or if one of them is gone.
    fn objectFor(reader: *Reader, cache: []const u8, list: []const u8) Error!?[]const u8 {
        const text = Io.Dir.cwd().readFileAlloc(reader.io, list, reader.arena, .unlimited) catch return null;
        var hash: Hash = .init(.{});
        hashPart(&hash, std.fs.path.basename(list));
        for (try filesIn(reader.arena, text)) |path| {
            const content = Io.Dir.cwd().readFileAlloc(reader.io, path, reader.arena, .unlimited) catch return null;
            hashPart(&hash, path);
            hashPart(&hash, content);
        }
        return try std.fmt.allocPrint(reader.arena, "{s}/{s}.o", .{ cache, &std.fmt.bytesToHex(hash.finalResult(), .lower) });
    }
};

/// Adds a text and its length, so that two texts side by side cannot look like two others.
fn hashPart(hash: *Hash, text: []const u8) void {
    hash.update(std.mem.asBytes(&@as(u64, text.len)));
    hash.update(text);
}

/// The files in a list in the form of `make`: `x.o: a.c \`, and more names in the lines behind it. A `\` stands in front of a blank or a `#` in a name, and a
/// `$` is written twice.
fn filesIn(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var name: std.ArrayList(u8) = .empty;
    var at = (std.mem.indexOf(u8, text, ": ") orelse return &.{}) + 2;
    while (at <= text.len) : (at += 1) {
        const byte = if (at < text.len) text[at] else '\n';
        const next = if (at + 1 < text.len) text[at + 1] else 0;
        const is_line = byte == '\\' and (next == '\n' or next == '\r');
        if (is_line or byte == ' ' or byte == '\n' or byte == '\r') {
            if (name.items.len > 0) try all.append(arena, try name.toOwnedSlice(arena));
        } else if (byte == '\\' and (next == ' ' or next == '#') or byte == '$' and next == '$') {
            at += 1;
            try name.append(arena, next);
        } else try name.append(arena, byte);
    }
    return all.items;
}

/// Finds what belongs to a program: for each of its files, the `link.conf` in its folder and in every folder above it, up to the main folder of the project, where
/// `project.json` lies. A source without a project has only its own folder.
pub fn find(arena: std.mem.Allocator, io: Io, sources: files.Sources, home: ?[]const u8, asan: bool, fault: *?Fault) Error!Found {
    var reader: Reader = .{ .arena = arena, .io = io, .home = home, .asan = asan, .fault = fault };
    for (sources.all) |source| try reader.above(source.folder);
    return .{ .files = reader.files.items, .libraries = reader.libraries.items };
}

test "the names in a list for `make`" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const all = try filesIn(arena.allocator(), "/tmp/x.o: /a/my\\ file.c \\\n  /a/b$$.h /usr/include/c.h\n");
    try std.testing.expectEqual(3, all.len);
    for ([_][]const u8{ "/a/my file.c", "/a/b$.h", "/usr/include/c.h" }, all) |wanted, found| try std.testing.expectEqualStrings(wanted, found);
}

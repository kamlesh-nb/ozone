//! For which systems and processors a part of a program is meant (X13, AB16 to AB18).
//!
//! The program is always built for the computer on which the compiler runs. `declarations.zig` asks this file which blocks at the top of a file
//! count, and every stage that goes through statements asks it for the blocks in a function. What does not count is never looked at.

const std = @import("std");
const builtin = @import("builtin");
const tree = @import("../syntax/tree.zig");

const Systems = enum { windows, linux, darwin, posix };
const Processors = enum { x86_64, aarch64 };

/// Whether a block counts here.
pub fn counts(one: tree.Target) bool {
    const is_named = for (one.names) |name| {
        if (isThisOne(one.word, name.text)) break true;
    } else false;
    return is_named != one.excluded;
}

/// The first name that is no system or no processor, or null if all are right (E0109).
pub fn unknown(one: tree.Target) ?tree.Name {
    for (one.names) |name| {
        const is_known = switch (one.word) {
            .os => std.meta.stringToEnum(Systems, name.text) != null,
            .arch => std.meta.stringToEnum(Processors, name.text) != null,
        };
        if (!is_known) return name;
    }
    return null;
}

/// What the message about an unknown one lists.
pub fn known(word: tree.Target.Word) []const u8 {
    return switch (word) {
        .os => "there are `windows`, `linux`, `darwin` for macOS, and `posix` for the last two",
        .arch => "there are `x86_64` for Intel and AMD, and `aarch64` for ARM",
    };
}

/// Whether a name in a `link.conf` means this computer. There, a system and a processor can both stand in the same place. Null if it is neither.
pub fn countsAlone(name: []const u8) ?bool {
    if (std.meta.stringToEnum(Systems, name) != null) return isThisOne(.os, name);
    if (std.meta.stringToEnum(Processors, name) != null) return isThisOne(.arch, name);
    return null;
}

fn isThisOne(word: tree.Target.Word, name: []const u8) bool {
    return switch (word) {
        .os => switch (std.meta.stringToEnum(Systems, name) orelse return false) {
            .windows => builtin.target.os.tag == .windows,
            .linux => builtin.target.os.tag == .linux,
            .darwin => builtin.target.os.tag == .macos,
            .posix => builtin.target.os.tag != .windows,
        },
        .arch => switch (std.meta.stringToEnum(Processors, name) orelse return false) {
            .x86_64 => builtin.target.cpu.arch == .x86_64,
            .aarch64 => builtin.target.cpu.arch == .aarch64,
        },
    };
}

test "every computer has exactly one of these systems and one of these processors" {
    const Case = struct { word: tree.Target.Word, names: []const []const u8 };
    for ([_]Case{ .{ .word = .os, .names = &.{ "windows", "linux", "darwin" } }, .{ .word = .os, .names = &.{ "windows", "posix" } }, .{ .word = .arch, .names = &.{ "x86_64", "aarch64" } } }) |case| {
        var found: usize = 0;
        for (case.names) |text| {
            const name: tree.Name = .{ .at = .{ .start = 0, .end = 0 }, .text = text };
            const with = counts(.{ .word = case.word, .excluded = false, .names = &.{name} });
            try std.testing.expect(with != counts(.{ .word = case.word, .excluded = true, .names = &.{name} }));
            if (with) found += 1;
        }
        try std.testing.expectEqual(1, found);
    }
}

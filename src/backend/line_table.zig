//! Reads the line table of an object file: which address in the machine code belongs to which line.
//!
//! LLVM writes this table for debuggers, in the form that DWARF 4 describes. `lines.zig` has given each call a number instead of its line, so the table
//! says where the machine code of each call lies. Nobody else can know that, since only the assembler decides it.

const std = @import("std");
const llvm = @import("llvm");

const Buffer = llvm.types.LLVMMemoryBufferRef;
const Iterator = ?*opaque {};

extern fn LLVMCreateBinary(buffer: Buffer, context: llvm.types.LLVMContextRef, message: *[*c]u8) Iterator;
extern fn LLVMDisposeBinary(binary: Iterator) void;
extern fn LLVMObjectFileCopySectionIterator(binary: Iterator) Iterator;
extern fn LLVMObjectFileIsSectionIteratorAtEnd(binary: Iterator, section: Iterator) c_int;
extern fn LLVMMoveToNextSection(section: Iterator) void;
extern fn LLVMDisposeSectionIterator(section: Iterator) void;
extern fn LLVMGetSectionName(section: Iterator) ?[*:0]const u8;
extern fn LLVMGetSectionContents(section: Iterator) ?[*]const u8;
extern fn LLVMGetSectionSize(section: Iterator) u64;
extern fn LLVMObjectFileCopySymbolIterator(binary: Iterator) Iterator;
extern fn LLVMObjectFileIsSymbolIteratorAtEnd(binary: Iterator, symbol: Iterator) c_int;
extern fn LLVMMoveToNextSymbol(symbol: Iterator) void;
extern fn LLVMDisposeSymbolIterator(symbol: Iterator) void;
extern fn LLVMGetSymbolName(symbol: Iterator) ?[*:0]const u8;
extern fn LLVMGetSymbolAddress(symbol: Iterator) u64;

pub const Table = struct {
    rows: []const Row,
    /// Where the function `main` begins, and where the code ends.
    main: u64,
    end: u64,
};

/// From this address on, the code belongs to this line. A 0 is no line.
pub const Row = struct { address: u64, line: u32 };

pub const Error = error{ OutOfMemory, NotWritten };

/// Reads the table from an object file that LLVM has just written.
pub fn read(arena: std.mem.Allocator, context: llvm.types.LLVMContextRef, buffer: Buffer) Error!Table {
    var message: [*c]u8 = null;
    const binary = LLVMCreateBinary(buffer, context, &message) orelse return error.NotWritten;
    defer LLVMDisposeBinary(binary);

    var main: ?u64 = null;
    const symbol = LLVMObjectFileCopySymbolIterator(binary);
    defer LLVMDisposeSymbolIterator(symbol);
    while (LLVMObjectFileIsSymbolIteratorAtEnd(binary, symbol) == 0) : (LLVMMoveToNextSymbol(symbol)) {
        const name = std.mem.span(LLVMGetSymbolName(symbol) orelse continue);
        if (std.mem.eql(u8, name, "main") or std.mem.eql(u8, name, "_main")) main = LLVMGetSymbolAddress(symbol);
    }
    const section = LLVMObjectFileCopySectionIterator(binary);
    defer LLVMDisposeSectionIterator(section);
    while (LLVMObjectFileIsSectionIteratorAtEnd(binary, section) == 0) : (LLVMMoveToNextSection(section)) {
        const name = std.mem.span(LLVMGetSectionName(section) orelse continue);
        if (!std.mem.eql(u8, name, "__debug_line") and !std.mem.eql(u8, name, ".debug_line")) continue;
        const bytes = (LLVMGetSectionContents(section) orelse continue)[0..LLVMGetSectionSize(section)];
        return rowsIn(arena, bytes, main orelse return error.NotWritten);
    }
    return error.NotWritten;
}

/// Runs the small program of which the table consists. Each of its instructions moves on to another address or line, or adds a row.
fn rowsIn(arena: std.mem.Allocator, bytes: []const u8, main: u64) Error!Table {
    var in: std.Io.Reader = .fixed(bytes);
    var rows: std.ArrayList(Row) = .empty;
    const end = steps(arena, &in, &rows) catch |reason| return if (reason == error.OutOfMemory) error.OutOfMemory else error.NotWritten;
    std.mem.sort(Row, rows.items, {}, isBefore);
    return .{ .rows = rows.items, .main = main, .end = end };
}

fn isBefore(_: void, a: Row, b: Row) bool {
    return a.address < b.address;
}

fn steps(arena: std.mem.Allocator, in: *std.Io.Reader, rows: *std.ArrayList(Row)) !u64 {
    // The head: the length of all, the version, the length of the rest of the head.
    _ = try in.takeInt(u32, .little);
    if (try in.takeInt(u16, .little) != 4) return error.NotWritten;
    const behind_head = try in.takeInt(u32, .little) + in.seek;
    const smallest: u64 = try in.takeByte();
    _ = try in.takeByte();
    _ = try in.takeByte();
    const line_base: i64 = try in.takeByteSigned();
    const line_range = try in.takeByte();
    const first_special = try in.takeByte();
    in.seek = behind_head;

    var end: u64 = 0;
    var address: u64 = 0;
    var line: i64 = 1;
    while (in.seek < in.end) {
        const code = try in.takeByte();
        if (code >= first_special) {
            const both = code - first_special;
            address += both / line_range * smallest;
            line += line_base + both % line_range;
            try rows.append(arena, .{ .address = address, .line = @intCast(line) });
            continue;
        }
        switch (code) {
            0 => {
                const length = try in.takeLeb128(u64);
                const behind = in.seek + length;
                switch (try in.takeByte()) {
                    1 => {
                        end = @max(end, address);
                        address = 0;
                        line = 1;
                    },
                    2 => address = try in.takeInt(u64, .little),
                    else => {},
                }
                in.seek = @intCast(behind);
            },
            1 => try rows.append(arena, .{ .address = address, .line = @intCast(line) }),
            2 => address += try in.takeLeb128(u64) * smallest,
            3 => line += try in.takeLeb128(i64),
            // The file, the column and the kind of the instruction set.
            4, 5, 12 => _ = try in.takeLeb128(u64),
            8 => address += (255 - first_special) / line_range * smallest,
            9 => address += try in.takeInt(u16, .little),
            else => {},
        }
    }
    return end;
}

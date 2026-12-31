//! The few functions that are in every program: what `console.log` prints, how numbers look, the trace of an exception, and the lines that a program
//! prints before it stops (V7k, R12, R16, P5).
//!
//! This file is no part of the compiler. `build.zig` makes an object file of it, `linker.zig` has its bytes, and adds them to each program. It uses only
//! the C library, and from the library of Zig only what finds the digits of a number, so that it stays small. The names of functions and the lines come from the table that
//! `lines.zig` writes for the program.

const std = @import("std");
const builtin = @import("builtin");
const digits = @import("digits.zig");
const decimal = @import("decimal.zig");

pub const panic = std.debug.no_panic;

extern "c" fn dprintf(file: c_int, format: [*:0]const u8, ...) c_int;
extern "c" fn backtrace(addresses: [*]usize, count: c_int) c_int;
extern "c" fn _exit(status: c_int) noreturn;

// ---- The table of the program ----

/// A line in a function. `lines.zig` writes these types as well, so both files have to agree.
const Place = extern struct { function: u32, line: u32 };
const Function = extern struct { name: [*:0]const u8, file: [*:0]const u8 };
/// The machine code from `from` on belongs to a call. `chain` is the position in `chains` of its places: its own, and then those of the calls that LLVM
/// has replaced by the function itself. A 0 ends them.
const Call = extern struct { from: i32, chain: u32 };

const Table = extern struct {
    functions: [*]const Function,
    places: [*]const Place,
    calls: [*]const Call,
    call_count: usize,
    chains: [*]const u32,
    /// All addresses in `calls` count from here.
    main: *const anyopaque,
    /// Where the code of the program ends.
    end: i64,
};

extern const ozone_table: Table;

const error_output = 2;
/// More lines than this help nobody, for example if a function calls itself without end.
const most_lines = 64;

/// Prints places below each other, with the names of the functions in one column.
fn print(places: []const u32) void {
    var width: usize = 0;
    for (places) |number| width = @max(width, widthAt(number));
    for (places) |number| {
        const place = ozone_table.places[number];
        const function = ozone_table.functions[place.function];
        const blanks: c_int = @intCast(width - widthAt(number) + 2);
        _ = dprintf(error_output, "    %s:%u%*s%s\n", function.file, place.line, blanks, "", function.name);
    }
}

fn widthAt(number: u32) usize {
    const place = ozone_table.places[number];
    const file = ozone_table.functions[place.function].file;
    var width: usize = 1;
    while (file[width - 1] != 0) width += 1;
    var rest = place.line;
    while (rest > 0) : (rest /= 10) width += 1;
    return width;
}

// ---- The trace of an exception ----

/// The last 32 places on the way of an exception (R15). `count` goes on beyond that.
const Trace = struct {
    /// How many traces there were when this one began, with itself. 0 is none.
    level: u32 = 0,
    count: u32 = 0,
    places: [32]u32 = @splat(0),

    /// Copies its places into their order, and gives how many there are.
    fn inOrder(trace: *const Trace, places: *[32]u32) u32 {
        const count = @min(trace.count, places.len);
        for (places[0..count], trace.count - count..) |*place, position| place.* = trace.places[position % places.len];
        return count;
    }
};

/// The traces of all exceptions that are on their way or in a `catch`, the newest one on top. A `catch` in a `catch` makes several, and so does an object
/// that catches something in its `deinit` while an exception ends it. If there are more than there is room for, the newest ones stay, and
/// somebody who comes back to an older one finds that its place has another level by now, and that nothing is left of it.
threadlocal var traces: [32]Trace = @splat(.{});
threadlocal var level: u32 = 0;

/// The place for the trace with this level, with nothing in it if it had to make room.
fn traceAt(wanted: u32) *Trace {
    const found = &traces[wanted % traces.len];
    if (found.level != wanted) found.* = .{ .level = wanted };
    return found;
}

/// A place joins the newest trace, or begins one. `Note` in `middle/steps.zig` has the meaning of `how`.
export fn ozone_note(place: u32, how: u32) void {
    if (how != 0) {
        const before = traceAt(level);
        level += 1;
        const new = traceAt(level);
        new.count = 0;
        if (how == 2) {
            new.count = before.count;
            new.places = before.places;
        }
    }
    const now = traceAt(level);
    now.places[now.count % now.places.len] = place;
    now.count +%= 1;
}

/// The newest trace goes away, or the one beneath it.
export fn ozone_end_trace(is_beneath: u32) void {
    if (is_beneath != 0) {
        const newest = traceAt(level).*;
        const beneath = &traces[(level - 1) % traces.len];
        beneath.* = newest;
        beneath.level = level - 1;
    }
    level -= 1;
}

/// Writes the newest trace as a text, in the form that `print` has, and gives the number of its bytes. Without an address, it only counts them.
export fn ozone_trace(to: ?[*]u8) u32 {
    if (level == 0) return 0;
    var places: [32]u32 = undefined;
    const count = traceAt(level).inOrder(&places);
    var width: usize = 0;
    for (places[0..count]) |number| width = @max(width, widthAt(number));
    var out: Writer = .{ .to = to };
    for (places[0..count], 0..) |number, position| {
        const place = ozone_table.places[number];
        const function = ozone_table.functions[place.function];
        if (position > 0) out.byte('\n');
        out.blanks(4);
        out.text(function.file);
        out.byte(':');
        out.number(place.line);
        out.blanks(width - widthAt(number) + 2);
        out.text(function.name);
    }
    return @intCast(out.count);
}

const Writer = struct {
    to: ?[*]u8,
    count: usize = 0,

    fn byte(out: *Writer, one: u8) void {
        if (out.to) |to| to[out.count] = one;
        out.count += 1;
    }

    fn blanks(out: *Writer, count: usize) void {
        for (0..count) |_| out.byte(' ');
    }

    fn text(out: *Writer, all: [*:0]const u8) void {
        var position: usize = 0;
        while (all[position] != 0) : (position += 1) out.byte(all[position]);
    }

    fn number(out: *Writer, value: u32) void {
        var all: [digits.room]u8 = undefined;
        for (all[0..digits.whole(&all, value, false)]) |one| out.byte(one);
    }
};

/// Prints the exception that `main` has given, with its trace.
export fn ozone_failed(name: [*:0]const u8, message: [*]const u8, length: usize) void {
    ozone_flush();
    _ = dprintf(error_output, "%s: %.*s\n", name, @as(c_int, @intCast(length)), message);
    var places: [32]u32 = undefined;
    print(places[0..traceAt(level).inOrder(&places)]);
}

// ---- Printing ----

const File = opaque {};
const output = @extern(**File, .{ .name = if (builtin.target.os.tag == .macos) "__stdoutp" else "stdout" });
extern "c" fn fwrite(from: [*]const u8, size: usize, count: usize, file: *File) usize;
extern "c" fn fflush(file: *File) c_int;
extern "c" fn flockfile(file: *File) void;
extern "c" fn ftrylockfile(file: *File) c_int;
extern "c" fn funlockfile(file: *File) void;

/// A text without the sign in its length.
const Text = extern struct { bytes: [*]const u8, count: usize };

/// Prints a line. The C library collects what goes into a file or to another program, and writes at once in a terminal, which is what V7k wants. The lines
/// of C functions that print with `puts` or `printf` also stay in their place in this way.
export fn ozone_print(parts: [*]const Text, count: usize) void {
    var line: [512]u8 = undefined;
    var length: usize = 0;
    for (parts[0..count]) |part| length += part.count;
    if (length < line.len) {
        var at: usize = 0;
        for (parts[0..count]) |part| {
            @memcpy(line[at..][0..part.count], part.bytes);
            at += part.count;
        }
        line[at] = '\n';
        _ = fwrite(&line, 1, at + 1, output.*);
        return;
    }
    // Another thread must not get into the middle of a long line.
    flockfile(output.*);
    for (parts[0..count]) |part| _ = fwrite(part.bytes, 1, part.count, output.*);
    _ = fwrite("\n", 1, 1, output.*);
    funlockfile(output.*);
}

/// Writes out what is still collected, before the program stops. If another thread is printing just now, the program does not wait for it.
export fn ozone_flush() void {
    if (ftrylockfile(output.*) != 0) return;
    _ = fflush(output.*);
    funlockfile(output.*);
}

/// Write a number to `out`, and give its length.
export fn ozone_show_long(out: *[digits.room]u8, value: i64) usize {
    return digits.whole(out, @abs(value), value < 0);
}

export fn ozone_show_ulong(out: *[digits.room]u8, value: u64) usize {
    return digits.whole(out, value, false);
}

export fn ozone_show_float(out: *[digits.room]u8, value: f32) usize {
    return digits.real(f32, out, value);
}

export fn ozone_show_double(out: *[digits.room]u8, value: f64) usize {
    return digits.real(f64, out, value);
}

export fn ozone_show_decimal(out: *[digits.room]u8, value: decimal.Decimal) usize {
    return decimal.show(out, value);
}

// ---- Decimals ----

/// What `decimal_code.zig` does not do in a few instructions. Each function gives 0 if the result does not fit.
fn give(out: *decimal.Decimal, found: ?decimal.Decimal) u32 {
    out.* = found orelse return 0;
    return 1;
}

export fn ozone_decimal_add(out: *decimal.Decimal, a: decimal.Decimal, b: decimal.Decimal) u32 {
    return give(out, decimal.add(a, b));
}

export fn ozone_decimal_subtract(out: *decimal.Decimal, a: decimal.Decimal, b: decimal.Decimal) u32 {
    return give(out, decimal.subtract(a, b));
}

export fn ozone_decimal_multiply(out: *decimal.Decimal, a: decimal.Decimal, b: decimal.Decimal) u32 {
    return give(out, decimal.multiply(a, b));
}

export fn ozone_decimal_divide(out: *decimal.Decimal, a: decimal.Decimal, b: decimal.Decimal) u32 {
    return give(out, decimal.divide(a, b));
}

export fn ozone_decimal_remainder(out: *decimal.Decimal, a: decimal.Decimal, b: decimal.Decimal) u32 {
    return give(out, decimal.remainder(a, b));
}

export fn ozone_decimal_round(out: *decimal.Decimal, value: decimal.Decimal, places: u32) void {
    out.* = decimal.round(value, places);
}

export fn ozone_decimal_hash(value: decimal.Decimal) u64 {
    return decimal.hash(value);
}

export fn ozone_decimal_order(a: decimal.Decimal, b: decimal.Decimal) i32 {
    return decimal.difference(a, b);
}

export fn ozone_decimal_whole(value: decimal.Decimal) i128 {
    return decimal.whole(value);
}

export fn ozone_decimal_to_double(value: decimal.Decimal) f64 {
    return decimal.real(f64, value);
}

export fn ozone_decimal_to_float(value: decimal.Decimal) f32 {
    return decimal.real(f32, value);
}

export fn ozone_decimal_from_double(out: *decimal.Decimal, value: f64) u32 {
    return give(out, decimal.fromReal(f64, value));
}

export fn ozone_decimal_from_float(out: *decimal.Decimal, value: f32) u32 {
    return give(out, decimal.fromReal(f32, value));
}

/// A number for the message of a program that stops, with a 0 behind it. There is room for two of them.
threadlocal var messages: [2][digits.room + 1]u8 = undefined;

export fn ozone_decimal_text(value: decimal.Decimal, position: u32) [*]const u8 {
    const out = &messages[position];
    out[decimal.show(out[0..digits.room], value)] = 0;
    return out;
}

// ---- Texts ----

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn realloc(from: *anyopaque, size: usize) ?*anyopaque;

extern "c" fn calloc(count: usize, size: usize) ?*anyopaque;

/// Memory for a buffer in which every byte is 0.
export fn ozone_zeros(count: usize) *anyopaque {
    return calloc(1, count) orelse ozone_no_memory();
}

/// More memory for a buffer, with the bytes that it has so far. With a `room` of 0, there is none yet, and `from` means nothing.
export fn ozone_resize(from: *anyopaque, room: usize, wanted: usize) *anyopaque {
    return (if (room == 0) malloc(wanted) else realloc(from, wanted)) orelse ozone_no_memory();
}

/// Stops a program that gets no memory for a text.
export fn ozone_no_memory() noreturn {
    ozone_flush();
    _ = dprintf(error_output, "no memory left\n");
    ozone_stop();
}

// ---- The call stack ----

/// The places in the source that belong to the calls which have led somewhere, the last one first.
const Way = struct {
    places: [most_lines]u32 = undefined,
    count: usize = 0,
    has_more: bool = false,

    /// Adds the places of a call by the address to which it comes back.
    fn add(way: *Way, address: usize) void {
        var chain = chainAt(address) orelse return;
        while (ozone_table.chains[chain] != 0) : (chain += 1) {
            if (way.count == way.places.len) {
                way.has_more = true;
                return;
            }
            way.places[way.count] = ozone_table.chains[chain];
            way.count += 1;
        }
    }

    /// The way to whoever asks for it.
    fn here(way: *Way) void {
        var addresses: [1024]usize = undefined;
        const count: usize = @intCast(backtrace(&addresses, addresses.len));
        for (addresses[0..count]) |address| way.add(address);
        if (count == addresses.len) way.has_more = true;
    }

    /// Writes the last line of the program itself in front of a message. What has happened inside of the library is no help for whoever reads it.
    fn begin(way: *const Way) void {
        for (way.places[0..way.count]) |number| {
            const place = ozone_table.places[number];
            const file = ozone_table.functions[place.function].file;
            if (std.mem.startsWith(u8, std.mem.span(file), "std/")) continue;
            _ = dprintf(error_output, "%s:%u: ", file, place.line);
            return;
        }
    }

    /// Prints the call stack and ends the program. It is `_exit` and not `exit`, because nothing of the program may run any more.
    fn end(way: *const Way) noreturn {
        print(way.places[0..way.count]);
        if (way.has_more) _ = dprintf(error_output, "    ..\n");
        _exit(1);
    }
};

/// Ends the program with the call stack, behind the message that it has written itself.
export fn ozone_stop() noreturn {
    var way: Way = .{};
    way.here();
    way.end();
}

/// Ends the program with a message of the library, such as that of `slice` about a wrong position (V7s).
export fn ozone_fail(message: [*]const u8, length: usize) noreturn {
    ozone_flush();
    var way: Way = .{};
    way.here();
    way.begin();
    _ = dprintf(error_output, "%.*s\n", @as(c_int, @intCast(length)), message);
    way.end();
}

// ---- A full stack ----

/// How far below the end of the stack a function can reach with its first access.
const reach = 64 * 1024;

/// The stack on which the message is made, since the usual one has no room left by then.
var second_stack: [64 * 1024]u8 align(16) = undefined;

/// An address in the first function of the program. The stack goes from there to lower addresses.
var bottom: usize = 0;

/// Runs in front of `main`. When functions call each other too deeply (P5a), the system interrupts the program, because nothing is behind the end of the
/// stack. So no call has to look how much room there is, and this costs two calls of the system in the whole program.
export fn ozone_begin() void {
    bottom = @frameAddress();
    const second: std.c.stack_t = .{ .sp = &second_stack, .flags = 0, .size = second_stack.len };
    if (std.c.sigaltstack(&second, null) != 0) return;
    const action: std.c.Sigaction = .{ .handler = .{ .sigaction = interrupted }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = std.c.SA.SIGINFO | std.c.SA.ONSTACK };
    // The systems do not agree which of the two it is.
    for ([_]std.c.SIG{ .SEGV, .BUS }) |signal| _ = std.c.sigaction(signal, &action, null);
}

/// The system comes here when the program has used an address where nothing is.
fn interrupted(signal: std.c.SIG, info: *const std.c.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    const address = @intFromPtr(if (builtin.target.os.tag == .macos) info.addr else info.fields.sigfault.addr);
    const state = std.debug.cpu_context.fromPosixSignalContext(context);
    if (state) |registers| {
        const top: usize = switch (builtin.target.cpu.arch) {
            .aarch64 => registers.sp,
            .x86_64 => registers.gprs.get(.rsp),
            else => @compileError("the name of the register is missing here"),
        };
        // Everything between the two belongs to the stack, so if something is missing there, it is full.
        if (address >= top -| reach and address < bottom) {
            ozone_flush();
            var way: Way = .{};
            // `backtrace` only knows the usual stack. Each function has the address of the frame in front of it at the beginning of its own, and behind
            // that the address to which it comes back.
            var frame: usize = registers.getFp();
            while (frame >= top and frame < bottom and frame % 8 == 0 and !way.has_more) {
                const pair: *const [2]usize = @ptrFromInt(frame);
                way.add(pair[1]);
                if (pair[0] <= frame) break;
                frame = pair[0];
            }
            way.begin();
            _ = dprintf(error_output, "functions call each other too deeply\n");
            way.end();
        }
    }
    // Something else is wrong, perhaps in C code. The program ends as it would without us, as soon as this function has come back.
    const usual: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
    _ = std.c.sigaction(signal, &usual, null);
    _ = std.c.raise(signal);
}

/// The places of the call that comes back to this address. Null if the address is not in the code of the program.
fn chainAt(address: usize) ?u32 {
    if (ozone_table.call_count == 0) return null;
    // The address is that of the instruction behind the call, which can belong to something else already.
    const from = @as(i64, @bitCast(address -% @intFromPtr(ozone_table.main))) - 1;
    if (from < ozone_table.calls[0].from or from >= ozone_table.end) return null;
    var low: usize = 0;
    var high = ozone_table.call_count;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (ozone_table.calls[middle].from <= from) low = middle else high = middle;
    }
    return ozone_table.calls[low].chain;
}

//! Bytes that are no text: files, data from the network, keys, images.
//!
//! ```ozone
//! import { Buffer } from std.buffer;
//!
//! fn main(): void {
//!     let b = Buffer.fromString("héllo");
//!     b.push('!');
//!     console.log(`${b.length} ${b.at(0)} ${b.toString()}`);      // prints: 7 104 héllo!
//! }
//! ```
//!
//! A `Buffer` grows as needed. It is an object like every other one: `let c = b;` is the same buffer, and `b.copy()` another one.
//! A position outside of it stops the program, except in `get`, which gives `undefined`.

extern("ozone") fn blank(count: int): string;
extern("ozone") fn address(text: string): ptr;
extern("ozone") fn ahead(p: ptr, count: long): ptr;
extern("ozone") fn load(p: ptr, position: long): byte;
/// Eight bytes at once, in any order.
extern("ozone") fn loadLong(p: ptr, position: long): ulong;
extern("ozone") fn store(p: ptr, position: long, value: byte): void;
extern("ozone") fn copy(to: ptr, from: ptr, count: long): void;
extern("ozone") fn move(to: ptr, from: ptr, count: long): void;
extern("ozone") fn fill(to: ptr, value: byte, count: long): void;
extern("ozone") fn same(a: ptr, b: ptr, count: long): bool;
extern("ozone") fn find(p: ptr, value: byte, count: long): long;
/// Memory with this many bytes, more than 0, that are all 0.
extern("ozone") fn zeros(count: long): ptr;
extern("ozone") fn resize(p: ptr, room: long, wanted: long): ptr;
extern("ozone") fn release(p: ptr, room: long): void;
extern("ozone") fn showLong(to: ptr, value: long): long;
extern("ozone") fn showDouble(to: ptr, value: double): long;
extern("ozone") fn stop(message: string): void;

const LONGEST: long = 2147483647;
/// Every number has room in this many bytes.
const DIGITS: int = 40;
/// The highest bit of each of eight bytes. ASCII never has it.
const HIGH_BITS: ulong = 9259542123273814144;
const HEX = "0123456789abcdef";
const BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const BASE64_URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

pub struct Buffer {
    /// The number of bytes. Only the functions below change it.
    readonly length: int,
    /// Where they lie. There is no memory as long as `room` is 0.
    readonly data: ptr,
    /// How many bytes fit before more memory is needed.
    readonly room: int,

    /// An empty buffer. It takes no memory until something is added.
    init() {
        self.length = 0;
        self.data = address("");
        self.room = 0;
    }

    deinit() { release(self.data, self.room); }

    /// `size` bytes that are 0.
    pub fn zeros(size: int): Buffer {
        if (size < 0) { stop(`a buffer cannot have ${size} bytes`); }
        let b = Buffer();
        if (size == 0) { return b; }
        // The system has memory ready that is already 0, so a large buffer costs nothing until it is used.
        b.data = zeros(size);
        b.room = size;
        b.length = size;
        return b;
    }

    /// The bytes of a text.
    pub fn fromString(text: string): Buffer {
        let b = Buffer();
        b.appendString(text);
        return b;
    }

    /// The `count` bytes at an address.
    pub fn fromPtr(p: ptr, count: int): Buffer {
        let b = Buffer();
        b.appendPtr(p, count);
        return b;
    }

    /// The bytes that are written as hexadecimal digits, in upper or lower case, or `undefined`.
    pub fn fromHex(text: string): ?Buffer {
        if (text.length % 2 != 0) { return undefined; }
        let b = Buffer();
        b.reserve(text.length / 2);
        for (i in 0..text.length / 2) {
            let high = hexDigit(text[i * 2]);
            let low = hexDigit(text[i * 2 + 1]);
            if (high > 15 || low > 15) { return undefined; }
            b.push(high << 4 | low);
        }
        return b;
    }

    /// The bytes that are written as Base64, or `undefined`. It takes the usual letters and those for URLs. The `=` at the end can be missing.
    pub fn fromBase64(text: string): ?Buffer {
        let end = text.length;
        while (end > 0 && text.length - end < 2 && text[end - 1] == '=') { end -= 1; }
        if (end % 4 == 1 || end < text.length && text.length % 4 != 0) { return undefined; }
        let b = Buffer();
        b.reserve(end / 4 * 3 + 3);
        let bits: uint = 0;
        let count = 0;
        for (i in 0..end) {
            let value = base64Digit(text[i]);
            if (value > 63) { return undefined; }
            bits = (bits << 6 | value) & 65535;
            count += 6;
            if (count >= 8) {
                count -= 8;
                b.push((bits >> count) as byte);
            }
        }
        // Bits that belong to no byte have to be 0, as otherwise two texts would mean the same.
        if ((bits & ((1 as uint << count) - 1)) != 0) { return undefined; }
        return b;
    }

    pub fn isEmpty(self: Buffer): bool { return self.length == 0; }

    /// How many bytes fit before the buffer has to grow.
    pub fn capacity(self: Buffer): int { return self.room; }

    /// The address of the first byte, for C functions. It changes when the buffer grows, and is only valid as long as the buffer is there.
    pub fn raw(self: Buffer): ptr { return self.data; }

    /// Stops the program unless `count` bytes begin at `position`.
    fn check(self: Buffer, position: int, count: int): void {
        if (position < 0 || position > self.length - count) { stop(`the position ${position} is outside of a buffer with ${self.length} bytes`); }
    }

    /// Stops the program unless `start` up to `end` is a part of the buffer. It is for code that reads by the address afterwards.
    pub fn checkRange(self: Buffer, start: int, end: int): void {
        if (start < 0 || start > self.length) { stop(`the position ${start} is outside of a buffer with ${self.length} bytes`); }
        if (end < 0 || end > self.length) { stop(`the position ${end} is outside of a buffer with ${self.length} bytes`); }
        if (end < start) { stop(`the end ${end} is in front of the start ${start}`); }
    }

    /// The byte at a position.
    pub fn at(self: Buffer, position: int): byte {
        self.check(position, 1);
        return load(self.data, position);
    }

    /// The same, or `undefined` if there is none.
    pub fn get(self: Buffer, position: int): ?byte {
        if (position < 0 || position >= self.length) { return undefined; }
        return load(self.data, position);
    }

    pub fn set(self: Buffer, position: int, value: byte): void {
        self.check(position, 1);
        store(self.data, position, value);
    }

    // ---- Size ----

    /// Makes room for this many bytes in total.
    pub fn reserve(self: Buffer, capacity: int): void {
        if (capacity <= self.room) { return; }
        self.data = resize(self.data, self.room, capacity);
        self.room = capacity;
    }

    /// Makes room for `count` more bytes.
    fn grow(self: Buffer, count: int): void {
        if (count < 0) { stop(`a buffer cannot get ${count} more bytes`); }
        let need = self.length as long + count;
        if (need <= self.room) { return; }
        if (need > LONGEST) { stop(`a buffer of ${need} bytes is too long`); }
        let next = self.room as long * 2;
        if (next < 16) { next = 16; }
        if (next < need) { next = need; }
        if (next > LONGEST) { next = LONGEST; }
        self.reserve(next as int);
    }

    /// The address of the room for `count` more bytes. Whoever has written something there calls `written`.
    pub fn space(self: Buffer, count: int): ptr {
        self.grow(count);
        return ahead(self.data, self.length);
    }

    /// Adds the first `count` bytes of `space`.
    pub fn written(self: Buffer, count: int): void {
        if (count < 0 || count > self.room - self.length) { stop(`${count} bytes are more than there was space for`); }
        self.length += count;
    }

    /// Cuts bytes off at the end, or adds some there that are 0.
    pub fn resize(self: Buffer, size: int): void {
        if (size < 0) { stop(`a buffer cannot have ${size} bytes`); }
        if (size > self.length) {
            let more = size - self.length;
            fill(self.space(more), 0, more);
        }
        self.length = size;
    }

    /// Removes all bytes and keeps the memory for new ones.
    pub fn clear(self: Buffer): void { self.length = 0; }

    /// Removes the first `count` bytes, or all if there are fewer.
    pub fn removeFirst(self: Buffer, count: int): void {
        if (count <= 0) { return; }
        if (count >= self.length) {
            self.length = 0;
            return;
        }
        move(self.data, ahead(self.data, count), self.length - count);
        self.length -= count;
    }

    // ---- Adding ----

    /// Adds one byte.
    pub fn push(self: Buffer, value: byte): void {
        if (self.length == self.room) { self.grow(1); }
        store(self.data, self.length, value);
        self.length += 1;
    }

    /// Adds the character with this number in Unicode.
    pub fn pushCharacter(self: Buffer, code: int): void {
        if (code < 0 || code > 1114111 || code >= 55296 && code < 57344) { stop(`${code} is no character of Unicode`); }
        let c = code as uint;
        if (c < 128) { return self.push(c as byte); }
        if (c < 2048) {
            self.push((c >> 6 | 192) as byte);
        } else {
            if (c < 65536) {
                self.push((c >> 12 | 224) as byte);
            } else {
                self.push((c >> 18 | 240) as byte);
                self.push((c >> 12 & 63 | 128) as byte);
            }
            self.push((c >> 6 & 63 | 128) as byte);
        }
        self.push((c & 63 | 128) as byte);
    }

    /// Adds the bytes of another buffer, which can also be the same one.
    pub fn append(self: Buffer, other: Buffer): void {
        let count = other.length;
        let to = self.space(count);
        copy(to, other.data, count);
        self.length += count;
    }

    /// Adds the bytes of a text.
    pub fn appendString(self: Buffer, text: string): void {
        copy(self.space(text.length), address(text), text.length);
        self.length += text.length;
    }

    /// Adds the digits of a number.
    pub fn appendNumber(self: Buffer, value: long): void {
        self.length += showLong(self.space(DIGITS), value) as int;
    }

    /// Adds the shortest text that means the same number, such as `0.1` or `1e300`.
    pub fn appendDouble(self: Buffer, value: double): void {
        self.length += showDouble(self.space(DIGITS), value) as int;
    }

    /// Adds the `count` bytes at an address, which must not lie in this buffer.
    pub fn appendPtr(self: Buffer, p: ptr, count: int): void {
        copy(self.space(count), p, count);
        self.length += count;
    }

    /// Adds `count` bytes that begin `distance` bytes in front of the end. With a distance of 1, the last byte is repeated.
    pub fn repeat(self: Buffer, distance: int, count: int): void {
        if (distance < 1 || distance > self.length) { stop(`the distance ${distance} does not lead into a buffer with ${self.length} bytes`); }
        let to = self.space(count);
        let from = ahead(to, -distance);
        if (distance >= count) {
            copy(to, from, count);
        } else {
            for (i in 0..count) { store(to, i, load(from, i)); }
        }
        self.length += count;
    }

    // ---- Numbers, with the high byte first as in protocols of the network, or with `Le` the low one ----

    fn read(self: Buffer, position: int, count: int, isLowFirst: bool): ulong {
        self.check(position, count);
        let value: ulong = 0;
        for (i in 0..count) {
            let from = if (isLowFirst) position + count - 1 - i else position + i;
            value = value << 8 | load(self.data, from);
        }
        return value;
    }

    fn add(self: Buffer, value: ulong, count: int, isLowFirst: bool): void {
        let to = self.space(count);
        for (i in 0..count) {
            let shift = if (isLowFirst) i * 8 else (count - 1 - i) * 8;
            store(to, i, (value >> shift) as byte);
        }
        self.length += count;
    }

    pub fn readU16(self: Buffer, position: int): ushort { return self.read(position, 2, false) as ushort; }
    pub fn readU32(self: Buffer, position: int): uint { return self.read(position, 4, false) as uint; }
    pub fn readI64(self: Buffer, position: int): long { return signed(self.read(position, 8, false)); }
    pub fn readU16Le(self: Buffer, position: int): ushort { return self.read(position, 2, true) as ushort; }
    pub fn readU32Le(self: Buffer, position: int): uint { return self.read(position, 4, true) as uint; }
    pub fn readI64Le(self: Buffer, position: int): long { return signed(self.read(position, 8, true)); }

    pub fn appendU16(self: Buffer, value: ushort): void { self.add(value, 2, false); }
    pub fn appendU32(self: Buffer, value: uint): void { self.add(value, 4, false); }
    pub fn appendI64(self: Buffer, value: long): void { self.add(value as ulong, 8, false); }
    pub fn appendU16Le(self: Buffer, value: ushort): void { self.add(value, 2, true); }
    pub fn appendU32Le(self: Buffer, value: uint): void { self.add(value, 4, true); }
    pub fn appendI64Le(self: Buffer, value: long): void { self.add(value as ulong, 8, true); }

    // ---- Parts and searching ----

    /// Another buffer with the same bytes.
    pub fn copy(self: Buffer): Buffer { return Buffer.fromPtr(self.data, self.length); }

    /// A new buffer with the bytes from `start` up to, but not including, `end`.
    pub fn slice(self: Buffer, start: int, end: int): Buffer {
        self.checkRange(start, end);
        return Buffer.fromPtr(ahead(self.data, start), end - start);
    }

    /// Whether both have the same bytes.
    pub fn equals(self: Buffer, other: Buffer): bool { return self.length == other.length && self.matches(other, 0); }

    pub fn startsWith(self: Buffer, other: Buffer): bool { return self.matches(other, 0); }

    /// Where `other` is found first at `start` or behind it, or `undefined`.
    pub fn indexOf(self: Buffer, other: Buffer, start: int = 0): ?int {
        let from = if (start < 0) 0 else start;
        while (from <= self.length - other.length) {
            if (self.matches(other, from)) { return from; }
            from += 1;
        }
        return undefined;
    }

    /// Where a byte is found first at `start` or behind it, or `undefined`.
    pub fn indexOfByte(self: Buffer, value: byte, start: int = 0): ?int {
        let from = if (start < 0) 0 else start;
        if (from >= self.length) { return undefined; }
        let found = find(ahead(self.data, from), value, self.length - from);
        if (found < 0) { return undefined; }
        return from + found as int;
    }

    fn matches(self: Buffer, other: Buffer, position: int): bool {
        return other.length <= self.length - position && same(ahead(self.data, position), other.data, other.length);
    }

    /// Whether the bytes of a text stand at a position.
    pub fn holds(self: Buffer, position: int, text: string): bool {
        return position >= 0 && text.length <= self.length - position && same(ahead(self.data, position), address(text), text.length);
    }

    // ---- Texts ----

    /// Whether the bytes are valid UTF-8.
    pub fn isUtf8(self: Buffer): bool { return self.validEnd(0, self.length) == self.length; }

    /// The same for the bytes from `start` up to, but not including, `end`.
    pub fn isUtf8Part(self: Buffer, start: int, end: int): bool {
        self.checkRange(start, end);
        return self.validEnd(start, end) == end;
    }

    /// Where the first byte is that is no valid UTF-8, or `end`.
    fn validEnd(self: Buffer, start: int, end: int): int {
        let i = start;
        while (i < end) {
            i = passAscii(self.data, i, end);
            if (i == end) { break; }
            let size = self.charSize(i);
            if (size < 0 || size > end - i) { return i; }
            i += size;
        }
        return i;
    }

    /// The bytes from `start` up to, but not including, `end` as a text, in the same way as `toString`.
    pub fn text(self: Buffer, start: int, end: int): string {
        self.checkRange(start, end);
        if (self.validEnd(start, end) == end) { return textAt(ahead(self.data, start), end - start); }
        return self.slice(start, end).toString();
    }

    /// The bytes as a text. What is no valid UTF-8 becomes the character U+FFFD, as in a browser. `isUtf8` tells whether that is needed.
    pub fn toString(self: Buffer): string {
        let valid = self.validEnd(0, self.length);
        if (valid == self.length) { return textAt(self.data, self.length); }
        let out = Buffer();
        out.reserve(self.length);
        out.appendPtr(self.data, valid);
        let i = valid;
        while (i < self.length) {
            let size = self.charSize(i);
            if (size > 0) {
                out.appendPtr(ahead(self.data, i), size);
                i += size;
            } else {
                out.pushCharacter(65533);
                i -= size;
            }
        }
        return textAt(out.data, out.length);
    }

    /// The size of the character at a position. If there is no valid one, it is the number of bytes to pass over, below 0.
    fn charSize(self: Buffer, position: int): int {
        let first = load(self.data, position);
        if (first < 128) { return 1; }
        if (first < 194 || first > 244) { return -1; }
        let size = if (first < 224) 2 else if (first < 240) 3 else 4;
        // Behind some first bytes, the second one has narrower limits: no form that is longer than needed, no half of a pair, and nothing above U+10FFFF.
        let low: byte = if (first == 224) 160 else if (first == 240) 144 else 128;
        let high: byte = if (first == 237) 159 else if (first == 244) 143 else 191;
        for (i in 1..size) {
            if (position + i >= self.length) { return -i; }
            let next = load(self.data, position + i);
            if (next < low || next > high) { return -i; }
            low = 128;
            high = 191;
        }
        return size;
    }

    /// Two hexadecimal digits for each byte, in lower case.
    pub fn toHex(self: Buffer): string { return self.hexPart(0, self.length); }

    /// The same for the bytes from `start` up to, but not including, `end`.
    pub fn hexPart(self: Buffer, start: int, end: int): string {
        self.checkRange(start, end);
        let count = end - start;
        if (count > LONGEST / 2) { stop(`a text of ${count as long * 2} bytes is too long`); }
        let out = blank(count * 2);
        let to = address(out);
        for (i in 0..count) {
            let value = load(self.data, start + i);
            store(to, i as long * 2, HEX[value >> 4]);
            store(to, i as long * 2 + 1, HEX[value & 15]);
        }
        return out;
    }

    /// Base64 with `=` at the end.
    pub fn toBase64(self: Buffer): string { return self.encode(BASE64, true); }

    /// Base64 for URLs and tokens, with `-` and `_` in place of `+` and `/`, and without `=`.
    pub fn toBase64Url(self: Buffer): string { return self.encode(BASE64_URL, false); }

    fn encode(self: Buffer, letters: string, isFilled: bool): string {
        let size = (self.length as long + 2) / 3 * 4;
        if (size > LONGEST) { stop(`a text of ${size} bytes is too long`); }
        // One and two bytes at the end need only two and three letters.
        let rest = self.length % 3;
        let out = blank(size as int - (if (isFilled || rest == 0) 0 else 3 - rest));
        let to = address(out);
        let at: long = 0;
        let i = 0;
        while (i < self.length) {
            let left = self.length - i;
            let bits = load(self.data, i) as uint << 16;
            if (left > 1) { bits |= load(self.data, i + 1) as uint << 8; }
            if (left > 2) { bits |= load(self.data, i + 2); }
            store(to, at, letters[bits >> 18]);
            store(to, at + 1, letters[bits >> 12 & 63]);
            if (left > 1) { store(to, at + 2, letters[bits >> 6 & 63]); } else if (isFilled) { store(to, at + 2, '='); }
            if (left > 2) { store(to, at + 3, letters[bits & 63]); } else if (isFilled) { store(to, at + 3, '='); }
            at += 4;
            i += if (left > 3) 3 else left;
        }
        return out;
    }
}

/// The first position from `start` on, up to `end`, where eight bytes are not all ASCII or no eight are left.
fn passAscii(p: ptr, start: int, end: int): int {
    let i: long = start;
    let last = end as long - 8;
    while (i <= last && (loadLong(p, i) & HIGH_BITS) == 0) { i += 8; }
    return i as int;
}

fn textAt(p: ptr, count: int): string {
    let out = blank(count);
    copy(address(out), p, count);
    return out;
}

/// The same bits as a number with a sign.
fn signed(value: ulong): long {
    if (value <= 9223372036854775807) { return value as long; }
    return -((~value) as long) - 1;
}

/// The value of a digit, or more than 15.
fn hexDigit(c: byte): byte {
    if (c >= '0' && c <= '9') { return c - '0'; }
    let small = c | 32;
    return if (small >= 'a' && small <= 'f') small - 'a' + 10 else 255;
}

/// The value of a letter, or more than 63.
fn base64Digit(c: byte): byte {
    if (c >= 'A' && c <= 'Z') { return c - 'A'; }
    if (c >= 'a' && c <= 'z') { return c - 'a' + 26; }
    if (c >= '0' && c <= '9') { return c - '0' + 52; }
    if (c == '+' || c == '-') { return 62; }
    return if (c == '/' || c == '_') 63 else 255;
}

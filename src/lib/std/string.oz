//! The functions of a text.
//!
//! ```ozone
//! fn main(): void {
//!     let name = "  Ada Lovelace ".trim();
//!     if (name.startsWith("Ada")) { console.log(name.toUpperCase()); }    // prints: ADA LOVELACE
//! }
//! ```
//!
//! Every program knows this module without an import. A function with a `self` is called on a text, and all others begin with `string.`.
//! None of them changes a text, so what they give is a new one.
//!
//! A text is UTF-8. Lengths and positions count bytes, so `"é".length` is 2, and `charCount` counts characters. A position that `indexOf`
//! finds always lies between two characters. Upper and lower case, digits and blanks mean those of ASCII.

// What the compiler replaces by a few instructions. The address of a text can only be used as long as the text is used behind it.
extern("ozone") fn blank(count: int): string;
extern("ozone") fn address(text: string): ptr;
extern("ozone") fn ahead(p: ptr, count: long): ptr;
extern("ozone") fn load(p: ptr, position: long): byte;
extern("ozone") fn store(p: ptr, position: long, value: byte): void;
extern("ozone") fn copy(to: ptr, from: ptr, count: long): void;
extern("ozone") fn same(a: ptr, b: ptr, count: long): bool;
extern("ozone") fn find(p: ptr, value: byte, count: long): long;
extern("ozone") fn stop(message: string): void;

extern("c") fn strtod(text: string, end: ?ptr): double;

const LONGEST: long = 2147483647;
const LONG_MIN: long = -9223372036854775808;
const LONG_MAX: long = 9223372036854775807;
/// With more than this, another digit does not fit into a `long`. With this or less, it always fits into a `ulong`.
const MOST_TENS: ulong = 922337203685477580;

// ---- Parts ----

/// Whether the text has no bytes.
pub fn isEmpty(self: string): bool { return self.length == 0; }

/// Whether the text is empty or has only blanks.
pub fn isBlank(self: string): bool { return skipBlanks(self) == self.length; }

/// The number of characters, which are the code points of Unicode.
pub fn charCount(self: string): int {
    let count = 0;
    for (i in 0..self.length) {
        if (!isInside(self, i)) { count += 1; }
    }
    return count;
}

/// The bytes from `start` up to, but not including, `end`. A position outside of the text stops the program.
pub fn slice(self: string, start: int, end: int): string {
    let length = self.length;
    if (start < 0 || start > length) { stop(`the position ${start} is outside of a text with ${length} bytes`); }
    if (end < 0 || end > length) { stop(`the position ${end} is outside of a text with ${length} bytes`); }
    if (end < start) { stop(`the end ${end} is in front of the start ${start}`); }
    return part(self, start, end);
}

/// The character that begins at a byte, or `""` if the text has no such byte.
pub fn charAt(self: string, position: int): string {
    if (position < 0 || position >= self.length) { return ""; }
    return part(self, position, nextChar(self, position));
}

/// The text without the blanks at both ends: spaces, tabs and the ends of lines.
pub fn trim(self: string): string {
    let start = skipBlanks(self);
    return part(self, start, endOfText(self, start));
}

/// The text without the blanks at its start.
pub fn trimStart(self: string): string { return part(self, skipBlanks(self), self.length); }

/// The text without the blanks at its end.
pub fn trimEnd(self: string): string { return part(self, 0, endOfText(self, 0)); }

// ---- Searching ----

pub fn startsWith(self: string, prefix: string): bool { return isAt(self, prefix, 0); }

pub fn endsWith(self: string, suffix: string): bool { return isAt(self, suffix, self.length - suffix.length); }

/// Whether `part` is somewhere in the text. An empty `part` always is.
pub fn contains(self: string, part: string): bool { return search(self, part, 0) >= 0; }

/// Where `part` is found first, or `undefined`.
pub fn indexOf(self: string, part: string): ?int { return found(search(self, part, 0)); }

/// Where `part` is found first at `start` or behind it, or `undefined`.
pub fn indexOfFrom(self: string, part: string, start: int): ?int { return found(search(self, part, start)); }

/// Where `part` is found last, or `undefined`.
pub fn lastIndexOf(self: string, part: string): ?int {
    let at = self.length - part.length;
    while (at >= 0) {
        if (isAt(self, part, at)) { return at; }
        at -= 1;
    }
    return undefined;
}

/// How often `part` is in the text, without counting a byte twice. It is 0 for an empty `part`.
pub fn count(self: string, part: string): int {
    if (part.length == 0) { return 0; }
    let times = 0;
    let at = search(self, part, 0);
    while (at >= 0) {
        times += 1;
        at = search(self, part, at + part.length);
    }
    return times;
}

/// Whether two texts are equal if upper and lower case do not matter.
pub fn equalsIgnoreCase(self: string, other: string): bool {
    if (self.length != other.length) { return false; }
    for (i in 0..self.length) {
        if (lower(self[i]) != lower(other[i])) { return false; }
    }
    return true;
}

// ---- Changed texts ----

/// The text with `to` in every place where `from` was. An empty `from` puts `to` in front of every character and at the end.
pub fn replace(self: string, from: string, to: string): string {
    let times = if (from.length == 0) charCount(self) + 1 else count(self, from);
    if (times == 0) { return self; }
    let out = room(self.length as long + times as long * (to.length as long - from.length));
    let at = address(out);
    let start = 0;
    if (from.length == 0) {
        while (start < self.length) {
            let next = nextChar(self, start);
            at = put(at, to, 0, to.length);
            at = put(at, self, start, next);
            start = next;
        }
        put(at, to, 0, to.length);
        return out;
    }
    for (i in 0..times) {
        let next = search(self, from, start);
        at = put(at, self, start, next);
        at = put(at, to, 0, to.length);
        start = next + from.length;
    }
    put(at, self, start, self.length);
    return out;
}

/// The text with `to` in the first place where `from` was.
pub fn replaceFirst(self: string, from: string, to: string): string {
    let next = search(self, from, 0);
    if (next < 0) { return self; }
    let out = room(self.length as long - from.length + to.length);
    let at = put(address(out), self, 0, next);
    at = put(at, to, 0, to.length);
    put(at, self, next + from.length, self.length);
    return out;
}

/// The text with the letters A to Z in lower case.
pub fn toLowerCase(self: string): string {
    let out = blank(self.length);
    let from = address(self);
    let to = address(out);
    for (i in 0..self.length) { store(to, i, lower(load(from, i))); }
    return out;
}

/// The text with the letters a to z in upper case.
pub fn toUpperCase(self: string): string {
    let out = blank(self.length);
    let from = address(self);
    let to = address(out);
    for (i in 0..self.length) {
        let c = load(from, i);
        store(to, i, if (c >= 'a' && c <= 'z') c ^ 32 else c);
    }
    return out;
}

/// The text written `times` times behind each other. It is empty if `times` is 0 or less.
pub fn repeat(self: string, times: int): string {
    if (times <= 0) { return ""; }
    let out = room(self.length as long * times);
    fill(address(out), self, out.length);
    return out;
}

/// The text with as much of `pad` in front of it as it takes to have `length` bytes.
pub fn padStart(self: string, length: int, pad: string): string {
    if (pad.length == 0 || length <= self.length) { return self; }
    let out = blank(length);
    put(fill(address(out), pad, length - self.length), self, 0, self.length);
    return out;
}

/// The text with as much of `pad` behind it as it takes to have `length` bytes.
pub fn padEnd(self: string, length: int, pad: string): string {
    if (pad.length == 0 || length <= self.length) { return self; }
    let out = blank(length);
    fill(put(address(out), self, 0, self.length), pad, length - self.length);
    return out;
}

/// The text as one of JSON, with the quotes around it.
pub fn toJson(self: string): string {
    let size: long = 2;
    for (i in 0..self.length) { size += jsonSize(self[i]); }
    let out = room(size);
    let to = address(out);
    store(to, 0, '"');
    let at: long = 1;
    for (i in 0..self.length) {
        let c = self[i];
        let count = jsonSize(c);
        if (count == 1) {
            store(to, at, c);
        } else {
            store(to, at, '\\');
            store(to, at + 1, jsonLetter(c));
            if (count == 6) {
                store(to, at + 2, '0');
                store(to, at + 3, '0');
                store(to, at + 4, '0' + (c >> 4));
                let low = c & 15;
                store(to, at + 5, if (low < 10) '0' + low else 'a' + (low - 10));
            }
        }
        at += count;
    }
    store(to, at, '"');
    return out;
}

// ---- Numbers ----

/// The whole number that a text is, or `undefined`. There may be nothing but a sign and digits, and the number has to fit.
pub fn parseInt(text: string): ?int {
    let value = parseLong(text);
    if (value == undefined || value < -2147483648 || value > 2147483647) { return undefined; }
    return value as int;
}

/// The same for a `long`.
pub fn parseLong(text: string): ?long {
    let i = if (hasSign(text)) 1 else 0;
    if (i >= text.length) { return undefined; }
    let isNegative = text[0] == '-';
    let sum: ulong = 0;
    // Up to 19 digits always fit into a `ulong`. LLVM makes a loop of its own for them, in which nothing asks for the sum.
    let isLong = text.length - i > 19;
    let from = address(text);
    while (i < text.length) {
        // For everything else than a digit, this is more than 9, because a `byte` begins again behind 0.
        let digit = load(from, i) - '0';
        if (digit > 9 || isLong && sum > MOST_TENS) { return undefined; }
        sum = sum * 10 + digit;
        i += 1;
    }
    // The negative numbers reach one further than the others.
    if (sum <= LONG_MAX as ulong) { return if (isNegative) -(sum as long) else sum as long; }
    if (isNegative && sum == LONG_MAX as ulong + 1) { return LONG_MIN; }
    return undefined;
}

/// The number that a text is, such as `-1.5e2`, or `undefined`.
pub fn parseDouble(text: string): ?double {
    let end = numberEnd(text);
    if (end == 0 || end != text.length) { return undefined; }
    return strtod(text, undefined);
}

// ---- Helpers ----

/// The bytes between two positions that are known to be right.
fn part(text: string, start: int, end: int): string {
    let out = blank(end - start);
    copy(address(out), ahead(address(text), start), end - start);
    return out;
}

/// A text of this many bytes, which still have to be written.
fn room(count: long): string {
    if (count > LONGEST) { stop(`a text of ${count} bytes is too long`); }
    return blank(count as int);
}

/// Copies the bytes from `start` to `end`, and gives the address behind them.
fn put(to: ptr, text: string, start: int, end: int): ptr {
    copy(to, ahead(address(text), start), end - start);
    return ahead(to, end - start);
}

/// Writes `count` bytes of `pad`, again and again, and gives the address behind them.
fn fill(to: ptr, pad: string, count: int): ptr {
    let left = count;
    let at = to;
    while (left > 0) {
        let next = if (left < pad.length) left else pad.length;
        at = put(at, pad, 0, next);
        left -= next;
    }
    return at;
}

/// Where `part` is found first at `start` or behind it, or -1.
fn search(text: string, part: string, start: int): int {
    let from = if (start < 0) 0 else start;
    let last = text.length - part.length;
    if (part.length == 0) { return if (from <= last) from else -1; }
    let first = part[0];
    while (from <= last) {
        // The C library looks at many bytes at once.
        let next = find(ahead(address(text), from), first, last - from + 1);
        if (next < 0) { return -1; }
        from += next as int;
        if (isAt(text, part, from)) { return from; }
        from += 1;
    }
    return -1;
}

fn found(position: int): ?int {
    if (position < 0) { return undefined; }
    return position;
}

fn isAt(text: string, part: string, position: int): bool {
    if (position < 0 || part.length > text.length - position) { return false; }
    return same(ahead(address(text), position), address(part), part.length);
}

fn lower(c: byte): byte { return if (c >= 'A' && c <= 'Z') c | 32 else c; }

fn isBlankByte(c: byte): bool { return c == ' ' || c >= 9 && c <= 13; }

/// Where the blanks at the start end.
fn skipBlanks(text: string): int {
    let i = 0;
    while (i < text.length && isBlankByte(text[i])) { i += 1; }
    return i;
}

/// Where the blanks at the end begin, but not in front of `start`.
fn endOfText(text: string, start: int): int {
    let i = text.length;
    while (i > start && isBlankByte(text[i - 1])) { i -= 1; }
    return i;
}

/// Whether a byte belongs to the character in front of it.
fn isInside(text: string, position: int): bool { return (text[position] & 192) == 128; }

/// Where the character behind the one at `position` begins.
fn nextChar(text: string, position: int): int {
    let next = position + 1;
    while (next < text.length && isInside(text, next)) { next += 1; }
    return next;
}

fn isDigit(text: string, position: int): bool { return position < text.length && text[position] >= '0' && text[position] <= '9'; }

fn hasSign(text: string): bool { return text.length > 0 && (text[0] == '-' || text[0] == '+'); }

/// Where the number at the start of a text ends, or 0 if there is none.
fn numberEnd(text: string): int {
    let i = if (hasSign(text)) 1 else 0;
    let digits = 0;
    while (isDigit(text, i)) { i += 1; digits += 1; }
    if (i < text.length && text[i] == '.') {
        i += 1;
        while (isDigit(text, i)) { i += 1; digits += 1; }
    }
    if (digits == 0) { return 0; }
    if (i < text.length && lower(text[i]) == 'e') {
        let after = i + 1;
        if (after < text.length && (text[after] == '-' || text[after] == '+')) { after += 1; }
        // Without a digit, the `e` belongs to what follows.
        if (isDigit(text, after)) {
            while (isDigit(text, after)) { after += 1; }
            i = after;
        }
    }
    return i;
}

/// How many bytes a byte takes in a text of JSON.
fn jsonSize(c: byte): int {
    if (c >= 32) { return if (c == '"' || c == '\\') 2 else 1; }
    return if (jsonLetter(c) == 'u') 6 else 2;
}

/// What stands behind the `\` there.
fn jsonLetter(c: byte): byte {
    switch (c) {
        case 8: { return 'b'; }
        case 9: { return 't'; }
        case 10: { return 'n'; }
        case 12: { return 'f'; }
        case 13: { return 'r'; }
        case '"': { return c; }
        case '\\': { return c; }
        default: { return 'u'; }
    }
}

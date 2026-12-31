//! The traits of the language: what `==`, `<`, a `Map` and `copy()` ask of a type.
//!
//! ```ozone
//! struct Point impl Equal, Hash {
//!     x: int,
//!     y: int,
//!     pub fn equals(self: Point, other: Point): bool { return self.x == other.x && self.y == other.y; }
//!     pub fn hash(self: Point): ulong { return self.x.hash() * 31 + self.y.hash(); }
//! }
//! ```
//!
//! Every program knows these four without an import. Numbers and texts have all of them, and `bool` and enums have `Equal` and `Hash`. The functions behind the
//! traits are the ones that the compiler calls for `5.hash()`.

extern("ozone") fn address(text: string): ptr;
extern("ozone") fn load(p: ptr, position: long): byte;
extern("ozone") fn loadLong(p: ptr, position: long): ulong;
extern("ozone") fn bits(value: double): long;
extern("ozone") fn hashDecimal(value: decimal): ulong;

/// Two objects can be compared: `a == b` and `a != b` call `equals`.
pub trait Equal { fn equals(self: Self, other: Self): bool; }

/// The objects have an order: `a < b` calls `less`, and `>`, `<=` and `>=` do so as well.
pub trait Order { fn less(self: Self, other: Self): bool; }

/// An object can be a key. Two that are equal have to give the same number, and two others should rarely do so.
pub trait Hash { fn hash(self: Self): ulong; }

/// An object can be copied. Every type with a `copy()` has this trait by itself, so nobody writes it behind `impl`.
pub trait Copy { fn copy(self: Self): Self; }

/// Spreads a number over all 64 bits, so that also the low ones are different for numbers that lie side by side or have the same low bits.
fn spread(value: ulong): ulong {
    let mixed = value * 11400714819323198485;
    return mixed ^ (mixed >> 32);
}

/// The hash of a whole number, of which the bits count.
pub fn hashWhole(value: ulong): ulong { return spread(value); }

pub fn hashBool(value: bool): ulong { return if (value) spread(1) else spread(0); }

/// `0.0` and `-0.0` are equal, although their bits are not.
pub fn hashDouble(value: double): ulong { return if (value == 0.0) spread(0) else spread(bits(value) as ulong); }

/// Two equal numbers can have different places, which the runtime takes away first.
pub fn hashPrice(value: decimal): ulong { return spread(hashDecimal(value)); }

/// Takes eight bytes at once, and what is left at the end one by one.
pub fn hashText(value: string): ulong {
    const from = address(value);
    const length = value.length as long;
    let hash = spread(length as ulong);
    let i: long = 0;
    while (length - i >= 8) {
        hash = spread(hash ^ loadLong(from, i));
        i += 8;
    }
    while (i < length) {
        hash = spread(hash ^ load(from, i));
        i += 1;
    }
    // The address is only right as long as the text is used behind it.
    return if (value.length < 0) 0 else hash;
}

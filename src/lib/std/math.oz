//! Mathematics for whole numbers and `double`.
//!
//! The functions for a `double` are those of the C library, with its accuracy and its special values: `sqrt(-1)` is no number, and `log(0)` is minus
//! infinity. A calculation with an `int` or `long` stops the program if the result does not fit (V4). The functions with `checked` give `undefined` then, and those
//! with `saturating` the nearest number that fits.

extern("ozone") fn root(x: double): double;
extern("ozone") fn bits(x: double): long;
extern("ozone") fn fromBits(bits: long): double;

pub const PI: double = 3.141592653589793;
pub const TAU: double = 6.283185307179586;
pub const E: double = 2.718281828459045;

pub const INT_MAX: int = 2147483647;
pub const INT_MIN: int = -2147483648;
pub const LONG_MAX: long = 9223372036854775807;
pub const LONG_MIN: long = -9223372036854775808;

// ---- Numbers with a point ----

/// The 64 bits of a number, as IEEE 754 defines them.
pub fn doubleToBits(x: double): long { return bits(x); }

/// The number with these bits.
pub fn doubleFromBits(value: long): double { return fromBits(value); }

/// The number for which 32 bits stand, as files and protocols have them.
pub fn doubleFromFloatBits(value: int): double {
    let sign = if (value < 0) -1.0 else 1.0;
    let exponent = value >> 23 & 255;
    let fraction = (value & 8388607) as long;
    if (exponent == 0) { return sign * (fraction as double) / fromBits(1172 as long << 52); }
    let wide = if (exponent == 255) 2047 else exponent + 896;
    return sign * fromBits(wide as long << 52 | fraction << 29);
}

pub fn sqrt(x: double): double { return root(x); }

pub extern("c") fn cbrt(x: double): double;
/// `x` to the power of `y`.
pub extern("c") fn pow(x: double, y: double): double;
/// `sqrt(x * x + y * y)`, also if `x * x` alone would be too large.
pub extern("c") fn hypot(x: double, y: double): double;

pub extern("c") fn exp(x: double): double;
/// The natural logarithm.
pub extern("c") fn log(x: double): double;
pub extern("c") fn log2(x: double): double;
pub extern("c") fn log10(x: double): double;
/// `exp(x) - 1`, which stays exact for a small `x`.
pub extern("c") fn expm1(x: double): double;
/// `log(1 + x)`, which stays exact for a small `x`.
pub extern("c") fn log1p(x: double): double;

// Angles are in radians.
pub extern("c") fn sin(x: double): double;
pub extern("c") fn cos(x: double): double;
pub extern("c") fn tan(x: double): double;
pub extern("c") fn asin(x: double): double;
pub extern("c") fn acos(x: double): double;
pub extern("c") fn atan(x: double): double;
/// The angle of the point `(x, y)`, from `-PI` to `PI`.
pub extern("c") fn atan2(y: double, x: double): double;
pub extern("c") fn sinh(x: double): double;
pub extern("c") fn cosh(x: double): double;
pub extern("c") fn tanh(x: double): double;

pub fn toRadians(degrees: double): double { return degrees * PI / 180; }
pub fn toDegrees(radians: double): double { return radians * 180 / PI; }

pub extern("c") fn floor(x: double): double;
pub extern("c") fn ceil(x: double): double;
/// The nearest whole number. A half goes away from zero.
pub extern("c") fn round(x: double): double;
/// `x` without what is behind the point.
pub extern("c") fn trunc(x: double): double;
/// The rest of `x / y`, with the sign of `x`.
pub extern("c") fn fmod(x: double, y: double): double;

pub fn infinity(): double { return 1.0 / 0.0; }
pub fn nan(): double { return 0.0 / 0.0; }
pub fn isNaN(x: double): bool { return x != x; }
pub fn isInfinite(x: double): bool { return x == infinity() || x == -infinity(); }
pub fn isFinite(x: double): bool { return x > -infinity() && x < infinity(); }

// ---- Whole numbers ----

/// The largest whole number whose square is not above `n`, or 0 if `n` is negative.
pub fn isqrt(n: long): long {
    if (n <= 0) { return 0; }
    let r = root(n as double) as long;
    // A `double` has 53 bits, so this can be wrong by one. The squares may not fit, and so it divides.
    while (r > n / r) { r -= 1; }
    while (r + 1 <= n / (r + 1)) { r += 1; }
    return r;
}

/// `base` to the power of `exponent`, or `undefined` if that does not fit or if the exponent is negative.
pub fn powLong(base: long, exponent: int): ?long {
    if (exponent < 0) { return undefined; }
    let result: long = 1;
    let factor = base;
    let left = exponent;
    while (left > 0) {
        if (left % 2 == 1) { result = checkedMulLong(result, factor) ?? return undefined; }
        left /= 2;
        if (left > 0) { factor = checkedMulLong(factor, factor) ?? return undefined; }
    }
    return result;
}

/// The greatest common divisor, which is never negative. It is 0 for two zeros.
pub fn gcd(a: long, b: long): long {
    let x = a;
    let y = b;
    while (y != 0) {
        // `LONG_MIN / -1` is the only division whose result does not fit.
        let rest = if (y == -1) 0 as long else x % y;
        x = y;
        y = rest;
    }
    return if (x < 0) -x else x;
}

/// The least common multiple, or `undefined` if it does not fit.
pub fn lcm(a: long, b: long): ?long {
    if (a == 0 || b == 0) { return 0; }
    let product = checkedMulLong(a / gcd(a, b), b) ?? return undefined;
    if (product == LONG_MIN) { return undefined; }
    return if (product < 0) -product else product;
}

pub fn checkedAdd(a: int, b: int): ?int { return toInt(a as long + b); }
pub fn checkedSub(a: int, b: int): ?int { return toInt(a as long - b); }
pub fn checkedMul(a: int, b: int): ?int { return toInt(a as long * b); }

pub fn saturatingAdd(a: int, b: int): int { return nearest(a as long + b); }
pub fn saturatingSub(a: int, b: int): int { return nearest(a as long - b); }
pub fn saturatingMul(a: int, b: int): int { return nearest(a as long * b); }

pub fn checkedAddLong(a: long, b: long): ?long {
    if (if (b > 0) a > LONG_MAX - b else a < LONG_MIN - b) { return undefined; }
    return a + b;
}

pub fn checkedSubLong(a: long, b: long): ?long {
    if (if (b < 0) a > LONG_MAX + b else a < LONG_MIN + b) { return undefined; }
    return a - b;
}

pub fn checkedMulLong(a: long, b: long): ?long {
    // Each division is one that fits, and asks whether the product would.
    if (a > 0) {
        if (if (b > 0) a > LONG_MAX / b else b < LONG_MIN / a) { return undefined; }
    } else if (a < 0) {
        if (if (b > 0) a < LONG_MIN / b else b < LONG_MAX / a) { return undefined; }
    }
    return a * b;
}

fn toInt(n: long): ?int {
    if (n > INT_MAX || n < INT_MIN) { return undefined; }
    return n as int;
}

fn nearest(n: long): int { return if (n > INT_MAX) INT_MAX else if (n < INT_MIN) INT_MIN else n as int; }

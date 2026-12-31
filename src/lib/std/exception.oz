//! What every exception can do.
//!
//! Every program knows this module without an import, in the same way as `std.string`: `impl Exception` means the trait below.

/// The trait of every exception.
pub trait Exception {
    /// What happened, for a person: `only 5 left`.
    fn message(self: Self): string;

    /// Where it happened: the line in which the exception was returned first, and then each line that passed it on, up to the `catch` that handles it. Each
    /// line of the text has the file with the line and the function, and it is empty where nothing is being handled.
    fn trace(self: Self): string { return @exceptionTrace(self); }
}

//! The compiler as a library: what `main.zig` and the tools use of it, and all of its tests.

pub const files = @import("source/files.zig");
pub const messages = @import("source/messages.zig");
pub const lexer = @import("syntax/lexer.zig");
pub const tree = @import("syntax/tree.zig");
pub const tree_text = @import("syntax/tree_text.zig");
pub const parser = @import("syntax/parser.zig");
pub const pipeline = @import("pipeline.zig");
pub const cli = @import("cli.zig");

// Zig runs the tests of a file only if something names it, and `build.zig` refuses a file with tests that is missing here.
test {
    _ = @import("source/files.zig");
    _ = @import("names/modules.zig");
    _ = @import("source/messages.zig");
    _ = @import("syntax/lexer.zig");
    _ = @import("syntax/hints.zig");
    _ = @import("syntax/parser.zig");
    _ = @import("syntax/parser_tests.zig");
    _ = @import("syntax/copy.zig");
    _ = @import("names/growing.zig");
    _ = @import("names/similar.zig");
    _ = @import("names/systems.zig");
    _ = @import("types/table.zig");
    _ = @import("types/fits.zig");
    _ = @import("types/numbers.zig");
    _ = @import("types/constants.zig");
    _ = @import("types/enum_texts.zig");
    _ = @import("types/copying.zig");
    _ = @import("types/expressions.zig");
    _ = @import("types/texts.zig");
    _ = @import("types/arrays.zig");
    _ = @import("backend/decimal.zig");
    _ = @import("backend/digits.zig");
    _ = @import("backend/native.zig");
    _ = @import("backend/linker.zig");
    _ = @import("middle/verifier_tests.zig");
    _ = @import("cli.zig");
    _ = @import("pipeline_tests.zig");
    _ = @import("library_tests.zig");
    _ = @import("trait_tests.zig");
    _ = @import("generic_tests.zig");
    _ = @import("value_tests.zig");
    _ = @import("source_tests.zig");
    _ = @import("memory_tests.zig");
    _ = @import("missing_tests.zig");
    _ = @import("exception_tests.zig");
    _ = @import("all_exceptions_tests.zig");
    _ = @import("array_tests.zig");
    _ = @import("c_tests.zig");
}

//! Tells LLVM which places in memory are never the same.
//!
//! In `self.all[self.count] = x; self.count += 1;`, LLVM has to assume that the new element could have changed `count`, since both are an `int` at some address.
//! So it writes and loads `count` in every round, and a stack was nearly twice as slow as in C (fault 77). But an element of an array lies in the row of
//! its array, and a field directly in its struct, and no place is ever both. A load or a store of a number says here which of the two it is.
//!
//! It is a promise: if it were wrong once, LLVM could change the order of two steps that belong together. So only `read` and `set` give it, for numbers.
//! Everything else says nothing, which means that it can touch any place: copies of whole objects, cases of enums, values that can be missing, and C code.
//! Memory that goes back and is used again for another type is no danger, as LLVM never moves an access across a `malloc` or a `free`.

const std = @import("std");
const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const numbers = @import("../types/numbers.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Metadata = llvm.types.LLVMMetadataRef;

/// The two kinds of places. Their names are what LLVM compares.
const Kind = enum { element, field };

/// Marks a load or a store of the place `at`. A variable without a path is left out, as LLVM sees by itself what happens to it.
pub fn mark(generator: *Generator, in: steps.Function, at: steps.Place, instruction: llvm.types.LLVMValueRef) void {
    if (at.path.len == 0 or !numbers.isNumber(generator.typeAt(in, at))) return;
    // Only the last part of a path can be an element, so `rows[i].count` is a field.
    const kind: Kind = if (at.index != null) .element else .field;
    const context = generator.context;
    const zero = core.LLVMValueAsMetadata(core.LLVMConstInt(core.LLVMInt64TypeInContext(context), 0, 0));
    // Both kinds have the same root. Two trees without a common root say nothing about each other.
    const root = node(context, &.{word(context, "ozone")});
    const own = node(context, &.{ word(context, @tagName(kind)), root, zero });
    const access = node(context, &.{ own, own, zero });
    core.LLVMSetMetadata(instruction, core.LLVMGetMDKindIDInContext(context, "tbaa", 4), core.LLVMMetadataAsValue(context, access));
}

fn word(context: llvm.types.LLVMContextRef, text: [:0]const u8) Metadata {
    return core.LLVMMDStringInContext2(context, text.ptr, text.len);
}

/// LLVM has each node only once, so asking for the same one again costs next to nothing.
fn node(context: llvm.types.LLVMContextRef, parts: []const Metadata) Metadata {
    return core.LLVMMDNodeInContext2(context, @constCast(parts.ptr), parts.len);
}

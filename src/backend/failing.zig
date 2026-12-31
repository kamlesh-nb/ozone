//! How a function that can fail gives back its result or its exception.
//!
//! It gives one small number more than any other function, the status, which is 0 if there is a result. This is what a C function does that returns the
//! number of an error, except that the result comes back in a register as well and not by way of an address. If no case of the exception carries
//! anything, the status is the number of the case and one more, so that nothing else is needed. Otherwise the caller also passes the address of a place
//! for the exception, which is only written if there is one.

const llvm = @import("llvm");
const steps = @import("../middle/steps.zig");
const enums = @import("enums.zig");
const Generator = @import("generator.zig").Generator;

const core = llvm.core;
const Value = llvm.types.LLVMValueRef;
const TypeRef = llvm.types.LLVMTypeRef;

/// The declaration of the exception that a function can give.
fn exceptionIn(one: steps.Function) ?u32 {
    return one.variables[one.exception orelse return null].type.enumeration().?;
}

/// Whether the caller passes a place for the exception, behind all other arguments.
pub fn inPlace(generator: *const Generator, one: steps.Function) bool {
    return if (exceptionIn(one)) |id| enums.carries(generator, id) else false;
}

fn statusType(generator: *Generator, one: steps.Function) TypeRef {
    return if (inPlace(generator, one)) enums.smallest(generator, 1) else enums.smallest(generator, generator.program.enums[exceptionIn(one).?].?.cases.len);
}

/// What the function gives back: the result with the status, or only the status. `plain` is the type of a result that comes back in registers, and null without
/// one, which a `TypeRef` can be.
pub fn resultType(generator: *Generator, one: steps.Function, plain: TypeRef) TypeRef {
    const status = statusType(generator, one);
    if (plain == null) return status;
    var parts = [_]TypeRef{ plain, status };
    return core.LLVMStructTypeInContext(generator.context, &parts, parts.len, 0);
}

// ---- In the function ----

/// Ends the function with its result.
pub fn giveResult(generator: *Generator, one: steps.Function, in_place: bool) void {
    const result = if (one.result != null and !in_place) generator.whole(one, one.result.?) else null;
    give(generator, one, in_place, result, core.LLVMConstInt(statusType(generator, one), 0, 0));
}

/// Ends the function with the exception that is in its variable. If that is the place of the caller, there is nothing more to do.
pub fn giveException(generator: *Generator, one: steps.Function) void {
    const kind = statusType(generator, one);
    const status = if (inPlace(generator, one)) core.LLVMConstInt(kind, 1, 0) else status: {
        const case = core.LLVMBuildZExtOrBitCast(generator.builder, generator.whole(one, one.exception.?), kind, "");
        break :status core.LLVMBuildAdd(generator.builder, case, core.LLVMConstInt(kind, 1, 0), "");
    };
    give(generator, one, generator.resultInPlace(one), null, status);
}

fn give(generator: *Generator, one: steps.Function, in_place: bool, result: Value, status: Value) void {
    if (one.result == null or in_place) {
        _ = core.LLVMBuildRet(generator.builder, status);
        return;
    }
    const plain = generator.variableType(one.variables[one.result.?]);
    const empty = core.LLVMGetUndef(resultType(generator, one, plain));
    const with_result = if (result != null) core.LLVMBuildInsertValue(generator.builder, empty, result, 0, "") else empty;
    _ = core.LLVMBuildRet(generator.builder, core.LLVMBuildInsertValue(generator.builder, with_result, status, 1, ""));
}

// ---- Behind the call ----

/// Takes apart what a call has given. It keeps the status for the end of the block, writes the exception to `exception`, and gives the result. Which
/// of the two means something is known only behind the question, and until then nobody looks at them.
pub fn take(generator: *Generator, target: steps.Function, given: Value, exception: Value, in_place: bool) Value {
    const has_result = target.result != null and !in_place;
    generator.status = if (has_result) core.LLVMBuildExtractValue(generator.builder, given, 1, "") else given;
    if (!inPlace(generator, target)) {
        const one = core.LLVMConstInt(core.LLVMTypeOf(generator.status), 1, 0);
        const case = core.LLVMBuildSub(generator.builder, generator.status, one, "");
        const kind = enums.numberType(generator, exceptionIn(target).?);
        _ = core.LLVMBuildStore(generator.builder, core.LLVMBuildTruncOrBitCast(generator.builder, case, kind, ""), exception);
    }
    return if (has_result) core.LLVMBuildExtractValue(generator.builder, given, 0, "") else given;
}

/// Whether the last call has failed.
pub fn hasFailed(generator: *Generator) Value {
    return core.LLVMBuildICmp(generator.builder, .LLVMIntNE, generator.status, core.LLVMConstNull(core.LLVMTypeOf(generator.status)), "");
}

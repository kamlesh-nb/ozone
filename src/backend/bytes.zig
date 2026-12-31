//! A `bool` in memory, as a byte.
//!
//! In a register a `bool` is one bit, which is what LLVM wants for a question. In memory it takes a byte, as in C (Z5), but a load of a single bit keeps LLVM
//! from working on several of them at once: a loop over an array of `bool` was 15 times slower than in C (fault 72). So each load and each store
//! of a bit becomes one of a byte here, when all steps are translated and before LLVM makes the program faster.
//!
//! The same goes for an optional value such as `?int`, which is a pair of the value and a bit. Loaded or stored as a whole, its bit would stay one, and LLVM
//! would not see that the byte that somebody reads from it later is the same (fault 84). So the two parts are loaded and stored one by one.

const llvm = @import("llvm");

const core = llvm.core;

extern fn LLVMSetNUW(instruction: llvm.types.LLVMValueRef, is_so: c_int) void;

/// Changes the whole module. The place in memory stays the same byte, so code that is not changed, such as a copy of a whole object, still fits.
pub fn widen(module: llvm.types.LLVMModuleRef, context: llvm.types.LLVMContextRef, builder: llvm.types.LLVMBuilderRef) void {
    const bit = core.LLVMInt1TypeInContext(context);
    const byte = core.LLVMInt8TypeInContext(context);
    var function = core.LLVMGetFirstFunction(module);
    while (function != null) : (function = core.LLVMGetNextFunction(function)) {
        var block = core.LLVMGetFirstBasicBlock(function);
        while (block != null) : (block = core.LLVMGetNextBasicBlock(block)) {
            var next = core.LLVMGetFirstInstruction(block);
            while (next) |one| {
                // The instruction can go away, so the one behind it is asked for first.
                next = core.LLVMGetNextInstruction(one);
                if (core.LLVMIsALoadInst(one) != null and core.LLVMTypeOf(one) == bit) {
                    // The new instructions get the line of the old one with this.
                    core.LLVMPositionBuilderBefore(builder, one);
                    const whole = core.LLVMBuildLoad2(builder, byte, core.LLVMGetOperand(one, 0), "");
                    const made = core.LLVMBuildTrunc(builder, whole, bit, "");
                    // There is nothing but 0 or 1 in the byte, so LLVM does not have to cut anything off.
                    LLVMSetNUW(made, 1);
                    core.LLVMReplaceAllUsesWith(one, made);
                    core.LLVMInstructionEraseFromParent(one);
                } else if (core.LLVMIsAStoreInst(one) != null and core.LLVMTypeOf(core.LLVMGetOperand(one, 0)) == bit) {
                    core.LLVMPositionBuilderBefore(builder, one);
                    const whole = core.LLVMBuildZExt(builder, core.LLVMGetOperand(one, 0), byte, "");
                    _ = core.LLVMBuildStore(builder, whole, core.LLVMGetOperand(one, 1));
                    core.LLVMInstructionEraseFromParent(one);
                } else if (core.LLVMIsALoadInst(one) != null and isOptional(core.LLVMTypeOf(one), bit)) {
                    core.LLVMPositionBuilderBefore(builder, one);
                    const kind = core.LLVMTypeOf(one);
                    const from = core.LLVMGetOperand(one, 0);
                    const value = core.LLVMBuildLoad2(builder, core.LLVMStructGetTypeAtIndex(kind, 0), from, "");
                    core.LLVMSetAlignment(value, core.LLVMGetAlignment(one));
                    const flag = core.LLVMBuildTrunc(builder, core.LLVMBuildLoad2(builder, byte, core.LLVMBuildStructGEP2(builder, kind, from, 1, ""), ""), bit, "");
                    LLVMSetNUW(flag, 1);
                    const half = core.LLVMBuildInsertValue(builder, core.LLVMGetUndef(kind), value, 0, "");
                    core.LLVMReplaceAllUsesWith(one, core.LLVMBuildInsertValue(builder, half, flag, 1, ""));
                    core.LLVMInstructionEraseFromParent(one);
                } else if (core.LLVMIsAStoreInst(one) != null and isOptional(core.LLVMTypeOf(core.LLVMGetOperand(one, 0)), bit)) {
                    core.LLVMPositionBuilderBefore(builder, one);
                    const pair = core.LLVMGetOperand(one, 0);
                    const to = core.LLVMGetOperand(one, 1);
                    const first = core.LLVMBuildStore(builder, core.LLVMBuildExtractValue(builder, pair, 0, ""), to);
                    core.LLVMSetAlignment(first, core.LLVMGetAlignment(one));
                    const flag = core.LLVMBuildZExt(builder, core.LLVMBuildExtractValue(builder, pair, 1, ""), byte, "");
                    _ = core.LLVMBuildStore(builder, flag, core.LLVMBuildStructGEP2(builder, core.LLVMTypeOf(pair), to, 1, ""));
                    core.LLVMInstructionEraseFromParent(one);
                }
            }
        }
    }
}

/// Whether this is a value with a bit behind it that says whether it is there.
fn isOptional(kind: llvm.types.LLVMTypeRef, bit: llvm.types.LLVMTypeRef) bool {
    return core.LLVMGetTypeKind(kind) == .LLVMStructTypeKind and core.LLVMCountStructElementTypes(kind) == 2 and core.LLVMStructGetTypeAtIndex(kind, 1) == bit;
}

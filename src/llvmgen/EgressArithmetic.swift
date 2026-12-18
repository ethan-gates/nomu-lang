import ssair
import ast
import support
import LLVM_C

// SSAIR→LLVM egress — integer arithmetic (`syntax.md` §3, Operators; Rust's rules):
//   • `+ - *` trap on overflow in a build with overflow checks (`opt.overflow_checks`, debug), signed for `Int`
//     and unsigned for `UInt8` and `UInt64`: the `with.overflow` intrinsic, then a branch to the runtime's
//     `rtOverflowTrap`. Without them (release) they wrap, as `&+ &- &*` always do.
//   • `/` and `%` trap on a zero divisor (`rtDivisionByZeroTrap`), and on `Int.min / -1` and `Int.min % -1`.
//   • `<<` and `>>` are smart shifts: a count at or past the width gives 0, or for `>>` on `Int` the sign fill; a
//     negative count shifts the other way. `&<<` and `&>>` mask the count to the width.
// Each trap call is gc-leaf and never returns, so its block ends in `unreachable` and costs the fast path one
// branch, which the optimizer removes where the operands' ranges prove it never taken. A capability namespace over
// the `SSAIRToLLVM` reference.
enum EgressArithmetic {

    static func lower(_ g: SSAIRToLLVM, _ op: BinOp, _ lv: LLVMValueRef, _ rv: LLVMValueRef, unsigned: Bool) -> LLVMValueRef? {
        let b = g.b
        switch op {
        case .add where g.e.overflowChecks: return checked(g, unsigned ? "uadd" : "sadd", lv, rv)
        case .sub where g.e.overflowChecks: return checked(g, unsigned ? "usub" : "ssub", lv, rv)
        case .mul where g.e.overflowChecks: return checked(g, unsigned ? "umul" : "smul", lv, rv)
        case .add, .wrapAdd: return LLVMBuildAdd(b, lv, rv, "add")
        case .sub, .wrapSub: return LLVMBuildSub(b, lv, rv, "sub")
        case .mul, .wrapMul: return LLVMBuildMul(b, lv, rv, "mul")
        case .div, .mod:
            divisorCheck(g, lv, rv, unsigned: unsigned)
            if op == .div { return unsigned ? LLVMBuildUDiv(b, lv, rv, "div") : LLVMBuildSDiv(b, lv, rv, "div") }
            return unsigned ? LLVMBuildURem(b, lv, rv, "rem") : LLVMBuildSRem(b, lv, rv, "rem")
        case .shl: return smartShift(g, left: true, lv, rv, unsigned: unsigned)
        case .shr: return smartShift(g, left: false, lv, rv, unsigned: unsigned)
        case .maskShl, .maskShr:
            let count = LLVMBuildAnd(b, rv, LLVMConstInt(LLVMTypeOf(rv), UInt64(width(lv) - 1), 0), "shift.mask")!
            if op == .maskShl { return LLVMBuildShl(b, lv, count, "shl") }
            return unsigned ? LLVMBuildLShr(b, lv, count, "shr") : LLVMBuildAShr(b, lv, count, "shr")
        default:
            return nil
        }
    }

    // `llvm.<name>.with.overflow`, its overflow bit branching to the trap. Two constants fold to the result when it
    // fits, so a constant global's initializer stays a constant; one that overflows keeps the check, which traps.
    private static func checked(_ g: SSAIRToLLVM, _ name: String, _ lv: LLVMValueRef, _ rv: LLVMValueRef) -> LLVMValueRef {
        if let c = folded(name, lv, rv) { return c }
        let ty = LLVMTypeOf(lv)!
        var fields: [LLVMTypeRef?] = [ty, g.e.i1]
        let pair = LLVMStructTypeInContext(g.ctx, &fields, 2, 0)!
        let (fn, fnTy) = g.e.runtimeFn("llvm.\(name).with.overflow.i\(width(lv))", ret: pair, params: [ty, ty], varArg: false)
        if !g.e.isGCLeafFn(fn) { g.e.markGCLeaf(fn) }
        let result = g.e.buildCall(fn, fnTy, [lv, rv])!
        trap(g, if: LLVMBuildExtractValue(g.b, result, 1, "ovf")!, "rtOverflowTrap", label: "ovf")
        return LLVMBuildExtractValue(g.b, result, 0, name)!
    }

    // `name`'s result on two integer constants, or nil when either is not one or the result does not fit.
    private static func folded(_ name: String, _ lv: LLVMValueRef, _ rv: LLVMValueRef) -> LLVMValueRef? {
        guard LLVMIsAConstantInt(lv) != nil, LLVMIsAConstantInt(rv) != nil else { return nil }
        let ty = LLVMTypeOf(lv)!, w = width(lv)
        if name.hasPrefix("u") {
            let a = LLVMConstIntGetZExtValue(lv), b = LLVMConstIntGetZExtValue(rv)
            let max: UInt64 = w >= 64 ? .max : (UInt64(1) << UInt64(w)) - 1
            let (r, o): (UInt64, Bool)
            switch name {
            case "uadd": (r, o) = a.addingReportingOverflow(b)
            case "usub": (r, o) = a.subtractingReportingOverflow(b)
            default: (r, o) = a.multipliedReportingOverflow(by: b)
            }
            return o || r > max ? nil : LLVMConstInt(ty, r, 0)
        }
        guard w == 64 else { return nil }
        let a = LLVMConstIntGetSExtValue(lv), b = LLVMConstIntGetSExtValue(rv)
        let (r, o): (Int64, Bool)
        switch name {
        case "sadd": (r, o) = a.addingReportingOverflow(b)
        case "ssub": (r, o) = a.subtractingReportingOverflow(b)
        default: (r, o) = a.multipliedReportingOverflow(by: b)
        }
        return o ? nil : LLVMConstInt(ty, UInt64(bitPattern: r), 1)
    }

    // A zero divisor traps; so does a signed `min / -1`, whose quotient does not fit.
    private static func divisorCheck(_ g: SSAIRToLLVM, _ lv: LLVMValueRef, _ rv: LLVMValueRef, unsigned: Bool) {
        let b = g.b, ty = LLVMTypeOf(rv)!
        trap(g, if: LLVMBuildICmp(b, LLVMIntEQ, rv, LLVMConstInt(ty, 0, 0), "div.zero")!, "rtDivisionByZeroTrap", label: "div0")
        if unsigned { return }
        let isMin = LLVMBuildICmp(b, LLVMIntEQ, lv, LLVMConstInt(ty, UInt64(1) << UInt64(width(lv) - 1), 0), "div.min")!
        let isNegOne = LLVMBuildICmp(b, LLVMIntEQ, rv, LLVMConstInt(ty, UInt64.max, 1), "div.neg1")!
        trap(g, if: LLVMBuildAnd(b, isMin, isNegOne, "div.ovf")!, "rtOverflowTrap", label: "div.ovf")
    }

    // `x << n` and `x >> n` with any count: in range, the machine shift; past the width, 0, or the sign fill for a
    // signed `>>`; a negative count (signed counts only) the other shift by its magnitude. Each machine shift takes
    // its count masked, so no shift is poison.
    private static func smartShift(_ g: SSAIRToLLVM, left: Bool, _ lv: LLVMValueRef, _ rv: LLVMValueRef,
                                   unsigned: Bool) -> LLVMValueRef {
        let b = g.b, ty = LLVMTypeOf(lv)!, w = width(lv)
        let mask = LLVMConstInt(ty, UInt64(w - 1), 0)!
        let widthV = LLVMConstInt(ty, UInt64(w), 0)!
        let zero = LLVMConstInt(ty, 0, 0)!
        // The shift by a count in `0 ..< width`, else its value past the width.
        func shift(left: Bool, _ count: LLVMValueRef) -> LLVMValueRef {
            let masked = LLVMBuildAnd(b, count, mask, "shift.count")!
            let fits = LLVMBuildICmp(b, LLVMIntULT, count, widthV, "shift.fits")!
            if left { return LLVMBuildSelect(b, fits, LLVMBuildShl(b, lv, masked, "shl")!, zero, "shl.smart")! }
            if unsigned { return LLVMBuildSelect(b, fits, LLVMBuildLShr(b, lv, masked, "shr")!, zero, "shr.smart")! }
            let fill = LLVMBuildAShr(b, lv, mask, "shr.sign")!
            return LLVMBuildSelect(b, fits, LLVMBuildAShr(b, lv, masked, "shr")!, fill, "shr.smart")!
        }
        let forward = shift(left: left, rv)
        if unsigned { return forward }
        let negative = LLVMBuildICmp(b, LLVMIntSLT, rv, zero, "shift.neg")!
        let back = shift(left: !left, LLVMBuildSub(b, zero, rv, "shift.back"))
        return LLVMBuildSelect(b, negative, back, forward, left ? "shl.smart" : "shr.smart")!
    }

    // Branch to a call of the runtime trap `fn` when `cond` holds; the builder continues in the other block. The call
    // is gc-leaf, so it carries no shaped-root bundle even where one is pending.
    private static func trap(_ g: SSAIRToLLVM, if cond: LLVMValueRef, _ fn: String, label: String) {
        // A condition that folded to false needs no check.
        if LLVMIsAConstantInt(cond) != nil, LLVMConstIntGetZExtValue(cond) == 0 { return }
        guard let current = g.e.currentFn else { return }
        let trapBB = LLVMAppendBasicBlockInContext(g.ctx, current, label + ".trap")!
        let okBB = LLVMAppendBasicBlockInContext(g.ctx, current, label + ".ok")!
        LLVMBuildCondBr(g.b, cond, trapBB, okBB)
        LLVMPositionBuilderAtEnd(g.b, trapBB)
        let t = g.e.runtimePreludeFn(fn, ret: g.e.voidTy, params: [])
        let pending = g.e.pendingDeopt
        g.e.pendingDeopt = nil
        g.e.markCallGCLeaf(g.e.buildCall(t.fn, t.ty, [])!)
        g.e.pendingDeopt = pending
        LLVMBuildUnreachable(g.b)
        LLVMPositionBuilderAtEnd(g.b, okBB)
    }

    private static func width(_ v: LLVMValueRef) -> Int { Int(LLVMGetIntTypeWidth(LLVMTypeOf(v))) }
}

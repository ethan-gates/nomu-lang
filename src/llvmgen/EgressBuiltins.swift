import sema
import ssair
import noir
import ast
import support
import Foundation
import LLVM_C

// SSAIR→LLVM egress — builtin emission over already-lowered operands: `print`/`putByte`/`concat`/
// `sleep`/`readLine`/`time_monotonic` and the generic C-leaf shim (`Builtins.cLeaf`). A capability
// namespace over the `SSAIRToLLVM` reference: the shared emitter is reached as `g.e`, operands as
// `g.val(...)`, the builder as `g.b`.
enum EgressBuiltins {

    static func emitPrint(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard let arg = args.first else { g.e.fail("7.2.3: print expects one argument", span); return nil }
        // Into the runtime's stdout buffer (`runtime/io.nomu`, tasks 271, 270) through its forwarders, each a stop
        // (`nomuOut`): an integer formatted there, a `String`'s bytes copied there, a `Double` formatted into this
        // frame and copied. A `String` is read as its words, so the value is built only for the others.
        lazy var value = g.val(arg)
        let outInt = g.e.nomuOut("Int", [g.e.i64])
        switch arg.type {
        case .int:
            return g.e.buildCall(outInt.0, outInt.1, [value])
        case .double:
            let (pf, pfty) = printDoubleFn(g.e)
            let buf = g.e.entryAlloca(LLVMArrayType2(g.e.i8, 32)!, "print.double")
            let len = g.e.buildCall(pf, pfty, [value, buf])!
            g.e.markCallGCLeaf(len)
            let outBytes = g.e.nomuOut("Bytes", [g.e.i8ptr, g.e.i64])
            return g.e.buildCall(outBytes.0, outBytes.1, [buf, len])
        case .uint8:
            return g.e.buildCall(outInt.0, outInt.1, [LLVMBuildZExt(g.b, value, g.e.i64, "u82i")])
        case .uint64:
            let outUInt = g.e.nomuOut("UInt", [g.e.i64])
            return g.e.buildCall(outUInt.0, outUInt.1, [value])
        case .bool:
            return g.e.buildCall(outInt.0, outInt.1, [LLVMBuildZExt(g.b, value, g.e.i64, "b2i")])
        case .stringBase:
            // The UTF-8 bytes, at the tag-aware address and byte count off the bit-stealing layout — the same two
            // StringBase ops the byte layer uses (task 121). Copied before the runtime can write or stop.
            let outBytes = g.e.nomuOut("Bytes", [g.e.i8ptr, g.e.i64])
            return g.e.buildCall(outBytes.0, outBytes.1, [g.strPtr(arg), g.strLen(arg)])
        default:
            g.e.fail("7.2.3: print supports Int, UInt8, Double, Bool, or String", span); return nil
        }
    }

    // putByte(b): one raw byte into the runtime's stdout buffer, in order with `print` (`runtime/io.nomu`):
    // line-buffered on a terminal, else written when full and at exit; no explicit flush primitive is exposed.
    static func emitPutByte(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard let arg = args.first else { g.e.fail("putByte expects one argument", span); return nil }
        let out = g.e.nomuOut("Byte", [g.e.i64])
        let c = LLVMBuildZExt(g.b, g.val(arg), g.e.i64, "byte")
        return g.e.buildCall(out.0, out.1, [c])
    }

    // `__nomu_print_double(x)`, built once per module: print a Double with the fewest significant digits
    // that read back to the same value, always with a decimal point (`42.0`, never `42`), then a newline.
    // `snprintf("%.*g")` at precision 1, 2, … until `strtod` returns `x` (17 always does); `.0` is appended
    // when the result has no '.', exponent, or inf/nan letter, then the newline; into the caller's 32-byte `buf`,
    // returning the length, for the caller to print through the stdout buffer. `snprintf` only formats, never
    // blocks: a leaf.
    // Shortest round-trip formatting in Nomu is task 227. No GC strategy: it never allocates or parks.
    static func printDoubleFn(_ e: LLVMGen) -> (LLVMValueRef, LLVMTypeRef) {
        let ty = e.fnType(e.i64, [e.f64, e.i8ptr])
        if let f = LLVMGetNamedFunction(e.mod, "__nomu_print_double") { return (f, ty) }
        let b = e.b
        let fn = LLVMAddFunction(e.mod, "__nomu_print_double", ty)!
        LLVMSetLinkage(fn, LLVMInternalLinkage)
        let i32 = LLVMInt32TypeInContext(e.ctx)!
        let snprintf = e.runtimeFn("snprintf", ret: i32, params: [e.i8ptr, e.i64, e.i8ptr], varArg: true)
        let strtod = e.runtimeFn("strtod", ret: e.f64, params: [e.i8ptr, e.i8ptr], varArg: false)
        let strpbrk = e.runtimeFn("strpbrk", ret: e.i8ptr, params: [e.i8ptr, e.i8ptr], varArg: false)
        let strlen = e.runtimeFn("strlen", ret: e.i64, params: [e.i8ptr], varArg: false)
        e.withStubBody(fn) {
            let x = LLVMGetParam(fn, 0)!
            let buf = LLVMGetParam(fn, 1)!
            let gFmt = LLVMBuildGlobalStringPtr(b, "%.*g", "fmt_g")!
            let marks = LLVMBuildGlobalStringPtr(b, ".eEnN", "fmt_g_marks")!
            let entry = LLVMGetInsertBlock(b)!
            let loop = LLVMAppendBasicBlockInContext(e.ctx, fn, "prec.try")!
            let next = LLVMAppendBasicBlockInContext(e.ctx, fn, "prec.next")!
            let widest = LLVMAppendBasicBlockInContext(e.ctx, fn, "prec.17")!
            let check = LLVMAppendBasicBlockInContext(e.ctx, fn, "point.check")!
            let append = LLVMAppendBasicBlockInContext(e.ctx, fn, "point.append")!
            let out = LLVMAppendBasicBlockInContext(e.ctx, fn, "out")!
            let format: (LLVMValueRef) -> Void = { prec in
                _ = e.buildCall(snprintf.0, snprintf.1, [buf, LLVMConstInt(e.i64, 32, 0), gFmt, prec, x])
            }
            LLVMBuildBr(b, loop)

            // Try precisions 1 through 16; the first that reads back exactly is the shortest.
            LLVMPositionBuilderAtEnd(b, loop)
            let prec = LLVMBuildPhi(b, i32, "prec")!
            format(prec)
            let back = e.buildCall(strtod.0, strtod.1, [buf, LLVMConstNull(e.i8ptr)])!
            let exact = LLVMBuildFCmp(b, LLVMRealOEQ, back, x, "exact")
            LLVMBuildCondBr(b, exact, check, next)
            LLVMPositionBuilderAtEnd(b, next)
            let prec1 = LLVMBuildAdd(b, prec, LLVMConstInt(i32, 1, 0), "prec.1")!
            LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntSLT, prec1, LLVMConstInt(i32, 17, 0), "prec.more"), loop, widest)
            var incoming: [LLVMValueRef?] = [LLVMConstInt(i32, 1, 0), prec1]
            var blocks: [LLVMBasicBlockRef?] = [entry, next]
            LLVMAddIncoming(prec, &incoming, &blocks, 2)

            // 17 significant digits round-trip any double.
            LLVMPositionBuilderAtEnd(b, widest)
            format(LLVMConstInt(i32, 17, 0))
            LLVMBuildBr(b, check)

            LLVMPositionBuilderAtEnd(b, check)
            let mark = e.buildCall(strpbrk.0, strpbrk.1, [buf, marks])!
            LLVMBuildCondBr(b, LLVMBuildIsNull(b, mark, "integral"), append, out)
            LLVMPositionBuilderAtEnd(b, append)
            let n = e.buildCall(strlen.0, strlen.1, [buf])!
            LLVMBuildStore(b, LLVMConstInt(e.i8, 46, 0), e.gepByte(buf, n))   // '.'
            LLVMBuildStore(b, LLVMConstInt(e.i8, 48, 0),
                           e.gepByte(buf, LLVMBuildAdd(b, n, LLVMConstInt(e.i64, 1, 0), "n.1")!))   // '0'
            LLVMBuildStore(b, LLVMConstInt(e.i8, 0, 0),
                           e.gepByte(buf, LLVMBuildAdd(b, n, LLVMConstInt(e.i64, 2, 0), "n.2")!))
            LLVMBuildBr(b, out)

            LLVMPositionBuilderAtEnd(b, out)
            let len = e.buildCall(strlen.0, strlen.1, [buf])!
            LLVMBuildStore(b, LLVMConstInt(e.i8, 10, 0), e.gepByte(buf, len))   // '\n', in the buffer's room
            LLVMBuildRet(b, LLVMBuildAdd(b, len, LLVMConstInt(e.i64, 1, 0), "len.nl")!)
        }
        return (fn, ty)
    }

    static func emitTimeMonotonic(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        // `clock_gettime_nsec_np(CLOCK_MONOTONIC)`, as `Runtime.monotonicNanos` lowers.
        let (fn, fty) = g.e.runtimeFn("clock_gettime_nsec_np", ret: g.e.i64, params: [g.e.i32], varArg: false)
        return g.e.buildCall(fn, fty, [LLVMConstInt(g.e.i32, 6, 0)])
    }

    static func emitSleep(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard let arg = args.first else { g.e.fail("7.2.3: sleep expects one argument", span); return nil }
        let (fn, fty) = g.e.nomuSleepMs()
        return g.e.buildCall(fn, fty, [g.val(arg)])
    }

    static func emitReadLine(_ g: SSAIRToLLVM) -> LLVMValueRef? {
        let (fn, fty) = readLineFn(g)
        return g.e.buildCall(fn, fty, [])
    }

    // `__nomu_read_line() -> StringBase`, built once per module: the runtime's `rtReadLine`, reached through a
    // parking forwarder (it may park the fiber until stdin has input), returns a raw block holding the line's
    // byte count at 0 and its bytes at 8. This function copies the line into a `small` value (15 bytes or
    // fewer) or a fresh `heap` buffer, frees the block, and returns the string. It is a GC frame: the
    // forwarder's anchor is a statepoint here, and the walk continues to the `readLine` caller. Nothing
    // managed is live across its calls, and after the heap allocation only gc-leaf calls follow (memcpy,
    // free), so the fresh buffer stays put until it is returned.
    static func readLineFn(_ g: SSAIRToLLVM) -> (LLVMValueRef, LLVMTypeRef) {
        let e = g.e
        let target = e.runtimePreludeFn("rtReadLine", ret: e.i8ptr, params: [e.i8ptr, e.i8ptr, e.i64])
        let park = e.schedForwarder("__nomu_read_line_park", ret: e.i8ptr, params: []) { _, sched, sp, pc in
            e.buildCall(target.fn, target.ty, [sched, sp, pc])
        }
        return lineStringFn(g, "__nomu_read_line", params: []) { _ in e.buildCall(park.0, park.1, [])! }
    }

    // `__nomu_line_string(block) -> StringBase`: a line block a `select`'s `readLine()` case read, made a string
    // the same way.
    static func lineFromBlockFn(_ g: SSAIRToLLVM) -> (LLVMValueRef, LLVMTypeRef) {
        lineStringFn(g, "__nomu_line_string", params: [g.e.i8ptr]) { fn in LLVMGetParam(fn, 0)! }
    }

    // A function `name(params) -> StringBase` that gets a line block from `block` and makes it a string.
    private static func lineStringFn(_ g: SSAIRToLLVM, _ name: String, params: [LLVMTypeRef],
                                     block makeBlock: (LLVMValueRef) -> LLVMValueRef) -> (LLVMValueRef, LLVMTypeRef) {
        let e = g.e, b = g.b
        let ty = e.fnType(e.strTy, params)
        if let f = LLVMGetNamedFunction(e.mod, name) { return (f, ty) }
        let fn = LLVMAddFunction(e.mod, name, ty)!
        LLVMSetLinkage(fn, LLVMInternalLinkage)
        LLVMSetGC(fn, "statepoint-example")
        e.addNoInline(fn)
        let savedFn = e.currentFn, savedDeopt = e.pendingDeopt
        e.currentFn = fn
        e.pendingDeopt = nil
        e.withStubBody(fn) {
            let slot = LLVMBuildAlloca(b, e.strTy, "small.build")!
            let block = makeBlock(fn)
            let n = LLVMBuildLoad2(b, e.i64, block, "line.n")!
            let src = e.gepByte(block, LLVMConstInt(e.i64, 8, 0))
            let (memcpy, mty) = e.runtimeFn("memcpy", ret: e.i8ptr, params: [e.i8ptr, e.i8ptr, e.i64], varArg: false)
            let (free, freeTy) = e.runtimeFn("free", ret: e.voidTy, params: [e.i8ptr], varArg: false)
            let smallBB = LLVMAppendBasicBlockInContext(e.ctx, fn, "line.small")!
            let heapBB = LLVMAppendBasicBlockInContext(e.ctx, fn, "line.heap")!
            let fits = LLVMBuildICmp(b, LLVMIntSLE, n, LLVMConstInt(e.i64, 15, 0), "line.fits")
            LLVMBuildCondBr(b, fits, smallBB, heapBB)

            // `small`: the bytes inline, zero-padded, with the count in byte 15 (tag 0).
            LLVMPositionBuilderAtEnd(b, smallBB)
            LLVMBuildStore(b, LLVMConstNull(e.strTy), slot)
            _ = e.buildCall(memcpy, mty, [slot, src, n])
            LLVMBuildStore(b, LLVMBuildTrunc(b, n, e.i8, "small.b15")!, e.gepByte(slot, LLVMConstInt(e.i64, 15, 0)))
            let small = LLVMBuildLoad2(b, e.strTy, slot, "small.val")!
            _ = e.buildCall(free, freeTy, [block])
            LLVMBuildRet(b, small)

            // `heap`: a fresh `ManagedBuffer<EmptyHeader, UInt8>`, its bytes at 16, as `__stringAllocHeap` builds.
            LLVMPositionBuilderAtEnd(b, heapBB)
            let buf = g.emitManagedBufferAlloc(header: .named("EmptyHeader", .struct_), element: .uint8, capacity: n)
            let w0 = LLVMBuildPtrToInt(b, buf, e.i64, "sb.w0")!
            let dst = LLVMBuildIntToPtr(b, LLVMBuildAdd(b, w0, LLVMConstInt(e.i64, 16, 0), "sb.data.i")!, e.i8ptr,
                                        "sb.data")!
            _ = e.buildCall(memcpy, mty, [dst, src, n])
            _ = e.buildCall(free, freeTy, [block])
            let w1 = LLVMBuildOr(b, LLVMConstInt(e.i64, UInt64(2) << 60, 0), n, "sb.w1")!
            var sb = LLVMGetUndef(e.strTy)
            sb = LLVMBuildInsertValue(b, sb, w0, 0, "sb0")!
            sb = LLVMBuildInsertValue(b, sb, w1, 1, "sb1")!
            LLVMBuildRet(b, sb)
        }
        e.currentFn = savedFn
        e.pendingDeopt = savedDeopt
        return (fn, ty)
    }

    static func emitCLeaf(_ g: SSAIRToLLVM, _ name: String, _ args: [SSAValue]) -> LLVMValueRef? {
        let sig = Builtins.signature(name)
        let paramTys = ([sig.receiver] + sig.params).map { cType(g, $0) }
        let retIsBool = sig.ret == .bool
        let retTy = retIsBool ? g.e.i64 : cType(g, sig.ret)
        let (fn, fty) = g.e.runtimeFn(name, ret: retTy, params: paramTys, varArg: false)
        guard let r = g.e.buildCall(fn, fty, args.map { g.val($0) }) else { return nil }
        return retIsBool ? LLVMBuildTrunc(g.b, r, g.e.i1, "b") : r
    }

    static func cType(_ g: SSAIRToLLVM, _ t: Type) -> LLVMTypeRef {
        switch t {
        case .stringBase: return g.e.strTy
        case .double: return g.e.f64
        case .bool:   return g.e.i1
        case .uint8:  return g.e.i8    // a UInt8 builtin result/arg is one byte (e.g. `byte(at:)`)
        case .rawPtr: return g.e.i8ptr // a RawPtr result is an addrspace(0) byte address (e.g. `bytePointer()`)
        default:      return g.e.i64
        }
    }
}

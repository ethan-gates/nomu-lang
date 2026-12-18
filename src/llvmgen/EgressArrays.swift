import sema
import ssair
import noir
import ast
import support
import Foundation
import LLVM_C

// SSAIR→LLVM egress — array emission. An `Array` is one managed pointer to its buffer, a
// `ManagedBuffer<Int, Element>`: `{ header, cap, count, elements }`, elements from `arrayElementStart` at the
// element's stride in the value layout (`rawStride`). Every empty array points at one static buffer
// (`emptyArrayBuffer`). The mutations (`__arraySet`, `__arrayAppend`, `__arrayUnique`) take the buffer and
// return the one the caller stores back into the place it came from: a buffer whose header carries the shared or
// lent bit is copied into a fresh one first, counted for the copy report, and the exclusive bit traps. A capability
// namespace over the `SSAIRToLLVM` reference; layout/alloc primitives are reached through `g.e`. In a compiled-once
// body an element whose type mentions a type parameter takes its stride and its buffer's descriptor from the
// dictionary.
enum EgressArrays {

    static func lowerArrayLit(_ g: SSAIRToLLVM, _ elements: [SSAValue], _ elem: Type, _ span: Span) -> LLVMValueRef? {
        if elements.isEmpty { return g.e.emptyArrayBuffer() }
        guard let stride = g.arrayStride(elem, span), let header = g.arrayBufferHeader(elem, span) else { return nil }
        let start = const(g, g.e.arrayElementStart)
        let n = const(g, elements.count)
        let buf = g.e.rtAllocManaged(LLVMBuildAdd(g.b, start, LLVMBuildMul(g.b, n, stride, "lit.nb"), "lit.bytes"))
        g.e.tagArrayHeader(LLVMBuildStore(g.b, header, buf)!)
        g.e.tagArrayHeader(LLVMBuildStore(g.b, n, g.e.gepByte(buf, const(g, 8)))!)
        g.e.tagArrayHeader(LLVMBuildStore(g.b, n, g.e.gepByte(buf, const(g, g.e.arrayCountOffset)))!)
        for (i, el) in elements.enumerated() {
            let off = LLVMBuildAdd(g.b, start, LLVMBuildMul(g.b, const(g, i), stride, "lit.mul"), "lit.off")!
            g.storeArrayElement(buf, g.e.gepByte(buf, off), el, elem, span)
        }
        return buf
    }

    // The bounds-check trap sequence (`index UGE length` → the runtime's `rtBoundsTrap` → unreachable); on return
    // the builder sits in the in-bounds continuation.
    static func emitBoundscheck(_ g: SSAIRToLLVM, _ idx: LLVMValueRef, _ len: LLVMValueRef) {
        guard let fn = g.e.currentFn else { return }
        let oob = LLVMBuildICmp(g.b, LLVMIntUGE, idx, len, "arr.oob")!
        let trapBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "arr.trap")!
        let okBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "arr.ok")!
        LLVMBuildCondBr(g.b, oob, trapBB, okBB)
        LLVMPositionBuilderAtEnd(g.b, trapBB)
        let trap = g.e.runtimePreludeFn("rtBoundsTrap", ret: g.e.voidTy, params: [g.e.i64, g.e.i64])
        g.e.markCallGCLeaf(g.e.buildCall(trap.fn, trap.ty, [idx, len])!)
        LLVMBuildUnreachable(g.b)
        LLVMPositionBuilderAtEnd(g.b, okBB)
    }

    // The buffer's element count.
    static func count(_ g: SSAIRToLLVM, _ buf: LLVMValueRef) -> LLVMValueRef {
        let n = LLVMBuildLoad2(g.b, g.e.i64, g.e.gepByte(buf, const(g, g.e.arrayCountOffset)), "arr.count")!
        g.e.tagArrayHeader(n)
        return n
    }

    static func elementAddr(_ g: SSAIRToLLVM, _ buf: SSAValue, _ index: SSAValue, _ elemType: Type, _ span: Span) -> LLVMValueRef {
        let stride = g.arrayStride(elemType, span) ?? const(g, 1)
        let off = LLVMBuildAdd(g.b, const(g, g.e.arrayElementStart), LLVMBuildMul(g.b, g.val(index), stride, "arr.mul"), "arr.off")!
        return g.e.gepByte(g.val(buf), off)
    }

    // `__arraySet(buf, i, x)`: check `i`, make the buffer unique, store `x` at `i`. Returns the buffer.
    static func emitArraySet(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard args.count == 3, case .array(let elem) = args[0].type else { g.e.fail("__arraySet expects an array, an index and an element", span); return nil }
        let idxV = g.val(args[1])
        emitBoundscheck(g, idxV, count(g, g.val(args[0])))
        guard let stride = g.arrayStride(elem, span), let buf = unique(g, g.val(args[0]), elem, stride, span) else { return nil }
        // The element is read after the copy's allocation: a shaped element is read from its home once a collection
        // there has run (`storedOperands`).
        let off = LLVMBuildAdd(g.b, const(g, g.e.arrayElementStart), LLVMBuildMul(g.b, idxV, stride, "arr.mul"), "arr.off")!
        g.storeArrayElement(buf, g.e.gepByte(buf, off), args[2], elem, span)
        return buf
    }

    // `__arraySetUnique(buf, i, x)`: `__arraySet` in a loop that made the buffer unique before it began and shares it
    // with nothing (`ArrayUniqueness`): check `i` and store, with no copy-on-write test. A debug build tests the
    // header anyway and traps on a marked buffer (`rtUniqueWriteTrap`), which would be a compiler bug.
    static func emitArraySetUnique(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard args.count == 3, case .array(let elem) = args[0].type else {
            g.e.fail("__arraySetUnique expects an array, an index and an element", span); return nil
        }
        let buf = g.val(args[0]), idxV = g.val(args[1])
        emitBoundscheck(g, idxV, count(g, buf))
        if g.e.checksUniqueWrites, let fn = g.e.currentFn {
            let trapBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "uniq.wrong")!
            let okBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "uniq.ok")!
            g.e.setBranchWeights(LLVMBuildCondBr(g.b, isMarked(g, loadHeader(g, buf, "uniq.header")), trapBB, okBB)!,
                                 taken: 1, notTaken: 1 << 20)
            LLVMPositionBuilderAtEnd(g.b, trapBB)
            let trap = g.e.runtimePreludeFn("rtUniqueWriteTrap", ret: g.e.voidTy, params: [])
            let pending = g.e.pendingDeopt
            g.e.pendingDeopt = nil
            g.e.markCallGCLeaf(g.e.buildCall(trap.fn, trap.ty, [])!)
            g.e.pendingDeopt = pending
            LLVMBuildUnreachable(g.b)
            LLVMPositionBuilderAtEnd(g.b, okBB)
        }
        guard let stride = g.arrayStride(elem, span) else { return nil }
        let off = LLVMBuildAdd(g.b, const(g, g.e.arrayElementStart), LLVMBuildMul(g.b, idxV, stride, "arr.mul"), "arr.off")!
        g.storeArrayElement(buf, g.e.gepByte(buf, off), args[2], elem, span)
        return buf
    }

    // `__arrayUnique(buf)`: the buffer, or a copy of it when its header is marked. The caller checks its index
    // first, so the static empty buffer never reaches the copy; a loop that writes an array makes it unique with no
    // index (`ArrayUniqueness`), and an empty buffer stays as it is.
    static func emitArrayUnique(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard args.count == 1, case .array(let elem) = args[0].type, let stride = g.arrayStride(elem, span) else {
            g.e.fail("__arrayUnique expects an array", span); return nil
        }
        return unique(g, g.val(args[0]), elem, stride, span)
    }

    // `__arrayAppend(buf, x)`: store `x` after the last element, first moving the elements into a fresh buffer when
    // this one is full or marked. Growth is 4, then 2×. Returns the buffer.
    static func emitArrayAppend(_ g: SSAIRToLLVM, _ args: [SSAValue], _ span: Span) -> LLVMValueRef? {
        guard args.count == 2, let fn = g.e.currentFn, case .array(let elem) = args[0].type else {
            g.e.fail("__arrayAppend expects an array and an element", span); return nil
        }
        guard let strideV = g.arrayStride(elem, span), let header = g.arrayBufferHeader(elem, span) else { return nil }
        let buf0 = g.val(args[0])
        let word = loadHeader(g, buf0, "app.header")
        let len = count(g, buf0)
        let cap = LLVMBuildLoad2(g.b, g.e.i64, g.e.gepByte(buf0, const(g, 8)), "app.cap")!
        g.e.tagArrayHeader(cap)
        let full = LLVMBuildICmp(g.b, LLVMIntUGE, len, cap, "app.full")!
        let marked = isMarked(g, word)
        let fresh = LLVMBuildOr(g.b, full, marked, "app.fresh")!
        let growBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "app.grow")!
        let contBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "app.cont")!
        let fromBB = LLVMGetInsertBlock(g.b)!
        LLVMBuildCondBr(g.b, fresh, growBB, contBB)

        LLVMPositionBuilderAtEnd(g.b, growBB)
        trapIfExclusive(g, word)
        let isZero = LLVMBuildICmp(g.b, LLVMIntEQ, cap, const(g, 0), "app.cap0")!
        let grown = LLVMBuildSelect(g.b, isZero, const(g, 4), LLVMBuildMul(g.b, cap, const(g, 2), "app.dbl"), "app.grown")!
        let newCap = LLVMBuildSelect(g.b, full, grown, cap, "app.newcap")!
        // Elements copied out of a marked buffer are held twice; out of a full unmarked one, they only move.
        let marking = g.e.holdsArrays(elem) ? LLVMBuildSelect(g.b, marked, len, const(g, 0), "app.marking") : nil
        let newBuf = copy(g, buf0, header: header, count: len, cap: newCap, elem: elem, stride: strideV, marking: marking, span)
        noteCopy(g, LLVMBuildSelect(g.b, marked, LLVMBuildMul(g.b, len, strideV, "app.copied"), const(g, 0), "app.noted")!)
        let grewBB = LLVMGetInsertBlock(g.b)!
        LLVMBuildBr(g.b, contBB)

        LLVMPositionBuilderAtEnd(g.b, contBB)
        let buf = phi(g, [(buf0, fromBB), (newBuf, grewBB)], "app.buf")
        let off = LLVMBuildAdd(g.b, const(g, g.e.arrayElementStart), LLVMBuildMul(g.b, len, strideV, "app.mul"), "app.off")!
        g.storeArrayElement(buf, g.e.gepByte(buf, off), args[1], elem, span)
        g.e.tagArrayHeader(LLVMBuildStore(g.b, LLVMBuildAdd(g.b, len, const(g, 1), "app.inc"),
                                          g.e.gepByte(buf, const(g, g.e.arrayCountOffset)))!)
        return buf
    }

    // `buf`, or, when its header carries the shared or lent bit, a fresh unmarked buffer holding its elements with
    // room for exactly those. The exclusive bit traps. An empty buffer is `buf` itself, marked or not: no element can
    // be written in it (every write checks its index first), and the static empty buffer, marked for good, is not
    // copied each time a loop that writes an array makes it unique (`ArrayUniqueness`).
    private static func unique(_ g: SSAIRToLLVM, _ buf: LLVMValueRef, _ elem: Type, _ stride: LLVMValueRef,
                               _ span: Span) -> LLVMValueRef? {
        guard let fn = g.e.currentFn else { return nil }
        let word = loadHeader(g, buf, "uniq.header")
        let copyBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "uniq.copy")!
        let contBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "uniq.cont")!
        let fromBB = LLVMGetInsertBlock(g.b)!
        g.e.setBranchWeights(LLVMBuildCondBr(g.b, isMarked(g, word), copyBB, contBB)!, taken: 1, notTaken: 1 << 20)

        LLVMPositionBuilderAtEnd(g.b, copyBB)
        trapIfExclusive(g, word)
        let len = count(g, buf)
        let emptyBB = LLVMGetInsertBlock(g.b)!
        let fullBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "uniq.full")!
        LLVMBuildCondBr(g.b, LLVMBuildICmp(g.b, LLVMIntEQ, len, const(g, 0), "uniq.empty")!, contBB, fullBB)
        LLVMPositionBuilderAtEnd(g.b, fullBB)
        let typeId = LLVMBuildAnd(g.b, word, const(g, 0xFFFF_FFFF), "uniq.typeid")!
        let newBuf = copy(g, buf, header: typeId, count: len, cap: len, elem: elem, stride: stride,
                          marking: g.e.holdsArrays(elem) ? len : nil, span)
        noteCopy(g, LLVMBuildMul(g.b, len, stride, "uniq.copied"))
        let copiedBB = LLVMGetInsertBlock(g.b)!
        LLVMBuildBr(g.b, contBB)

        LLVMPositionBuilderAtEnd(g.b, contBB)
        return phi(g, [(buf, fromBB), (buf, emptyBB), (newBuf, copiedBB)], "uniq.buf")
    }

    // A fresh buffer with `header` (a descriptor, no copy-on-write bits), `cap` and `count`, holding the first
    // `count` elements of `buf`. The allocation is a statepoint, so `buf` is relocated across it; the copy is a
    // gc-leaf `memcpy` on the relocated pointers, and needs no barrier, since the new buffer is young. The buffers
    // the first `marking` elements hold, now held by both, are marked shared (`markElements`).
    private static func copy(_ g: SSAIRToLLVM, _ buf: LLVMValueRef, header: LLVMValueRef, count: LLVMValueRef,
                             cap: LLVMValueRef, elem: Type, stride: LLVMValueRef, marking: LLVMValueRef?,
                             _ span: Span) -> LLVMValueRef {
        let start = const(g, g.e.arrayElementStart)
        let newBuf = g.e.rtAllocManaged(LLVMBuildAdd(g.b, start, LLVMBuildMul(g.b, cap, stride, "cow.nb"), "cow.bytes"))
        g.e.tagArrayHeader(LLVMBuildStore(g.b, header, newBuf)!)
        g.e.tagArrayHeader(LLVMBuildStore(g.b, cap, g.e.gepByte(newBuf, const(g, 8)))!)
        g.e.tagArrayHeader(LLVMBuildStore(g.b, count, g.e.gepByte(newBuf, const(g, g.e.arrayCountOffset)))!)
        let (memcpy, mty) = g.e.runtimeFn("memcpy", ret: g.e.i8ptr, params: [g.e.i8ptr, g.e.i8ptr, g.e.i64], varArg: false)
        _ = g.e.buildCall(memcpy, mty, [g.e.toUnmanaged(g.e.gepByte(newBuf, start)),
                                        g.e.toUnmanaged(g.e.gepByte(buf, start)),
                                        LLVMBuildMul(g.b, count, stride, "cow.copy")])
        if let marking { markElements(g, newBuf, marking, elem, stride, span) }
        return newBuf
    }

    // Count a copy of `bytes` bytes of elements for the copy report (`rtCopyNote`, which returns at once when the
    // report is off or `bytes` is 0). Its site is the call's return address, in the function doing the mutation. The
    // call is gc-leaf, so it carries no shaped-root bundle, as the exclusive trap's does not.
    private static func noteCopy(_ g: SSAIRToLLVM, _ bytes: LLVMValueRef) {
        let note = g.e.runtimePreludeFn("rtCopyNote", ret: g.e.voidTy, params: [g.e.i64])
        let pending = g.e.pendingDeopt
        g.e.pendingDeopt = nil
        g.e.markCallGCLeaf(g.e.buildCall(note.fn, note.ty, [bytes])!)
        g.e.pendingDeopt = pending
    }

    // Mark the buffers the first `n` elements of `buf` hold (`markBuffers`, element by element). The loop takes no
    // stop, so `buf` holds still across it.
    private static func markElements(_ g: SSAIRToLLVM, _ buf: LLVMValueRef, _ n: LLVMValueRef, _ elem: Type,
                                     _ stride: LLVMValueRef, _ span: Span) {
        guard let fn = g.e.currentFn else { return }
        let fromBB = LLVMGetInsertBlock(g.b)!
        let headBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "cow.elems")!
        let bodyBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "cow.elem")!
        let doneBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "cow.elemsdone")!
        LLVMBuildBr(g.b, headBB)
        LLVMPositionBuilderAtEnd(g.b, headBB)
        let i = LLVMBuildPhi(g.b, g.e.i64, "cow.i")!
        LLVMBuildCondBr(g.b, LLVMBuildICmp(g.b, LLVMIntULT, i, n, "cow.more")!, bodyBB, doneBB)
        LLVMPositionBuilderAtEnd(g.b, bodyBB)
        let addr = g.e.gepByte(buf, LLVMBuildAdd(g.b, const(g, g.e.arrayElementStart),
                                                 LLVMBuildMul(g.b, i, stride, "cow.mul"), "cow.off")!)
        if g.heldByBuffer(elem) { g.markBuffers(addr, elem, span) } else { g.markBuffersAt(addr, elem, span) }
        let next = LLVMBuildAdd(g.b, i, const(g, 1), "cow.next")!
        let latchBB = LLVMGetInsertBlock(g.b)!
        LLVMBuildBr(g.b, headBB)
        var vals: [LLVMValueRef?] = [const(g, 0), next]
        var blocks: [LLVMBasicBlockRef?] = [fromBB, latchBB]
        LLVMAddIncoming(i, &vals, &blocks, 2)
        LLVMPositionBuilderAtEnd(g.b, doneBB)
    }

    // Set the shared bit in buffer `buf`'s header unless it is set: a relaxed load, then a relaxed atomic `or`,
    // since two fibers may mark one inner buffer at once. The static empty buffer carries the bit, so it is never
    // written.
    // A buffer a mutating call is writing in place carries the exclusive bit, and is never shared then: marking it traps,
    // on the path that sets the bit.
    static func markShared(_ g: SSAIRToLLVM, _ buf: LLVMValueRef) {
        guard let fn = g.e.currentFn else { return }
        let bit = const(g, bufferSharedBit)
        let header = loadHeader(g, buf, "mark.header")
        let isSet = LLVMBuildICmp(g.b, LLVMIntNE, LLVMBuildAnd(g.b, header, bit, "mark.bit"), const(g, 0), "mark.set")!
        let markBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "mark.set")!
        let doneBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "mark.done")!
        LLVMBuildCondBr(g.b, isSet, doneBB, markBB)
        LLVMPositionBuilderAtEnd(g.b, markBB)
        trapIfExclusive(g, header)
        _ = LLVMBuildAtomicRMW(g.b, LLVMAtomicRMWBinOpOr, buf, bit, LLVMAtomicOrderingMonotonic, 0)
        LLVMBuildBr(g.b, doneBB)
        LLVMPositionBuilderAtEnd(g.b, doneBB)
    }

    // Lend buffer `buf` to a call: set its lent bit when it carries neither the shared nor the lent bit, and return
    // whether this set it (an `i1`, the token `unlend` takes). A relaxed atomic `or`, as marking is.
    static func lend(_ g: SSAIRToLLVM, _ buf: LLVMValueRef) -> LLVMValueRef? {
        guard let fn = g.e.currentFn else { return nil }
        let bits = LLVMBuildAnd(g.b, loadHeader(g, buf, "lend.header"), const(g, bufferSharedBit | bufferLentBit), "lend.bits")!
        let free = LLVMBuildICmp(g.b, LLVMIntEQ, bits, const(g, 0), "lend.free")!
        let setBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "lend.set")!
        let doneBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "lend.done")!
        LLVMBuildCondBr(g.b, free, setBB, doneBB)
        LLVMPositionBuilderAtEnd(g.b, setBB)
        _ = LLVMBuildAtomicRMW(g.b, LLVMAtomicRMWBinOpOr, buf, const(g, bufferLentBit), LLVMAtomicOrderingMonotonic, 0)
        LLVMBuildBr(g.b, doneBB)
        LLVMPositionBuilderAtEnd(g.b, doneBB)
        return free
    }

    // End a lend: clear `buf`'s lent bit when `token` says the lend set it. A relaxed atomic `and`, so a shared bit
    // another fiber sets meanwhile stays.
    static func unlend(_ g: SSAIRToLLVM, _ buf: LLVMValueRef, _ token: LLVMValueRef) {
        guard let fn = g.e.currentFn else { return }
        let clearBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "unlend.clear")!
        let doneBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "unlend.done")!
        LLVMBuildCondBr(g.b, token, clearBB, doneBB)
        LLVMPositionBuilderAtEnd(g.b, clearBB)
        _ = LLVMBuildAtomicRMW(g.b, LLVMAtomicRMWBinOpAnd, buf, const(g, ~bufferLentBit), LLVMAtomicOrderingMonotonic, 0)
        LLVMBuildBr(g.b, doneBB)
        LLVMPositionBuilderAtEnd(g.b, doneBB)
    }

    // Begin a mutating call's window on buffer `buf`, which the call writes in place (`c-types.md` §3.6): set its
    // exclusive bit. A relaxed atomic `or`, as marking is.
    static func beginExclusive(_ g: SSAIRToLLVM, _ buf: LLVMValueRef) {
        _ = LLVMBuildAtomicRMW(g.b, LLVMAtomicRMWBinOpOr, buf, const(g, bufferExclusiveBit), LLVMAtomicOrderingMonotonic, 0)
    }

    // End the window: trap unless the place still holds `buf` (`current`, its buffer read again after the call, when
    // other code could assign the place), then clear the exclusive bit with a relaxed atomic `and`, so a bit another
    // fiber sets meanwhile stays.
    static func endExclusive(_ g: SSAIRToLLVM, _ buf: LLVMValueRef, current: LLVMValueRef?) {
        if let current, let fn = g.e.currentFn {
            let trapBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "excl.moved")!
            let okBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "excl.held")!
            let held = LLVMBuildICmp(g.b, LLVMIntEQ, current, buf, "excl.same")!
            g.e.setBranchWeights(LLVMBuildCondBr(g.b, held, okBB, trapBB)!, taken: 1 << 20, notTaken: 1)
            LLVMPositionBuilderAtEnd(g.b, trapBB)
            exclusiveTrap(g)
            LLVMPositionBuilderAtEnd(g.b, okBB)
        }
        _ = LLVMBuildAtomicRMW(g.b, LLVMAtomicRMWBinOpAnd, buf, const(g, ~bufferExclusiveBit), LLVMAtomicOrderingMonotonic, 0)
    }

    // A buffer's header word, read relaxed: another fiber may set a copy-on-write bit in it at the same time.
    private static func loadHeader(_ g: SSAIRToLLVM, _ buf: LLVMValueRef, _ name: String) -> LLVMValueRef {
        let word = LLVMBuildLoad2(g.b, g.e.i64, buf, name)!
        g.e.tagArrayHeader(word)
        LLVMSetOrdering(word, LLVMAtomicOrderingMonotonic)
        LLVMSetAlignment(word, 8)
        return word
    }

    // Whether header word `word` carries any copy-on-write bit.
    private static func isMarked(_ g: SSAIRToLLVM, _ word: LLVMValueRef) -> LLVMValueRef {
        let mask = const(g, bufferSharedBit | bufferLentBit | bufferExclusiveBit)
        return LLVMBuildICmp(g.b, LLVMIntNE, LLVMBuildAnd(g.b, word, mask, "cow.bits"), const(g, 0), "cow.marked")!
    }

    // Trap when header word `word` carries the exclusive bit: a mutation that runs unseen code is writing the
    // buffer, so copying it now would hand out a buffer that is still changing.
    private static func trapIfExclusive(_ g: SSAIRToLLVM, _ word: LLVMValueRef) {
        guard let fn = g.e.currentFn else { return }
        let bit = LLVMBuildAnd(g.b, word, const(g, bufferExclusiveBit), "cow.excl")!
        let trapBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "cow.trap")!
        let okBB = LLVMAppendBasicBlockInContext(g.ctx, fn, "cow.ok")!
        g.e.setBranchWeights(LLVMBuildCondBr(g.b, LLVMBuildICmp(g.b, LLVMIntNE, bit, const(g, 0), "cow.inuse")!,
                                             trapBB, okBB)!, taken: 1, notTaken: 1 << 20)
        LLVMPositionBuilderAtEnd(g.b, trapBB)
        exclusiveTrap(g)
        LLVMPositionBuilderAtEnd(g.b, okBB)
    }

    // A call of `rtExclusiveTrap`, then `unreachable`. The call is gc-leaf, so it carries no shaped-root bundle, even
    // where one is pending: marking can be emitted into a value witness while the function that asked for it is being
    // lowered.
    private static func exclusiveTrap(_ g: SSAIRToLLVM) {
        let trap = g.e.runtimePreludeFn("rtExclusiveTrap", ret: g.e.voidTy, params: [])
        let pending = g.e.pendingDeopt
        g.e.pendingDeopt = nil
        g.e.markCallGCLeaf(g.e.buildCall(trap.fn, trap.ty, [])!)
        g.e.pendingDeopt = pending
        LLVMBuildUnreachable(g.b)
    }

    // A φ of buffers; each is the start of its object, so the φ is a base for the statepoint rewrite.
    private static func phi(_ g: SSAIRToLLVM, _ incoming: [(LLVMValueRef, LLVMBasicBlockRef)], _ name: String) -> LLVMValueRef {
        let p = LLVMBuildPhi(g.b, g.e.p1, name)!
        g.e.markBaseValue(p)
        var vals: [LLVMValueRef?] = incoming.map(\.0)
        var blocks: [LLVMBasicBlockRef?] = incoming.map(\.1)
        LLVMAddIncoming(p, &vals, &blocks, UInt32(incoming.count))
        return p
    }

    private static func const(_ g: SSAIRToLLVM, _ v: Int) -> LLVMValueRef { LLVMConstInt(g.e.i64, UInt64(v), 0)! }
    private static func const(_ g: SSAIRToLLVM, _ v: UInt64) -> LLVMValueRef { LLVMConstInt(g.e.i64, v, 0)! }
}

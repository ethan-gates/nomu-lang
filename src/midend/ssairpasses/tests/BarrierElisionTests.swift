import support
import XCTest
import ssair
@testable import ssairpasses

// Barrier elision drops a barrier into an object allocated earlier in the block with no safepoint between, and one
// into a frame slot.
final class BarrierElisionTests: XCTestCase {
    private let sp = Span(startOffset: 0, endOffset: 0, map: nil)
    private func v(_ id: Int, _ t: Type) -> SSAValue { SSAValue(id: id, type: t) }
    private let c = Type.named("C", .class_), d = Type.named("D", .class_)

    // Two objects: the first stored into right after its allocation, the second after a call.
    private func module() -> SSAModule {
        let val = v(0, d)
        let a = v(1, c), fa = v(2, d)
        let b = v(3, c), fb = v(4, d)
        let bb = SSABlock(id: 0, params: [], insts: [
            SSAInst(result: a, kind: .alloc(c), span: sp),
            SSAInst(result: fa, kind: .fieldAddr(base: a, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: a, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: fa, value: val), span: sp),
            SSAInst(result: b, kind: .alloc(c), span: sp),
            SSAInst(result: nil, kind: .call(SSACall(kind: .direct("g"), args: [])), span: sp),   // safepoint
            SSAInst(result: fb, kind: .fieldAddr(base: b, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: b, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: fb, value: val), span: sp),
        ], terminator: SSATerm(kind: .ret(nil), span: sp))
        return SSAModule(functions: [SSAFunction(name: "f", params: [val], returnType: .void, blocks: [bb],
                                                 isMutating: false, span: sp)])
    }

    private func barriered(_ m: SSAModule) -> [Int] {
        m.functions[0].blocks[0].insts.compactMap {
            if case .writeBarrier(let object, _) = $0.kind { return object.id }
            return nil
        }
    }

    func testDropsBarrierIntoFreshObjectOnly() {
        var m = module()
        BarrierElision().run(&m)
        XCTAssertEqual(barriered(m), [3])   // the store after the call keeps its barrier
        XCTAssertEqual(verifySSAIR(m), [])
    }

    // An inlined mutating method's store into its caller's slot, in a later block and after a safepoint: the
    // slot's barrier goes, a heap object's stays.
    func testDropsBarrierIntoFrameSlot() {
        let s = Type.named("S", .struct_)
        let val = v(0, d), obj = v(1, c)
        let slot = v(2, s), fs = v(3, d), fo = v(4, d)
        let entry = SSABlock(id: 0, params: [], insts: [
            SSAInst(result: slot, kind: .stackAlloc(s), span: sp),
        ], terminator: SSATerm(kind: .br(target: 1, args: []), span: sp))
        let body = SSABlock(id: 1, params: [], insts: [
            SSAInst(result: nil, kind: .call(SSACall(kind: .direct("g"), args: [])), span: sp),   // safepoint
            SSAInst(result: fs, kind: .fieldAddr(base: slot, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: slot, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: fs, value: val), span: sp),
            SSAInst(result: fo, kind: .fieldAddr(base: obj, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: obj, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: fo, value: val), span: sp),
        ], terminator: SSATerm(kind: .ret(nil), span: sp))
        var m = SSAModule(functions: [SSAFunction(name: "f", params: [val, obj], returnType: .void,
                                                  blocks: [entry, body], isMutating: false, span: sp)])
        BarrierElision().run(&m)
        let kept = m.functions[0].blocks[1].insts.compactMap { inst -> Int? in
            if case .writeBarrier(let object, _) = inst.kind { return object.id }
            return nil
        }
        XCTAssertEqual(kept, [1])
        XCTAssertEqual(verifySSAIR(m), [])
    }

    private func barriers(_ m: SSAModule) -> [Int] {
        m.functions[0].blocks.flatMap { $0.insts }.compactMap {
            if case .writeBarrier(let object, _) = $0.kind { return object.id }
            return nil
        }
    }

    // A receiver that is a field of a local struct: its owner is an address into the slot. And a slot carried
    // through block parameters: a loop's parameter receiving it and itself, whose barrier goes, and a join of it
    // and an address into a heap object, whose barrier stays.
    func testDropsBarrierIntoAddressIntoFrame() {
        let outer = Type.named("Outer", .struct_), inner = Type.named("Inner", .struct_)
        let val = v(0, d), heap = v(1, c)
        let slot = v(2, outer), field = v(3, inner), leaf = v(4, d)
        let local = v(5, inner), loop = v(6, inner), fl = v(7, d)
        let joined = v(8, inner), fj = v(9, d), flag = v(10, .bool), hf = v(11, inner)
        let entry = SSABlock(id: 0, params: [], insts: [
            SSAInst(result: slot, kind: .stackAlloc(outer), span: sp),
            SSAInst(result: field, kind: .fieldAddr(base: slot, fieldIndex: 0), span: sp),
            SSAInst(result: leaf, kind: .fieldAddr(base: field, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: field, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: leaf, value: val), span: sp),
            SSAInst(result: local, kind: .stackAlloc(inner), span: sp),
        ], terminator: SSATerm(kind: .br(target: 1, args: [local]), span: sp))
        let body = SSABlock(id: 1, params: [loop], insts: [
            SSAInst(result: nil, kind: .call(SSACall(kind: .direct("g"), args: [])), span: sp),   // safepoint
            SSAInst(result: fl, kind: .fieldAddr(base: loop, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: loop, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: fl, value: val), span: sp),
        ], terminator: SSATerm(kind: .condBr(cond: flag, then: 1, thenArgs: [loop], else: 2, elseArgs: []), span: sp))
        let other = SSABlock(id: 2, params: [], insts: [
            SSAInst(result: hf, kind: .fieldAddr(base: heap, fieldIndex: 0), span: sp),
        ], terminator: SSATerm(kind: .condBr(cond: flag, then: 3, thenArgs: [hf], else: 3, elseArgs: [loop]), span: sp))
        let join = SSABlock(id: 3, params: [joined], insts: [
            SSAInst(result: fj, kind: .fieldAddr(base: joined, fieldIndex: 0), span: sp),
            SSAInst(result: nil, kind: .writeBarrier(object: joined, value: val), span: sp),
            SSAInst(result: nil, kind: .store(addr: fj, value: val), span: sp),
        ], terminator: SSATerm(kind: .ret(nil), span: sp))
        var m = SSAModule(functions: [SSAFunction(name: "f", params: [val, heap, flag], returnType: .void,
                                                  blocks: [entry, body, other, join], isMutating: false, span: sp)])
        XCTAssertEqual(frameAddresses(m.functions[0]), [2, 3, 4, 5, 6, 7])
        BarrierElision().run(&m)
        XCTAssertEqual(barriers(m), [8])
        XCTAssertEqual(verifySSAIR(m), [])
    }
}

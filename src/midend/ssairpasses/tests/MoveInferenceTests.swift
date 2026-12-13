import support
import XCTest
import ssair
@testable import ssairpasses

// Move inference turns a copy into a move when the function owns its operand and never uses it again.
final class MoveInferenceTests: XCTestCase {
    private let sp = Span(startOffset: 0, endOffset: 0, map: nil)
    private let arr = Type.array(.int)
    private func v(_ id: Int, _ t: Type) -> SSAValue { SSAValue(id: id, type: t) }
    private func inst(_ r: SSAValue?, _ k: SSAInstKind) -> SSAInst { SSAInst(result: r, kind: k, span: sp) }
    private func copy(_ r: SSAValue, _ of: SSAValue) -> SSAInst { inst(r, .copyValue(of, isMove: false)) }

    private func run(_ f: SSAFunction) -> [Int: Bool] {
        var m = SSAModule(functions: [f])
        MoveInference().run(&m)
        XCTAssertEqual(verifySSAIR(m), [])
        var out: [Int: Bool] = [:]
        for b in m.functions[0].blocks {
            for i in b.insts { if case .copyValue(_, let isMove) = i.kind, let r = i.result { out[r.id] = isMove } }
        }
        return out
    }

    // A literal copied and never used again moves; copied while still used, it is a copy.
    func testLastUseOfOwnedValueMoves() {
        let lit = v(0, arr), c1 = v(1, arr), c2 = v(2, arr)
        let bb = SSABlock(id: 0, params: [], insts: [
            inst(lit, .arrayLit(elements: [], elem: .int)),
            copy(c1, lit),                                                    // `lit` used below: a copy
            inst(nil, .call(SSACall(kind: .direct("use"), args: [lit]))),
            copy(c2, lit),                                                    // the last use: a move
        ], terminator: SSATerm(kind: .ret(c2), span: sp))
        let moves = run(SSAFunction(name: "f", params: [], returnType: arr, blocks: [bb], isMutating: false, span: sp))
        XCTAssertEqual(moves[1], false)
        XCTAssertEqual(moves[2], true)
    }

    // A parameter or a load is held elsewhere, so even its last copy marks.
    func testBorrowedValuesCopy() {
        let p = v(0, arr), addr = v(1, .rawPtr), loaded = v(2, arr), c1 = v(3, arr), c2 = v(4, arr)
        let bb = SSABlock(id: 0, params: [], insts: [
            copy(c1, p),
            inst(loaded, .load(addr)),
            copy(c2, loaded),
        ], terminator: SSATerm(kind: .ret(nil), span: sp))
        let moves = run(SSAFunction(name: "f", params: [p, addr], returnType: .void, blocks: [bb], isMutating: false, span: sp))
        XCTAssertEqual(moves[3], false)
        XCTAssertEqual(moves[4], false)
    }

    // A loop-carried owned value is owned: copied out after the loop, at its last use, it moves. A φ fed by a
    // parameter is borrowed.
    func testPhiOwnership() {
        let lit = v(0, arr), carried = v(1, arr), next = v(2, arr), out = v(3, arr), cond = v(4, .bool)
        let entry = SSABlock(id: 0, params: [], insts: [inst(lit, .arrayLit(elements: [], elem: .int))],
                             terminator: SSATerm(kind: .br(target: 1, args: [lit]), span: sp))
        let loop = SSABlock(id: 1, params: [carried], insts: [
            inst(next, .call(SSACall(kind: .direct("__arrayAppend"), args: [carried]))),
        ], terminator: SSATerm(kind: .condBr(cond: cond, then: 1, thenArgs: [next], else: 2, elseArgs: []), span: sp))
        let exit = SSABlock(id: 2, params: [], insts: [copy(out, next)], terminator: SSATerm(kind: .ret(out), span: sp))
        let owned = run(SSAFunction(name: "f", params: [cond], returnType: arr, blocks: [entry, loop, exit],
                                    isMutating: false, span: sp))
        XCTAssertEqual(owned[3], true)

        let p = v(0, arr), phi = v(1, arr), c = v(2, arr)
        let e2 = SSABlock(id: 0, params: [], insts: [], terminator: SSATerm(kind: .br(target: 1, args: [p]), span: sp))
        let b2 = SSABlock(id: 1, params: [phi], insts: [copy(c, phi)], terminator: SSATerm(kind: .ret(c), span: sp))
        let borrowed = run(SSAFunction(name: "g", params: [p], returnType: arr, blocks: [e2, b2], isMutating: false, span: sp))
        XCTAssertEqual(borrowed[2], false)
    }
}

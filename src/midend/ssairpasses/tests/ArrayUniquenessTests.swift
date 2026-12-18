import support
import ast
import XCTest
import ssair
@testable import ssairpasses

// An array a loop writes and shares with nothing is made unique once before the loop, and the loop's writes skip the
// copy-on-write test (`ArrayUniqueness`). The loops below mirror the IR ssairgen emits for
// `var i = 0; while i < n { a[i] = i; i = i &+ 1 }`: the array a header parameter, each write's result passed back.
final class ArrayUniquenessTests: XCTestCase {
    private let sp = Span(startOffset: 0, endOffset: 0, map: nil)
    private let arr = Type.array(.int)
    private func v(_ id: Int, _ t: Type) -> SSAValue { SSAValue(id: id, type: t) }
    private func i(_ r: SSAValue?, _ k: SSAInstKind) -> SSAInst { SSAInst(result: r, kind: k, span: sp) }
    private func term(_ k: SSATermKind) -> SSATerm { SSATerm(kind: k, span: sp) }
    private func call(_ name: String, _ args: [SSAValue]) -> SSAInstKind { .call(SSACall(kind: .direct(name), args: args)) }

    // `n` is %0. bb0 makes the array %1 and branches to the header bb1(%3 index, %4 array); bb2 is the body, `body`
    // then the step and the back edge passing `carried` for the array; bb3 returns. `extra` blocks join the loop.
    private func loop(_ body: [SSAInst], carried: Int = 10, bodyTerm: SSATermKind? = nil, extra: [SSABlock] = []) -> SSAModule {
        let n = v(0, .int)
        let blocks = [
            SSABlock(id: 0, params: [], insts: [i(v(1, arr), .arrayLit(elements: [], elem: .int)), i(v(2, .int), .constInt(0))],
                     terminator: term(.br(target: 1, args: [v(2, .int), v(1, arr)]))),
            SSABlock(id: 1, params: [v(3, .int), v(4, arr)], insts: [i(v(5, .bool), .binary(.lt, v(3, .int), n))],
                     terminator: term(.condBr(cond: v(5, .bool), then: 2, thenArgs: [], else: 3, elseArgs: []))),
            SSABlock(id: 2, params: [], insts: body + [i(v(20, .int), .constInt(1)), i(v(21, .int), .binary(.wrapAdd, v(3, .int), v(20, .int)))],
                     terminator: term(bodyTerm ?? .br(target: 1, args: [v(21, .int), v(carried, arr)]))),
            SSABlock(id: 3, params: [], insts: [], terminator: term(.ret(v(3, .int)))),
        ] + extra
        return SSAModule(functions: [SSAFunction(name: "f", params: [n], returnType: .int, blocks: blocks, isMutating: false, span: sp)])
    }

    private func calls(_ m: SSAModule, _ name: String) -> Int {
        m.functions[0].blocks.reduce(0) { n, b in
            n + b.insts.filter { if case .call(let c) = $0.kind, case .direct(name) = c.kind { return true }; return false }.count
        }
    }

    private func run(_ m: SSAModule) -> SSAModule {
        var m = m
        ArrayUniqueness().run(&m)
        XCTAssertEqual(verifySSAIR(m), [])
        return m
    }

    private let write = [SSAInst(result: SSAValue(id: 10, type: .array(.int)),
                                 kind: .call(SSACall(kind: .direct("__arraySet"), args: [SSAValue(id: 4, type: .array(.int)),
                                                                                         SSAValue(id: 3, type: .int),
                                                                                         SSAValue(id: 3, type: .int)])),
                                 span: Span(startOffset: 0, endOffset: 0, map: nil))]

    func testWriteLoopMadeUniqueBeforeIt() {
        let m = run(loop(write))
        XCTAssertEqual(calls(m, "__arraySetUnique"), 1)
        XCTAssertEqual(calls(m, "__arraySet"), 0)
        // The entry block makes the array unique and passes that to the header.
        let entry = m.functions[0].blocks[0]
        guard case .call(let c) = entry.insts.last?.kind, case .direct("__arrayUnique") = c.kind, c.args == [v(1, arr)],
              let u = entry.insts.last?.result, case .br(1, let args) = entry.terminator.kind else { return XCTFail("no unique") }
        XCTAssertEqual(args, [v(2, .int), u])
    }

    func testCountIsARead() {
        let m = run(loop([i(v(30, .int), call("__array_count_int", [v(4, arr)]))] + write))
        XCTAssertEqual(calls(m, "__arraySetUnique"), 1)
    }

    func testCopyInLoopKeepsTheTest() {
        let m = run(loop([i(v(30, arr), .copyValue(v(4, arr), isMove: false))] + write))
        XCTAssertEqual(calls(m, "__arraySet"), 1)
        XCTAssertEqual(calls(m, "__arrayUnique"), 0)
    }

    func testCallTakingTheArrayKeepsTheTest() {
        let m = run(loop([i(nil, call("keep", [v(4, arr)]))] + write))
        XCTAssertEqual(calls(m, "__arraySet"), 1)
    }

    func testCallNotTakingTheArrayIsAllowed() {
        let m = run(loop([i(nil, call("log", [v(3, .int)]))] + write))
        XCTAssertEqual(calls(m, "__arraySetUnique"), 1)
    }

    func testStoreThroughElementAddressKeepsTheTest() {
        let m = run(loop([i(v(30, .int), .elementAddr(base: v(4, arr), index: v(3, .int))),
                          i(nil, .store(addr: v(30, .int), value: v(3, .int)))] + write))
        XCTAssertEqual(calls(m, "__arraySet"), 1)
    }

    func testElementReadIsAllowed() {
        let m = run(loop([i(v(30, .int), .elementAddr(base: v(4, arr), index: v(3, .int))),
                          i(v(31, .int), .load(v(30, .int)))] + write))
        XCTAssertEqual(calls(m, "__arraySetUnique"), 1)
    }

    // Another array replaces it at the back edge.
    func testReplacedArrayKeepsTheTest() {
        let m = run(loop(write + [i(v(11, arr), .arrayLit(elements: [], elem: .int))], carried: 11))
        XCTAssertEqual(calls(m, "__arraySet"), 1)
    }

    // A write on one arm of a branch: no write runs on every iteration.
    func testConditionalWriteKeepsTheTest() {
        // bb2 branches to bb4 (writes) or bb5 (does not); both join bb6, whose parameter carries the array back.
        let m = run(loop([], bodyTerm: .condBr(cond: v(5, .bool), then: 4, thenArgs: [], else: 5, elseArgs: []), extra: [
            SSABlock(id: 4, params: [], insts: write, terminator: term(.br(target: 6, args: [v(10, arr)]))),
            SSABlock(id: 5, params: [], insts: [], terminator: term(.br(target: 6, args: [v(4, arr)]))),
            SSABlock(id: 6, params: [v(12, arr)], insts: [], terminator: term(.br(target: 1, args: [v(21, .int), v(12, arr)]))),
        ]))
        XCTAssertEqual(calls(m, "__arraySet"), 1)
        XCTAssertEqual(calls(m, "__arrayUnique"), 0)
    }

    // A write on both arms joins the same array: each arm writes, so one runs on every iteration only through the
    // join; neither arm's block dominates the back edge, so the loop keeps its tests.
    func testWriteOnBothArmsKeepsTheTest() {
        let other = [SSAInst(result: v(11, arr), kind: call("__arraySet", [v(4, arr), v(3, .int), v(2, .int)]), span: sp)]
        let m = run(loop([], bodyTerm: .condBr(cond: v(5, .bool), then: 4, thenArgs: [], else: 5, elseArgs: []), extra: [
            SSABlock(id: 4, params: [], insts: write, terminator: term(.br(target: 6, args: [v(10, arr)]))),
            SSABlock(id: 5, params: [], insts: other, terminator: term(.br(target: 6, args: [v(11, arr)]))),
            SSABlock(id: 6, params: [v(12, arr)], insts: [], terminator: term(.br(target: 1, args: [v(21, .int), v(12, arr)]))),
        ]))
        XCTAssertEqual(calls(m, "__arraySet"), 2)
    }

    // A write after the join runs on every iteration; the arms only read.
    func testWriteAfterJoinIsMadeUnique() {
        let joined = [SSAInst(result: v(13, arr), kind: call("__arraySet", [v(12, arr), v(3, .int), v(3, .int)]), span: sp)]
        let m = run(loop([], bodyTerm: .condBr(cond: v(5, .bool), then: 4, thenArgs: [], else: 5, elseArgs: []), extra: [
            SSABlock(id: 4, params: [], insts: [], terminator: term(.br(target: 6, args: [v(4, arr)]))),
            SSABlock(id: 5, params: [], insts: [], terminator: term(.br(target: 6, args: [v(4, arr)]))),
            SSABlock(id: 6, params: [v(12, arr)], insts: joined, terminator: term(.br(target: 1, args: [v(21, .int), v(13, arr)]))),
        ]))
        XCTAssertEqual(calls(m, "__arraySetUnique"), 1)
        XCTAssertEqual(calls(m, "__arrayUnique"), 1)
    }

    // A nest: the inner loop writes the array, and so does the outer loop after it. The inner header's parameter is
    // fed by the outer value and by its own write, so it belongs to the array; the outer loop takes both writes and
    // makes the array unique once, before it.
    func testOuterLoopCoversItsInnerWriteLoop() {
        let n = v(0, .int), one = v(20, .int)
        let set = { (r: Int, a: Int, i: Int) in self.i(self.v(r, self.arr), self.call("__arraySet", [self.v(a, self.arr), self.v(i, .int), self.v(i, .int)])) }
        let blocks = [
            SSABlock(id: 0, params: [], insts: [i(v(1, arr), .arrayLit(elements: [], elem: .int)), i(v(2, .int), .constInt(0)),
                                                i(one, .constInt(1))],
                     terminator: term(.br(target: 1, args: [v(2, .int), v(1, arr)]))),
            SSABlock(id: 1, params: [v(3, .int), v(4, arr)], insts: [i(v(5, .bool), .binary(.lt, v(3, .int), n))],
                     terminator: term(.condBr(cond: v(5, .bool), then: 2, thenArgs: [], else: 7, elseArgs: []))),
            SSABlock(id: 2, params: [], insts: [i(v(6, .int), .constInt(0))], terminator: term(.br(target: 3, args: [v(6, .int), v(4, arr)]))),
            SSABlock(id: 3, params: [v(7, .int), v(8, arr)], insts: [i(v(9, .bool), .binary(.lt, v(7, .int), n))],
                     terminator: term(.condBr(cond: v(9, .bool), then: 4, thenArgs: [], else: 5, elseArgs: []))),
            SSABlock(id: 4, params: [], insts: [set(10, 8, 7), i(v(11, .int), .binary(.wrapAdd, v(7, .int), one))],
                     terminator: term(.br(target: 3, args: [v(11, .int), v(10, arr)]))),
            SSABlock(id: 5, params: [], insts: [set(12, 8, 3), i(v(13, .int), .binary(.wrapAdd, v(3, .int), one))],
                     terminator: term(.br(target: 1, args: [v(13, .int), v(12, arr)]))),
            SSABlock(id: 7, params: [], insts: [], terminator: term(.ret(v(3, .int)))),
        ]
        let m = run(SSAModule(functions: [SSAFunction(name: "f", params: [n], returnType: .int, blocks: blocks,
                                                      isMutating: false, span: sp)]))
        XCTAssertEqual(calls(m, "__arraySetUnique"), 2)
        XCTAssertEqual(calls(m, "__arrayUnique"), 1)
        guard case .call(let c)? = m.functions[0].blocks[0].insts.last?.kind, case .direct("__arrayUnique") = c.kind else {
            return XCTFail("the outer loop's array is made unique before it")
        }
    }
}

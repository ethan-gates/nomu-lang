import support
import XCTest
import ssair
@testable import ssairpasses

// Known-constructor threading: an edge passing a `makeEnum` to a block that switches on it at once goes to the case,
// and a value built and matched at once is never built. A join that is a loop header, or whose parameter is read
// where no case dominates, is left alone.
final class ConstructorThreadingTests: XCTestCase {
    private let sp = Span(startOffset: 0, endOffset: 0, map: nil)
    private let opt = Type.named("Opt", .enum_)
    private func v(_ id: Int, _ t: Type) -> SSAValue { SSAValue(id: id, type: t) }
    private func inst(_ r: SSAValue?, _ k: SSAInstKind) -> SSAInst { SSAInst(result: r, kind: k, span: sp) }
    private func term(_ k: SSATermKind) -> SSATerm { SSATerm(kind: k, span: sp) }
    private func block(_ id: Int, _ params: [SSAValue] = [], _ insts: [SSAInst], _ t: SSATermKind) -> SSABlock {
        SSABlock(id: id, params: params, insts: insts, terminator: term(t))
    }
    private func module(_ params: [SSAValue], _ blocks: [SSABlock]) -> SSAModule {
        SSAModule(functions: [SSAFunction(name: "f", params: params, returnType: .int, blocks: blocks,
                                          isMutating: false, span: sp)])
    }
    // The join of an inlined `next()`: `.none` from one branch, `.some(x)` from the other, then the switch.
    private func join(_ id: Int, _ subject: SSAValue, _ tag: SSAValue, some: Int, none: Int) -> SSABlock {
        block(id, [subject], [inst(tag, .enumTag(subject))],
              .switchOn(scrutinee: tag, cases: [SSASwitchCase(value: 0, target: some, args: []),
                                                SSASwitchCase(value: 1, target: none, args: [])],
                        defaultTarget: 6, defaultArgs: []))
    }
    private func kinds(_ m: SSAModule) -> [String] {
        m.functions[0].blocks.flatMap { $0.insts }.map { "\($0.kind)".components(separatedBy: "(")[0] }
    }

    func testThreadsEachEdgeToItsCaseAndForwardsThePayload() {
        let x = v(0, .int), flag = v(1, .bool), none = v(2, opt), some = v(3, opt), j = v(4, opt), tag = v(5, .int)
        let read = v(6, .int), zero = v(7, .int)
        var m = module([x, flag], [
            block(0, [], [], .condBr(cond: flag, then: 1, thenArgs: [], else: 2, elseArgs: [])),
            block(1, [], [inst(none, .makeEnum(opt, caseIndex: 1, fields: []))], .br(target: 3, args: [none])),
            block(2, [], [inst(some, .makeEnum(opt, caseIndex: 0, fields: [x]))], .br(target: 3, args: [some])),
            join(3, j, tag, some: 4, none: 5),
            block(4, [], [inst(read, .extractPayload(base: j, caseIndex: 0, fieldIndex: 0))], .ret(read)),
            block(5, [], [inst(zero, .constInt(0))], .ret(zero)),
            block(6, [], [], .unreachable),
        ])
        ConstructorThreading().run(&m)
        let f = m.functions[0]
        XCTAssertEqual(f.blocks.map(\.id), [0, 1, 2, 4, 5], "the join and the default no edge reaches go")
        XCTAssertEqual(kinds(m), ["constInt"], "no enum is built or read")
        guard case .br(let t1, _) = f.blocks[1].terminator.kind, case .br(let t2, let a2) = f.blocks[2].terminator.kind
        else { return XCTFail("branches") }
        XCTAssertEqual(t1, 5)
        XCTAssertEqual(t2, 4)
        XCTAssertEqual(a2.map(\.id), [x.id], "the payload field goes in place of the enum")
        XCTAssertEqual(f.blocks[3].params.map(\.type), [.int])
        XCTAssertEqual(verifySSAIR(m), [])
    }

    // One edge passes an enum of unknown case: it keeps the join, and the case takes the enum from both.
    func testKeepsTheJoinForAnEdgeOfUnknownCase() {
        let x = v(0, .int), flag = v(1, .bool), unknown = v(2, opt), some = v(3, opt), j = v(4, opt), tag = v(5, .int)
        let read = v(6, .int), zero = v(7, .int)
        var m = module([x, flag, unknown], [
            block(0, [], [], .condBr(cond: flag, then: 1, thenArgs: [], else: 2, elseArgs: [])),
            block(1, [], [], .br(target: 3, args: [unknown])),
            block(2, [], [inst(some, .makeEnum(opt, caseIndex: 0, fields: [x]))], .br(target: 3, args: [some])),
            join(3, j, tag, some: 4, none: 5),
            block(4, [], [inst(read, .extractPayload(base: j, caseIndex: 0, fieldIndex: 0))], .ret(read)),
            block(5, [], [inst(zero, .constInt(0))], .ret(zero)),
            block(6, [], [], .unreachable),
        ])
        ConstructorThreading().run(&m)
        let f = m.functions[0]
        XCTAssertEqual(f.blocks.map(\.id), [0, 1, 2, 3, 4, 5, 6])
        guard case .br(let t2, let a2) = f.blocks[2].terminator.kind else { return XCTFail("branch") }
        XCTAssertEqual(t2, 4)
        XCTAssertEqual(a2.map(\.id), [some.id])
        XCTAssertEqual(f.blocks[4].params.count, 1, "the case reads the enum it takes")
        guard case .extractPayload(let base, _, _) = f.blocks[4].insts[0].kind else { return XCTFail("read") }
        XCTAssertEqual(base.id, f.blocks[4].params[0].id)
        XCTAssertEqual(verifySSAIR(m), [])
    }

    // A join that is a loop header: threading would bypass its poll.
    func testLeavesALoopHeader() {
        let x = v(0, .int), first = v(2, opt), again = v(3, opt), j = v(4, opt), tag = v(5, .int), zero = v(7, .int)
        var m = module([x], [
            block(0, [], [inst(first, .makeEnum(opt, caseIndex: 0, fields: [x]))], .br(target: 3, args: [first])),
            join(3, j, tag, some: 4, none: 5),
            block(4, [], [inst(again, .makeEnum(opt, caseIndex: 1, fields: []))], .br(target: 3, args: [again])),
            block(5, [], [inst(zero, .constInt(0))], .ret(zero)),
            block(6, [], [], .unreachable),
        ])
        let before = m.functions[0].blocks.map(\.id)
        ConstructorThreading().run(&m)
        XCTAssertEqual(m.functions[0].blocks.map(\.id), before)
        XCTAssertEqual(kinds(m).filter { $0 == "makeEnum" }.count, 2)
    }

    // The join's enum is read after the cases meet again, where no case dominates.
    func testLeavesAJoinReadPastItsCases() {
        let x = v(0, .int), flag = v(1, .bool), none = v(2, opt), some = v(3, opt), j = v(4, opt), tag = v(5, .int)
        let again = v(8, .int)
        var m = module([x, flag], [
            block(0, [], [], .condBr(cond: flag, then: 1, thenArgs: [], else: 2, elseArgs: [])),
            block(1, [], [inst(none, .makeEnum(opt, caseIndex: 1, fields: []))], .br(target: 3, args: [none])),
            block(2, [], [inst(some, .makeEnum(opt, caseIndex: 0, fields: [x]))], .br(target: 3, args: [some])),
            join(3, j, tag, some: 4, none: 5),
            block(4, [], [], .br(target: 7, args: [])),
            block(5, [], [], .br(target: 7, args: [])),
            block(6, [], [], .unreachable),
            block(7, [], [inst(again, .enumTag(j))], .ret(again)),
        ])
        let before = m.functions[0].blocks.map(\.id)
        ConstructorThreading().run(&m)
        XCTAssertEqual(m.functions[0].blocks.map(\.id), before)
    }
}

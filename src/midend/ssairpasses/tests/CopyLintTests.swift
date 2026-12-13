import support
import XCTest
import ssair
@testable import ssairpasses

// The copy lint: a warning at a write whose buffer a copy in the same function marked, none for a move or for a
// buffer the function built after the copy, a loop's copy named as one on every iteration, and nothing for a
// write outside the module's files.
final class CopyLintTests: XCTestCase {
    private let map = SourceMap(name: "m.nomu", bytes: Array(String(repeating: "x", count: 40).utf8))
    private let other = SourceMap(name: "other.nomu", bytes: Array(String(repeating: "x", count: 40).utf8))
    private func at(_ offset: Int, _ m: SourceMap? = nil) -> Span { Span(startOffset: offset, endOffset: offset + 1, map: m ?? map) }
    private func v(_ id: Int, _ t: Type) -> SSAValue { SSAValue(id: id, type: t) }
    private let arr = Type.array(.int)

    private func lint(_ f: SSAFunction) -> [Diagnostic] {
        let sink = DiagnosticSink()
        var m = SSAModule(functions: [f])
        CopyLint(ownFiles: ["m.nomu"], into: sink).run(&m)
        return sink.diagnostics
    }

    // `var m = xs; m.append(1)` with `xs` a parameter, the copy a move or not, the append at `write`.
    private func appendToCopy(isMove: Bool, write: Span? = nil) -> SSAFunction {
        let xs = v(0, arr), copy = v(1, arr), one = v(2, .int), out = v(3, arr)
        return SSAFunction(name: "f", params: [xs], returnType: .void, blocks: [
            SSABlock(id: 0, params: [], insts: [
                SSAInst(result: copy, kind: .copyValue(xs, isMove: isMove), span: at(1)),
                SSAInst(result: one, kind: .constInt(1), span: at(2)),
                SSAInst(result: out, kind: .call(SSACall(kind: .direct("__arrayAppend"), args: [copy, one])),
                        span: write ?? at(3)),
            ], terminator: SSATerm(kind: .ret(nil), span: at(4)))
        ], isMutating: false, span: at(0))
    }

    func testCopyOfParameterThenAppend() {
        let d = lint(appendToCopy(isMove: false))
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d.first?.severity, .warning)
        XCTAssertEqual(d.first?.span.startOffset, 3)
        XCTAssertEqual(d.first?.message, "this append copies the array: it is a copy, made at 1:2, of a parameter the caller still holds")
    }

    func testMoveIsQuiet() {
        XCTAssertTrue(lint(appendToCopy(isMove: true)).isEmpty)
    }

    func testWriteOutsideTheModuleIsQuiet() {
        XCTAssertTrue(lint(appendToCopy(isMove: false, write: at(3, other))).isEmpty)
    }

    // `var b = a; b = [2]; b.append(3)`: the write is on a buffer built after the copy.
    func testReplacedCopyIsQuiet() {
        let a = v(0, arr), copy = v(1, arr), lit = v(2, arr), three = v(3, .int), out = v(4, arr)
        let f = SSAFunction(name: "f", params: [a], returnType: .void, blocks: [
            SSABlock(id: 0, params: [], insts: [
                SSAInst(result: copy, kind: .copyValue(a, isMove: false), span: at(1)),
                SSAInst(result: lit, kind: .arrayLit(elements: [], elem: .int), span: at(2)),
                SSAInst(result: three, kind: .constInt(3), span: at(3)),
                SSAInst(result: out, kind: .call(SSACall(kind: .direct("__arrayAppend"), args: [lit, three])), span: at(4)),
            ], terminator: SSATerm(kind: .ret(nil), span: at(5)))
        ], isMutating: false, span: at(0))
        XCTAssertTrue(lint(f).isEmpty)
    }

    // A copy and its write in a loop body copy on every iteration; the original, written after the loop, copies too.
    func testCopyInLoopAndWriteToOriginal() {
        let xs = v(0, arr), go = v(1, .bool), copy = v(2, arr), one = v(3, .int), out = v(4, arr), after = v(5, arr)
        let f = SSAFunction(name: "f", params: [xs, go], returnType: .void, blocks: [
            SSABlock(id: 0, params: [], insts: [], terminator: SSATerm(kind: .br(target: 1, args: []), span: at(1))),
            SSABlock(id: 1, params: [], insts: [
                SSAInst(result: copy, kind: .copyValue(xs, isMove: false), span: at(2)),
                SSAInst(result: one, kind: .constInt(1), span: at(3)),
                SSAInst(result: out, kind: .call(SSACall(kind: .direct("__arrayAppend"), args: [copy, one])), span: at(4)),
            ], terminator: SSATerm(kind: .condBr(cond: go, then: 1, thenArgs: [], else: 2, elseArgs: []), span: at(5))),
            SSABlock(id: 2, params: [], insts: [
                SSAInst(result: after, kind: .call(SSACall(kind: .direct("__arraySet"), args: [xs, one, one])), span: at(6)),
            ], terminator: SSATerm(kind: .ret(nil), span: at(7))),
        ], isMutating: false, span: at(0))
        let d = lint(f)
        XCTAssertEqual(d.map(\.span.startOffset), [4, 6])
        XCTAssertEqual(d.first?.message,
                       "this append copies the array on every iteration: it is a copy, made at 1:3, of a parameter the caller still holds")
        XCTAssertEqual(d.last?.message, "this assignment copies the array: a copy of it was made at 1:3")
    }
}

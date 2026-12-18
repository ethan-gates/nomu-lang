import XCTest
import parse
import noir
import sema
import support
import midend
import ssairgen
@testable import driver

// The bodies a library ships for importers to inline (task 182): `shippedInlinable` over one module's NOIR and the
// lowering of it, as the compile calls it.
final class InlinableBodiesTests: XCTestCase {
    // The names shipped from `source`, with `exportedTypes` the types the module's interface exports: a function by
    // its name, a method as `Type.method`.
    private func shipped(_ source: String, exportedTypes: Set<String> = []) -> [String] {
        var lexer = Lexer(source, file: "t.nomu")
        var parser = Parser(lexer.tokenize())
        var sema = Sema(parser.parse())
        let result = sema.check()
        XCTAssertFalse(result.diagnostics.hasErrors, result.diagnostics.render())
        let gen = lowerToSSAIR(result.module)
        XCTAssertFalse(gen.diagnostics.hasErrors, gen.diagnostics.render())
        return shippedInlinable(result.module, functions: gen.module.functions, exportedTypes: exportedTypes)
            .flatMap { decl -> [String] in
                switch decl {
                case .funcDecl(let f):   return [f.name]
                case .structDecl(let s): return s.methods.map { "\(s.name).\($0.name)" }
                case .classDecl(let c):  return c.methods.map { "\(c.name).\($0.name)" }
                case .enumDecl(let e):   return e.methods.map { "\(e.name).\($0.name)" }
                default:                 return []
                }
            }
    }

    // Thirteen operations, one block: past the single-block cap of twelve instructions.
    private let large = "return x &* 3 &+ x &* 5 &+ x &* 7 &+ x &* 11 &+ x &* 13 &+ x &* 17 &+ x &* 19"

    // An exported function ships when the inliner's caps admit it; an internal one with no exported caller does not.
    func testExportedSmallFunctionsShip() {
        let out = shipped("""
        package fun small(x: Int) -> Int { return x &+ 1 }
        package fun big(x: Int) -> Int { \(large) }
        fun unused(x: Int) -> Int { return x &+ 2 }
        """)
        XCTAssertEqual(out, ["small"])
    }

    // A non-exported callee ships with its caller when it fits; a caller of one that does not fit stays home.
    func testPrivateCalleesShipWithTheirCaller() {
        let out = shipped("""
        package fun twice(x: Int) -> Int { return helper(x) &+ helper(x) }
        fun helper(x: Int) -> Int { return x &* 2 }
        package fun heavy(x: Int) -> Int { return bulky(x) }
        fun bulky(x: Int) -> Int { \(large) }
        """)
        XCTAssertEqual(out, ["twice", "helper"])
    }

    // An exported type's methods ship inside its declaration, the small ones only; a non-exported type's do not.
    func testMethodsOfExportedTypes() {
        let out = shipped("""
        struct Counter {
            var n: Int
            fun next() -> Int { return n &+ 1 }
            fun heavy(x: Int) -> Int { \(large) }
        }
        struct Hidden {
            var n: Int
            fun get() -> Int { return n }
        }
        """, exportedTypes: ["Counter"])
        XCTAssertEqual(out, ["Counter.next"])
    }

    // A body naming a type the module does not export stays home: an importer has no layout for it.
    func testBodyNamingAHiddenTypeStaysHome() {
        let out = shipped("""
        struct Hidden { let n: Int }
        package fun make(x: Int) -> Int {
            let h = Hidden(n: x)
            return h.n
        }
        """)
        XCTAssertEqual(out, [])
    }

    // A body making a closure stays home, as does a generic function (its template ships instead).
    func testClosuresAndGenericsStayHome() {
        let out = shipped("""
        package fun make() -> (Int) -> Int {
            let sq = { (n: Int) -> Int in return n &* n }
            return sq
        }
        package fun id<T>(x: T) -> T { return x }
        """)
        XCTAssertEqual(out, [])
    }

    // MARK: - The importer's side

    private let zeroSpan = Span(startOffset: -1, endOffset: -1, map: nil)

    // `fun name() -> Int { return callee() }`, or `return 1` without a callee.
    private func fn(_ name: String, calling callee: String? = nil) -> NOIRFunc {
        let value = callee.map {
            NOIRExpr(type: .int, span: zeroSpan,
                     kind: .call(callee: NOIRExpr(type: .function(params: [], ret: .int), span: zeroSpan, kind: .varRef($0)),
                                 args: [], typeArgs: []))
        } ?? NOIRExpr(type: .int, span: zeroSpan, kind: .intLit(1))
        return NOIRFunc(name: name, params: [], returnType: .int, body: [NOIRStmt(kind: .ret(value), span: zeroSpan)],
                        isMutating: false, visibility: .package, span: zeroSpan)
    }
    private func counter(_ name: String, methods: [NOIRFunc]) -> NOIRDecl {
        .structDecl(NOIRStruct(name: name, fields: [NOIRField(name: "n", type: .int, isMutable: true, span: zeroSpan)],
                               methods: methods, span: zeroSpan))
    }
    // What `lib` ships: `twice` calling its private `scale`, an unused function, and `Counter.next`.
    private var shipped: [ImportedTemplate] {
        [.funcDecl(fn("twice", calling: "lib@scale")), .funcDecl(fn("scale")), .funcDecl(fn("unused")),
         counter("Counter", methods: [fn("next")])].map { ImportedTemplate(origin: "lib", decl: $0) }
    }
    private func names(_ ts: [ImportedTemplate]) -> [String] {
        ts.map { t -> String in
            switch t.decl {
            case .funcDecl(let f): return f.name
            case .structDecl(let s): return s.name
            default: return "?"
            }
        }
    }

    // The bodies the module names, and those they name in turn, in the order they ship; a method goes with its type
    // when the module names the type.
    func testSelectionFollowsWhatTheModuleNames() {
        let calls = NOIRModule(decls: [.funcDecl(fn("main", calling: "lib@twice")), counter("lib@Counter", methods: [])])
        XCTAssertEqual(names(selectInlinable(shipped, consumer: calls)), ["twice", "scale"])
        let make = NOIRFunc(name: "make", params: [], returnType: .named("lib@Counter", .struct_),
                            body: [NOIRStmt(kind: .ret(NOIRExpr(type: .named("lib@Counter", .struct_), span: zeroSpan,
                                                                kind: .construct(typeName: "lib@Counter", args: []))),
                                            span: zeroSpan)],
                            isMutating: false, span: zeroSpan)
        let names2 = names(selectInlinable(shipped, consumer: NOIRModule(decls: [.funcDecl(make)])))
        XCTAssertEqual(names2, ["Counter"])
    }

    // Functions join the module under the names calls use, and methods join their type's declaration; the egress's
    // view takes them out again.
    func testInjectionAndTheEgressView() {
        let module = NOIRModule(decls: [.funcDecl(fn("main", calling: "lib@twice")), counter("lib@Counter", methods: [])])
        let injection = injectInlinableBodies(into: module, bodies: shipped)
        XCTAssertEqual(injection.functions, ["lib@twice", "lib@scale", "lib@unused"])
        XCTAssertEqual(injection.methods, ["lib@Counter": ["next"]])
        let declared = injection.module.decls.map { d -> String in
            switch d {
            case .funcDecl(let f): return f.name
            case .structDecl(let s): return "\(s.name)[\(s.methods.map(\.name).joined(separator: ","))]"
            default: return "?"
            }
        }
        XCTAssertEqual(declared, ["main", "lib@Counter[next]", "lib@twice", "lib@scale", "lib@unused"])
        let back = injection.withoutBodies(injection.module).decls.map { d -> String in
            switch d {
            case .funcDecl(let f): return f.name
            case .structDecl(let s): return "\(s.name)[\(s.methods.map(\.name).joined(separator: ","))]"
            default: return "?"
            }
        }
        XCTAssertEqual(back, ["main", "lib@Counter[]"])
    }
}

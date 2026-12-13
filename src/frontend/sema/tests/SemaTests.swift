import parse
import noir
import ast
import support
import XCTest
import sema
import embedded

final class SemaTests: XCTestCase {

    // The prelude's `String` declaration (`std/prelude`), and the interfaces it conforms to, registered as externals
    // the way a real build sees them through the implicit `import std` (merged, as its interface is built). Only
    // these are taken: tests declare their own `Option`/`Result`.
    private static let preludeString: [TopDecl] = {
        guard let prelude = EmbeddedSources.stdModules.first(where: { $0.module == "prelude" }) else { return [] }
        var lexer = Lexer(prelude.source, file: prelude.name)
        var parser = Parser(lexer.tokenize())
        let program = mergeExtensions(parser.parse(), into: DiagnosticSink())
        return program.decls.filter {
            switch $0 {
            case .structDecl(let d): return d.name == "String"
            case .interfaceDecl(let i): return i.name == "Equatable" || i.name == "Comparable"
            default: return false
            }
        }
    }()

    private func sema(_ source: String, runtimeTier: Bool = false) -> SemaResult {
        var lexer = Lexer(source, file: "t.nomu")
        var parser = Parser(lexer.tokenize())
        // Match the real pipeline: extensions are merged into their target before Sema (M4.12).
        let merged = mergeExtensions(parser.parse(), into: DiagnosticSink())
        var s = Sema(merged, externalDecls: Self.preludeString, runtimeTier: runtimeTier)
        return s.check()
    }

    // The module's own lowered decls: an external type lowers into the module too (so a consumer constructs
    // it), so the prelude `String` is left out of counts.
    private func ownDecls(_ r: SemaResult) -> [NOIRDecl] {
        r.module.decls.filter { if case .structDecl(let d) = $0 { return d.name != "String" } else { return true } }
    }

    func testInfersIntBinding() {
        let r = sema("fun f() -> Int { let x = 1 + 2 return x }")
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[0],
              case .letBinding(_, _, let value) = f.body[0].kind else { XCTFail(); return }
        XCTAssertEqual(value.type, .int)
        guard case .ret(let e?) = f.body[1].kind else { XCTFail(); return }
        XCTAssertEqual(e.type, .int)   // `x` resolves to Int
    }

    func testStructFieldAccess() {
        let r = sema("""
        struct Point {
            var x: Int
            var y: Int
        }
        fun f(p: Point) -> Int { return p.x }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .fieldAccess(let base, let field) = e.kind else { XCTFail(); return }
        XCTAssertEqual(field, "x")
        XCTAssertEqual(e.type, .int)
        XCTAssertEqual(base.type, .named("Point", .struct_))
    }

    func testStaticInterfaceRequirementDispatch() {
        // A `static fun zero() -> Self` requirement, satisfied by a conformer's static method and
        // called through a bound `<T: Zeroable>` as `T.zero()` — lowers to a `.staticCall` that mono
        // resolves to the concrete conformer.
        let r = sema("""
        interface Zeroable {
            static fun zero() -> Self
        }
        struct MyInt: Zeroable {
            var v: Int
            static fun zero() -> MyInt { return MyInt(v: 0) }
        }
        fun zeroLike<T: Zeroable>(hint: T) -> T { return T.zero() }
        fun main() -> Int {
            let a = MyInt(v: 9)
            let z = zeroLike(hint: a)
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f)? = r.module.decls.first(where: { if case .funcDecl(let fn) = $0 { return fn.name == "zeroLike" }; return false }),
              case .ret(let e?) = f.body[0].kind,
              case .staticCall(_, let method, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(method, "zero")
    }

    func testGenericFuncInfersTypeParamFromExpectedReturn() {
        // A type parameter that appears only in the return type is inferred from the call's expected
        // type (the `makeTable<K>() -> HashTable<K>` pattern). Before this, only argument-inference
        // existed, so `makeEmpty()` reported "cannot infer type parameter 'T'".
        let r = sema("""
        struct Box<T> {
            var v: T
        }
        fun makeEmpty<T>() -> Array<Box<T>> {
            let a: Array<Box<T>> = []
            return a
        }
        fun main() -> Int {
            let xs: Array<Box<Int>> = makeEmpty()
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let main)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "main" }; return false }),
              case .letBinding(_, _, let value) = main.body[0].kind,
              case .call(_, _, let typeArgs) = value.kind else { XCTFail(); return }
        XCTAssertEqual(typeArgs, [.int])   // T inferred as Int from `Array<Box<Int>>`
    }

    func testBoundTypeParamSatisfiesSameBound() {
        // A bound type parameter `K: Hashable` satisfies a `<K2: Hashable>` bound, so `Entry<K>` is
        // usable inside `Table<K: Hashable>` (the hashmap case). Before the fix this reported
        // "K does not conform to Hashable".
        let r = sema("""
        interface Hashable {
            fun hash() -> UInt64
        }
        struct Entry<K: Hashable> {
            var key: K
        }
        struct Table<K: Hashable> {
            var e: Entry<K>
            fun wrap(k: K) -> Entry<K> { return Entry<K>(key: k) }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testStaticRequirementDispatchInsideGenericType() {
        // `T.zero()` inside a generic type's method, where `T` is the type's own bound parameter.
        // The instantiation `Entry<MyInt>` pins `T`, and mono resolves the `.staticCall` to MyInt.
        let r = sema("""
        interface Zeroable {
            static fun zero() -> Self
        }
        struct MyInt: Zeroable {
            var v: Int
            static fun zero() -> MyInt { return MyInt(v: 0) }
        }
        struct Entry<T: Zeroable> {
            var tag: Int
            fun make() -> T { return T.zero() }
        }
        fun main() -> Int {
            let e = Entry<MyInt>(tag: 1)
            let z = e.make()
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        // The generic type's method body carries the static-requirement dispatch.
        let entry = r.module.decls.first { if case .structDecl(let s) = $0 { return s.name == "Entry" }; return false }
        guard case .structDecl(let s)? = entry,
              let make = s.methods.first(where: { $0.name == "make" }),
              case .ret(let e?) = make.body[0].kind,
              case .staticCall(_, "zero", _) = e.kind else { XCTFail(); return }
    }

    func testStaticRequirementInterfaceIsConstraintOnly() {
        let r = sema("""
        interface Zeroable {
            static fun zero() -> Self
        }
        fun f(x: any Zeroable) -> Int { return 0 }
        """)
        XCTAssertTrue(r.diagnostics.render().contains("declares a static requirement and is constraint-only"), r.diagnostics.render())
    }

    func testStaticRequirementMustBeSatisfiedByStaticMethod() {
        // An instance method of the same name does not satisfy a static requirement.
        let r = sema("""
        interface Zeroable {
            static fun zero() -> Self
        }
        struct Bad: Zeroable {
            var v: Int
            fun zero() -> Bad { return Bad(v: 0) }
        }
        """)
        XCTAssertTrue(r.diagnostics.render().contains("missing static method 'zero'"), r.diagnostics.render())
    }

    func testLogicalOperatorsTypeAsBool() {
        let r = sema("fun f(a: Bool, b: Bool) -> Bool { return a && b || a }")
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[0],
              case .ret(let e?) = f.body[0].kind else { XCTFail(); return }
        XCTAssertEqual(e.type, .bool)
    }

    func testLogicalOperatorRejectsNonBool() {
        XCTAssertTrue(sema("fun f() -> Bool { return 3 && true }").diagnostics.hasErrors)
        XCTAssertTrue(sema("fun f() -> Bool { return true || 5 }").diagnostics.hasErrors)
    }

    func testStaticMethodResolvesToFreeFunc() {
        let r = sema("""
        struct Point {
            var x: Int
            static fun origin() -> Point { return Point(x: 0) }
        }
        fun main() -> Int {
            let p = Point.origin()
            return p.x
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        // The static method is emitted as a free function named `Point.origin`.
        let emitted = r.module.decls.contains { if case .funcDecl(let fn) = $0 { return fn.name == "Point.origin" }; return false }
        XCTAssertTrue(emitted)
        // The call site lowers to a direct call of that function, typed as the enclosing type.
        guard case .funcDecl(let main)? = r.module.decls.first(where: { if case .funcDecl(let fn) = $0 { return fn.name == "main" }; return false }),
              case .letBinding(_, _, let value) = main.body[0].kind,
              case .call(let callee, _, _) = value.kind,
              case .varRef(let n) = callee.kind else { XCTFail(); return }
        XCTAssertEqual(n, "Point.origin")
        XCTAssertEqual(value.type, .named("Point", .struct_))
    }

    // Operator functions lower to free functions, one symbol per overload: a second `*` and the prefix `-` get their
    // own. One in an extension lowers the same way.
    func testOperatorFunctionsLowerToOneSymbolEach() {
        let r = sema("""
        struct Vec {
            let x: Double
            static fun +(lhs: Vec, rhs: Vec) -> Vec { return Vec(x: lhs.x + rhs.x) }
            static fun -(lhs: Vec, rhs: Vec) -> Vec { return Vec(x: lhs.x - rhs.x) }
            static fun -(v: Vec) -> Vec { return Vec(x: 0.0 - v.x) }
            static fun *(lhs: Vec, rhs: Double) -> Vec { return Vec(x: lhs.x * rhs) }
            static fun *(lhs: Double, rhs: Vec) -> Vec { return Vec(x: lhs * rhs.x) }
        }
        extension Vec {
            static fun <=(lhs: Vec, rhs: Vec) -> Bool { return lhs.x <= rhs.x }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        let names = r.module.decls.compactMap { d -> String? in if case .funcDecl(let f) = d { return f.name }; return nil }
        XCTAssertEqual(names.sorted(), ["Vec.$add", "Vec.$le", "Vec.$mul", "Vec.$mul$1", "Vec.$neg", "Vec.$sub"])
    }

    func testOperatorFunctionDiagnostics() {
        let cases: [(String, String)] = [
            ("fun +(lhs: V, rhs: V) -> V { return lhs }",
             "operator function '+' must be declared in a type or an extension of one"),
            ("struct V {\n    fun +(rhs: V) -> V { return rhs }\n}",
             "operator function '+' must be 'static'"),
            ("struct V {\n    static fun +(v: V) -> V { return v }\n}",
             "operator function '+' takes two parameters, not 1"),
            ("struct V {\n    static fun !(lhs: V, rhs: V) -> V { return lhs }\n}",
             "operator function '!' takes one parameter, not 2"),
            ("struct V {\n    static fun -(a: V, b: V, c: V) -> V { return a }\n}",
             "operator function '-' takes one parameter (negation) or two, not 3"),
            ("struct V {\n    static fun +(lhs: Int, rhs: Int) -> V { return V() }\n}",
             "operator function '+' declared on 'V' must take 'V' as a parameter"),
            ("struct V {\n    static fun <(lhs: V, rhs: V) -> Int { return 0 }\n}",
             "comparison operator function '<' must return 'Bool', not 'Int'"),
            ("struct V {\n    static fun ==(lhs: V, rhs: V) { }\n}",
             "comparison operator function '==' must return 'Bool', not 'Void'"),
            ("struct V {\n    static fun *(lhs: V, rhs: Int) -> V { return lhs }\n    static fun *(lhs: V, rhs: Int) -> Int { return rhs }\n}",
             "operator function '*' with parameters (V, Int) is already declared on 'V'"),
            ("struct V {\n    static fun + <T>(lhs: V, rhs: T) -> V { return lhs }\n}",
             "operator function '+' cannot have type parameters of its own"),
        ]
        for (source, message) in cases {
            let r = sema(source)
            XCTAssertEqual(r.diagnostics.diagnostics.map(\.message), [message], source)
        }
    }

    // `a + b` on a user type is a call of its operator function; on scalars it stays a binary node.
    func testOperatorResolvesToItsFunction() {
        let r = sema("""
        struct V {
            let x: Int
            static fun +(lhs: V, rhs: V) -> V { return V(x: lhs.x + rhs.x) }
            static fun -(v: V) -> V { return V(x: 0 - v.x) }
        }
        fun f(a: V, b: V) -> V { return a + -b }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f)? = r.module.decls.first(where: { if case .funcDecl(let fn) = $0 { return fn.name == "f" }; return false }),
              case .ret(let e?) = f.body[0].kind,
              case .call(let callee, let args, _) = e.kind,
              case .varRef(let name) = callee.kind,
              case .call(let inner, _, _) = args[1].value.kind,
              case .varRef(let innerName) = inner.kind else { XCTFail(); return }
        XCTAssertEqual(name, "V.$add")
        XCTAssertEqual(innerName, "V.$neg")
        XCTAssertEqual(e.type, .named("V", .struct_))
    }

    // An untyped literal takes the type of the one parameter it fits; several, with the default among them, prefer it.
    func testOperatorLiteralTakesItsParameterType() {
        let r = sema("""
        struct V {
            let x: Int
            static fun *(lhs: V, rhs: UInt8) -> V { return lhs }
        }
        fun f(v: V) -> V { return v * 3 }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f)? = r.module.decls.first(where: { if case .funcDecl(let fn) = $0 { return fn.name == "f" }; return false }),
              case .ret(let e?) = f.body[0].kind,
              case .call(_, let args, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(args[1].value.type, .uint8)
    }

    func testOperatorResolutionDiagnostics() {
        let v = "struct V {\n    let x: Int\n    static fun +(lhs: V, rhs: V) -> V { return lhs }\n    static fun ==(lhs: V, rhs: V) -> Bool { return true }\n}\n"
        let cases: [(String, String)] = [
            (v + "fun f(a: V) -> V { return a * a }", "'V' has no operator function '*'"),
            (v + "fun f(a: V) -> Bool { return a != a }", "'V' has no operator function '!='"),
            (v + "fun f(a: V) -> V { return -a }", "'V' has no prefix operator function '-'"),
            (v + "fun f(a: V) -> V { return a + 1 }", "no operator function '+' takes 'V' and 'Int'; declared: (V, V)"),
            (v + "fun f(a: V) -> V { return 1 + a }", "no operator function '+' takes 'Int' and 'V'; declared: (V, V)"),
            (v + "struct W {\n    let y: Int\n}\nfun f(a: V, b: W) -> V { return a * b }", "neither 'V' nor 'W' has an operator function '*'"),
            ("struct A {\n    static fun +(lhs: A, rhs: B) -> A { return lhs }\n}\nstruct B {\n    static fun +(lhs: A, rhs: B) -> A { return lhs }\n}\nfun f(a: A, b: B) -> A { return a + b }",
             "operator '+' on 'A' and 'B' matches a function in each of 'A' and 'B'"),
            ("struct V {\n    static fun *(lhs: V, rhs: UInt8) -> V { return lhs }\n    static fun *(lhs: V, rhs: UInt64) -> V { return lhs }\n}\nfun f(v: V) -> V { return v * 3 }",
             "the literal in this '*' fits several of its functions: 'UInt64', 'UInt8'; give it a type"),
        ]
        for (source, message) in cases {
            let r = sema(source)
            XCTAssertEqual(r.diagnostics.diagnostics.map(\.message), [message], source)
        }
    }

    // A type's own `+=` takes a method name and the statement calls it; without one, `+=` is the rewrite through `+`.
    func testCompoundAssignmentCallsOrRewrites() {
        let r = sema("""
        struct V {
            var x: Int
            static fun +(lhs: V, rhs: V) -> V { return V(x: lhs.x + rhs.x) }
            fun -=(rhs: V) { x = x - rhs.x }
        }
        fun f(a: V) -> V {
            var v = a
            v += a
            v -= a
            return v
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let v)? = r.module.decls.first(where: { if case .structDecl(let d) = $0 { return d.name == "V" }; return false }),
              case .funcDecl(let f)? = r.module.decls.first(where: { if case .funcDecl(let fn) = $0 { return fn.name == "f" }; return false })
        else { XCTFail(); return }
        XCTAssertEqual(v.methods.map(\.name), ["$subAssign"])
        guard case .assign(_, let sum) = f.body[1].kind, case .call(let callee, _, _) = sum.kind,
              case .varRef("V.$add") = callee.kind else { XCTFail("`+=` is the rewrite"); return }
        guard case .ifStmt(_, let block, _) = f.body[2].kind, block.count == 2,
              case .exprStmt(let call) = block[1].kind, case .methodCall(_, "$subAssign", _, _) = call.kind
        else { XCTFail("`-=` calls the operator function"); return }
    }

    func testWrappingArithmeticDiagnostics() {
        let cases: [(String, String)] = [
            ("fun f(d: Double) {\n    let x = d &+ 1\n}", "wrapping arithmetic requires Int, UInt8, or UInt64, got 'Double'"),
            ("fun f(a: Int, b: UInt8) -> Int { return a &* b }", "'&*' operands must match: 'Int' and 'UInt8' (no implicit conversion)"),
            ("fun f(b: UInt8) -> UInt8 { return -b }", "unary '-' requires Int or Double, got 'UInt8' (an unsigned value has no negation; '0 &- x' wraps)"),
        ]
        for (source, message) in cases {
            XCTAssertEqual(sema(source).diagnostics.diagnostics.map(\.message), [message], source)
        }
    }

    // A conformer inherits the static defaults it does not define, as free functions it then calls by operator; a
    // requirement filled by a type's second operator function of its operator names that function.
    func testStaticOperatorDefaultsAndWitnesses() {
        let r = sema("""
        interface Eq {
            static fun ==(lhs: Self, rhs: Self) -> Bool
            static fun !=(lhs: Self, rhs: Self) -> Bool { return !(lhs == rhs) }
        }
        struct V: Eq {
            let x: Int
            static fun ==(lhs: V, rhs: Int) -> Bool { return lhs.x == rhs }
            static fun ==(lhs: V, rhs: V) -> Bool { return lhs.x == rhs.x }
        }
        fun differ(a: V, b: V) -> Bool { return a != b }
        fun same<T: Eq>(a: T, b: T) -> Bool { return a == b }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        let names = r.module.decls.compactMap { d -> String? in if case .funcDecl(let f) = d { return f.name }; return nil }
        XCTAssertTrue(names.contains("V.$ne"), "\(names)")
        XCTAssertEqual(r.module.staticWitnesses, ["V.$eq": "V.$eq$1"])
        guard case .funcDecl(let differ)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "differ" }; return false }),
              case .ret(let e?) = differ.body[0].kind, case .call(let callee, _, _) = e.kind, case .varRef("V.$ne") = callee.kind
        else { XCTFail("`a != b` calls the inherited default"); return }
        guard case .funcDecl(let same)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "same" }; return false }),
              case .ret(let g?) = same.body[0].kind, case .staticCall(.typeParam("T"), "$eq", _) = g.kind
        else { XCTFail("`==` on `T` dispatches through the bound"); return }
    }

    // Only the standard library declares a scalar or names a `Builtin` machine type.
    func testScalarDeclarationsAreTheStandardLibrary() {
        XCTAssertEqual(sema("struct Int {\n    let x: Int\n}").diagnostics.diagnostics.map(\.message),
                       ["'Int' is a builtin type; a struct cannot take its name"])
        XCTAssertEqual(sema("struct W {\n    let x: Builtin.Int64\n}").diagnostics.diagnostics.map(\.message),
                       ["'Builtin.Int64' is a machine type under a scalar; only the standard library names one"])
    }

    func testCompoundAssignmentDiagnostics() {
        let cases: [(String, String)] = [
            ("struct V {\n    static fun +=(lhs: V, rhs: V) { }\n}",
             "operator function '+=' must not be 'static': it assigns to its left operand, 'self'"),
            ("struct V {\n    fun +=(a: V, b: V) { }\n}",
             "operator function '+=' takes one parameter, its right operand, not 2"),
            ("struct V {\n    fun +=(rhs: V) -> V { return rhs }\n}",
             "operator function '+=' returns nothing, not 'V': it assigns to 'self'"),
            ("struct V {\n    fun +=(rhs: Int) { }\n    fun +=(n: Int) { }\n}",
             "operator function '+=' with parameter 'Int' is already declared on 'V'"),
            ("fun f() {\n    let x = 1\n    x += 1\n}", "cannot assign to 'x' ('let' constant)"),
            ("fun f(ys: Array<Int>) {\n    var xs = [1.5]\n    xs += ys\n}",
             "'+=' on 'Array<Double>' appends the elements of another 'Array<Double>', not of 'Array<Int>'"),
        ]
        for (source, message) in cases {
            let r = sema(source)
            XCTAssertEqual(r.diagnostics.diagnostics.map(\.message), [message], source)
        }
    }

    // A generic type's operator function takes the type with its parameters.
    func testGenericTypeOperatorFunction() {
        let r = sema("""
        struct Pair<T> {
            let a: T
            static fun ==(lhs: Pair<T>, rhs: Pair<T>) -> Bool { return true }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    // A `static fun` in an extension is called on the type, as one in the type's body is.
    func testExtensionStaticMethod() {
        let r = sema("""
        struct P {
            var x: Int
        }
        extension P {
            static fun origin() -> P { return P(x: 0) }
        }
        fun main() -> Int { return P.origin().x }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testStaticMethodBodyCannotUseSelf() {
        let r = sema("""
        struct P {
            var x: Int
            static fun bad() -> Int { return self.x }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testInstanceMethodNotCallableOnType() {
        let r = sema("""
        struct P {
            var x: Int
            fun get() -> Int { return x }
        }
        fun main() -> Int { return P.get() }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testStaticMethodNotCallableOnValue() {
        let r = sema("""
        struct P {
            var x: Int
            static fun origin() -> P { return P(x: 0) }
        }
        fun main() -> Int {
            let p = P(x: 1)
            return p.origin().x
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testConstruction() {
        let r = sema("""
        struct Point {
            var x: Int
            var y: Int
        }
        fun f() -> Point { return Point(x: 1, y: 2) }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .construct(let typeName, let args) = e.kind else { XCTFail(); return }
        XCTAssertEqual(typeName, "Point")
        XCTAssertEqual(args.count, 2)
        XCTAssertEqual(e.type, .named("Point", .struct_))
    }

    func testMethodCallTypes() {
        // `s.method()` resolves to a methodCall and takes the method's return type.
        let r = sema("""
        struct Point {
            var x: Int
            var y: Int
            fun sum() -> Int { return x + y }
        }
        fun f(p: Point) -> Int { return p.sum() }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .methodCall(let recv, let method, let args, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(method, "sum")
        XCTAssertEqual(args.count, 0)
        XCTAssertEqual(e.type, .int)
        XCTAssertEqual(recv.type, .named("Point", .struct_))
    }

    func testMethodBodySeesFieldsAndSelf() {
        // Inside a method, fields resolve by bare name and `self` is in scope.
        let r = sema("""
        struct Point {
            var x: Int
            var y: Int
            fun scaled(by: Int) -> Int { return self.x + y * by }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.methods.count, 1)
        XCTAssertEqual(s.methods[0].returnType, .int)
    }

    func testMissingMethodDiagnostic() {
        let r = sema("""
        struct Point {
            var x: Int
            var y: Int
        }
        fun f(p: Point) -> Int { return p.nope() }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testEnumConstructionQualified() {
        let r = sema("""
        enum Shape { case circle(radius: Int) case rect(w: Int, h: Int) }
        fun f() -> Shape { return Shape.circle(radius: 10) }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .enumInit(let t, let c, let args) = e.kind else { XCTFail(); return }
        XCTAssertEqual(t, "Shape")
        XCTAssertEqual(c, "circle")
        XCTAssertEqual(args.count, 1)
        XCTAssertEqual(e.type, .named("Shape", .enum_))
    }

    func testEnumConstructionLeadingDot() {
        // Enum inferred from the return type.
        let r = sema("""
        enum Shape { case circle(radius: Int) case rect(w: Int, h: Int) }
        fun f() -> Shape { return .rect(w: 2, h: 3) }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .enumInit(_, let c, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(c, "rect")
        XCTAssertEqual(e.type, .named("Shape", .enum_))
    }

    func testLeadingDotNoContextDiagnostic() {
        let r = sema("""
        enum Color { case red case blue }
        fun f() { let c = .red }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testLetFieldMutabilityOnIR() {
        let r = sema("""
        struct P {
            let x: Int
            var y: Int
        }
        """)
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertFalse(s.fields[0].isMutable)
        XCTAssertTrue(s.fields[1].isMutable)
    }

    func testAssignToLetFieldDiagnostic() {
        let r = sema("""
        struct P {
            let x: Int
            var y: Int
        }
        fun f(p: P) { p.x = 5 }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testMutatingMethodInferred() {
        let r = sema("""
        struct C {
            var count: Int
            fun bump() { count = count + 1 }
            fun get() -> Int { return count }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertTrue(s.methods.first { $0.name == "bump" }!.isMutating)
        XCTAssertFalse(s.methods.first { $0.name == "get" }!.isMutating)
    }

    func testTransitiveMutatingInferred() {
        // A method that calls a mutating method on `self` is itself mutating.
        let r = sema("""
        struct C {
            var count: Int
            fun bump() { count = count + 1 }
            fun twice() { self.bump()  self.bump() }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertTrue(s.methods.first { $0.name == "twice" }!.isMutating)
    }

    // Mutating-ness is computed by the shared SCC/fixpoint engine (task 168). These exercise the two
    // paths the engine port changed and that the end-to-end suite does not cover: multi-hop propagation
    // (callees-first ordering past depth 1) and a recursive SCC (mutual recursion must converge, not loop).

    func testDeepTransitiveMutatingInferred() {
        // Mutation propagates along a self-call chain of depth > 1.
        let r = sema("""
        struct C {
            var count: Int
            fun bump() { count = count + 1 }
            fun a() { self.bump() }
            fun b() { self.a() }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertTrue(s.methods.first { $0.name == "a" }!.isMutating)
        XCTAssertTrue(s.methods.first { $0.name == "b" }!.isMutating, "mutation reaches the depth-2 caller")
    }

    func testMutualRecursionMutatingInferred() {
        // Mutually-recursive same-type methods form one SCC; a write anywhere in the cycle marks all of it.
        let r = sema("""
        struct C {
            var count: Int
            fun ping() { count = count + 1  self.pong() }
            fun pong() { self.ping() }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertTrue(s.methods.first { $0.name == "ping" }!.isMutating)
        XCTAssertTrue(s.methods.first { $0.name == "pong" }!.isMutating, "mutation flows around the cycle")
    }

    func testMutualRecursionNonMutatingConverges() {
        // A non-mutating cycle must converge to non-mutating — and the fixpoint must terminate.
        let r = sema("""
        struct C {
            var count: Int
            fun ping() -> Int { return self.pong() }
            fun pong() -> Int { return self.ping() }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertFalse(s.methods.first { $0.name == "ping" }!.isMutating)
        XCTAssertFalse(s.methods.first { $0.name == "pong" }!.isMutating)
    }

    func testTransitiveNonMutatingStays() {
        // Calling only a non-mutating method on self keeps the caller non-mutating.
        let r = sema("""
        struct C {
            var count: Int
            fun get() -> Int { return count }
            fun read() -> Int { return self.get() }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .structDecl(let s) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertFalse(s.methods.first { $0.name == "read" }!.isMutating, "calling a getter stays non-mutating")
    }

    func testMutatingCallOnLetRejected() {
        let r = sema("""
        struct C {
            var count: Int
            fun bump() { count = count + 1 }
        }
        fun f() { let c = C(count: 0)  c.bump() }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testMutatingCallOnVarAccepted() {
        let r = sema("""
        struct C {
            var count: Int
            fun bump() { count = count + 1 }
        }
        fun f() { var c = C(count: 0)  c.bump() }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    func testReassignSelfRejected() {
        let r = sema("""
        struct C {
            var count: Int
            fun replace(o: C) { self = o }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testUndefinedNameDiagnostic() {
        let r = sema("fun f() -> Int { return zzz }")
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testUnknownTypeDiagnostic() {
        let r = sema("fun f(x: Nope) -> Int { return 0 }")
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    // MARK: - Computed properties (M5 A1)

    func testComputedPropertyReadIsGetterCall() {
        let r = sema("""
        struct Rect {
            var w: Int
            var area: Int { w * w }
        }
        fun f(r: Rect) -> Int { return r.area }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .methodCall(_, let method, let args, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(method, "area.get")
        XCTAssertEqual(args.count, 0)
        XCTAssertEqual(e.type, .int)
    }

    func testComputedPropertyWriteIsSetterCall() {
        let r = sema("""
        struct Rect {
            var w: Int
            var scale: Int {
                get { w }
                set(s) { w = s }
            }
        }
        fun f() {
            var r = Rect(w: 2)
            r.scale = 3
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .exprStmt(let e) = f.body[1].kind,
              case .methodCall(_, let method, let args, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(method, "scale.set")
        XCTAssertEqual(args.count, 1)
    }

    func testAssignReadOnlyComputedPropertyErrors() {
        let r = sema("""
        struct Rect {
            var w: Int
            var area: Int { w * w }
        }
        fun f() {
            var r = Rect(w: 2)
            r.area = 9
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testSetComputedPropertyOnLetReceiverErrors() {
        let r = sema("""
        struct Rect {
            var w: Int
            var scale: Int {
                get { w }
                set(s) { w = s }
            }
        }
        fun f() {
            let r = Rect(w: 2)
            r.scale = 3
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testEnumComputedProperty() {
        let r = sema("""
        enum Shape {
            case dot
            case square(side: Int)
            var area: Int {
                get {
                    switch self {
                    case .dot: return 0
                    case .square(let s): return s * s
                    }
                }
            }
        }
        fun f(s: Shape) -> Int { return s.area }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let f) = r.module.decls[1],
              case .ret(let e?) = f.body[0].kind,
              case .methodCall(_, let method, _, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(method, "area.get")
        XCTAssertEqual(e.type, .int)
    }

    // MARK: - Interfaces (M5 A1.2)

    func testInterfaceDefaultTypechecksAndEmitsNoIR() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
            var name: String { get }
            fun describe() -> String { return self.name.concat(self.draw()) }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertTrue(ownDecls(r).isEmpty)   // interfaces are abstract — no codegen
    }

    func testBareInterfaceTypeRejected() {
        let r = sema("""
        interface Shape {
            fun area() -> Int
        }
        fun f(s: Shape) -> Int { return s.area() }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testInterfaceDefaultCallingUnknownRequirementRejected() {
        let r = sema("""
        interface I {
            fun a() -> Int
            fun b() -> Int { return self.nope() }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    // MARK: - Conformance checking (M5 A1.3)

    func testValidConformance() {
        // A default requirement may be omitted; a method + stored field satisfy the rest.
        let r = sema("""
        interface Drawable {
            fun draw() -> String
            var name: String { get }
            fun describe() -> String { return self.draw() }
        }
        struct Circle: Drawable {
            var name: String
            fun draw() -> String { return name }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testMissingRequirementRejected() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
            var name: String { get }
        }
        struct Bad: Drawable {
            var r: Int
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testWrongSignatureRejected() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Bad: Drawable {
            fun draw() -> Int { return 0 }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testGetSetRequirementNeedsSettableMember() {
        let r = sema("""
        interface Counter {
            var count: Int { get set }
        }
        struct Bad: Counter {
            let count: Int
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testConformingToNonInterfaceRejected() {
        let r = sema("""
        struct Helper {
            var x: Int
        }
        struct Bad: Helper {
            var x: Int
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testActorConformanceNeedsNoResult() {
        let r = sema("""
        interface Pingable {
            fun ping() -> Int
        }
        actor Server: Pingable {
            var n: Int = 0
            on ping() -> Int { return n }
        }
        """)
        XCTAssertTrue(r.diagnostics.render().contains("method 'ping' returns a value, and a handler returns none"),
                      r.diagnostics.render())
    }

    func testActorConformsThroughHandlers() {
        let r = sema("""
        interface Sink {
            fun put(x: Int)
        }
        actor Counter: Sink {
            var n: Int = 0
            on put(x: Int) { n += x }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertTrue(r.module.conformances.contains { $0.typeName == "Counter" && $0.interfaceName == "Sink" })
    }

    func testComputedPropertySatisfiesRequirement() {
        let r = sema("""
        interface Sized {
            var area: Int { get }
            var scale: Int { get set }
        }
        struct Rect: Sized {
            var w: Int
            var area: Int { w * w }
            var scale: Int {
                get { w }
                set(s) { w = s }
            }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    // MARK: - Existentials `any I` (M5 A1.4)

    func testAnyBindingInsertsBox() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Circle: Drawable {
            var r: Int
            fun draw() -> String { return "O" }
        }
        fun f() {
            let d: any Drawable = Circle(r: 1)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[1],
              case .letBinding(_, _, let value) = fn.body[0].kind,
              case .box(_, let ifaces) = value.kind else { XCTFail(); return }
        XCTAssertEqual(ifaces, ["Drawable"])
        XCTAssertEqual(value.type, .existential("Drawable"))
    }

    func testDispatchThroughAnyKeepsExistentialReceiver() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        fun f(d: any Drawable) -> String {
            return d.draw()
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[0],
              case .ret(let e?) = fn.body[0].kind,
              case .methodCall(let recv, let m, _, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(m, "draw")
        XCTAssertEqual(recv.type, .existential("Drawable"))
    }

    func testBoxingNonConformerRejected() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Plain {
            var x: Int
        }
        fun f() {
            let d: any Drawable = Plain(x: 1)
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testUnknownInterfaceInAnyRejected() {
        let r = sema("fun f(d: any Nope) -> Int { return 0 }")
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    // MARK: - Refinement (M5 A1.5)

    func testRefinementRequiresInheritedRequirements() {
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Drawable: Named {
            fun draw() -> String
        }
        struct Bad: Drawable {
            fun draw() -> String { return "x" }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)   // missing inherited `name`
    }

    func testInheritedRequirementDispatchesThroughAny() {
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Drawable: Named {
            fun draw() -> String
        }
        fun f(d: any Drawable) -> String {
            return d.name
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[0],
              case .ret(let e?) = fn.body[0].kind,
              case .methodCall(let recv, let m, _, _) = e.kind else { XCTFail(); return }
        XCTAssertEqual(m, "name.get")
        XCTAssertEqual(recv.type, .existential("Drawable"))
    }

    func testConcreteRefinerBoxesAsBaseInterface() {
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Drawable: Named {
            fun draw() -> String
        }
        struct Circle: Drawable {
            var name: String
            fun draw() -> String { return "O" }
        }
        fun f() {
            let n: any Named = Circle(name: "c")
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[1],
              case .letBinding(_, _, let value) = fn.body[0].kind,
              case .box(_, let ifaces) = value.kind else { XCTFail(); return }
        XCTAssertEqual(ifaces, ["Named"])
    }

    func testIncomparableSiblingDefaultsCancelToMandatory() {
        let r = sema("""
        interface A {
            fun tag() -> String { return "A" }
        }
        interface B {
            fun tag() -> String { return "B" }
        }
        interface C: A, B {
        }
        struct T: C {
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)   // tag cancels to mandatory; T omits it
    }

    func testRefinementCycleRejected() {
        let r = sema("""
        interface A: B {
        }
        interface B: A {
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    // MARK: - `&` composition (M5 A1.5b)

    func testCompositionIsCanonicalAndOrderIndependent() {
        // `any B & A` resolves to the same canonical composition as `any A & B`.
        let r = sema("""
        interface A {
            fun a() -> Int
        }
        interface B {
            fun b() -> Int
        }
        fun f(x: any B & A) -> Int { return x.a() }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertEqual(fn.params[0].type, .composition(["A", "B"]))
    }

    func testCompositionCollapsesToRefiner() {
        // `any Drawable & Named` where Drawable: Named collapses to `any Drawable`.
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Drawable: Named {
            fun draw() -> String
        }
        fun f(x: any Drawable & Named) -> String { return x.draw() }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertEqual(fn.params[0].type, .existential("Drawable"))
    }

    func testCompositionRequiresConformanceToAll() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        interface Named {
            var name: String { get }
        }
        struct OnlyDraw: Drawable {
            fun draw() -> String { return "x" }
        }
        fun f() {
            let x: any Drawable & Named = OnlyDraw()
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)   // OnlyDraw isn't Named
    }

    // MARK: - `Self`-type requirements → constraint-only (M5 A2)

    func testSelfRequirementConformanceTypechecks() {
        // `fun clone() -> Self` is satisfied by `fun clone() -> Point` on the conformer:
        // `Self` binds to the concrete type during conformance matching.
        let r = sema("""
        interface Cloneable {
            fun clone() -> Self
        }
        struct Point: Cloneable {
            var x: Int
            fun clone() -> Point { return Point(x: x) }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testSelfRequirementWrongReturnRejected() {
        // A `clone` that returns some other type does not satisfy `-> Self`.
        let r = sema("""
        interface Cloneable {
            fun clone() -> Self
        }
        struct Point: Cloneable {
            var x: Int
            fun clone() -> Int { return x }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testSelfParamRequirementConformanceTypechecks() {
        // Contravariant `Self` (parameter position) still substitutes to the conformer type.
        let r = sema("""
        interface Combinable {
            fun combined(with: Self) -> Self
        }
        struct Vec: Combinable {
            var x: Int
            fun combined(with: Vec) -> Vec { return Vec(x: x) }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testContravariantSelfRejectedAsAny() {
        // A *contravariant* `Self` (parameter position) stays constraint-only after 5.6 — the box
        // can't guarantee two `Self` values share a concrete type.
        let r = sema("""
        interface Combinable {
            fun combined(with: Self) -> Self
        }
        fun f(c: any Combinable) -> Int { return 0 }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("constraint-only"), r.diagnostics.render())
    }

    func testCovariantSelfAcceptedAsAny() {
        // A *covariant* `Self` (return position) is erasure-safe: `any Cloneable` is legal and a
        // witness table is emitted, with `clone()`'s slot erased to `any I` (M5 5.6).
        let r = sema("""
        interface Cloneable {
            fun clone() -> Self
        }
        struct Point: Cloneable {
            var x: Int
            fun clone() -> Point { return Point(x: x) }
        }
        fun f(c: any Cloneable) -> any Cloneable { return c.clone() }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
        XCTAssertTrue(r.module.interfaces.contains { $0.name == "Cloneable" })       // witness layout emitted
        XCTAssertTrue(r.module.conformances.contains { $0.interfaceName == "Cloneable" })
    }

    func testContravariantSelfPropagatesThroughRefinement() {
        // `Mergeable: Combinable` inherits the (contravariant) constraint-only property, so
        // `any Mergeable` is rejected even though Mergeable itself doesn't mention `Self`.
        let r = sema("""
        interface Combinable {
            fun combined(with: Self) -> Self
        }
        interface Mergeable: Combinable {
            fun tag() -> String
        }
        fun f(d: any Mergeable) -> Int { return 0 }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("constraint-only"), r.diagnostics.render())
    }

    func testContravariantSelfEmitsNoWitness() {
        // A contravariant-`Self` interface has no `any I` form, so no witness table / conformance
        // instance is emitted. Conformance is still checked for correctness.
        let r = sema("""
        interface Combinable {
            fun combined(with: Self) -> Self
        }
        struct Tally: Combinable {
            var n: Int
            fun combined(with: Tally) -> Tally { return Tally(n: n + with.n) }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertTrue(r.module.interfaces.contains { $0.name == "Combinable" && $0.isConstraintOnly })  // compiled-once layout only
        XCTAssertFalse(r.module.conformances.contains { $0.interfaceName == "Combinable" })
    }

    func testSelfOutsideInterfaceRejected() {
        // `Self` is contextual to interface requirements; a concrete signature can't use it.
        let r = sema("""
        struct Point {
            var x: Int
            fun twin() -> Self { return Point(x: x) }
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testContravariantRefinerKeepsAnyableBaseWitness() {
        // `Combinable: Named` is constraint-only (contravariant Self), but its base `Named` is not.
        // A conformer of Combinable still conforms to `any Named` — the base witness is emitted per
        // interface, so `any Named = tally` is legal (the mixed case).
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Combinable: Named {
            fun combined(with: Self) -> Self
        }
        struct Tally: Combinable {
            var name: String
            var n: Int
            fun combined(with: Tally) -> Tally { return Tally(name: name, n: n + with.n) }
        }
        fun f(n: any Named) -> String { return n.name }
        fun main() {
            let t = Tally(name: "t", n: 1)
            print(f(t))
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        // A Named witness exists; no Combinable witness (it's constraint-only).
        XCTAssertTrue(r.module.conformances.contains { $0.typeName == "Tally" && $0.interfaceName == "Named" })
        XCTAssertFalse(r.module.conformances.contains { $0.interfaceName == "Combinable" })
    }

    func testSelfFreeInterfaceStillAnyUsable() {
        // A `Self`-free interface keeps its `any I` form — the constraint-only gate is scoped
        // to interfaces that actually mention `Self`.
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        fun f(d: any Drawable) -> String { return d.draw() }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls[0] else { XCTFail(); return }
        XCTAssertEqual(fn.params[0].type, .existential("Drawable"))
    }

    // MARK: - `some I` opaque return types (M5 A3)

    func testOpaqueReturnTypechecksAndRecordsUnderlying() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Circle: Drawable {
            var radius: Int
            fun draw() -> String { return "O" }
        }
        fun makeShape() -> some Drawable {
            return Circle(radius: 1)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        // The hidden underlying is recorded for the owner keyed by the function.
        XCTAssertEqual(r.module.opaqueUnderlyings["fn:makeShape"], .named("Circle", .struct_))
    }

    func testOpaqueTwoDifferentConcreteReturnsRejected() {
        let r = sema("""
        interface D {
            fun draw() -> String
        }
        struct A: D {
            fun draw() -> String { return "a" }
        }
        struct B: D {
            fun draw() -> String { return "b" }
        }
        fun pick(flag: Bool) -> some D {
            if flag {
                return A()
            }
            return B()
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("one concrete type"), r.diagnostics.render())
    }

    func testOpaqueNonConformerRejected() {
        let r = sema("""
        interface D {
            fun draw() -> String
        }
        struct Plain {
            var x: Int
        }
        fun f() -> some D {
            return Plain(x: 1)
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("does not conform"), r.diagnostics.render())
    }

    func testSomeInParameterPositionRejected() {
        // Parameter-position `some` is deferred (it's the `<T: I>` sugar); only return types
        // and let/var bindings supply an opaque owner.
        let r = sema("""
        interface D {
            fun draw() -> String
        }
        fun f(x: some D) -> String {
            return x.draw()
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("only allowed as a return type"), r.diagnostics.render())
    }

    func testOpaqueRequirementCallDispatchesStatically() {
        // A requirement call on a `some I` value keeps the opaque receiver in the IR; codegen
        // devirtualizes it to a direct call on the underlying. Here we check the typed result.
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Circle: Drawable {
            var radius: Int
            fun draw() -> String { return "O" }
        }
        fun makeShape() -> some Drawable {
            return Circle(radius: 1)
        }
        fun main() {
            let s = makeShape()
            print(s.draw())
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testOpaqueConstraintOnlyInterfaceUsableAsSome() {
        // A `Self`-mentioning interface is rejected as `any I` but allowed as `some I`; calling
        // its `-> Self` requirement yields the concrete underlying (the A3 decision).
        let r = sema("""
        interface Cloneable {
            fun clone() -> Self
            fun tag() -> String
        }
        struct Point: Cloneable {
            var x: Int
            fun clone() -> Point { return Point(x: x) }
            fun tag() -> String { return "p" }
        }
        fun makePoint() -> some Cloneable {
            return Point(x: 5)
        }
        fun main() {
            let p = makePoint()
            let q = p.clone()
            print(q.x)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertEqual(r.module.opaqueUnderlyings["fn:makePoint"], .named("Point", .struct_))
    }

    func testOpaqueComposition() {
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Drawable {
            fun draw() -> String
        }
        struct Circle: Named, Drawable {
            var name: String
            fun draw() -> String { return "O" }
        }
        fun make() -> some Drawable & Named {
            return Circle(name: "c")
        }
        fun main() {
            let s = make()
            print(s.draw())
            print(s.name)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testLocalOpaqueBindingAnnotation() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Circle: Drawable {
            var radius: Int
            fun draw() -> String { return "O" }
        }
        fun main() {
            let d: some Drawable = Circle(radius: 2)
            print(d.draw())
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertEqual(r.module.opaqueUnderlyings["let:1"], .named("Circle", .struct_))
    }

    func testOpaquePerFunctionIdentityDistinct() {
        // Two functions returning `some D` produce distinct opaque types (per-function
        // identity) even with the same underlying — they carry different owners.
        let r = sema("""
        interface D {
            fun draw() -> String
        }
        struct Circle: D {
            var radius: Int
            fun draw() -> String { return "O" }
        }
        fun a() -> some D { return Circle(radius: 1) }
        fun b() -> some D { return Circle(radius: 2) }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        let ta = Type.opaque(interfaces: ["D"], owner: "fn:a")
        let tb = Type.opaque(interfaces: ["D"], owner: "fn:b")
        XCTAssertNotEqual(ta, tb)   // distinct identities despite the same underlying
    }

    // MARK: - Phase A completion follow-ups (5.0.8)

    func testPropertySetThroughAny() {
        // `d.count = v` on an existential dispatches to the witness set slot (5.1.1).
        let r = sema("""
        interface Counter {
            var count: Int { get set }
        }
        class Box: Counter {
            var count: Int
        }
        fun bump(c: any Counter) {
            c.count = 99
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testSetReadOnlyPropertyThroughAnyRejected() {
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        struct P: Named {
            var name: String
        }
        fun f(n: any Named) {
            n.name = "x"
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("read-only"), r.diagnostics.render())
    }

    func testExtensionComputedPropertySatisfiesRequirement() {
        // A computed property in a conformance extension satisfies a property requirement (5.1.1).
        let r = sema("""
        interface Named {
            var label: String { get }
        }
        struct Point {
            var x: Int
        }
        extension Point: Named {
            var label: String { "pt" }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testDefaultBarePropertyAndWrite() {
        // Default bodies may read a requirement by bare name and write a settable one (5.1.1).
        let r = sema("""
        interface Greeter {
            var name: String { get }
            var count: Int { get set }
            fun greet() -> String {
                return "hi ".concat(name)
            }
            fun reset() {
                self.count = 0
            }
        }
        class Person: Greeter {
            var name: String
            var count: Int
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testOpaqueForwardReferencePropertyRead() {
        // A property read on a `some I` value whose producer is declared later type-checks (5.1.3).
        let r = sema("""
        fun main() {
            let s = makeShape()
            print(s.name)
        }
        interface Drawable {
            fun draw() -> String
            var name: String { get }
        }
        struct Circle: Drawable {
            var name: String
            fun draw() -> String {
                return "O"
            }
        }
        fun makeShape() -> some Drawable {
            return Circle(name: "c")
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testOpaqueFromOpaqueLookThrough() {
        // A `some I` may be produced by returning another opaque of the same interface (5.1.3).
        let r = sema("""
        interface D {
            fun draw() -> String
        }
        struct Circle: D {
            var r: Int
            fun draw() -> String {
                return "O"
            }
        }
        fun makeShape() -> some D {
            return Circle(r: 1)
        }
        fun wrap() -> some D {
            return makeShape()
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertEqual(r.module.opaqueUnderlyings["fn:wrap"], .named("Circle", .struct_))
    }

    func testExistentialUpcastToBase() {
        // `any B` widens to `any A` when B refines A (5.1.1).
        let r = sema("""
        interface Named {
            var name: String { get }
        }
        interface Greeter: Named {
            fun greet() -> String
        }
        struct Person: Greeter {
            var name: String
            fun greet() -> String {
                return name
            }
        }
        fun f() {
            let g: any Greeter = Person(name: "Ada")
            let n: any Named = g
            print(n.name)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testExistentialWidenToNonBaseRejected() {
        let r = sema("""
        interface A {
            fun a() -> Int
        }
        interface B {
            fun b() -> Int
        }
        struct T: A, B {
            fun a() -> Int {
                return 1
            }
            fun b() -> Int {
                return 2
            }
        }
        fun f() {
            let x: any A = T()
            let y: any B = x
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)   // A does not refine B
    }

    // MARK: - Generics: parsing + type model (5.2.1)

    func testGenericTypeReferenceResolves() {
        // `Box<Int>` in a signature resolves to `.generic`; the generic decl now lowers to one
        // uniform shape carrying its type parameter, a `T` field held as `.typeParam` (5.2.3).
        let r = sema("""
        struct Box<T> {
            var value: T
        }
        fun unwrap(b: Box<Int>) -> Int {
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        XCTAssertEqual(ownDecls(r).count, 2)   // generic `Box` is lowered (5.2.3), plus `unwrap`
        guard case .structDecl(let box) = r.module.decls[0] else { XCTFail("expected Box"); return }
        XCTAssertEqual(box.generics.map(\.name), ["T"])
        XCTAssertEqual(box.fields.first?.type, .typeParam("T"))
        guard case .funcDecl(let fn) = r.module.decls[1] else { XCTFail("expected unwrap"); return }
        XCTAssertEqual(fn.params[0].type, .generic(base: "Box", args: [.int]))
    }

    // MARK: - Generic types: construction, match, bounds (5.2.3)

    func testGenericStructConstructionInfersTypeArg() {
        // `Box(value: 42)` infers `T = Int` from the field, yielding `Box<Int>` (5.2.3).
        let r = sema("""
        struct Box<T> {
            let value: T
        }
        fun f() {
            let b = Box(value: 42)
            print(b.value)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn)? = r.module.decls.first(where: {
            if case .funcDecl(let f) = $0 { return f.name == "f" }; return false
        }) else { XCTFail("expected f"); return }
        guard case .letBinding(_, _, let value) = fn.body.first?.kind else { XCTFail("expected let"); return }
        XCTAssertEqual(value.type, .generic(base: "Box", args: [.int]))
    }

    func testGenericEnumConstructionInfersTypeArg() {
        // `.some(value: 7)` infers `T = Int`; the annotation fixes the enum (5.2.3).
        let r = sema("""
        enum Option<T> {
            case some(value: T)
            case none
        }
        fun f() {
            let o: Option<Int> = .some(value: 7)
            switch o {
            case .some(let v): print(v)
            case .none:        print(0)
            }
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn)? = r.module.decls.first(where: {
            if case .funcDecl(let f) = $0 { return f.name == "f" }; return false
        }) else { XCTFail("expected f"); return }
        guard case .letBinding(_, _, let value) = fn.body.first?.kind else { XCTFail("expected let"); return }
        XCTAssertEqual(value.type, .generic(base: "Option", args: [.int]))
    }

    func testGenericConstructionBoundViolationRejected() {
        // A non-conforming type argument is a clean local error (5.2.3 exit).
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Wrapper<T: Drawable> {
            let item: T
        }
        struct Plain {
            let n: Int
        }
        fun f() {
            let w = Wrapper(item: Plain(n: 1))
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("does not conform to 'Drawable'"), r.diagnostics.render())
    }

    func testGenericClosureParameterAccepted() {
        // A type parameter inside a closure parameter is bridged by a reabstraction thunk (5.2.3),
        // so a generic higher-order call type-checks clean and the result reads back concretely.
        let r = sema("""
        fun apply<T, U>(x: T, f: (T) -> U) -> U {
            return f(x)
        }
        fun caller() {
            let y = apply(5, {(n: Int) -> Int in return n * 2})
            print(y)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn)? = r.module.decls.first(where: {
            if case .funcDecl(let f) = $0 { return f.name == "caller" }; return false
        }) else { XCTFail("expected caller"); return }
        guard case .letBinding(_, _, let value) = fn.body.first?.kind else { XCTFail("expected let"); return }
        XCTAssertEqual(value.type, .int)   // apply<Int,Int> returns Int
    }

    func testGenericContainerReturnPositionAccepted() {
        // Building and returning a generic container over the type parameter is sound — the boxed
        // value moves out uniformly (no value witness). Only receiving one as a param is deferred.
        let r = sema("""
        struct Box<T> {
            let value: T
        }
        fun wrap<T>(x: T) -> Box<T> {
            return Box(value: x)
        }
        fun caller() {
            print(wrap(5).value)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testGenericTypeParameterUnderGenericAccepted() {
        // A type parameter nested in a generic-type parameter (`Option<T>`) is now accepted:
        // whole-program monomorphization (M5 5.4) specializes the function to a concrete copy,
        // so the abstract body never reaches codegen (the old value-witness miscompile is gone).
        let r = sema("""
        enum Option<T> {
            case some(value: T)
            case none
        }
        fun unwrap<T>(o: Option<T>, fallback: T) -> T {
            switch o {
            case .some(let v): return v
            case .none: return fallback
            }
        }
        fun f() {
            let a: Option<Int> = .some(value: 5)
            print(unwrap(a, 0))
        }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    func testGenericStructInstanceMethod() {
        // Task 151 slice 1: instance methods on a generic struct are lowered; a call on an applied
        // instance resolves the signature with the type args substituted (here `T` → Int).
        let r = sema("""
        struct Box<T> {
            let value: T
            fun get() -> T { return value }
        }
        fun main() -> Int {
            let b = Box<Int>(value: 42)
            return b.get()
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        // The generic struct carries its method into the IR (mono specializes it per instantiation).
        let box = r.module.decls.first { if case .structDecl(let s) = $0 { return s.name == "Box" }; return false }
        guard case .structDecl(let s)? = box else { XCTFail(); return }
        XCTAssertTrue(s.methods.contains { $0.name == "get" })
        // The call site is typed at the substituted return type (Int), through a `.methodCall`.
        guard case .funcDecl(let main)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "main" }; return false }),
              case .ret(let e?) = main.body[1].kind,
              case .methodCall = e.kind else { XCTFail(); return }
        XCTAssertEqual(e.type, .int)
    }

    func testGenericComputedPropertyResolves() {
        // A computed property on a generic type: the getter's declared `T` substitutes to the
        // instantiation's argument (here `T` → Int).
        let r = sema("""
        struct Box<T> {
            var value: T
            var stored: T { return value }
        }
        fun main() -> Int {
            let b = Box<Int>(value: 9)
            return b.stored
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let main)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "main" }; return false }),
              case .ret(let e?) = main.body[1].kind else { XCTFail(); return }
        XCTAssertEqual(e.type, .int)   // `stored` typed at the substituted return type
    }

    func testGenericStaticMethodResolves() {
        // A `static fun` on a generic type is emitted as a generic free function `Box.make`; the call
        // `Box<Int>.make(…)` threads the type args so monomorphization specializes it.
        let r = sema("""
        struct Box<T> {
            var value: T
            static fun make(v: T) -> Box<T> { return Box<T>(value: v) }
        }
        fun main() -> Int {
            let b = Box<Int>.make(v: 3)
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        let make = r.module.decls.first { if case .funcDecl(let f) = $0 { return f.name == "Box.make" }; return false }
        guard case .funcDecl(let f)? = make else { XCTFail(); return }
        XCTAssertFalse(f.generics.isEmpty)   // a generic template mono specializes per instantiation
    }

    // A generic type's static method infers the type's arguments as a generic function does: from the value
    // arguments, then the expected type; with neither, it cannot.
    func testGenericStaticMethodInfersTypeArgs() {
        let r = sema("""
        struct Box<T> {
            var value: T
            static fun make(v: T) -> Box<T> { return Box<T>(value: v) }
        }
        struct Holder<T> {
            let n: Int
            static fun empty() -> Holder<T> { return Holder<T>(n: 0) }
        }
        fun main() -> Int {
            let b = Box.make(v: 3)
            let z: Holder<Double> = Holder.empty()
            return b.value
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let main)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "main" }; return false }),
              case .letBinding(_, _, let b) = main.body[0].kind, case .call(_, _, let bArgs) = b.kind,
              case .letBinding(_, _, let z) = main.body[1].kind, case .call(_, _, let zArgs) = z.kind else { XCTFail(); return }
        XCTAssertEqual(bArgs, [.int])
        XCTAssertEqual(b.type, .generic(base: "Box", args: [.int]))
        XCTAssertEqual(zArgs, [.double])
        let bad = sema("""
        struct Holder<T> {
            let n: Int
            static fun empty() -> Holder<T> { return Holder<T>(n: 0) }
        }
        fun main() -> Int { let z = Holder.empty() return 0 }
        """)
        XCTAssertTrue(bad.diagnostics.render().contains("cannot infer type parameter 'T' of 'Holder.empty'"), bad.diagnostics.render())
    }

    // A method's own type parameters: in scope for its signature and body, inferred at its calls and carried on them;
    // one named like its type's is an error, as is a call that pins none of them.
    func testMethodOwnGenerics() {
        let r = sema("""
        struct Logger {
            let n: Int
            fun echo<U>(item: U) -> U { return item }
        }
        struct Box<T> {
            let value: T
            fun pair<U>(other: U) -> U { return other }
        }
        fun main() -> Int {
            let l = Logger(n: 1)
            let b = Box<Int>(value: 2)
            let s = b.pair(other: "x")
            return l.echo(item: 3)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let main)? = r.module.decls.first(where: { if case .funcDecl(let f) = $0 { return f.name == "main" }; return false }),
              case .letBinding(_, _, let pair) = main.body[2].kind, case .methodCall(_, "pair", _, let pairArgs) = pair.kind,
              case .ret(let echo?) = main.body[3].kind, case .methodCall(_, "echo", _, let echoArgs) = echo.kind
        else { XCTFail(); return }
        XCTAssertEqual(pairArgs.map(\.description), ["String"])
        XCTAssertEqual(echoArgs, [.int])
        let shadow = sema("struct Box<T> {\n    let v: T\n    fun f<T>(x: T) -> T { return x }\n}")
        XCTAssertEqual(shadow.diagnostics.diagnostics.map(\.message), ["type parameter 'T' of 'f' shadows its type's 'T'; give it another name"])
        let uninferred = sema("struct L {\n    let n: Int\n    fun make<U>() -> Int { return 0 }\n}\nfun g(l: L) -> Int { return l.make() }")
        XCTAssertTrue(uninferred.diagnostics.render().contains("cannot infer type parameter 'U' of 'make'"), uninferred.diagnostics.render())
    }

    func testGenericBindingTypeMismatchRejected() {
        // `Box<Int>` and `Box<String>` are distinct types — one C layout, but a binding
        // annotation mismatch is caught in Sema, not left to silently pass (5.2.3).
        let r = sema("""
        struct Box<T> {
            let value: T
        }
        fun f() {
            let b: Box<String> = Box(value: 5)
            print(b.value)
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("Box<Int>") && r.diagnostics.render().contains("Box<String>"), r.diagnostics.render())
    }

    func testGenericReturnTypeMismatchRejected() {
        let r = sema("""
        struct Box<T> {
            let value: T
        }
        fun make() -> Box<String> {
            return Box(value: 5)
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("cannot return"), r.diagnostics.render())
    }

    func testGenericMutableFieldWriteAccepted() {
        // A `var` `T` field can be written; the assignment re-boxes the slot (5.2.3).
        let r = sema("""
        struct Cell<T> {
            var value: T
        }
        fun f() {
            var c = Cell(value: 1)
            c.value = 99
            print(c.value)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testGenericLetFieldWriteRejected() {
        let r = sema("""
        struct Box<T> {
            let value: T
        }
        fun f() {
            var b = Box(value: 1)
            b.value = 2
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("'let' field"), r.diagnostics.render())
    }

    func testGenericArityMismatchRejected() {
        let r = sema("""
        struct Box<T> {
            var value: T
        }
        fun f(b: Box<Int, Bool>) -> Int {
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("expects 1 type argument"), r.diagnostics.render())
    }

    func testNonGenericTypeWithArgsRejected() {
        let r = sema("""
        struct Plain {
            var x: Int
        }
        fun f(p: Plain<Int>) -> Int {
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("is not generic"), r.diagnostics.render())
    }

    func testUnknownGenericRejected() {
        let r = sema("""
        fun f(x: Nope<Int>) -> Int {
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
    }

    func testGenericBoundMustBeInterface() {
        let r = sema("""
        struct Helper {
            var x: Int
        }
        fun f<T: Helper>(x: T) -> Int {
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("must name an interface"), r.diagnostics.render())
    }

    func testGenericFunctionSignatureResolves() {
        // A generic function's signature type-checks with its type params in scope, and it is
        // lowered (witness-passing, 5.2.2) carrying its generic parameters.
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        fun describe<T: Drawable>(x: T) -> String {
            return "x"
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
        guard case .funcDecl(let fn) = r.module.decls.first else { XCTFail(); return }
        XCTAssertEqual(fn.generics.map(\.name), ["T"])
        XCTAssertEqual(fn.generics.first?.bounds, ["Drawable"])
    }

    func testTypeParamOutsideGenericScopeRejected() {
        let r = sema("""
        fun f(x: T) -> Int {
            return 0
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)   // T isn't a declared type or a parameter here
    }

    // MARK: - Generic functions: witness-passing + inference (5.2.2)

    func testGenericFunctionCallTypechecks() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
            var name: String { get }
        }
        struct Circle: Drawable {
            var name: String
            fun draw() -> String {
                return "O"
            }
        }
        fun describe<T: Drawable>(x: T) -> String {
            return x.name.concat(x.draw())
        }
        fun main() {
            print(describe(Circle(name: "c")))
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testGenericBoundViolationRejected() {
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Plain {
            var x: Int
        }
        fun describe<T: Drawable>(x: T) -> String {
            return x.draw()
        }
        fun main() {
            print(describe(Plain(x: 1)))
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("does not conform to 'Drawable'"), r.diagnostics.render())
    }

    func testGenericConflictingInferenceRejected() {
        let r = sema("""
        struct A {
            var x: Int
        }
        struct B {
            var y: Int
        }
        fun pair<T>(a: T, b: T) -> Int {
            return 0
        }
        fun main() {
            print(pair(A(x: 1), B(y: 2)))
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("conflicting types"), r.diagnostics.render())
    }

    func testGenericReturnTypeParamSubstitutes() {
        // `echo<T>(x: T) -> T` — the call's result is the inferred concrete type, so `.radius`
        // (a Circle-only field) resolves.
        let r = sema("""
        interface Drawable {
            fun draw() -> String
        }
        struct Circle: Drawable {
            var radius: Int
            fun draw() -> String {
                return "O"
            }
        }
        fun echo<T: Drawable>(x: T) -> T {
            return x
        }
        fun main() {
            let c = echo(Circle(radius: 5))
            print(c.radius)
        }
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testSelfBoundAccepted() {
        // A `Self`-mentioning interface is now usable as a generic bound (M5 5.6) — monomorphization
        // specializes the body to a concrete `T`, so `-> Self` is a direct call with no witness.
        // Both covariant (Cloneable) and contravariant (Combinable) bounds are allowed.
        let r = sema("""
        interface Cloneable {
            fun clone() -> Self
        }
        interface Combinable {
            fun combined(with: Self) -> Self
        }
        struct P: Cloneable {
            var x: Int
            fun clone() -> P { return P(x: x) }
        }
        struct Q: Combinable {
            var n: Int
            fun combined(with: Q) -> Q { return Q(n: n + with.n) }
        }
        fun dup<T: Cloneable>(v: T) -> T { return v.clone() }
        fun add<T: Combinable>(a: T, b: T) -> T { return a.combined(with: b) }
        fun main() {
            print(dup(P(x: 1)).x)
            print(add(Q(n: 2), Q(n: 3)).n)
        }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    // M5 5.3.2 — the `shared` bound.

    func testSharedBoundAcceptsShareableArg() {
        let r = sema("""
        struct Pair {
            let a: Int
            let b: Int
        }
        fun onTask<shared T>(x: T) -> T {
            return x
        }
        fun main() {
            let n = onTask(1)
            let p = onTask(Pair(a: 1, b: 2))
            print(n)
            print(p.a)
        }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    func testSharedBoundRejectsNonShareableArg() {
        let r = sema("""
        class Counter {
            var n: Int
        }
        fun onTask<shared T>(x: T) -> T {
            return x
        }
        fun main() {
            let c = Counter(n: 0)
            let x = onTask(c)
            print(x.n)
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("is not shareable"), r.diagnostics.render())
    }

    func testSharedBoundAcceptsDeeplyImmutableClass() {
        let r = sema("""
        class Config {
            let host: String
            let port: Int
        }
        fun onTask<shared T>(x: T) -> T {
            return x
        }
        fun main() {
            let c = Config(host: "h", port: 1)
            let x = onTask(c)
            print(x.host)
        }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    // An array is shareable when its elements are, also as a field of a generic type (`Wrap<Int>`'s `Array<T>`) and
    // inside a `shared T` (`Array<T>`).
    func testSharedBoundAcceptsArrayOfShareable() {
        let r = sema("""
        struct Wrap<T> {
            let xs: Array<T>
        }
        fun onTask<shared T>(x: T) -> T {
            return x
        }
        fun forward<shared T>(xs: Array<T>) -> Array<T> {
            return onTask(xs)
        }
        fun main() {
            let a = onTask([1, 2])
            let b = onTask([[1], [2]])
            let w = onTask(Wrap<Int>(xs: [3]))
            print(a.count + b.count + w.xs.count)
        }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    func testSharedBoundRejectsArrayOfMutableClass() {
        let r = sema("""
        class Counter {
            var n: Int
        }
        fun onTask<shared T>(x: T) -> T {
            return x
        }
        fun main() {
            let xs = onTask([Counter(n: 0)])
            print(xs.count)
        }
        """)
        XCTAssertTrue(r.diagnostics.render().contains("type 'Array<Counter>' is not shareable"), r.diagnostics.render())
    }

    func testSharedParamForwardsToSharedBound() {
        // A `shared T` in scope is itself shareable, so it satisfies another `shared` bound.
        let r = sema("""
        fun inner<shared U>(y: U) -> U {
            return y
        }
        fun outer<shared T>(x: T) -> T {
            return inner(x)
        }
        """)
        XCTAssertFalse(r.diagnostics.hasErrors, r.diagnostics.render())
    }

    func testNonSharedParamRejectedBySharedBound() {
        // A plain `<T>` is not known shareable, so it can't discharge a `shared` bound.
        let r = sema("""
        fun inner<shared U>(y: U) -> U {
            return y
        }
        fun outer<T>(x: T) -> T {
            return inner(x)
        }
        """)
        XCTAssertTrue(r.diagnostics.hasErrors)
        XCTAssertTrue(r.diagnostics.render().contains("is not shareable"), r.diagnostics.render())
    }

    // Runtime intrinsics are spelled on `Runtime`, which only the runtime tier may name
    // (`internals/runtime-subset.md` §5).
    func testRuntimeIntrinsicRejectedOutsideRuntimeTier() {
        let r = sema("fun f() -> Int { return Runtime.ticks() }")
        XCTAssertTrue(r.diagnostics.render().contains("undefined name 'Runtime'"), r.diagnostics.render())
    }

    func testRuntimeIntrinsicAcceptedInRuntimeTier() {
        let r = sema("fun f() -> Int { return Runtime.ticks() }", runtimeTier: true)
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testUserTypeNamedRuntimeIsOrdinary() {
        let r = sema("struct Runtime {\nvar x: Int\nstatic fun make() -> Int { return 7 }\n}\nfun f() -> Int { return Runtime.make() }")
        XCTAssertTrue(r.diagnostics.isEmpty, r.diagnostics.render())
    }

    func testRuntimeIntrinsicsAreOffRawPtr() {
        let r = sema("fun f() -> Int { return RawPtr.ticks() }", runtimeTier: true)
        XCTAssertTrue(r.diagnostics.render().contains("type 'RawPtr' has no static method 'ticks'"), r.diagnostics.render())
    }

    // Globals: module-private top-level `let`s (task 224).
    private func errors(_ r: SemaResult) -> String { r.diagnostics.render() }

    func testGlobalReadInFunction() {
        let r = sema("let limit = 64\nfun f() -> Int { return limit }")
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
        let globals = r.module.decls.compactMap { d -> NOIRGlobal? in if case .globalDecl(let g) = d { return g } else { return nil } }
        XCTAssertEqual(globals.map(\.name), ["limit"])
        XCTAssertEqual(globals.first?.type, .int)
    }

    func testGlobalsReferenceInAnyOrder() {
        let r = sema("let a = b + 1\nlet b = 2\nfun f() -> Int { return a }")
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
    }

    func testGlobalSelfReferenceRejected() {
        let r = sema("let a = b + 1\nlet b = a")
        XCTAssertTrue(errors(r).contains("depends on its own value"), errors(r))
    }

    func testTopLevelVarRejected() {
        let r = sema("var count = 0")
        XCTAssertTrue(errors(r).contains("top-level 'var' is not allowed"), errors(r))
    }

    func testPublicGlobalRejected() {
        let r = sema("public let limit = 64")
        XCTAssertTrue(errors(r).contains("a global is 'private' or 'internal'"), errors(r))
    }

    func testAssignToGlobalRejected() {
        let r = sema("struct P {\nvar x: Int\n}\nlet n = 1\nlet p = P(x: 1)\nfun f() {\n  n = 2\n  p.x = 3\n}")
        XCTAssertTrue(errors(r).contains("cannot assign to global 'n'"), errors(r))
        XCTAssertTrue(errors(r).contains("cannot assign to global 'p'"), errors(r))
    }

    func testGlobalStructOfValuesAccepted() {
        let r = sema("struct P {\nlet x: Int\nlet ok: Bool\n}\nlet origin = P(x: 0, ok: true)")
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
    }

    func testGlobalHoldingReferenceRejected() {
        let r = sema("class C {\nvar x: Int\n}\nlet c = C(x: 1)\nlet a = [1, 2]")
        XCTAssertTrue(errors(r).contains("'C' is not one"), errors(r))
        XCTAssertTrue(errors(r).contains("is not one"), errors(r))
        XCTAssertEqual(errors(r).components(separatedBy: "a global holds an immutable value").count - 1, 2, errors(r))
    }

    // Atomics on a pointer word keep it a pointer (task 263): each op takes its operands' type, `atomicLoad` the
    // context's, and a compare-and-swap's two words share one type.
    func testAtomicsOnRawPtrWords() {
        let src = """
        fun f(p: RawPtr, q: RawPtr) -> RawPtr {
            p.atomicStore(q, toByteOffset: 0)
            let a: RawPtr = p.atomicLoad(fromByteOffset: 0)
            let b: RawPtr = p.atomicExchange(a, atByteOffset: 8)
            let n: Int = p.atomicLoad(fromByteOffset: 16)
            let m: Int = p.atomicCas(n, n + 1, atByteOffset: 16)
            if m == n {
                return p.atomicCas(b, RawPtr.null, atByteOffset: 8)
            }
            return b
        }
        """
        let r = sema(src, runtimeTier: true)
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
    }

    func testAtomicCasRejectsMixedWords() {
        let src = """
        fun f(p: RawPtr, q: RawPtr) -> RawPtr {
            return p.atomicCas(q, 0, atByteOffset: 0)
        }
        """
        let r = sema(src, runtimeTier: true)
        XCTAssertTrue(r.diagnostics.render().contains("expects its desired to be 'RawPtr' like the other word"), r.diagnostics.render())
    }

    func testAtomicWordRejectsOtherTypes() {
        let src = """
        fun f(p: RawPtr) {
            p.atomicStore(true, toByteOffset: 0)
        }
        """
        let r = sema(src, runtimeTier: true)
        XCTAssertTrue(r.diagnostics.render().contains("RawPtr.atomicStore expects an 'Int' or 'RawPtr' value, got 'Bool'"), r.diagnostics.render())
    }

    // A context switch's message is one register: a pointer, or a number the receiver reads with `toInt()`.
    func testCtxSwitchMessageMayBeAnInt() {
        let src = """
        fun f(a: RawPtr, b: RawPtr) -> Int {
            let m = Runtime.ctxSwitch(from: a, to: b, message: -5)
            return m.toInt()
        }
        """
        let r = sema(src, runtimeTier: true)
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
    }

    func testRawPtrGlobalOnlyInRuntimeTier() {
        let src = "let p = RawPtr.null"
        XCTAssertTrue(errors(sema(src)).contains("'RawPtr' is not one"), errors(sema(src)))
        XCTAssertTrue(sema(src, runtimeTier: true).diagnostics.isEmpty, errors(sema(src, runtimeTier: true)))
    }

    func testLocalShadowsGlobal() {
        let r = sema("let n = 1\nfun f() -> Bool {\n  let n = true\n  return n\n}")
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
    }

    // A global folds at compile time when its initializer is built from literals, arithmetic, struct and
    // payload-free enum values, and constant globals (substituted in); a call makes it a startup global.
    func testGlobalConstantClassification() {
        let r = sema("struct P {\nlet x: Int\n}\nlet a = 2 * 3\nlet b = a + 1\nlet p = P(x: b)\nfun seven() -> Int { return 7 }\nlet c = seven()")
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
        var byName: [String: NOIRGlobal] = [:]
        for d in r.module.decls { if case .globalDecl(let g) = d { byName[g.name] = g } }
        XCTAssertEqual(byName["a"]?.isConstant, true)
        XCTAssertEqual(byName["b"]?.isConstant, true)
        XCTAssertEqual(byName["p"]?.isConstant, true)
        XCTAssertEqual(byName["c"]?.isConstant, false)
        // `b` reads `a`: the folded value carries `a`'s expression, not a read of `a`.
        if case .binary(_, let l, _) = byName["b"]?.value.kind { XCTAssertFalse({ if case .globalRef = l.kind { return true }; return false }()) }
        else { XCTFail("expected b = a + 1 as a binary") }
    }

    func testComputedStringGlobalRejected() {
        let r = sema("fun name() -> String { return \"x\" }\nlet s = name()")
        XCTAssertTrue(errors(r).contains("a global holding a 'String' must be a literal"), errors(r))
    }

    // `Runtime.staticStorage` is a constant global's whole initializer; a global reading it stays a read, so the
    // block is reserved once.
    func testStaticStorageGlobal() {
        let r = sema("let block = Runtime.staticStorage(bytes: 16, align: 8)\nlet alias = block", runtimeTier: true)
        XCTAssertTrue(r.diagnostics.isEmpty, errors(r))
        var byName: [String: NOIRGlobal] = [:]
        for d in r.module.decls { if case .globalDecl(let g) = d { byName[g.name] = g } }
        XCTAssertEqual(byName["block"]?.isConstant, true)
        XCTAssertEqual(byName["block"]?.type, .rawPtr)
        XCTAssertEqual(byName["alias"]?.isConstant, true)
        if case .globalRef("block") = byName["alias"]?.value.kind {} else { XCTFail("alias should read block") }
    }

    func testStaticStorageRejectedOutsideAGlobalInitializer() {
        let site = "'Runtime.staticStorage' is legal only as a global's whole initializer"
        let inBody = sema("fun f() -> RawPtr { return Runtime.staticStorage(bytes: 8, align: 8) }", runtimeTier: true)
        XCTAssertTrue(errors(inBody).contains(site), errors(inBody))
        let nested = sema("let p = Runtime.staticStorage(bytes: 8, align: 8).advanced(by: 4)", runtimeTier: true)
        XCTAssertTrue(errors(nested).contains(site), errors(nested))
    }

    func testReserveZeroed() {
        let ok = sema("fun f(n: Int) -> RawPtr { return Runtime.reserveZeroed(bytes: n * 8, align: 4096) }", runtimeTier: true)
        XCTAssertTrue(ok.diagnostics.isEmpty, errors(ok))
        let outside = sema("fun f() -> RawPtr { return Runtime.reserveZeroed(bytes: 8, align: 8) }")
        XCTAssertTrue(errors(outside).contains("undefined name 'Runtime'"), errors(outside))
    }

    func testAllocUninitialized() {
        let ok = sema("fun f(n: Int) -> RawPtr { return Runtime.allocUninitialized(bytes: n, align: 16) }", runtimeTier: true)
        XCTAssertTrue(ok.diagnostics.isEmpty, errors(ok))
        let labels = sema("fun f() -> RawPtr { return Runtime.allocUninitialized(8, 16) }", runtimeTier: true)
        XCTAssertFalse(labels.diagnostics.isEmpty)
        let outside = sema("fun f() -> RawPtr { return Runtime.allocUninitialized(bytes: 8, align: 8) }")
        XCTAssertTrue(errors(outside).contains("undefined name 'Runtime'"), errors(outside))
    }

    func testPhysicalMemory() {
        let ok = sema("fun f() -> Int { return Runtime.physicalMemory() }", runtimeTier: true)
        XCTAssertTrue(ok.diagnostics.isEmpty, errors(ok))
        let args = sema("fun f() -> Int { return Runtime.physicalMemory(1) }", runtimeTier: true)
        XCTAssertFalse(args.diagnostics.isEmpty)
        let outside = sema("fun f() -> Int { return Runtime.physicalMemory() }")
        XCTAssertTrue(errors(outside).contains("undefined name 'Runtime'"), errors(outside))
    }

    func testStaticStorageArguments() {
        let literal = sema("let n = 8\nlet p = Runtime.staticStorage(bytes: n, align: 8)", runtimeTier: true)
        XCTAssertTrue(errors(literal).contains("takes integer literals for 'bytes' and 'align'"), errors(literal))
        let align = sema("let p = Runtime.staticStorage(bytes: 8, align: 12)", runtimeTier: true)
        XCTAssertTrue(errors(align).contains("'align' a power of two up to 4096"), errors(align))
        let empty = sema("let p = Runtime.staticStorage(bytes: 0, align: 8)", runtimeTier: true)
        XCTAssertTrue(errors(empty).contains("'bytes' above 0"), errors(empty))
    }
}

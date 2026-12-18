import parse
import noir
import ast
import support
import XCTest
import sema

final class ParserTests: XCTestCase {

    private func parse(_ source: String) -> Program {
        var lexer = Lexer(source)
        var parser = Parser(lexer.tokenize())
        return parser.parse()
    }

    func testStructDecl() {
        let p = parse("struct Point {\nvar x: Int\nvar y: Int\n}")
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.name, "Point")
        XCTAssertEqual(s.fields.count, 2)
        XCTAssertEqual(s.fields[0].name, "x")
        XCTAssertEqual(s.fields[1].type.name, "Int")
    }

    func testEnumDecl() {
        let p = parse("enum Shape { case circle(radius: Int) case rect(w: Int, h: Int) }")
        guard case .enumDecl(let e) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(e.name, "Shape")
        XCTAssertEqual(e.cases.count, 2)
        XCTAssertEqual(e.cases[0].name, "circle")
        XCTAssertEqual(e.cases[0].fields[0].name, "radius")
        XCTAssertEqual(e.cases[1].fields.count, 2)
    }

    func testClassDecl() {
        let p = parse("class Buffer {\nvar data: Point\n}")
        guard case .classDecl(let c) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(c.name, "Buffer")
        XCTAssertEqual(c.fields.count, 1)
    }

    func testStructWithMethod() {
        // A `fun` member on its own line parses as a method, fields stay intact.
        let p = parse("""
        struct Point {
            var x: Int
            var y: Int
            fun sum() -> Int { return x + y }
        }
        """)
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.fields.count, 2)
        XCTAssertEqual(s.methods.count, 1)
        XCTAssertEqual(s.methods[0].name, "sum")
        XCTAssertEqual(s.methods[0].returnType?.name, "Int")
    }

    func testClassWithMethod() {
        let p = parse("""
        class Counter {
            var n: Int
            fun get() -> Int { return n }
        }
        """)
        guard case .classDecl(let c) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(c.fields.count, 1)
        XCTAssertEqual(c.methods.count, 1)
        XCTAssertEqual(c.methods[0].name, "get")
    }

    func testLetAndVarFields() {
        let p = parse("""
        struct P {
            let x: Int
            var y: Int
        }
        """)
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.fields.count, 2)
        XCTAssertFalse(s.fields[0].isMutable)   // let
        XCTAssertTrue(s.fields[1].isMutable)    // var
    }

    func testLeadingDotParsesAsImplicitMember() {
        let p = parse("fun f() { let t: Shape = .rect(w: 2, h: 3) }")
        guard case .funcDecl(let f) = p.decls[0],
              case .binding(let b) = f.body[0],
              case .call(let callee, let args, _) = b.value,
              case .implicitMember(let name, _) = callee else { XCTFail(); return }
        XCTAssertEqual(name, "rect")
        XCTAssertEqual(args.count, 2)
    }

    func testActorDecl() {
        let p = parse("actor Counter {\nvar count: Int = 0\non bump(by: Point) { count += by.x } }")
        guard case .actorDecl(let a) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(a.name, "Counter")
        XCTAssertEqual(a.fields.count, 1)
        XCTAssertEqual(a.fields[0].name, "count")
        XCTAssertNotNil(a.fields[0].initializer)
        XCTAssertEqual(a.handlers.count, 1)
        XCTAssertEqual(a.handlers[0].name, "bump")
        XCTAssertEqual(a.handlers[0].params[0].label, "by")
    }

    func testFuncDecl() {
        let p = parse("fun area(s: Shape) -> Int { return 0 }")
        guard case .funcDecl(let f) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(f.name, "area")
        XCTAssertEqual(f.params[0].label, "s")
        XCTAssertEqual(f.params[0].type.name, "Shape")
        XCTAssertEqual(f.returnType?.name, "Int")
        XCTAssertEqual(f.body.count, 1)
    }

    func testSwitchStmt() {
        let src = """
        fun area(s: Shape) -> Int {
            switch s {
            case .circle(let r):      return 3 * r * r
            case .rect(let w, let h): return w * h
            }
        }
        """
        let p = parse(src)
        guard case .funcDecl(let f) = p.decls[0],
              case .switchStmt(let sw) = f.body[0] else { XCTFail(); return }
        XCTAssertEqual(sw.cases.count, 2)
        guard case .enumCase(let name, let bindings, _) = sw.cases[0].pattern else { XCTFail(); return }
        XCTAssertEqual(name, "circle")
        XCTAssertEqual(bindings, ["r"])
        guard case .enumCase(_, let bindings2, _) = sw.cases[1].pattern else { XCTFail(); return }
        XCTAssertEqual(bindings2, ["w", "h"])
    }

    func testBinaryExpr() {
        let p = parse("fun f() -> Int { return 3 * 4 + 1 }")
        guard case .funcDecl(let f) = p.decls[0],
              case .ret(let expr?, _) = f.body[0],
              case .binary(let op, _, _, _) = expr else { XCTFail(); return }
        XCTAssertEqual(op, .add)  // + binds looser than *, so top-level op is add
    }

    func testLogicalOperatorPrecedence() {
        // `a && b || c` parses as `(a && b) || c` — `||` is loosest, so it is the top-level op.
        let p = parse("fun f(a: Bool, b: Bool, c: Bool) -> Bool { return a && b || c }")
        guard case .funcDecl(let f) = p.decls[0],
              case .ret(let expr?, _) = f.body[0],
              case .binary(.or, let lhs, _, _) = expr,
              case .binary(.and, _, _, _) = lhs else { XCTFail(); return }
    }

    func testLogicalAndBindsLooserThanComparison() {
        // `a == b && c` parses as `(a == b) && c` — `&&` is looser than `==`.
        let p = parse("fun f(a: Int, b: Int, c: Bool) -> Bool { return a == b && c }")
        guard case .funcDecl(let f) = p.decls[0],
              case .ret(let expr?, _) = f.body[0],
              case .binary(.and, let lhs, _, _) = expr,
              case .binary(.eq, _, _, _) = lhs else { XCTFail(); return }
    }

    func testGroupingParens() {
        // Parens invert the natural precedence: without them + binds looser than *, so the
        // top-level op would be add; grouping the sum makes multiply the outermost op.
        let p = parse("fun f() -> Int { return (3 + 4) * 2 }")
        guard case .funcDecl(let f) = p.decls[0],
              case .ret(let expr?, _) = f.body[0],
              case .binary(let op, let lhs, _, _) = expr else { XCTFail(); return }
        XCTAssertEqual(op, .mul)
        guard case .binary(let innerOp, _, _, _) = lhs else { XCTFail(); return }
        XCTAssertEqual(innerOp, .add)  // the grouped sub-expression
    }

    func testGroupedExprTakesPostfix() {
        // A call / member / subscript attaches to a parenthesized expression via parsePostfix.
        let p = parse("fun f() -> Int { return (3 + 4).foo }")
        guard case .funcDecl(let f) = p.decls[0],
              case .ret(let expr?, _) = f.body[0],
              case .member(let inner, let field, _) = expr,
              case .binary(.add, _, _, _) = inner else { XCTFail(); return }
        XCTAssertEqual(field, "foo")
    }

    func testStaticMethodParses() {
        let p = parse("struct P {\nvar x: Int\nstatic fun origin() -> P { return P(x: 0) }\nfun sum() -> Int { return x }\n}")
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.methods.first { $0.name == "origin" }?.isStatic, true)
        XCTAssertEqual(s.methods.first { $0.name == "sum" }?.isStatic, false)
    }

    func testLabeledCall() {
        let p = parse("fun f() -> Int { return Point(x: 1, y: 2).x }")
        guard case .funcDecl(let f) = p.decls[0],
              case .ret(let expr?, _) = f.body[0],
              case .member(let inner, let field, _) = expr,
              case .call(_, let args, _) = inner else { XCTFail(); return }
        XCTAssertEqual(field, "x")
        XCTAssertEqual(args.count, 2)
        XCTAssertEqual(args[0].label, "x")
        XCTAssertEqual(args[1].label, "y")
    }

    func testActorMethodCall() {
        // Actor construction is a plain call; method calls are plain member-call expressions.
        let p = parse("fun main() { let c = Counter() c.bump(by: p) }")
        guard case .funcDecl(let f) = p.decls[0] else { XCTFail(); return }
        // Construction: Counter()
        guard case .binding(let b) = f.body[0],
              case .call(let ctor, _, _) = b.value,
              case .ident(let ctorName, _) = ctor else { XCTFail(); return }
        XCTAssertEqual(ctorName, "Counter")
        // Method call: c.bump(by: p)
        guard case .expr(let callExpr) = f.body[1],
              case .call(let callee, let args, _) = callExpr,
              case .member(_, let handler, _) = callee else { XCTFail(); return }
        XCTAssertEqual(handler, "bump")
        XCTAssertEqual(args[0].label, "by")
    }

    func testHandlerReturnType() {
        let p = parse("actor Counter {\nvar count: Int = 0\non getCount() -> Int { return count } }")
        guard case .actorDecl(let a) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(a.handlers[0].returnType?.name, "Int")
    }

    func testComputedProperty() {
        // A bare-body property is read-only; a get/set property records its setter param.
        let p = parse("""
        struct Rect {
            var w: Int
            var area: Int { w * w }
            var scale: Int {
                get { w }
                set(s) { w = s }
            }
        }
        """)
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.fields.count, 1)          // only `w` is stored
        XCTAssertEqual(s.properties.count, 2)
        XCTAssertEqual(s.properties[0].name, "area")
        XCTAssertNil(s.properties[0].setter)
        XCTAssertEqual(s.properties[1].name, "scale")
        XCTAssertEqual(s.properties[1].setter?.paramName, "s")
    }

    func testStaticInterfaceRequirementParses() {
        let p = parse("""
        interface Zeroable {
            static fun zero() -> Self
            fun get() -> Int
        }
        """)
        guard case .interfaceDecl(let i) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(i.methods.first { $0.name == "zero" }?.isStatic, true)
        XCTAssertEqual(i.methods.first { $0.name == "get" }?.isStatic, false)
    }

    func testInterfaceDecl() {
        let p = parse("""
        interface Drawable {
            fun draw() -> String
            var name: String { get }
            var count: Int { get set }
            fun describe() -> String { return name }
        }
        """)
        guard case .interfaceDecl(let i) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(i.name, "Drawable")
        XCTAssertEqual(i.methods.count, 2)
        XCTAssertNil(i.methods[0].defaultBody)        // `draw` is a mandatory requirement
        XCTAssertNotNil(i.methods[1].defaultBody)     // `describe` is an overridable default
        XCTAssertEqual(i.properties.count, 2)
        XCTAssertFalse(i.properties[0].isSettable)    // name { get }
        XCTAssertTrue(i.properties[1].isSettable)     // count { get set }
    }

    func testConformanceClauseParses() {
        let p = parse("""
        struct Circle: Drawable {
            var name: String
            fun draw() -> String { return name }
        }
        extension Circle: Sized {
            fun size() -> Int { return 1 }
        }
        """)
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.conformances.map(\.name), ["Drawable"])
        guard case .extensionDecl(let x) = p.decls[1] else { XCTFail(); return }
        XCTAssertEqual(x.conformance?.name, "Sized")
    }

    func testInterfaceRefinement() {
        let p = parse("""
        interface Named {
            var name: String { get }
        }
        interface Drawable: Named {
            fun draw() -> String
        }
        """)
        guard case .interfaceDecl(let i) = p.decls[1] else { XCTFail(); return }
        XCTAssertEqual(i.name, "Drawable")
        XCTAssertEqual(i.refines.map(\.name), ["Named"])
    }

    // A global: a top-level `let` with optional visibility and type annotation (task 224).
    func testGlobalDecl() {
        let p = parse("private let limit: Int = 64\nlet name = \"nomu\"\nfun f() -> Int { return limit }")
        XCTAssertEqual(p.decls.count, 3)
        guard case .globalDecl(let g) = p.decls[0] else { XCTFail("expected a global"); return }
        XCTAssertEqual(g.name, "limit")
        XCTAssertEqual(g.visibility, .private)
        XCTAssertEqual(g.type?.name, "Int")
        XCTAssertFalse(g.isMutable)
        guard case .globalDecl(let h) = p.decls[1] else { XCTFail("expected a global"); return }
        XCTAssertNil(h.type)
        XCTAssertEqual(h.visibility, .internal)
    }

    // A top-level `var` parses so sema can report it.
    func testTopLevelVarParses() {
        let p = parse("var count = 0")
        guard case .globalDecl(let g) = p.decls.first else { XCTFail("expected a global"); return }
        XCTAssertTrue(g.isMutable)
    }

    // An operator after `fun` is the function's name; `<<` and `>>` are two adjacent tokens, as in expressions.
    func testOperatorFunctionNames() {
        let ops = ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>", "==", "!=", "<", ">", "<=", ">=", "!", "~"]
        let body = ops.map { "    static fun \($0)(lhs: V, rhs: V) -> V { return lhs }" }.joined(separator: "\n")
        let diags = DiagnosticSink()
        var lexer = Lexer("struct V {\n\(body)\n}", diagnostics: diags)
        var parser = Parser(lexer.tokenize(), diagnostics: diags)
        let p = parser.parse()
        XCTAssertFalse(diags.hasErrors, diags.render())
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.methods.map(\.name), ops)
        XCTAssertTrue(s.methods.allSatisfy { $0.isStatic && $0.params.count == 2 })
    }

    // `< <T>` is the operator `<` with a type parameter list, which sema rejects; `<<` needs the two tokens adjacent.
    func testOperatorFunctionNameThenTypeParameters() {
        let p = parse("struct V {\n    static fun < <T>(lhs: V, rhs: V) -> Bool { return true }\n}")
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.methods.first?.name, "<")
        XCTAssertEqual(s.methods.first?.generics.map(\.name), ["T"])
    }

    // An extension takes `static fun`, operator functions among them.
    func testExtensionStaticFunctions() {
        let p = parse("extension V {\n    static fun make() -> V { return V() }\n    static fun -(v: V) -> V { return v }\n}")
        guard case .extensionDecl(let x) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(x.methods.map(\.name), ["make", "-"])
        XCTAssertTrue(x.methods.allSatisfy(\.isStatic))
    }

    // Each compound assignment carries its operator; `<<=` and `>>=` are a `<` or `>` and an adjacent `<=` or `>=`.
    func testCompoundAssignments() {
        let ops: [(String, BinOp)] = [("+=", .add), ("-=", .sub), ("*=", .mul), ("/=", .div), ("%=", .mod),
                                      ("&=", .bitAnd), ("|=", .bitOr), ("^=", .bitXor), ("<<=", .shl), (">>=", .shr)]
        let body = ops.map { "x \($0.0) 1" }.joined(separator: "\n")
        let diags = DiagnosticSink()
        var lexer = Lexer("fun f() {\nvar x = 0\n\(body)\n}", diagnostics: diags)
        var parser = Parser(lexer.tokenize(), diagnostics: diags)
        let p = parser.parse()
        XCTAssertFalse(diags.hasErrors, diags.render())
        guard case .funcDecl(let f) = p.decls[0] else { XCTFail(); return }
        let parsed = f.body.dropFirst().compactMap { st -> BinOp? in if case .compoundAssign(let op, _, _, _) = st { return op }; return nil }
        XCTAssertEqual(parsed, ops.map(\.1))
        // `a < <= b` is no `<<=`: the two must be adjacent.
        XCTAssertEqual(parse("fun g(a: Int) -> Bool { return a < -1 }").decls.count, 1)
    }

    // `&+ &- &*` sit with `+ - *`, `&<< &>>` (three adjacent tokens) with the shifts; `& -x` with a space is `&` of a
    // negation, `&-x` the wrapping subtraction.
    func testWrappingOperators() {
        func op(_ src: String) -> Expr? {
            guard case .funcDecl(let f) = parse("fun f(a: Int, b: Int, c: Int) -> Int { return \(src) }").decls.first,
                  case .ret(let e?, _) = f.body.first else { return nil }
            return e
        }
        guard case .binary(.wrapAdd, _, .binary(.wrapMul, _, _, _), _)? = op("a &+ b &* c") else { XCTFail("&+ &*"); return }
        guard case .binary(.wrapSub, _, .binary(.maskShl, _, _, _), _)? = op("a &- (b &<< c)") else {
            XCTFail("&- &<<"); return
        }
        guard case .binary(.bitAnd, _, .binary(.maskShr, _, _, _), _)? = op("a & b &>> c") else { XCTFail("& &>>"); return }
        guard case .binary(.bitAnd, _, .unary(.neg, _, _), _)? = op("a & -b") else { XCTFail("& -"); return }
        guard case .binary(.wrapSub, _, _, _)? = op("a &-b") else { XCTFail("&-"); return }
        let diags = DiagnosticSink()
        var lexer = Lexer("fun g() {\nvar x = 0\nx &+= 1\nx &-= 1\nx &*= 2\nx &<<= 3\nx &>>= 1\n}", diagnostics: diags)
        var parser = Parser(lexer.tokenize(), diagnostics: diags)
        let p = parser.parse()
        XCTAssertFalse(diags.hasErrors, diags.render())
        guard case .funcDecl(let g) = p.decls[0] else { XCTFail(); return }
        let ops = g.body.dropFirst().compactMap { st -> BinOp? in if case .compoundAssign(let op, _, _, _) = st { return op }; return nil }
        XCTAssertEqual(ops, [.wrapAdd, .wrapSub, .wrapMul, .maskShl, .maskShr])
        let names = parse("struct V {\n    static fun &+(a: V, b: V) -> V { return a }\n    static fun &<<(a: V, n: Int) -> V { return a }\n    fun &>>=(n: Int) { }\n}")
        guard case .structDecl(let v) = names.decls[0] else { XCTFail(); return }
        XCTAssertEqual(v.methods.map(\.name), ["&+", "&<<", "&>>="])
    }

    // `for <name> in <sequence> { body }`; a loop variable that is no name is one error, and the rest still parses.
    func testForStmt() {
        guard case .funcDecl(let f) = parse("fun f(n: Int) { for i in 0..<n - 1 { break } }").decls.first,
              case .forStmt(let st)? = f.body.first else { XCTFail("for"); return }
        XCTAssertEqual(st.name, "i")
        guard case .binary(.range, _, .binary(.sub, _, _, _), _) = st.sequence else { XCTFail("sequence"); return }
        guard case .breakStmt? = st.body.first else { XCTFail("body"); return }
        let diags = DiagnosticSink()
        var lexer = Lexer("fun g() { for 3 in xs { print(1) } }", diagnostics: diags)
        var parser = Parser(lexer.tokenize(), diagnostics: diags)
        let p = parser.parse()
        XCTAssertEqual(diags.diagnostics.map(\.message), ["expected the loop variable's name after 'for', got intLit(3)"])
        guard case .funcDecl(let g) = p.decls.first, case .forStmt(let bad)? = g.body.first else { XCTFail("recovery"); return }
        XCTAssertEqual(bad.body.count, 1)
    }

    // `..<` sits between comparison and `|`, and does not chain.
    func testRangeOperator() {
        func op(_ src: String) -> Expr? {
            guard case .funcDecl(let f) = parse("fun f(a: Int, b: Int, c: Int) -> Int { return \(src) }").decls.first,
                  case .ret(let e?, _) = f.body.first else { return nil }
            return e
        }
        guard case .binary(.range, _, .binary(.sub, _, _, _), _)? = op("a..<b - 1") else { XCTFail("..< -"); return }
        guard case .binary(.range, .binary(.mul, _, _, _), .binary(.bitOr, _, _, _), _)? = op("a * 2..<b | c") else {
            XCTFail("* ..< |"); return
        }
        guard case .binary(.eq, .binary(.range, _, _, _), .binary(.range, _, _, _), _)? = op("a..<b == b..<c") else {
            XCTFail("..< =="); return
        }
        guard case .binary(.range, .binary(.range, _, _, _), _, _)? = op("(a..<b)..<c") else { XCTFail("(..<)..<"); return }
        let diags = DiagnosticSink()
        var lexer = Lexer("fun g(a: Int) { let r = a..<a..<a }", diagnostics: diags)
        var parser = Parser(lexer.tokenize(), diagnostics: diags)
        _ = parser.parse()
        XCTAssertTrue(diags.render().contains("'..<' does not chain"), diags.render())
        let names = parse("struct V {\n    static fun ..<(a: V, b: V) -> Int { return 0 }\n}")
        guard case .structDecl(let v) = names.decls[0] else { XCTFail(); return }
        XCTAssertEqual(v.methods.map(\.name), ["..<"])
    }

    func testCompoundOperatorFunctionNames() {
        let p = parse("struct V {\n    fun +=(rhs: V) { }\n    fun <<=(n: Int) { }\n    fun >>=(n: Int) { }\n}")
        guard case .structDecl(let s) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(s.methods.map(\.name), ["+=", "<<=", ">>="])
    }

    // An interface requires an operator by its spelling; the extension merge names it by its word, its witness slot.
    func testInterfaceOperatorRequirements() {
        let p = parse("interface Ordered {\n    static fun <(lhs: Self, rhs: Self) -> Bool\n    static fun -(x: Self) -> Self\n    fun size() -> Int\n}")
        guard case .interfaceDecl(let i) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(i.methods.map(\.name), ["<", "-", "size"])
        guard case .interfaceDecl(let merged) = mergeExtensions(p, into: DiagnosticSink()).decls[0] else { XCTFail(); return }
        XCTAssertEqual(merged.methods.map(\.name), ["$lt", "$neg", "size"])
    }

    // Associated types (task 118): declared in an interface, bounded or not; bound in a conformer's body and in a
    // conformance extension; projected through a dotted path; constrained by a `where` clause.
    func testAssociatedTypes() {
        let p = parse("""
        interface Sequence {
            type Iter: Iterator & Sized
            type Plain
            fun iterator() -> Iter
        }
        struct Countdown: Iterator {
            type Element = Int
            var n: Int
            fun next() -> Option<Int> { return .none }
        }
        extension Box: Holder {
            type Item = Array<Int>
        }
        fun sum<S: Sequence>(s: S) -> Int where S.Iter: Counted, S.Iter.Element == Int { return 0 }
        """)
        guard case .interfaceDecl(let i) = p.decls[0] else { XCTFail(); return }
        XCTAssertEqual(i.associatedTypes.map(\.name), ["Iter", "Plain"])
        XCTAssertEqual(i.associatedTypes[0].bounds.map(\.name), ["Iterator", "Sized"])
        XCTAssertEqual(i.associatedTypes[1].bounds.count, 0)
        XCTAssertEqual(i.methods.map(\.name), ["iterator"])
        guard case .structDecl(let c) = p.decls[1] else { XCTFail(); return }
        XCTAssertEqual(c.typeBindings.map(\.name), ["Element"])
        XCTAssertEqual(c.typeBindings[0].type.name, "Int")
        XCTAssertEqual(c.fields.count, 1)
        guard case .extensionDecl(let x) = p.decls[2] else { XCTFail(); return }
        XCTAssertEqual(x.typeBindings.map(\.name), ["Item"])
        XCTAssertEqual(x.typeBindings[0].type.genericArgs?.count, 1)
        guard case .funcDecl(let f) = p.decls[3] else { XCTFail(); return }
        XCTAssertEqual(f.whereClauses.count, 2)
        guard case .conformance(let t, let bounds, _) = f.whereClauses[0] else { XCTFail(); return }
        XCTAssertEqual(t.written, "S.Iter")
        XCTAssertEqual(bounds.map(\.name), ["Counted"])
        guard case .sameType(let lhs, let rhs, _) = f.whereClauses[1] else { XCTFail(); return }
        XCTAssertEqual(lhs.qualifier, "S")
        XCTAssertEqual(lhs.name, "Iter")
        XCTAssertEqual(lhs.members, ["Element"])
        XCTAssertEqual(rhs.written, "Int")
        XCTAssertTrue(dumpAST(p).contains("FuncDecl 'sum'(s: S) -> Int where S.Iter: Counted, S.Iter.Element == Int"))
    }

    // `type` and `where` are keywords: neither names a value.
    func testTypeAndWhereAreKeywords() {
        var lexer = Lexer("type where types")
        let kinds = lexer.tokenize().map(\.kind)
        XCTAssertEqual(kinds, [.kwType, .kwWhere, .ident("types"), .eof])
    }
}

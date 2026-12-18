import noir
import ast
import support
// `for x in e { body }` (`loops.md`), lowered to the `while` it stands for:
//
//     let $seqN = e
//     var $itN = $seqN.iterator()
//     while true {
//         switch $itN.next() {
//         case .some(let x): body
//         case .none: break
//         }
//     }
//
// `e` is evaluated once, and must conform to `Sequence`; `x` is a `let` of its `Element`, bound afresh on each pass.
// A `break` in the body leaves the `while`, and a `continue` goes back to its `next()`, since a `switch` is no target
// of either. The `$` keeps the hidden names out of any a program can write.
//
// An array's iterator is made here instead, `var $itN = ArrayIterator(items: __loopSequence(e, bodyWrites), index:
// 0)`, and `__loopSequenceEnd()` follows the loop, so that the iterator holds the array without marking it shared
// where it can (`NOIRExpr.loopSequence`), and a mutation after the loop writes in place. A mutation in the body still
// copies the array first, so the loop goes on over the elements it started with.
//
// A capability namespace over `Sema`, entered from statement lowering.
enum ForLoops {

    static func lower(_ s: inout Sema, _ st: ForStmt) -> NOIRStmt {
        let span = st.span, at = st.sequenceSpan
        s.pushScope()
        defer { s.popScope() }
        let seq = "$seq\(s.forCounter)", it = "$it\(s.forCounter)"
        s.forCounter += 1
        let binding = NOIRGen.lowerStmt(&s, .binding(BindingStmt(isMutable: false, name: seq, type: nil, value: st.sequence, span: at)))
        let type = s.lookup(seq) ?? .error
        guard type == .error || isSequence(&s, type) else {
            s.diags.error("'for … in' iterates a 'Sequence', and '\(OperatorCalls.shown(type))' does not conform to 'Sequence'", at: at)
            // The body is still checked, its loop variable of no known type.
            s.pushScope()
            s.declare(st.name, .error)
            s.loopDepth += 1
            let body = NOIRGen.lowerBlock(&s, st.body)
            s.loopDepth -= 1
            s.popScope()
            return block([binding, NOIRStmt(kind: .whileStmt(cond: NOIRExpr(type: .bool, span: span, kind: .boolLit(false)),
                                                             body: body), span: span)], at: span)
        }
        var stmts: [NOIRStmt]
        var end: NOIRStmt? = nil
        if case .letBinding(_, _, let sequence) = binding.kind, case .array = type,
           let iterType = AssociatedTypes.binding(s, of: type, "Iter"), case .generic(let iterDecl, _) = iterType {
            let marker = NOIRGen.irVar(NOIRExpr.loopSequence, .function(params: [type, .bool], ret: type), at)
            let held = NOIRExpr(type: type, span: at, kind: .call(callee: marker, args: [
                NOIRArg(label: nil, value: sequence),
                NOIRArg(label: nil, value: NOIRExpr(type: .bool, span: at, kind: .boolLit(bodyWrites(s, st.sequence, st.body)))),
            ], typeArgs: []))
            // `ArrayIterator`'s fields, in order (the prelude's declaration).
            let make = NOIRExpr(type: iterType, span: at, kind: .construct(typeName: iterDecl, args: [
                NOIRArg(label: "items", value: held),
                NOIRArg(label: "index", value: NOIRExpr(type: .int, span: at, kind: .intLit(0))),
            ]))
            stmts = [NOIRStmt(kind: .letBinding(name: it, isMutable: true, value: make), span: at)]
            s.declare(it, iterType, isMutable: true)
            let endCallee = NOIRGen.irVar(NOIRExpr.loopSequenceEnd, .function(params: [], ret: .void), span)
            end = NOIRStmt(kind: .exprStmt(NOIRExpr(type: .void, span: span, kind: .call(callee: endCallee, args: [], typeArgs: []))),
                           span: span)
        } else {
            stmts = [binding, NOIRGen.lowerStmt(&s, .binding(BindingStmt(
                isMutable: true, name: it, type: nil,
                value: .call(.member(.ident(seq, span: at), "iterator", span: at), [], span: at), span: at)))]
        }
        let next = SwitchStmt(subject: .call(.member(.ident(it, span: at), "next", span: at), [], span: at), cases: [
            CaseArm(pattern: .enumCase(name: "some", bindings: [st.name], span: span), body: st.body, span: span),
            CaseArm(pattern: .enumCase(name: "none", bindings: [], span: span), body: [.breakStmt(span: span)], span: span),
        ], span: span)
        stmts.append(NOIRGen.lowerStmt(&s, .whileStmt(WhileStmt(cond: .boolLit(true, span: span), body: [.switchStmt(next)], span: span))))
        if let end { stmts.append(end) }
        return block(stmts, at: span)
    }

    // Whether a value of `t` is a sequence: a type conforming to `Sequence`, a type parameter or associated type bound
    // by it, or an `any` or `some` of it (`any Sequence<Element = Int, …>` is an interface of its own, made from it).
    private static func isSequence(_ s: inout Sema, _ t: Type) -> Bool {
        let interfaces: [String]
        switch t {
        case .existential(let i): interfaces = [i]
        case .composition(let is_): interfaces = is_
        case .opaque(let is_, _): interfaces = is_
        default: return GenericInference.typeConforms(&s, t, to: "Sequence")
        }
        return interfaces.contains { i in
            let base = s.interfaceStore.constrained.first { $0.name == i }?.base ?? i
            return base == "Sequence" || s.transitiveBases(base).contains("Sequence")
        }
    }

    // MARK: - What the body writes

    // Whether `body` may write the array `sequence` is read from: assign to a place that overlaps it, or call a method
    // on one, but for a method of the array itself that leaves it unchanged (`NOIRGen.arrayMutators`). Two places
    // overlap when one's path is a prefix of the other's, an index matching any index: `bag.n` leaves `bag.items` alone,
    // and `grid[j]` may be `grid[i]`. A field of `self` by its bare name is `self`'s. The test is by name, so it errs
    // toward a write: a local of the same name declared in the body counts, and so do a closure's own writes. A
    // sequence read from no variable (a call's result, a literal) has no other holder, and nothing writes it.
    private static func bodyWrites(_ s: Sema, _ sequence: Expr, _ body: Block) -> Bool {
        func path(_ e: Expr) -> [String]? {
            switch e {
            case .ident(let name, _): return s.isSelfField(name) ? ["self", name] : [name]
            case .member(let base, let field, _): return path(base).map { $0 + [field] }
            case .index(let base, _, _): return path(base).map { $0 + ["[]"] }
            default: return nil
            }
        }
        guard let target = path(sequence) else { return false }
        func overlaps(_ e: Expr) -> Bool {
            guard let p = path(e) else { return false }
            return zip(p, target).allSatisfy { $0 == $1 }
        }
        var found = false
        func stmt(_ st: Stmt) {
            switch st {
            case .binding(let b): expr(b.value)
            case .fiberStart(let call, _): expr(call)
            case .selectStmt(let sel):
                for arm in sel.arms { expr(arm.op); arm.body.forEach(stmt) }
                sel.defaultBody?.forEach(stmt)
            case .assign(let lhs, let rhs, _), .compoundAssign(_, let lhs, let rhs, _):
                if overlaps(lhs) { found = true }
                expr(lhs); expr(rhs)
            case .ret(let e, _): if let e { expr(e) }
            case .ifStmt(let i): expr(i.cond); i.thenBody.forEach(stmt); i.elseBody?.forEach(stmt)
            case .whileStmt(let w): expr(w.cond); w.body.forEach(stmt)
            case .forStmt(let f): expr(f.sequence); f.body.forEach(stmt)
            case .switchStmt(let sw): expr(sw.subject); sw.cases.forEach { $0.body.forEach(stmt) }
            case .expr(let e): expr(e)
            case .breakStmt, .continueStmt: break
            }
        }
        func expr(_ e: Expr) {
            switch e {
            case .call(let callee, let args, _):
                if case .member(let receiver, let method, _) = callee, overlaps(receiver),
                   path(receiver) != target || NOIRGen.arrayMutators.contains(method) {
                    found = true
                }
                expr(callee); args.forEach { expr($0.value) }
            case .member(let base, _, _): expr(base)
            case .index(let base, let i, _): expr(base); expr(i)
            case .binary(_, let l, let r, _): expr(l); expr(r)
            case .unary(_, let x, _): expr(x)
            case .arrayLit(let xs, _): xs.forEach(expr)
            case .closure(_, _, let b, _): b.forEach(stmt)
            case .taskStart(let call, _): expr(call)
            case .intLit, .doubleLit, .boolLit, .stringLit, .ident, .genericIdent, .implicitMember, .error: break
            }
        }
        body.forEach(stmt)
        return found
    }

    // Statements in a scope of their own, as one statement (`if true { … }`, as `CompoundAssignment` does).
    private static func block(_ stmts: [NOIRStmt], at span: Span) -> NOIRStmt {
        NOIRStmt(kind: .ifStmt(cond: NOIRExpr(type: .bool, span: span, kind: .boolLit(true)), then: stmts, else: nil), span: span)
    }
}

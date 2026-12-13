import noir
import ast
import support
// Compound assignment, `a += b` (`syntax.md` §3, Operators). When the target's type defines the compound operator as
// a function (`fun +=(rhs: Vec)`, `Sema.compoundFuncs`) that takes the right operand, the statement calls it, and it
// changes the target in place. Otherwise the statement is the rewrite `a = a + b`: the operator resolves as any
// binary one does, and the assignment is checked as any is. `Array`'s `+=` appends the right operand's elements in
// place.
//
// The target's base and index are evaluated once: an index that is not a literal or a name, and a field's base
// that is a class reference an expression produces, move into temporaries first, so `xs[f()] += 1` calls `f` once.
// A statement with temporaries sits in one block (an `if true`), which scopes them.
enum CompoundAssignment {

    static func lower(_ s: inout Sema, _ op: BinOp, _ lhs: Expr, _ rhs: Expr, at span: Span) -> NOIRStmt {
        s.pushScope()
        defer { s.popScope() }
        var stmts: [NOIRStmt] = []
        let target = place(&s, lhs, into: &stmts, at: span)
        // The target's type. The statement checks the target again where it uses it, which reports its errors.
        let mark = s.diags.diagnostics.count
        let targetType = NOIRGen.checkExpr(&s, target).type
        s.diags.truncate(to: mark)

        if case .array = targetType, op == .add {
            appendElements(&s, target, targetType, rhs, into: &stmts, at: span)
        } else if case let funcs = candidates(&s, op, targetType), !funcs.isEmpty {
            callOperator(&s, op, target, funcs, rhs, into: &stmts, at: span)
        } else {
            stmts.append(rewrite(&s, op, target, rhs, at: span))
        }
        if stmts.count == 1 { return stmts[0] }
        return NOIRStmt(kind: .ifStmt(cond: NOIRExpr(type: .bool, span: span, kind: .boolLit(true)), then: stmts, else: nil),
                        span: span)
    }

    // MARK: - The target

    // The target with each index expression, and each base that is a class reference an expression produces, in a
    // temporary.
    private static func place(_ s: inout Sema, _ e: Expr, into stmts: inout [NOIRStmt], at span: Span) -> Expr {
        switch e {
        case .member(let base, let field, let sp):
            return .member(placeBase(&s, base, into: &stmts, at: span), field, span: sp)
        case .index(let base, let index, let sp):
            let b = placeBase(&s, base, into: &stmts, at: span)
            switch index {
            case .intLit, .ident: return .index(b, index, span: sp)
            default: return .index(b, temporary(&s, index, into: &stmts, at: span), span: sp)
            }
        default:
            return e
        }
    }

    private static func placeBase(_ s: inout Sema, _ e: Expr, into stmts: inout [NOIRStmt], at span: Span) -> Expr {
        switch e {
        case .ident, .member, .index:
            return place(&s, e, into: &stmts, at: span)
        default:
            // A class reference is held in a temporary. Any other value is no place, which the assignment reports.
            let mark = s.diags.diagnostics.count
            let type = NOIRGen.checkExpr(&s, e).type
            s.diags.truncate(to: mark)
            if case .named(_, .class_) = type { return temporary(&s, e, into: &stmts, at: span) }
            if case .generic(let base, _) = type, s.kindOf(base) == .class_ { return temporary(&s, e, into: &stmts, at: span) }
            return e
        }
    }

    // `let $cN = e`, and the name that reads it.
    private static func temporary(_ s: inout Sema, _ e: Expr, into stmts: inout [NOIRStmt], at span: Span) -> Expr {
        let name = "$c\(s.compoundCounter)"
        s.compoundCounter += 1
        stmts.append(NOIRGen.lowerStmt(&s, .binding(BindingStmt(isMutable: false, name: name, type: nil, value: e, span: span))))
        return .ident(name, span: span)
    }

    // MARK: - A type's own operator

    // The compound operator functions of `op` the target's type declares, at its instantiation.
    private static func candidates(_ s: inout Sema, _ op: BinOp, _ type: Type) -> [Sema.CompoundFunc] {
        let owner: String, args: [Type]
        switch type {
        case .named(let n, .struct_), .named(let n, .enum_), .named(let n, .class_): (owner, args) = (n, [])
        case .generic(let n, let a): (owner, args) = (n, a)
        default: return []
        }
        let spelling = OperatorCalls.binarySpelling(op) + "="
        let subst = args.isEmpty ? [:] : GenericInference.genericSubst(&s, owner, args)
        return (s.compoundFuncs[owner] ?? []).filter { $0.op == spelling }
            .map { Sema.CompoundFunc(op: $0.op, param: s.substitute($0.param, subst), method: $0.method) }
    }

    // `let $r = rhs`, then `target.$addAssign($r)` with the function whose parameter takes it. The right operand is
    // typed by the functions' parameter when they agree on one; an untyped number literal takes the type of the one
    // parameter it fits, preferring its default type when several do. With no function taking it, the rewrite.
    private static func callOperator(_ s: inout Sema, _ op: BinOp, _ target: Expr, _ funcs: [Sema.CompoundFunc],
                                     _ rhs: Expr, into stmts: inout [NOIRStmt], at span: Span) {
        var params: [Type] = []
        for f in funcs where !params.contains(f.param) { params.append(f.param) }
        var value = NOIRGen.checkExpr(&s, rhs, expected: params.count == 1 ? params[0] : nil)
        if !params.contains(value.type), let literal = OperatorCalls.numberLiteral(rhs) {
            let fits = params.filter(literal.fits)
            if let t = fits.count == 1 ? fits[0] : (fits.contains(literal.defaultType) ? literal.defaultType : nil) {
                value = NOIRGen.checkExpr(&s, rhs, expected: t)
            }
        }
        let r = "$c\(s.compoundCounter)"
        s.compoundCounter += 1
        s.declare(r, value.type)
        stmts.append(NOIRStmt(kind: .letBinding(name: r, isMutable: false, value: value), span: span))
        let operand = Expr.ident(r, span: span)
        if let f = funcs.first(where: { $0.param == value.type }) {
            stmts.append(NOIRGen.lowerStmt(&s, .expr(.call(.member(target, f.method, span: span), [Arg(value: operand)], span: span))))
        } else {
            stmts.append(rewrite(&s, op, target, operand, at: span))
        }
    }

    // `target = target op rhs`. A `let` name is no target: the rewrite assigns it.
    private static func rewrite(_ s: inout Sema, _ op: BinOp, _ target: Expr, _ rhs: Expr, at span: Span) -> NOIRStmt {
        if case .ident(let name, _) = target, s.isImmutableLocal(name) {
            s.diags.error("cannot assign to '\(name)' ('let' constant)", at: span)
            return NOIRStmt(kind: .exprStmt(NOIRGen.checkExpr(&s, rhs)), span: span)
        }
        return NOIRGen.lowerStmt(&s, .assign(lhs: target, rhs: .binary(op, target, rhs, span: span), span: span))
    }

    // MARK: - Array

    // `xs += ys` appends `ys`'s elements to `xs` in place: `var $i = 0; while $i < $n { xs.append(ys[$i]); $i += 1 }`
    // over the count `ys` had before, so `xs += xs` doubles `xs`. A right operand that is not a name is evaluated once,
    // into a temporary.
    private static func appendElements(_ s: inout Sema, _ target: Expr, _ type: Type, _ rhs: Expr,
                                       into stmts: inout [NOIRStmt], at span: Span) {
        let source: Expr
        if case .ident = rhs {
            source = rhs
        } else {
            source = temporary(&s, rhs, into: &stmts, at: span)
        }
        let mark = s.diags.diagnostics.count
        let sourceType = NOIRGen.checkExpr(&s, source).type
        if sourceType != type && sourceType != .error {
            s.diags.truncate(to: mark)
            s.diags.error("'+=' on '\(OperatorCalls.shown(type))' appends the elements of another '\(OperatorCalls.shown(type))', not of '\(OperatorCalls.shown(sourceType))'", at: span)
            return
        }
        s.diags.truncate(to: mark)
        let n = temporary(&s, .member(source, "count", span: span), into: &stmts, at: span)
        let i = "$c\(s.compoundCounter)"
        s.compoundCounter += 1
        stmts.append(NOIRGen.lowerStmt(&s, .binding(BindingStmt(isMutable: true, name: i, type: nil, value: .intLit(0, span: span), span: span))))
        let index = Expr.ident(i, span: span)
        let body: Block = [
            .expr(.call(.member(target, "append", span: span), [Arg(value: .index(source, index, span: span))], span: span)),
            .assign(lhs: index, rhs: .binary(.add, index, .intLit(1, span: span), span: span), span: span),
        ]
        stmts.append(NOIRGen.lowerStmt(&s, .whileStmt(WhileStmt(cond: .binary(.lt, index, n, span: span), body: body, span: span))))
    }
}

import noir
import ast
import support
// Scalar operator typing: the result type (and operand-compatibility diagnostics) of the
// binary and unary operators, reached from expression checking.
//
//   • Arithmetic / bitwise / shift produce the operand type (both sides must match, no implicit
//     conversion); comparison / equality / logical produce Bool. Wrapping arithmetic (`&+ &- &*`) and
//     the masking shifts (`&<< &>>`) are integer-only; what traps and what wraps is the egress's
//     (`EgressArithmetic`).
//   • Unary `-x` / `!x` / `~x` desugar to a binary form so no unary node reaches NOIR.
//   • A bare integer literal opposite a UInt8/UInt64 operand adopts that type (range-checked).
//
// An operand of a user type makes the operator a call of an operator function instead (`OperatorCalls`).
//
// A capability namespace over `Sema`. The pure classifier / literal-adoption helpers take no
// `Sema`; `binaryResult` and `checkComparison` read diagnostics (`borrowing Sema`); `checkUnary`
// checks its operand through the walk (`NOIRGen.checkExpr`), so it takes `inout Sema`.
enum TypeChecks {

    static func binaryResult(_ s: borrowing Sema, _ op: BinOp, _ lhs: NOIRExpr, _ rhs: NOIRExpr, at span: Span) -> Type {
        switch op {
        case .add, .sub, .mul, .div, .mod:
            // Arithmetic is Int, UInt8, or Double, with no implicit conversion between them: both
            // operands must be the same numeric type (use `.double`/`.int`/`.uint8` to convert).
            func numeric(_ t: Type, _ span: Span) -> Bool {
                if t == .int || t == .uint8 || t == .uint64 || t == .double { return true }
                if t != .error { s.diags.error("arithmetic requires Int, UInt8, UInt64, or Double, got '\(t)'", at: span) }
                return false
            }
            let lok = numeric(lhs.type, lhs.span), rok = numeric(rhs.type, rhs.span)
            if lok && rok && lhs.type != rhs.type {
                s.diags.error("arithmetic operands must match: '\(lhs.type)' and '\(rhs.type)' (no implicit conversion)", at: lhs.span)
                return lok ? lhs.type : .int
            }
            return lok ? lhs.type : (rok ? rhs.type : .int)
        case .bitAnd, .bitOr, .bitXor, .shl, .shr, .maskShl, .maskShr, .wrapAdd, .wrapSub, .wrapMul:
            // Bitwise, shift and wrapping arithmetic are integer-only, operands the same type. `>>` is an
            // arithmetic shift on the signed Int and a logical shift on the unsigned ones (egress).
            let what = [.wrapAdd, .wrapSub, .wrapMul].contains(op) ? "wrapping arithmetic" : "bitwise and shift operators"
            func integral(_ t: Type, _ span: Span) -> Bool {
                if t == .int || t == .uint8 || t == .uint64 { return true }
                if t != .error { s.diags.error("\(what) require\(what.hasSuffix("s") ? "" : "s") Int, UInt8, or UInt64, got '\(t)'", at: span) }
                return false
            }
            let lok = integral(lhs.type, lhs.span), rok = integral(rhs.type, rhs.span)
            if lok && rok && lhs.type != rhs.type {
                s.diags.error("'\(op.spelling)' operands must match: '\(lhs.type)' and '\(rhs.type)' (no implicit conversion)", at: lhs.span)
                return lok ? lhs.type : .int
            }
            return lok ? lhs.type : (rok ? rhs.type : .int)
        case .lt, .gt, .lte, .gte:
            checkComparison(s, lhs, rhs, equality: false, at: span)
            return .bool
        case .eq, .neq:
            checkComparison(s, lhs, rhs, equality: true, at: span)
            return .bool
        case .and, .or:
            // Logical `&&` / `||`: both operands Bool, result Bool. Short-circuit lowering happens
            // in SSAIRgen; here it types like any Bool-producing operator.
            let sym = op == .and ? "&&" : "||"
            if lhs.type != .bool && lhs.type != .error {
                s.diags.error("logical '\(sym)' requires Bool, got '\(lhs.type)'", at: lhs.span)
            }
            if rhs.type != .bool && rhs.type != .error {
                s.diags.error("logical '\(sym)' requires Bool, got '\(rhs.type)'", at: rhs.span)
            }
            return .bool
        case .range:
            preconditionFailure("'..<' is always a call of an operator function (OperatorCalls.checkBinary)")
        }
    }

    // MARK: - Constant overflow

    // `+ - *` on two integer constants is an error when the result overflows its type, in every build; whether one
    // found at run time traps or wraps is `opt.overflow_checks`'s (`EgressArithmetic`). A constant is a literal, or
    // `+ - *` and their wrapping forms over constants, all in the one expression.
    static func checkConstantOverflow(_ s: borrowing Sema, _ e: NOIRExpr) {
        guard case .binary(let op, let l, let r) = e.kind, op == .add || op == .sub || op == .mul,
              l.type == e.type, r.type == e.type, let a = constant(l), let b = constant(r),
              fold(op, a, b, e.type) == nil else { return }
        func shown(_ v: Int) -> String { e.type == .uint64 ? String(UInt64(bitPattern: Int64(v))) : String(v) }
        s.diags.error("arithmetic overflow: '\(shown(a)) \(op.spelling) \(shown(b))' does not fit in '\(e.type)'", at: e.span)
    }

    // An integer constant's value, its type's bits in an `Int`; nil for anything else, and for a constant
    // operation that overflows (reported where it was checked).
    private static func constant(_ e: NOIRExpr) -> Int? {
        switch e.kind {
        case .intLit(let v) where e.type == .int || e.type == .uint8 || e.type == .uint64:
            return v
        case .binary(let op, let l, let r) where l.type == e.type && r.type == e.type:
            guard let a = constant(l), let b = constant(r) else { return nil }
            return fold(op, a, b, e.type)
        default:
            return nil
        }
    }

    // `a op b` at integer type `t` for `+ - *` and their wrapping forms, or nil when a checked one overflows or `op`
    // is another operator.
    private static func fold(_ op: BinOp, _ a: Int, _ b: Int, _ t: Type) -> Int? {
        switch t {
        case .int:
            switch op {
            case .add: let (r, o) = a.addingReportingOverflow(b); return o ? nil : r
            case .sub: let (r, o) = a.subtractingReportingOverflow(b); return o ? nil : r
            case .mul: let (r, o) = a.multipliedReportingOverflow(by: b); return o ? nil : r
            case .wrapAdd: return a &+ b
            case .wrapSub: return a &- b
            case .wrapMul: return a &* b
            default: return nil
            }
        case .uint64:
            let x = UInt64(bitPattern: Int64(a)), y = UInt64(bitPattern: Int64(b))
            let r: UInt64, o: Bool
            switch op {
            case .add: (r, o) = x.addingReportingOverflow(y)
            case .sub: (r, o) = x.subtractingReportingOverflow(y)
            case .mul: (r, o) = x.multipliedReportingOverflow(by: y)
            case .wrapAdd: (r, o) = (x &+ y, false)
            case .wrapSub: (r, o) = (x &- y, false)
            case .wrapMul: (r, o) = (x &* y, false)
            default: return nil
            }
            return o ? nil : Int(Int64(bitPattern: r))
        case .uint8:
            let x = a & 0xff, y = b & 0xff
            let r: Int
            switch op {
            case .add, .wrapAdd: r = x + y
            case .sub, .wrapSub: r = x - y
            case .mul, .wrapMul: r = x * y
            default: return nil
            }
            if (op == .add || op == .sub || op == .mul) && !(0...255).contains(r) { return nil }
            return r & 0xff
        default:
            return nil
        }
    }

    // A comparison / equality operator (result Bool), vs a value op (result = operand type).
    static func isComparisonOp(_ op: BinOp) -> Bool {
        switch op {
        case .eq, .neq, .lt, .gt, .lte, .gte: return true
        default:                              return false
        }
    }

    // `-x` / `!x` / `~x` desugar to a binary form so no unary node reaches NOIR (or the egress):
    // `-x` → `0 - x`, `!x` → `x == false`, `~x` → `x ^ allOnes`. `expected` flows into the operand
    // for the value ops (`-`, `~`) so a UInt8 context reaches its literal.
    static func checkUnary(_ s: inout Sema, _ op: UnaryOp, _ operand: Expr, at span: Span, expected: Type?) -> NOIRExpr {
        let x = NOIRGen.checkExpr(&s, operand, expected: expected)
        // On a user type the operator is a call of its prefix operator function.
        if OperatorCalls.isUserOperand(x.type) { return OperatorCalls.callPrefix(&s, op, x, at: span) }
        switch op {
        case .neg:
            switch x.type {
            case .int:
                // `0 - x`, so negating `Int.min` traps as any overflow does.
                let zero = NOIRExpr(type: x.type, span: span, kind: .intLit(0))
                return NOIRExpr(type: x.type, span: span, kind: .binary(.sub, zero, x))
            case .uint8, .uint64:
                // An unsigned value has no negation: `0 - x` traps for all but 0. `0 &- x` wraps.
                s.diags.error("unary '-' requires Int or Double, got '\(x.type)' (an unsigned value has no negation; '0 &- x' wraps)", at: span)
                return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            case .double:
                let zero = NOIRExpr(type: .double, span: span, kind: .doubleLit(0))
                return NOIRExpr(type: .double, span: span, kind: .binary(.sub, zero, x))
            default:
                if x.type != .error { s.diags.error("unary '-' requires Int or Double, got '\(x.type)'", at: span) }
                return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            }
        case .not:
            guard x.type == .bool || x.type == .error else {
                s.diags.error("unary '!' requires Bool, got '\(x.type)'", at: span)
                return NOIRExpr(type: .bool, span: span, kind: .boolLit(false))
            }
            let f = NOIRExpr(type: .bool, span: span, kind: .boolLit(false))
            return NOIRExpr(type: .bool, span: span, kind: .binary(.eq, x, f))
        case .bitNot:
            switch x.type {
            case .int:
                let ones = NOIRExpr(type: .int, span: span, kind: .intLit(-1))
                return NOIRExpr(type: .int, span: span, kind: .binary(.bitXor, x, ones))
            case .uint8:
                let ones = NOIRExpr(type: .uint8, span: span, kind: .intLit(255))
                return NOIRExpr(type: .uint8, span: span, kind: .binary(.bitXor, x, ones))
            case .uint64:
                let ones = NOIRExpr(type: .uint64, span: span, kind: .intLit(-1))
                return NOIRExpr(type: .uint64, span: span, kind: .binary(.bitXor, x, ones))
            default:
                if x.type != .error { s.diags.error("unary '~' requires Int, UInt8, or UInt64, got '\(x.type)'", at: span) }
                return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            }
        }
    }

    // Let an integer literal opposite a UInt8 operand adopt UInt8 (range-checked), so `b + 1` and
    // `b & 240` typecheck without an explicit conversion. Only a literal moves — a non-literal Int
    // never silently becomes UInt8.
    static func adoptUInt8Literal(_ op: BinOp, _ lhs: NOIRExpr, _ rhs: NOIRExpr) -> (NOIRExpr, NOIRExpr) {
        func asType(_ e: NOIRExpr, _ target: Type, range: ClosedRange<Int>? = nil) -> NOIRExpr? {
            guard case .intLit(let v) = e.kind, e.type == .int, v >= 0 else { return nil }
            if let r = range, !r.contains(v) { return nil }
            return NOIRExpr(type: target, span: e.span, kind: .intLit(v))
        }
        if lhs.type == .uint8, let r = asType(rhs, .uint8, range: 0...255) { return (lhs, r) }
        if rhs.type == .uint8, let l = asType(lhs, .uint8, range: 0...255) { return (l, rhs) }
        // A bare nonnegative Int literal adopts UInt64 against a UInt64 operand (`w << 8`, `w & 255`).
        if lhs.type == .uint64, let r = asType(rhs, .uint64) { return (lhs, r) }
        if rhs.type == .uint64, let l = asType(lhs, .uint64) { return (l, rhs) }
        return (lhs, rhs)
    }

    // Comparison of two scalars: relational (`< > <= >=`) on the numbers; equality (`== !=`) also on
    // Bool. Both sides must be the same type. A user type's comparisons, `String`'s among them, are its
    // operator functions (`OperatorCalls`).
    static func checkComparison(_ s: borrowing Sema, _ lhs: NOIRExpr, _ rhs: NOIRExpr, equality: Bool, at span: Span) {
        if lhs.type == .error || rhs.type == .error { return }
        let allowed: [Type] = equality ? [.int, .uint8, .uint64, .double, .bool] : [.int, .uint8, .uint64, .double]
        if lhs.type != rhs.type {
            s.diags.error("cannot compare '\(lhs.type)' and '\(rhs.type)'", at: span)
            return
        }
        guard allowed.contains(lhs.type) else {
            if lhs.type == .stringBase && equality {
                s.diags.error("String has no '==' / '!=' operator yet — use '.eq(...)'", at: span)
            } else {
                s.diags.error("type '\(lhs.type)' does not support comparison", at: span)
            }
            return
        }
    }
}

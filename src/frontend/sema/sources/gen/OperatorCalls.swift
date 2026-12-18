import noir
import ast
import support
// Operators on user types: `a + b`, where an operand is a struct, enum or class, is a call of an operator function
// one of the operands' types declares (`static fun +(lhs: Vec, rhs: Vec) -> Vec`, `Sema.operatorFuncs`). An
// operator on two scalars keeps the built-in rules (`TypeChecks`), but for `..<`, which has no machine operation: on
// two scalars it calls their declarations' functions (`Int`'s, in the prelude). `&&` and `||` are built in on
// `Bool` only.
//
// The lookup is linear in the expression's size (`syntax.md` §3, Operators):
//   • The candidates are the operator functions of the two operand types, and only those.
//   • The operands are typed first; the choice never flows back into them, and the expected type picks nothing.
//   • An exact match on both parameter types wins; two matches are an error naming both.
//   • An untyped number literal, or a leading-dot enum case, takes its type from the candidates of the other
//     operand's type: one that fits is chosen, several prefer the literal's default type (`Int`, `Double`).
//
// A capability namespace over `Sema`, entered from expression checking.
enum OperatorCalls {

    // A binary operator other than `&&` and `||`.
    static func checkBinary(_ s: inout Sema, _ op: BinOp, _ l: Expr, _ r: Expr, expected: Type?, at span: Span) -> NOIRExpr {
        // A value op produces its operand type, so on scalars an expected type flows into both operands: `let b:
        // UInt8 = 5 + 3` types its literals as UInt8. A comparison yields Bool, and `..<` a range, so their context
        // says nothing of them.
        let operandExpected: Type? = TypeChecks.isComparisonOp(op) || op == .range ? nil : expected
        var lhs: NOIRExpr
        var rhs: NOIRExpr
        // A leading-dot case opposite a user type takes its enum from that type's candidates, so the other side is
        // typed first.
        if leadingDotCase(l) != nil, leadingDotCase(r) == nil {
            rhs = NOIRGen.checkExpr(&s, r, expected: operandExpected)
            lhs = NOIRGen.checkExpr(&s, l, expected: leadingDotType(&s, op, l, other: rhs.type, at: 0) ?? operandExpected)
        } else {
            lhs = NOIRGen.checkExpr(&s, l, expected: operandExpected)
            rhs = NOIRGen.checkExpr(&s, r, expected: leadingDotCase(r) != nil && leadingDotCase(l) == nil
                ? leadingDotType(&s, op, r, other: lhs.type, at: 1) ?? operandExpected : operandExpected)
        }
        if isUserOperand(lhs.type) || isUserOperand(rhs.type) || op == .range {
            return callBinary(&s, op, lhs, rhs, sources: (l, r), at: span)
        }
        // Two scalars: the built-in rules. A bare integer literal opposite a UInt8 or UInt64 operand adopts its
        // type, so `b + 1` and `b << 2` need no conversion.
        (lhs, rhs) = TypeChecks.adoptUInt8Literal(op, lhs, rhs)
        let type = TypeChecks.binaryResult(s, op, lhs, rhs, at: span)
        let e = NOIRExpr(type: type, span: span, kind: .binary(op, lhs, rhs))
        TypeChecks.checkConstantOverflow(s, e)
        return e
    }

    // A prefix operator on a user type, its operand already checked: a call of the operand type's one-parameter
    // function of that operator.
    static func callPrefix(_ s: inout Sema, _ op: UnaryOp, _ x: NOIRExpr, at span: Span) -> NOIRExpr {
        let spelling = prefixSpelling(op)
        let candidates = self.candidates(&s, spelling, arity: 1, types: [x.type])
        if let c = candidates.first(where: { $0.params == [x.type] }) {
            return call(&s, c, [x], at: span)
        }
        if candidates.isEmpty {
            s.diags.error("'\(shown(x.type))' has no prefix operator function '\(spelling)'", at: span)
        } else {
            s.diags.error("no prefix operator function '\(spelling)' takes '\(shown(x.type))'", at: span)
        }
        return NOIRExpr(type: .error, span: span, kind: .intLit(0))
    }

    // A struct, enum or class (an applied generic one too), or an array, whose operators are its declaration's
    // functions; or a type parameter, or `Self` in an interface's default, whose operators are its bounds' operator
    // requirements.
    static func isUserOperand(_ t: Type) -> Bool {
        switch t {
        case .named(_, .struct_), .named(_, .enum_), .named(_, .class_), .named(_, .interface_), .generic, .typeParam, .array,
             .projection:   // an associated type's operators are its bounds' requirements (task 118)
            return true
        default: return false
        }
    }

    // MARK: - Resolution

    // One operator function at an instantiation: its parameter and result types with the owning type's
    // arguments substituted, its symbol, and those arguments, which ride on the call for a generic owner.
    private struct Candidate {
        let params: [Type]
        let ret: Type
        let symbol: String
        let typeArgs: [Type]
        // Its `where` clause at these arguments, a conditional conformance's (task 118.4.3), discharged when it is chosen.
        var whereClauses = Sema.WhereEnv()
        // An operator requirement of a type parameter's bound: the call dispatches on that type, by the slot's name.
        var requirement: (onType: Type, method: String)? = nil
    }

    // The functions of `op` taking `arity` parameters that the user types among `types` declare, each type once. With
    // no user type among them, the scalars' declarations take their place (`..<` on two scalars).
    private static func candidates(_ s: inout Sema, _ op: String, arity: Int, types: [Type]) -> [Candidate] {
        var out: [Candidate] = []
        var seen: Set<String> = []
        let scalars = !types.contains(where: isUserOperand)
        for t in types {
            let owner: String, args: [Type]
            switch t {
            case .typeParam(let p):
                guard seen.insert(p).inserted else { continue }
                out += requirements(&s, op, arity: arity, onType: t, interfaces: s.paramBounds(p))
                continue
            case .projection:
                // An associated type's bounds, and a `where` clause's on it (task 118).
                guard seen.insert(t.description).inserted else { continue }
                out += requirements(&s, op, arity: arity, onType: t, interfaces: AssociatedTypes.bounds(s, of: t))
                continue
            case .named(let i, .interface_):
                guard seen.insert(i).inserted else { continue }
                out += requirements(&s, op, arity: arity, onType: t, interfaces: [i])
                continue
            case .named(let n, .struct_), .named(let n, .enum_), .named(let n, .class_): (owner, args) = (n, [])
            case .generic(let n, let a): (owner, args) = (n, a)
            case .array(let e):
                guard let decl = s.arrayDecl else { continue }
                (owner, args) = (decl, [e])
            default:
                guard scalars, let decl = s.scalarDecl(t) else { continue }
                (owner, args) = (decl, [])
            }
            guard seen.insert(owner).inserted else { continue }
            let subst = args.isEmpty ? [:] : GenericInference.genericSubst(&s, owner, args)
            for f in s.operatorFuncs[owner] ?? [] where f.op == op && f.params.count == arity {
                out.append(Candidate(params: f.params.map { s.substitute($0, subst) }, ret: s.substitute(f.ret, subst),
                                     symbol: f.symbol, typeArgs: args,
                                     whereClauses: GenericInference.substituted(&s, f.whereClauses, subst)))
            }
        }
        return out
    }

    // The operator requirements of `op` and `arity` among `interfaces` and their bases, `Self` as `onType`, each once.
    private static func requirements(_ s: inout Sema, _ op: String, arity: Int, onType: Type, interfaces: [String]) -> [Candidate] {
        guard let w = OperatorFunction.word(op, arity: arity) else { return [] }
        var out: [Candidate] = [], seen: Set<String> = []
        for iface in interfaces {
            for r in s.aggregatedMethods(iface) where r.isStatic && r.name == "$" + w && r.params.count == arity {
                let params = r.params.map { s.resolve($0.type, selfAs: onType) }
                guard !seen.contains(r.name + params.map(\.description).joined()) else { continue }
                seen.insert(r.name + params.map(\.description).joined())
                out.append(Candidate(params: params, ret: s.resolve(r.returnType, selfAs: onType),
                                     symbol: "\(shown(onType)).\(r.name)", typeArgs: [], requirement: (onType, r.name)))
            }
        }
        return out
    }

    private static func callBinary(_ s: inout Sema, _ op: BinOp, _ lhs: NOIRExpr, _ rhs: NOIRExpr,
                                   sources: (Expr, Expr), at span: Span) -> NOIRExpr {
        let spelling = binarySpelling(op)
        if lhs.type == .error || rhs.type == .error { return NOIRExpr(type: .error, span: span, kind: .intLit(0)) }
        let all = candidates(&s, spelling, arity: 2, types: [lhs.type, rhs.type])
        var operands = [lhs, rhs]
        var matches = all.filter { $0.params == [lhs.type, rhs.type] }
        // An untyped number literal takes the type of a candidate's parameter it fits, when the other parameter
        // matches the other operand exactly.
        if matches.isEmpty {
            for (i, source) in [sources.0, sources.1].enumerated() {
                guard let literal = numberLiteral(source) else { continue }
                let other = operands[1 - i].type
                let fits = all.filter { $0.params[1 - i] == other && literal.fits($0.params[i]) }
                let types = distinct(fits.map { $0.params[i] })
                let chosen = types.count == 1 ? types[0] : (types.contains(literal.defaultType) ? literal.defaultType : nil)
                if let chosen {
                    operands[i] = NOIRGen.checkExpr(&s, source, expected: chosen)
                    matches = fits.filter { $0.params[i] == chosen }
                } else if types.count > 1 {
                    s.diags.error("the literal in this '\(spelling)' fits several of its functions: \(types.map { "'\(shown($0))'" }.sorted().joined(separator: ", ")); give it a type", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                }
            }
        }
        if matches.count == 1 { return call(&s, matches[0], operands, at: span) }
        let pair = "'\(shown(lhs.type))' and '\(shown(rhs.type))'"
        if matches.count > 1 {
            let owners = matches.map { "'\(ownerName($0.symbol))'" }.joined(separator: " and ")
            s.diags.error("operator '\(spelling)' on \(pair) matches a function in each of \(owners)", at: span)
        } else if all.isEmpty {
            let named = [lhs.type, rhs.type].filter(isUserOperand)
            let users = (named.isEmpty ? [lhs.type, rhs.type] : named).map(shown)
            if Set(users).count == 1 {
                s.diags.error("'\(users[0])' has no operator function '\(spelling)'", at: span)
            } else {
                s.diags.error("neither '\(users[0])' nor '\(users[1])' has an operator function '\(spelling)'", at: span)
            }
        } else {
            let declared = all.map { "(\($0.params.map(shown).joined(separator: ", ")))" }.joined(separator: ", ")
            s.diags.error("no operator function '\(spelling)' takes \(pair); declared: \(declared)", at: span)
        }
        return NOIRExpr(type: .error, span: span, kind: .intLit(0))
    }

    private static func call(_ s: inout Sema, _ c: Candidate, _ operands: [NOIRExpr], at span: Span) -> NOIRExpr {
        GenericInference.dischargeWhere(&s, c.whereClauses, [:], owner: ownerName(c.symbol) + "." + opSpelling(c.symbol), at: span)
        if let r = c.requirement {
            return NOIRExpr(type: c.ret, span: span, kind: .staticCall(onType: r.onType, method: r.method, args: operands))
        }
        let callee = NOIRGen.irVar(c.symbol, .function(params: c.params, ret: c.ret), span)
        return NOIRExpr(type: c.ret, span: span,
                        kind: .call(callee: callee, args: operands.map { NOIRArg(label: nil, value: $0) }, typeArgs: c.typeArgs))
    }

    // MARK: - Untyped operands

    // An integer or floating literal written bare (or negated), with the types it fits.
    struct NumberLiteral {
        let value: Int?   // an integer literal's value; nil for a floating one
        var defaultType: Type { value == nil ? .double : .int }
        func fits(_ t: Type) -> Bool {
            guard let v = value else { return t == .double }
            switch t {
            case .int: return true
            case .uint8: return (0...255).contains(v)
            case .uint64: return v >= 0
            default: return false
            }
        }
    }

    static func numberLiteral(_ e: Expr) -> NumberLiteral? {
        switch e {
        case .intLit(let v, _): return NumberLiteral(value: v)
        case .doubleLit: return NumberLiteral(value: nil)
        case .unary(.neg, .intLit(let v, _), _): return NumberLiteral(value: -v)
        case .unary(.neg, .doubleLit, _): return NumberLiteral(value: nil)
        default: return nil
        }
    }

    // The case a leading-dot operand names: `.none`, or `.some(value: x)`.
    private static func leadingDotCase(_ e: Expr) -> String? {
        switch e {
        case .implicitMember(let name, _): return name
        case .call(.implicitMember(let name, _), _, _): return name
        default: return nil
        }
    }

    // The enum a leading-dot operand at position `at` constructs: the one parameter type there, among the other
    // operand's candidates, that is an enum with the named case. Nil when there is no such single type.
    private static func leadingDotType(_ s: inout Sema, _ op: BinOp, _ e: Expr, other: Type, at position: Int) -> Type? {
        guard isUserOperand(other), let name = leadingDotCase(e) else { return nil }
        let types = distinct(candidates(&s, binarySpelling(op), arity: 2, types: [other])
            .filter { $0.params[1 - position] == other }
            .map { $0.params[position] }
            .filter { t in
                let enumName: String
                switch t {
                case .named(let n, .enum_), .generic(let n, _): enumName = n
                default: return false
                }
                return s.enums[enumName]?.cases.contains { $0.name == name } == true
            })
        return types.count == 1 ? types.first : nil
    }

    // MARK: - Spelling

    static func binarySpelling(_ op: BinOp) -> String { op.spelling }

    static func prefixSpelling(_ op: UnaryOp) -> String {
        switch op {
        case .neg: return "-"
        case .not: return "!"
        case .bitNot: return "~"
        }
    }

    // A type as a program writes it: an imported type by its own name.
    static func shown(_ t: Type) -> String {
        switch t {
        case .named(let n, _): return ExternalName.decode(n)?.name ?? n
        case .generic(let b, let args): return (ExternalName.decode(b)?.name ?? b) + "<" + args.map(shown).joined(separator: ", ") + ">"
        default: return t.description
        }
    }

    // The operator an operator function's symbol names (`==` of `Box.$eq`).
    private static func opSpelling(_ symbol: String) -> String {
        guard let dollar = symbol.lastIndex(of: "$") else { return symbol }
        let word = String(symbol[symbol.index(after: dollar)...].prefix { $0 != "$" })
        return OperatorFunction.spelling(ofWord: "$" + word) ?? word
    }

    // The type an operator function's symbol belongs to (`Vec` of `Vec.$add`), as a program writes it.
    private static func ownerName(_ symbol: String) -> String {
        let chars = Array(symbol)
        let end = (0..<max(chars.count - 1, 0)).last { chars[$0] == "." && chars[$0 + 1] == "$" } ?? chars.count
        let owner = String(chars[..<end])
        return ExternalName.decode(owner)?.name ?? owner
    }

    private static func distinct(_ types: [Type]) -> [Type] {
        var out: [Type] = []
        for t in types where !out.contains(t) { out.append(t) }
        return out
    }
}

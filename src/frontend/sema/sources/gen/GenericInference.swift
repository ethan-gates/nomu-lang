import noir
import ast
import support
// Generic inference and generic-type construction (M5 5.2.1–5.2.3, task 151).
//
// Two related jobs, both reached from expression/call checking:
//   • Generic *function* calls — infer each type parameter by unifying the declared
//     parameter types against the argument types (falling back to the expected type
//     for return-only parameters), bound-check the result, and substitute into the
//     return type (`checkGenericCall`).
//   • Generic *type* construction and member access — infer a struct/class's parameters
//     from its constructor arguments, and resolve a field read / method signature at an
//     instantiation `Base<args>` by substituting the applied arguments.
//
// A capability namespace over `inout Sema`. The shared unification/substitution
// primitives (`unify`, `substitute`, `mismatch`) and the call/member dispatch helper
// (`typeNameAndArgs`) stay on `Sema` — used across the hub — and are called here as
// `s.unify` / `s.substitute`.
enum GenericInference {

    // MARK: - Generic function calls (M5 5.2.2)

    // `shown` names the callee in diagnostics where `name` is not how a program writes it (`Box.make` for a static
    // method of an imported `Box`).
    static func checkGenericCall(_ s: inout Sema, _ name: String, _ sig: Sema.FnSig, _ args: [NOIRArg], at span: Span,
                                 expected: Type? = nil, shown: String? = nil) -> NOIRExpr {
        let callee = name
        let name = shown ?? name
        if args.count != sig.params.count {
            s.diags.error("function '\(name)' expects \(sig.params.count) argument(s), got \(args.count)", at: span)
        }
        // A type parameter nested in a generic-type *parameter* (`o: Option<T>`) used to be
        // rejected: witness-passing had to destructure an abstract container, which needs value
        // witnesses and miscompiled. Whole-program monomorphization (M5 5.4) specializes such a
        // function to a concrete copy (`Option<Int>`), so the abstract body never reaches codegen
        // — the restriction is lifted. Inference of `T` *through* the container is still shallow
        // (a `.none` argument can't pin `T`); that surfaces as the ordinary "cannot infer" error.
        var subst: [String: Type] = [:]
        for (p, a) in zip(sig.params, args) { s.unify(param: p, arg: a.value.type, into: &subst, at: span) }
        // Type parameters that appear only in the return type (`makeTable<K>() -> HashTable<K>`) can't
        // be inferred from the arguments; fall back to the call's expected type when one is known
        // (`var t: HashTable<str> = makeTable()`). Best-effort and structural — a shape that doesn't
        // line up simply binds nothing, leaving the "cannot infer" error below.
        if let expected, sig.generics.contains(where: { subst[$0.name] == nil }) {
            bindFromExpected(sig.ret, expected, into: &subst)
        }
        for g in sig.generics where subst[g.name] == nil {
            s.diags.error("cannot infer type parameter '\(g.name)' of '\(name)' from the arguments or the expected type", at: span)
            subst[g.name] = .error
        }
        for g in sig.generics {
            let inferred = subst[g.name] ?? .error
            for b in g.bounds where inferred != .error && !typeConforms(&s, inferred, to: b.name) {
                s.diags.error("type '\(inferred)' does not conform to '\(b.name)', required by type parameter '\(g.name)' of '\(name)'", at: span)
            }
            // Discharge a `<shared T>` bound: the inferred type argument must be shareable (M5 5.3.2).
            if g.isShared && inferred != .error && !s.isShareable(inferred) {
                s.diags.error("type '\(inferred)' is not shareable, but type parameter '\(g.name)' of '\(name)' is declared 'shared'", at: span)
            }
        }
        dischargeWhere(&s, sig.whereClauses, subst, owner: name, at: span)
        let typeArgs = sig.generics.map { subst[$0.name] ?? .error }
        let calleeType = Type.function(params: sig.params, ret: sig.ret)
        return NOIRExpr(type: s.substitute(sig.ret, subst), span: span,
                      kind: .call(callee: NOIRGen.irVar(callee, calleeType, span), args: args, typeArgs: typeArgs))
    }

    // A generic call's `where` clause, with the inferred type arguments in place (task 118): each same-type
    // constraint's two sides are one type, and each constrained projection conforms to its interfaces.
    static func dischargeWhere(_ s: inout Sema, _ env: Sema.WhereEnv, _ subst: [String: Type], owner: String, at span: Span) {
        guard !env.isEmpty, !subst.values.contains(.error) else { return }
        for c in env.sameTypes {
            // In a generic body, the body's own clause may already make the two sides one.
            let l = s.whereApplied(s.substitute(c.lhs, subst)), r = s.whereApplied(s.substitute(c.rhs, subst))
            if l != r, !l.mentionsError, !r.mentionsError {
                s.diags.error("'\(OperatorCalls.shown(l))' is not '\(OperatorCalls.shown(r))', required by the 'where' clause of '\(owner)' ('\(c.written)')", at: span)
            }
        }
        for b in env.bounds {
            let t = s.substitute(b.type, subst)
            for i in b.interfaces where !t.mentionsError && !typeConforms(&s, t, to: i) {
                s.diags.error("type '\(OperatorCalls.shown(t))' does not conform to '\(i)', required by the 'where' clause of '\(owner)' ('\(b.written)')", at: span)
            }
        }
    }

    // A generic call's arguments, each checked against its parameter as far as it is known: the type parameters the
    // arguments before it bound, and `.error` for one still unbound, which binds nothing. A bare unbound `T` gives no
    // expected type. A leading-dot argument (`.some(value: 4)`, `.none`) reads its enum from that type, so while its
    // parameter has unbound type parameters it waits for the other arguments, and then for the call's expected
    // type, as a generic construction's fields do.
    static func checkGenericCallArgs(_ s: inout Sema, _ sig: Sema.FnSig, _ args: [Arg], expected: Type?,
                                     at span: Span) -> [NOIRArg] {
        var subst: [String: Type] = [:]
        var checked: [NOIRArg?] = Array(repeating: nil, count: args.count)
        func check(_ i: Int, deferring: Bool) {
            let arg = args[i]
            guard i < sig.params.count else {
                checked[i] = NOIRArg(label: arg.label, value: NOIRGen.checkExpr(&s, arg.value))
                return
            }
            let param = sig.params[i]
            let known = s.substitute(param, subst)
            var holes: [String: Type] = [:]
            for g in sig.generics where subst[g.name] == nil { holes[g.name] = .error }
            let withHoles = s.substitute(known, holes)
            let exp: Type? = { if case .typeParam = known { return nil }; return withHoles }()
            if deferring, withHoles != known, isLeadingDot(arg.value) { return }
            let v = NOIRGen.checkExpr(&s, arg.value, expected: exp)
            s.unify(param: param, arg: v.type, into: &subst, at: span)
            subst = subst.filter { $0.value != .error }
            checked[i] = NOIRArg(label: arg.label, value: v)
        }
        for i in args.indices { check(i, deferring: true) }
        if let expected, sig.generics.contains(where: { subst[$0.name] == nil }) {
            bindFromExpected(sig.ret, expected, into: &subst)
        }
        for i in args.indices where checked[i] == nil { check(i, deferring: false) }
        return checked.compactMap { $0 }
    }

    // Best-effort binding of return-position type parameters from the call's expected type. Unlike
    // `unify`, it never reports a mismatch: where the shapes line up it binds an unbound parameter,
    // and anywhere they diverge it just stops (the real diagnostic is the "cannot infer" error).
    static func bindFromExpected(_ ret: Type, _ expected: Type, into subst: inout [String: Type]) {
        guard expected != .error else { return }
        switch (ret, expected) {
        case (.typeParam(let t), _):
            if subst[t] == nil { subst[t] = expected }
        case let (.generic(rb, ra), .generic(eb, ea)) where rb == eb && ra.count == ea.count:
            for (r, e) in zip(ra, ea) { bindFromExpected(r, e, into: &subst) }
        case let (.array(re), .array(ee)):
            bindFromExpected(re, ee, into: &subst)
        case let (.function(rp, rr), .function(ep, er)) where rp.count == ep.count:
            for (r, e) in zip(rp, ep) { bindFromExpected(r, e, into: &subst) }
            bindFromExpected(rr, er, into: &subst)
        default:
            break
        }
    }

    // Does a type parameter appear inside an applied generic type within `t` (e.g. `Option<T>`)?
    // Such a parameter would let a generic body build/destructure an abstract `T` — deferred to
    // value witnesses (M5). A type parameter under a *function* type is handled by a thunk.
    static func typeParamUnderGeneric(_ t: Type, _ tparams: Set<String>) -> Bool {
        switch t {
        case .generic(_, let a):      return a.contains { mentionsTypeParam($0, tparams) }
        case .array(let e):           return mentionsTypeParam(e, tparams)
        case .function(let p, let r): return p.contains { typeParamUnderGeneric($0, tparams) } || typeParamUnderGeneric(r, tparams)
        default:                      return false
        }
    }

    static func mentionsTypeParam(_ t: Type, _ tparams: Set<String>) -> Bool {
        switch t {
        case .typeParam(let n):        return tparams.contains(n)
        case .function(let p, let r):  return p.contains { mentionsTypeParam($0, tparams) } || mentionsTypeParam(r, tparams)
        case .generic(_, let a):       return a.contains { mentionsTypeParam($0, tparams) }
        case .array(let e):            return mentionsTypeParam(e, tparams)
        default:                       return false
        }
    }

    // Does a concrete type conform to an interface, with a witness available (M5 5.2.2)?
    // Bound satisfaction consults *all* checked conformances (incl. constraint-only), not just
    // the witnessed ones: a `<T: Cloneable>` / `<T: Combinable>` bound is discharged by mono, which
    // specializes to a concrete `T` — no witness required (M5 5.6).
    static func typeConforms(_ s: inout Sema, _ t: Type, to iface: String) -> Bool {
        if case .named(let tn, _) = t { return s.allConformsTo[tn]?.contains(iface) == true }
        // An array conforms through the prelude's declaration of `Array`, as that generic type's application.
        if case .array(let e) = t, let decl = s.arrayDecl { return typeConforms(&s, .generic(base: decl, args: [e]), to: iface) }
        // A scalar conforms through its declaration.
        if let decl = s.scalarDecl(t) { return s.allConformsTo[decl]?.contains(iface) == true }
        // A generic type's conformance is declared on its template and holds for every application of it, or, when
        // conditional, for each whose arguments meet its condition (task 118.4.3).
        if case .generic(let base, let args) = t {
            guard s.allConformsTo[base]?.contains(iface) == true else { return false }
            guard let condition = s.conditionalConformances[base]?[iface] else { return true }
            let params = genericParamsOf(&s, base).map(\.name)
            guard params.count == args.count else { return false }
            let subst = Dictionary(uniqueKeysWithValues: zip(params, args))
            for b in condition.bounds {
                let bt = s.whereApplied(s.substitute(b.type, subst))
                if b.interfaces.contains(where: { !typeConforms(&s, bt, to: $0) }) { return false }
            }
            for c in condition.sameTypes where s.whereApplied(s.substitute(c.lhs, subst)) != s.whereApplied(s.substitute(c.rhs, subst)) {
                return false
            }
            return true
        }
        // A bound type parameter satisfies a bound it declares, directly or by refinement — so a
        // `K: Hashable` in scope can be passed as the argument of a `<K2: Hashable>` type (`Entry<K>`).
        if case .typeParam(let n) = t {
            let bounds = s.paramBounds(n)
            return bounds.contains(iface) || bounds.contains { s.transitiveBases($0).contains(iface) }
        }
        // A projection satisfies the bounds its associated type declares (task 118).
        if case .projection = t {
            let bounds = AssociatedTypes.bounds(s, of: t)
            return bounds.contains(iface) || bounds.contains { s.transitiveBases($0).contains(iface) }
        }
        return false
    }

    // MARK: - Generic types (M5 5.2.3)

    // The type parameters and stored fields of a generic struct/class, or nil if `name` names
    // neither (a generic enum constructs through `buildEnumInit`).
    static func genericTypeShape(_ s: inout Sema, _ name: String) -> (generics: [GenericParam], fields: [VarField])? {
        if let st = s.structs[name] { return (st.generics, st.fields) }
        if let c = s.classes[name] { return (c.generics, c.fields) }
        return nil
    }

    // `Box(value: e)` — infer each type parameter by unifying the field's declared type
    // (a `T` resolves to `.typeParam`) against the argument, then bound-check (M5 5.2.3).
    static func checkGenericConstruct(_ s: inout Sema, _ name: String, _ args: [Arg], explicit: [Type]? = nil,
                                      expected: Type? = nil, at span: Span) -> NOIRExpr {
        guard let shape = genericTypeShape(&s, name) else {
            s.diags.error("generic enum '\(name)' is constructed through one of its cases, e.g. '\(name).case(...)'", at: span)
            return NOIRExpr(type: .error, span: span, kind: .construct(typeName: name, args: []))
        }
        let saved = s.genericScope; s.genericScope = Set(shape.generics.map(\.name)); defer { s.genericScope = saved }
        var subst: [String: Type] = [:]
        // Explicit type arguments (`Box<Int>(value: 3)`) seed inference; each field is then unified
        // against them, so a mismatch is reported as a conflict.
        if let explicit {
            if explicit.count != shape.generics.count {
                s.diags.error("generic type '\(name)' expects \(shape.generics.count) type argument(s), got \(explicit.count)", at: span)
            } else {
                for (p, a) in zip(shape.generics, explicit) { subst[p.name] = a }
            }
        }
        // A field's expected type is what is known so far, with `.error` for a parameter still unbound, which
        // leaves it for the argument to bind. A leading-dot enum argument reads its type from that, so while
        // the field has unbound parameters it waits for the other fields.
        var irArgs: [NOIRArg?] = Array(repeating: nil, count: shape.fields.count)
        func check(_ i: Int, _ f: VarField, deferring: Bool) {
            // The field's type is in the constructed type's parameters, whose `shared` flags were checked
            // where it was declared; the arguments below are this body's and are checked.
            let savedCheck = s.checksSharedArgs; s.checksSharedArgs = false
            let fieldTy = s.resolve(f.type)
            s.checksSharedArgs = savedCheck
            let known = s.substitute(fieldTy, subst)
            var holes: [String: Type] = [:]
            for g in shape.generics where subst[g.name] == nil { holes[g.name] = .error }
            let withHoles = s.substitute(known, holes)
            let exp: Type? = { if case .typeParam = fieldTy, subst[fieldTy.description] == nil { return nil }; return withHoles }()
            guard let arg = args.first(where: { $0.label == f.name }) else {
                s.diags.error("missing argument for field '\(f.name)'", at: span); return
            }
            if deferring, withHoles != known, isLeadingDot(arg.value) { return }
            let v = NOIRGen.checkExpr(&s, arg.value, expected: exp)
            s.unify(param: fieldTy, arg: v.type, into: &subst, at: span)
            subst = subst.filter { $0.value != .error }     // a hole binds nothing: it stays uninferred
            irArgs[i] = NOIRArg(label: f.name, value: v)
        }
        for (i, f) in shape.fields.enumerated() { check(i, f, deferring: true) }
        // Arguments decide. The contextual type binds what they left open (`let q: Q<Int> = Q(head: .none)`).
        if let expected {
            bindFromExpected(.generic(base: name, args: shape.generics.map { .typeParam($0.name) }), expected, into: &subst)
        }
        for (i, f) in shape.fields.enumerated() where irArgs[i] == nil && args.contains(where: { $0.label == f.name }) {
            check(i, f, deferring: false)
        }
        let typeArgs = inferredTypeArgs(&s, shape.generics, subst, owner: name, at: span)
        return NOIRExpr(type: .generic(base: name, args: typeArgs), span: span,
                      kind: .construct(typeName: name, args: irArgs.compactMap { $0 }))
    }

    private static func isLeadingDot(_ e: Expr) -> Bool {
        switch e {
        case .implicitMember: return true
        case .call(let callee, _, _): if case .implicitMember = callee { return true } else { return false }
        default: return false
        }
    }

    // Finish inference for a generic decl: every parameter must be bound, and each inferred
    // type must satisfy the parameter's bounds (a witness must exist). Shared by generic
    // struct construction and generic enum construction (M5 5.2.3).
    static func inferredTypeArgs(_ s: inout Sema, _ generics: [GenericParam], _ subst: [String: Type],
                                 owner: String, at span: Span) -> [Type] {
        var subst = subst
        for g in generics where subst[g.name] == nil {
            s.diags.error("cannot infer type parameter '\(g.name)' of '\(owner)' — add a type annotation", at: span)
            subst[g.name] = .error
        }
        for g in generics {
            let inferred = subst[g.name] ?? .error
            for b in g.bounds where inferred != .error && !typeConforms(&s, inferred, to: b.name) {
                s.diags.error("type '\(inferred)' does not conform to '\(b.name)', required by type parameter '\(g.name)' of '\(owner)'", at: span)
            }
            if g.isShared && inferred != .error && !s.isShareable(inferred) {
                let name = ExternalName.decode(owner)?.name ?? owner
                s.diags.error("type '\(inferred)' is not shareable, but type parameter '\(g.name)' of '\(name)' is declared 'shared'", at: span)
            }
        }
        // The type's `where` clause, at these arguments (task 118).
        if let env = s.typeWhere[owner] {
            dischargeWhere(&s, env, subst, owner: ExternalName.decode(owner)?.name ?? owner, at: span)
        }
        return generics.map { subst[$0.name] ?? .error }
    }

    // The type parameters of a generic struct/enum/class (empty if not generic / not a type).
    static func genericParamsOf(_ s: inout Sema, _ base: String) -> [GenericParam] {
        s.structs[base]?.generics ?? s.enums[base]?.generics ?? s.classes[base]?.generics ?? []
    }

    // The substitution binding a generic type's own parameters to an instantiation's arguments
    // (`Box<Int>` → `[T: Int]`).
    static func genericSubst(_ s: inout Sema, _ base: String, _ args: [Type]) -> [String: Type] {
        var subst: [String: Type] = [:]
        for (p, a) in zip(genericParamsOf(&s, base), args) { subst[p.name] = a }
        return subst
    }

    // A generic type's method signature at an instantiation `Base<args>`: each param/return type is
    // resolved with the type's own generic params in scope (so a bare `T` becomes `.typeParam`), then
    // substituted to the concrete arguments. Mirrors `genericMemberType` for fields (task 151).
    // A method's own type parameters stay type parameters, for the call to infer.
    // Its `where` clause too, the type's arguments in place, for the call to discharge (task 118).
    static func genericMethodSig(_ s: inout Sema, _ base: String, _ args: [Type], _ m: FuncDecl)
        -> (params: [Type], ret: Type, whereClauses: Sema.WhereEnv) {
        let gens = genericParamsOf(&s, base)
        let saved = (s.genericScope, s.genericBounds, s.whereEnv), savedCheck = s.checksSharedArgs
        s.genericScope = Set(gens.map(\.name) + m.generics.map(\.name)); s.checksSharedArgs = false
        for g in gens + m.generics { s.genericBounds[g.name] = g.bounds.map(\.name) }
        // The type's clause holds in its members' signatures; the method's own is what a call discharges.
        s.whereEnv = s.typeWhere[base] ?? Sema.WhereEnv()
        let own = s.resolveWhere(m.whereClauses, reporting: false)
        s.whereEnv = s.whereEnv.merged(own)
        defer { (s.genericScope, s.genericBounds, s.whereEnv) = saved; s.checksSharedArgs = savedCheck }
        let subst = genericSubst(&s, base, args)
        return (m.params.map { s.substitute(s.resolve($0.type), subst) }, s.substitute(s.resolve(m.returnType), subst),
                substituted(&s, own, subst))
    }

    // A non-generic type's method with its own type parameters: its signature and `where` clause, those parameters in
    // scope.
    static func ownGenericSig(_ s: inout Sema, _ m: FuncDecl) -> (params: [Type], ret: Type, whereClauses: Sema.WhereEnv) {
        let saved = (s.genericScope, s.genericBounds, s.whereEnv), savedCheck = s.checksSharedArgs
        s.genericScope = s.genericScope.union(m.generics.map(\.name)); s.checksSharedArgs = false
        for g in m.generics { s.genericBounds[g.name] = g.bounds.map(\.name) }
        s.whereEnv = s.resolveWhere(m.whereClauses, reporting: false)
        defer { (s.genericScope, s.genericBounds, s.whereEnv) = saved; s.checksSharedArgs = savedCheck }
        return (m.params.map { s.resolve($0.type) }, s.resolve(m.returnType), s.whereEnv)
    }

    // A `where` clause with type arguments in place of type parameters.
    static func substituted(_ s: inout Sema, _ env: Sema.WhereEnv, _ subst: [String: Type]) -> Sema.WhereEnv {
        guard !subst.isEmpty else { return env }
        var out = Sema.WhereEnv()
        out.sameTypes = env.sameTypes.map { .init(lhs: s.substitute($0.lhs, subst), rhs: s.substitute($0.rhs, subst), written: $0.written) }
        out.bounds = env.bounds.map { .init(type: s.substitute($0.type, subst), interfaces: $0.interfaces, written: $0.written) }
        return out
    }

    // A call of method `m` with its own type parameters on `recv`, `params` and `ret` its signature with the
    // receiver's type arguments substituted: the method's are inferred as a generic function's are, from the
    // arguments and then the expected type, and ride on the call for monomorphization to name its specialization.
    static func genericMethodCall(_ s: inout Sema, _ recv: NOIRExpr, _ m: FuncDecl, params: [Type], ret: Type,
                                  whereClauses: Sema.WhereEnv = Sema.WhereEnv(),
                                  _ args: [Arg], expected: Type?, at span: Span) -> NOIRExpr {
        var sig = Sema.FnSig(params: params, ret: ret, generics: m.generics)
        sig.whereClauses = whereClauses
        let irArgs = checkGenericCallArgs(&s, sig, args, expected: expected, at: span)
        let call = checkGenericCall(&s, m.name, sig, irArgs, at: span, expected: expected)
        guard case .call(_, let callArgs, let typeArgs) = call.kind else { return call }
        return NOIRExpr(type: call.type, span: span,
                        kind: .methodCall(receiver: recv, method: m.name, args: callArgs.map(\.value), typeArgs: typeArgs))
    }

    // A static method's call whose type parameters (its type's not written, and its own) are inferred: as a generic
    // function's, then with its callee typed at the inferred instantiation, as the explicit form's is (an imported
    // type's compiled-once call needs that).
    static func inferStaticCall(_ s: inout Sema, _ name: String, shown: String, _ sig: Sema.FnSig, _ args: [Arg],
                                expected: Type?, at span: Span) -> NOIRExpr {
        let irArgs = checkGenericCallArgs(&s, sig, args, expected: expected, at: span)
        let call = checkGenericCall(&s, name, sig, irArgs, at: span, expected: expected, shown: shown)
        guard case .call(_, let callArgs, let inferred) = call.kind, !inferred.contains(.error) else { return call }
        let subst = Dictionary(uniqueKeysWithValues: zip(sig.generics.map(\.name), inferred))
        let calleeType = Type.function(params: sig.params.map { s.substitute($0, subst) }, ret: s.substitute(sig.ret, subst))
        return NOIRExpr(type: call.type, span: span,
                        kind: .call(callee: NOIRGen.irVar(name, calleeType, span), args: callArgs, typeArgs: inferred))
    }

    // A field read on `Box<Int>`: resolve the field's declared type with the type's parameters
    // in scope, then substitute the applied arguments to get the concrete result type (M5 5.2.3).
    static func genericMemberType(_ s: inout Sema, _ base: String, _ args: [Type], _ field: String, at span: Span) -> Type {
        guard let shape = genericTypeShape(&s, base), let f = shape.fields.first(where: { $0.name == field }) else {
            s.diags.error("type '\(base)' has no field '\(field)'", at: span)
            return .error
        }
        let saved = (s.genericScope, s.genericBounds, s.whereEnv), savedCheck = s.checksSharedArgs
        s.genericScope = Set(shape.generics.map(\.name)); s.checksSharedArgs = false
        for g in shape.generics { s.genericBounds[g.name] = g.bounds.map(\.name) }
        s.whereEnv = s.typeWhere[base] ?? Sema.WhereEnv()   // the type's clause holds in its fields' types (task 118)
        defer { (s.genericScope, s.genericBounds, s.whereEnv) = saved; s.checksSharedArgs = savedCheck }
        var subst: [String: Type] = [:]
        for (p, a) in zip(shape.generics, args) { subst[p.name] = a }
        return s.substitute(s.resolve(f.type), subst)
    }
}

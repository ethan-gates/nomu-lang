import noir
import ast
import support
// Associated types (`interfaces.md` §8, plans/tasks/118-associated-types.md): an interface's `type Element`, a
// conformer's `type Element = Int`, and projections `T.Element`.
//
// Inside an interface a requirement names its associated types bare (`Element`, `Iter.Element`). Registration
// rewrites those names to `Self.Element` (`qualifyingAssociatedNames`), so every site that resolves a requirement
// with a stand-in for `Self` (the interface itself, a conformer, a type parameter, `Self`) gets the matching
// projection or binding through `project`, with no other change.
//
// A capability namespace over `borrowing Sema`, as `TypeResolution` is.
enum AssociatedTypes {

    // Every associated type `iface` declares, its bases' included, each once by name.
    static func declared(_ s: borrowing Sema, _ iface: String) -> [AssociatedTypeDecl] {
        var seen: Set<String> = []
        var out: [AssociatedTypeDecl] = []
        for i in [iface] + s.transitiveBases(iface) {
            for a in s.interfaces[i]?.associatedTypes ?? [] where seen.insert(a.name).inserted { out.append(a) }
        }
        return out
    }

    // `i` with its requirements' bare associated-type names written `Self.Name` (`names`: every associated type
    // `i` declares or inherits).
    static func qualifyingAssociatedNames(_ i: InterfaceDecl, _ names: Set<String>) -> InterfaceDecl {
        guard !names.isEmpty else { return i }
        let q = { (r: TypeRef?) in qualify(r, names) }
        let methods = i.methods.map { m in
            InterfaceMethod(name: m.name,
                            params: m.params.map { Param(label: $0.label, name: $0.name, type: q($0.type)!, span: $0.span) },
                            returnType: q(m.returnType), defaultBody: m.defaultBody, isStatic: m.isStatic, span: m.span)
        }
        let properties = i.properties.map {
            InterfacePropertyReq(name: $0.name, type: q($0.type)!, isSettable: $0.isSettable, span: $0.span)
        }
        let associated = i.associatedTypes.map { a in
            AssociatedTypeDecl(name: a.name, bounds: a.bounds, whereClauses: a.whereClauses.map { qualify($0, names) }, span: a.span)
        }
        return InterfaceDecl(name: i.name, refines: i.refines, methods: methods, properties: properties,
                             associatedTypes: associated, visibility: i.visibility, span: i.span, origin: i.origin)
    }

    private static func qualify(_ c: WhereClause, _ names: Set<String>) -> WhereClause {
        switch c {
        case .sameType(let l, let r, let span): return .sameType(qualify(l, names)!, qualify(r, names)!, span: span)
        case .conformance(let t, let bounds, let span): return .conformance(qualify(t, names)!, bounds, span: span)
        }
    }

    // A projection an interface's constraint names, through a bound of one of its ancestors (`S.Iter.Element`, where
    // `S: Sequence` and `Sequence` says `Iter.Element == Element`): the constraint's other side (`S.Element`); nil when
    // none names it (task 118.4.2).
    static func impliedSameType(_ s: borrowing Sema, _ t: Type) -> Type? {
        guard case .projection(let base, _) = t else { return nil }
        var ancestor: Type? = base
        while let a = ancestor {
            for iface in boundsWithBases(s, of: a) {
                for c in s.interfaceConstraints[iface]?.sameTypes ?? [] where c.lhs.replacingSelf(with: a) == t {
                    return c.rhs.replacingSelf(with: a)
                }
            }
            if case .projection(let b, _) = a { ancestor = b } else { ancestor = nil }
        }
        return nil
    }

    // The interfaces an interface's constraints add to a projection's bounds (`type Iter: Iterator where Iter.Element:
    // Comparable`).
    static func impliedBounds(_ s: borrowing Sema, _ t: Type) -> [String] {
        guard case .projection(let base, _) = t else { return [] }
        var out: [String] = []
        var ancestor: Type? = base
        while let a = ancestor {
            for iface in boundsWithBases(s, of: a) {
                for b in s.interfaceConstraints[iface]?.bounds ?? [] where b.type.replacingSelf(with: a) == t {
                    out += b.interfaces
                }
            }
            if case .projection(let b, _) = a { ancestor = b } else { ancestor = nil }
        }
        return out
    }

    private static func boundsWithBases(_ s: borrowing Sema, of t: Type) -> [String] {
        let direct = bounds(s, of: t)
        return direct + direct.flatMap { s.transitiveBases($0) }
    }

    // A type with each projection on a concrete type (a conformer's, its parameters left as they are) replaced by that
    // type's binding: how a conformer's bindings are checked against its interface's constraints.
    static func concretized(_ s: borrowing Sema, _ t: Type) -> Type {
        switch t {
        case .projection(let base, let name):
            let b = concretized(s, base)
            switch b {
            case .typeParam, .projection, .selfType, .error: return .projection(base: b, name: name)
            default: return binding(s, of: b, name).map { concretized(s, $0) } ?? .error
            }
        case .generic(let base, let args): return .generic(base: base, args: args.map { concretized(s, $0) })
        case .array(let e): return .array(concretized(s, e))
        case .ptr(let e): return .ptr(concretized(s, e))
        case .function(let ps, let r): return .function(params: ps.map { concretized(s, $0) }, ret: concretized(s, r))
        default: return t
        }
    }

    // `Element` → `Self.Element`, `Iter.Element` → `Self.Iter.Element`, inside type arguments and function types too.
    private static func qualify(_ r: TypeRef?, _ names: Set<String>) -> TypeRef? {
        guard let r else { return nil }
        let fn = r.fn.map { FnType(params: $0.params.map { qualify($0, names)! }, ret: qualify($0.ret, names)) }
        let args = r.genericArgs?.map { qualify($0, names)! }
        if r.qualifier == nil, r.fn == nil, r.existentialOf == nil, r.opaqueOf == nil, names.contains(r.name) {
            return TypeRef(name: r.name, genericArgs: args, qualifier: "Self", members: r.members, span: r.span)
        }
        if let head = r.qualifier, names.contains(head) {
            return TypeRef(name: head, genericArgs: args, qualifier: "Self", members: [r.name] + r.members, span: r.span)
        }
        return TypeRef(name: r.name, fn: fn, existentialOf: r.existentialOf, opaqueOf: r.opaqueOf, genericArgs: args,
                       qualifier: r.qualifier, members: r.members,
                       existentialFixed: r.existentialFixed?.map { ($0.name, qualify($0.type, names)!) }, span: r.span)
    }

    // In a default body (`Sema.defaultContext`), a bare associated-type name of the interface, or a path it heads
    // (`Element`, `Iter.Element`), projects from what stands for `Self` there; nil for any other reference.
    static func resolveInDefault(_ s: borrowing Sema, _ ref: TypeRef) -> Type? {
        guard let ctx = s.defaultContext else { return nil }
        let names = Set(declared(s, ctx.interface).map(\.name))
        let path: [String]
        if ref.qualifier == nil, ref.fn == nil, ref.existentialOf == nil, ref.opaqueOf == nil, ref.genericArgs == nil,
           names.contains(ref.name) {
            path = [ref.name] + ref.members
        } else if let q = ref.qualifier, names.contains(q) {
            path = [q, ref.name] + ref.members
        } else {
            return nil
        }
        var t = ctx.selfType
        for name in path { t = s.whereApplied(project(s, t, name, at: ref.span)) }
        return t
    }

    // The type the associated type `name` of `base` is. On a type parameter, `Self` or another projection it is a
    // projection, abstract until specialization. On a concrete type it is the conformer's binding.
    static func project(_ s: borrowing Sema, _ base: Type, _ name: String, at span: Span) -> Type {
        switch base {
        case .error:
            return .error
        case .typeParam, .projection:
            // Checked where the base's bounds are known: a function's or type's parameters while it is resolved.
            if boundsKnown(s, base),
               !bounds(s, of: base).contains(where: { i in declared(s, i).contains { $0.name == name } }) {
                report(s, "'\(base)' has no associated type '\(name)': none of its bounds declares one", at: span)
                return .error
            }
            return .projection(base: base, name: name)
        case .selfType, .existential, .named(_, .interface_):
            // `any I` of such an interface is rejected where it is formed (`isConstraintOnly`).
            return .projection(base: base, name: name)
        default:
            if let t = binding(s, of: base, name) { return t }
            // A conformer missing the binding was reported where its conformance is checked (`checkBindings`).
            if !conformsDeclaring(s, base, name) {
                report(s, "type '\(OperatorCalls.shown(base))' has no associated type '\(name)'", at: span)
            }
            return .error
        }
    }

    // Whether a concrete type conforms to an interface that declares the associated type `name`.
    private static func conformsDeclaring(_ s: borrowing Sema, _ t: Type, _ name: String) -> Bool {
        guard let declName = s.nominal(t)?.decl else { return false }
        return (s.allConformsTo[declName] ?? []).contains { i in declared(s, i).contains { $0.name == name } }
    }

    // A signature is resolved where it is registered and again where its body is lowered: report each error once.
    static func report(_ s: borrowing Sema, _ message: String, at span: Span) {
        guard !s.diags.diagnostics.contains(where: { $0.message == message && $0.span == span }) else { return }
        s.diags.error(message, at: span)
    }

    // The interfaces an abstract type is bounded by: a type parameter's declared bounds; a projection's, the
    // bounds its associated type declares, in the first interface bounding its base that declares it.
    static func bounds(_ s: borrowing Sema, of t: Type) -> [String] {
        switch t {
        case .typeParam(let n):
            return s.paramBounds(n)
        case .projection(let base, let name):
            let extra = s.whereEnv.bounds.filter { $0.type == t }.flatMap(\.interfaces) + impliedBounds(s, t)
            for iface in bounds(s, of: base) {
                if let a = declared(s, iface).first(where: { $0.name == name }) { return a.bounds.map(\.name) + extra }
            }
            return extra
        default:
            return []
        }
    }

    // Whether the bounds of the type parameter under `t` are in scope (`Sema.genericBounds`).
    private static func boundsKnown(_ s: borrowing Sema, _ t: Type) -> Bool {
        switch t {
        case .typeParam(let n): return s.genericBounds[n] != nil
        case .projection(let b, _): return boundsKnown(s, b)
        default: return false
        }
    }

    // A concrete type's binding of `name`, with a generic type's arguments in place of its parameters; nil when
    // it binds none.
    static func binding(_ s: borrowing Sema, of t: Type, _ name: String) -> Type? {
        // A scalar's or an array's conformances, and so its bindings, are on its declaration in the prelude.
        guard let (declName, args) = s.nominal(t) else { return nil }
        guard let bound = s.resolvedBindings[declName]?[name] else { return nil }
        let params = s.bindingGenerics[declName] ?? []
        guard !params.isEmpty, params.count == args.count else { return bound }
        return s.substitute(bound, Dictionary(uniqueKeysWithValues: zip(params, args)))
    }
}

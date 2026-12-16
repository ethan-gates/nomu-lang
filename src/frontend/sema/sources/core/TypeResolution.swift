import noir
import ast
import support
// Type formation for the composite type forms (M5 A1.4/A1.5b/A3, 5.2.1) — the heavy
// cases `Sema.resolve` delegates to: `any A & B` existentials/compositions, `some A & B`
// opaque types, and applied generics `Box<Int>`. The simple cases (builtins, bare names,
// function types, type parameters) stay inline in `resolve`, which dispatches here.
//
// A capability namespace over `borrowing Sema`: every path is a read of the declared-type
// and interface tables plus diagnostics, so it borrows `Sema` rather than mutating it.
// Applied-generic arguments recurse back through `s.resolve`.
enum TypeResolution {

    // Validate/canonicalize an interface list shared by `any` and `some`: each name must be
    // an interface; dedup; drop any interface implied by a refiner already present (`A & B`
    // collapses to `B` when `B: A`); sort — so `A & B` and `B & A` are the same (M5 A1.5b).
    // Returns nil after a diagnostic when a name isn't an interface. `keyword` shapes the message.
    private static func canonicalInterfaces(_ s: borrowing Sema, _ names: [String], keyword: String, at span: Span) -> [String]? {
        for n in names where s.interfaces[n] == nil {
            s.diags.error("'\(n)' is not an interface in '\(keyword) \(names.joined(separator: " & "))'", at: span)
            return nil
        }
        var set = Array(Set(names))
        set = set.filter { i in !set.contains { j in j != i && s.transitiveBases(j).contains(i) } }
        set.sort()
        return set
    }

    // Resolve `any A & B …` to an existential (one interface) or a composition (several).
    static func resolveExistential(_ s: borrowing Sema, _ names: [String], at span: Span) -> Type {
        guard let set = canonicalInterfaces(s, names, keyword: "any", at: span) else { return .error }
        // An interface with a *non-covariant* `Self` is constraint-only: a type-erased box can't
        // guarantee two `Self` values share a concrete type, so `any I` is rejected at type
        // formation (M5 5.6, interfaces.md §4.4). Covariant-only `Self` (return position) is
        // erasure-safe and allowed. `some I` / a generic bound `<T: I>` remain fine for both.
        for n in set where s.isConstraintOnly(n) {
            let reason = s.hasAssociatedTypes(n)
                ? "declares an associated type"
                : s.hasStaticRequirement(n)
                ? "declares a static requirement"
                : "uses Self in a non-covariant position (a parameter, a settable property, or nested in a function type)"
            s.diags.error("interface '\(n)' \(reason) and is constraint-only — use 'some \(n)' or a generic bound '<T: \(n)>', not 'any \(n)'", at: span)
            return .error
        }
        return set.count == 1 ? .existential(set[0]) : .composition(set)
    }

    // Resolve `any I<A = T, …>` (task 118.4.4): an interface of its own, `I` with each associated type fixed, its
    // requirements `I`'s with `Self.A` as the fixed type, so the `any` machinery (witness tables, boxing, dispatch)
    // serves it unchanged. Every associated type must be fixed. A type conforms to it when it conforms to `I` with
    // those bindings (`NOIRGen.coerce`). Made once per interface and fixed types, in the shared store.
    static func resolveConstrainedExistential(_ s: borrowing Sema, _ base: String, _ fixed: [(name: String, type: TypeRef)],
                                              at span: Span) -> Type {
        guard s.interfaces[base] != nil else {
            s.diags.error("'\(base)' is not an interface in 'any \(base)<…>'", at: span)
            return .error
        }
        let declared = AssociatedTypes.declared(s, base).map(\.name)
        if declared.isEmpty {
            s.diags.error("interface '\(base)' declares no associated type for 'any \(base)<…>' to fix", at: span)
            return .error
        }
        var types: [String: Type] = [:], refs: [String: TypeRef] = [:]
        for f in fixed {
            guard declared.contains(f.name) else {
                s.diags.error("interface '\(base)' has no associated type '\(f.name)'", at: span)
                return .error
            }
            guard types[f.name] == nil else {
                s.diags.error("'any \(base)<…>' fixes '\(f.name)' twice", at: span)
                return .error
            }
            types[f.name] = s.resolve(f.type)
            refs[f.name] = f.type
        }
        let missing = declared.filter { types[$0] == nil }.sorted()
        guard missing.isEmpty else {
            s.diags.error("'any \(base)<…>' fixes each associated type of '\(base)'; missing: \(missing.joined(separator: ", "))", at: span)
            return .error
        }
        if types.values.contains(where: \.mentionsError) { return .error }
        func key(_ t: Type) -> String {
            String(t.specializationKey.map { $0.isLetter || $0.isNumber || "<>,=_".contains($0) ? $0 : "_" })
        }
        let name = base + "<" + declared.sorted().map { "\($0)=\(key(types[$0]!))" }.joined(separator: ",") + ">"
        if s.interfaces[name] == nil {
            // `Self.A` → the fixed type; a path through it (`Self.A.X`) has no type to stand for, reported.
            var unsupported: String? = nil
            func fix(_ r: TypeRef?) -> TypeRef? {
                guard let r else { return nil }
                if r.qualifier == "Self", let f = refs[r.name] {
                    if !r.members.isEmpty { unsupported = ([r.name] + r.members).joined(separator: ".") }
                    return f
                }
                let fn = r.fn.map { FnType(params: $0.params.map { fix($0)! }, ret: fix($0.ret)) }
                return TypeRef(name: r.name, fn: fn, existentialOf: r.existentialOf, opaqueOf: r.opaqueOf,
                               genericArgs: r.genericArgs?.map { fix($0)! }, qualifier: r.qualifier, members: r.members,
                               existentialFixed: r.existentialFixed, span: r.span)
            }
            let methods = s.aggregatedMethods(base).map { m in
                InterfaceMethod(name: m.name, params: m.params.map { Param(label: $0.label, name: $0.name, type: fix($0.type)!, span: $0.span) },
                                returnType: fix(m.returnType), defaultBody: m.defaultBody, isStatic: m.isStatic, span: m.span)
            }
            let properties = s.aggregatedProperties(base).map {
                InterfacePropertyReq(name: $0.name, type: fix($0.type)!, isSettable: $0.isSettable, span: $0.span)
            }
            if let path = unsupported {
                s.diags.error("'any \(base)<…>' cannot fix '\(path)', which a requirement of '\(base)' names", at: span)
                return .error
            }
            s.interfaceStore.decls[name] = InterfaceDecl(name: name, refines: [], methods: methods, properties: properties,
                                                         visibility: .public, span: span)
            s.interfaceStore.constrained.append((name, base, types))
        }
        if s.isConstraintOnly(name) {
            let reason = s.hasStaticRequirement(name) ? "declares a static requirement"
                : "uses Self in a non-covariant position (a parameter, a settable property, or nested in a function type)"
            s.diags.error("interface '\(base)' \(reason) and is constraint-only — use 'some \(base)' or a generic bound '<T: \(base)>', not 'any \(base)<…>'", at: span)
            return .error
        }
        return .existential(name)
    }

    // Resolve `some A & B …` to an opaque type (M5 A3). Unlike `any`, a constraint-only
    // (`Self`-mentioning) interface is allowed — `some I` fixes one concrete underlying, so
    // `Self` binds to a single known type. The `owner` is the opaque's identity (per-function/
    // binding); it is absent (→ a diagnostic) anywhere `some` isn't legal.
    static func resolveOpaque(_ s: borrowing Sema, _ names: [String], owner: String?, at span: Span) -> Type {
        guard let owner else {
            s.diags.error("'some \(names.joined(separator: " & "))' is only allowed as a return type or a 'let'/'var' binding type", at: span)
            return .error
        }
        guard let set = canonicalInterfaces(s, names, keyword: "some", at: span) else { return .error }
        return .opaque(interfaces: set, owner: owner)
    }

    // Resolve `Box<Int>` to `.generic` (M5 5.2.1): the base must be a declared generic type,
    // the argument count must match, and each argument resolves in the current scope.
    static func resolveGeneric(_ s: borrowing Sema, _ base: String, args: [TypeRef], selfAs: Type?, at span: Span) -> Type {
        // `Array<T>` is a builtin generic reference type (M6 stdlib), not a user decl — resolve it to
        // the dedicated `.array` type rather than routing through the user-generic-decl machinery. An imported
        // signature names it by its prelude declaration's identity (`origin@Array`).
        if base == "Array" || base == s.arrayDecl {
            guard args.count == 1 else {
                s.diags.error("generic type 'Array' expects 1 type argument, got \(args.count)", at: span)
                return .error
            }
            return .array(s.resolve(args[0], selfAs: selfAs))
        }
        // `Ptr<T>` is a builtin typed unmanaged pointer (task 125), also outside the user-generic-decl
        // machinery — resolve to the dedicated `.ptr` type.
        if base == "Ptr" {
            guard args.count == 1 else {
                s.diags.error("generic type 'Ptr' expects 1 type argument, got \(args.count)", at: span)
                return .error
            }
            return .ptr(s.resolve(args[0], selfAs: selfAs))
        }
        guard let arity = s.genericArity(base) else {
            if s.kindOf(base) != nil {
                s.diags.error("type '\(base)' is not generic — it takes no type arguments", at: span)
            } else {
                s.diags.error("unknown generic type '\(base)'", at: span)
            }
            return .error
        }
        if arity != args.count {
            s.diags.error("generic type '\(base)' expects \(arity) type argument(s), got \(args.count)", at: span)
            return .error
        }
        let resolved = args.map { s.resolve($0, selfAs: selfAs) }
        s.checkSharedTypeArgs(base, resolved, at: span)
        return .generic(base: base, args: resolved)
    }
}

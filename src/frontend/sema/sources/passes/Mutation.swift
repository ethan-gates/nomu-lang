import noir
import support
import inference   // the shared SCC/fixpoint engine (task 168)
// Mutation analysis (M4.11) — an IR pass over the typed module.
//
// Infers which value/reference-type methods mutate `self`, validates writes to
// `let` fields and to `self` itself, and annotates each method's `isMutating`
// flag. A method is mutating iff it writes a field of `self` (by assignment, or by
// mutating an array stored in it), or calls a mutating method on `self` or on a
// value reached from it (`self.inner.update()`, `items[i].update()`) — transitive,
// a fixpoint over the module's methods, an imported method answering from the
// carried external set. The
// caller-side check (a mutating value-type method needs a mutable receiver) lives
// in `Sema`, where local `var`/`let` mutability is known.

public struct MutationResult {
    public let module: NOIRModule
    public let mutating: Set<String>   // "TypeName.methodName" for each mutating method
}

public func analyzeMutation(_ module: NOIRModule, into diags: DiagnosticSink) -> MutationResult {
    let a = MutationAnalyzer(diags: diags)
    return a.run(module)
}

private func methodKey(_ type: String, _ method: String) -> String { "\(type).\(method)" }

private final class MutationAnalyzer {
    private let diags: DiagnosticSink
    private var fieldMut: [String: [String: Bool]] = [:]   // type → (field name → isMutable)
    private var referenceTypes: Set<String> = []           // classes and actors: a write through one lands in that object

    init(diags: DiagnosticSink) { self.diags = diags }

    func run(_ module: NOIRModule) -> MutationResult {
        for decl in module.decls {
            switch decl {
            case .structDecl(let s): fieldMut[s.name] = fieldDict(s.fields)
            case .classDecl(let c):  fieldMut[c.name] = fieldDict(c.fields); referenceTypes.insert(c.name)
            case .enumDecl(let e):   fieldMut[e.name] = [:]      // no stored fields
            case .actorDecl(let a):  referenceTypes.insert(a.name)
            default: break
            }
        }

        // Per method: does it write a field directly, and which methods does it call on `self` or a value in it?
        var direct: [String: Bool] = [:]
        var selfCalls: [String: Set<String>] = [:]
        for (typeName, m) in allMethods(module) {
            var d = false
            var calls: Set<String> = []
            scan(m.body, type: typeName, direct: &d, selfCalls: &calls)
            direct[methodKey(typeName, m.name)] = d
            selfCalls[methodKey(typeName, m.name)] = calls
        }

        // Fixpoint over the shared engine (task 168): a method is mutating if it writes a field of `self`
        // directly, or calls a mutating method on `self` or on a value in it. The call graph is each method
        // to those callees; the transfer is "direct write, or any mutating callee". A callee with no
        // definition here resolves through the engine's default provider as non-mutating, unless it is an
        // imported method its producer inferred mutating.
        let external = module.externalMutatingMethods
        var graph = CallGraph<String>()
        var calleeKeys: [String: [String]] = [:]
        for (typeName, m) in allMethods(module) {
            let k = methodKey(typeName, m.name)
            graph.addNode(k)
            let callees = Array(selfCalls[k] ?? [])
            calleeKeys[k] = callees
            for c in callees { graph.addEdge(from: k, to: c) }
        }
        let solution = FixpointSolver(graph: graph) { (k: String, lookup: (String) -> BoolFact) in
            if direct[k] == true { return BoolFact(true) }
            return BoolFact(calleeKeys[k]?.contains { lookup($0).value || external.contains($0) } ?? false)
        }.solve()
        let mutating = Set(solution.filter { $0.value.value }.map { $0.key })

        return MutationResult(module: annotate(module, mutating: mutating), mutating: mutating)
    }

    private func fieldDict(_ fs: [NOIRField]) -> [String: Bool] {
        var d: [String: Bool] = [:]
        for f in fs { d[f.name] = f.isMutable }
        return d
    }

    private func allMethods(_ module: NOIRModule) -> [(String, NOIRFunc)] {
        var out: [(String, NOIRFunc)] = []
        for decl in module.decls {
            switch decl {
            case .structDecl(let s): for m in s.methods { out.append((s.name, m)) }
            case .classDecl(let c):  for m in c.methods { out.append((c.name, m)) }
            case .enumDecl(let e):   for m in e.methods { out.append((e.name, m)) }
            default: break
            }
        }
        return out
    }

    // MARK: - Scan a method body for field writes + self-method-calls

    private func scan(_ stmts: [NOIRStmt], type: String, direct: inout Bool, selfCalls: inout Set<String>) {
        for s in stmts { scanStmt(s, type: type, direct: &direct, selfCalls: &selfCalls) }
    }

    private func scanStmt(_ stmt: NOIRStmt, type: String, direct: inout Bool, selfCalls: inout Set<String>) {
        switch stmt.kind {
        case .letBinding(_, _, let v):   scanExpr(v, type: type, selfCalls: &selfCalls)
        case .fiberStart(let c):         scanExpr(c, type: type, selfCalls: &selfCalls)
        case .exprStmt(let v):
            // An array mutation (`append`, a subscript write) writes the place its array came from.
            if case .call(let callee, let args, _) = v.kind, case .varRef(let name) = callee.kind,
               name == "__arrayAppend" || name == "__arraySet", let place = args.first?.value,
               writesSelf(place, type: type) {
                direct = true
            }
            scanExpr(v, type: type, selfCalls: &selfCalls)
        case .ret(let v):                if let v { scanExpr(v, type: type, selfCalls: &selfCalls) }
        case .assign(let t, let v):
            checkWrite(t, type: type, direct: &direct)
            if writesSelf(t, type: type) { direct = true }
            scanExpr(t, type: type, selfCalls: &selfCalls)
            scanExpr(v, type: type, selfCalls: &selfCalls)
        case .ifStmt(let cond, let then, let els):
            scanExpr(cond, type: type, selfCalls: &selfCalls)
            scan(then, type: type, direct: &direct, selfCalls: &selfCalls)
            if let els { scan(els, type: type, direct: &direct, selfCalls: &selfCalls) }
        case .whileStmt(let cond, let body):
            scanExpr(cond, type: type, selfCalls: &selfCalls)
            scan(body, type: type, direct: &direct, selfCalls: &selfCalls)
        case .breakStmt, .continueStmt:
            break
        case .switchStmt(let sw):
            scanExpr(sw.subject, type: type, selfCalls: &selfCalls)
            for arm in sw.arms { scan(arm.body, type: type, direct: &direct, selfCalls: &selfCalls) }
        }
    }

    // A write whose target is a field of `self` (bare name or `self.field`) marks the
    // method mutating; writing a `let` field or reassigning `self` is a diagnostic.
    private func checkWrite(_ target: NOIRExpr, type: String, direct: inout Bool) {
        switch target.kind {
        case .varRef(let name):
            if name == "self" {
                diags.error("cannot reassign 'self'", at: target.span)
            } else if let mutable = fieldMut[type]?[name] {
                if !mutable { diags.error("cannot assign to 'let' field '\(name)'", at: target.span) }
                direct = true
            }
        case .fieldAccess(let base, let field):
            if case .varRef("self") = base.kind, let mutable = fieldMut[type]?[field] {
                if !mutable { diags.error("cannot assign to 'let' field '\(field)'", at: target.span) }
                direct = true
            }
        default:
            break
        }
    }

    // Whether writing the place `e` writes `self`: `e` is reached from `self` (or a bare field name) through fields
    // and elements of values. A step through a class or actor field writes that object instead, unless it is
    // `self`'s own.
    private func writesSelf(_ e: NOIRExpr, type: String) -> Bool {
        switch e.kind {
        case .varRef(let name):
            return name == "self" || fieldMut[type]?[name] != nil
        case .fieldAccess(let base, _):
            if case .varRef("self") = base.kind { return true }
            if case .named(let n, _) = base.type, referenceTypes.contains(n) { return false }
            if case .generic(let n, _) = base.type, referenceTypes.contains(n) { return false }
            return writesSelf(base, type: type)
        case .index(let base, _):
            return writesSelf(base, type: type)
        default:
            return false
        }
    }

    // Collect the methods (`Type.method` keys) called on `self` or on a value in it; closures are treated as opaque.
    private func scanExpr(_ e: NOIRExpr, type: String, selfCalls: inout Set<String>) {
        switch e.kind {
        case .methodCall(let recv, let method, let args, _):
            if let key = selfMutationKey(recv, method, type: type) { selfCalls.insert(key) }
            scanExpr(recv, type: type, selfCalls: &selfCalls)
            for a in args { scanExpr(a, type: type, selfCalls: &selfCalls) }
        case .fieldAccess(let base, _):
            scanExpr(base, type: type, selfCalls: &selfCalls)
        case .construct(_, let args), .enumInit(_, _, let args):
            for a in args { scanExpr(a.value, type: type, selfCalls: &selfCalls) }
        case .call(let callee, let args, _):
            scanExpr(callee, type: type, selfCalls: &selfCalls)
            for a in args { scanExpr(a.value, type: type, selfCalls: &selfCalls) }
        case .binary(_, let l, let r):
            scanExpr(l, type: type, selfCalls: &selfCalls)
            scanExpr(r, type: type, selfCalls: &selfCalls)
        case .box(let v, _):
            scanExpr(v, type: type, selfCalls: &selfCalls)
        case .arrayLit(let elements):
            for el in elements { scanExpr(el, type: type, selfCalls: &selfCalls) }
        case .index(let base, let idx):
            scanExpr(base, type: type, selfCalls: &selfCalls)
            scanExpr(idx, type: type, selfCalls: &selfCalls)
        case .staticCall(_, _, let args):
            for a in args { scanExpr(a, type: type, selfCalls: &selfCalls) }
        case .taskStart(_, _, let call, _):
            scanExpr(call, type: type, selfCalls: &selfCalls)
        case .intLit, .doubleLit, .boolLit, .stringLit, .varRef, .globalRef, .closure, .funcRef:
            break
        }
    }

    // The method a call `recv.method(…)` mutates `self` through, if it is mutating: `recv` is `self`, or a value
    // (a struct or enum) reached from it, which the call writes in place. A class or actor receiver is a reference,
    // so its methods write that object instead.
    private func selfMutationKey(_ recv: NOIRExpr, _ method: String, type: String) -> String? {
        if case .varRef("self") = recv.kind { return methodKey(type, method) }
        guard writesSelf(recv, type: type) else { return nil }
        switch recv.type {
        case .named(let n, .struct_), .named(let n, .enum_):
            return methodKey(n, method)
        case .generic(let n, _) where !referenceTypes.contains(n):
            return methodKey(n, method)
        default:
            return nil
        }
    }

    // MARK: - Rebuild the module with each method's isMutating set

    private func annotate(_ module: NOIRModule, mutating: Set<String>) -> NOIRModule {
        func ann(_ typeName: String, _ ms: [NOIRFunc]) -> [NOIRFunc] {
            ms.map { m in
                NOIRFunc(name: m.name, generics: m.generics, params: m.params, returnType: m.returnType, body: m.body,
                       isMutating: mutating.contains(methodKey(typeName, m.name)), visibility: m.visibility, span: m.span,
                       condition: m.condition)
            }
        }
        let decls: [NOIRDecl] = module.decls.map { decl in
            switch decl {
            case .structDecl(let s):
                return .structDecl(NOIRStruct(name: s.name, generics: s.generics, fields: s.fields, methods: ann(s.name, s.methods), span: s.span))
            case .classDecl(let c):
                return .classDecl(NOIRClass(name: c.name, generics: c.generics, fields: c.fields, methods: ann(c.name, c.methods), span: c.span))
            case .enumDecl(let e):
                return .enumDecl(NOIREnum(name: e.name, generics: e.generics, cases: e.cases, methods: ann(e.name, e.methods), span: e.span))
            default:
                return decl
            }
        }
        return NOIRModule(decls: decls, interfaces: module.interfaces,
                        conformances: module.conformances, composites: module.composites,
                        opaqueUnderlyings: module.opaqueUnderlyings,
                        externalMutatingMethods: module.externalMutatingMethods,
                        staticWitnesses: module.staticWitnesses, scalarConformers: module.scalarConformers,
                        associatedBindings: module.associatedBindings,
                        associatedTypeBounds: module.associatedTypeBounds)
    }
}

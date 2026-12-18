import noir
import ast

// Cross-module inlining, the importer's side (task 182). A dependency's `.bir` carries the small non-generic bodies
// its importers may inline (`BIRFile.inlinable`); this puts the ones an importer uses into its NOIR, under the names
// its calls already use, so they lower with the module and the `Inline` pass treats them as its own functions. A
// free or static function is added as `origin@name` (`origin@twice`, `origin@Int.$range`); a method joins its
// imported type's declaration (`origin@Counter`, which Sema made from the `.nmi` with the layout and no methods), so
// its calls lower to `m:origin@Counter:next` as before.
//
// The bodies serve inlining only. After the `Inline` pass, the pipeline drops every injected function
// (`DropImportedBodies`), so a call left standing is an ordinary call to the producer's symbol and a binary holds one
// copy; the egress reads the module without them (`withoutBodies`), as it would have without the injection.

public struct InlinableInjection {
    public let module: NOIRModule
    // The injected free and static functions, by the names calls use.
    public let functions: Set<String>
    // The methods added to each imported type, by the type's origin-keyed name.
    public let methods: [String: Set<String>]

    // `module` with the injected bodies taken out again: the declarations the egress reads. Monomorphization leaves a
    // non-generic declaration's name alone, so this applies to the module after it too.
    public func withoutBodies(_ module: NOIRModule) -> NOIRModule {
        guard !functions.isEmpty || !methods.isEmpty else { return module }
        var decls: [NOIRDecl] = []
        decls.reserveCapacity(module.decls.count)
        for decl in module.decls {
            switch decl {
            case .funcDecl(let f) where functions.contains(f.name):
                continue
            case .structDecl(let s) where methods[s.name] != nil:
                decls.append(.structDecl(NOIRStruct(name: s.name, generics: s.generics, fields: s.fields,
                                                    methods: s.methods.filter { !methods[s.name]!.contains($0.name) },
                                                    span: s.span)))
            case .classDecl(let c) where methods[c.name] != nil:
                decls.append(.classDecl(NOIRClass(name: c.name, generics: c.generics, fields: c.fields,
                                                  methods: c.methods.filter { !methods[c.name]!.contains($0.name) },
                                                  span: c.span)))
            case .enumDecl(let e) where methods[e.name] != nil:
                decls.append(.enumDecl(NOIREnum(name: e.name, generics: e.generics, cases: e.cases,
                                                methods: e.methods.filter { !methods[e.name]!.contains($0.name) },
                                                span: e.span)))
            default:
                decls.append(decl)
            }
        }
        return module.replacingDecls(decls)
    }
}

// Inject `bodies` into `module`. A free or static function whose name the module already defines is skipped, as is a
// method whose type the module has no declaration for (it never names the type) or already has a method of that name.
public func injectInlinableBodies(into module: NOIRModule, bodies: [ImportedTemplate]) -> InlinableInjection {
    guard !bodies.isEmpty else { return InlinableInjection(module: module, functions: [], methods: [:]) }
    var decls = module.decls
    var typeAt: [String: Int] = [:]
    var names = Set<String>()
    for (i, d) in decls.enumerated() {
        switch d {
        case .funcDecl(let f):   names.insert(f.name)
        case .structDecl(let s): typeAt[s.name] = i
        case .classDecl(let c):  typeAt[c.name] = i
        case .enumDecl(let e):   typeAt[e.name] = i
        case .actorDecl, .globalDecl: break
        }
    }
    var functions = Set<String>()
    var methods: [String: Set<String>] = [:]
    func added(_ key: String, _ have: [NOIRFunc], _ shipped: [NOIRFunc]) -> [NOIRFunc] {
        let present = Set(have.map(\.name))
        let new = shipped.filter { !present.contains($0.name) }
        for m in new { methods[key, default: []].insert(m.name) }
        return have + new
    }
    for b in bodies {
        switch b.decl {
        case .funcDecl(let f):
            let key = ExternalName.encode(origin: b.origin, name: f.name)
            guard names.insert(key).inserted else { continue }
            decls.append(.funcDecl(NOIRFunc(name: key, generics: f.generics, params: f.params, returnType: f.returnType,
                                            body: f.body, isMutating: f.isMutating, visibility: .internal, span: f.span,
                                            condition: f.condition)))
            functions.insert(key)
        case .structDecl(let shipped):
            let key = ExternalName.encode(origin: b.origin, name: shipped.name)
            guard let i = typeAt[key], case .structDecl(let s) = decls[i] else { continue }
            decls[i] = .structDecl(NOIRStruct(name: s.name, generics: s.generics, fields: s.fields,
                                              methods: added(key, s.methods, shipped.methods), span: s.span))
        case .classDecl(let shipped):
            let key = ExternalName.encode(origin: b.origin, name: shipped.name)
            guard let i = typeAt[key], case .classDecl(let c) = decls[i] else { continue }
            decls[i] = .classDecl(NOIRClass(name: c.name, generics: c.generics, fields: c.fields,
                                            methods: added(key, c.methods, shipped.methods), span: c.span))
        case .enumDecl(let shipped):
            let key = ExternalName.encode(origin: b.origin, name: shipped.name)
            guard let i = typeAt[key], case .enumDecl(let e) = decls[i] else { continue }
            decls[i] = .enumDecl(NOIREnum(name: e.name, generics: e.generics, cases: e.cases,
                                          methods: added(key, e.methods, shipped.methods), span: e.span))
        case .actorDecl, .globalDecl:
            continue
        }
    }
    return InlinableInjection(module: module.replacingDecls(decls), functions: functions, methods: methods)
}

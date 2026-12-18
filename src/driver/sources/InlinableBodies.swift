import ast
import noir
import interface
import ssair
import ssairgen
import ssairpasses

// The non-generic bodies a library ships in its `.bir` for importers to inline (task 182). A function ships when an
// importer can call it and the `Inline` pass would inline it in this module's SSAIR (`Inline.shape`): a `package` or
// `public` function, or any member of an exported type, since an exported type exports all of its members. The
// module's non-exported functions a shipped body calls ship with it, under the same rule. A body stays home when it
// calls a non-exported function that cannot ship, names a type the module does not export, or holds what an importer
// cannot rebuild from its NOIR (`importerCanRebuild`): an importer has no symbol or layout for those.
//
// Sized on the lowering before the optimizer passes, the one module inference reads, so the `.bir` is final when the
// `.nmi` is written. The result is in declaration order; a method ships inside its type's declaration, which carries
// the type's fields and only the shipped methods. The caller origin-keys the module's own references
// (`canonicalizeForExport`), as for the generic templates.
func shippedInlinable(_ module: NOIRModule, functions: [SSAFunction], exportedTypes: Set<String>) -> [NOIRDecl] {
    let lowered = Dictionary(functions.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })

    // A function of the module: a free or static function (`method` nil), or the method at `method` in its type.
    struct Unit: Hashable { let decl: Int; let method: Int? }
    struct Info { let fn: NOIRFunc; let symbol: String; let exported: Bool }
    var units: [Unit: Info] = [:]
    var unitByName: [String: Unit] = [:]     // free and static functions, by the name a body calls them by
    var ownTypeExported: [String: Bool] = [:]
    func addMethods(_ i: Int, _ type: String, _ generic: Bool, _ methods: [NOIRFunc]) {
        let exported = exportedTypes.contains(type)
        ownTypeExported[type] = exported
        guard exported, !generic else { return }
        for (k, m) in methods.enumerated() {
            units[Unit(decl: i, method: k)] = Info(fn: m, symbol: ssaMethodSymbol(type, m.name), exported: true)
        }
    }
    for (i, decl) in module.decls.enumerated() {
        switch decl {
        case .funcDecl(let f):
            // A static function (`Range.make`, `Int.$range`) is a member of its type.
            let exported = f.name.firstIndex(of: ".").map { exportedTypes.contains(String(f.name[..<$0])) }
                ?? (f.visibility >= .package)
            let u = Unit(decl: i, method: nil)
            units[u] = Info(fn: f, symbol: f.name, exported: exported)
            unitByName[f.name] = u
        // An imported type's layout stub is origin-keyed and has no methods.
        case .structDecl(let s) where !ExternalName.isEncoded(s.name): addMethods(i, s.name, !s.generics.isEmpty, s.methods)
        case .classDecl(let c) where !ExternalName.isEncoded(c.name):  addMethods(i, c.name, !c.generics.isEmpty, c.methods)
        case .enumDecl(let e) where !ExternalName.isEncoded(e.name):   addMethods(i, e.name, !e.generics.isEmpty, e.methods)
        default: break
        }
    }

    // The functions that fit, with the non-exported functions each calls; then, to a fixpoint, the ones whose
    // callees all fit too.
    var fits = Set<Unit>()
    var callees: [Unit: [Unit]] = [:]
    for (u, info) in units {
        guard info.fn.generics.isEmpty, info.fn.condition == nil, let f = lowered[info.symbol], !f.noSafepoint,
              Inline.shape(f) != nil, importerCanRebuild(f) else { continue }
        var calls: [Unit] = []
        var namesHiddenType = false
        for ref in collectReferencedNames(.funcDecl(info.fn)) {
            if ownTypeExported[ref] == false { namesHiddenType = true; break }
            if let v = unitByName[ref], v != u, units[v]?.exported == false { calls.append(v) }
        }
        if namesHiddenType { continue }
        fits.insert(u); callees[u] = calls
    }
    var changed = true
    while changed {
        changed = false
        for u in fits.sorted(by: { ($0.decl, $0.method ?? -1) < ($1.decl, $1.method ?? -1) })
        where callees[u]!.contains(where: { !fits.contains($0) }) {
            fits.remove(u); changed = true
        }
    }

    // What an importer can call, and what those calls reach.
    var shipped = Set<Unit>()
    var work = fits.filter { units[$0]!.exported }.sorted { ($0.decl, $0.method ?? -1) < ($1.decl, $1.method ?? -1) }
    while let u = work.popLast() {
        if shipped.insert(u).inserted { work += callees[u]! }
    }

    var out: [NOIRDecl] = []
    for (i, decl) in module.decls.enumerated() {
        func methods(_ ms: [NOIRFunc]) -> [NOIRFunc] {
            ms.enumerated().filter { shipped.contains(Unit(decl: i, method: $0.offset)) }.map(\.element)
        }
        switch decl {
        case .funcDecl(let f) where shipped.contains(Unit(decl: i, method: nil)):
            out.append(.funcDecl(f))
        case .structDecl(let s):
            let ms = methods(s.methods)
            if !ms.isEmpty { out.append(.structDecl(NOIRStruct(name: s.name, fields: s.fields, methods: ms, span: s.span))) }
        case .classDecl(let c):
            let ms = methods(c.methods)
            if !ms.isEmpty { out.append(.classDecl(NOIRClass(name: c.name, fields: c.fields, methods: ms, span: c.span))) }
        case .enumDecl(let e):
            let ms = methods(e.methods)
            if !ms.isEmpty { out.append(.enumDecl(NOIREnum(name: e.name, cases: e.cases, methods: ms, span: e.span))) }
        default:
            break
        }
    }
    return out
}

// Whether an importer compiling this function's NOIR gets the same code. It does unless the body makes a closure or
// a fiber (lifted into functions of their own), sends to an actor, reads one of the module's globals, or takes a
// function's address: those name symbols or state the module keeps to itself.
private func importerCanRebuild(_ f: SSAFunction) -> Bool {
    for b in f.blocks {
        for inst in b.insts {
            switch inst.kind {
            case .makeClosure, .fiber, .actorSend, .mailboxInit, .globalRead, .funcAddr, .dictionary:
                return false
            default:
                continue
            }
        }
    }
    return true
}

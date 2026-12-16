import ast
import support
// Extension merge (M4.12) — folds plain extensions (`extension T { … }`) into the
// member set of their target struct/enum/class before typechecking, so every
// downstream pass sees one type with all its methods and needs no extension-awareness
// (design: m4.12-spec.md; interfaces.md §1, the plain-extension form). With a type's
// members complete, its compound operator functions take their method names here
// (`OperatorFunction.namingCompoundOperators`), and an interface's operator requirements
// theirs (`namingOperatorRequirements`).
//
// This is the only genuinely new machinery M4.12 adds — the decl-to-type member
// merge that M5 Phase A's conformance extensions will reuse. Conformance extensions
// (`extension T: I`) and generic-type extensions are M5; the parser already rejects
// the conformance form, so every `ExtensionDecl` reaching here is the plain form.
//
// Errors reported (collect-and-continue, into the shared sink):
//   - extending an unknown type, or a function name
//   - extending an `actor` (deferred until actor instance methods exist)
//   - a method whose (name + nominal argument types) duplicates one already on the
//     type — from the body or an earlier extension

public func mergeExtensions(_ program: Program, into diags: DiagnosticSink) -> Program {
    var merger = ExtensionMerger(program: program, diags: diags)
    return merger.run()
}

private struct ExtensionMerger {
    let program: Program
    let diags: DiagnosticSink

    enum Kind { case struct_, enum_, class_, actor_ }
    private var kinds: [String: Kind] = [:]
    private var funcNames: Set<String> = []
    // Target type name → the extensions targeting it, in program order.
    private var byType: [String: [ExtensionDecl]] = [:]

    init(program: Program, diags: DiagnosticSink) {
        self.program = program
        self.diags = diags
        for decl in program.decls {
            switch decl {
            case .structDecl(let s): kinds[s.name] = .struct_
            case .enumDecl(let e):   kinds[e.name] = .enum_
            case .classDecl(let c):  kinds[c.name] = .class_
            case .actorDecl(let a):  kinds[a.name] = .actor_
            case .interfaceDecl:     break   // interfaces aren't extension targets in A1.2
            case .funcDecl(let f):   funcNames.insert(f.name)
            case .globalDecl:        break
            case .extensionDecl(let x): byType[x.typeName, default: []].append(x)
            }
        }
    }

    mutating func run() -> Program {
        validateTargets()
        var out: [TopDecl] = []
        for decl in program.decls {
            switch decl {
            case .structDecl(let s):
                let methods = OperatorFunction.namingCompoundOperators(merged(s.methods, into: s.name))
                out.append(.structDecl(StructDecl(name: s.name, generics: s.generics, fields: s.fields, properties: mergedProperties(s.properties, into: s.name), methods: methods, conformances: s.conformances + extConformances(s.name), typeBindings: s.typeBindings + extBindings(s.name), whereClauses: s.whereClauses, visibility: s.visibility, span: s.span)))
            case .enumDecl(let e):
                let methods = OperatorFunction.namingCompoundOperators(merged(e.methods, into: e.name))
                out.append(.enumDecl(EnumDecl(name: e.name, generics: e.generics, cases: e.cases, properties: mergedProperties(e.properties, into: e.name), methods: methods, conformances: e.conformances + extConformances(e.name), typeBindings: e.typeBindings + extBindings(e.name), whereClauses: e.whereClauses, visibility: e.visibility, span: e.span)))
            case .classDecl(let c):
                let methods = OperatorFunction.namingCompoundOperators(merged(c.methods, into: c.name))
                out.append(.classDecl(ClassDecl(name: c.name, generics: c.generics, fields: c.fields, properties: mergedProperties(c.properties, into: c.name), methods: methods, conformances: c.conformances + extConformances(c.name), typeBindings: c.typeBindings + extBindings(c.name), whereClauses: c.whereClauses, visibility: c.visibility, span: c.span)))
            case .interfaceDecl(let i):
                out.append(.interfaceDecl(InterfaceDecl(name: i.name, refines: i.refines,
                                                        methods: OperatorFunction.namingOperatorRequirements(i.methods),
                                                        properties: i.properties, associatedTypes: i.associatedTypes,
                                                        visibility: i.visibility, span: i.span, origin: i.origin)))
            case .actorDecl, .funcDecl, .globalDecl:
                out.append(decl)
            case .extensionDecl:
                break   // folded into its target above, or reported invalid
            }
        }
        return Program(decls: out, imports: program.imports)
    }

    // Report extensions whose target can't be extended. Valid targets (struct/enum/
    // class) merge in `merged`; invalid ones are dropped, their methods discarded.
    private func validateTargets() {
        for (typeName, exts) in byType {
            switch kinds[typeName] {
            case .struct_, .enum_, .class_:
                continue
            case .actor_:
                for ext in exts {
                    diags.error("extensions on 'actor' types are not supported yet", at: ext.typeNameSpan)
                }
            case nil:
                for ext in exts {
                    if funcNames.contains(typeName) {
                        diags.error("'\(typeName)' is a function, not a type; only struct/enum/class can be extended", at: ext.typeNameSpan)
                    } else {
                        diags.error("cannot extend unknown type '\(typeName)'", at: ext.typeNameSpan)
                    }
                }
            }
        }
    }

    // Body methods followed by extension methods, skipping any whose signature
    // duplicates one already present (the first declaration wins; the duplicate is
    // reported). Keys on name + nominal argument types (interfaces.md §4.2).
    private func merged(_ body: [FuncDecl], into typeName: String) -> [FuncDecl] {
        guard let exts = byType[typeName] else { return body }
        var result = body
        var seen = Set(body.map(signature))
        for ext in exts {
            for m in ext.methods {
                let sig = signature(m)
                if seen.contains(sig) {
                    diags.error("extension method '\(m.name)' collides with an existing method on '\(typeName)'", at: m.span)
                    continue
                }
                seen.insert(sig)
                // A conditional conformance's methods hold only where its condition does (task 118.4.3).
                let condition = ext.conformance?.whereClauses ?? []
                result.append(condition.isEmpty ? m : FuncDecl(name: m.name, generics: m.generics, params: m.params,
                                                               returnType: m.returnType, body: m.body, isStatic: m.isStatic,
                                                               whereClauses: condition + m.whereClauses,
                                                               visibility: m.visibility, span: m.span))
            }
        }
        return result
    }

    private func signature(_ m: FuncDecl) -> String {
        m.name + "(" + m.params.map { $0.type.name }.joined(separator: ",") + ")"
    }

    // Body computed properties followed by extension computed properties (M5), skipping any
    // whose name duplicates one already present. Lets a conformance extension satisfy a
    // property requirement with a computed property (interfaces.md §1).
    private func mergedProperties(_ body: [ComputedProperty], into typeName: String) -> [ComputedProperty] {
        guard let exts = byType[typeName] else { return body }
        var result = body
        var seen = Set(body.map(\.name))
        for ext in exts {
            for p in ext.properties {
                if seen.contains(p.name) {
                    diags.error("extension property '\(p.name)' collides with an existing member on '\(typeName)'", at: p.span)
                    continue
                }
                seen.insert(p.name)
                result.append(p)
            }
        }
        return result
    }

    // Conformances contributed by `extension T: I` forms targeting `typeName` (M5 A1.3).
    private func extConformances(_ typeName: String) -> [Conformance] {
        (byType[typeName] ?? []).compactMap { $0.conformance }
    }

    // Associated-type bindings contributed by `extension T: I { type Element = … }` forms (task 118).
    private func extBindings(_ typeName: String) -> [TypeBinding] {
        (byType[typeName] ?? []).flatMap { $0.typeBindings }
    }
}

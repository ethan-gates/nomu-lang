import noir
import ast
import support
// The semantic pass: resolves names, types every expression, and lowers the AST
// to the typed IR, collecting diagnostics (design: noir.md). Concrete types
// only — interfaces/generics are M5; type methods are T3.

public struct SemaResult {
    public let module: NOIRModule
    public let diagnostics: DiagnosticSink
    public var externalFuncNames: Set<String> = []   // imported functions; codegen declares, not defines
    public var externalGenericSigs: [String: ExternalGenericSig] = [:]   // imported generic funcs (task 100.4.3.4)
}

public struct Sema {
    let program: Program
    // Declarations imported from a dependency's `.nmi` (task 100.4.2): their signatures/layouts are
    // registered so references resolve, but their bodies are never lowered — they are defined in the
    // dependency's own object and reached by external linkage.
    let externalDecls: [TopDecl]
    let diags = DiagnosticSink()
    private let subsetFuncs: Set<String>   // task 149 — functions compiled under the runtime-subset rules
    // The `gc.record` setting as the level `Runtime.gcRecordLevel()` folds to: 0 off, 1 limited, 2 full.
    let gcRecordLevel: Int
    // The `gc.plan` setting as the id `Runtime.gcPlan()` folds to: 0 genimmix, 1 immix.
    let gcPlan: Int
    // Whether this module is in the runtime tier, the only place `Runtime` (the runtime intrinsics) may be
    // named: the `runtime` package, and suite fixtures built with `test.runtime_prelude` or
    // `test.runtime_tier` (`internals/runtime-subset.md` §5).
    let runtimeTier: Bool
    // Whether this module is in the language workspace, the only place the `Builtin` machine types may be named and a
    // scalar declared (`scalarDecls`).
    let builtinTier: Bool

    // The scalars whose declarations the prelude holds (`struct Int: Comparable { let value: Builtin.Int64 … }`): such
    // a struct is its scalar's declaration, whose static functions and conformances are the scalar's, and lays out
    // nothing of its own, the scalar being the machine value. By the declaration's name here (`Int`, or an imported
    // one's `origin@Int`).
    static let scalarNames: [String: Type] = ["Int": .int, "UInt8": .uint8, "UInt64": .uint64, "Double": .double, "Bool": .bool]
    static let builtinTypes: [String: Type] = ["Int64": .int, "UInt8": .uint8, "UInt64": .uint64, "Double": .double, "Bool": .bool]
    var scalarDecls: [String: Type] = [:]
    // The declaration of scalar `t`, when this module sees it.
    func scalarDecl(_ t: Type) -> String? { scalarDecls.first { $0.value == t }?.key }
    // The prelude's declaration of the builtin `Array` (`struct Array<T>`), by the name this module sees it under
    // (`Array`, or an imported one's `origin@Array`). Like a scalar's, it lays out nothing: its methods, conformances
    // and bindings are those of every `[T]`, its instance methods free functions taking the array first
    // (`NOIRGen.lowerArrayDecl`).
    var arrayDecl: String?
    // While lowering the methods of `Array`'s declaration, whose `self` is a parameter: no mutation writes it back.
    var immutableSelf = false
    // The declaration a concrete type's members, conformances and bindings are on, with its type arguments: a named
    // type's own, a generic application's template, an array's or a scalar's prelude declaration.
    func nominal(_ t: Type) -> (decl: String, args: [Type])? {
        switch t {
        case .named(let n, _): return (n, [])
        case .generic(let b, let a): return (b, a)
        case .array(let e): return arrayDecl.map { ($0, [e]) }
        default: return scalarDecl(t).map { ($0, []) }
        }
    }

    // Global declarations, by name.
    var structs: [String: StructDecl] = [:]
    var enums:   [String: EnumDecl]   = [:]
    var classes: [String: ClassDecl]  = [:]
    var actors:  [String: ActorDecl]  = [:]
    // Interfaces (M5 A1), in a store `resolve` can add to: a constrained existential (`any Iterator<Element = Int>`, task
    // 118.4.4) is an interface of its own, made where its type is first resolved.
    final class InterfaceStore {
        var decls: [String: InterfaceDecl] = [:]
        // Each constrained existential's interface, by name: the interface it fixes, and the types fixed, in order made.
        var constrained: [(name: String, base: String, fixed: [String: Type])] = []
    }
    let interfaceStore = InterfaceStore()
    var interfaces: [String: InterfaceDecl] {
        get { interfaceStore.decls }
        set { interfaceStore.decls = newValue }
    }

    // `static fun` members lowered to free functions (named `Type.method`, no `self`), collected
    // during declaration lowering and appended to the module's decls after the main pass.
    var pendingStaticFuncs: [NOIRDecl] = []

    // The operator functions each type declares (`static fun +(lhs: Vec, rhs: Vec) -> Vec`), by the type's name,
    // in declaration order: the operator, the signature, and the free function it lowers to.
    struct OperatorFunc {
        let op: String; let params: [Type]; let ret: Type; let symbol: String
        var whereClauses = WhereEnv()   // a conditional conformance's condition (task 118.4.3), over the type's parameters
    }
    var operatorFuncs: [String: [OperatorFunc]] = [:]
    // The compound assignment operator functions each type declares (`fun +=(rhs: Vec)`), by the type's name: the
    // operator, the right operand's type, and the method's name (`$addAssign`, `OperatorFunction`).
    struct CompoundFunc { let op: String; let param: Type; let method: String }
    var compoundFuncs: [String: [CompoundFunc]] = [:]
    // The defaults of static requirements a type inherits, by the type's name, each with the free function it lowers
    // to (`Vec.$ne`); and the function filling a static requirement where it is not `Type.requirement`
    // (`NOIRModule.staticWitnesses`).
    var inheritedStaticDefaults: [String: [(req: InterfaceMethod, symbol: String)]] = [:]
    var staticWitnesses: [String: String] = [:]
    var funcs:   [String: FnSig]      = [:]   // named functions + non-print builtins

    // Globals (module-private top-level `let`s), by name: the declarations, and each one's lowered form once
    // its initializer is checked. Initializers are checked before any function body, a global's first read
    // checking it first; `globalsInProgress` catches a global whose initializer reads itself.
    var globalDecls: [String: GlobalDecl] = [:]
    var loweredGlobals: [String: NOIRGlobal] = [:]
    var globalsInProgress: Set<String> = []
    // The span of the global initializer being checked when that initializer is a call: the one place
    // `Runtime.staticStorage` is legal.
    var staticStorageSite: Span? = nil

    // Computed properties (M5 A1), by owning type then property name. Drives member
    // read → getter-call and assignment → setter-call routing during body lowering.
    struct PropInfo { let type: Type; let hasSetter: Bool }
    var computedProps: [String: [String: PropInfo]] = [:]

    // Conformance facts (M5 A1.4), filled by checkConformances before body lowering.
    var conformsTo: [String: Set<String>] = [:]      // type name → interface names
    var conformanceList: [NOIRConformance] = []        // one per valid `T: I`
    var conformancePairs: Set<String> = []           // "T:I" seen, so witnesses aren't duplicated
    var inheritedDefaults: [String: [InterfaceMethod]] = [:]   // defaulted reqs a type inherits
    var interfaceBases: [String: [Conformance]] = [:]   // M5 A1.5: interface → direct base interfaces
    var compositeList: [NOIRComposite] = []               // M5 A1.5b: (type, any A & B) pairs boxed
    var compositePairs: Set<String> = []

    // M5 A3: `some I` opaque types. `allConformsTo` records every checked conformance
    // (including constraint-only interfaces, which have no witness) so `some I` can verify
    // its underlying conforms; `conformsTo` above stays witness-only for `any`. `opaqueUnderlyings`
    // maps an opaque owner (a `some`-returning function/method, or a `let`/`var: some I` binding)
    // to its single hidden concrete type, filled during lowering and read by codegen.
    var allConformsTo: [String: Set<String>] = [:]
    var opaqueUnderlyings: [String: Type] = [:]
    var opaqueBindingCounter = 0
    var taskCounter = 0              // names each `task` site's `Task` binding (`$taskN`)
    var selectCounter = 0            // names each `select` site's temporaries (`$selN`)
    var compoundCounter = 0          // names each compound assignment's temporaries (`$cN`)
    var forCounter = 0               // names each `for` loop's sequence and iterator (`$seqN`, `$itN`)

    // M5 5.2.1: the generic type parameters (`T`, `U`) in scope while resolving a generic
    // decl's signatures — a bare name here resolves to `.typeParam`, not an unknown type.
    var genericScope: Set<String> = []

    // Associated types (task 118): each type's bindings (`type Element = Int`), resolved once all types are known, by
    // the type's name then the associated type's; a generic type's mention its parameters, named in
    // `bindingGenerics` (`AssociatedTypes.binding` substitutes an application's arguments).
    var resolvedBindings: [String: [String: Type]] = [:]
    var bindingGenerics: [String: [String]] = [:]

    // The `where` clause of the generic declaration being resolved or lowered (task 118): a projection named by a
    // same-type constraint is its partner (`resolve`), and a conformance constraint adds to a projection's bounds
    // (`AssociatedTypes.bounds`).
    struct WhereEnv {
        // Each carries the constraint as written, for diagnostics after its types are substituted.
        struct SameType { let lhs: Type; let rhs: Type; var written = "" }
        struct Bound { let type: Type; let interfaces: [String]; var written = "" }
        var sameTypes: [SameType] = []
        var bounds: [Bound] = []
        var isEmpty: Bool { sameTypes.isEmpty && bounds.isEmpty }
        // A member's clause inside its type's: both hold there.
        func merged(_ other: WhereEnv) -> WhereEnv {
            WhereEnv(sameTypes: sameTypes + other.sameTypes, bounds: bounds + other.bounds)
        }
    }
    var whereEnv = WhereEnv()
    // Each generic type's `where` clause (task 118), resolved with its parameters in scope: discharged where a value of
    // it is constructed (`GenericInference.inferredTypeArgs`), and in force inside its members.
    var typeWhere: [String: WhereEnv] = [:]
    // Each interface's constraints on its associated types (`type Iter: Iterator where Iter.Element == Element`, task
    // 118.4.2), over `Self`: conformers' bindings meet them, and a projection through a bound follows them.
    var interfaceConstraints: [String: WhereEnv] = [:]
    // Conditional conformances (`extension Box: Equatable where T: Equatable`, task 118.4.3), by the type then the
    // interface (and each interface it refines): the condition over the type's parameters.
    var conditionalConformances: [String: [String: WhereEnv]] = [:]

    // A type parameter's interfaces: its declared bounds, and a `where` clause's in scope (`where T: Equatable`).
    func paramBounds(_ n: String) -> [String] {
        (genericBounds[n] ?? []) + whereEnv.bounds.filter { $0.type == .typeParam(n) }.flatMap(\.interfaces)
    }
    // The interface whose default body is being lowered, and what stands for `Self` there (the interface, `Self` as a
    // type parameter, or a conformer): its body names the interface's associated types bare, as its requirements do,
    // and may write `Self` (task 118).
    var defaultContext: (interface: String, selfType: Type)? = nil

    // Lexical scope stack for locals/params (name → type + mutability).
    private var scopes: [[String: Local]] = []
    private struct Local {
        let type: Type
        let isMutable: Bool
        var fieldIsMutable: Bool? = nil   // a bare name for a field of `self`: that field's mutability
    }

    // Declared return type of the body being lowered — the contextual type for a
    // `return .case(...)` leading-dot construction (M4.10).
    var currentReturnType: Type = .void
    var loopDepth = 0   // >0 inside a `while` body; gates `break`/`continue`

    // Value-type method calls, recorded during lowering with their receiver's
    // mutability; checked against inferred mutating-ness after the mutation pass (M4.11).
    struct CallSite { let callee: String; let receiverMutable: Bool; let span: Span }
    var methodCallSites: [CallSite] = []

    // `visibility`/`declFile` carry the module-visibility facts (task 100.1.2): a `private`
    // function is reachable only from the file that declares it. Prelude and builtin entries keep
    // the `.internal` default, so a cross-file check never fires on them.
    struct FnSig {
        let params: [Type]; let ret: Type; var generics: [GenericParam] = []
        var whereClauses = WhereEnv()   // its `where` clause, resolved; discharged at each call (task 118)
        var visibility: Visibility = .internal
        var declFile: String = ""
        var isExternal: Bool = false   // imported from a dependency's `.nmi`; reached by external linkage
    }

    // Names of functions imported from a dependency (registered from `externalDecls`); codegen emits a
    // declaration for these, not a definition.
    var externalFuncNames: Set<String> = []

    // Signatures of imported *generic* functions (task 100.4.3.4): codegen emits a call through the
    // erased witness-passing ABI to the producer's compiled-once symbol.
    var externalGenericSigs: [String: ExternalGenericSig] = [:]

    // Per-file import scope (tasks 100.2.3.1/100.2.3.2). Imports are file-scoped: an imported (external)
    // symbol is bare-visible only in a file that imports its origin module (directly or via a re-export).
    // `fileVisibleModules[file]` = the module paths a file may reference bare; `fileQualifiers[file][q]` =
    // the modules a qualifier `q` (a module leaf or `as`-alias) addresses in that file, for qualified
    // access `q.name`; `moduleFuncs[modulePath]` / `moduleTypes[modulePath]` = the function / type names a
    // module exports. Imported declarations arrive pre-encoded as `origin@name` (their own tables are
    // therefore collision-free); `resolveExternal` maps a user reference to that key.
    var fileVisibleModules: [String: Set<String>] = [:]
    var fileQualifiers: [String: [String: Set<String>]] = [:]
    var moduleFuncs: [String: Set<String>] = [:]
    var moduleTypes: [String: Set<String>] = [:]

    // M5 5.2.2: the bounds of each generic type parameter in scope (`T` → its interfaces),
    // so a requirement call on a `.typeParam` receiver dispatches through the right witness.
    var genericBounds: [String: [String]] = [:]

    // M5 5.3.2: the `shared` type parameters in scope (`<shared T>`), so a shared `T`
    // used inside the body counts as shareable when passed to another `shared` bound.
    var sharedParams: Set<String> = []

    // Whether a written generic type's `shared` parameters are checked as it resolves. On while a
    // declaration lowers, where `sharedParams` is that declaration's; off while another decl's shape is
    // briefly in scope (construction inference), and during signature collection, which lowering repeats.
    var checksSharedArgs = false

    // M5 5.3.2: the structural share-analysis predicate over the program's types,
    // built once after global collection; discharges `<shared T>` bounds at call sites.
    private var shareChecker = Shareability(lookup: { _ in nil })

    // Imported methods inferred mutating in their producing module, keyed `origin@Type.method` (task
    // 100.4.3.5.2). Sourced from deps' `.nmi` (`InterfaceFunc.isMutating`); drives the caller
    // mutable-receiver check for an imported mutating value method and rides to the self-ABI via NOIR.
    var externalMutatingMethods: Set<String> = []

    public init(_ program: Program, externalDecls: [TopDecl] = [], subsetFuncs: Set<String> = [],
                fileVisibleModules: [String: Set<String>] = [:],
                fileQualifiers: [String: [String: Set<String>]] = [:],
                moduleFuncs: [String: Set<String>] = [:],
                moduleTypes: [String: Set<String>] = [:],
                externalMutatingMethods: Set<String> = [],
                gcRecordLevel: Int = 0, gcPlan: Int = 0, runtimeTier: Bool = false, builtinTier: Bool = false) {
        self.program = program
        self.gcRecordLevel = gcRecordLevel
        self.gcPlan = gcPlan
        self.runtimeTier = runtimeTier
        self.builtinTier = builtinTier
        self.externalDecls = externalDecls
        self.subsetFuncs = subsetFuncs
        self.fileVisibleModules = fileVisibleModules
        self.fileQualifiers = fileQualifiers
        self.moduleFuncs = moduleFuncs
        self.moduleTypes = moduleTypes
        self.externalMutatingMethods = externalMutatingMethods
    }

    public mutating func check() -> SemaResult {
        collectGlobals()
        buildShareChecker()
        InterfaceModel.validateInterfaceGraph(self)
        InterfaceModel.checkConformances(&self)
        InterfaceModel.registerImportedDefaults(&self)
        var decls: [NOIRDecl] = []
        // Globals first: function bodies read them, and a global's initializer may read another.
        for decl in program.decls {
            if case .globalDecl(let g) = decl { NOIRGen.lowerGlobal(&self, g.name) }
        }
        for decl in program.decls {
            // Interfaces are abstract: validate them, but emit no IR (conformance in a
            // later slice generates the concrete witnesses that carry the defaults).
            if case .interfaceDecl(let declared) = decl {
                // As registered: its requirements name its associated types `Self.Name` (task 118).
                let i = interfaces[declared.name] ?? declared
                InterfaceModel.checkInterface(&self, i)
                decls += InterfaceModel.lowerExportedDefaults(&self, i)
                continue
            }
            // Generic *types* lower to one uniform C shape — a `T` field is held boxed
            // (`void*`), sized/copied at construction where the concrete `T` is known; no
            // value witness (M5 5.2.3). Generic *functions* are witness-passed (5.2.2).
            checksSharedArgs = true
            defer { checksSharedArgs = false }
            if case .structDecl(let d) = decl, let scalar = scalarDecls[d.name] {
                NOIRGen.lowerScalarDecl(&self, d, scalar)
                continue
            }
            if case .structDecl(let d) = decl, d.name == arrayDecl {
                NOIRGen.lowerArrayDecl(&self, d)
                continue
            }
            if isGenericType(decl) { decls.append(NOIRGen.lowerGenericDecl(&self, decl)); continue }
            if case .funcDecl(let f) = decl, OperatorFunction.isOperator(f.name) { continue }
            decls.append(NOIRGen.lowerDecl(&self, decl))
        }
        // Imported (external) types are lowered for their layout — codegen needs the aggregate shape to
        // construct values and access fields. Imported functions are not lowered; they are external
        // declarations resolved at link (task 100.4.2). An imported type's **methods** are lowered for
        // resolution (they are in `structs`/`classes`, so `x.m()` type-checks) but their bodies live in
        // the producer, so they are stripped before lowering here — codegen must emit no definition for
        // them; a call links to the producer's symbol instead (task 100.4.3.5).
        for decl in externalDecls {
            if case .structDecl(let d) = decl, scalarDecls[d.name] != nil || d.name == arrayDecl { continue }   // these lay out nothing
            switch decl {
            case .structDecl, .enumDecl, .classDecl:
                let d = strippingMethodBodies(decl)
                // An imported *generic* type lowers through the same generic path as an own-module one
                // (task 100.4.3.1), so the consumer monomorphizes its layout locally from the interface.
                if isGenericType(d) { decls.append(NOIRGen.lowerGenericDecl(&self, d)) }
                else { decls.append(NOIRGen.lowerDecl(&self, d)) }
            case .actorDecl:
                decls.append(NOIRGen.lowerDecl(&self, decl))
            default: break
            }
        }
        // `static fun` members lowered as free functions, emitted alongside the type decls.
        decls.append(contentsOf: pendingStaticFuncs)

        // M4.11: infer method mutating-ness, validate `let`-field / `self` writes,
        // annotate the IR, then check that mutating value-type calls have a mutable receiver.
        var module0 = NOIRModule(decls: decls, interfaces: InterfaceModel.buildIRInterfaces(self),
                               conformances: conformanceList, composites: compositeList,
                               opaqueUnderlyings: opaqueUnderlyings,
                               externalMutatingMethods: externalMutatingMethods,
                               staticWitnesses: staticWitnesses)
        module0.scalarConformers = Dictionary(uniqueKeysWithValues: scalarDecls.map { ($0.value.specializationKey, $0.key) })
        if let arrayDecl { module0.scalarConformers["Array"] = arrayDecl }
        for (name, types) in resolvedBindings {
            module0.associatedBindings[name] = NOIRBindings(generics: bindingGenerics[name] ?? [], types: types)
        }
        for (name, i) in interfaces where !i.associatedTypes.isEmpty {
            module0.associatedTypeBounds[name] = Dictionary(uniqueKeysWithValues: i.associatedTypes.map { ($0.name, $0.bounds.map(\.name)) })
        }
        let mutation = analyzeMutation(module0, into: diags)
        // A mutating value method needs a `var` receiver — whether its mutating-ness was inferred in this
        // module or imported across a boundary (task 100.4.3.5.2; the imported set is keyed the same
        // `origin@Type.method` as the call site).
        for site in methodCallSites
            where (mutation.mutating.contains(site.callee) || externalMutatingMethods.contains(site.callee))
                  && !site.receiverMutable {
            diags.error("cannot call mutating method on an immutable value — the receiver must be a 'var', a 'var' field or an element of one", at: site.span)
        }
        checkRuntimeSubset(mutation.module, designated: subsetFuncs, into: diags)
        return SemaResult(module: mutation.module, diagnostics: diags, externalFuncNames: externalFuncNames,
                          externalGenericSigs: externalGenericSigs)
    }

    // MARK: - Global collection

    // A copy of an imported type decl with its instance methods **and computed properties** removed, for
    // the layout-only lowering of an external type (task 100.4.3.5). Both stay in the registration tables
    // (methods in `structs`/`classes`, computed properties in `computedProps`, from the original decl) so
    // `x.m()` / `x.p` resolve, but their bodies live in the producer — the consumer emits no accessor or
    // method definition; a call links to the producer's symbol instead (task 100.4.3.5.4).
    private func strippingMethodBodies(_ decl: TopDecl) -> TopDecl {
        switch decl {
        case .structDecl(let s):
            return .structDecl(StructDecl(name: s.name, generics: s.generics, fields: s.fields,
                                          properties: [], methods: [], conformances: s.conformances,
                                          typeBindings: s.typeBindings, whereClauses: s.whereClauses, visibility: s.visibility, span: s.span))
        case .classDecl(let c):
            return .classDecl(ClassDecl(name: c.name, generics: c.generics, fields: c.fields,
                                        properties: [], methods: [], conformances: c.conformances,
                                        typeBindings: c.typeBindings, whereClauses: c.whereClauses, visibility: c.visibility, span: c.span))
        case .enumDecl(let e):
            return .enumDecl(EnumDecl(name: e.name, generics: e.generics, cases: e.cases,
                                      properties: [], methods: [], conformances: e.conformances,
                                      typeBindings: e.typeBindings, whereClauses: e.whereClauses, visibility: e.visibility, span: e.span))
        default:
            return decl
        }
    }

    // A declaration's `where` clause, resolved with its type parameters and bounds in scope (task 118). A same-type
    // constraint relates a projection to a type (its partner); one that relates no projection is reported, as is an
    // unknown interface in a conformance constraint, when `reporting` (once, where the body is lowered).
    func resolveWhere(_ clauses: [WhereClause], reporting: Bool) -> WhereEnv {
        var env = WhereEnv()
        for c in clauses {
            switch c {
            case .sameType(let l, let r, let span):
                let lt = resolve(l), rt = resolve(r)
                let written = "\(l.written) == \(r.written)"
                if case .projection = lt {
                    env.sameTypes.append(.init(lhs: lt, rhs: rt, written: written))
                } else if case .projection = rt {
                    env.sameTypes.append(.init(lhs: rt, rhs: lt, written: written))
                } else if reporting, lt != .error, rt != .error {
                    diags.error("a 'where' clause's '==' relates an associated type ('T.Name') to a type; '\(lt)' and '\(rt)' are neither", at: span)
                }
            case .conformance(let t, let bounds, let span):
                for b in bounds where interfaces[b.name] == nil && reporting {
                    diags.error("unknown interface '\(b.name)' in a 'where' clause", at: b.span)
                }
                let resolved = resolve(t)
                switch resolved {
                case .projection, .typeParam:   // an associated type, or a type parameter (`where T: Equatable`)
                    env.bounds.append(.init(type: resolved, interfaces: bounds.map(\.name).filter { interfaces[$0] != nil },
                                            written: "\(t.written): " + bounds.map(\.name).joined(separator: " & ")))
                default:
                    if reporting, resolved != .error {
                        diags.error("a 'where' clause's ':' constrains a type parameter or an associated type ('T.Name'), not '\(resolved)'", at: span)
                    }
                }
            }
        }
        return env
    }

    // A projection a same-type constraint in scope names is its partner (task 118).
    func whereApplied(_ t: Type) -> Type {
        guard case .projection = t else { return t }
        var out = t
        for _ in 0..<8 {   // a chain of constraints; a cycle stops here
            if let same = whereEnv.sameTypes.first(where: { $0.lhs == out }) { out = same.rhs; continue }
            // An interface's own constraint, through a bound (task 118.4.2).
            if let implied = AssociatedTypes.impliedSameType(self, out) { out = implied; continue }
            break
        }
        return out
    }

    // Associated types (task 118), once every type and interface is registered: each interface's requirements name
    // its associated types `Self.Name` (`AssociatedTypes.qualifyingAssociatedNames`), and each type's bindings are
    // resolved with its type parameters in scope.
    private mutating func registerAssociatedTypes() {
        for name in interfaces.keys.sorted() {
            let names = Set(AssociatedTypes.declared(self, name).map(\.name))
            if let i = interfaces[name] { interfaces[name] = AssociatedTypes.qualifyingAssociatedNames(i, names) }
        }
        // A constraint as its interface writes it, its names bare (registration wrote them `Self.Name`).
        func asWritten(_ r: TypeRef) -> String {
            r.qualifier == "Self" ? ([r.name] + r.members).joined(separator: ".") : r.written
        }
        for name in interfaces.keys.sorted() {
            var env = WhereEnv()
            for a in interfaces[name]?.associatedTypes ?? [] {
                for c in a.whereClauses {
                    switch c {
                    case .sameType(let l, let r, let span):
                        let lt = resolve(l, selfAs: .selfType), rt = resolve(r, selfAs: .selfType)
                        let written = "\(asWritten(l)) == \(asWritten(r))"
                        if case .projection = lt { env.sameTypes.append(.init(lhs: lt, rhs: rt, written: written)) }
                        else if case .projection = rt { env.sameTypes.append(.init(lhs: rt, rhs: lt, written: written)) }
                        else if lt != .error, rt != .error {
                            diags.error("an associated type's 'where' clause relates its interface's associated types; '\(lt)' and '\(rt)' are neither", at: span)
                        }
                    case .conformance(let t, let bounds, let span):
                        let rt = resolve(t, selfAs: .selfType)
                        for b in bounds where interfaces[b.name] == nil { diags.error("unknown interface '\(b.name)' in a 'where' clause", at: b.span) }
                        if case .projection = rt {
                            env.bounds.append(.init(type: rt, interfaces: bounds.map(\.name).filter { interfaces[$0] != nil },
                                                    written: "\(asWritten(t)): " + bounds.map(\.name).joined(separator: " & ")))
                        } else if rt != .error {
                            diags.error("an associated type's 'where' clause constrains its interface's associated types, not '\(rt)'", at: span)
                        }
                    }
                }
            }
            if !env.isEmpty { interfaceConstraints[name] = env }
        }
        for decl in program.decls + externalDecls {
            let (name, generics, bindings): (String, [GenericParam], [TypeBinding])
            switch decl {
            case .structDecl(let d): (name, generics, bindings) = (d.name, d.generics, d.typeBindings)
            case .enumDecl(let d):   (name, generics, bindings) = (d.name, d.generics, d.typeBindings)
            case .classDecl(let d):  (name, generics, bindings) = (d.name, d.generics, d.typeBindings)
            default: continue
            }
            guard !bindings.isEmpty else { continue }
            let saved = genericScope; genericScope = Set(generics.map(\.name))
            defer { genericScope = saved }
            var resolved: [String: Type] = [:]
            for b in bindings {
                if resolved[b.name] != nil {
                    diags.error("type '\(name)' binds associated type '\(b.name)' twice", at: b.span)
                    continue
                }
                resolved[b.name] = resolve(b.type)
            }
            resolvedBindings[name] = resolved
            if !generics.isEmpty { bindingGenerics[name] = generics.map(\.name) }
        }
        for decl in program.decls + externalDecls {
            let (name, generics, clauses): (String, [GenericParam], [WhereClause])
            switch decl {
            case .structDecl(let d): (name, generics, clauses) = (d.name, d.generics, d.whereClauses)
            case .enumDecl(let d):   (name, generics, clauses) = (d.name, d.generics, d.whereClauses)
            case .classDecl(let d):  (name, generics, clauses) = (d.name, d.generics, d.whereClauses)
            default: continue
            }
            guard !clauses.isEmpty else { continue }
            let saved = (genericScope, genericBounds)
            genericScope = Set(generics.map(\.name))
            genericBounds = Dictionary(generics.map { ($0.name, $0.bounds.map(\.name)) }, uniquingKeysWith: { a, _ in a })
            typeWhere[name] = resolveWhere(clauses, reporting: false)
            (genericScope, genericBounds) = saved
        }
    }

    private mutating func collectGlobals() {
        // Phase 1 — register every type name. A module is one namespace with no declaration
        // order (task 100.1): a function signature may name a type declared later, or in another
        // file, so all type names must be known before any signature is resolved.
        for decl in program.decls {
            if case .structDecl(let d) = decl, let scalar = Sema.scalarNames[d.name] {
                if builtinTier { scalarDecls[d.name] = scalar }
                else { diags.error("'\(d.name)' is a builtin type; a struct cannot take its name", at: d.span) }
            }
            if case .structDecl(let d) = decl, d.name == "Array" {
                if builtinTier { arrayDecl = d.name }
                else { diags.error("'Array' is a builtin type; a struct cannot take its name", at: d.span) }
            }
            switch decl {
            case .structDecl(let s): structs[s.name] = s
            case .enumDecl(let e):   enums[e.name]   = e
            case .classDecl(let c):  classes[c.name] = c
            case .actorDecl(let a):  actors[a.name]  = a
            case .interfaceDecl(let i): interfaces[i.name] = i; interfaceBases[i.name] = i.refines
            case .globalDecl(let g): globalDecls[g.name] = g
            case .funcDecl, .extensionDecl:
                break   // functions in phase 2 below; extensions merged before Sema (M4.12)
            }
        }
        // Imported (external) type declarations register their names/layouts identically — a consumer
        // uses an imported type by value, so it needs the layout, not a symbol.
        for decl in externalDecls {
            if case .structDecl(let d) = decl, let bare = ExternalName.decode(d.name)?.name, let scalar = Sema.scalarNames[bare] {
                scalarDecls[d.name] = scalar
            }
            if case .structDecl(let d) = decl, ExternalName.decode(d.name)?.name == "Array" { arrayDecl = d.name }
            switch decl {
            case .structDecl(let s): structs[s.name] = s
            case .enumDecl(let e):   enums[e.name]   = e
            case .classDecl(let c):  classes[c.name] = c
            case .actorDecl(let a):  actors[a.name]  = a
            case .interfaceDecl(let i):
                // An interface keeps its bare name across modules: this module's own one of the same name gives way to
                // the imported one, which the imported types conform to.
                if let own = interfaces[i.name], own.origin == nil {
                    diags.error("interface '\(i.name)' is already declared by the imported module '\(i.origin ?? "?")'; interface names are shared across modules", at: own.span)
                }
                interfaces[i.name] = i; interfaceBases[i.name] = i.refines
            default: break
            }
        }
        registerAssociatedTypes()
        // Phase 2 — resolve function signatures against the now-complete type table.
        for decl in program.decls {
            guard case .funcDecl(let f) = decl else { continue }
            if OperatorFunction.isOperator(f.name) {
                diags.error("operator function '\(f.name)' must be declared in a type or an extension of one", at: f.span)
                continue
            }
            let saved = (genericScope, genericBounds, whereEnv)
            genericScope = Set(f.generics.map(\.name))
            genericBounds = Dictionary(f.generics.map { ($0.name, $0.bounds.map(\.name)) }, uniquingKeysWith: { a, _ in a })
            whereEnv = resolveWhere(f.whereClauses, reporting: false)
            var sig = FnSig(params: f.params.map { resolve($0.type) },
                            ret: resolve(f.returnType, opaqueOwner: "fn:\(f.name)"),
                            generics: f.generics,
                            visibility: f.visibility, declFile: f.span.file)
            sig.whereClauses = whereEnv
            funcs[f.name] = sig
            (genericScope, genericBounds, whereEnv) = saved
        }
        // Imported (external) functions: register the signature so calls resolve, and mark them
        // external so codegen emits a declaration rather than a definition (linked from the dependency).
        for decl in externalDecls {
            guard case .funcDecl(let f) = decl else { continue }
            let saved = genericScope; genericScope = Set(f.generics.map(\.name))
            let extParams = f.params.map { resolve($0.type) }
            let extRet = resolve(f.returnType, opaqueOwner: "fn:\(f.name)")
            funcs[f.name] = FnSig(params: extParams, ret: extRet,
                                  generics: f.generics,
                                  visibility: f.visibility, declFile: f.span.file, isExternal: true)
            externalFuncNames.insert(f.name)
            if !f.generics.isEmpty {
                externalGenericSigs[f.name] = ExternalGenericSig(
                    generics: f.generics.map(\.name),
                    bounds: f.generics.map { $0.bounds.map(\.name) },
                    params: extParams, ret: extRet)
            }
            genericScope = saved
        }
        // Imported **generic-type methods** (task 100.4.3.5.3.2): a method on an imported generic type is
        // the producer's erased copy (100.4.3.5.3.1), called through the witness ABI like an imported
        // generic function. Register its erased signature, keyed by the method call symbol, so the
        // call-site lowering (100.4.3.5.3.3) routes to the erased symbol with the receiver's type-arg VWTs
        // instead of a (nonexistent) monomorphized specialization. Hidden type parameters are the owning
        // type's then the method's own; `self` is the leading value parameter, a `.generic` buffer.
        // A non-generic type's methods with type parameters of their own are compiled once there too, `self` concrete.
        func registerGenericMethods(_ typeName: String, _ typeGenerics: [GenericParam], _ methods: [FuncDecl],
                                    kind: NamedKind = .struct_) {
            for m in methods where !m.isStatic && (!typeGenerics.isEmpty || !m.generics.isEmpty) {
                let gens = typeGenerics + m.generics
                let saved = genericScope; genericScope = Set(gens.map(\.name))
                let selfType = typeGenerics.isEmpty ? Type.named(typeName, kind)
                                                    : Type.generic(base: typeName, args: typeGenerics.map { .typeParam($0.name) })
                let params = [selfType] + m.params.map { resolve($0.type) }
                let ret = resolve(m.returnType, opaqueOwner: "fn:\(typeName).\(m.name)")
                let sym = "m:\(typeName):\(m.name)"
                externalGenericSigs[sym] = ExternalGenericSig(
                    generics: gens.map(\.name), bounds: gens.map { $0.bounds.map(\.name) },
                    params: params, ret: ret)
                externalFuncNames.insert(sym)
                genericScope = saved
            }
        }
        // Imported **computed properties on a generic type** (task 100.4.3.8): an accessor is a method, so
        // the producer compiles it erased too (`Box<T>.p.get`/`.set`), and the consumer must route `x.p` /
        // `x.p = v` through the erased witness ABI rather than a (nonexistent) monomorphized accessor. Register
        // each accessor's erased sig under its method key — `self` the leading `.generic` value param, the
        // getter returning the property type, the setter taking the new value and returning void.
        func registerGenericAccessors(_ typeName: String, _ typeGenerics: [GenericParam], _ properties: [ComputedProperty]) {
            guard !typeGenerics.isEmpty else { return }
            let saved = genericScope; genericScope = Set(typeGenerics.map(\.name)); defer { genericScope = saved }
            let selfType = Type.generic(base: typeName, args: typeGenerics.map { .typeParam($0.name) })
            let gens = typeGenerics.map(\.name), bounds = typeGenerics.map { $0.bounds.map(\.name) }
            for p in properties {
                let propType = resolve(p.type)
                let getSym = "m:\(typeName):\(p.name).get"
                externalGenericSigs[getSym] = ExternalGenericSig(generics: gens, bounds: bounds, params: [selfType], ret: propType)
                externalFuncNames.insert(getSym)
                if p.setter != nil {
                    let setSym = "m:\(typeName):\(p.name).set"
                    externalGenericSigs[setSym] = ExternalGenericSig(generics: gens, bounds: bounds, params: [selfType, propType], ret: .void)
                    externalFuncNames.insert(setSym)
                }
            }
        }
        // Imported `Array` methods: the producer's free functions generic over the element, the array first
        // (`NOIRGen.lowerArrayDecl`), a conditional conformance's condition among the element's bounds.
        func registerArrayMethods(_ d: StructDecl) {
            guard let t = d.generics.first else { return }
            let saved = genericScope; genericScope = [t.name]; defer { genericScope = saved }
            for m in d.methods where !m.isStatic && m.generics.isEmpty {
                let condition = m.whereClauses.flatMap { c -> [String] in
                    guard case .conformance(let ty, let bounds, _) = c, ty.name == t.name, ty.genericArgs == nil else { return [] }
                    return bounds.map(\.name)
                }
                let sym = NOIRGen.arrayMethodSymbol(d.name, m.name)
                externalGenericSigs[sym] = ExternalGenericSig(
                    generics: [t.name], bounds: [t.bounds.map(\.name) + condition],
                    params: [.array(.typeParam(t.name))] + m.params.map { resolve($0.type) }, ret: resolve(m.returnType))
                externalFuncNames.insert(sym)
            }
        }
        for decl in externalDecls {
            switch decl {
            case .structDecl(let s) where s.name == arrayDecl: registerArrayMethods(s)
            case .structDecl(let s): registerGenericMethods(s.name, s.generics, s.methods); registerGenericAccessors(s.name, s.generics, s.properties)
            case .classDecl(let c):  registerGenericMethods(c.name, c.generics, c.methods, kind: .class_); registerGenericAccessors(c.name, c.generics, c.properties)
            case .enumDecl(let e):   registerGenericMethods(e.name, e.generics, e.methods, kind: .enum_); registerGenericAccessors(e.name, e.generics, e.properties)
            default: break
            }
        }
        // Imported **static methods** (task 100.4.3.5.4 non-generic / 100.4.3.8 generic): a `static fun` is
        // free-function-shaped — the producer emits it as a free function `Type.method`. Register the
        // consumer's view under the same `Type.method` key (the type name is already origin-encoded, so the
        // key is `origin@Type.method`). A static method on a **non-generic** type links by symbol via the
        // external-function path. A static method on a **generic** type is the producer's erased generic
        // free function (parameterized by the owning type's params); register its erased sig in
        // `externalGenericSigs` so a `Type<Args>.method(…)` call routes through `emitErasedExternalCall`
        // with the instantiation's VWTs. (A static method with its *own* type params rides task 170.)
        func registerStaticMethods(_ typeName: String, _ typeGenerics: [GenericParam], _ methods: [FuncDecl]) {
            for m in methods where m.isStatic && !OperatorFunction.isOperator(m.name) {
                let key = "\(typeName).\(m.name)"
                // The type's parameters, then the method's own.
                let gens = typeGenerics + m.generics
                let saved = genericScope
                if !gens.isEmpty { genericScope = Set(gens.map(\.name)) }
                let params = m.params.map { resolve($0.type) }
                let ret = resolve(m.returnType)
                genericScope = saved
                funcs[key] = FnSig(params: params, ret: ret, generics: gens,
                                   visibility: .public, declFile: m.span.file, isExternal: true)
                externalFuncNames.insert(key)
                if !gens.isEmpty {
                    externalGenericSigs[key] = ExternalGenericSig(
                        generics: gens.map(\.name), bounds: gens.map { $0.bounds.map(\.name) },
                        params: params, ret: ret)
                }
            }
        }
        for decl in externalDecls {
            switch decl {
            case .structDecl(let s): registerStaticMethods(s.name, s.generics, s.methods)
            case .classDecl(let c):  registerStaticMethods(c.name, c.generics, c.methods)
            case .enumDecl(let e):   registerStaticMethods(e.name, e.generics, e.methods)
            default: break
            }
        }
        // Operator functions: the module's own are checked; an imported type's were checked where it is declared.
        for decl in program.decls {
            switch decl {
            case .structDecl(let s): registerOperatorFuncs(s.name, s.generics, s.methods, checked: true)
            case .enumDecl(let e):   registerOperatorFuncs(e.name, e.generics, e.methods, checked: true)
            case .classDecl(let c):  registerOperatorFuncs(c.name, c.generics, c.methods, checked: true)
            default: break
            }
        }
        for decl in externalDecls {
            switch decl {
            case .structDecl(let s): registerOperatorFuncs(s.name, s.generics, s.methods, checked: false)
            case .enumDecl(let e):   registerOperatorFuncs(e.name, e.generics, e.methods, checked: false)
            case .classDecl(let c):  registerOperatorFuncs(c.name, c.generics, c.methods, checked: false)
            default: break
            }
        }
        // Computed-property tables need the type dicts above populated first (a property
        // type may name any user type), so register them in a second pass.
        for decl in program.decls + externalDecls {
            switch decl {
            case .structDecl(let s): NOIRGen.registerProps(&self, s.name, s.properties, generics: s.generics)
            case .enumDecl(let e):   NOIRGen.registerProps(&self, e.name, e.properties, generics: e.generics)
            case .classDecl(let c):  NOIRGen.registerProps(&self, c.name, c.properties, generics: c.generics)
            default: break
            }
        }
        // Prototype builtins (print is special-cased in checkCall — it is variadic-ish).
        // `concat` is a Nomu function (core.nomu) over `StringBase.allocHeap` (task 121.1.4); no builtin proto.
        funcs["sleep"]    = FnSig(params: [.int], ret: .int)
    }

    // Record a type's operator functions. Checked, each must be `static` with no type parameters of its own, take
    // one parameter for a prefix operator and two for the others, take the type itself as one of them, return
    // `Bool` when it is a comparison, and differ from the type's others of the same operator in its parameter types.
    // A compound assignment's is an instance function of one parameter instead, returning nothing.
    private mutating func registerOperatorFuncs(_ typeName: String, _ typeGenerics: [GenericParam], _ methods: [FuncDecl],
                                                checked: Bool) {
        let symbols = OperatorFunction.symbols(typeName, methods)
        let saved = genericScope; genericScope = Set(typeGenerics.map(\.name)); defer { genericScope = saved }
        let shown = ExternalName.decode(typeName)?.name ?? typeName
        for (m, symbol) in zip(methods, symbols) where OperatorFunction.isOperator(m.name) {
            // A compound one still under its spelling did not take its method name: it is static, or takes the
            // wrong number of parameters.
            if OperatorFunction.isCompound(m.name) {
                if !checked { continue }
                if m.isStatic {
                    diags.error("operator function '\(m.name)' must not be 'static': it assigns to its left operand, 'self'", at: m.span)
                } else {
                    diags.error("operator function '\(m.name)' takes one parameter, its right operand, not \(m.params.count)", at: m.span)
                }
                continue
            }
            if checked {
                if !m.isStatic {
                    diags.error("operator function '\(m.name)' must be 'static'", at: m.span)
                    continue
                }
                if !m.generics.isEmpty {
                    diags.error("operator function '\(m.name)' cannot have type parameters of its own", at: m.span)
                    continue
                }
            }
            guard let symbol else {
                if checked {
                    let takes = m.name == "-" ? "one parameter (negation) or two"
                        : OperatorFunction.word(m.name, arity: 1) != nil ? "one parameter" : "two parameters"
                    diags.error("operator function '\(m.name)' takes \(takes), not \(m.params.count)", at: m.span)
                }
                continue
            }
            let params = m.params.map { resolve($0.type) }
            let ret = resolve(m.returnType)
            if checked {
                let ownsType = params.contains { p in
                    switch p {
                    case .named(let n, _), .generic(let n, _): return n == typeName
                    case .array: return typeName == arrayDecl
                    default: return scalarDecls[typeName] == p   // a scalar's declaration: the scalar
                    }
                }
                if !ownsType {
                    diags.error("operator function '\(m.name)' declared on '\(shown)' must take '\(shown)' as a parameter", at: m.span)
                    continue
                }
                if OperatorFunction.comparisons.contains(m.name), ret != .bool, ret != .error {
                    diags.error("comparison operator function '\(m.name)' must return 'Bool', not '\(ret)'", at: m.span)
                    continue
                }
                if operatorFuncs[typeName, default: []].contains(where: { $0.op == m.name && $0.params == params }) {
                    let sig = params.map(\.description).joined(separator: ", ")
                    diags.error("operator function '\(m.name)' with parameters (\(sig)) is already declared on '\(shown)'", at: m.span)
                    continue
                }
            }
            var entry = OperatorFunc(op: m.name, params: params, ret: ret, symbol: symbol)
            if !m.whereClauses.isEmpty {
                let savedBounds = genericBounds
                for g in typeGenerics { genericBounds[g.name] = g.bounds.map(\.name) }
                entry.whereClauses = resolveWhere(m.whereClauses, reporting: false)
                genericBounds = savedBounds
            }
            operatorFuncs[typeName, default: []].append(entry)
            // An imported type's operator function is defined where the type is, so a call links to that symbol, as a
            // static method's does; on a generic type, through the compiled-once copy.
            if !checked {
                funcs[symbol] = FnSig(params: params, ret: ret, generics: typeGenerics, visibility: .public,
                                      declFile: m.span.file, isExternal: true)
                externalFuncNames.insert(symbol)
                if !typeGenerics.isEmpty {
                    externalGenericSigs[symbol] = ExternalGenericSig(
                        generics: typeGenerics.map(\.name), bounds: typeGenerics.map { $0.bounds.map(\.name) },
                        params: params, ret: ret)
                }
            }
        }
        // Compound operator functions, named by now (`$addAssign`): each returns nothing, has no type parameters of
        // its own, and differs from the type's others of the same operator in its parameter's type.
        for m in methods {
            guard let op = OperatorFunction.compoundOperator(ofMethod: m.name) else { continue }
            let param = resolve(m.params[0].type)
            if checked {
                if !m.generics.isEmpty {
                    diags.error("operator function '\(op)' cannot have type parameters of its own", at: m.span)
                    continue
                }
                let ret = resolve(m.returnType)
                if ret != .void, ret != .error {
                    diags.error("operator function '\(op)' returns nothing, not '\(ret)': it assigns to 'self'", at: m.span)
                    continue
                }
                if compoundFuncs[typeName, default: []].contains(where: { $0.op == op && $0.param == param }) {
                    diags.error("operator function '\(op)' with parameter '\(param)' is already declared on '\(shown)'", at: m.span)
                    continue
                }
            }
            compoundFuncs[typeName, default: []].append(CompoundFunc(op: op, param: param, method: m.name))
        }
    }

    // MARK: - Share analysis (M5 5.3.2)

    // Build the structural share-analysis predicate over every declared type. Field
    // types are resolved under each decl's own generic scope so a `T` field becomes
    // `.typeParam("T")` for the conditional-conformance substitution to work.
    private mutating func buildShareChecker() {
        var table: [String: Shareability.Decl] = [:]
        for (n, s) in structs where scalarDecls[n] == nil {
            table[n] = Shareability.Decl(fields: resolveFields(s.fields, params: s.generics),
                                         isClass: false, params: s.generics.map(\.name))
        }
        for (n, c) in classes {
            table[n] = Shareability.Decl(fields: resolveFields(c.fields, params: c.generics),
                                         isClass: true, params: c.generics.map(\.name))
        }
        for (n, e) in enums {
            let caseFields = e.cases.flatMap { $0.fields }
            table[n] = Shareability.Decl(fields: resolveFields(caseFields, params: e.generics),
                                         isClass: false, params: e.generics.map(\.name))
        }
        shareChecker = Shareability(lookup: { table[$0] })
    }

    private mutating func resolveFields(_ fields: [VarField], params: [GenericParam]) -> [(type: Type, isMutable: Bool)] {
        let saved = genericScope
        genericScope = saved.union(params.map(\.name))
        defer { genericScope = saved }
        return fields.map { (type: resolve($0.type), isMutable: $0.isMutable) }
    }

    // A type is shareable if it can cross a task boundary. A bare `.typeParam` is
    // shareable only when its parameter is declared `<shared T>` and thus in scope here.
    func isShareable(_ t: Type) -> Bool {
        if case .typeParam(let p) = t { return sharedParams.contains(p) }
        // A shared parameter nested in the type (`Option<T>`) counts as shareable, as a bare one does.
        return shareChecker.isShareable(sharedParams.isEmpty ? t : substitute(t, Dictionary(uniqueKeysWithValues: sharedParams.map { ($0, Type.int) })))
    }

    // MARK: - Type resolution (syntax → semantics)

    // `selfAs` gives the type `Self` resolves to (M5 A2): the abstract `.selfType` while
    // laying out an interface's requirements, the conformer's concrete type while matching
    // conformance. nil (the default) means `Self` is illegal here — it is contextual to
    // interface requirements (interfaces.md §4.4).
    // `opaqueOwner`, when set, is the identity key for a `some I` type at this position
    // (per-function/binding identity, M5 A3). nil means `some` is illegal here (only return
    // types and let/var bindings supply an owner).
    func resolve(_ ref: TypeRef?, selfAs: Type? = nil, opaqueOwner: String? = nil) -> Type {
        guard let ref else { return .void }
        // Module-qualified type `util.Point` (task 100.2.3.2): resolve the qualifier + name to the type's
        // per-origin identity, then resolve that identity as the concrete type.
        // `Builtin.Int64` and the other machine types under the prelude's scalars: the scalars themselves.
        if ref.qualifier == "Builtin" {
            guard builtinTier else {
                // A written type resolves again wherever its declaration is read, so each is reported once.
                let message = "'Builtin.\(ref.name)' is a machine type under a scalar; only the standard library names one"
                if !diags.diagnostics.contains(where: { $0.message == message && $0.span == ref.span }) {
                    diags.error(message, at: ref.span)
                }
                return .error
            }
            if let t = Sema.builtinTypes[ref.name] { return t }
            diags.error("unknown builtin type 'Builtin.\(ref.name)'", at: ref.span)
            return .error
        }
        // A projection through associated types (task 118): `T.Element` on a type parameter, `Self.Element` in an
        // interface requirement (its bare names are written so at registration), each further name projecting again.
        if selfAs == nil, let t = AssociatedTypes.resolveInDefault(self, ref) { return t }
        if let q = ref.qualifier, q == "Self" || genericScope.contains(q) {
            var t: Type
            if q == "Self" {
                guard let base = selfAs ?? defaultContext?.selfType ?? (genericScope.contains("Self") ? .typeParam("Self") : nil) else {
                    diags.error("'Self' can only be used in an interface requirement", at: ref.span)
                    return .error
                }
                t = base
            } else {
                t = .typeParam(q)
            }
            for name in [ref.name] + ref.members { t = whereApplied(AssociatedTypes.project(self, t, name, at: ref.span)) }
            return t
        }
        if let q = ref.qualifier {
            switch resolveExternal(ref.name, qualifier: q, kind: .type, at: ref.span) {
            case .notExternal: diags.error("'\(q)' is not an imported module in this file", at: ref.span); return .error
            case .error: return .error
            case .key(let k): return resolve(TypeRef(name: k, genericArgs: ref.genericArgs, span: ref.span),
                                             selfAs: selfAs, opaqueOwner: opaqueOwner)
            }
        }
        if let ifaces = ref.existentialOf {   // `any I` / `any A & B` (M5 A1.4/A1.5b)
            if let fixed = ref.existentialFixed {   // `any I<A = T>` (task 118.4.4)
                return TypeResolution.resolveConstrainedExistential(self, ifaces[0], fixed, at: ref.span)
            }
            return TypeResolution.resolveExistential(self, ifaces, at: ref.span)
        }
        if let ifaces = ref.opaqueOf {        // `some I` / `some A & B` (M5 A3)
            return TypeResolution.resolveOpaque(self, ifaces, owner: opaqueOwner, at: ref.span)
        }
        if let args = ref.genericArgs {       // `Box<Int>` — an applied generic type (M5 5.2.1)
            // An imported generic type is written by its bare name here (`Box<Int>`), but it is
            // registered under its per-origin identity (`origin@Box`), as the non-generic bare-name
            // path below resolves. Rewrite the base to that identity first so the instantiation keys
            // the right decl (and later origin-decodes at the call site), matching how structs and
            // enums both carry their origin through monomorphization.
            var base = ref.name
            if genericArity(base) == nil, base != "Array", base != "Ptr",
               case .key(let k) = resolveExternal(base, qualifier: nil, kind: .type, at: ref.span) {
                base = k
            }
            return TypeResolution.resolveGeneric(self, base, args: args, selfAs: selfAs, at: ref.span)
        }
        if genericScope.contains(ref.name) {  // a generic type parameter `T` in scope (M5 5.2.1)
            return .typeParam(ref.name)
        }
        if let fn = ref.fn {
            return .function(params: fn.params.map { resolve($0, selfAs: selfAs) }, ret: resolve(fn.ret, selfAs: selfAs))
        }
        if ref.name == "Self" {
            if let selfAs { return selfAs }
            if let ctx = defaultContext { return ctx.selfType }
            diags.error("'Self' can only be used in an interface requirement", at: ref.span)
            return .error
        }
        switch ref.name {
        case "Int":    return .int
        case "UInt8":  return .uint8
        case "UInt64": return .uint64
        case "Double": return .double
        case "Bool":   return .bool
        // `String` is a Nomu struct (core.nomu) wrapping the internal `StringBase` primitive — the 16-byte
        // bit-stealing shaped value (task 121). The name resolves to the struct via the normal same-module
        // path (below); `StringBase` names the primitive, for the stdlib wrapper's one field.
        case "StringBase": return .stringBase
        case "RawPtr": return .rawPtr    // task 125 — untyped unmanaged address
        case "Void":   return .void
        default:
            // A scalar's declaration, by the name an imported declaration gives it (`origin@Bool`), is the scalar.
            if let scalar = scalarDecls[ref.name] { return scalar }
            if ref.name == "Array" || ref.name == arrayDecl {
                // A signature is resolved where it is registered and again where its body is lowered.
                AssociatedTypes.report(self, "generic type 'Array' expects 1 type argument, got 0", at: ref.span)
                return .error
            }
            // A bare name that resolves to an imported type → its per-origin identity, resolved
            // concretely (task 100.2.3.2). `notExternal` = same-module type or builtin — fall through.
            switch resolveExternal(ref.name, qualifier: nil, kind: .type, at: ref.span) {
            case .error: return .error
            case .key(let k): return resolve(TypeRef(name: k, genericArgs: ref.genericArgs, span: ref.span),
                                             selfAs: selfAs, opaqueOwner: opaqueOwner)
            case .notExternal: break
            }
            if let k = kindOf(ref.name) {
                // A bare interface name isn't a usable type — `any I` / `some I` (later
                // slices) make the erasure explicit (interfaces.md §4.4).
                if k == .interface_ {
                    diags.error("interface type '\(ref.name)' must be written as 'any \(ref.name)' or 'some \(ref.name)'", at: ref.span)
                    return .error
                }
                if let (vis, file) = typeVisibility(ref.name) {
                    checkVisible(ref.name, vis, declaredIn: file, at: ref.span)
                }
                return .named(ref.name, k)
            }
            diags.error("unknown type '\(ref.name)'", at: ref.span)
            return .error
        }
    }

    // A bare name that is not a same-module symbol may be an imported one: resolve it to its per-origin
    // identity (task 100.2.3.2). Probes type then function so the right kind's diagnostics fire (a type
    // takes precedence — `Point(...)` is construction), without a spurious wrong-kind error.
    func externalKeyForBare(_ name: String, at span: Span) -> ExternalResolution {
        let inScope = fileVisibleModules[span.file] ?? []
        if inScope.contains(where: { moduleTypes[$0]?.contains(name) == true }) {
            return resolveExternal(name, qualifier: nil, kind: .type, at: span)
        }
        return resolveExternal(name, qualifier: nil, kind: .function, at: span)
    }

    // Task 100.1.2 — module visibility. A `private` symbol is reachable only from the file that
    // declares it; a reference from any other file is an error. `internal` (the default) is
    // module-wide, so it never trips here. (`package`/`public` tiers arrive with task 100.2.)
    func checkVisible(_ name: String, _ visibility: Visibility, declaredIn declFile: String, at span: Span) {
        if visibility == .private, declFile != span.file {
            diags.error("'\(name)' is private to its file and is not visible here", at: span)
        }
    }

    // The kind of symbol a use site expects, so a name is resolved against the right export table.
    enum ExternalKind { case function, type }
    // The outcome of resolving a (possibly qualified) reference to a symbol's per-origin identity.
    enum ExternalResolution { case notExternal, error, key(String) }

    // Task 100.2.3.1/100.2.3.2 — resolve a user reference to an imported symbol's per-origin identity
    // (`origin@name`), applying per-file import scoping and collision rules. Bare: exactly one in-scope
    // module must export it (zero and it is same-module/builtin → `notExternal`, or external-but-not-
    // imported → error; two or more → ambiguous, qualify). Qualified `q.name`: `q` must be a module
    // qualifier in this file addressing exactly one module exporting `name`. Only real user files carry a
    // scope; synthetic (interface-reconstructed) and prelude spans have none and never resolve external.
    func resolveExternal(_ name: String, qualifier q: String?, kind: ExternalKind, at span: Span) -> ExternalResolution {
        let exports = (kind == .function) ? moduleFuncs : moduleTypes
        if let q = q {
            guard let mods = fileQualifiers[span.file]?[q] else { return .notExternal }
            let exporters = mods.filter { exports[$0]?.contains(name) == true }.sorted()
            if exporters.isEmpty {
                diags.error("module '\(q)' has no \(kind == .function ? "function" : "type") '\(name)'", at: span); return .error
            }
            if exporters.count > 1 {
                diags.error("'\(name)' via '\(q)' is exported by more than one re-exported module (\(exporters.map { "pkg/\($0)" }.joined(separator: ", ")))", at: span); return .error
            }
            return .key(ExternalName.encode(origin: exporters[0], name: name))
        }
        guard let inScope = fileVisibleModules[span.file] else { return .notExternal }
        let exporters = inScope.filter { exports[$0]?.contains(name) == true }.sorted()
        if exporters.count == 1 { return .key(ExternalName.encode(origin: exporters[0], name: name)) }
        if exporters.count > 1 {
            let hint = exporters[0].split(separator: "/").last.map(String.init) ?? exporters[0]
            diags.error("'\(name)' is exported by more than one imported module (\(exporters.map { "pkg/\($0)" }.joined(separator: ", "))) — qualify it (e.g. \(hint).\(name))", at: span)
            return .error
        }
        if let owner = exports.first(where: { $0.value.contains(name) })?.key {
            diags.error("'\(name)' is defined in module 'pkg/\(owner)' but not imported in this file", at: span)
            return .error
        }
        return .notExternal
    }

    // The `enums` key a construction base names: the bare name for a local enum, else the per-origin key of
    // an imported external enum (e.g. `std/prelude`'s `Option`/`Result`, via the implicit `import std`). Nil when
    // the name is not a known enum. Quiet (no diagnostics), so a construction path may probe and fall through.
    func enumNameForConstruction(_ typeName: String, at span: Span) -> String? {
        if enums[typeName] != nil { return typeName }
        if let k = externalTypeKey(typeName, at: span), enums[k] != nil { return k }
        return nil
    }

    // The canonical name of the surface `String` type at a site (task 174.2.3). While `String` is a local
    // decl (`std/prelude` compiling its own `String`) it is the bare name; in a module that imports it it is
    // the defining module's per-origin key (`nomu/std/prelude@String`). The compiler-synthesized
    // string-literal sites (`NOIRGen.wrapString`/`stringType`) route through here so a literal's `String`
    // identity matches the external package's, exactly as `enumNameForConstruction` does for an imported
    // `Option`/`Result`.
    func stringTypeName(at span: Span) -> String {
        if structs["String"] != nil { return "String" }
        return externalTypeKey("String", at: span) ?? "String"
    }
    func stringType(at span: Span) -> Type { .named(stringTypeName(at: span), .struct_) }

    // Whether `t` is the surface `String` — the bare name, or its imported external identity (`origin@String`)
    // (task 174.2.3). Used by the `print`/unwrap path, which must recognize an external `String`
    // the same as the historical bare one.
    func isStringType(_ t: Type) -> Bool {
        if case .named(let n, .struct_) = t { return n == "String" || ExternalName.decode(n)?.name == "String" }
        return false
    }

    // The per-origin key (`origin@name`) of a bare type name that resolves to exactly one in-scope external
    // module's type (an explicit import, or the implicit `import std`), or nil. Quiet — unlike
    // `resolveExternal` it emits no diagnostics, so a construction path may probe it and fall through.
    func externalTypeKey(_ name: String, at span: Span) -> String? {
        guard let inScope = fileVisibleModules[span.file] else { return nil }
        let exporters = inScope.filter { moduleTypes[$0]?.contains(name) == true }
        guard exporters.count == 1, let origin = exporters.first else { return nil }
        return ExternalName.encode(origin: origin, name: name)
    }

    // The declared visibility and origin file of a user type, or nil for a builtin / unknown name.
    // `Runtime.x` names a runtime intrinsic in the runtime tier, unless a type declared in this module or
    // imported into this file is itself called `Runtime`. Outside the tier `Runtime` is an ordinary name, so
    // naming it without a declaration reads as any undefined name does.
    func isRuntimeNamespace(_ name: String, at span: Span) -> Bool {
        guard runtimeTier, name == "Runtime", typeVisibility(name) == nil else { return false }
        let inScope = fileVisibleModules[span.file] ?? []
        return !inScope.contains { moduleTypes[$0]?.contains(name) == true }
    }

    func typeVisibility(_ name: String) -> (Visibility, String)? {
        if let d = structs[name] { return (d.visibility, d.span.file) }
        if let d = enums[name]   { return (d.visibility, d.span.file) }
        if let d = classes[name] { return (d.visibility, d.span.file) }
        if let d = actors[name]  { return (d.visibility, d.span.file) }
        if let d = interfaces[name] { return (d.visibility, d.span.file) }
        return nil
    }

    // The number of type parameters of a declared type, or nil if it isn't generic (M5 5.2.1).
    func genericArity(_ name: String) -> Int? {
        let n = structs[name]?.generics.count ?? enums[name]?.generics.count ?? classes[name]?.generics.count ?? 0
        return n > 0 ? n : nil
    }

    // The interface(s) an existential/composition ranges over; empty for other types.
    func existentialInterfaces(_ type: Type) -> [String] {
        switch type {
        case .existential(let i): return [i]
        case .composition(let is_): return is_
        default: return []
        }
    }

    // Is `name` a property member reachable by bare name through `self`? A property
    // requirement when `self` is an interface (default body), or a computed property on a
    // concrete receiver. Stored fields are bound by name already, so they aren't here (M5).
    func bareMemberOfSelf(_ selfTy: Type, _ name: String) -> Bool {
        switch selfTy {
        case .named(let iface, .interface_): return aggregatedProperties(iface).contains { $0.name == name }
        case .named(let tn, _):              return computedProps[tn]?[name] != nil
        default:                             return false
        }
    }

    // A type held as a managed `p1` at runtime — a class/actor instance, or an Array (a pointer to its buffer) —
    // so `addrOf` (task 150 rung 2) can take its raw address. Structs/enums are held inline.
    func isReferenceType(_ t: Type) -> Bool {
        switch t {
        case .named(_, .class_), .named(_, .actor_), .array: return true
        default: return false
        }
    }

    func kindOf(_ name: String) -> NamedKind? {
        if structs[name] != nil { return .struct_ }
        if enums[name]   != nil { return .enum_ }
        if classes[name] != nil { return .class_ }
        if actors[name]  != nil { return .actor_ }
        if interfaces[name] != nil { return .interface_ }
        return nil
    }

    // The stored fields (label + resolved type, declaration order) of a constructible named type —
    // a struct, class, or actor. Used to thread the expected field type into each constructor
    // argument (so a literal adopts a `UInt8`/`Double` field) and to reject a mismatch cleanly.
    func constructorFields(_ name: String) -> [(label: String, type: Type)]? {
        if let s = structs[name] { return s.fields.map { ($0.name, resolve($0.type)) } }
        if let c = classes[name] { return c.fields.map { ($0.name, resolve($0.type)) } }
        if let a = actors[name]  { return a.fields.map { ($0.name, resolve($0.type)) } }
        return nil
    }

    // The declared instance method `name` on a struct/enum/class, if any (T3). Static members are
    // excluded — they are called on the type, never on a value.
    func methodDecl(_ typeName: String, _ kind: NamedKind, _ name: String) -> FuncDecl? {
        typeMethods(typeName, kind)?.first { $0.name == name && !$0.isStatic }
    }

    // The declared `static fun name` on a struct/enum/class, if any — the type-associated form.
    func staticMethodDecl(_ typeName: String, _ kind: NamedKind, _ name: String) -> FuncDecl? {
        typeMethods(typeName, kind)?.first { $0.name == name && $0.isStatic }
    }

    private func typeMethods(_ typeName: String, _ kind: NamedKind) -> [FuncDecl]? {
        switch kind {
        case .struct_: return structs[typeName]?.methods
        case .enum_:   return enums[typeName]?.methods
        case .class_:  return classes[typeName]?.methods
        case .actor_, .interface_:  return nil
        }
    }

    // MARK: - Generic decls (M5 5.2.1)

    func isGenericType(_ decl: TopDecl) -> Bool {
        switch decl {
        case .structDecl(let s): return !s.generics.isEmpty
        case .enumDecl(let e):   return !e.generics.isEmpty
        case .classDecl(let c):  return !c.generics.isEmpty
        default: return false
        }
    }

    // A method requirement (or default) named `name` reachable from an interface,
    // including inherited requirements (aggregated over the refinement graph).
    func interfaceMethod(_ typeName: String, _ name: String) -> InterfaceMethod? {
        aggregatedMethods(typeName).first { $0.name == name }
    }

    // MARK: - Refinement graph (M5 A1.5)

    // Base interfaces reachable from `iface` (transitive), cycle-guarded.
    func transitiveBases(_ iface: String) -> [String] {
        var result: [String] = []
        var seen: Set<String> = [iface]
        var stack = (interfaceBases[iface] ?? []).map(\.name)
        while let b = stack.popLast() {
            guard !seen.contains(b) else { continue }
            seen.insert(b)
            result.append(b)
            stack.append(contentsOf: (interfaceBases[b] ?? []).map(\.name))
        }
        return result
    }

    private func methodKey(_ m: InterfaceMethod) -> String {
        m.name + "(" + m.params.map { resolve($0.type, selfAs: .selfType).description }.joined(separator: ",") + ")"
    }

    // MARK: - `Self`-requirement / constraint-only analysis (M5 A2)

    // Does this type reference mention `Self` (directly or nested in a function type)?
    private func mentionsSelf(_ ref: TypeRef?) -> Bool {
        guard let ref else { return false }
        if ref.name == "Self" { return true }
        if let fn = ref.fn { return fn.params.contains(where: mentionsSelf) || mentionsSelf(fn.ret) }
        return false
    }

    // `Self` used covariantly is safe to erase behind `any I` (it only *produces* a Self, handed
    // back as another box); used contravariantly/invariantly it is not (M5 5.6, interfaces.md §4.4).
    // Conservative rule: covariant = a bare `-> Self` method return, or a `{ get }`-only `Self`
    // property. Non-covariant = `Self` in a parameter, a `{ get set }` `Self` property, or `Self`
    // nested inside a function type (either side — the full variance calculus is deferred).
    private func isBareSelf(_ ref: TypeRef?) -> Bool { ref?.name == "Self" && ref?.fn == nil }

    // Does an interface's *own* requirements use `Self` in a non-covariant position?
    private func ownHasNonCovariantSelf(_ iface: String) -> Bool {
        guard let d = interfaces[iface] else { return false }
        for m in d.methods {
            if m.params.contains(where: { mentionsSelf($0.type) }) { return true }        // parameter
            if mentionsSelf(m.returnType) && !isBareSelf(m.returnType) { return true }     // nested in return
        }
        for p in d.properties where mentionsSelf(p.type) {
            if !isBareSelf(p.type) || p.isSettable { return true }                         // nested, or get set
        }
        return false
    }

    // Constraint-only after 5.6: has a non-covariant `Self` (own or inherited) — usable as a
    // generic bound / `some I` but rejected as `any I`, and it emits no witness table. A
    // covariant-only `Self` interface (or one with no `Self`) is existential-legal: it *does*
    // emit a witness, with each `-> Self` requirement erased to `-> any I` at the box boundary.
    // Refinement propagates the property (`B: A` is constraint-only if `A` is).
    func hasNonCovariantSelf(_ iface: String) -> Bool {
        ownHasNonCovariantSelf(iface) || transitiveBases(iface).contains { ownHasNonCovariantSelf($0) }
    }

    // A static requirement (`static fun`) has no receiver, so it can't be dispatched through an
    // erased `any I` value — the interface is constraint-only, like a non-covariant `Self`.
    func hasStaticRequirement(_ iface: String) -> Bool {
        let own = { (n: String) in self.interfaces[n]?.methods.contains(where: \.isStatic) ?? false }
        return own(iface) || transitiveBases(iface).contains(where: own)
    }

    // An interface usable as a generic bound / `some I` but not `any I` (M5 5.6): a non-covariant
    // `Self`, or a static requirement.
    func isConstraintOnly(_ iface: String) -> Bool {
        hasNonCovariantSelf(iface) || hasStaticRequirement(iface) || hasAssociatedTypes(iface)
    }

    // An interface that declares or inherits an associated type (task 118). It is constraint-only in the first cut:
    // `any I` would need the associated type fixed (`any Sequence<…>`, 118.4).
    func hasAssociatedTypes(_ iface: String) -> Bool {
        !AssociatedTypes.declared(self, iface).isEmpty
    }

    // The full method-requirement set of `iface` = its own plus every inherited one,
    // deduplicated by signature; each carries its resolved default (§4.3).
    func aggregatedMethods(_ iface: String) -> [InterfaceMethod] {
        let all = [iface] + transitiveBases(iface)
        var order: [String] = []
        var rep: [String: InterfaceMethod] = [:]
        var defaults: [String: [(String, Block)]] = [:]   // key → [(declaring interface, default body)]
        for ifn in all {
            for m in interfaces[ifn]?.methods ?? [] {
                let key = methodKey(m)
                if rep[key] == nil { rep[key] = m; order.append(key) }
                if let body = m.defaultBody { defaults[key, default: []].append((ifn, body)) }
            }
        }
        return order.map { key in
            let m = rep[key]!
            return InterfaceMethod(name: m.name, params: m.params, returnType: m.returnType,
                                   defaultBody: resolveDefault(defaults[key] ?? []), isStatic: m.isStatic, span: m.span)
        }
    }

    // Most-specific default wins; incomparable sibling defaults cancel → mandatory (nil).
    private func resolveDefault(_ candidates: [(String, Block)]) -> Block? {
        guard candidates.count != 1 else { return candidates[0].1 }
        guard !candidates.isEmpty else { return nil }
        // A candidate dominates if it refines (or equals) every other candidate's interface.
        let dominators = candidates.filter { x in
            candidates.allSatisfy { y in x.0 == y.0 || transitiveBases(x.0).contains(y.0) }
        }
        return dominators.count == 1 ? dominators[0].1 : nil
    }

    func aggregatedProperties(_ iface: String) -> [InterfacePropertyReq] {
        let all = [iface] + transitiveBases(iface)
        var order: [String] = []
        var byName: [String: InterfacePropertyReq] = [:]
        for ifn in all {
            for p in interfaces[ifn]?.properties ?? [] {
                if let existing = byName[p.name] {
                    // A settable requirement anywhere makes the aggregated one settable.
                    byName[p.name] = InterfacePropertyReq(name: p.name, type: p.type,
                                                          isSettable: existing.isSettable || p.isSettable, span: p.span)
                } else {
                    byName[p.name] = p
                    order.append(p.name)
                }
            }
        }
        return order.map { byName[$0]! }
    }

    // A call to a generic function (M5 5.2.2): infer each type parameter from the arguments,
    // check every inferred type satisfies the parameter's bounds (a witness must exist), and
    // record the inferred type arguments so codegen can pass the witnesses.
    // Unify a (possibly type-parameter) parameter type against a concrete argument type,
    // binding type parameters in `subst` (M5 5.2.2). Shallow — enough for `T` and concrete
    // params; nested generic arguments extend this in a later slice.
    mutating func unify(param: Type, arg: Type, into subst: inout [String: Type], at span: Span) {
        switch param {
        case .typeParam(let t):
            if let existing = subst[t] {
                if existing != arg && existing != .error && arg != .error {
                    diags.error("conflicting types inferred for '\(t)': '\(existing)' and '\(arg)'", at: span)
                }
            } else {
                subst[t] = arg
            }
        // Structural cases: recurse so a `T` nested in a closure (`(T) -> U`) or an applied
        // generic (`Option<T>`) is inferred from the argument's shape (M5 5.2.3).
        case .function(let pp, let pr):
            guard case .function(let ap, let ar) = arg, pp.count == ap.count else { return mismatch(param, arg, at: span) }
            for (p, a) in zip(pp, ap) { unify(param: p, arg: a, into: &subst, at: span) }
            unify(param: pr, arg: ar, into: &subst, at: span)
        case .generic(let pb, let pargs):
            guard case .generic(let ab, let aargs) = arg, pb == ab, pargs.count == aargs.count else { return mismatch(param, arg, at: span) }
            for (p, a) in zip(pargs, aargs) { unify(param: p, arg: a, into: &subst, at: span) }
        case .array(let pe):
            guard case .array(let ae) = arg else { return mismatch(param, arg, at: span) }
            unify(param: pe, arg: ae, into: &subst, at: span)
        default:
            if param != arg { mismatch(param, arg, at: span) }
        }
    }
    private mutating func mismatch(_ param: Type, _ arg: Type, at span: Span) {
        if param != .error && arg != .error {
            diags.error("argument of type '\(arg)' does not match expected '\(param)'", at: span)
        }
    }
    // Substitute inferred type parameters into a type (M5 5.2.2).
    func substitute(_ t: Type, _ subst: [String: Type]) -> Type {
        switch t {
        case .typeParam(let n):        return subst[n] ?? t
        case .generic(let b, let a):   return .generic(base: b, args: a.map { substitute($0, subst) })
        case .array(let e):            return .array(substitute(e, subst))
        case .function(let p, let r):  return .function(params: p.map { substitute($0, subst) }, ret: substitute(r, subst))
        // A projection whose base became concrete is the conformer's binding (task 118).
        case .projection(let b, let n):
            let base = substitute(b, subst)
            if !base.mentionsTypeParameter, let bound = AssociatedTypes.binding(self, of: base, n) { return bound }
            return .projection(base: base, name: n)
        default:                        return t
        }
    }
    // MARK: - Generic types (M5 5.2.3)

    // A construction base that is a plain type name (`Type`) or a name carrying explicit type
    // arguments (`Type<Args>`, parsed as `.genericIdent`). The arguments are resolved in the
    // current generic scope so a `T` at the site binds to the enclosing function's parameter.
    // The registered identity of a type written `bare` in this file: its per-origin key (`origin@bare`) if
    // `bare` is an imported type, else `bare` unchanged (task 100.4.3.5.4 — static-method / member
    // resolution on an imported type). Non-diagnostic: a same-module type, a module qualifier, or an
    // ambiguous/unimported name all return `bare` so the caller's own resolution/diagnostics still apply.
    func importedTypeIdentity(_ bare: String, at span: Span) -> String {
        if kindOf(bare) != nil { return bare }
        guard let inScope = fileVisibleModules[span.file] else { return bare }
        let exporters = inScope.filter { moduleTypes[$0]?.contains(bare) == true }.sorted()
        return exporters.count == 1 ? ExternalName.encode(origin: exporters[0], name: bare) : bare
    }

    func typeNameAndArgs(_ e: Expr) -> (name: String, explicit: [Type]?)? {
        switch e {
        case .ident(let n, _):                   return (n, nil)
        case .genericIdent(let n, let refs, let span):
            let args = refs.map { resolve($0) }
            // `Box<Mut>(…)` and `Box<Mut>.make(…)` name the type here rather than through `resolve`.
            var base = n
            if genericArity(base) == nil, case .key(let k) = resolveExternal(base, qualifier: nil, kind: .type, at: span) {
                base = k
            }
            checkSharedTypeArgs(base, args, at: span)
            return (n, args)
        default:                                 return nil
        }
    }

    // A `shared` parameter's argument must be shareable (concurrency.md §5): `Channel<Mut>` with a mutable
    // class `Mut` is an error, as passing one to a `<shared T>` function is. Checked only while a
    // declaration lowers (`checksSharedArgs`), where `sharedParams` are that declaration's. A written type
    // resolves again wherever its declaration is read, so each is reported once.
    func checkSharedTypeArgs(_ base: String, _ args: [Type], at span: Span) {
        guard checksSharedArgs else { return }
        let params = structs[base]?.generics ?? enums[base]?.generics ?? classes[base]?.generics ?? []
        for (g, a) in zip(params, args) where g.isShared && a != .error && !isShareable(a) {
            let owner = ExternalName.decode(base)?.name ?? base
            let message = "type '\(a)' is not shareable, but type parameter '\(g.name)' of '\(owner)' is declared 'shared'"
            if !diags.diagnostics.contains(where: { $0.message == message && $0.span == span }) {
                diags.error(message, at: span)
            }
        }
    }
    // Build a NOIR call to a codegen intrinsic (`__rawAlloc` etc.); the result type is carried on the
    // node so codegen reads the element type from it (e.g. a typed load).
    func ptrIntrinsic(_ name: String, _ result: Type, _ args: [NOIRExpr], _ span: Span) -> NOIRExpr {
        let callee = NOIRExpr(type: .void, span: span, kind: .varRef(name))
        return NOIRExpr(type: result, span: span,
                        kind: .call(callee: callee, args: args.map { NOIRArg(label: nil, value: $0) }, typeArgs: []))
    }

    // MARK: - Scopes

    mutating func pushScope() { scopes.append([:]) }
    mutating func popScope()  { scopes.removeLast() }
    mutating func declare(_ name: String, _ type: Type, isMutable: Bool = false) {
        scopes[scopes.count - 1][name] = Local(type: type, isMutable: isMutable)
    }

    func lookup(_ name: String) -> Type? {
        for scope in scopes.reversed() {
            if let l = scope[name] {
                return l.type
            }
        }
        return nil
    }

    // Declare a field of `self`, seen in a body by its bare name. It reads as an immutable local; a write to it goes
    // through the mutation analysis, which checks the field's own mutability.
    mutating func declareField(_ name: String, _ type: Type, isMutable: Bool) {
        scopes[scopes.count - 1][name] = Local(type: type, isMutable: false, fieldIsMutable: isMutable)
    }

    // Whether `name` is an immutable local: a `let` binding or a parameter, not a field of `self`.
    func isImmutableLocal(_ name: String) -> Bool {
        for scope in scopes.reversed() { if let l = scope[name] { return l.fieldIsMutable == nil && !l.isMutable } }
        return false
    }

    // Whether `name` is a field of `self` read by its bare name.
    func isSelfField(_ name: String) -> Bool {
        for scope in scopes.reversed() { if let l = scope[name] { return l.fieldIsMutable != nil } }
        return false
    }

    // Whether `name` is a place a mutation can write through: a `var` local, or a `var` field of `self` by its bare
    // name.
    func lookupMutablePlace(_ name: String) -> Bool {
        for scope in scopes.reversed() { if let l = scope[name] { return l.fieldIsMutable ?? l.isMutable } }
        return false
    }
}

// The type names `resolve` maps to a builtin before looking for a declared type: a written `Void` is the builtin even
// though the prelude declares a `Void` struct, the result of a `task` whose call returns nothing.
public let builtinTypeNames: Set<String> = ["Int", "UInt8", "UInt64", "Double", "Bool", "StringBase", "RawPtr", "Void"]

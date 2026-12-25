import Foundation
import ast
import support
import parse
import noir
import sema
import interface
import midend
import ssair
import ssairgen
import ssairpasses
import facts
import LLVMBridge
import embedded
import planner
import settings

// One module's compilation (task 190, 190.4): everything `compile(_:options:timings:)` reads and writes. The
// compile knows nothing beyond this value: no plan, workspaces, manifests or other modules' sources. Each
// dependency arrives as artifacts on disk.
public struct CompileJob: Codable {
    public enum Product: String, Codable { case library, binary }

    // A module this one can see: a direct import, a module a direct import re-exports, or a module whose
    // types a visible signature names. Its artifacts are read from disk.
    public struct Dependency: Codable {
        // The module's canonical identity (its mangling origin), e.g. `["nomu", "std", "prelude"]`.
        public let origin: [String]
        public let interface: String
        // Its shipped generic templates. Every library writes one, empty when it ships none; nil when they are
        // not offered.
        public let bir: String?
        // Its package, compared with the job's for `package` visibility.
        public let packageKey: String
        public init(origin: [String], interface: String, bir: String?, packageKey: String) {
            self.origin = origin; self.interface = interface; self.bir = bir; self.packageKey = packageKey
        }
    }

    // One import of one file, resolved to the dependency it names. Explicit imports appear in source order;
    // an implicit one (the implicit `import std`) has `isImplicit` and comes first.
    public struct Import: Codable {
        public let root: ImportRoot
        public let path: [String]
        public let alias: String?
        public let isPublic: Bool
        public let isTest: Bool
        public let isImplicit: Bool
        public let target: [String]
        public init(root: ImportRoot, path: [String], alias: String?, isPublic: Bool, isTest: Bool,
                    isImplicit: Bool, target: [String]) {
            self.root = root; self.path = path; self.alias = alias; self.isPublic = isPublic
            self.isTest = isTest; self.isImplicit = isImplicit; self.target = target
        }

        // `root` is encoded as the root package's name, absent for `pkg/…`.
        private enum CodingKeys: String, CodingKey { case root, path, alias, isPublic, isTest, isImplicit, target }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let name = try c.decodeIfPresent(String.self, forKey: .root)
            root = name.map { .package_($0) } ?? .pkg
            path = try c.decode([String].self, forKey: .path)
            alias = try c.decodeIfPresent(String.self, forKey: .alias)
            isPublic = try c.decode(Bool.self, forKey: .isPublic)
            isTest = try c.decode(Bool.self, forKey: .isTest)
            isImplicit = try c.decode(Bool.self, forKey: .isImplicit)
            target = try c.decode([String].self, forKey: .target)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if case .package_(let name) = root { try c.encode(name, forKey: .root) }
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(alias, forKey: .alias)
            try c.encode(isPublic, forKey: .isPublic)
            try c.encode(isTest, forKey: .isTest)
            try c.encode(isImplicit, forKey: .isImplicit)
            try c.encode(target, forKey: .target)
        }
    }

    // Where the job writes. `debugStem` names the debug views (`.noir`, `.ssair`, `.ll`, a terminal `.nmi`)
    // for the build's entry module; nil for every other job. `warnings`, when set, receives the job's warnings
    // (written, empty or not, so the build cache keeps them with the object and a cached build prints them again);
    // nil prints them.
    public struct Outputs: Codable {
        public let object: String
        public let interface: String
        public let bir: String
        public let debugStem: String?
        public let warnings: String?
        public init(object: String, interface: String, bir: String, debugStem: String?, warnings: String? = nil) {
            self.object = object; self.interface = interface; self.bir = bir; self.debugStem = debugStem
            self.warnings = warnings
        }
    }

    public var origin: [String]
    public var files: [String]
    public var packageName: String
    public var packageKey: String
    // May carry `public` declarations (its package lists it as a product).
    public var isProduct: Bool
    public var imports: [String: [Import]]
    public var dependencies: [Dependency]
    public var product: Product
    // Publish the white-box interface: some module in the build `test import`s this one.
    public var whiteBox: Bool
    // A module of the language workspace's `runtime` package: its functions are the runtime subset by
    // membership, and emit bare and weak.
    public var runtimeSubsetByMembership: Bool
    public var outputs: Outputs
    // The path to report for a file in `files` whose reported path differs from it: a language-workspace
    // `<nomu>/…` file's on-disk copy (Driver, `LanguageSourceCopy`). Diagnostics and debug info use it; the job
    // still reads the file by its `files` path. Nil or missing entries report the path itself.
    public var reportedPaths: [String: String]?
    // The path debug info records for each file in `files` (`DebugPaths`): independent of where the sources and
    // the host cache live, so an object is the same bytes from any checkout. Missing entries record the
    // reported path.
    public var debugPaths: [String: String]?
    // The settings this job receives, by name, in canonical form (G12): values only, never config names.
    public var settings: [String: String] = [:]

    public init(origin: [String], files: [String], packageName: String, packageKey: String, isProduct: Bool,
                imports: [String: [Import]], dependencies: [Dependency], product: Product, whiteBox: Bool,
                runtimeSubsetByMembership: Bool, outputs: Outputs) {
        self.origin = origin; self.files = files; self.packageName = packageName; self.packageKey = packageKey
        self.isProduct = isProduct; self.imports = imports; self.dependencies = dependencies
        self.product = product; self.whiteBox = whiteBox
        self.runtimeSubsetByMembership = runtimeSubsetByMembership; self.outputs = outputs
    }
}

// A job file (D9): one job and the options it compiles under, as `nomu compile` reads it.
public struct JobFile: Codable {
    public var job: CompileJob
    public var options: EmitOptions
    public init(job: CompileJob, options: EmitOptions) { self.job = job; self.options = options }

    public func encoded() -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? e.encode(self)
    }
    public static func decode(_ data: Data) throws -> JobFile { try JSONDecoder().decode(JobFile.self, from: data) }
}

// The job's dependencies, loaded: interfaces, published results and template paths by origin key
// (`a/b/c`), and the views a module's checks need.
private struct LoadedDependencies {
    var interfaces: [String: ModuleInterface] = [:]
    var publishedResults: [String: [String: EscapeSummary]] = [:]
    var bir: [String: String] = [:]
    var packageKey: [String: String] = [:]

    init?(_ job: CompileJob) {
        for d in job.dependencies {
            let key = d.origin.joined(separator: "/")
            guard let text = try? String(contentsOfFile: d.interface, encoding: .utf8), let nmi = parseNMI(text) else {
                fputs("error: cannot read the interface of '\(key)' at '\(d.interface)'\n", stderr)
                return nil
            }
            interfaces[key] = nmi.abi
            publishedResults[key] = nmi.perf.escape
            packageKey[key] = d.packageKey
            if let b = d.bir {
                guard FileManager.default.fileExists(atPath: b) else {
                    fputs("error: missing the templates of '\(key)' at '\(b)'\n", stderr)
                    return nil
                }
                bir[key] = b
            }
        }
    }
}

// Compile one module. Returns false on a fatal diagnostic (reported on stderr).
public func compile(_ job: CompileJob, options: EmitOptions, timings: Timings) -> Bool {
    let originKey = job.origin.joined(separator: "/")
    guard let deps = LoadedDependencies(job) else { return false }

    // Parse the module's files (D8: each job parses its own module).
    let parseDiags = DiagnosticSink()
    var files: [SourceFile] = []
    for path in job.files {
        guard let text = readSource(path) else {
            fputs("error: cannot read '\(path)'\n", stderr); return false
        }
        let tokens = timings.measure("parse", "lex") { () -> [Token] in
            var lexer = Lexer(text, file: path, displayName: job.reportedPaths?[path], debugName: job.debugPaths?[path],
                              diagnostics: parseDiags)
            return lexer.tokenize()
        }
        timings.bytes += text.utf8.count
        timings.tokens += tokens.count
        let prog = timings.measure("parse", "parse") { () -> Program in
            var parser = Parser(tokens, diagnostics: parseDiags)
            return parser.parse()
        }
        files.append(SourceFile(path: path, decls: prog.decls, imports: prog.imports))
    }
    if parseDiags.hasErrors { fputs(parseDiags.render() + "\n", stderr); return false }

    // Each file's imports, paired with the job's resolution of them: the implicit ones first, then the
    // explicit ones in source order. A source import the job does not resolve is a build-system error.
    var resolved: [(decl: ImportDecl, imp: CompileJob.Import)] = []
    var importsByFile: [String: [(decl: ImportDecl, imp: CompileJob.Import)]] = [:]
    for i in files.indices {
        let f = files[i]
        let given = job.imports[f.path] ?? []
        let implicit = given.filter(\.isImplicit)
        let explicit = given.filter { !$0.isImplicit }
        guard explicit.count == f.imports.count,
              zip(explicit, f.imports).allSatisfy({ $0.path == $1.path && sameRoot($0.root, $1.root) }) else {
            fputs("error: the build's imports for '\(f.path)' do not match the file\n", stderr); return false
        }
        let firstMap = f.imports.first?.span.map
        var pairs = implicit.map { imp in
            (decl: ImportDecl(root: imp.root, path: imp.path, alias: imp.alias, isPublic: imp.isPublic,
                              isTest: imp.isTest, span: Span(startOffset: 0, endOffset: 0, map: firstMap)), imp: imp)
        }
        pairs += zip(f.imports, explicit).map { (decl: $0, imp: $1) }
        importsByFile[f.path] = pairs
        resolved += pairs
        files[i] = SourceFile(path: f.path, decls: f.decls, imports: pairs.map(\.decl))
    }

    var program = Program(decls: files.flatMap(\.decls), imports: files.flatMap(\.imports))
    // The pre-prelude, pre-merge surface — the `.bir` own-name set is taken from it.
    let ownSurface = program

    // MARK: Visibility over the loaded dependencies

    func target(of decl: ImportDecl) -> String? {
        resolved.first { $0.decl.span.startOffset == decl.span.startOffset && $0.decl.span.map === decl.span.map
                         && $0.decl.path == decl.path }?.imp.target.joined(separator: "/")
    }
    // A module plus everything it re-exports via `public import`, transitively. The unit of "what importing
    // this module brings into scope."
    func reexportClosure(of dep: String) -> [String] {
        var seen = Set<String>()
        var order: [String] = []
        func walk(_ k: String) {
            guard seen.insert(k).inserted else { return }
            order.append(k)
            for r in deps.interfaces[k]?.reexports ?? [] { walk(r.modulePath.joined(separator: "/")) }
        }
        walk(dep)
        return order
    }
    // Each direct dependency plus its re-export closure. Deterministic order.
    let direct: [String] = {
        var seen = Set<String>()
        return resolved.map { $0.imp.target.joined(separator: "/") }.filter { seen.insert($0).inserted }.sorted()
    }()
    let visible: [String] = {
        var seen = Set<String>()
        var order: [String] = []
        for d in direct { for k in reexportClosure(of: d) where seen.insert(k).inserted { order.append(k) } }
        return order
    }()
    // The modules reached through a `test import` (white-box). The build guarantees each is same-package.
    let testTargets = Set(resolved.filter(\.imp.isTest).map { $0.imp.target.joined(separator: "/") })
    // Specializing, or inlining imports (task 182), this module compiles the bodies its visible dependencies ship, and
    // those may reach modules it does not import (`main` imports `mid`, whose bodies call `base`). Each module's
    // templates and inlinable bodies, read once, and the modules reached beyond `visible`, in a stable order. A reached
    // module's surface loads origin-keyed, out of scope for this module's source, and its templates, recipes and results
    // load as a visible one's do.
    let specializes = MonoMode(rawValue: JobSettings(job.settings).choice("opt.mono"))! != .none
    let inlinesImports = JobSettings(job.settings).bool("opt.inline_imports") && JobSettings(job.settings).bool("opt.inline")
    var shippedBy: [String: [NOIRDecl]] = [:]
    var inlinableBy: [String: [NOIRDecl]] = [:]
    var reached: [String] = []
    if specializes || inlinesImports {
        var seen = Set(visible + [originKey])
        var work = visible
        while !work.isEmpty {
            let k = work.removeFirst()
            guard let path = deps.bir[k] else { continue }
            guard let text = try? String(contentsOfFile: path, encoding: .utf8), let file = parseBIRFile(text) else {
                fputs("error: cannot read the bodies of '\(k)' at '\(path)'\n", stderr)
                return false
            }
            let decls = (specializes ? file.decls : []) + (inlinesImports ? file.inlinable : [])
            if specializes { shippedBy[k] = file.decls }
            if inlinesImports { inlinableBy[k] = file.inlinable }
            for d in decls {
                for n in collectReferencedNames(d).sorted() {
                    guard let o = ExternalName.decode(n)?.origin, deps.interfaces[o] != nil, seen.insert(o).inserted
                    else { continue }
                    reached.append(o); work.append(o)
                }
            }
        }
    }
    let reachedSet = Set(reached)
    // The modules whose templates, recipes and results this module reads: the visible ones, then the reached ones.
    let reach = visible + reached
    // Whether this module admits a producer-`k` declaration of visibility `v` across the module boundary. A reached
    // module's exported declarations are admitted whatever the package, since only its own package's bodies name them.
    func admits(_ k: String, _ v: Visibility?) -> Bool {
        if reachedSet.contains(k) { return (v ?? .public) >= .package }
        switch v ?? .public {
        case .public:   return true
        case .package:  return deps.packageKey[k] == job.packageKey
        case .internal: return testTargets.contains(k)
        case .private:  return false
        }
    }
    func admitted(_ iface: ModuleInterface, producer k: String) -> ModuleInterface {
        var out = iface
        out.functions = iface.functions.filter { admits(k, $0.visibility) }
        out.types = iface.types.filter { admits(k, $0.visibility) }
        out.enums = iface.enums.filter { admits(k, $0.visibility) }
        out.interfaces = iface.interfaces.filter { admits(k, $0.visibility) }
        return out
    }
    // The templates the reached dependencies ship, visible ones first.
    func importedTemplates() -> [ImportedTemplate] {
        reach.flatMap { k in (shippedBy[k] ?? []).map { ImportedTemplate(origin: k, decl: $0) } }
    }
    // The small bodies the reached dependencies ship for inlining (task 182), visible ones first.
    func importedInlinable() -> [ImportedTemplate] {
        reach.flatMap { k in (inlinableBy[k] ?? []).map { ImportedTemplate(origin: k, decl: $0) } }
    }
    // The dictionary recipes the reached dependencies publish, named as this module names them.
    func dependencyRecipes() -> DictionaryRecipes? {
        var recipes: [String: DictionaryRecipe] = [:], layouts: [String: DictionaryLayout] = [:]
        for k in reach {
            guard let own = deps.interfaces[k]?.dictionaries?.qualified(origin: k) else { continue }
            for r in own.recipes { recipes[r.symbol] = r }
            for l in own.layouts { layouts[l.name] = l }
        }
        if recipes.isEmpty { return nil }
        return DictionaryRecipes(recipes: recipes.values.sorted { $0.symbol < $1.symbol },
                                 layouts: layouts.values.sorted { $0.name < $1.name })
    }
    // The dependency results module inference reads: each reached dependency's published results, keyed by
    // the call names this module uses for them.
    func dependencyResults() -> [String: EscapeSummary] {
        var out: [String: EscapeSummary] = [:]
        for k in reach {
            guard let published = deps.publishedResults[k] else { continue }
            out.merge(publishedResultsByCallName(published, origin: k)) { a, _ in a }
        }
        return out
    }
    let moduleFuncs: [String: Set<String>] = deps.interfaces.reduce(into: [:]) { m, e in
        m[e.key] = Set(admitted(e.value, producer: e.key).functions.map(\.name))
    }
    let moduleTypes: [String: Set<String>] = deps.interfaces.reduce(into: [:]) { m, e in
        let adm = admitted(e.value, producer: e.key)
        m[e.key] = Set(adm.types.map(\.name)).union(adm.enums.map(\.name))
    }
    // Per-file import scope: the modules a file may reference bare, its qualifier bindings, and any leaf-name
    // collisions (two imports sharing a qualifier in one file).
    var fileVisible: [String: Set<String>] = [:]
    var fileQualifiers: [String: [String: Set<String>]] = [:]
    var leafCollisions: [(file: String, leaf: String, span: Span)] = []
    for f in files {
        var vis = Set<String>()
        var quals: [String: Set<String>] = [:]
        var seenLeaf = Set<String>()
        for (decl, imp) in importsByFile[f.path] ?? [] {
            let closure = reexportClosure(of: imp.target.joined(separator: "/"))
            vis.formUnion(closure)
            let q = decl.leafName
            if !seenLeaf.insert(q).inserted { leafCollisions.append((f.path, q, decl.span)) }
            quals[q, default: []].formUnion(closure)
        }
        fileVisible[f.path] = vis
        fileQualifiers[f.path] = quals
    }
    // The external declarations of the reached modules, each rewritten to its per-origin identity
    // (`origin@name`), plus the types (only) a visible signature names from a module it does not import, so
    // values of them type-check while the names stay out of scope.
    func externals() -> [TopDecl] {
        func decls(of k: String) -> (decls: [TopDecl], foreign: [String: String]) {
            guard let iface = deps.interfaces[k] else { return ([], [:]) }
            let seen = admitted(iface, producer: k)
            let ownTypes = Set(seen.types.map(\.name)).union(seen.enums.map(\.name))
            let foreign = seen.foreignTypes ?? [:]
            return (interfaceToDecls(seen).map { encodeExternalDecl($0, origin: k, ownTypes: ownTypes, foreign: foreign) },
                    foreign)
        }
        var out: [TopDecl] = []
        var pending: [String] = []
        for k in reach {
            let d = decls(of: k)
            out += d.decls
            pending += d.foreign.values.sorted()
        }
        var loaded = Set(reach + [originKey])
        while let o = pending.popLast() {
            guard loaded.insert(o).inserted, deps.interfaces[o] != nil else { continue }
            let d = decls(of: o)
            out += d.decls.filter {
                switch $0 { case .structDecl, .classDecl, .enumDecl: return true; default: return false }
            }
            pending += d.foreign.values.sorted()
        }
        return out
    }
    // The origin of each foreign type this module's interface names: a signature type that is not one of its
    // own, exported by exactly one module its files import.
    func foreignTypeOrigins(_ iface: ModuleInterface) -> [String: String]? {
        let own = Set(iface.types.map(\.name)).union(iface.enums.map(\.name))
        let inScope = fileVisible.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        var out: [String: String] = [:]
        for n in signatureTypeNames(iface) where !own.contains(n) && !builtinTypeNames.contains(n) {
            let origins = inScope.filter { moduleTypes[$0]?.contains(n) == true }
            if origins.count == 1, let o = origins.first { out[n] = o }
        }
        return out.isEmpty ? nil : out
    }
    // Imported methods inferred mutating in their producing module, keyed `origin@Type.method`.
    func externalMutating() -> Set<String> {
        var out: Set<String> = []
        for k in reach {
            guard let full = deps.interfaces[k] else { continue }
            let iface = admitted(full, producer: k)
            func add(_ typeName: String, _ methods: [InterfaceFunc], _ properties: [InterfaceProperty]) {
                let key = ExternalName.encode(origin: k, name: typeName)
                for mth in methods where mth.isMutating == true && !mth.isStatic { out.insert("\(key).\(mth.name)") }
                for p in properties {
                    if p.getterMutating == true { out.insert("\(key).\(p.name).get") }
                    if p.setterMutating == true { out.insert("\(key).\(p.name).set") }
                }
            }
            for t in iface.types { add(t.name, t.methods, t.properties) }
            for e in iface.enums { add(e.name, e.methods, e.properties) }
        }
        return out
    }

    // MARK: Checks

    let dupDiags = DiagnosticSink()
    timings.measure("noir", "duplicates") { checkDuplicates(program, into: dupDiags) }
    checkVisibilityConsistency(program, into: dupDiags, isProduct: job.isProduct)
    reportLeafCollisions(leafCollisions, into: dupDiags)
    if dupDiags.hasErrors { fputs(dupDiags.render() + "\n", stderr); return false }

    // The `runtime` package designates its own functions runtime-subset by membership. White-box runtime
    // tests (`test.runtime_prelude`) prepend the runtime prelude so a user fixture can call runtime internals
    // by name; the definitions are bare weak-ODR, so they fold with the `runtime` package's own copies.
    let jobSettings = JobSettings(job.settings)
    let runtimeSubsetNames: Set<String>
    if job.runtimeSubsetByMembership {
        runtimeSubsetNames = Set(program.decls.compactMap { if case .funcDecl(let f) = $0 { return f.name } else { return nil } })
    } else if !options.compilingPrelude, jobSettings.bool("test.runtime_prelude") {
        (program, runtimeSubsetNames) = timings.measure("noir", "prelude") { prependRuntimePrelude(program) }
    } else {
        runtimeSubsetNames = []
    }
    let mergeDiags = DiagnosticSink()
    program = timings.measure("noir", "merge") { mergeExtensions(program, into: mergeDiags) }
    if mergeDiags.hasErrors { fputs(mergeDiags.render() + "\n", stderr); return false }

    let externalDecls = externals()
    // The imported type a reference names in its file, when exactly one module in scope (or behind its
    // qualifier) exports it. Quiet: Sema reports the ambiguous and unknown cases.
    func resolveImportedType(_ t: TypeRef) -> String? {
        let mods = t.qualifier.map { fileQualifiers[t.span.file]?[$0] } ?? fileVisible[t.span.file]
        let exporters = (mods ?? []).filter { moduleTypes[$0]?.contains(t.name) == true }
        guard exporters.count == 1, let origin = exporters.first else { return nil }
        return ExternalName.encode(origin: origin, name: t.name)
    }
    let typeDiags = DiagnosticSink()
    timings.measure("noir", "typecheck") {
        var checker = Typechecker(program, diagnostics: typeDiags, externalDecls: externalDecls,
                                  resolveImportedType: resolveImportedType)
        checker.check()
    }
    if typeDiags.hasErrors { fputs(typeDiags.render() + "\n", stderr); return false }

    let subset = options.subsetFuncs.union(runtimeSubsetNames)
    let semaResult = timings.measure("noir", "sema") { () -> SemaResult in
        var sema = Sema(program, externalDecls: externalDecls, subsetFuncs: subset,
                        fileVisibleModules: fileVisible, fileQualifiers: fileQualifiers,
                        moduleFuncs: moduleFuncs, moduleTypes: moduleTypes,
                        externalMutatingMethods: externalMutating(),
                        gcRecordLevel: ["off": 0, "limited": 1, "full": 2][jobSettings.choice("gc.record")]!,
                        gcPlan: gcPlanId(jobSettings),
                        runtimeTier: job.runtimeSubsetByMembership || jobSettings.bool("test.runtime_prelude")
                            || jobSettings.bool("test.runtime_tier"),
                        builtinTier: options.compilingPrelude)
        let result = sema.check()
        checkExhaustiveness(result.module, into: result.diagnostics)
        return result
    }

    // NOIR debug view (entry only): --emit-noir writes it; --stop=noir writes it and halts.
    let debugStem = job.outputs.debugStem
    if let stem = debugStem, options.noir || options.stopAt == .noir {
        writeArtifact(dumpNOIR(semaResult.module), toFile: stem + ".noir")
    }
    if debugStem != nil && options.stopAt == .noir {
        if !semaResult.diagnostics.isEmpty { fputs(semaResult.diagnostics.render() + "\n", stderr) }
        return true
    }
    if !semaResult.diagnostics.isEmpty { fputs(semaResult.diagnostics.render() + "\n", stderr); return false }

    let factStore = collectFacts(semaResult.module)

    // The module's interface, from the merged program, so a type's members and conformances declared in an
    // extension cross with the type; the declarations of other files (a prepended prelude) stay out by file. It
    // carries the inferred facts.
    let ownFiles = Set(job.files)
    var iface = buildInterface(program, package: job.packageName, modulePath: job.origin, ownFiles: ownFiles,
                               facts: factStore, whiteBox: job.whiteBox,
                               reexportModulePath: { imp in target(of: imp).map { $0.split(separator: "/").map(String.init) } })
    iface.foreignTypes = foreignTypeOrigins(iface)

    let ownNames = topDeclNames(ownSurface)
    let shipped = canonicalizeForExport(shippedTemplates(semaResult.module, ownNames: ownNames,
                                                                         privateTypes: privateTypeNames(ownSurface)),
                                        origin: originKey, ownNames: ownNames)

    // Cross-module specialization: unless `opt.mono` is `none`, inject the generic templates visible
    // dependencies ship so the monomorphizer specializes the instances this module uses.
    let mono = MonoMode(rawValue: jobSettings.choice("opt.mono"))!
    var moduleForMono = semaResult.module
    var localizedGenerics: Set<String> = []
    if mono != .none {
        let selected = selectForDial(importedTemplates(), mode: mono, consumer: moduleForMono)
        let injection = injectImportedTemplates(into: moduleForMono, templates: selected)
        moduleForMono = injection.module
        localizedGenerics = injection.localizedNames
    }
    // Cross-module inlining (task 182): inject the small bodies the dependencies ship that this module names. They
    // keep the names its calls use and serve the `Inline` pass only: the pipeline drops them after it
    // (`importedBodies`), and the egress reads the module without them (`egressModule`).
    var inlinable: InlinableInjection? = nil
    if inlinesImports {
        let injection = injectInlinableBodies(into: moduleForMono,
                                              bodies: selectInlinable(importedInlinable(), consumer: moduleForMono))
        moduleForMono = injection.module
        inlinable = injection
    }
    // Recursive enums: each case that holds a member of its own recursive group moves its payload into a box.
    moduleForMono = timings.measure("noir", "box") { boxRecursiveCases(moduleForMono) }
    let monoDiags = DiagnosticSink()
    var monoModule = timings.measure("noir", "mono") {
        monomorphize(moduleForMono, recipes: dependencyRecipes(), privateTypes: privateTypeNames(ownSurface), into: monoDiags)
    }
    if !monoDiags.isEmpty { fputs(monoDiags.render() + "\n", stderr); return false }

    if let stem = debugStem, options.ssair || options.stopAt == .ssair {
        let ssa = timings.measure("ssair", "gen") { lowerToSSAIR(monoModule) }
        writeArtifact(dumpSSAIR(ssa.module), toFile: stem + ".ssair")
        if options.stopAt == .ssair {
            if !ssa.diagnostics.isEmpty { fputs(ssa.diagnostics.render() + "\n", stderr) }
            return true
        }
    }

    // A call the `Inline` pass leaves to an injected body binds to the producer's symbol, a non-exported callee's
    // included: the producer gives every function external linkage.
    let extFuncs = semaResult.externalFuncNames.subtracting(localizedGenerics).union(inlinable?.functions ?? [])
    var extGenerics = semaResult.externalGenericSigs.filter { !localizedGenerics.contains($0.key) }
    // A private generic type's methods, which its producer's `.nmi` does not declare, are known from their recipes: a
    // witness table built here for the type, boxed as an existential in a compiled-once body, calls them.
    for r in dependencyRecipes()?.recipes ?? [] where r.symbol.hasPrefix("m:") && extGenerics[r.symbol] == nil
        && !localizedGenerics.contains(r.symbol) {
        guard let sig = r.signature else { continue }
        extGenerics[r.symbol] = ExternalGenericSig(generics: r.generics, bounds: r.bounds, params: sig.params, ret: sig.ret)
    }

    // Codegen: gen SSAIR → module inference → publish → emit. The one lowering of the module: module
    // inference runs over it once, seeded with the dependency results, into the fact store, and the `.nmi`'s
    // published results are read from the store. A binary owns the program-wide type maps and bare names; a
    // library emits a home-qualified object.
    let gen = timings.measure("ssair", "gen") { lowerToSSAIR(monoModule, subsetFuncs: subset) }
    if gen.diagnostics.hasErrors { fputs("error: SSAIR: " + gen.diagnostics.render() + "\n", stderr); return false }
    // Closures and fibers in compiled-once bodies add their environments and entry adapters to the dictionaries.
    let envLayouts = gen.module.aggregates.filter { !$0.generics.isEmpty }.map { a in
        DictionaryLayout(name: a.name, generics: a.generics.map(\.name), kind: .class_, fields: [a.fields.map(\.type)],
                         fieldNames: [a.fields.map(\.name)], fromTypeParameter: [a.fields.map(\.fromTypeParameter)])
    }
    monoModule.recipes = monoModule.recipes?.adding(gen.module.recipeNeeds, layouts: envLayouts)
    iface.dictionaries = monoModule.recipes
    var store = factStore
    timings.measure("inference", "module") {
        let summaries = computeEscapeSummaries(gen.module.functions, aggregates: gen.module.aggregates,
                                               dependencyResults: dependencyResults())
        writeEscapeSummaries(summaries, into: &store)
    }

    // `--emit-nmi` on the entry is terminal: it publishes the interface and stops.
    if let stem = debugStem, options.nmi {
        writeArtifact(serialize(iface, perf: publishedResults(iface, from: store)), toFile: stem + ".nmi")
        return true
    }
    // A library publishes its interface with its published results, so a consumer seeds its module inference
    // across the boundary.
    if job.product == .library {
        let text = timings.measure("interface", "serialize") {
            serialize(iface, perf: publishedResults(iface, from: store))
        }
        guard timings.measure("interface", "write", {
            (try? text.write(toFile: job.outputs.interface, atomically: true, encoding: .utf8)) != nil
        }) else {
            fputs("error: cannot write '\(job.outputs.interface)'\n", stderr); return false
        }
        // A library always writes its `.bir`, empty when it ships nothing, so a dependent can rely on it: the generic
        // templates, and under `opt.inline_imports` the small bodies an importer may inline, sized on the lowering
        // above (`shippedInlinable`). A dependent reads it with the `.nmi`, which is written here.
        let inlinable = jobSettings.bool("opt.inline_imports")
            ? canonicalizeForExport(shippedInlinable(semaResult.module, functions: gen.module.functions,
                                                     exportedTypes: Set(iface.types.map(\.name) + iface.enums.map(\.name))),
                                    origin: originKey, ownNames: ownNames)
            : []
        guard (try? serializeBIR(shipped, inlinable: inlinable).write(toFile: job.outputs.bir, atomically: true,
                                                                      encoding: .utf8)) != nil else {
            fputs("error: cannot write '\(job.outputs.bir)'\n", stderr); return false
        }
    }
    // The `runtime` package emits its functions bare and weak-ODR (its files are the weak-origin set); an
    // ordinary module marks the embedded prelude file names weak, which matters only for a white-box
    // `test.runtime_prelude` prepend.
    let weakOrigins: Set<String> = job.runtimeSubsetByMembership ? ownFiles
        : options.compilingPrelude ? [] : Set([EmbeddedSources.preludeName] + runtimePrependFileNames)
    let gcRecordLevel = ["off": 0, "limited": 1, "full": 2][jobSettings.choice("gc.record")]!
    let gcPlan = gcPlanId(jobSettings)
    var optimizer = OptimizerSettings()
    optimizer.devirt = jobSettings.bool("opt.devirt")
    optimizer.inline = jobSettings.bool("opt.inline")
    optimizer.escape = jobSettings.bool("opt.escape")
    optimizer.scalar = jobSettings.bool("opt.scalar")
    optimizer.barrierElision = jobSettings.bool("opt.barrier_elision")
    optimizer.constructorThreading = jobSettings.bool("opt.constructor_threading")
    optimizer.inlineAlloc = jobSettings.bool("opt.inline_alloc")
    optimizer.overflowChecks = jobSettings.bool("opt.overflow_checks")
    optimizer.arrayUniqueness = jobSettings.bool("opt.array_uniqueness")
    optimizer.noStatepoints = jobSettings.bool("measure.no_statepoints")
    optimizer.noShapedHomes = jobSettings.bool("measure.no_shaped_homes")
    optimizer.noLoopPolls = jobSettings.bool("measure.no_loop_polls")
    optimizer.gcValueRegs = Int(jobSettings.choice("measure.gc_value_regs")) ?? 0
    optimizer.noFrameSplit = jobSettings.bool("measure.no_frame_split")
    optimizer.noStackChecks = jobSettings.bool("measure.no_stack_checks")
    optimizer.libcDirect = jobSettings.bool("measure.libc_direct")
    optimizer.noSpareBits = jobSettings.bool("measure.no_spare_bits")
    optimizer.noNonNull = jobSettings.bool("measure.no_nonnull")
    optimizer.runtimePrelude = !options.compilingPrelude && jobSettings.bool("test.runtime_prelude")
    if let inlinable {
        optimizer.importedBodies = inlinable.functions.union(inlinable.methods.flatMap { type, names in
            names.map { ssaMethodSymbol(type, $0) }
        })
    }
    let egressModule = inlinable?.withoutBodies(monoModule) ?? monoModule
    switch jobSettings.choice("opt.escape_provider") {
    case "graph": optimizer.escapeProvider = .graph
    case "graph_precise": optimizer.escapeProvider = .graphPrecise
    default: optimizer.escapeProvider = .legacy
    }
    // `lint.copies`: each array write that copies because of a copy earlier in its function, as a warning.
    let lintDiags = DiagnosticSink()
    let lint: SSAPass? = jobSettings.bool("lint.copies") ? CopyLint(ownFiles: ownFiles, into: lintDiags) : nil
    let err: String?
    if job.product == .binary {
        let emitLLVM = debugStem != nil && (options.llvm || options.stopAt == .llvm)
        err = emitObject(gen.module, from: egressModule, to: job.outputs.object, optimize: jobSettings.optimize,
                         onStage: { timings.record(phase: $0, name: $1, seconds: $2) },
                         emitLLVMTo: emitLLVM ? debugStem! + ".ll" : nil, stopAfterEgress: options.stopAt == .llvm,
                         externalFuncNames: extFuncs, externalGenericSigs: extGenerics,
                         weakOriginFiles: weakOrigins, homeModule: job.origin,
                         dependencyModules: job.dependencies.map(\.origin),
                         isRuntimePackage: job.runtimeSubsetByMembership, facts: store, optimizer: optimizer,
                         gcRecordLevel: gcRecordLevel, gcPlan: gcPlan, lint: lint)
        if err == nil, emitLLVM { fputs(debugStem! + ".ll\n", stderr) }
    } else {
        err = emitObject(gen.module, from: egressModule, to: job.outputs.object, optimize: jobSettings.optimize,
                         onStage: { timings.record(phase: $0, name: $1, seconds: $2) },
                         requireMain: false, externalFuncNames: extFuncs, externalGenericSigs: extGenerics,
                         weakOriginFiles: weakOrigins, emitTypeMaps: false,
                         homeModule: job.origin, dependencyModules: job.dependencies.map(\.origin),
                         isRuntimePackage: job.runtimeSubsetByMembership, facts: store, optimizer: optimizer,
                         gcRecordLevel: gcRecordLevel, gcPlan: gcPlan, lint: lint)
    }
    if let err { fputs("error: \(err)\n", stderr); return false }
    let warnings = lintDiags.isEmpty ? "" : lintDiags.render() + "\n"
    if let path = job.outputs.warnings {
        guard (try? warnings.write(toFile: path, atomically: true, encoding: .utf8)) != nil else {
            fputs("error: cannot write '\(path)'\n", stderr); return false
        }
    } else if !warnings.isEmpty {
        fputs(warnings, stderr)
    }
    return true
}

// The `gc.plan` setting as the id `Runtime.gcPlan()` folds to and codegen reads: 0 genimmix, 1 immix.
func gcPlanId(_ settings: JobSettings) -> Int {
    ["genimmix": 0, "immix": 1][settings.choice("gc.plan")]!
}

// A source file's text. A path under the language workspace's root (`<nomu>/…`) is served from the sources
// the compiler carries, so a job can name the language workspace's files in any process.
func readSource(_ path: String) -> String? {
    if path.hasPrefix(LanguageWorkspace.root + "/") {
        return LanguageWorkspace.tree.read(path).map { String(decoding: $0, as: UTF8.self) }
    }
    return try? String(contentsOfFile: path, encoding: .utf8)
}

private func sameRoot(_ a: ImportRoot, _ b: ImportRoot) -> Bool {
    switch (a, b) {
    case (.pkg, .pkg): return true
    case (.package_(let x), .package_(let y)): return x == y
    default: return false
    }
}

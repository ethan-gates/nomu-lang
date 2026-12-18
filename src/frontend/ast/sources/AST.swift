import support
// MARK: - Type references

// A named type (`Int`, `Point`) or a function type (`(Int) -> Int`).
// `name` is a canonical rendering usable as a dictionary key; `fn` is set for function types.
// A reference type so function types can recurse (a struct here would be infinite-size).
public final class TypeRef {
    public let name: String
    public let fn: FnType?
    public let existentialOf: [String]?   // set for `any I` / `any A & B` — the interface names (M5 A1.4/A1.5b)
    // Set for `any Iterator<Element = Int>`: each associated type the existential fixes, in written order (task 118.4.4).
    public let existentialFixed: [(name: String, type: TypeRef)]?
    public let opaqueOf: [String]?        // set for `some I` / `some A & B` — the interface names (M5 A3)
    public let genericArgs: [TypeRef]?    // set for an applied generic type `Box<Int>` (M5 5.2.1)
    public let qualifier: String?         // set for a module-qualified type `util.Point` (task 100.2.3.2)
    // The names after `qualifier.name` in a longer dotted path, a projection through associated types
    // (`S.Iter.Element`: qualifier `S`, name `Iter`, members `[Element]`). A one-dot path is a module qualifier or
    // a projection, by what its head names (`Sema.resolve`).
    public let members: [String]
    public let span: Span

    public init(name: String, fn: FnType? = nil, existentialOf: [String]? = nil, opaqueOf: [String]? = nil, genericArgs: [TypeRef]? = nil, qualifier: String? = nil, members: [String] = [],
                existentialFixed: [(name: String, type: TypeRef)]? = nil, span: Span) {
        self.name = name
        self.fn = fn
        self.existentialOf = existentialOf
        self.existentialFixed = existentialFixed
        self.opaqueOf = opaqueOf
        self.genericArgs = genericArgs
        self.qualifier = qualifier
        self.members = members
        self.span = span
    }

    // The type as written, with its qualifier and dotted path (`S.Iter.Element`), for diagnostics and dumps.
    public var written: String {
        ([qualifier].compactMap { $0 } + [name] + members).joined(separator: ".")
    }
}

public struct FnType {
    public let params: [TypeRef]
    public let ret: TypeRef?   // nil = void

    public init(params: [TypeRef], ret: TypeRef?) {
        self.params = params
        self.ret = ret
    }
}

// MARK: - Program

public struct Program {
    public let decls: [TopDecl]
    public let imports: [ImportDecl]   // per-file imports (task 100.2); file identity via each span

    public init(decls: [TopDecl], imports: [ImportDecl] = []) {
        self.decls = decls
        self.imports = imports
    }
}

// Per-origin identity for an imported symbol (task 100.2.3.2). Two modules may export the same name, so
// on the consumer side an imported symbol is keyed by `origin@name` (origin = the producer module's
// relative path) — unique even under a name collision. Resolution rewrites a user reference (bare when
// unambiguous, or qualified `mod.name`) to this key; codegen decodes it back to the producer's mangled
// symbol. `@` cannot appear in a Nomu identifier or module path component, so the split is unambiguous.
public enum ExternalName {
    public static func encode(origin: String, name: String) -> String { origin + "@" + name }
    public static func decode(_ key: String) -> (origin: String, name: String)? {
        guard let at = key.firstIndex(of: "@") else { return nil }
        return (String(key[key.startIndex..<at]), String(key[key.index(after: at)...]))
    }
    public static func isEncoded(_ key: String) -> Bool { key.contains("@") }
}

// One source file's parse result within a module (task 100.2.3.1). A module is represented as its files
// rather than a single concatenated `Program`, so per-file imports survive: a module shares one symbol
// namespace across its files, but **imports are file-scoped** (Go's model). `.decls`/`.imports` mirror
// `Program`, so the module-wide passes can still operate on the union view (`files.flatMap(\.decls)`).
public struct SourceFile {
    public let path: String
    public let decls: [TopDecl]
    public let imports: [ImportDecl]

    public init(path: String, decls: [TopDecl], imports: [ImportDecl]) {
        self.path = path
        self.decls = decls
        self.imports = imports
    }
}

// A per-file import (modules.md §Imports; syntax.md §3). Imports form a block at the top of the file.
// `import pkg/util/parse` is first-party (the `pkg` root = the importing file's own package);
// `import foo` / `import foo/bar` names an external package's root module or a submodule. `as` renames
// the local qualifier only; `public import` re-exports; `test import` widens test-module access.
// Conditional imports (task 141) will later wrap these in a comptime block within the same section.
public enum ImportRoot: Equatable {
    case pkg                  // `pkg/…` — the importing file's own package
    case package_(String)     // `foo/…` — an external package named `foo`
}

public struct ImportDecl {
    public let root: ImportRoot
    public let path: [String]     // components after the root: `pkg/util/parse` → ["util", "parse"]
    public let alias: String?     // `as bar` — renames the local qualifier
    public let isPublic: Bool     // `public import` — re-export into this module's public API
    public let isTest: Bool       // `test import` — white-box access for a test module
    public let span: Span

    public init(root: ImportRoot, path: [String], alias: String?, isPublic: Bool, isTest: Bool, span: Span) {
        self.root = root; self.path = path; self.alias = alias
        self.isPublic = isPublic; self.isTest = isTest; self.span = span
    }

    // The imported module's leaf name — the bare qualifier at use sites (`net.Client` → "net"),
    // overridden by an alias.
    public var leafName: String {
        if let alias { return alias }
        if let last = path.last { return last }
        if case .package_(let name) = root { return name }
        return "pkg"
    }
}

// MARK: - Top-level declarations

public enum TopDecl {
    case structDecl(StructDecl)
    case enumDecl(EnumDecl)
    case classDecl(ClassDecl)
    case actorDecl(ActorDecl)
    case interfaceDecl(InterfaceDecl)
    case funcDecl(FuncDecl)
    case extensionDecl(ExtensionDecl)
    case globalDecl(GlobalDecl)
}

// A global: a top-level `let` (`modules.md` §Initialization & entry point). `isMutable` records a
// top-level `var`, which the parser accepts so sema can report it; a global is always a `let`.
public struct GlobalDecl {
    public let name: String
    public let type: TypeRef?
    public let value: Expr
    public let isMutable: Bool
    public let visibility: Visibility
    public let span: Span

    public init(name: String, type: TypeRef?, value: Expr, isMutable: Bool, visibility: Visibility, span: Span) {
        self.name = name; self.type = type; self.value = value; self.isMutable = isMutable
        self.visibility = visibility; self.span = span
    }
}

// A declaration's reach across the module system (modules.md §visibility), widest last. `private` is
// file-scoped; `internal` — the default — is module-scoped; `package` reaches every module in the
// package; `public` is the module's external API. Written as a contextual prefix modifier, so the
// words stay usable as identifiers. `rank` orders the tiers for consistency checks (a symbol may not
// expose one of lesser reach in its public/package signature).
public enum Visibility: Int, Comparable, Codable {
    case `private` = 0    // visible in its file only
    case `internal` = 1   // visible in its module (default)
    case `package` = 2    // visible to every module in the package
    case `public` = 3     // visible externally — the module API

    public static func < (a: Visibility, b: Visibility) -> Bool { a.rawValue < b.rawValue }
}

// An interface (M5 A1; interfaces.md §1). Its body holds method requirements — a bare
// signature is mandatory, a signature with a body is an overridable default — and
// property requirements (`var x: T { get }` / `{ get set }`, accessor-shaped, never
// storage). Conformance (`extension T: I`), `any`/`some`, and refinement come later.
public struct InterfaceDecl {
    public let name: String
    public let refines: [Conformance]   // M5 A1.5: base interfaces (`interface B: A`)
    public let methods: [InterfaceMethod]
    public let properties: [InterfacePropertyReq]
    public let associatedTypes: [AssociatedTypeDecl]   // `type Element`, `type Iter: Iterator` (task 118)
    public let visibility: Visibility
    public let span: Span
    // The module an imported interface comes from; nil for one declared here. An imported interface keeps its bare
    // name, so this names what its producer compiled for it (its defaults).
    public let origin: String?

    public init(name: String, refines: [Conformance], methods: [InterfaceMethod], properties: [InterfacePropertyReq],
                associatedTypes: [AssociatedTypeDecl] = [], visibility: Visibility = .internal, span: Span,
                origin: String? = nil) {
        self.name = name; self.refines = refines; self.methods = methods; self.properties = properties
        self.associatedTypes = associatedTypes; self.visibility = visibility; self.span = span
        self.origin = origin
    }
}

// An associated type an interface declares: `type Element`, or bounded, `type Iter: Iterator` (`interfaces.md` §8).
// Each conformer names it with a `TypeBinding`.
public struct AssociatedTypeDecl {
    public let name: String
    public let bounds: [Conformance]
    // Constraints relating it to the interface's other associated types, `type Iter: Iterator where Iter.Element ==
    // Element` (task 118.4.2): each conformer's bindings meet them, and generic code over a bound relies on them.
    public let whereClauses: [WhereClause]
    public let span: Span

    public init(name: String, bounds: [Conformance], whereClauses: [WhereClause] = [], span: Span) {
        self.name = name; self.bounds = bounds; self.whereClauses = whereClauses; self.span = span
    }
}

// A conformer's binding of an associated type, `type Element = Int`, in its body or in the extension declaring the
// conformance.
public struct TypeBinding {
    public let name: String
    public let type: TypeRef
    public let span: Span

    public init(name: String, type: TypeRef, span: Span) {
        self.name = name; self.type = type; self.span = span
    }
}

// A constraint in a `where` clause after a generic signature: a conformance (`S.Iter: Iterator`) or a same type
// (`S.Iter.Element == Int`).
public enum WhereClause {
    case conformance(TypeRef, [Conformance], span: Span)
    case sameType(TypeRef, TypeRef, span: Span)
}

public struct InterfaceMethod {
    public let name: String
    public let params: [Param]
    public let returnType: TypeRef?
    public let defaultBody: Block?    // nil = mandatory requirement; non-nil = overridable default
    public let isStatic: Bool         // `static fun` requirement — satisfied by a static method, called `T.name(…)`
    public let span: Span

    public init(name: String, params: [Param], returnType: TypeRef?, defaultBody: Block?, isStatic: Bool = false, span: Span) {
        self.name = name; self.params = params; self.returnType = returnType; self.defaultBody = defaultBody; self.isStatic = isStatic; self.span = span
    }
}

public struct InterfacePropertyReq {
    public let name: String
    public let type: TypeRef
    public let isSettable: Bool        // `{ get }` vs `{ get set }`
    public let span: Span

    public init(name: String, type: TypeRef, isSettable: Bool, span: Span) {
        self.name = name; self.type = type; self.isSettable = isSettable; self.span = span
    }
}

// A named interface a type declares conformance to (`struct T: I`, `extension T: I`).
// Carries the name's span for locality in conformance diagnostics (M5 A1.3).
public struct Conformance {
    public let name: String
    public let span: Span
    // A conditional conformance's condition, `extension Box: Equatable where T: Equatable` (task 118.4.3): the
    // conformance holds for an application whose arguments meet it. Empty for an unconditional one.
    public let whereClauses: [WhereClause]

    public init(name: String, span: Span, whereClauses: [WhereClause] = []) {
        self.name = name; self.span = span; self.whereClauses = whereClauses
    }
}

// A generic type parameter with optional interface bounds: `<T>`, `<T: I>`, `<T: I & J>`
// (M5 5.2.1). Bounds reuse `Conformance` (name + span).
public struct GenericParam {
    public let name: String
    public let bounds: [Conformance]
    public let isShared: Bool   // `<shared T>` — the type argument must be shareable (M5 5.3.2)
    public let span: Span

    public init(name: String, bounds: [Conformance], isShared: Bool = false, span: Span) {
        self.name = name; self.bounds = bounds; self.isShared = isShared; self.span = span
    }
}

// An extension: `extension T { … }` (plain, M4.12) or `extension T: I { … }` (a
// conformance extension supplying I's witnesses, M5 A1.3). Its methods are folded
// into the target type's member set by the merge pass, and a conformance form also
// records `T: I` onto the target. Stored properties are not allowed here.
public struct ExtensionDecl {
    public let typeName: String
    public let typeNameSpan: Span   // for target-validation diagnostics
    public let conformance: Conformance?   // nil = plain extension; set = `extension T: I`
    public let methods: [FuncDecl]
    public let properties: [ComputedProperty]   // M5: computed properties (get/set); stored fields rejected
    public let typeBindings: [TypeBinding]      // `type Element = Int` for the conformance's associated types
    public let span: Span

    public init(typeName: String, typeNameSpan: Span, conformance: Conformance?, methods: [FuncDecl], properties: [ComputedProperty],
                typeBindings: [TypeBinding] = [], span: Span) {
        self.typeName = typeName; self.typeNameSpan = typeNameSpan; self.conformance = conformance; self.methods = methods; self.properties = properties
        self.typeBindings = typeBindings; self.span = span
    }
}

public struct StructDecl {
    public let name: String
    public let generics: [GenericParam]   // M5 5.2.1: `struct Box<T>` type parameters (empty for non-generic)
    public let fields: [VarField]
    public let properties: [ComputedProperty]   // M5 A1: computed properties (get / get-set)
    public let methods: [FuncDecl]   // T3: read-only instance methods (`fun` members)
    public let conformances: [Conformance]   // M5 A1.3: interfaces this type conforms to
    public let typeBindings: [TypeBinding]   // its conformances' associated types (`type Element = Int`)
    public let whereClauses: [WhereClause]   // `where S.Iter.Element: Equatable` after its conformances (task 118)
    public let visibility: Visibility
    public let span: Span

    public init(name: String, generics: [GenericParam], fields: [VarField], properties: [ComputedProperty], methods: [FuncDecl], conformances: [Conformance],
                typeBindings: [TypeBinding] = [], whereClauses: [WhereClause] = [], visibility: Visibility = .internal, span: Span) {
        self.name = name; self.generics = generics; self.fields = fields; self.properties = properties; self.methods = methods; self.conformances = conformances
        self.typeBindings = typeBindings; self.whereClauses = whereClauses; self.visibility = visibility; self.span = span
    }
}

public struct VarField {
    public let name: String
    public let type: TypeRef
    public let isMutable: Bool   // `var` field vs `let` field (M4.10 field-level immutability)
    public let span: Span

    public init(name: String, type: TypeRef, isMutable: Bool, span: Span) {
        self.name = name; self.type = type; self.isMutable = isMutable; self.span = span
    }
}

// A computed property `var x: T { get { … } set(v) { … } }` (M5 A1; generics.md §3a).
// Not storage — the getter (and optional setter) are accessor bodies. A bare-body
// form `var x: T { <expr> }` is an implicit read-only get (setter == nil). The setter
// binds its incoming value explicitly (`set(v)`), not Swift's implicit `newValue`.
public struct ComputedProperty {
    public let name: String
    public let type: TypeRef
    public let getter: Block
    public let setter: Setter?        // nil = read-only
    public let span: Span

    public init(name: String, type: TypeRef, getter: Block, setter: Setter?, span: Span) {
        self.name = name; self.type = type; self.getter = getter; self.setter = setter; self.span = span
    }
}

public struct Setter {
    public let paramName: String      // the explicit `set(name)` binding
    public let body: Block

    public init(paramName: String, body: Block) {
        self.paramName = paramName; self.body = body
    }
}

public struct EnumDecl {
    public let name: String
    public let generics: [GenericParam]   // M5 5.2.1: `enum Option<T>` type parameters (empty for non-generic)
    public let cases: [EnumCaseDecl]
    public let properties: [ComputedProperty]   // M5 A1: computed properties (enums store nothing)
    public let methods: [FuncDecl]   // T3: read-only instance methods (`fun` members)
    public let conformances: [Conformance]   // M5 A1.3: interfaces this type conforms to
    public let typeBindings: [TypeBinding]   // its conformances' associated types (`type Element = Int`)
    public let whereClauses: [WhereClause]   // after its conformances (task 118)
    public let visibility: Visibility
    public let span: Span

    public init(name: String, generics: [GenericParam], cases: [EnumCaseDecl], properties: [ComputedProperty], methods: [FuncDecl], conformances: [Conformance],
                typeBindings: [TypeBinding] = [], whereClauses: [WhereClause] = [], visibility: Visibility = .internal, span: Span) {
        self.typeBindings = typeBindings; self.whereClauses = whereClauses
        self.name = name; self.generics = generics; self.cases = cases; self.properties = properties; self.methods = methods; self.conformances = conformances; self.visibility = visibility; self.span = span
    }
}

public struct EnumCaseDecl {
    public let name: String
    public let fields: [VarField]
    public let span: Span

    public init(name: String, fields: [VarField], span: Span) {
        self.name = name; self.fields = fields; self.span = span
    }
}

public struct ClassDecl {
    public let name: String
    public let generics: [GenericParam]   // M5 5.2.1: `class Ref<T>` type parameters (empty for non-generic)
    public let fields: [VarField]
    public let properties: [ComputedProperty]   // M5 A1: computed properties (get / get-set)
    public let methods: [FuncDecl]   // T3: read-only instance methods (`fun` members)
    public let conformances: [Conformance]   // M5 A1.3: interfaces this type conforms to
    public let typeBindings: [TypeBinding]   // its conformances' associated types (`type Element = Int`)
    public let whereClauses: [WhereClause]   // after its conformances (task 118)
    public let visibility: Visibility
    public let span: Span

    public init(name: String, generics: [GenericParam], fields: [VarField], properties: [ComputedProperty], methods: [FuncDecl], conformances: [Conformance],
                typeBindings: [TypeBinding] = [], whereClauses: [WhereClause] = [], visibility: Visibility = .internal, span: Span) {
        self.typeBindings = typeBindings; self.whereClauses = whereClauses
        self.name = name; self.generics = generics; self.fields = fields; self.properties = properties; self.methods = methods; self.conformances = conformances; self.visibility = visibility; self.span = span
    }
}

public struct ActorDecl {
    public let name: String
    public let fields: [ActorField]
    public let handlers: [OnHandler]
    public let conformances: [Conformance]   // satisfied by handlers (`interfaces.md` §2)
    public let visibility: Visibility
    public let span: Span

    public init(name: String, fields: [ActorField], handlers: [OnHandler], conformances: [Conformance], visibility: Visibility = .internal, span: Span) {
        self.name = name; self.fields = fields; self.handlers = handlers; self.conformances = conformances; self.visibility = visibility; self.span = span
    }
}

public struct ActorField {
    public let name: String
    public let type: TypeRef
    public let initializer: Expr?
    public let span: Span

    public init(name: String, type: TypeRef, initializer: Expr?, span: Span) {
        self.name = name; self.type = type; self.initializer = initializer; self.span = span
    }
}

public struct OnHandler {
    public let name: String
    public let params: [Param]
    public let returnType: TypeRef?
    public let body: Block
    public let span: Span

    public init(name: String, params: [Param], returnType: TypeRef?, body: Block, span: Span) {
        self.name = name; self.params = params; self.returnType = returnType; self.body = body; self.span = span
    }
}

public struct FuncDecl {
    public let name: String
    public let generics: [GenericParam]   // M5 5.2.1: `fun map<T, U>(…)` type parameters (empty for non-generic)
    public let params: [Param]
    public let returnType: TypeRef?
    public let body: Block
    public let isStatic: Bool             // `static fun` — a type-associated function, no `self` receiver
    public let whereClauses: [WhereClause]   // `where S.Iter.Element == Int` after the signature (task 118)
    public let visibility: Visibility
    public let span: Span

    public init(name: String, generics: [GenericParam], params: [Param], returnType: TypeRef?, body: Block, isStatic: Bool = false,
                whereClauses: [WhereClause] = [], visibility: Visibility = .internal, span: Span) {
        self.name = name; self.generics = generics; self.params = params; self.returnType = returnType; self.body = body; self.isStatic = isStatic
        self.whereClauses = whereClauses; self.visibility = visibility; self.span = span
    }
}

// The operators a type may define as functions, `static fun +(lhs: Vec, rhs: Vec) -> Vec` (`syntax.md` §3,
// Operators). A function's name is the operator's spelling; its symbol takes the operator's word instead, since
// symbol keys read `<` and `>` as type arguments.
public enum OperatorFunction {
    static let binary: [String: String] = [
        "+": "add", "-": "sub", "*": "mul", "/": "div", "%": "rem", "&": "and", "|": "or", "^": "xor",
        "<<": "shl", ">>": "shr", "==": "eq", "!=": "ne", "<": "lt", ">": "gt", "<=": "le", ">=": "ge",
        "&+": "wrapAdd", "&-": "wrapSub", "&*": "wrapMul", "&<<": "maskShl", "&>>": "maskShr", "..<": "range",
    ]
    static let prefix: [String: String] = ["-": "neg", "!": "not", "~": "compl"]
    // The compound assignments, which a type defines as instance functions (`fun +=(rhs: Vec)`) that change `self`,
    // their left operand, in place.
    static let compound: [String: String] = [
        "+=": "addAssign", "-=": "subAssign", "*=": "mulAssign", "/=": "divAssign", "%=": "remAssign",
        "&=": "andAssign", "|=": "orAssign", "^=": "xorAssign", "<<=": "shlAssign", ">>=": "shrAssign",
        "&+=": "wrapAddAssign", "&-=": "wrapSubAssign", "&*=": "wrapMulAssign", "&<<=": "maskShlAssign",
        "&>>=": "maskShrAssign",
    ]

    // The comparisons, whose functions return `Bool`.
    public static let comparisons: Set<String> = ["==", "!=", "<", ">", "<=", ">="]

    public static func isOperator(_ name: String) -> Bool {
        binary[name] != nil || prefix[name] != nil || compound[name] != nil
    }

    public static func isCompound(_ name: String) -> Bool { compound[name] != nil }

    // The word for `op` taking `arity` parameters: one for a prefix operator, two for the others. Nil when `op`
    // takes no such count.
    public static func word(_ op: String, arity: Int) -> String? {
        switch arity {
        case 1: return prefix[op]
        case 2: return binary[op]
        default: return nil
        }
    }

    // The free function each of a type's methods lowers to when it is an operator function, in declaration order:
    // `Vec.$add`, then `Vec.$add$1` for the next one of the same operator and arity. The `$` keeps them apart from
    // any method a program can name. Nil for any other method, and for an operator function of the wrong arity.
    // A module importing the type numbers them the same way, since its interface keeps their order.
    public static func symbols(_ typeName: String, _ methods: [FuncDecl]) -> [String?] {
        var seen: [String: Int] = [:]
        return methods.map { m in
            guard isOperator(m.name), let w = word(m.name, arity: m.params.count) else { return nil }
            let n = seen[w, default: 0]
            seen[w] = n + 1
            return "\(typeName).$\(w)" + (n == 0 ? "" : "$\(n)")
        }
    }

    // A type's methods with each compound operator function (an instance one of one parameter) renamed by its
    // operator's word, `$addAssign`, then `$addAssign$1` for the next of the same operator. After the rename it is
    // an ordinary method of that name, which nothing else a program declares can take; any other method keeps
    // its name, a malformed compound one for its declaration's diagnostic.
    public static func namingCompoundOperators(_ methods: [FuncDecl]) -> [FuncDecl] {
        var seen: [String: Int] = [:]
        return methods.map { m in
            guard let w = compound[m.name], !m.isStatic, m.params.count == 1 else { return m }
            let n = seen[w, default: 0]
            seen[w] = n + 1
            return FuncDecl(name: "$\(w)" + (n == 0 ? "" : "$\(n)"), generics: m.generics, params: m.params,
                            returnType: m.returnType, body: m.body, isStatic: false, visibility: m.visibility, span: m.span)
        }
    }

    // An interface's requirements with each static operator requirement of the right arity renamed by its operator's
    // word, `$eq` for `static fun ==(lhs: Self, rhs: Self) -> Bool`: the name of its witness slot, which a conformer's
    // operator function of that operator fills. Any other requirement keeps its name, a malformed operator one for
    // its diagnostic.
    public static func namingOperatorRequirements(_ methods: [InterfaceMethod]) -> [InterfaceMethod] {
        methods.map { m in
            guard m.isStatic, let w = word(m.name, arity: m.params.count) else { return m }
            return InterfaceMethod(name: "$" + w, params: m.params, returnType: m.returnType, defaultBody: m.defaultBody,
                                   isStatic: true, span: m.span)
        }
    }

    // The operator a renamed requirement (`$eq`) or operator function's name (`Vec.$eq$1`) stands for: `==`.
    public static func spelling(ofWord name: String) -> String? {
        let last = name.split(separator: ".").last.map(String.init) ?? name
        guard last.hasPrefix("$") else { return nil }
        let word = last.dropFirst().split(separator: "$", maxSplits: 1).first.map(String.init) ?? ""
        return binary.first { $0.value == word }?.key ?? prefix.first { $0.value == word }?.key
            ?? compound.first { $0.value == word }?.key
    }

    // Whether `m`, a type's method, is an operator function for the requirement named `requirement` (`$eq`).
    public static func fills(_ m: FuncDecl, requirement: String) -> Bool {
        guard m.isStatic, let w = word(m.name, arity: m.params.count) else { return false }
        return "$" + w == requirement
    }

    // The compound operator a renamed method is a function of: `+=` for `$addAssign` and `$addAssign$1`.
    public static func compoundOperator(ofMethod name: String) -> String? {
        guard name.hasPrefix("$") else { return nil }
        let word = name.dropFirst().split(separator: "$", maxSplits: 1).first.map(String.init) ?? ""
        return compound.first { $0.value == word }?.key
    }
}

public struct Param {
    public let label: String
    public let name: String
    public let type: TypeRef
    public let span: Span

    public init(label: String, name: String, type: TypeRef, span: Span) {
        self.label = label; self.name = name; self.type = type; self.span = span
    }
}

public typealias Block = [Stmt]

// MARK: - Statements

public enum Stmt {
    case binding(BindingStmt)
    case fiberStart(call: Expr, span: Span)                               // fiber f(x)
    case selectStmt(SelectStmt)
    case assign(lhs: Expr, rhs: Expr, span: Span)
    case compoundAssign(BinOp, lhs: Expr, rhs: Expr, span: Span)  // `a += b`: the operator and its operands
    case ret(Expr?, span: Span)
    case ifStmt(IfStmt)
    case whileStmt(WhileStmt)
    case forStmt(ForStmt)
    case breakStmt(span: Span)
    case continueStmt(span: Span)
    case switchStmt(SwitchStmt)
    case expr(Expr)
}

// `else if` is represented as an elseBody holding a single .ifStmt.
public struct IfStmt {
    public let cond: Expr
    public let thenBody: Block
    public let elseBody: Block?
    public let span: Span

    public init(cond: Expr, thenBody: Block, elseBody: Block?, span: Span) {
        self.cond = cond; self.thenBody = thenBody; self.elseBody = elseBody; self.span = span
    }
}

// A pre-tested loop: `while <cond> { body }` (`loops.md`).
public struct WhileStmt {
    public let cond: Expr
    public let body: Block
    public let span: Span

    public init(cond: Expr, body: Block, span: Span) {
        self.cond = cond; self.body = body; self.span = span
    }
}

// `for <name> in <sequence> { body }` (`loops.md`): `sequence` conforms to `Sequence`, and `name` is a `let` of its
// `Element`, bound afresh on each pass.
public struct ForStmt {
    public let name: String
    public let sequence: Expr
    public let sequenceSpan: Span
    public let body: Block
    public let span: Span

    public init(name: String, sequence: Expr, sequenceSpan: Span, body: Block, span: Span) {
        self.name = name; self.sequence = sequence; self.sequenceSpan = sequenceSpan; self.body = body; self.span = span
    }
}

public struct BindingStmt {
    public let isMutable: Bool
    public let name: String
    public let type: TypeRef?
    public let value: Expr
    public let span: Span

    public init(isMutable: Bool, name: String, type: TypeRef?, value: Expr, span: Span) {
        self.isMutable = isMutable; self.name = name; self.type = type; self.value = value; self.span = span
    }
}

public struct SwitchStmt {
    public let subject: Expr
    public let cases: [CaseArm]
    public let span: Span

    public init(subject: Expr, cases: [CaseArm], span: Span) {
        self.subject = subject; self.cases = cases; self.span = span
    }
}

// `select { case let v = ch.receive(): … case ch.send(x): … case after(ms): … default: … }`. Each arm's `op` is
// the case's operation, which sema classifies; `binding` names its value (`case let v = …`).
public struct SelectArm {
    public let binding: String?
    public let op: Expr
    public let body: Block
    public let span: Span

    public init(binding: String?, op: Expr, body: Block, span: Span) {
        self.binding = binding; self.op = op; self.body = body; self.span = span
    }
}

public struct SelectStmt {
    public let arms: [SelectArm]
    public let defaultBody: Block?
    public let span: Span

    public init(arms: [SelectArm], defaultBody: Block?, span: Span) {
        self.arms = arms; self.defaultBody = defaultBody; self.span = span
    }
}

public struct CaseArm {
    public let pattern: Pattern
    public let body: Block
    public let span: Span

    public init(pattern: Pattern, body: Block, span: Span) {
        self.pattern = pattern; self.body = body; self.span = span
    }
}

// .circle(let r, let s) → name="circle", bindings=["r", "s"] (positional)
public enum Pattern {
    case enumCase(name: String, bindings: [String], span: Span)
}

// MARK: - Expressions

public indirect enum Expr {
    case intLit(Int, span: Span)
    case doubleLit(Double, span: Span)
    case boolLit(Bool, span: Span)
    case stringLit(String, span: Span)
    case ident(String, span: Span)
    case genericIdent(String, [TypeRef], span: Span)   // `Name<T, U>` in expression position — explicit type args for generic construction (M5 5.2.3)
    case member(Expr, String, span: Span)
    case implicitMember(String, span: Span)   // leading-dot `.case` — enum type inferred from context

    case call(Expr, [Arg], span: Span)
    case binary(BinOp, Expr, Expr, span: Span)
    case unary(UnaryOp, Expr, span: Span)
    case closure(params: [Param], ret: TypeRef?, body: Block, span: Span)
    case arrayLit([Expr], span: Span)          // [a, b, c] — an Array<T> literal
    case index(Expr, Expr, span: Span)         // a[i] — array subscript
    case taskStart(call: Expr, span: Span)     // task f(x) — runs the call on a new fiber, giving a Task

    // A placeholder for an expression the parser could not build from broken input.
    // Only produced during error recovery — a diagnostic is always reported alongside
    // it, and the driver stops before Sema when the parse sink holds errors.
    case error(span: Span)
}

public struct Arg {
    public let label: String?
    public let value: Expr

    public init(label: String? = nil, value: Expr) {
        self.label = label
        self.value = value
    }
}

public enum BinOp: Equatable, Codable {
    case add, sub, mul, div, mod   // on integers `+ - *` trap on overflow, `/ %` on a zero divisor and `min / -1`
    case wrapAdd, wrapSub, wrapMul // `&+ &- &*`: two's-complement wrapping
    case eq, neq, lt, gt, lte, gte
    case bitAnd, bitOr, bitXor
    case shl, shr                  // smart shifts: a count at or past the width gives 0 (or the sign), a negative one shifts back
    case maskShl, maskShr          // `&<< &>>`: the count masked to the width
    case and, or   // logical && / || — short-circuit; lowered to branches in SSAIRgen
    case range     // `..<`: always a call of an operator function (`Int`'s makes a `Range`), with no machine operation

    // The operator as a program writes it.
    public var spelling: String {
        switch self {
        case .add: return "+"
        case .sub: return "-"
        case .mul: return "*"
        case .div: return "/"
        case .mod: return "%"
        case .wrapAdd: return "&+"
        case .wrapSub: return "&-"
        case .wrapMul: return "&*"
        case .eq: return "=="
        case .neq: return "!="
        case .lt: return "<"
        case .gt: return ">"
        case .lte: return "<="
        case .gte: return ">="
        case .bitAnd: return "&"
        case .bitOr: return "|"
        case .bitXor: return "^"
        case .shl: return "<<"
        case .shr: return ">>"
        case .maskShl: return "&<<"
        case .maskShr: return "&>>"
        case .and: return "&&"
        case .or: return "||"
        case .range: return "..<"
        }
    }
}

// Prefix operators. `neg` (`-x`) and `not` (`!x`) and `bitNot` (`~x`). Lowered to binary
// forms in Sema (`0 - x`, `x == false`, `x ^ allOnes`), so no unary node reaches NOIR/SSAIR.
public enum UnaryOp: Equatable {
    case neg, not, bitNot
}

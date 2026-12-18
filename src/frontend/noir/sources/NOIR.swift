import ast
import support
// NOIR — the Nomu typed mid-level IR (structured; design: noir.md).
//
// Produced by the semantic pass (Sema) from the AST; codegen consumes it (T2).
// Structured — keeps `if`/`switch`/closures as nested nodes, not a CFG. Every
// expression and statement is a hybrid node: common `type`/`span` on a wrapper
// struct, variant data in a `kind` enum — so `expr.type`/`expr.span` are direct
// while matching on `.kind` stays exhaustive.

// A type's associated-type bindings (`type Element = Int`, task 118): its type parameters, and each associated type's
// binding, which may mention them.
public struct NOIRBindings {
    public let generics: [String]
    public let types: [String: Type]
    public init(generics: [String], types: [String: Type]) { self.generics = generics; self.types = types }
}

public struct NOIRModule {
    public let decls: [NOIRDecl]
    public let interfaces: [NOIRInterface]      // M5 A1.4: drives witness-table type emission
    public let conformances: [NOIRConformance]  // M5 A1.4: drives witness-table instance emission
    public let composites: [NOIRComposite]      // M5 A1.5b: composite (any A & B) witnesses to emit
    public let opaqueUnderlyings: [String: Type]   // M5 A3: opaque owner → hidden concrete underlying type
    // Imported methods inferred mutating in their producing module, keyed `origin@Type.method` (task
    // 100.4.3.5.2). Their bodies are stripped on import, so the consumer cannot re-infer mutating-ness;
    // the `.nmi` carries it (`InterfaceFunc.isMutating`) and it rides here to the caller mutable-receiver
    // check and the self-by-pointer ABI at the call site.
    public let externalMutatingMethods: Set<String>
    // Monomorphized type-instantiation name → its concrete type arguments (task 100.4.3.5.3.3), recorded
    // by `Monomorphize`. A method call on an imported generic type lands post-mono as a concrete
    // `util@Box<Int>` whose type args are otherwise only in the mangled name; the erased-method call
    // lowering reads them here to thread the type-argument VWTs through the witness ABI.
    public let monoTypeArgs: [String: [Type]]
    // Compiled-once dictionaries (task 251.2), set by `Monomorphize`: this module's recipes, for the `.nmi` and for
    // its erased bodies to find their words, and the instances its concrete calls need, by `dictionaryKey`.
    public var recipes: DictionaryRecipes? = nil
    public var dictionaries: [String: DictionaryInstance] = [:]

    // The function filling a static requirement, keyed `Type.requirement`, where it is not `Type.requirement` itself:
    // an operator function that is not its type's first of its operator (`Vec.$eq$1` for `Vec.$eq`). A static call
    // through a bound, specialized or through a witness, calls the function named here.
    public var staticWitnesses: [String: String] = [:]
    // The declaration each scalar has here, by the scalar's key (`Int` → `Int` in the prelude, `origin@Int` in a
    // module importing it): the conformer a witness table or a static call on the scalar names. Under `Array`, the
    // prelude's declaration of `Array` (`arrayDecl`), whose methods and conformances are every array's.
    public var scalarConformers: [String: String] = [:]
    public var arrayDecl: String? { scalarConformers["Array"] }
    // Each type's associated-type bindings (task 118), by the type's declaration name (a scalar's by its
    // declaration's): Monomorphize resolves a projection whose base it specialized through these.
    public var associatedBindings: [String: NOIRBindings] = [:]
    // Each interface's associated types and their bounds (task 118), by the interface then the associated type: a
    // compiled-once copy bounds a projection parameter by them.
    public var associatedTypeBounds: [String: [String: [String]]] = [:]

    public init(decls: [NOIRDecl], interfaces: [NOIRInterface] = [], conformances: [NOIRConformance] = [],
                composites: [NOIRComposite] = [], opaqueUnderlyings: [String: Type] = [:],
                externalMutatingMethods: Set<String> = [], monoTypeArgs: [String: [Type]] = [:],
                staticWitnesses: [String: String] = [:], scalarConformers: [String: String] = [:],
                associatedBindings: [String: NOIRBindings] = [:], associatedTypeBounds: [String: [String: [String]]] = [:]) {
        self.staticWitnesses = staticWitnesses
        self.scalarConformers = scalarConformers
        self.associatedBindings = associatedBindings
        self.associatedTypeBounds = associatedTypeBounds
        self.decls = decls
        self.interfaces = interfaces
        self.conformances = conformances
        self.composites = composites
        self.opaqueUnderlyings = opaqueUnderlyings
        self.externalMutatingMethods = externalMutatingMethods
        self.monoTypeArgs = monoTypeArgs
    }

    // The module with `decls` for its declarations and everything else as it was.
    public func replacingDecls(_ decls: [NOIRDecl]) -> NOIRModule {
        var m = NOIRModule(decls: decls, interfaces: interfaces, conformances: conformances, composites: composites,
                           opaqueUnderlyings: opaqueUnderlyings, externalMutatingMethods: externalMutatingMethods,
                           monoTypeArgs: monoTypeArgs, staticWitnesses: staticWitnesses,
                           scalarConformers: scalarConformers, associatedBindings: associatedBindings,
                           associatedTypeBounds: associatedTypeBounds)
        m.recipes = recipes
        m.dictionaries = dictionaries
        return m
    }
}

// A concrete type boxed as `any A & B` — codegen emits a composite witness struct (one
// witness-table pointer per interface) and an instance referencing the single witnesses.
public struct NOIRComposite {
    public let typeName: String
    public let typeKind: NamedKind
    public let interfaces: [String]   // canonical

    public init(typeName: String, typeKind: NamedKind, interfaces: [String]) {
        self.typeName = typeName; self.typeKind = typeKind; self.interfaces = interfaces
    }
}

// The requirement surface of an interface, resolved to types — enough for codegen to
// lay out a witness-table struct (a function-pointer slot per requirement, method then
// property accessors, then the reserved type-witness slot).
// A constraint-only interface (a non-covariant `Self`, or a static requirement) has no `any I` witness table, but a
// bound on it still dispatches through a compiled-once witness table, so it is listed too.
public struct NOIRInterface {
    public let name: String
    public let methods: [NOIRMethodReq]
    public let properties: [NOIRPropReq]
    public let bases: [String]   // M5 A1.4: transitive base interfaces — a witness carries a pointer to each, so `any B` upcasts to `any A`
    public let isConstraintOnly: Bool

    public init(name: String, methods: [NOIRMethodReq], properties: [NOIRPropReq], bases: [String],
                isConstraintOnly: Bool = false) {
        self.name = name; self.methods = methods; self.properties = properties; self.bases = bases
        self.isConstraintOnly = isConstraintOnly
    }
}

// `params` and `ret` read `Self` as the interface's existential, the `any I` witness ABI. `selfParams` and `selfRet`
// keep `Self` as `.selfType`, which the compiled-once witness ABI passes as the conformer's value buffer.
public struct NOIRMethodReq {
    public let name: String
    public let params: [Type]
    public let ret: Type
    public let selfParams: [Type]
    public let selfRet: Type
    public let isStatic: Bool   // a `static fun` requirement: its slot ignores `self`

    public init(name: String, params: [Type], ret: Type, selfParams: [Type]? = nil, selfRet: Type? = nil,
                isStatic: Bool = false) {
        self.name = name; self.params = params; self.ret = ret
        self.selfParams = selfParams ?? params; self.selfRet = selfRet ?? ret; self.isStatic = isStatic
    }
}

public struct NOIRPropReq {
    public let name: String
    public let type: Type
    public let isSettable: Bool
    public let selfType: Type   // `type` with `Self` kept, as `NOIRMethodReq.selfRet`

    public init(name: String, type: Type, isSettable: Bool, selfType: Type? = nil) {
        self.name = name; self.type = type; self.isSettable = isSettable; self.selfType = selfType ?? type
    }
}

// A checked conformance `T: I` — codegen emits one witness-table instance per entry.
public struct NOIRConformance {
    public let typeName: String
    public let typeKind: NamedKind
    public let interfaceName: String

    public init(typeName: String, typeKind: NamedKind, interfaceName: String) {
        self.typeName = typeName; self.typeKind = typeKind; self.interfaceName = interfaceName
    }
}

public enum NOIRDecl {
    case structDecl(NOIRStruct)
    case enumDecl(NOIREnum)
    case classDecl(NOIRClass)
    case actorDecl(NOIRActor)
    case funcDecl(NOIRFunc)
    case globalDecl(NOIRGlobal)
}

// A global: a module-private top-level `let` (`modules.md` §Initialization & entry point). Its value is
// folded at compile time (`isConstant`: built only from literals, arithmetic, struct and payload-free enum
// values, `RawPtr.null`, and other constant globals, which sema substitutes in) or computed once at startup.
public struct NOIRGlobal {
    public let name: String
    public let type: Type
    public let value: NOIRExpr
    public let isConstant: Bool
    public let span: Span

    public init(name: String, type: Type, value: NOIRExpr, isConstant: Bool, span: Span) {
        self.name = name; self.type = type; self.value = value; self.isConstant = isConstant; self.span = span
    }
}

// MARK: - Declarations

public struct NOIRField {
    public let name: String
    public let type: Type
    public let isMutable: Bool   // `var` vs `let` field; read by M5-C's deeply-immutable check
    public let span: Span
    // A field of a specialized generic type whose declared type mentions a type parameter. The value layout
    // places such fields last, in declared order, so erased code over the template finds the others at
    // constant offsets.
    public let fromTypeParameter: Bool
    public init(name: String, type: Type, isMutable: Bool, span: Span, fromTypeParameter: Bool = false) {
        self.name = name; self.type = type; self.isMutable = isMutable; self.span = span
        self.fromTypeParameter = fromTypeParameter
    }
}

public struct NOIRStruct {
    public let name: String
    public let generics: [NOIRGenericParam]   // M5 5.2.3: type parameters (empty for a non-generic type)
    public let fields: [NOIRField]
    public let methods: [NOIRFunc]   // T3: instance methods; each takes an implicit `self`
    public let span: Span
    public init(name: String, generics: [NOIRGenericParam] = [], fields: [NOIRField], methods: [NOIRFunc], span: Span) {
        self.name = name; self.generics = generics; self.fields = fields; self.methods = methods; self.span = span
    }
}

public struct NOIREnumCase {
    public let name: String
    public let fields: [NOIRField]
    public let span: Span

    public init(name: String, fields: [NOIRField], span: Span) {
        self.name = name; self.fields = fields; self.span = span
    }
}

public struct NOIREnum {
    public let name: String
    public let generics: [NOIRGenericParam]   // M5 5.2.3
    public let cases: [NOIREnumCase]
    public let methods: [NOIRFunc]   // T3: instance methods; each takes an implicit `self`
    public let span: Span
    public init(name: String, generics: [NOIRGenericParam] = [], cases: [NOIREnumCase], methods: [NOIRFunc], span: Span) {
        self.name = name; self.generics = generics; self.cases = cases; self.methods = methods; self.span = span
    }
}

public struct NOIRClass {
    public let name: String
    public let generics: [NOIRGenericParam]   // M5 5.2.3
    public let fields: [NOIRField]
    public let methods: [NOIRFunc]   // T3: instance methods; each takes an implicit `self`
    public let span: Span
    public init(name: String, generics: [NOIRGenericParam] = [], fields: [NOIRField], methods: [NOIRFunc], span: Span) {
        self.name = name; self.generics = generics; self.fields = fields; self.methods = methods; self.span = span
    }
}

public struct NOIRActorField {
    public let name: String
    public let type: Type
    public let initializer: NOIRExpr?
    public let span: Span

    public init(name: String, type: Type, initializer: NOIRExpr?, span: Span) {
        self.name = name; self.type = type; self.initializer = initializer; self.span = span
    }
}

public struct NOIRHandler {
    public let name: String
    public let params: [NOIRParam]
    public let returnType: Type       // .void if none declared
    public let body: [NOIRStmt]
    public let span: Span

    public init(name: String, params: [NOIRParam], returnType: Type, body: [NOIRStmt], span: Span) {
        self.name = name; self.params = params; self.returnType = returnType; self.body = body; self.span = span
    }
}

public struct NOIRActor {
    public let name: String
    public let fields: [NOIRActorField]
    public let handlers: [NOIRHandler]
    public let span: Span

    public init(name: String, fields: [NOIRActorField], handlers: [NOIRHandler], span: Span) {
        self.name = name; self.fields = fields; self.handlers = handlers; self.span = span
    }
}

public struct NOIRParam {
    public let label: String
    public let name: String
    public let type: Type
    public let span: Span

    public init(label: String, name: String, type: Type, span: Span) {
        self.label = label; self.name = name; self.type = type; self.span = span
    }
}

// A generic type parameter carried into codegen: its name and the interfaces it is bound to.
// Codegen adds a witness-table parameter per (param, bound) and dispatches requirement calls
// on a `.typeParam` receiver through it (M5 5.2.2).
public struct NOIRGenericParam {
    public let name: String
    public let bounds: [String]
    public let isShared: Bool   // `<shared T>` — codegen's fiber-capture check treats such a T as shareable (M5 5.3.2)
    // Set on a compiled-once copy's parameter that stands for a projection its body uses (`S.Iter`, task 118): the
    // caller's dictionary fills it with the conformer's binding, as it fills a declared parameter with an argument.
    public let projection: Type?
    public init(name: String, bounds: [String], isShared: Bool = false, projection: Type? = nil) {
        self.name = name; self.bounds = bounds; self.isShared = isShared; self.projection = projection
    }
}

public struct NOIRFunc {
    public let name: String
    public let generics: [NOIRGenericParam]   // M5 5.2.2: type parameters (empty for a non-generic function)
    public let params: [NOIRParam]
    public let returnType: Type       // .void if none declared
    public let body: [NOIRStmt]
    public let isMutating: Bool       // inferred: a method that mutates `self` (M4.11); false for free functions
    public let visibility: Visibility // a public generic function is also emitted erased (cross-module witness dispatch); internal generics stay monomorphized-only
    public let span: Span
    // A generic type's method from a conditional conformance (`extension Box: Equatable where T: Equatable`, task
    // 118.4.3): the interfaces its type's parameters must meet, by parameter. Monomorphize specializes it for an
    // instance only on demand; a compiled-once copy's dictionary holds the witness tables. Nil when unconditional.
    public let condition: [String: [String]]?

    public init(name: String, generics: [NOIRGenericParam] = [], params: [NOIRParam], returnType: Type,
                body: [NOIRStmt], isMutating: Bool, visibility: Visibility = .internal, span: Span,
                condition: [String: [String]]? = nil) {
        self.name = name
        self.generics = generics
        self.params = params
        self.returnType = returnType
        self.body = body
        self.isMutating = isMutating
        self.visibility = visibility
        self.span = span
        self.condition = condition
    }
}

// MARK: - Statements

public struct NOIRStmt {
    public let kind: StmtKind
    public let span: Span

    public init(kind: StmtKind, span: Span) {
        self.kind = kind; self.span = span
    }
}

public indirect enum StmtKind {
    case letBinding(name: String, isMutable: Bool, value: NOIRExpr)
    case fiberStart(call: NOIRExpr)
    case assign(target: NOIRExpr, value: NOIRExpr)
    case ret(NOIRExpr?)
    case ifStmt(cond: NOIRExpr, then: [NOIRStmt], else: [NOIRStmt]?)
    case whileStmt(cond: NOIRExpr, body: [NOIRStmt])
    case breakStmt
    case continueStmt
    case switchStmt(NOIRSwitch)
    case exprStmt(NOIRExpr)
}

public struct NOIRSwitch {
    public let subject: NOIRExpr
    public let arms: [NOIRCaseArm]

    public init(subject: NOIRExpr, arms: [NOIRCaseArm]) {
        self.subject = subject; self.arms = arms
    }
}

public struct NOIRCaseArm {
    public let caseName: String
    public let bindings: [NOIRBinding]   // payload bindings, each with its resolved type
    public let body: [NOIRStmt]
    public let span: Span

    public init(caseName: String, bindings: [NOIRBinding], body: [NOIRStmt], span: Span) {
        self.caseName = caseName; self.bindings = bindings; self.body = body; self.span = span
    }
}

public struct NOIRBinding {
    public let name: String
    public let type: Type

    public init(name: String, type: Type) {
        self.name = name; self.type = type
    }
}

// MARK: - Expressions

public struct NOIRExpr {
    public let type: Type
    public let span: Span
    public let kind: ExprKind

    public init(type: Type, span: Span, kind: ExprKind) {
        self.type = type; self.span = span; self.kind = kind
    }

    // The builtin marking an index whose bounds the standard library has already tested (`xs.uncheckedElement(at:)`):
    // `a[__uncheckedIndex(i)]` reads element `i` with no bounds check.
    public static let uncheckedIndex = "__uncheckedIndex"

    // The builtins around a `for` loop over an array (`ForLoops`). `__loopSequence(e, bodyWrites)` is the array the
    // loop's iterator holds: lent for the loop when `e` reads a place other code can reach, the array itself when the
    // body writes nothing `e` is read from (`bodyWrites` false), and otherwise a copy, which marks it shared.
    // `__loopSequenceEnd()` follows the loop and ends its lend; a `return` inside the loop ends it too.
    public static let loopSequence = "__loopSequence"
    public static let loopSequenceEnd = "__loopSequenceEnd"
}

public indirect enum ExprKind {
    case intLit(Int)
    case doubleLit(Double)
    case boolLit(Bool)
    case stringLit(String)
    case varRef(String)                                 // resolved local / param / function name
    case globalRef(String)                              // a read of a global (NOIRGlobal) of this module
    case fieldAccess(base: NOIRExpr, field: String)
    case construct(typeName: String, args: [NOIRArg])     // struct / class / actor construction
    case enumInit(typeName: String, caseName: String, args: [NOIRArg])    // enum value construction (M4.10)
    // actor sends (T3: type methods); `typeArgs` a generic method's own type arguments, until monomorphization names
    // its specialization (`map<String>`)
    case methodCall(receiver: NOIRExpr, method: String, args: [NOIRExpr], typeArgs: [Type] = [])
    case call(callee: NOIRExpr, args: [NOIRArg], typeArgs: [Type])   // function / builtin call; typeArgs non-empty for a generic call (M5 5.2.2)
    case staticCall(onType: Type, method: String, args: [NOIRExpr])   // `T.m(…)` static interface-requirement dispatch; mono resolves `onType` to a concrete conformer and lowers to a direct `call`
    case binary(BinOp, NOIRExpr, NOIRExpr)
    case closure(params: [NOIRParam], body: [NOIRStmt])
    case box(value: NOIRExpr, interfaces: [String])       // M5 A1.4/A1.5b: wrap a conformer as `any I` / `any A & B`
    case arrayLit(elements: [NOIRExpr])                   // [a, b, c] — build an Array<T>; `type` is `.array(T)` (M6)
    case index(base: NOIRExpr, idx: NOIRExpr)               // a[i] — array subscript read; `type` is the element T (M6); an `idx` that is a call of `NOIRExpr.uncheckedIndex` reads with no bounds check
    // `task f(x)`: `make` builds the `Task`, bound to `binder`. A new fiber runs `call`, binds its result to
    // `binder.v` (unless it is void), then runs `fulfill`, which stores it. The call's arguments and receiver are
    // evaluated at the site. The expression's value is the `Task`.
    case taskStart(binder: String, make: NOIRExpr, call: NOIRExpr, fulfill: NOIRExpr)
    case funcRef(name: String)                              // the C-ABI code address of a top-level non-capturing `fun` as a `RawPtr` (task 128.2, Runtime.ofFunc). A runtime-tier primitive for handing an entry point to the asm floor / pthread_create; not first-class functions (task 128 note).
}

public struct NOIRArg {
    public let label: String?
    public let value: NOIRExpr

    public init(label: String?, value: NOIRExpr) {
        self.label = label; self.value = value
    }
}

// MARK: - Serialization (`.bir` body IR, task 100.5.1)
//
// Synthesized `Codable` over the NOIR tree, so a generic template's body can be serialized by a producer
// and re-decoded by a consumer for cross-module specialization. Declared in this file so the synthesis
// applies; `Span` carries only its offsets across the boundary (Span.swift), and `Type` rides its own
// synthesized conformance. JSON is the interim wire form (as with the `.nmi`); a bespoke binary is task
// 162. The whole module is Codable, but only the generic decls a `.bir` ships are actually serialized.

extension NOIRModule: Codable {}
extension NOIRBindings: Codable {}
extension NOIRComposite: Codable {}
extension NOIRInterface: Codable {}
extension NOIRMethodReq: Codable {}
extension NOIRPropReq: Codable {}
extension NOIRConformance: Codable {}
extension NOIRDecl: Codable {}
extension NOIRField: Codable {}
extension NOIRStruct: Codable {}
extension NOIREnumCase: Codable {}
extension NOIREnum: Codable {}
extension NOIRClass: Codable {}
extension NOIRActorField: Codable {}
extension NOIRHandler: Codable {}
extension NOIRActor: Codable {}
extension NOIRParam: Codable {}
extension NOIRGenericParam: Codable {}
extension NOIRFunc: Codable {}
extension NOIRGlobal: Codable {}
extension NOIRStmt: Codable {}
extension StmtKind: Codable {}
extension NOIRSwitch: Codable {}
extension NOIRCaseArm: Codable {}
extension NOIRBinding: Codable {}
extension NOIRExpr: Codable {}
extension ExprKind: Codable {}
extension NOIRArg: Codable {}

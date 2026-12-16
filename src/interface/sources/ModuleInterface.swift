import noir
import ast
import support
import modules
import parse
import facts
import Foundation

private let zeroSpan = Span(startOffset: -1, endOffset: -1, map: nil)

// Reconstruct external (body-free) declarations from an imported interface, for the consumer's Sema
// (task 100.4.2). Types are re-parsed from their `.nmi` text through the real parser — no second
// grammar. Everything is `public` (only public symbols reach a `.nmi`).
//
// The `.nmi` carries the full surface (task 100.4.1): enums, generics + bounds, methods, computed
// properties, conformances, interfaces. Reconstruction covers: struct / class / enum types (including
// **generic** types, task 100.4.3.1 — the consumer monomorphizes their layout locally), free functions
// (generic included, via the erased witness-dispatch path), and **non-static, non-generic instance
// methods** on imported types (task 100.4.3.5 increment A — body-free, the call links to the producer's
// symbol). Still deferred: static and **generic** methods / methods on generic types (the erased-method
// path), and computed-property requirements on imported types.
public func interfaceToDecls(_ iface: ModuleInterface) -> [TopDecl] {
    func typeRef(_ s: String) -> TypeRef { parseTypeText(s) ?? TypeRef(name: s, span: zeroSpan) }
    func field(_ f: InterfaceField) -> VarField {
        VarField(name: f.name, type: typeRef(f.type), isMutable: f.isMutable, span: zeroSpan)
    }
    // Reconstruct a type's generic parameters + bounds (task 100.4.3.1), so an imported generic type is
    // monomorphized locally by the consumer just like an own-module one.
    func generics(_ gs: [InterfaceGeneric]) -> [GenericParam] {
        gs.map { GenericParam(name: $0.name, bounds: $0.bounds.map { Conformance(name: $0, span: zeroSpan) },
                              isShared: $0.isShared, span: zeroSpan) }
    }

    // Reconstruct a non-static, non-generic instance method as a body-free `FuncDecl` (task 100.4.3.5):
    // enough for the consumer's Sema to resolve and type-check `x.m()`; the body lives in the producer
    // and the call links to its symbol. Static methods (free-function-shaped) and generic methods (the
    // erased-method path) are skipped here — increment A is non-generic instance methods.
    func method(_ m: InterfaceFunc) -> FuncDecl? {
        guard !m.isStatic else { return nil }
        return FuncDecl(name: m.name,
                        generics: generics(m.generics),
                        params: m.params.map { Param(label: $0.label, name: $0.name, type: typeRef($0.type), span: zeroSpan) },
                        returnType: m.ret.map(typeRef), body: [], isStatic: false,
                        whereClauses: whereClauses(m.whereClauses), visibility: .public, span: zeroSpan)
    }

    // Associated types (task 118): a signature's `where` clause, a type's bindings.
    func whereClauses(_ ws: [InterfaceWhere]?) -> [WhereClause] {
        (ws ?? []).map { w in
            if let rhs = w.rhs { return .sameType(typeRef(w.lhs), typeRef(rhs), span: zeroSpan) }
            return .conformance(typeRef(w.lhs), (w.bounds ?? []).map { Conformance(name: $0, span: zeroSpan) }, span: zeroSpan)
        }
    }
    func bindings(_ bs: [InterfaceBinding]?) -> [TypeBinding] {
        (bs ?? []).map { TypeBinding(name: $0.name, type: typeRef($0.type), span: zeroSpan) }
    }

    // Reconstruct a `static fun` member on an imported type (task 100.4.3.5.4) as a body-free static
    // `FuncDecl`. A static method is free-function-shaped — the producer emits it as a free function
    // `Type.method`, so a consumer's `Type.method(…)` call links to that symbol like an imported free
    // function. The consumer's Sema registers it (for `Type.method` resolution and its signature); the
    // body lives in the producer. Generic static methods (own type params) ride task 170.
    func staticMethod(_ m: InterfaceFunc) -> FuncDecl? {
        guard m.isStatic else { return nil }
        return FuncDecl(name: m.name,
                        generics: generics(m.generics),
                        params: m.params.map { Param(label: $0.label, name: $0.name, type: typeRef($0.type), span: zeroSpan) },
                        returnType: m.ret.map(typeRef), body: [], isStatic: true,
                        whereClauses: whereClauses(m.whereClauses), visibility: .public, span: zeroSpan)
    }

    // Reconstruct a computed property on an imported type (task 100.4.3.5.4) as a body-free
    // `ComputedProperty`: the consumer's `registerProps` records its type + settability so `x.p` / `x.p = v`
    // type-check and lower to accessor calls (`p.get` / `p.set`), which link to the producer's accessor
    // symbols — the same model as an imported instance method. Only the signature matters; the accessor
    // bodies live in the producer, so getter/setter blocks are empty placeholders.
    func property(_ p: InterfaceProperty) -> ComputedProperty {
        ComputedProperty(name: p.name, type: typeRef(p.type), getter: [],
                         setter: p.isSettable ? Setter(paramName: "value", body: []) : nil, span: zeroSpan)
    }

    var out: [TopDecl] = []
    // Imported interfaces (task 100.4.3.3.3): a consumer needs the requirement surface to conform its own
    // types to an imported interface and to bound-check a call to an imported generic. Bodies don't cross,
    // so a defaulted requirement reconstructs with an empty placeholder body (enough for conformance
    // checking that a default exists; invoking an imported default is a separate, deferred concern).
    for p in iface.interfaces {
        let methods = p.methods.map { m in
            InterfaceMethod(name: m.name, params: m.params.map { Param(label: $0.label, name: $0.name, type: typeRef($0.type), span: zeroSpan) },
                            returnType: m.ret.map(typeRef), defaultBody: m.hasDefault ? [] : nil,
                            isStatic: m.isStatic, span: zeroSpan)
        }
        let props = p.properties.map { InterfacePropertyReq(name: $0.name, type: typeRef($0.type), isSettable: $0.isSettable, span: zeroSpan) }
        let associated = (p.associatedTypes ?? []).map {
            AssociatedTypeDecl(name: $0.name, bounds: $0.bounds.map { Conformance(name: $0, span: zeroSpan) },
                               whereClauses: whereClauses($0.whereClauses), span: zeroSpan)
        }
        out.append(.interfaceDecl(InterfaceDecl(name: p.name, refines: p.refines.map { Conformance(name: $0, span: zeroSpan) },
                                                methods: methods, properties: props, associatedTypes: associated,
                                                visibility: .public, span: zeroSpan)))
    }
    func conformances(_ names: [String], _ conditions: [String: [InterfaceWhere]]? = nil) -> [Conformance] {
        names.map { Conformance(name: $0, span: zeroSpan, whereClauses: whereClauses(conditions?[$0])) }
    }
    for t in iface.types {
        let fields = t.fields.map(field)
        let methods = t.methods.compactMap(method) + t.methods.compactMap(staticMethod)
        let properties = t.properties.map(property)
        if t.keyword == "class" {
            out.append(.classDecl(ClassDecl(name: t.name, generics: generics(t.generics), fields: fields, properties: properties,
                                            methods: methods, conformances: conformances(t.conformances, t.conditions),
                                            typeBindings: bindings(t.typeBindings), whereClauses: whereClauses(t.whereClauses),
                                            visibility: .public, span: zeroSpan)))
        } else {
            out.append(.structDecl(StructDecl(name: t.name, generics: generics(t.generics), fields: fields, properties: properties,
                                              methods: methods, conformances: conformances(t.conformances, t.conditions),
                                              typeBindings: bindings(t.typeBindings), whereClauses: whereClauses(t.whereClauses),
                                              visibility: .public, span: zeroSpan)))
        }
    }
    for e in iface.enums {
        let cases = e.cases.map { EnumCaseDecl(name: $0.name, fields: $0.fields.map(field), span: zeroSpan) }
        out.append(.enumDecl(EnumDecl(name: e.name, generics: generics(e.generics), cases: cases, properties: e.properties.map(property),
                                      methods: e.methods.compactMap(method) + e.methods.compactMap(staticMethod), conformances: conformances(e.conformances, e.conditions),
                                      typeBindings: bindings(e.typeBindings), whereClauses: whereClauses(e.whereClauses),
                                      visibility: .public, span: zeroSpan)))
    }
    // Free functions, generic included. A generic function reconstructs with its type parameters +
    // bounds so a consumer's call type-checks; it stays external (Sema marks it, never lowering its
    // empty body into the module — so monomorphization never sees it to clone), and a call is emitted
    // through the erased witness-dispatch ABI to the producer's compiled-once symbol (task 100.4.3.4).
    for f in iface.functions {
        let params = f.params.map { Param(label: $0.label, name: $0.name, type: typeRef($0.type), span: zeroSpan) }
        out.append(.funcDecl(FuncDecl(name: f.name, generics: generics(f.generics), params: params,
                                      returnType: f.ret.map(typeRef), body: [], isStatic: false,
                                      whereClauses: whereClauses(f.whereClauses), visibility: .public, span: zeroSpan)))
    }
    return out
}

// A module's public interface (task 100.4.1) — the body-free surface a consumer compiles against.
// Serialized as JSON for now: textual and inspectable, and it round-trips for free (the bespoke binary
// is task 162). Carries the declaration/signature surface: struct/class/enum types (with generics,
// fields, computed properties, methods, conformances), interfaces (requirements), and free functions.
// Per-type layout + GC pointer-map (task 100.4.7) and body-derived contract facts (mutating-ness /
// shareability, task 100.4.5) are added when those phases land.

public struct ModuleInterface: Codable, Equatable {
    public var package: String
    public var modulePath: [String]
    public var types: [InterfaceType]
    public var enums: [InterfaceEnum]
    public var interfaces: [InterfaceProtocol]
    public var functions: [InterfaceFunc]
    // Modules this one re-exports via `public import` (task 100.2.4). A consumer follows these to admit
    // the re-exported modules' public surfaces into its own, each keeping its origin module's identity
    // (so a re-exported call still links to the true producer). Recorded here so re-export resolution is
    // interface-mediated — a downstream sees the edge without the re-exporter's source.
    public var reexports: [InterfaceRef]
    // The origin of each **foreign** type named in this interface's signatures (task 174.7): bare type name
    // → the canonical origin (`workspace/…/module`) of the module that defines it, resolved in the producer,
    // which knows its own imports. Type text stays bare (`Option<String>`); a consumer encodes each listed
    // name to `origin@name`, the same identity the defining module's own types get, so a signature can name a
    // type from a third module. Unlisted names are the module's own types, builtins and generic parameters.
    // A name that resolves to more than one module in the producer is left out. Optional so an older `.nmi`
    // still decodes.
    public var foreignTypes: [String: String]?
    // What each compiled-once generic's dictionary must hold, with the layouts those needs name (task 251.2). Only
    // a caller knows the concrete types, so the producer writes this down and the caller fills it in. Absent when
    // no generic needs anything.
    public var dictionaries: DictionaryRecipes?
    public init(package: String, modulePath: [String], types: [InterfaceType],
                enums: [InterfaceEnum] = [], interfaces: [InterfaceProtocol] = [],
                functions: [InterfaceFunc], reexports: [InterfaceRef] = []) {
        self.package = package; self.modulePath = modulePath; self.types = types
        self.enums = enums; self.interfaces = interfaces; self.functions = functions
        self.reexports = reexports
    }
}

// Every type name an interface's signatures mention (fields, parameters, returns, properties, enum payloads),
// walking generic arguments and function types. Generic parameter names are excluded. The producer resolves
// the foreign ones into `foreignTypes` (task 174.7).
public func signatureTypeNames(_ iface: ModuleInterface) -> Set<String> {
    var names = Set<String>()
    func walk(_ t: TypeRef?) {
        guard let t else { return }
        // A dotted path in a `.nmi` is a projection through associated types (task 118), naming no type.
        if t.qualifier != nil { return }
        t.existentialFixed?.forEach { walk($0.type) }   // `any I<A = T>`'s fixed types
        if t.existentialOf == nil && t.opaqueOf == nil && t.fn == nil { names.insert(t.name) }
        t.genericArgs?.forEach(walk)
        if let fn = t.fn { fn.params.forEach(walk); walk(fn.ret) }
    }
    func text(_ s: String?) { if let s, let t = parseTypeText(s) { walk(t) } }
    func fn(_ f: InterfaceFunc) {
        f.params.forEach { text($0.type) }; text(f.ret)
        f.whereClauses?.forEach { text($0.lhs); text($0.rhs) }
    }
    var generics = Set<String>()
    for f in iface.functions { fn(f); generics.formUnion(f.generics.map(\.name)) }
    for t in iface.types {
        generics.formUnion(t.generics.map(\.name))
        t.fields.forEach { text($0.type) }; t.properties.forEach { text($0.type) }
        for m in t.methods { fn(m); generics.formUnion(m.generics.map(\.name)) }
    }
    for e in iface.enums {
        generics.formUnion(e.generics.map(\.name))
        e.cases.forEach { $0.fields.forEach { text($0.type) } }; e.properties.forEach { text($0.type) }
        for m in e.methods { fn(m); generics.formUnion(m.generics.map(\.name)) }
    }
    for p in iface.interfaces {
        p.methods.forEach { m in m.params.forEach { text($0.type) }; text(m.ret) }
        p.properties.forEach { text($0.type) }
        generics.formUnion((p.associatedTypes ?? []).map(\.name))   // an associated type named bare
    }
    for t in iface.types {
        t.typeBindings?.forEach { text($0.type) }; t.whereClauses?.forEach { text($0.lhs); text($0.rhs) }
    }
    for e in iface.enums {
        e.typeBindings?.forEach { text($0.type) }; e.whereClauses?.forEach { text($0.lhs); text($0.rhs) }
    }
    return names.subtracting(generics)
}

// A reference to another module's interface: its package + relative module path (task 100.2.4).
public struct InterfaceRef: Codable, Equatable {
    public var package: String
    public var modulePath: [String]
    public init(package: String, modulePath: [String]) { self.package = package; self.modulePath = modulePath }
}

// A generic type parameter with its interface bounds (task 100.4.1). Position is significant, so the
// generics list keeps declared order. `bounds` are interface names, name-sorted.
public struct InterfaceGeneric: Codable, Equatable {
    public var name: String; public var bounds: [String]; public var isShared: Bool
    public init(name: String, bounds: [String], isShared: Bool) {
        self.name = name; self.bounds = bounds; self.isShared = isShared
    }
}

// A free function or a type's method. `generics` is empty for a non-generic function; `isStatic` marks a
// `static fun` member (never set on a free function).
public struct InterfaceFunc: Codable, Equatable {
    public var name: String; public var generics: [InterfaceGeneric]
    public var params: [InterfaceParam]; public var ret: String?; public var isStatic: Bool
    // Inferred mutating-ness, sourced from the fact store at emit (task 164.4 / 100.4.3.5 task B). A
    // consumer calling this method needs a mutable receiver. Optional so a `.nmi` written before this
    // field decodes as "unknown" rather than failing (the `.nmi` is build-internal and regenerated).
    public var isMutating: Bool?
    // The declared visibility of a **free function** (task 187.4.4). `public` is admitted by any consumer;
    // `package` only by a consumer in the same package; `internal` only by a white-box test importer. Unset
    // on a method (its exposure follows its owning type) and on an older `.nmi` — both read as `public`.
    public var visibility: Visibility?
    // Its `where` clause (task 118); nil when it has none, and on an older `.nmi`.
    public var whereClauses: [InterfaceWhere]?
    public init(name: String, generics: [InterfaceGeneric] = [], params: [InterfaceParam],
                ret: String?, isStatic: Bool = false, isMutating: Bool? = nil, visibility: Visibility? = nil,
                whereClauses: [InterfaceWhere]? = nil) {
        self.name = name; self.generics = generics; self.params = params; self.ret = ret; self.isStatic = isStatic
        self.isMutating = isMutating; self.visibility = visibility; self.whereClauses = whereClauses
    }
}
// A `where` constraint (task 118): a same type (`rhs` set) or a conformance (`bounds` set), its types as text.
public struct InterfaceWhere: Codable, Equatable {
    public var lhs: String; public var rhs: String?; public var bounds: [String]?
    public init(lhs: String, rhs: String? = nil, bounds: [String]? = nil) { self.lhs = lhs; self.rhs = rhs; self.bounds = bounds }
}
// An associated type an interface declares, with its bounds, and a conformer's binding of one (task 118).
public struct InterfaceAssociatedType: Codable, Equatable {
    public var name: String; public var bounds: [String]
    public var whereClauses: [InterfaceWhere]?   // its constraints on the interface's associated types (118.4.2)
    public init(name: String, bounds: [String], whereClauses: [InterfaceWhere]? = nil) {
        self.name = name; self.bounds = bounds; self.whereClauses = whereClauses
    }
}
public struct InterfaceBinding: Codable, Equatable {
    public var name: String; public var type: String
    public init(name: String, type: String) { self.name = name; self.type = type }
}
public struct InterfaceParam: Codable, Equatable {
    public var label: String; public var name: String; public var type: String
    public init(label: String, name: String, type: String) { self.label = label; self.name = name; self.type = type }
}
// A computed property on a type, or a property requirement on an interface. `isSettable` is `{ get set }`
// vs `{ get }` — it also determines whether a `name.set` witness slot exists. `getterMutating` /
// `setterMutating` carry the accessor's inferred mutating-ness (task 100.4.3.5.4), so a consumer calling
// `x.p` / `x.p = v` across a boundary passes `self` by the same ABI the producer compiled the accessor
// with (a setter that writes a stored field is mutating → self-by-pointer). Optional so a `.nmi` written
// before the field — or an interface *requirement*, which has no body — decodes as "unknown".
public struct InterfaceProperty: Codable, Equatable {
    public var name: String; public var type: String; public var isSettable: Bool
    public var getterMutating: Bool?; public var setterMutating: Bool?
    public init(name: String, type: String, isSettable: Bool,
                getterMutating: Bool? = nil, setterMutating: Bool? = nil) {
        self.name = name; self.type = type; self.isSettable = isSettable
        self.getterMutating = getterMutating; self.setterMutating = setterMutating
    }
}
// A struct or class type (`keyword`). Carries its generic parameters, stored fields (declared order —
// layout-significant), computed properties, methods, and the interfaces it conforms to.
public struct InterfaceType: Codable, Equatable {
    public var keyword: String; public var name: String; public var generics: [InterfaceGeneric]
    public var fields: [InterfaceField]; public var properties: [InterfaceProperty]
    public var methods: [InterfaceFunc]; public var conformances: [String]
    // The type's declared visibility (task 187.4.4); nil (an older `.nmi`) reads as `public`.
    public var visibility: Visibility?
    // Its associated-type bindings (task 118), name-sorted; nil when it has none.
    public var typeBindings: [InterfaceBinding]?
    public var whereClauses: [InterfaceWhere]?   // its `where` clause (task 118); nil when it has none
    // Each conditional conformance's condition, by interface (task 118.4.3); nil when it has none.
    public var conditions: [String: [InterfaceWhere]]?
    public init(keyword: String, name: String, generics: [InterfaceGeneric] = [], fields: [InterfaceField],
                properties: [InterfaceProperty] = [], methods: [InterfaceFunc] = [], conformances: [String] = [],
                visibility: Visibility? = nil, typeBindings: [InterfaceBinding]? = nil, whereClauses: [InterfaceWhere]? = nil,
                conditions: [String: [InterfaceWhere]]? = nil) {
        self.keyword = keyword; self.name = name; self.generics = generics; self.fields = fields
        self.properties = properties; self.methods = methods; self.conformances = conformances
        self.visibility = visibility; self.typeBindings = typeBindings; self.whereClauses = whereClauses
        self.conditions = conditions
    }
}
public struct InterfaceField: Codable, Equatable {
    public var name: String; public var type: String; public var isMutable: Bool
    public init(name: String, type: String, isMutable: Bool) {
        self.name = name; self.type = type; self.isMutable = isMutable
    }
}
// An enum type. Cases keep declared order (discriminant-significant); their payloads are labelled fields.
public struct InterfaceEnum: Codable, Equatable {
    public var name: String; public var generics: [InterfaceGeneric]; public var cases: [InterfaceCase]
    public var properties: [InterfaceProperty]; public var methods: [InterfaceFunc]; public var conformances: [String]
    // The enum's declared visibility (task 187.4.4); nil (an older `.nmi`) reads as `public`.
    public var visibility: Visibility?
    public var typeBindings: [InterfaceBinding]?   // as `InterfaceType`'s (task 118)
    public var whereClauses: [InterfaceWhere]?
    public var conditions: [String: [InterfaceWhere]]?   // as `InterfaceType`'s (task 118.4.3)
    public init(name: String, generics: [InterfaceGeneric] = [], cases: [InterfaceCase],
                properties: [InterfaceProperty] = [], methods: [InterfaceFunc] = [], conformances: [String] = [],
                visibility: Visibility? = nil, typeBindings: [InterfaceBinding]? = nil, whereClauses: [InterfaceWhere]? = nil,
                conditions: [String: [InterfaceWhere]]? = nil) {
        self.name = name; self.generics = generics; self.cases = cases
        self.properties = properties; self.methods = methods; self.conformances = conformances
        self.visibility = visibility; self.typeBindings = typeBindings; self.whereClauses = whereClauses
        self.conditions = conditions
    }
}
public struct InterfaceCase: Codable, Equatable {
    public var name: String; public var fields: [InterfaceField]
    public init(name: String, fields: [InterfaceField]) { self.name = name; self.fields = fields }
}
// An interface (protocol). `refines` are base interfaces. `methods`/`properties` are the requirements,
// name-sorted; the witness-table slot order is derived from them by the pinned rule (slot keys `name`,
// `name.get`, `name.set` in lexicographic order — see task 100.4.1). `hasDefault` marks a method a
// conformer may omit (an overridable default).
public struct InterfaceProtocol: Codable, Equatable {
    public var name: String; public var refines: [String]
    public var methods: [InterfaceMethodReq]; public var properties: [InterfaceProperty]
    // The interface's declared visibility (task 187.4.4); nil (an older `.nmi`) reads as `public`.
    public var visibility: Visibility?
    // Its associated types (task 118), name-sorted; nil when it declares none.
    public var associatedTypes: [InterfaceAssociatedType]?
    public init(name: String, refines: [String] = [], methods: [InterfaceMethodReq] = [],
                properties: [InterfaceProperty] = [], visibility: Visibility? = nil,
                associatedTypes: [InterfaceAssociatedType]? = nil) {
        self.name = name; self.refines = refines; self.methods = methods; self.properties = properties
        self.visibility = visibility; self.associatedTypes = associatedTypes
    }
}
public struct InterfaceMethodReq: Codable, Equatable {
    public var name: String; public var params: [InterfaceParam]; public var ret: String?
    public var isStatic: Bool; public var hasDefault: Bool
    public init(name: String, params: [InterfaceParam], ret: String?, isStatic: Bool, hasDefault: Bool) {
        self.name = name; self.params = params; self.ret = ret; self.isStatic = isStatic; self.hasDefault = hasDefault
    }
}

// MARK: - Emit

private func renderGenerics(_ gs: [GenericParam]) -> [InterfaceGeneric] {
    gs.map { InterfaceGeneric(name: $0.name, bounds: $0.bounds.map(\.name).sorted(), isShared: $0.isShared) }
}
// `heads` names what a dotted type may project from in the declaration (its type parameters, an interface's `Self` and
// associated types), so a projection keeps its path (task 118); any other qualifier is a module's and is dropped.
private func renderParams(_ ps: [Param], _ heads: Set<String> = []) -> [InterfaceParam] {
    ps.map { InterfaceParam(label: $0.label, name: $0.name, type: renderType($0.type, heads)) }
}
private func renderWhere(_ cs: [WhereClause], _ heads: Set<String>) -> [InterfaceWhere]? {
    guard !cs.isEmpty else { return nil }
    return cs.map { c in
        switch c {
        case .sameType(let l, let r, _): return InterfaceWhere(lhs: renderType(l, heads), rhs: renderType(r, heads))
        case .conformance(let t, let bounds, _): return InterfaceWhere(lhs: renderType(t, heads), bounds: bounds.map(\.name))
        }
    }
}
private func renderBindings(_ bs: [TypeBinding], _ heads: Set<String>) -> [InterfaceBinding]? {
    guard !bs.isEmpty else { return nil }
    return bs.map { InterfaceBinding(name: $0.name, type: renderType($0.type, heads)) }.sorted { $0.name < $1.name }
}
// A public type exports all of its members (pinned policy, task 100.4.1). Methods are name-sorted for
// determinism; a static method carries `isStatic`. Methods of one name keep their declaration order, which
// numbers a type's operator functions of one operator (`OperatorFunction.symbols`) the same in an importer.
private func renderMethods(_ owner: String, _ ms: [FuncDecl], _ facts: FactStore, typeHeads: Set<String> = []) -> [InterfaceFunc] {
    ms.enumerated().sorted { ($0.element.name, $0.offset) < ($1.element.name, $1.offset) }.map(\.element)
      .map { m in
          let heads = typeHeads.union(m.generics.map(\.name))
          return InterfaceFunc(name: m.name, generics: renderGenerics(m.generics), params: renderParams(m.params, heads),
                               ret: m.returnType.map { renderType($0, heads) }, isStatic: m.isStatic,
                               isMutating: facts.facts(for: SymbolID("\(owner).\(m.name)"))?.abi.mutating,
                               whereClauses: renderWhere(m.whereClauses, heads)) }
}
private func renderProperties(_ owner: String, _ ps: [ComputedProperty], _ facts: FactStore, heads: Set<String> = []) -> [InterfaceProperty] {
    ps.map {
        InterfaceProperty(name: $0.name, type: renderType($0.type, heads), isSettable: $0.setter != nil,
            getterMutating: facts.facts(for: SymbolID("\(owner).\($0.name).get"))?.abi.mutating,
            setterMutating: $0.setter != nil ? facts.facts(for: SymbolID("\(owner).\($0.name).set"))?.abi.mutating : nil)
    }.sorted { $0.name < $1.name }
}
private func renderCases(_ cs: [EnumCaseDecl], _ heads: Set<String> = []) -> [InterfaceCase] {
    cs.map { c in InterfaceCase(name: c.name,
        fields: c.fields.map { InterfaceField(name: $0.name, type: renderType($0.type, heads), isMutable: $0.isMutable) }) }
}
private func renderConformances(_ cs: [Conformance]) -> [String] { cs.map(\.name).sorted() }
private func renderConditions(_ cs: [Conformance], _ heads: Set<String>) -> [String: [InterfaceWhere]]? {
    var out: [String: [InterfaceWhere]] = [:]
    for c in cs { if let w = renderWhere(c.whereClauses, heads) { out[c.name] = w } }
    return out.isEmpty ? nil : out
}

// Build the interface of one module from the merged program: its `public` declarations whose file lies
// in the module's directory. Deterministic — top-level declarations are name-sorted, as are the
// order-insensitive members (see the pinned conventions in task 100.4.1).
//
// `whiteBox` widens the published surface to the module's `internal` and `package` declarations too
// (everything but `private`), for a module reached through a `test import` (modules.md §Tests). A test
// module then sees its target's non-public API; non-public symbols already carry external linkage in the
// target's object, so admitting them to the interface is the whole mechanism.
//
// `module` is the module's workspace-relative identity (task 187.3) and `moduleIDRoot` the root that
// identity is measured from (the workspace root), so `inModule` and the recorded `modulePath` are keyed
// the same way the compile graph is. `reexportModulePath` resolves a `public import` to the re-exported
// module's identity components (the driver owns cross-package resolution); a nil result skips that import.
// `modulePath` is the module's canonical identity; `ownFiles` are its source files (a declaration from any
// other file, such as a prepended prelude, stays out of the interface).
public func buildInterface(_ program: Program, package: String, modulePath: [String], ownFiles: Set<String>,
                           facts: FactStore = FactStore(), whiteBox: Bool = false,
                           reexportModulePath: (ImportDecl) -> [String]? = { _ in nil }) -> ModuleInterface {
    func inModule(_ span: Span) -> Bool { ownFiles.contains(span.file) }
    // What crosses the module boundary (task 187.4.4): `public` + `package` normally, widened to `internal`
    // for a white-box `test import` target. Each decl is tagged with its visibility so the consumer admits
    // it only where the tier allows — a cross-package consumer takes `public` only; a same-package sibling
    // also takes `package`; a white-box test importer also takes `internal`. `private` never crosses.
    func exported(_ v: Visibility) -> Bool { whiteBox ? v >= .internal : v >= .package }

    var types: [InterfaceType] = []
    var enums: [InterfaceEnum] = []
    var interfaces: [InterfaceProtocol] = []
    var funcs: [InterfaceFunc] = []
    for decl in program.decls {
        switch decl {
        case .funcDecl(let f) where exported(f.visibility) && inModule(f.span):
            let heads = Set(f.generics.map(\.name))
            funcs.append(InterfaceFunc(name: f.name, generics: renderGenerics(f.generics),
                params: renderParams(f.params, heads), ret: f.returnType.map { renderType($0, heads) }, visibility: f.visibility,
                whereClauses: renderWhere(f.whereClauses, heads)))
        case .structDecl(let s) where exported(s.visibility) && inModule(s.span):
            let heads = Set(s.generics.map(\.name))
            types.append(InterfaceType(keyword: "struct", name: s.name, generics: renderGenerics(s.generics),
                fields: s.fields.map { InterfaceField(name: $0.name, type: renderType($0.type, heads), isMutable: $0.isMutable) },
                properties: renderProperties(s.name, s.properties, facts, heads: heads),
                methods: renderMethods(s.name, s.methods, facts, typeHeads: heads),
                conformances: renderConformances(s.conformances), visibility: s.visibility,
                typeBindings: renderBindings(s.typeBindings, heads), whereClauses: renderWhere(s.whereClauses, heads),
                conditions: renderConditions(s.conformances, heads)))
        case .classDecl(let c) where exported(c.visibility) && inModule(c.span):
            let heads = Set(c.generics.map(\.name))
            types.append(InterfaceType(keyword: "class", name: c.name, generics: renderGenerics(c.generics),
                fields: c.fields.map { InterfaceField(name: $0.name, type: renderType($0.type, heads), isMutable: $0.isMutable) },
                properties: renderProperties(c.name, c.properties, facts, heads: heads),
                methods: renderMethods(c.name, c.methods, facts, typeHeads: heads),
                conformances: renderConformances(c.conformances), visibility: c.visibility,
                typeBindings: renderBindings(c.typeBindings, heads), whereClauses: renderWhere(c.whereClauses, heads),
                conditions: renderConditions(c.conformances, heads)))
        case .enumDecl(let e) where exported(e.visibility) && inModule(e.span):
            let heads = Set(e.generics.map(\.name))
            enums.append(InterfaceEnum(name: e.name, generics: renderGenerics(e.generics), cases: renderCases(e.cases, heads),
                properties: renderProperties(e.name, e.properties, facts, heads: heads),
                methods: renderMethods(e.name, e.methods, facts, typeHeads: heads),
                conformances: renderConformances(e.conformances), visibility: e.visibility,
                typeBindings: renderBindings(e.typeBindings, heads), whereClauses: renderWhere(e.whereClauses, heads),
                conditions: renderConditions(e.conformances, heads)))
        case .interfaceDecl(let i) where exported(i.visibility) && inModule(i.span):
            // A requirement names the associated types bare or as `Self.Name`, and paths through them.
            let heads = Set(["Self"] + i.associatedTypes.map(\.name))
            let methods = i.methods.map { m in
                InterfaceMethodReq(name: m.name, params: renderParams(m.params, heads), ret: m.returnType.map { renderType($0, heads) },
                                   isStatic: m.isStatic, hasDefault: m.defaultBody != nil) }
                .sorted { $0.name < $1.name }
            let props = i.properties.map { InterfaceProperty(name: $0.name, type: renderType($0.type, heads), isSettable: $0.isSettable) }
                .sorted { $0.name < $1.name }
            let associated = i.associatedTypes.map {
                InterfaceAssociatedType(name: $0.name, bounds: $0.bounds.map(\.name).sorted(), whereClauses: renderWhere($0.whereClauses, heads))
            }.sorted { $0.name < $1.name }
            interfaces.append(InterfaceProtocol(name: i.name, refines: i.refines.map(\.name).sorted(),
                                                methods: methods, properties: props, visibility: i.visibility,
                                                associatedTypes: associated.isEmpty ? nil : associated))
        default:
            break
        }
    }
    // Re-export edges (task 100.2.4): the module's `public import`s, resolved to the re-exported module's
    // workspace-relative identity (task 187.3 — a `public import` may now cross a package boundary; the
    // driver's resolver returns nil for one that does not resolve, e.g. a deferred external workspace).
    var reexports: [InterfaceRef] = []
    for imp in program.imports {
        guard imp.isPublic, let comps = reexportModulePath(imp) else { continue }
        reexports.append(InterfaceRef(package: package, modulePath: comps))
    }
    reexports.sort { $0.modulePath.lexicographicallyPrecedes($1.modulePath) }

    types.sort { $0.name < $1.name }
    enums.sort { $0.name < $1.name }
    interfaces.sort { $0.name < $1.name }
    funcs.sort { $0.name < $1.name }
    return ModuleInterface(package: package, modulePath: modulePath, types: types, enums: enums,
                           interfaces: interfaces, functions: funcs, reexports: reexports)
}

// The `.nmi` bytes: pretty, key-sorted JSON, so the arrays' name-sort makes a byte diff mean a real
// interface change (interface byte-stability for incremental caching later).
// The perf section of a `.nmi` (task 164.4.2): optimization facts, keyed per definition. Separate from the
// ABI section so a body edit that changes only perf facts leaves the ABI section — and its hash —
// byte-identical (§100.4.6, the incremental-cache lever). The escape summary (164.4.3) fills `escape`;
// empty today.
public struct InterfacePerf: Codable, Equatable {
    public var escape: [String: EscapeSummary]
    public init(escape: [String: EscapeSummary] = [:]) { self.escape = escape }
}

// The on-disk `.nmi`, sectioned (task 164.4.2): an ABI/soundness section (the surface a consumer compiles
// against — signatures, mutating-ness, shareability, conformances) and a perf section, each with its own
// content hash. `abiHash` is the incremental-cache key: it is a function of the ABI section alone, so a
// perf-only change does not perturb it.
public struct NMIFile: Codable, Equatable {
    public var version: UInt64
    public var abi: ModuleInterface
    public var perf: InterfacePerf
    public var abiHash: UInt64
    public var perfHash: UInt64
}

// The `.nmi` schema version. Bump on a format change; the file is build-internal and regenerated, so a
// mismatch just invalidates a stale cache rather than needing migration.
public let nmiFormatVersion: UInt64 = 1

// Deterministic content hash (FNV-1a) over a section's canonical JSON. Independent by construction — each
// section hashes only its own bytes.
private func sectionHash<T: Encodable>(_ v: T) -> UInt64 {
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    let bytes = (try? enc.encode(v)) ?? Data()
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in bytes { h ^= UInt64(b); h = h &* 0x0000_0100_0000_01b3 }
    return h
}

public func serialize(_ i: ModuleInterface, perf: InterfacePerf = InterfacePerf()) -> String {
    let file = NMIFile(version: nmiFormatVersion, abi: i, perf: perf,
                       abiHash: sectionHash(i), perfHash: sectionHash(perf))
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(file) else { return "" }
    return String(decoding: data, as: UTF8.self) + "\n"
}

// Parse a `.nmi`'s full sectioned form (task 164.4.2). Falls back to a pre-sectioning flat
// `ModuleInterface` so an older build-internal file still reads (it is regenerated anyway).
public func parseNMI(_ text: String) -> NMIFile? {
    guard let data = text.data(using: .utf8) else { return nil }
    if let file = try? JSONDecoder().decode(NMIFile.self, from: data) { return file }
    guard let flat = try? JSONDecoder().decode(ModuleInterface.self, from: data) else { return nil }
    return NMIFile(version: nmiFormatVersion, abi: flat, perf: InterfacePerf(),
                   abiHash: sectionHash(flat), perfHash: sectionHash(InterfacePerf()))
}

// Parse a `.nmi` back to its ABI interface (the consumer side; task 100.4.2). Returns nil on malformed
// input.
public func parseInterface(_ text: String) -> ModuleInterface? {
    parseNMI(text)?.abi
}

// Render a syntactic type reference to its `.nmi` text.
func renderType(_ t: TypeRef?, _ heads: Set<String> = []) -> String {
    guard let t else { return "Void" }
    if let ex = t.existentialOf, let fixed = t.existentialFixed {   // `any I<A = T>` (task 118.4.4)
        return "any \(ex[0])<" + fixed.map { "\($0.name) = " + renderType($0.type, heads) }.joined(separator: ", ") + ">"
    }
    if let ex = t.existentialOf { return "any " + ex.joined(separator: " & ") }
    if let op = t.opaqueOf { return "some " + op.joined(separator: " & ") }
    if let fn = t.fn {
        return "(" + fn.params.map { renderType($0, heads) }.joined(separator: ", ") + ") -> " + renderType(fn.ret, heads)
    }
    if let ga = t.genericArgs, !ga.isEmpty { return t.name + "<" + ga.map { renderType($0, heads) }.joined(separator: ", ") + ">" }
    if let q = t.qualifier, heads.contains(q) { return ([q, t.name] + t.members).joined(separator: ".") }
    return t.name
}

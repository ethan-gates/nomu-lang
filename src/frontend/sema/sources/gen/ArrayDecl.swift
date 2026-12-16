import noir
import ast
import support
// The builtin `Array` through its prelude declaration (`Sema.arrayDecl`, `struct Array<T>`): the members,
// conformances and bindings of every `[T]` (design/plans/tasks/117-loop-improvements.md). The array's layout,
// `count`, `append` and subscript stay the compiler's; the declaration adds what Nomu code can say about it.
//
// An instance method is a free function generic over `T` that takes the array first, `Array.iterator<T>(self: [T])`,
// so it is specialized, compiled once and shipped across modules as a generic type's static method is. `self` is
// that function's parameter, so a method of the declaration cannot mutate the array.
extension NOIRGen {
    // The free function an `Array` method lowers to.
    static func arrayMethodSymbol(_ decl: String, _ method: String) -> String { "\(decl).\(method)" }

    static func lowerArrayDecl(_ s: inout Sema, _ d: StructDecl) {
        guard d.fields.isEmpty, d.properties.isEmpty, d.generics.count == 1 else {
            s.diags.error("the declaration of 'Array' holds one type parameter and no stored fields or computed properties", at: d.span)
            return
        }
        for m in d.methods where !m.isStatic && !m.generics.isEmpty {
            s.diags.error("a method of 'Array' with type parameters of its own is not supported yet", at: m.span)
        }
        let t = d.generics[0]
        let saved = (s.genericScope, s.genericBounds, s.sharedParams, s.whereEnv, s.immutableSelf)
        defer { (s.genericScope, s.genericBounds, s.sharedParams, s.whereEnv, s.immutableSelf) = saved }
        s.genericScope = [t.name]
        s.genericBounds[t.name] = t.bounds.map(\.name)
        s.sharedParams = t.isShared ? [t.name] : []
        s.whereEnv = Sema.WhereEnv()
        s.immutableSelf = true
        let generics = [NOIRGenericParam(name: t.name, bounds: t.bounds.map(\.name), isShared: t.isShared)]
        let selfType = Type.array(.typeParam(t.name))
        let methods = lowerMethods(&s, d.methods.filter { $0.generics.isEmpty }, selfType: selfType, fields: [])
                    + InterfaceModel.lowerInheritedDefaults(&s, d.name, selfType: selfType, fields: [])
        for f in methods {
            // A conditional conformance's method takes its condition as bounds, as a static one does.
            let bounds = generics.map { g in
                NOIRGenericParam(name: g.name, bounds: g.bounds + (f.condition?[g.name] ?? []), isShared: g.isShared)
            }
            let selfParam = NOIRParam(label: "_", name: "self", type: selfType, span: f.span)
            s.pendingStaticFuncs.append(.funcDecl(NOIRFunc(name: arrayMethodSymbol(d.name, f.name), generics: bounds,
                                                         params: [selfParam] + f.params, returnType: f.returnType,
                                                         body: f.body, isMutating: false, visibility: .public, span: f.span)))
        }
        lowerStaticMethods(&s, d.methods, typeName: d.name, generics: generics)
        InterfaceModel.lowerInheritedStaticDefaults(&s, d.name, selfType: selfType, generics: generics)
    }

    // `xs.m(args)` on an array: a call of the declaration's method `m`, or of a default it inherits, with the element
    // type as `T`. Nil when the declaration has no such method.
    static func checkArrayMethodCall(_ s: inout Sema, _ recv: NOIRExpr, elem: Type, _ name: String, _ args: [Arg],
                                     at span: Span) -> NOIRExpr? {
        guard let decl = s.arrayDecl else { return nil }
        let params: [Type], ret: Type
        if let method = s.methodDecl(decl, .struct_, name) {
            let sig = GenericInference.genericMethodSig(&s, decl, [elem], method)
            (params, ret) = (sig.params, sig.ret)
            if !recv.type.mentionsTypeParameter {
                GenericInference.dischargeWhere(&s, sig.whereClauses, [:], owner: name, at: span)
            }
        } else if let req = (s.inheritedDefaults[decl] ?? []).first(where: { $0.name == name }) {
            params = req.params.map { s.resolve($0.type, selfAs: recv.type) }
            ret = s.resolve(req.returnType, selfAs: recv.type)
        } else {
            return nil
        }
        var irArgs: [NOIRExpr] = []
        for (i, a) in args.enumerated() {
            let expected = i < params.count ? params[i] : nil
            irArgs.append(coerce(&s, checkExpr(&s, a.value, expected: expected), to: expected))
        }
        checkArgTypes(s, irArgs, against: params, at: span)
        let callee = NOIRExpr(type: .void, span: span, kind: .varRef(arrayMethodSymbol(decl, name)))
        return NOIRExpr(type: ret, span: span, kind: .call(callee: callee,
            args: [NOIRArg(label: nil, value: recv)] + irArgs.map { NOIRArg(label: nil, value: $0) }, typeArgs: [elem]))
    }

    // `xs.uncheckedElement(at: i)`, the standard library's read of an element whose index it has already tested
    // against the count: an index read with no bounds check (`uncheckedIndex`).
    static func checkUncheckedElement(_ s: inout Sema, _ recv: NOIRExpr, elem: Type, _ args: [Arg], at span: Span) -> NOIRExpr {
        if !s.builtinTier {
            s.diags.error("'uncheckedElement(at:)' is the standard library's; index the array with '[ ]'", at: span)
        }
        guard args.count == 1, args[0].label == "at" else {
            s.diags.error("'uncheckedElement' takes one argument, 'at:'", at: span)
            return NOIRExpr(type: .error, span: span, kind: .intLit(0))
        }
        let idx = checkExpr(&s, args[0].value, expected: .int)
        if idx.type != .int && idx.type != .error {
            s.diags.error("array index must be an 'Int', got '\(idx.type)'", at: idx.span)
        }
        let marked = NOIRExpr(type: .int, span: idx.span, kind: .call(
            callee: NOIRExpr(type: .void, span: idx.span, kind: .varRef(NOIRExpr.uncheckedIndex)),
            args: [NOIRArg(label: nil, value: idx)], typeArgs: []))
        return NOIRExpr(type: elem, span: span, kind: .index(base: recv, idx: marked))
    }
}

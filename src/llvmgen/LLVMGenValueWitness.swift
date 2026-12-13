import noir
import ast
import support
import ssair
import LLVM_C

// Value-witness tables (task 100.4.3.2; ABI in internals/backend.md §4). A VWT is per-concrete-type
// metadata an erased generic body reads to size, scan, copy, move, and destroy an opaque `T` value it
// holds by buffer. Layout: `{ i32 size, i32 align, i32 type_id, i32 flags, ptr copy, ptr move, ptr
// destroy, i32 xi_count, i32 xi_offset, i32 xi_first, i32 xi_width_shift }` — the first four i32s pack into
// two words ahead of the naturally-aligned pointers. The last four describe the type's extra inhabitants
// (`ExtraInhabitants`): how many, the byte offset of the integer holding them, its first unused
// value, and its width in bytes with the shift above it (`width | shift << 8`); a count of 0 means none. An
// erased body lays out an enum over a `T` payload from them, as the static layout does.
//
// Under the tracing GC (no refcount, no value-type deterministic teardown; memory-model.md) `copy` /
// `move` are `memcpy` and `destroy` a no-op for a type with no owned resources, so such a type sets the
// trivial (POD) flag and leaves the three function pointers null — the erased path (100.4.3.3) inlines
// `memcpy` and skips `destroy` on the flag. `type_id` is filled by cross-module type-id unification
// (100.4.7.4); it is a placeholder here, so a non-POD `T`'s GC scan is not yet wired (100.4.3.6 / 100.4.7).
extension LLVMGen {
    // VWT flag bits.
    static let vwtFlagPOD: UInt64 = 1   // trivial: memcpy copy/move, no-op destroy, no GC scan needed
    static let vwtFlagHoldsArrays: UInt64 = 2   // holds an array inline: a copy marks its buffers (`rtMarkValueBuffers`)

    // Whether a value of type `t` holds an array buffer inline: an array, or a struct or enum with one in a field or
    // payload. A class, actor, closure or existential is a reference, so arrays behind it are no part of the value.
    // A type parameter may hold one.
    func holdsArrays(_ t: Type) -> Bool {
        var visiting = Set<String>()
        func go(_ t: Type) -> Bool {
            switch t {
            case .array, .typeParam:
                return true
            case .named(let n, .struct_):
                guard visiting.insert(n).inserted, let s = structMap[n] else { return false }
                return s.fields.contains { go($0.type) }
            case .named(let n, .enum_):
                guard visiting.insert(n).inserted, let en = enumMap[n] else { return false }
                return en.cases.contains { $0.fields.contains { go($0.type) } }
            case .generic(let base, let args):
                guard classMap[base] == nil, visiting.insert(t.description).inserted else { return false }
                func subst(_ ft: Type, _ names: [String]) -> Type {
                    let m = Dictionary(uniqueKeysWithValues: zip(names, args))
                    if case .typeParam(let p) = ft { return m[p] ?? ft }
                    if case .generic(let b, let a) = ft { return .generic(base: b, args: a.map { subst($0, names) }) }
                    if case .array(let el) = ft { return .array(subst(el, names)) }
                    return ft
                }
                if let s = structMap[base] { return s.fields.contains { go(subst($0.type, s.generics.map(\.name))) } }
                if let en = enumMap[base] {
                    return en.cases.contains { $0.fields.contains { go(subst($0.type, en.generics.map(\.name))) } }
                }
                return false
            case .opaque:
                let u = concreteUnderlying(t)
                if case .opaque = u { return false }
                return go(u)
            default:
                return false
            }
        }
        return go(t)
    }

    // A dictionary's word `i`. A dictionary is a constant.
    func loadDictionaryWord(_ dict: LLVMValueRef, _ i: Int) -> LLVMValueRef {
        var off = LLVMConstInt(i64, UInt64(i * 8), 0)
        let addr = LLVMBuildGEP2(b, i8, dict, &off, 1, "dict.word")!
        let word = LLVMBuildLoad2(b, i8ptr, addr, "dict.value")!
        markInvariantLoad(word)
        return word
    }

    // Byte offset of a VWT's `copy` witness, past the four i32s.
    static let vwtCopyOffset = 16
    // The metadata kind on a call through a VWT to its mark witness, so the frame table counts the call as reaching
    // a mark witness only (`FrameTable.markWitnessCallee`).
    static let markWitnessCallKind = "nomu.mark.witness"

    // The mark witness of a type that holds an array inline: `void (ptr)`, setting the shared bit on every buffer the
    // value at its argument holds. It is the VWT's `copy` witness: a copy is the `memcpy` the erased path inlines,
    // plus marking the buffers the copy shares, which a compiled-once body does by calling this where it copies a
    // `T`. Internal; its body is the egress's `markBuffers`, built with the builder's position kept.
    func markWitness(_ t: Type) -> LLVMValueRef? {
        guard let build = markWitnessBody else { return nil }
        // Numbered, since a type's description may hold spaces, which the frame table's text form splits on.
        let fn = LLVMAddFunction(mod, FrameTable.markWitnessPrefix + String(valueWitnessGlobals.count), fnType(voidTy, [i8ptr]))!
        LLVMSetLinkage(fn, LLVMInternalLinkage)
        let saved = currentFn
        currentFn = fn
        withStubBody(fn) {
            build(LLVMGetParam(fn, 0)!, t)
            LLVMBuildRetVoid(b)
        }
        currentFn = saved
        return fn
    }

    // Byte offset of a VWT's extra-inhabitant fields, past the three pointers.
    static let vwtExtraInhabitantsOffset = 40

    // A VWT's extra inhabitants, each widened to `i64`: count, offset, first unused value, width, shift.
    func loadVWTExtraInhabitants(_ vwt: LLVMValueRef) -> (count: LLVMValueRef, offset: LLVMValueRef,
                                                          first: LLVMValueRef, width: LLVMValueRef, shift: LLVMValueRef) {
        func field(_ k: Int, _ name: String) -> LLVMValueRef {
            var off = LLVMConstInt(i64, UInt64(LLVMGen.vwtExtraInhabitantsOffset + 4 * k), 0)
            let addr = LLVMBuildGEP2(b, i8, vwt, &off, 1, "vwt.\(name).addr")!
            let v = LLVMBuildLoad2(b, i32, addr, "vwt.\(name)")!
            markInvariantLoad(v)
            return LLVMBuildZExt(b, v, i64, name)!
        }
        let ws = field(3, "xiws")
        return (field(0, "xicount"), field(1, "xioff"), field(2, "xifirst"),
                LLVMBuildAnd(b, ws, LLVMConstInt(i64, 0xff, 0), "xiwidth")!,
                LLVMBuildLShr(b, ws, LLVMConstInt(i64, 8, 0), "xishift")!)
    }

    // A VWT's `align` (its second `i32`), widened to `i64`.
    func loadVWTAlign(_ vwt: LLVMValueRef) -> LLVMValueRef {
        var off = LLVMConstInt(i64, 4, 0)
        let addr = LLVMBuildGEP2(b, i8, vwt, &off, 1, "vwt.align.addr")!
        let a = LLVMBuildLoad2(b, i32, addr, "vwt.align")!
        markInvariantLoad(a)
        return LLVMBuildZExt(b, a, i64, "align")!
    }

    // The constant dictionary `key` names. It may reach itself, through a recursive generic, so the global exists
    // before its words are built. Each type argument's words come first, then the bounds' tables, then the needs.
    func dictionary(_ key: String) -> LLVMValueRef? {
        if let g = dictionaryGlobals[key] { return g }
        guard let d = dictionaries[key] else { return nil }
        let count = d.typeArgs.count * 2 + d.bounds.reduce(0) { $0 + $1.count } + d.needs.count
        let ty = LLVMArrayType2(i8ptr, UInt64(count))!
        let g = LLVMAddGlobal(mod, ty, "dict.\(dictionaryGlobals.count)")!
        LLVMSetLinkage(g, LLVMInternalLinkage)
        LLVMSetGlobalConstant(g, 1)
        dictionaryGlobals[key] = g

        var words: [LLVMValueRef?] = []
        for t in d.typeArgs {
            words.append(valueWitness(t))
            words.append(LLVMConstIntToPtr(LLVMConstInt(i64, UInt64(sizeOf(t)), 0), i8ptr))
        }
        for (i, bounds) in d.bounds.enumerated() {
            for iface in bounds {
                guard let name = conformerName(d.typeArgs[i]), let w = witnessInstanceErased(name, iface) else { return nil }
                words.append(w)
            }
        }
        for need in d.needs {
            switch need {
            case .dictionary(let callee):
                guard let w = dictionary(callee) else { return nil }
                words.append(w)
            case .object(let t):
                guard case .named(let name, _) = t else { return nil }
                if let (header, element) = managedBufferArgs(t) {   // a channel's buffer: a buffer descriptor
                    words.append(LLVMConstIntToPtr(descOffsetHeader(managedBufferTypeId(header: header, element: element)), i8ptr))
                } else {
                    words.append(LLVMConstIntToPtr(descOffsetHeader(typeId(forHeapType: name)), i8ptr))
                }
            case .callAdapter(let t):
                guard let w = callAdapter(t) else { return nil }
                words.append(w)
            case .entryAdapter(let t):
                guard let w = entryAdapter(t) else { return nil }
                words.append(w)
            case .arrayBuffer(let element):
                words.append(LLVMConstIntToPtr(descOffsetHeader(arrayBufTypeId(element)), i8ptr))
            case .box(let t, let ifaces):
                guard case .named(let name, _) = t,
                      let w = ifaces.count == 1 ? witnessInstance(name, ifaces[0]) : compositeInstance(name, ifaces)
                else { return nil }
                words.append(w)
            }
        }
        LLVMSetInitializer(g, LLVMConstArray2(i8ptr, &words, UInt64(count)))
        return g
    }

    // A compiled-once body calls a function value whose type mentions `T` through this adapter, since only a caller
    // with concrete types knows the value's calling convention: `void(code, env, result*, arg*...)`, the closure's code
    // and environment, then every argument and the result by address, with no result address for a void function.
    // It loads the arguments as their concrete types, makes the call specialized code makes, and stores the result.
    func callAdapter(_ t: Type) -> LLVMValueRef? {
        let key = t.description
        if let f = callAdapters[key] { return f }
        guard case .function(let ptys, let rty) = t else { return nil }
        var argTys: [LLVMTypeRef] = []
        for p in ptys { guard let lt = llvmType(p, zeroSpan) else { return nil }; argTys.append(lt) }
        guard let retTy = llvmType(rty, zeroSpan) else { return nil }
        let returns = rty != .void
        let params = [i8ptr, p1] + (returns ? [i8ptr] : []) + Array(repeating: i8ptr, count: ptys.count)
        let (fn, _) = emitFunction("nomu_calladapter.\(callAdapters.count)", ret: voidTy, params: params)
        LLVMSetLinkage(fn, LLVMInternalLinkage)
        callAdapters[key] = fn

        let saved = beginThunk(fn)
        defer { endThunk(saved) }
        // The addresses point into the caller's frame, so they are marked where they enter, before the stack check
        // can move the stack. An indirect call may reach any function, this adapter included, so it checks its stack
        // as a body does.
        let addrs = (2..<params.count).map { markFrameAddress(LLVMGetParam(fn, UInt32($0))!) }
        if !isRuntimePackage && !measureNoStackChecks { emitStackCheck([]) }
        let code = LLVMGetParam(fn, 0)!
        var args: [LLVMValueRef?] = [LLVMGetParam(fn, 1)!]
        let first = returns ? 1 : 0
        for (i, at) in argTys.enumerated() {
            args.append(LLVMBuildLoad2(b, at, addrs[first + i], "arg"))
        }
        let r = buildCall(code, fnType(retTy, [p1] + argTys), args)
        if returns, let r { LLVMBuildStore(b, r, addrs[0]) }
        LLVMBuildRetVoid(b)
        return fn
    }

    // The code of a closure a compiled-once body makes: it has the closure's concrete calling convention, so any caller
    // calls it as specialized code would, and enters the lifted body (`SSAFunction.closureOf`) through the code address
    // in the environment's second field, with every argument and the result by address. Arguments holding managed
    // pointers are typed GC roots for the call, as for any call into compiled-once code.
    func entryAdapter(_ t: Type) -> LLVMValueRef? {
        let key = t.description
        if let f = entryAdapters[key] { return f }
        guard case .function(let ptys, let rty) = t else { return nil }
        var argTys: [LLVMTypeRef] = []
        for p in ptys { guard let lt = llvmType(p, zeroSpan) else { return nil }; argTys.append(lt) }
        guard let retTy = llvmType(rty, zeroSpan) else { return nil }
        let returns = rty != .void
        let (fn, _) = emitFunction("nomu_entryadapter.\(entryAdapters.count)", ret: retTy, params: [p1] + argTys)
        LLVMSetLinkage(fn, LLVMInternalLinkage)
        entryAdapters[key] = fn

        let saved = beginThunk(fn)
        defer { endThunk(saved) }
        if !isRuntimePackage && !measureNoStackChecks { emitStackCheck([]) }
        let env = LLVMGetParam(fn, 0)!
        let body = LLVMBuildLoad2(b, i8ptr, gepByte(env, LLVMConstInt(i64, 16, 0)), "env.body")!
        var args: [LLVMValueRef?] = [env]
        let result = returns ? entryAlloca(retTy, "entry.ret") : nil
        if let result { args.append(result) }
        var roots: [(buf: LLVMValueRef, vwt: LLVMValueRef)] = []
        for (i, at) in argTys.enumerated() {
            let slot = entryAlloca(at, "entry.arg")
            LLVMBuildStore(b, LLVMGetParam(fn, UInt32(i + 1))!, slot)
            args.append(slot)
            if !shapes.shape(ptys[i]).isEmpty { roots.append((slot, valueWitness(ptys[i]))) }
        }
        var top: LLVMValueRef? = nil
        if !roots.isEmpty {
            let save = preludeFn("nomu_fn_rtShadowSave", ret: i64, params: [])
            top = buildCall(save.0, save.1, [])
            let push = preludeFn("nomu_fn_rtShadowPush", ret: voidTy, params: [i8ptr, i8ptr, i8ptr])
            let nodeTy = structTy([i8ptr, i8ptr, i8ptr])
            for r in roots { _ = buildCall(push.0, push.1, [entryAlloca(nodeTy, "shadow.node"), r.buf, r.vwt]) }
        }
        _ = buildCall(body, fnType(voidTy, [p1] + Array(repeating: i8ptr, count: args.count - 1)), args)
        if let top {
            let pop = preludeFn("nomu_fn_rtShadowPopTo", ret: voidTy, params: [i64])
            _ = buildCall(pop.0, pop.1, [top])
        }
        if let result { LLVMBuildRet(b, LLVMBuildLoad2(b, retTy, result, "entry.res")) } else { LLVMBuildRetVoid(b) }
        return fn
    }

    // The shared VWT struct type.
    func valueWitnessType() -> LLVMTypeRef {
        if let t = valueWitnessTy { return t }
        let st = LLVMStructCreateNamed(ctx, "vwt")!
        setStructBody(st, [i32, i32, i32, i32, i8ptr, i8ptr, i8ptr, i32, i32, i32, i32])
        valueWitnessTy = st
        return st
    }

    // The VWT global for a concrete type, built on demand and cached (mirrors `witnessInstance`). An
    // internal constant so link folds duplicates across a module and dead-strips it when unreferenced.
    // `size`/`align` size a `T` buffer; the POD flag records whether `T` holds managed pointers (so the
    // erased path knows a `memcpy` copy/move + no-op destroy is sound).
    @discardableResult
    func valueWitness(_ t: Type) -> LLVMValueRef {
        let key = t.description
        if let g = valueWitnessGlobals[key] { return g }
        let sizeBytes = Int32(sizeOf(t))
        let align = Int32(shapes.align(t))
        // POD iff the value holds no managed word at all, plain or conditional (a `String` is not POD).
        let flags = (shapes.shape(t).isEmpty ? LLVMGen.vwtFlagPOD : 0) | (holdsArrays(t) ? LLVMGen.vwtFlagHoldsArrays : 0)
        // The `type_id` is the value-layout GC descriptor's section offset (100.4.7.4), so a collector
        // handed this VWT reaches the T value's pointer map to scan an erased-T buffer.
        let typeIdVal = sectionOffset(of: descGlobalRef(typeSymbols[Int(valueDescId(t))].name),
                                      seg: "__DATA", sect: "__nomu_descs")

        // A generic class is a reference, which the shape environment knows only by its specialized name.
        let xi: ExtraInhabitants? = {
            if case .generic(let base, _) = t, classMap[base] != nil {
                return ExtraInhabitants(offset: 0, width: 8, first: 0, count: ShapeEnv.referenceExtraInhabitants)
            }
            return shapes.extraInhabitants(t)
        }()

        let vwt = valueWitnessType()
        let g = LLVMAddGlobal(mod, vwt, "vwt_\(key)")!
        LLVMSetLinkage(g, LLVMInternalLinkage)
        LLVMSetGlobalConstant(g, 1)
        valueWitnessGlobals[key] = g
        let vals: [LLVMValueRef?] = [
            LLVMConstInt(i32, UInt64(bitPattern: Int64(sizeBytes)), 0),
            LLVMConstInt(i32, UInt64(bitPattern: Int64(align)), 0),
            typeIdVal,
            LLVMConstInt(i32, flags, 0),
            (holdsArrays(t) ? markWitness(t) : nil) ?? LLVMConstPointerNull(i8ptr),   // copy — memcpy, then marking (`markWitness`); null when nothing to mark
            LLVMConstPointerNull(i8ptr),   // move   — null ⇒ memcpy
            LLVMConstPointerNull(i8ptr),   // destroy — null ⇒ no-op
            LLVMConstInt(i32, UInt64(xi?.count ?? 0), 0),
            LLVMConstInt(i32, UInt64(xi?.offset ?? 0), 0),
            LLVMConstInt(i32, UInt64(xi?.first ?? 0), 0),
            LLVMConstInt(i32, UInt64((xi?.width ?? 0) | (xi?.shift ?? 0) << 8), 0),
        ]
        LLVMSetInitializer(g, constStruct(vwt, vals))
        return g
    }
}

// Reading and writing an extra inhabitant or a tag whose width is known only at run time: an erased enum's
// payload is a `T`, whose extra inhabitants live in an integer of 1, 2, 4 or 8 bytes.
extension LLVMGen {
    // The unsigned integer of `width` bytes at `p`, as an `i64`. A constant width loads directly.
    func loadUInt(_ p: LLVMValueRef, width: LLVMValueRef) -> LLVMValueRef {
        if LLVMIsAConstantInt(width) != nil {
            let w = Int(LLVMConstIntGetZExtValue(width))
            let v = LLVMBuildLoad2(b, intType(bytes: w), p, "xi.v")!
            return w < 8 ? LLVMBuildZExt(b, v, i64, "xi.v64")! : v
        }
        let (fn, ty) = uintAccessFn(store: false, LLVMTypeOf(p))
        return buildCall(fn, ty, [p, width])!
    }

    // Store the low `width` bytes of `v` (an `i64`) at `p`.
    func storeUInt(_ p: LLVMValueRef, width: LLVMValueRef, _ v: LLVMValueRef) {
        if LLVMIsAConstantInt(width) != nil {
            let w = Int(LLVMConstIntGetZExtValue(width))
            LLVMBuildStore(b, w < 8 ? LLVMBuildTrunc(b, v, intType(bytes: w), "xi.t")! : v, p)
            return
        }
        let (fn, ty) = uintAccessFn(store: true, LLVMTypeOf(p))
        _ = buildCall(fn, ty, [p, width, v])
    }

    // `__nomu_uint_load(p, width) -> i64` and `__nomu_uint_store(p, width, v)`: a switch on the width. One per
    // address space of `p`: a frame buffer, or a heap object's field.
    private func uintAccessFn(store: Bool, _ ptrTy: LLVMTypeRef) -> (LLVMValueRef, LLVMTypeRef) {
        let space = LLVMGetPointerAddressSpace(ptrTy)
        let name = (store ? "__nomu_uint_store" : "__nomu_uint_load") + (space == 0 ? "" : ".p\(space)")
        if let f = runtimeFns[name] { return (f.fn, f.ty) }
        let ty = store ? fnType(voidTy, [ptrTy, i64, i64]) : fnType(i64, [ptrTy, i64])
        let fn = LLVMAddFunction(mod, name, ty)!
        LLVMSetLinkage(fn, LLVMInternalLinkage)
        markGCLeaf(fn)
        addAlwaysInline(fn)
        withStubBody(fn) {
            let p = LLVMGetParam(fn, 0)!, width = LLVMGetParam(fn, 1)!
            let widths = [1, 2, 4]
            let wide = LLVMAppendBasicBlockInContext(ctx, fn, "w8")!
            let sw = LLVMBuildSwitch(b, width, wide, UInt32(widths.count))!
            func access(_ w: Int) {
                if store {
                    let v = LLVMGetParam(fn, 2)!
                    LLVMBuildStore(b, w < 8 ? LLVMBuildTrunc(b, v, intType(bytes: w), "t")! : v, p)
                    LLVMBuildRetVoid(b)
                } else {
                    let v = LLVMBuildLoad2(b, intType(bytes: w), p, "v")!
                    LLVMBuildRet(b, w < 8 ? LLVMBuildZExt(b, v, i64, "z")! : v)
                }
            }
            for w in widths {
                let bb = LLVMAppendBasicBlockInContext(ctx, fn, "w\(w)")!
                LLVMAddCase(sw, LLVMConstInt(i64, UInt64(w), 0), bb)
                LLVMPositionBuilderAtEnd(b, bb)
                access(w)
            }
            LLVMPositionBuilderAtEnd(b, wide)
            access(8)
        }
        runtimeFns[name] = (fn, ty)
        return (fn, ty)
    }
}

import noir
import mangle
import support
import ssair
import Foundation
import LLVM_C

// A struct is a value; a class is a heap reference (its value is a pointer to `{ header, … }`), so
// its field index i sits at aggregate index i+1 (past the object header).
enum AggKind { case structVal, classRef }

// A captured local: its name and the (addr, ty) slot it lives in in the enclosing scope. Shared by
// closures and fibers, which both copy free variables by value into a heap env.
typealias Capture = (name: String, local: (addr: LLVMValueRef, ty: LLVMTypeRef))

// A declared LLVM function: its value ref, function type, the source IR its body lowers from, and
// (for methods) the receiver type and whether `self` is passed by pointer. Built by the callable-
// declaration primitives; the body is filled later by whichever egress walks `ir`.
struct Callable {
    let fn: LLVMValueRef
    let ty: LLVMTypeRef
    let ir: NOIRFunc
    let selfType: String?     // struct type name when this is a method
    let selfByPointer: Bool   // mutating method → self is `T*`
}

// The shared LLVM/GC emission machinery — the code both egresses lower through: the LLVM context /
// module / builder, the cached primitive types, and the type-layout, GC-map, witness, and runtime-call
// primitives. Held by composition: the `SSAIRToLLVM` egress owns one `LLVMGen` and calls its
// primitives, so the whole GC ABI is emitted from a single place. `final`, so the primitives dispatch
// statically (ssair.md).
//
// This shared emitter was factored out (M7 §7.1.2 / §7.2.3) so the GC ABI lived in one place while the
// NOIR tree-walk and the SSAIR CFG-walk co-existed behind the corpus differential. The NOIR walk
// retired at M7.7; `LLVMGen` now serves `SSAIRToLLVM` alone.
final class LLVMGen {
    let ctx: LLVMContextRef
    let mod: LLVMModuleRef
    let b: LLVMBuilderRef

    let i8ptr: LLVMTypeRef      // opaque `ptr` (addrspace 0) — code / static / C-owned memory
    let p1: LLVMTypeRef         // opaque `ptr addrspace(1)` — a managed (GC-heap) reference (8.4.1 D1)
    let i1: LLVMTypeRef         // 8.5.2 — `Bool` (0/1); LLVM's natural boolean
    let i8: LLVMTypeRef         // `UInt8` — an 8-bit unsigned byte
    let i32: LLVMTypeRef
    let i64: LLVMTypeRef
    let f64: LLVMTypeRef        // `Double` — LLVM's native double
    let voidTy: LLVMTypeRef
    let strTy: LLVMTypeRef      // { i64 word0, i64 word1 } — the bit-stealing String (task 121/176)
    let closureHdrTy: LLVMTypeRef  // { i64 header, i8ptr fn } — the fixed prefix of a heap closure { fn, caps… }
    let anyBoxTy: LLVMTypeRef      // { i64 header, i8ptr witness (addr0), p1 payload } — the `any I` heap box (D1)

    let zeroSpan = Span(startOffset: -1, endOffset: -1, map: nil)   // synthetic: resolves to line 0

    // The single error sink — first error wins, reported by the driver (design: noir.md).
    var error: String?

    // `some I` owner → its hidden concrete underlying (M5 A3); resolves `.opaque` to a real type.
    var opaqueUnderlyings: [String: Type] = [:]
    // Mono'd type-instantiation name → its concrete type args (task 100.4.3.5.3.3); read by the
    // erased-method call lowering to thread the receiver's type-argument VWTs.
    var monoTypeArgs: [String: [Type]] = [:]

    // Top-level function registry, and the callables declared on demand. `funcMap` holds every
    // top-level `fun` by name (input to `declareFree`). `callables` keys declared LLVM functions —
    // free functions `f:<name>`, methods `m:<type>:<method>` — with `pending` naming the bodies not
    // yet lowered. The declaration primitives (LLVMGenCallables.swift) fill these; each egress drains
    // `pending`, lowering the body its own way.
    var funcMap: [String: NOIRFunc] = [:]
    var callables: [String: Callable] = [:]
    var pending: [String] = []

    // Separate compilation (task 100.4.2). `externalFuncNames` are functions imported from a
    // dependency: a call to one emits an external declaration, resolved at link. `weakOriginFiles` are
    // source files whose functions get weak (COMDAT-folded) linkage — the interim fix for the prelude
    // being compiled into every module's object (proper fix: prelude-as-packages, task 100.3.7).
    var externalFuncNames: Set<String> = []
    // Imported methods their producer inferred mutating, keyed `origin@Type.method`: such a method takes `self` by
    // pointer, which a witness thunk built here for an imported conformer must match.
    var externalMutatingMethods: Set<String> = []
    // Imported generic functions (task 100.4.3.4): a call emits the erased witness-passing ABI to the
    // producer's compiled-once symbol, keyed by the callee's per-origin identity.
    var externalGenericSigs: [String: ExternalGenericSig] = [:]
    var weakOriginFiles: Set<String> = []
    // Module-path mangling (`Mangle`). `homeModule` is the identity of the module being compiled, the module
    // of every symbol it *defines*. An imported function's callee name is its per-origin identity
    // (`origin@name`, task 100.2.3.2), which names its own module. Prelude/runtime functions (source file in
    // `weakOriginFiles`) stay bare — the C runtime pins those names.
    var homeModule: Mangle.Module = []
    // The modules this one imports directly, whose init functions its own calls first (globals design).
    var dependencyModules: [Mangle.Module] = []
    // Compiling the `runtime` package, which defines the runtime's init function.
    var isRuntimePackage = false
    // Compiling the program's entry module, whose object defines the process entry `main`.
    var emitsProcessEntry = false
    // The GC type-map globals are single extern tables the C runtime reads by name, so only one object
    // may define them (the entry). Dependency objects skip the definition and reference it externally.
    // (Interim: cross-module type-ids/type-map unification is a later separate-compilation task.)
    var emitsTypeMaps = true

    // The LLVM function currently being emitted into (its entry block is where allocas land). Set per
    // body/thunk by whichever egress is emitting; saved/restored across nested thunk emission.
    var currentFn: LLVMValueRef?
    // Shaped roots live across the safepoint instruction currently being lowered (task 176): a `"deopt"`
    // operand list `buildCall` attaches so a per-site statepoint call records them. Set/cleared by the
    // SSAIR→LLVM block lowering around each safepoint instruction; nil elsewhere.
    var pendingDeopt: [LLVMValueRef?]?

    // 8.2.5 witness machinery. `interfaceDefs` gives a requirement surface to lay out a witness struct
    // (its slot order lives in `witnessSlotsCache`). Witness struct types are cached in `witnessTypes`;
    // per-conformance instances (LLVM globals) in `witnessGlobals`, keyed `type::iface`. Composites
    // (`any A & B`) get their struct type + instance in `compositeTypes`/`compositeGlobals`, keyed
    // `type::A&B`. Built lazily on first box/upcast/dispatch — the ABI both egresses must share.
    var interfaceDefs: [String: NOIRInterface] = [:]
    var staticWitnesses: [String: String] = [:]   // `NOIRModule.staticWitnesses`: a static requirement's function by `Type.req`
    // `NOIRModule.scalarConformers`, and back: a scalar's declaration names it as a conformer (`Int`, `origin@Int`).
    var scalarConformers: [String: String] = [:]
    // Each type's associated-type bindings (`NOIRModule.associatedBindings`, task 118): a witness table's thunk reads a
    // requirement's `Self.Element` as its conformer's binding.
    var associatedBindings: [String: NOIRBindings] = [:]
    var scalarTypes: [String: Type] = [:]
    var witnessSlotsCache: [String: [String]] = [:]
    var witnessTypes: [String: LLVMTypeRef] = [:]
    var witnessGlobals: [String: LLVMValueRef] = [:]
    // Erased-path witness instances (task 100.4.3.3.3): value-buffer-self thunks for a conformer threaded
    // into a cross-module bounded generic call, keyed `type::iface::erased`. Distinct from the `any I`
    // table above so the existential dispatch stays untouched.
    var witnessErasedGlobals: [String: LLVMValueRef] = [:]
    var compositeTypes: [String: LLVMTypeRef] = [:]
    var compositeGlobals: [String: LLVMValueRef] = [:]

    // Value-witness tables (task 100.4.3.2; ABI in internals/backend.md §4). `valueWitnessTy` is the
    // shared VWT struct type; `valueWitnessGlobals` caches the per-concrete-type instance, keyed by the
    // type's description. Built lazily on demand (an erased generic body / call site references one).
    var valueWitnessTy: LLVMTypeRef?
    var valueWitnessGlobals: [String: LLVMValueRef] = [:]

    // M6 · 6.4 actor mailbox. `msgPrefixTypeRef` is the shared message prefix; `messageTypes`/
    // `messageTypeIds` are the per-handler message struct + its type-id; `actorThunks` the per-handler
    // drain thunk; `actorDrainFn` the one shared `nomu_actor_drain` loop. Keyed "actor:handler".
    var msgPrefixTypeRef: LLVMTypeRef?
    var messageTypes: [String: LLVMTypeRef] = [:]
    var messageTypeIds: [String: UInt64] = [:]
    var actorThunks: [String: LLVMValueRef] = [:]
    var actorDrainFn: (LLVMValueRef, LLVMTypeRef)?

    // Type registries + their cached LLVM struct types (built lazily by the layout primitives).
    var structMap: [String: NOIRStruct] = [:]
    var structTypes: [String: LLVMTypeRef] = [:]

    // One shape per type (task 176.5): every shapedness and layout question the egress asks — whether a value
    // is a shaped leaf or a wrapper of one, where an aggregate's managed and conditional words sit, how many
    // slots a type fills — is answered by `shape(T)` over the module's struct and enum maps, the same
    // derivation the SSAIR verifier reads. The lookups read the live maps, which only grow while lowering.
    lazy var shapes: ShapeEnv = ShapeEnv(
        structFields: { [unowned self] in self.structMap[$0]?.fields.map(\.type) },
        enumCases: { [unowned self] in self.enumMap[$0]?.cases.map { $0.fields.map(\.type) } },
        classFields: { [unowned self] in self.classMap[$0]?.fields.map(\.type) ?? self.actorMap[$0]?.fields.map(\.type) },
        fieldMarks: { [unowned self] in (self.structMap[$0]?.fields ?? self.classMap[$0]?.fields)?.map(\.fromTypeParameter) },
        enumCaseMarks: { [unowned self] in self.enumMap[$0]?.cases.map { $0.fields.map(\.fromTypeParameter) } },
        resolveOpaque: { [unowned self] in self.concreteUnderlying($0) })
    // Each struct's, class's and actor's LLVM element index by declared field position (`llvmFieldIndex`).
    var fieldIndexMaps: [String: [Int]] = [:]

    // Whether `t` is a struct wrapping a shaped leaf (`struct String { let base: StringBase }`): byte-identical
    // to the leaf, so it lowers to the leaf's type and rides the shaped-value path.
    func isShapedWrapper(_ t: Type) -> Bool { shapes.isWrapper(t) }
    var enumMap: [String: NOIREnum] = [:]
    var enumTypes: [String: LLVMTypeRef] = [:]
    // A spare-bits enum's LLVM type → the element holding the reference that carries the case in its low bits: a
    // pointer derived from its object's start, where every other reference in a value is the start.
    var spareBitCaseElements: [LLVMTypeRef: UInt32] = [:]
    var classMap: [String: NOIRClass] = [:]
    var classTypes: [String: LLVMTypeRef] = [:]
    var actorMap: [String: NOIRActor] = [:]
    var actorTypes: [String: LLVMTypeRef] = [:]

    // M6 GC pointer maps — each heap type gets a type-id keying `typeMaps[id]` (managed-field byte
    // offsets, or a serialized discriminant-keyed map for kind 2), `typeSizes[id]` (fixed size),
    // `typeKinds[id]` (0 fixed / 1 array / 2 shaped, task 176 / 3 a value layout), `typeStrides[id]` (array element stride).
    // Emitted as flat tables at module finalization.
    var typeIds: [String: UInt64] = [:]
    var typeMaps: [[Int32]] = []
    var typeSizes: [Int32] = []
    var typeKinds: [Int32] = []
    var typeStrides: [Int32] = []
    // Parallel to `typeMaps` (task 180): each buffer type's user-header byte size (0 for a fixed object or
    // a plain array buffer) and the managed-pointer byte offsets within that header. The header offsets are
    // emitted as the prefix of the pointer-map blob, before the element/direct offsets, so the element map
    // reads at `blob + nHeaderPtr`. Empty/0 for every non-buffer and header-less type.
    var typeHeaderSizes: [Int32] = []
    var typeHeaderMaps: [[Int32]] = []
    // Parallel to `typeMaps`: each type's *shaped-field* entries (task 176, shaped-roots.md Stage 1 site 2)
    // — a `(byte offset, shape type-id)` per field that is itself a shaped value (a `String`), so the
    // collector recurses into the field's kind-2 sub-shape rather than treating it as a direct pointer. The
    // `UInt64` is the shape's registration id; its descriptor symbol (resolved at emit time) is written into
    // the pointer map as a link-time descriptor offset after the flat direct offsets. Empty for most types.
    var typeShaped: [[(offset: Int32, shapeId: UInt64)]] = []
    // Parallel to `typeMaps`: each registered type's stable descriptor symbol (`Mangle.descriptor`) and
    // whether it folds across modules (weak `linkonce_odr`) or is a program-local shape (`internal`).
    // Drives the link-time offset-as-id descriptor section (task 100.4.7); the flat tables above are
    // the interim representation, retired once the runtime reads descriptors.
    var typeSymbols: [(name: String, foldable: Bool)] = []
    var managedBufferMapIds: [String: UInt64] = [:]  // "Header$Element" → managed-buffer type-id (task 180)
    var valueDescIds: [String: UInt64] = [:]     // type description → value-layout descriptor id (VWT type_id, 100.4.7.4)
    // Frame-root shape ordinals (task 176.3): a shaped-containing value aggregate recorded in a deopt bundle
    // carries an ordinal that code generation maps to its descriptor through this object's `__nomu_shape_table`;
    // the frame table's printer writes the descriptor into the record. The shaped leaves take the first ordinals
    // (`ShapeLeaf.allCases` order); aggregates follow in first-recorded order, so `shapeOrdinalDescIds[i]` is
    // ordinal `ShapeLeaf.allCases.count + i`'s descriptor id.
    var shapeOrdinalForType: [String: Int32] = [:]
    var shapeOrdinalDescIds: [UInt64] = []
    // Enum shaped (kind-2) descriptors (task 176.3b): a discriminant-conditional value whose payload carries
    // managed/shaped content only in some cases. Keyed by descriptor id; serialized at `emitDescriptors`
    // (deferred, because a nested shaped sub-entry's id becomes a link-time section offset). `enumShapeIds`
    // memoizes by enum name.
    var enumKind2Descs: [UInt64: (tagOff: Int32, tagShift: Int32,
                                  cases: [(tag: Int32, flat: [Int32], shaped: [(offset: Int32, shapeId: UInt64)])])] = [:]
    var enumShapeIds: [String: UInt64] = [:]
    var anyBoxMapId: UInt64?                      // one shared map for every `any I` box (payload at byte 16)
    var leafShapeIds: [ShapeLeaf: UInt64] = [:]   // one shared kind-2 descriptor per shaped leaf (task 176.5)
    var emptyArrayBufferRef: LLVMValueRef?        // the static buffer every empty Array points at (`emptyArrayBuffer`)
    // Builds a mark witness's body (`markWitness`): marks the buffers of the value of the given type at the address.
    // Set by the egress, whose `markBuffers` it runs.
    var markWitnessBody: ((_ addr: LLVMValueRef, _ t: Type) -> Void)?
    // Marks the buffers of a value of the given type, where an actor's witness thunk puts an argument in a message.
    // Set by the egress, whose `markBuffers` it runs.
    var markValueBody: ((_ value: LLVMValueRef, _ t: Type) -> Void)?
    var mailboxTypeId: UInt64?                    // one shared type-id for every mailbox object

    // Debug info (8.3, DWARF Tier 0). `di` nil ⇒ debug work is skipped. `currentScope` is the active
    // subprogram, set per function by whichever walker is emitting a body.
    var di: LLVMDIBuilderRef?
    var diFile: LLVMMetadataRef?
    var diFiles: [String: LLVMMetadataRef] = [:]   // each source file's DIFile, by its debug path
    var diCU: LLVMMetadataRef?
    var currentScope: LLVMMetadataRef?
    var diTypeCache: [String: LLVMMetadataRef] = [:]
    let dwSigned: LLVMDWARFTypeEncoding = 5       // DW_ATE_signed
    let dwFloat: LLVMDWARFTypeEncoding = 4        // DW_ATE_float
    let dwBoolean: LLVMDWARFTypeEncoding = 2      // DW_ATE_boolean
    let dwUnsignedChar: LLVMDWARFTypeEncoding = 8 // DW_ATE_unsigned_char
    let dwUnsigned: LLVMDWARFTypeEncoding = 7     // DW_ATE_unsigned

    // Runtime-fn declarations + the inert mutator seams (`__nomu_gc_alloc`/`__nomu_write_barrier`), cached
    // once each.
    var runtimeFns: [String: (fn: LLVMValueRef, ty: LLVMTypeRef)] = [:]
    var gcAllocFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?
    var allocSlowFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?   // the allocation miss path (`__nomu_alloc_slow`)
    var forwarderFns: [String: (fn: LLVMValueRef, ty: LLVMTypeRef)] = [:]   // the scheduler forwarders
    var barrierFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?
    var rememberFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?
    var rawAllocFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?
    var rawAllocUninitializedFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?
    var reserveZeroedFn: (fn: LLVMValueRef, ty: LLVMTypeRef)?
    var intFmt: LLVMValueRef?
    var uintFmt: LLVMValueRef?
    var strFmt: LLVMValueRef?
    // §6.6 — inline the allocation TLAB bump fast path; off (`opt.inline_alloc: false`) sends every allocation
    // to the out-of-line `rtTlabAlloc` for A/B measurement.
    var inlineAlloc = true
    // `+ - *` trap on overflow (`opt.overflow_checks`, on in debug); off, they wrap (`EgressArithmetic`).
    var overflowChecks = true
    // A write a loop made unique before it began (`__arraySetUnique`) tests its buffer anyway, trapping when it is
    // marked: on in debug, where it checks the pass that proved it (`ArrayUniqueness`).
    var checksUniqueWrites = false
    var arrayTBAA: (header: LLVMValueRef, element: LLVMValueRef)?   // `tagArrayHeader`, `tagArrayElement`
    // Measurement only (`measure.*`, task 243.1), each unsound while anything collects: no deopt bundles (the
    // statepoint rewrite is skipped, so a bundle would ride an ordinary call), no shaped homes or volatile
    // reloads, no loop-header polls.
    var measureNoStatepoints = false
    var measureNoShapedHomes = false
    var measureNoLoopPolls = false
    var measureNoStackChecks = false
    var dictionaries: [String: DictionaryInstance] = [:]  // the dictionaries this module's concrete calls pass
    var dictionaryGlobals: [String: LLVMValueRef] = [:]   // and their constants, by `dictionaryKey`
    var callAdapters: [String: LLVMValueRef] = [:]        // by the function type they call
    var entryAdapters: [String: LLVMValueRef] = [:]       // by the function type they enter
    var recipes: [String: DictionaryRecipe] = [:]         // this module's recipes, by symbol
    var measureLibcDirect = false        // `measure.libc_direct`: libc calls skip the stack switch
    var measureNoNonNull = false         // `measure.no_nonnull`: loads state no `!nonnull`
    // Functions whose address `Runtime.ofFunc` takes: entries a thread, a fiber or a signal starts in, which no
    // indirect call in Nomu code reaches (`FrameTable.entries`).
    var runtimeEntries: Set<String> = []
    // The `full` recording level (`gc.record: full`): the inline allocation hit path counts each object and
    // its bytes in the carrier record's TLAB (`allocObjects` @48, `allocBytes` @56).
    var countsAllocations = false
    // The write barrier, which only a generational plan needs (`gc.plan: genimmix`). Off (`immix`), the
    // barrier seams are a plain store and nothing.
    var emitsWriteBarrier = true

    init(ctx: LLVMContextRef, mod: LLVMModuleRef) {
        self.ctx = ctx
        self.mod = mod
        b = LLVMCreateBuilderInContext(ctx)
        i8ptr = LLVMPointerType(LLVMInt8TypeInContext(ctx), 0)
        p1 = LLVMPointerType(LLVMInt8TypeInContext(ctx), 1)
        i1 = LLVMInt1TypeInContext(ctx)
        i8 = LLVMInt8TypeInContext(ctx)
        i32 = LLVMInt32TypeInContext(ctx)
        i64 = LLVMInt64TypeInContext(ctx)
        f64 = LLVMDoubleTypeInContext(ctx)
        voidTy = LLVMVoidTypeInContext(ctx)
        // String is a 16-byte bit-stealing value `{ i64 word0, i64 word1 }` (task 121 Representation):
        // `word0` is inline bytes / a buffer pointer by case, `word1` carries the tag (top nibble) + count.
        var fields: [LLVMTypeRef?] = [i64, i64]
        strTy = fields.withUnsafeMutableBufferPointer {
            LLVMStructTypeInContext(ctx, $0.baseAddress, 2, /*packed=*/0)
        }
        // { i64 header (6.1.3 type-id), i8ptr fn }; captures follow, per closure. fn is addr0.
        var clo: [LLVMTypeRef?] = [i64, i8ptr]
        closureHdrTy = clo.withUnsafeMutableBufferPointer {
            LLVMStructTypeInContext(ctx, $0.baseAddress, 2, 0)
        }
        // { i64 header (6.1.3 type-id), i8ptr witness (static, addr0), p1 payload (managed) }
        var box: [LLVMTypeRef?] = [i64, i8ptr, p1]
        anyBoxTy = box.withUnsafeMutableBufferPointer {
            LLVMStructTypeInContext(ctx, $0.baseAddress, 3, 0)
        }
    }

    deinit { LLVMDisposeBuilder(b) }

    // MARK: - Foundational emission primitives (shared by both egresses)

    func fail(_ msg: String, _ span: Span) {
        if error == nil { error = "\(span): \(msg)" }
    }

    // `some I` is unboxed — resolve it to the concrete underlying (else pass the type through).
    func concreteUnderlying(_ t: Type) -> Type {
        if case .opaque(_, let owner) = t, let u = opaqueUnderlyings[owner] { return u }
        return t
    }

    func fnType(_ ret: LLVMTypeRef, _ params: [LLVMTypeRef], varArg: Bool = false) -> LLVMTypeRef {
        var ps: [LLVMTypeRef?] = params
        return ps.withUnsafeMutableBufferPointer {
            LLVMFunctionType(ret, $0.baseAddress, UInt32(params.count), varArg ? 1 : 0)
        }!
    }

    func structTy(_ elems: [LLVMTypeRef], packed: Bool = false) -> LLVMTypeRef {
        var es: [LLVMTypeRef?] = elems
        return es.withUnsafeMutableBufferPointer {
            LLVMStructTypeInContext(ctx, $0.baseAddress, UInt32(elems.count), packed ? 1 : 0)
        }!
    }

    func setStructBody(_ st: LLVMTypeRef, _ elems: [LLVMTypeRef], packed: Bool = false) {
        var es: [LLVMTypeRef?] = elems
        es.withUnsafeMutableBufferPointer {
            LLVMStructSetBody(st, $0.baseAddress, UInt32(elems.count), packed ? 1 : 0)
        }
    }

    func constStruct(_ ty: LLVMTypeRef, _ vals: [LLVMValueRef?]) -> LLVMValueRef {
        var vs = vals
        return vs.withUnsafeMutableBufferPointer {
            LLVMConstNamedStruct(ty, $0.baseAddress, UInt32(vals.count))
        }!
    }
}

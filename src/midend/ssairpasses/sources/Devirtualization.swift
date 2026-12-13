import ssair
import support

// Devirtualization (M7 · 7.4). Rewrite a `call .witness` to a `call .direct` where the concrete
// conformer is statically known. After whole-program monomorphization (M5) resolves generic dispatch
// and ssairgen devirtualizes `some I`/opaque at lowering, the residual target is the **locally
// constructed box**: a `.witness(receiver, I, m)` whose `receiver` is defined by a `box(value: v, …)`
// in the same function. The concrete conformer is then `v`'s type `T`, and the call becomes
// `.direct("m:T:m", self: v, …)` — the exact shape ssairgen emits for a concrete `v.m(…)` call.
//
// Besides removing the dynamic dispatch, this un-uses the box: its result stops being a witness
// receiver, so a locally-dispatched box then falls out through StackPromotion (7.3) / dead-alloca DCE.
// Devirt therefore runs *before* EA in the pipeline (§7.0.4: devirt → inline → EA/BCE).
public struct Devirtualize: SSAPass {
    public init() {}
    public var name: String { "devirtualization" }

    public func run(_ module: inout SSAModule) {
        // Concrete method targets present in the module + their mutating-ness (the self-ABI depends on
        // it). Keyed by the mangled `m:Type:method` name ssairgen emits (`ModuleContext.methodSymbol`).
        var mutatingByName: [String: Bool] = [:]
        // Each target's value parameters after `self`, and its result: a requirement that mentions `Self` takes or
        // returns the existential through the witness, while the conformer's method has the concrete type.
        var signatureByName: [String: (params: [Type], ret: Type)] = [:]
        for f in module.functions {
            mutatingByName[f.name] = f.isMutating
            signatureByName[f.name] = (f.params.dropFirst().map(\.type), f.returnType)
        }

        for fi in module.functions.indices {
            // A box result id → (payload value, concrete type name, payload is a reference type, an actor).
            var boxDef: [Int: (payload: SSAValue, type: String, isRef: Bool, isActor: Bool)] = [:]
            for blk in module.functions[fi].blocks {
                for inst in blk.insts {
                    guard case .box(let v, _, _) = inst.kind, let r = inst.result,
                          case .named(let t, let kind) = v.type else { continue }
                    boxDef[r.id] = (v, t, kind == .class_ || kind == .actor_, kind == .actor_)
                }
            }
            if boxDef.isEmpty { continue }

            var nextId = maxValueId(module.functions[fi]) + 1
            for bi in module.functions[fi].blocks.indices {
                var out: [SSAInst] = []
                for inst in module.functions[fi].blocks[bi].insts {
                    guard case .call(let c) = inst.kind,
                          case .witness(let recv, _, let method) = c.kind,
                          let box = boxDef[recv.id] else { out.append(inst); continue }
                    // An actor satisfies a requirement with a handler, so the call is a send, as it is written on the
                    // actor itself. The message keeps the arguments, a holder beside the caller's, so each one that may
                    // hold an array is copied first; move inference makes the copy a move at the caller's last use,
                    // and the egress marks nothing for a value that holds no array.
                    if box.isActor {
                        var args: [SSAValue] = []
                        for a in c.args {
                            guard mayHoldArrays(a.type) else { args.append(a); continue }
                            let copy = SSAValue(id: nextId, type: a.type); nextId += 1
                            out.append(SSAInst(result: copy, kind: .copyValue(a, isMove: false), span: inst.span))
                            args.append(copy)
                        }
                        out.append(SSAInst(result: nil, kind: .actorSend(receiver: box.payload, handler: method, args: args),
                                           span: inst.span))
                        continue
                    }
                    // Mirrors `ModuleContext.methodSymbol` (ssairgen). Guarding on the target existing
                    // makes an absent/mismatched name a safe no-op rather than a bad call.
                    let target = "m:\(box.type):\(method)"
                    guard let mutating = mutatingByName[target] else { out.append(inst); continue }
                    // Self ABI: a reference-type self is always the object pointer (`v`); a non-mutating
                    // value self is the value (`v`). A mutating value method wants the receiver's
                    // *address* and would mutate storage separate from the box's copy — skip it.
                    if !box.isRef && mutating { out.append(inst); continue }
                    // A `Self` in the requirement is the existential at the call and the concrete type in the target,
                    // so the call stays a witness call there.
                    guard let sig = signatureByName[target], sig.params == c.args.map(\.type),
                          sig.ret == (inst.result?.type ?? .void) else { out.append(inst); continue }
                    let direct = SSACall(kind: .direct(target), args: [box.payload] + c.args, typeArgs: c.typeArgs)
                    out.append(SSAInst(result: inst.result, kind: .call(direct), span: inst.span))
                }
                module.functions[fi].blocks[bi].insts = out
            }
        }
    }
}

// Whether a value of type `t` may hold an array buffer: an array, a struct or enum (by its fields), or a generic
// value. A reference, a closure or an existential holds none.
func mayHoldArrays(_ t: Type) -> Bool {
    switch t {
    case .array, .named(_, .struct_), .named(_, .enum_), .typeParam, .generic, .opaque: return true
    default: return false
    }
}

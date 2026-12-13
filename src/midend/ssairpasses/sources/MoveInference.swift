import ssair
import support

// Move inference (`inference.md`, uniqueness form 1; task 276): a `copyValue` whose operand this function owns
// and never uses again is a move. The operand's array buffers then gain no second holder, so the copy marks
// nothing, and a later mutation through the new holder writes in place.
//
// Owned: a value built here (an array literal, a struct or enum, a call's result, a copy) and a φ whose incoming
// values are all owned. Anything else is borrowed: a parameter (its caller holds it), a load (memory holds it), a
// field or payload read out of an aggregate. A copy of a borrowed value always marks. So does a copy of a
// buffer-held value in a compiled-once body (a type parameter or a composed generic): its SSA value is the
// address of bytes another holder may own.
public struct MoveInference: SSAPass {
    public let name = "moves"
    public init() {}

    public func run(_ module: inout SSAModule) {
        for fi in module.functions.indices { inferMoves(&module.functions[fi]) }
    }
}

private func inferMoves(_ f: inout SSAFunction) {
    var operands = Set<Int>()
    for b in f.blocks {
        for inst in b.insts { if case .copyValue(let v, false) = inst.kind { operands.insert(v.id) } }
    }
    if operands.isEmpty { return }
    let owned = ownedValues(f)
    let live = computeSlotLiveness(f, tracked: operands)
    for bi in f.blocks.indices {
        let bid = f.blocks[bi].id
        for ii in f.blocks[bi].insts.indices {
            let inst = f.blocks[bi].insts[ii]
            guard case .copyValue(let v, false) = inst.kind, owned.contains(v.id), !isBufferHeld(v.type),
                  let after = live.liveOutInst[bid]?[ii], !after.contains(v.id) else { continue }
            f.blocks[bi].insts[ii] = SSAInst(result: inst.result, kind: .copyValue(v, isMove: true), span: inst.span)
        }
    }
}

// The values this function owns: built here, or a φ of owned values. The φs are solved optimistically (all owned,
// then any with a borrowed incoming value dropped until none changes), so a loop-carried owned value stays owned.
private func ownedValues(_ f: SSAFunction) -> Set<Int> {
    var owned = Set<Int>()
    for b in f.blocks {
        for inst in b.insts {
            guard let r = inst.result else { continue }
            switch inst.kind {
            case .arrayLit, .copyValue, .call, .makeStruct, .makeEnum: owned.insert(r.id)
            default: break
            }
        }
    }
    var incoming: [Int: [Int]] = [:]   // φ → the values its edges pass
    let params = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, $0.params) })
    func edge(_ target: Int, _ args: [SSAValue]) {
        for (p, a) in zip(params[target] ?? [], args) { incoming[p.id, default: []].append(a.id) }
    }
    for b in f.blocks {
        switch b.terminator.kind {
        case .br(let target, let args):
            edge(target, args)
        case .condBr(_, let then, let thenArgs, let els, let elseArgs):
            edge(then, thenArgs); edge(els, elseArgs)
        case .switchOn(_, let cases, let def, let defArgs):
            for c in cases { edge(c.target, c.args) }
            edge(def, defArgs)
        case .ret, .unreachable:
            break
        }
    }
    var phis = Set(f.blocks.flatMap { $0.params.map(\.id) })
    owned.formUnion(phis)
    var changed = true
    while changed {
        changed = false
        for p in phis where !(incoming[p] ?? []).allSatisfy(owned.contains) {
            owned.remove(p); phis.remove(p); changed = true
        }
    }
    return owned
}

// A type whose value a compiled-once body holds by address: a type parameter, or a composed generic struct or enum.
// A copy of a generic class (a reference) is never emitted, since a class holds no array inline.
private func isBufferHeld(_ t: Type) -> Bool {
    switch t {
    case .typeParam, .generic: return true
    default: return false
    }
}

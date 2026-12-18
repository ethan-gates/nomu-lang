import ssair
import support

// Copy-on-write in loops (task 276; `c-types.md` §3.3). A write to an array tests its buffer's copy-on-write bits and
// copies a marked buffer first, so each write in a loop is a header load, a test and a call that can stop. For a loop
// that writes an array it shares with nothing, the buffer is made unique once before the loop (`__arrayUnique`) and
// the loop's writes skip the test (`__arraySetUnique`): a loop with no other call then has none, and strip mining
// reaches it (`LoopPolls.cpp`). Swift's optimizer does the same (`COWArrayOpt`).
//
// The array is a loop header's parameter, together with the buffers that flow from it inside the loop: each write's
// result, and a block parameter whose incoming values are all among them. The loop qualifies for it when
//   • every value the loop passes back to the header for it is one of them, so no other array replaces it;
//   • every use of them inside the loop is a write's buffer, a count (`arrayLen`, `__array_count_int`), an element
//     read, or an edge to one of those parameters or out of the loop, so nothing copies, keeps, lends or passes the
//     buffer, and nothing else writes it;
//   • a write to it runs on every iteration (its block dominates every edge back to the header), so the copy before
//     the loop is one the loop makes anyway, unless it runs no iteration;
//   • the header has one predecessor outside the loop, ending in a plain branch to it.
// Nothing else reaches a local's buffer: closures capture by value, another fiber holds it only after a crossing,
// which marks it, and the collector only clears bits. Loops are taken outermost first, so the outermost loop that
// qualifies covers the loops inside it. A debug build keeps the test on the loop's writes and traps on a marked
// buffer (`EgressArrays.emitArraySetUnique`).
public struct ArrayUniqueness: SSAPass {
    public let name = "array-uniqueness"
    public init() {}

    public func run(_ module: inout SSAModule) {
        for i in module.functions.indices { hoistUniqueness(&module.functions[i]) }
    }
}

private let writes: Set<String> = ["__arraySet", "__arraySetUnique"]

// A natural loop: its header, its blocks (the header among them), and the blocks with an edge back to the header.
private struct Loop {
    let header: Int
    var blocks: Set<Int>
    var latches: [Int]
}

private func edges(_ t: SSATermKind) -> [(target: Int, args: [SSAValue])] {
    switch t {
    case .br(let target, let args): return [(target, args)]
    case .condBr(_, let then, let thenArgs, let els, let elseArgs): return [(then, thenArgs), (els, elseArgs)]
    case .switchOn(_, let cases, let defaultTarget, let defaultArgs):
        return cases.map { ($0.target, $0.args) } + [(defaultTarget, defaultArgs)]
    case .ret, .unreachable: return []
    }
}

// The values an instruction reads.
private func operands(_ k: SSAInstKind) -> [SSAValue] {
    var out: [SSAValue] = []
    _ = remapOperands(k) { out.append($0); return $0 }
    return out
}

private func hoistUniqueness(_ f: inout SSAFunction) {
    var index: [Int: Int] = [:]
    var preds: [Int: [Int]] = [:]
    for (i, blk) in f.blocks.enumerated() {
        index[blk.id] = i
        for s in successors(blk.terminator.kind) { preds[s, default: []].append(blk.id) }
    }
    var nextId = maxValueId(f) + 1
    for loop in naturalLoops(f, preds).sorted(by: { $0.blocks.count > $1.blocks.count }) {
        let outside = (preds[loop.header] ?? []).filter { !loop.blocks.contains($0) }
        guard outside.count == 1, let pi = index[outside[0]], let hi = index[loop.header],
              case .br(let target, _) = f.blocks[pi].terminator.kind, target == loop.header else { continue }
        for (k, param) in f.blocks[hi].params.enumerated() {
            guard case .array = param.type, let sites = writeSites(f, loop, param, index, preds) else { continue }
            // A loop inside one that qualified is already covered.
            if sites.allSatisfy({ isWrite(f.blocks[$0.block].insts[$0.inst], "__arraySetUnique") }) { continue }
            guard case .br(_, var args) = f.blocks[pi].terminator.kind else { continue }
            let unique = SSAValue(id: nextId, type: param.type)
            nextId += 1
            let span = f.blocks[pi].terminator.span
            f.blocks[pi].insts.append(SSAInst(result: unique, kind: .call(SSACall(kind: .direct("__arrayUnique"), args: [args[k]])),
                                              span: span))
            args[k] = unique
            f.blocks[pi].terminator = SSATerm(kind: .br(target: loop.header, args: args), span: span)
            for site in sites {
                let inst = f.blocks[site.block].insts[site.inst]
                guard case .call(let c) = inst.kind else { continue }
                f.blocks[site.block].insts[site.inst] = SSAInst(
                    result: inst.result, kind: .call(SSACall(kind: .direct("__arraySetUnique"), args: c.args, typeArgs: c.typeArgs)),
                    span: inst.span)
            }
        }
    }
}

private func isWrite(_ inst: SSAInst, _ name: String) -> Bool {
    if case .call(let c) = inst.kind, case .direct(let n) = c.kind { return n == name }
    return false
}

// The natural loops of `f`: each back edge's target (found by a depth-first walk, an edge to a block still on the
// walk's stack) with the blocks that reach the edge's source without passing the target.
private func naturalLoops(_ f: SSAFunction, _ preds: [Int: [Int]]) -> [Loop] {
    var succ: [Int: [Int]] = [:]
    for blk in f.blocks { succ[blk.id] = successors(blk.terminator.kind) }
    var loops: [Int: Loop] = [:]
    var state: [Int: Int] = [:]   // absent: unvisited, 1: on the stack, 2: done
    guard let entry = f.blocks.first?.id else { return [] }
    var stack: [(node: Int, next: Int)] = [(entry, 0)]
    state[entry] = 1
    while let top = stack.last {
        let succs = succ[top.node] ?? []
        if top.next < succs.count {
            stack[stack.count - 1].next += 1
            let s = succs[top.next]
            switch state[s] ?? 0 {
            case 0: state[s] = 1; stack.append((s, 0))
            case 1: loops[s, default: Loop(header: s, blocks: [s], latches: [])].latches.append(top.node)
            default: break
            }
        } else {
            state[top.node] = 2
            stack.removeLast()
        }
    }
    for (h, loop) in loops {
        var body: Set<Int> = [h]
        var work = loop.latches
        while let b = work.popLast() {
            guard body.insert(b).inserted else { continue }
            work += preds[b] ?? []
        }
        loops[h]?.blocks = body
    }
    return Array(loops.values)
}

// The writes of the array `param` names in `loop`, when the loop qualifies for it (above); nil otherwise.
private func writeSites(_ f: SSAFunction, _ loop: Loop, _ param: SSAValue, _ index: [Int: Int],
                        _ preds: [Int: [Int]]) -> [(block: Int, inst: Int)]? {
    let blocks = f.blocks.indices.filter { loop.blocks.contains(f.blocks[$0].id) }
    // The buffers: the header's parameter, each write's result, and each block parameter fed only by them. A
    // parameter is taken when any value reaching it is one, since its others may be writes of it (an inner loop's
    // header, fed by the outer value and its own writes); once nothing more is added, every value reaching a
    // parameter taken must be one.
    func incoming(_ blk: SSABlock, _ j: Int) -> [SSAValue] {
        (preds[blk.id] ?? []).flatMap { p in
            edges(f.blocks[index[p]!].terminator.kind).filter { $0.target == blk.id }.map { $0.args[j] }
        }
    }
    var buffers: Set<Int> = [param.id]
    var changed = true
    while changed {
        changed = false
        for bi in blocks {
            let blk = f.blocks[bi]
            for inst in blk.insts {
                if case .call(let c) = inst.kind, case .direct(let n) = c.kind, writes.contains(n),
                   let r = inst.result, buffers.contains(c.args[0].id), buffers.insert(r.id).inserted {
                    changed = true
                }
            }
            guard blk.id != loop.header else { continue }
            for (j, q) in blk.params.enumerated() where !buffers.contains(q.id) {
                if incoming(blk, j).contains(where: { buffers.contains($0.id) }) {
                    buffers.insert(q.id)
                    changed = true
                }
            }
        }
    }
    for bi in blocks where f.blocks[bi].id != loop.header {
        let blk = f.blocks[bi]
        for (j, q) in blk.params.enumerated() where buffers.contains(q.id) {
            if !incoming(blk, j).allSatisfy({ buffers.contains($0.id) }) { return nil }   // another array joins it
        }
    }
    // Every value passed back to the header for it is one of them, and none is passed for another of its parameters.
    let headerParams = f.blocks[index[loop.header]!].params
    for l in loop.latches {
        for e in edges(f.blocks[index[l]!].terminator.kind) where e.target == loop.header {
            for (j, a) in e.args.enumerated() where (headerParams[j].id == param.id) != buffers.contains(a.id) {
                return nil
            }
        }
    }
    // Every use inside the loop is a write's buffer, a count, an element read, or an edge to a buffer or out.
    var loads: [Int: Bool] = [:]   // element addresses: whether only loads read them
    for blk in f.blocks {
        for inst in blk.insts {
            for o in operands(inst.kind) {
                if case .load = inst.kind { continue }
                loads[o.id] = false
            }
        }
        for o in termOperands(blk.terminator.kind) { loads[o.id] = false }
        for e in edges(blk.terminator.kind) { for a in e.args { loads[a.id] = false } }
    }
    var sites: [(block: Int, inst: Int)] = []
    for bi in blocks {
        let blk = f.blocks[bi]
        for (ii, inst) in blk.insts.enumerated() {
            let used = operands(inst.kind).filter { buffers.contains($0.id) }
            if used.isEmpty { continue }
            switch inst.kind {
            case .call(let c):
                guard case .direct(let n) = c.kind else { return nil }
                if n == "__array_count_int", c.args.count == 1 { break }   // `a.count`
                guard writes.contains(n), buffers.contains(c.args[0].id),
                      !c.args.dropFirst().contains(where: { buffers.contains($0.id) }) else { return nil }
                sites.append((bi, ii))
            case .arrayLen:
                break
            case .elementAddr(let base, let i):
                guard buffers.contains(base.id), !buffers.contains(i.id), let r = inst.result, loads[r.id] ?? true else { return nil }
            default:
                return nil
            }
        }
        for o in termOperands(blk.terminator.kind) where buffers.contains(o.id) { return nil }
        for e in edges(blk.terminator.kind) {
            guard loop.blocks.contains(e.target), let ti = index[e.target] else { continue }   // out of the loop
            for (j, a) in e.args.enumerated() where buffers.contains(a.id) && !buffers.contains(f.blocks[ti].params[j].id) {
                return nil
            }
        }
    }
    if sites.isEmpty { return nil }
    // A write runs on every iteration: its block dominates every latch.
    let dom = dominators(loop, f, index, preds)
    let writeBlocks = Set(sites.map { f.blocks[$0.block].id })
    guard writeBlocks.contains(where: { w in loop.latches.allSatisfy { dom[$0]?.contains(w) == true } }) else { return nil }
    return sites
}

// The values a terminator reads other than its edges' arguments: a condition, a scrutinee, a returned value.
private func termOperands(_ t: SSATermKind) -> [SSAValue] {
    switch t {
    case .condBr(let cond, _, _, _, _): return [cond]
    case .switchOn(let scrutinee, _, _, _): return [scrutinee]
    case .ret(let v): return v.map { [$0] } ?? []
    case .br, .unreachable: return []
    }
}

// Each loop block's dominators within the loop, the header the root.
private func dominators(_ loop: Loop, _ f: SSAFunction, _ index: [Int: Int], _ preds: [Int: [Int]]) -> [Int: Set<Int>] {
    let all = loop.blocks
    var dom: [Int: Set<Int>] = [:]
    for b in all { dom[b] = b == loop.header ? [b] : all }
    var changed = true
    while changed {
        changed = false
        for blk in f.blocks where all.contains(blk.id) && blk.id != loop.header {
            var d = all
            for p in preds[blk.id] ?? [] where all.contains(p) { d.formIntersection(dom[p] ?? all) }
            d.insert(blk.id)
            if d != dom[blk.id] { dom[blk.id] = d; changed = true }
        }
    }
    return dom
}

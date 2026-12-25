import ssair

// Known-constructor threading (Swift SIL's `switch_enum` jump threading, GHC's case-of-known-constructor). A block
// that receives an enum and switches on its tag at once, entered along an edge that passes a value `makeEnum` built,
// is skipped on that edge: the edge goes straight to the case the value has. Inlining makes such joins wherever a
// function returns an enum from several places. `for x in e`'s `next()` returns `.some` with the iterator's state
// advanced and `.none` with it unchanged; merged at the join, the state reaches LLVM as `current + (current < end)`
// on the loop's back edge, which LLVM does not simplify once the body has control flow of its own, and the loop
// loses its plain counter. Threaded, only the advanced state goes around the loop.
//
// The join holds only the `enumTag` its `switch` reads, and is not a loop header, so no threaded edge bypasses a
// poll (I9). A case it threads to has the join as its only predecessor, so the threaded edge is no back edge; the
// function's loop headers are compared before and after, and a function whose headers changed is left as it was.
// The join's parameters may be used outside it only where a case it threads to dominates: each such case takes the
// parameters it uses as parameters of its own, from the join and from each threaded edge. A case argument may name
// the join's parameters, and not its tag.
//
// Then a case's enum parameter that every edge passes a `makeEnum` of that case to, read only by `extractPayload`,
// is replaced by the payload fields it reads, and the `makeEnum`s left unused go: a value built and matched at once
// is never built. Runs after inlining, which makes the joins.
public struct ConstructorThreading: SSAPass {
    public init() {}
    public var name: String { "constructor-threading" }

    public func run(_ module: inout SSAModule) {
        for fi in module.functions.indices where !module.functions[fi].blocks.isEmpty {
            let before = module.functions[fi]
            var f = before
            let headers = loopHeaders(f)
            var changed = false
            // A threaded edge can make another join's edge one that passes a known value; bounded, as each round
            // removes a join or ends.
            for _ in 0..<8 {
                guard threadOne(&f, headers) else { break }
                changed = true
            }
            guard changed else { continue }
            forwardPayloads(&f)
            removeDeadEnums(&f)
            module.functions[fi] = loopHeaders(f) == headers ? f : before
        }
    }

    // Threads every edge it can into the first join that has one; false when none does.
    private func threadOne(_ f: inout SSAFunction, _ headers: Set<Int>) -> Bool {
        let g = Graph(f)
        let entry = f.blocks[0].id
        for join in f.blocks where join.id != entry && !headers.contains(join.id) {
            guard join.insts.count == 1, let tag = join.insts[0].result,
                  case .enumTag(let subject) = join.insts[0].kind,
                  let subjectIndex = join.params.firstIndex(where: { $0.id == subject.id }),
                  case .switchOn(let scrutinee, let cases, let defaultTarget, let defaultArgs) = join.terminator.kind,
                  scrutinee.id == tag.id,
                  !(cases.flatMap(\.args) + defaultArgs).contains(where: { $0.id == tag.id }),
                  g.useBlocks[tag.id] == [join.id] else { continue }
            // The cases an edge may thread to: those whose only predecessor is the join.
            let targets = Set(cases.map(\.target) + [defaultTarget]).filter { t in g.preds[t]?.allSatisfy { $0 == join.id } ?? false }
            let region = Dictionary(uniqueKeysWithValues: targets.map { ($0, g.dominated(by: $0)) })
            // Every use of a join parameter outside the join lies where one of those cases dominates.
            let paramIds = Set(join.params.map(\.id))
            guard paramIds.allSatisfy({ id in
                (g.useBlocks[id] ?? []).allSatisfy { b in b == join.id || region.values.contains { $0.contains(b) } }
            }) else { continue }
            // The edges into the join that pass a value of a known case, and where each goes.
            func destination(_ caseIndex: Int) -> (target: Int, args: [SSAValue]) {
                if let c = cases.first(where: { $0.value == caseIndex }) { return (c.target, c.args) }
                return (defaultTarget, defaultArgs)
            }
            var threads: [(pred: Int, edge: Int, target: Int, args: [SSAValue])] = []
            for p in Set(g.preds[join.id] ?? []).sorted() {
                guard let pb = f.blocks.first(where: { $0.id == p }) else { continue }
                for (k, e) in edges(pb.terminator.kind).enumerated() where e.target == join.id && subjectIndex < e.args.count {
                    guard case .makeEnum(_, let caseIndex, _)? = g.defs[e.args[subjectIndex].id] else { continue }
                    let d = destination(caseIndex)
                    guard targets.contains(d.target) else { continue }
                    threads.append((p, k, d.target, d.args))
                }
            }
            if threads.isEmpty { continue }

            // Each case threaded to takes the join parameters used where it dominates as parameters of its own.
            var nextId = freshBase(f)
            var added: [Int: [(param: SSAValue, fresh: SSAValue)]] = [:]
            for t in Set(threads.map(\.target)) {
                let inRegion = region[t]!
                added[t] = join.params.filter { q in (g.useBlocks[q.id] ?? []).contains { inRegion.contains($0) } }.map { q in
                    defer { nextId += 1 }
                    return (q, SSAValue(id: nextId, type: q.type))
                }
            }
            for bi in f.blocks.indices {
                let id = f.blocks[bi].id
                if let new = added[id], !new.isEmpty {
                    f.blocks[bi].params += new.map(\.fresh)
                }
                // Uses of a join parameter where a threaded case dominates read that case's parameter.
                var renames: [Int: SSAValue] = [:]
                for (t, new) in added where region[t]!.contains(id) { for n in new { renames[n.param.id] = n.fresh } }
                if !renames.isEmpty {
                    let r = { (v: SSAValue) in renames[v.id] ?? v }
                    f.blocks[bi].insts = f.blocks[bi].insts.map { SSAInst(result: $0.result, kind: remapOperands($0.kind, r), span: $0.span) }
                    f.blocks[bi].terminator = SSATerm(kind: remapOperands(f.blocks[bi].terminator.kind, r), span: f.blocks[bi].terminator.span)
                }
            }
            // The join passes its own parameters to the cases that took them.
            if let ji = f.blocks.firstIndex(where: { $0.id == join.id }) {
                f.blocks[ji].terminator = SSATerm(kind: mapEdges(f.blocks[ji].terminator.kind) { _, target, args in
                    (target, args + (added[target] ?? []).map(\.param))
                }, span: join.terminator.span)
            }
            // Each threaded edge goes to its case, with the case's arguments and the parameters it took, the join's
            // parameters read as the values the edge passed.
            for (p, edgesOfP) in Dictionary(grouping: threads, by: \.pred) {
                guard let pi = f.blocks.firstIndex(where: { $0.id == p }) else { continue }
                let byEdge = Dictionary(uniqueKeysWithValues: edgesOfP.map { ($0.edge, $0) })
                f.blocks[pi].terminator = SSATerm(kind: mapEdges(f.blocks[pi].terminator.kind) { k, target, args in
                    guard let t = byEdge[k] else { return (target, args) }
                    var passed: [Int: SSAValue] = [:]
                    for (i, q) in join.params.enumerated() where i < args.count { passed[q.id] = args[i] }
                    let caseArgs = t.args.map { passed[$0.id] ?? $0 }
                    return (t.target, caseArgs + (added[t.target] ?? []).map { passed[$0.param.id]! })
                }, span: f.blocks[pi].terminator.span)
            }
            // Blocks no path reaches any more go: the join, once every edge into it is threaded, and a case only it
            // reached, which may read its parameters.
            var reached: Set<Int> = [entry]
            var work = [entry]
            let succ = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, successors($0.terminator.kind)) })
            while let b = work.popLast() {
                for s in succ[b] ?? [] where reached.insert(s).inserted { work.append(s) }
            }
            f.blocks.removeAll { !reached.contains($0.id) }
            return true
        }
        return false
    }

    // A block parameter of enum type that every incoming edge passes a `makeEnum` of one case to, read only by
    // `extractPayload` of that case, becomes the payload fields read: each edge passes the fields its `makeEnum` was
    // built from.
    private func forwardPayloads(_ f: inout SSAFunction) {
        var nextId = freshBase(f)
        var g = Graph(f)
        var progress = true
        while progress {
            progress = false
            for blk in f.blocks {
                for (pi, p) in blk.params.enumerated() {
                    let incoming = g.incoming[blk.id] ?? []
                    guard !incoming.isEmpty else { continue }
                    var caseIndex: Int? = nil
                    var fieldsPerEdge: [[SSAValue]] = []
                    var known = true
                    for e in incoming {
                        guard pi < e.args.count, case .makeEnum(_, let c, let fields)? = g.defs[e.args[pi].id],
                              caseIndex == nil || caseIndex == c else { known = false; break }
                        caseIndex = c
                        fieldsPerEdge.append(fields)
                    }
                    guard known, let c = caseIndex else { continue }
                    // Every use reads a payload field of that case.
                    var reads: [(block: Int, inst: Int, field: Int)] = []
                    var onlyReads = true
                    for b in f.blocks {
                        for (ii, inst) in b.insts.enumerated() {
                            var uses = false
                            _ = remapOperands(inst.kind) { if $0.id == p.id { uses = true }; return $0 }
                            guard uses else { continue }
                            if case .extractPayload(let base, let ci, let fi) = inst.kind, base.id == p.id, ci == c {
                                reads.append((b.id, ii, fi))
                            } else { onlyReads = false }
                        }
                        var termUses = false
                        _ = remapOperands(b.terminator.kind) { if $0.id == p.id { termUses = true }; return $0 }
                        if termUses { onlyReads = false }
                    }
                    guard onlyReads, fieldsPerEdge.allSatisfy({ fs in reads.allSatisfy { $0.field < fs.count } }) else { continue }
                    let fields = Array(Set(reads.map(\.field))).sorted()
                    guard let first = fieldsPerEdge.first else { continue }
                    let fresh = fields.map { fi -> SSAValue in defer { nextId += 1 }; return SSAValue(id: nextId, type: first[fi].type) }
                    let freshOf = Dictionary(uniqueKeysWithValues: zip(fields, fresh))
                    // The block's parameter becomes the fields; each read becomes the field's parameter.
                    var renames: [Int: SSAValue] = [:]
                    for bi in f.blocks.indices {
                        f.blocks[bi].insts = f.blocks[bi].insts.filter { inst in
                            guard let r = inst.result, case .extractPayload(let base, _, let fi) = inst.kind, base.id == p.id
                            else { return true }
                            renames[r.id] = freshOf[fi]!
                            return false
                        }
                        if f.blocks[bi].id == blk.id {
                            var params = f.blocks[bi].params
                            params.remove(at: pi)
                            params.insert(contentsOf: fresh, at: pi)
                            f.blocks[bi].params = params
                        }
                    }
                    let r = { (v: SSAValue) in renames[v.id] ?? v }
                    for bi in f.blocks.indices {
                        f.blocks[bi].insts = f.blocks[bi].insts.map { SSAInst(result: $0.result, kind: remapOperands($0.kind, r), span: $0.span) }
                        // Every edge into the block passes the fields in place of the enum.
                        let kind = mapEdges(f.blocks[bi].terminator.kind) { _, target, args in
                            guard target == blk.id, pi < args.count, case .makeEnum(_, _, let fs)? = g.defs[args[pi].id]
                            else { return (target, args) }
                            var a = args
                            a.remove(at: pi)
                            a.insert(contentsOf: fields.map { fs[$0] }, at: pi)
                            return (target, a)
                        }
                        f.blocks[bi].terminator = SSATerm(kind: remapOperands(kind, r), span: f.blocks[bi].terminator.span)
                    }
                    g = Graph(f)
                    progress = true
                    break
                }
                if progress { break }
            }
        }
    }

    // `makeEnum`s whose value nothing reads.
    private func removeDeadEnums(_ f: inout SSAFunction) {
        while true {
            let g = Graph(f)
            var removed = false
            for bi in f.blocks.indices {
                let kept = f.blocks[bi].insts.filter { inst in
                    guard case .makeEnum = inst.kind, let r = inst.result else { return true }
                    return g.useBlocks[r.id] != nil
                }
                if kept.count != f.blocks[bi].insts.count { f.blocks[bi].insts = kept; removed = true }
            }
            if !removed { return }
        }
    }

    private func freshBase(_ f: SSAFunction) -> Int {
        var m = 0
        for p in f.params { m = max(m, p.id) }
        for b in f.blocks {
            for p in b.params { m = max(m, p.id) }
            for i in b.insts { if let r = i.result { m = max(m, r.id) } }
        }
        return m + 1
    }
}

// A terminator's edges, in edge order (the order `successors` gives).
private func edges(_ kind: SSATermKind) -> [(target: Int, args: [SSAValue])] {
    switch kind {
    case .br(let t, let args):                      return [(t, args)]
    case .condBr(_, let t, let ta, let e, let ea):  return [(t, ta), (e, ea)]
    case .switchOn(_, let cases, let d, let da):    return cases.map { ($0.target, $0.args) } + [(d, da)]
    case .ret, .unreachable:                        return []
    }
}

// A terminator with each edge `k` (in edge order) replaced by `f(k, target, args)`.
private func mapEdges(_ kind: SSATermKind, _ f: (Int, Int, [SSAValue]) -> (Int, [SSAValue])) -> SSATermKind {
    switch kind {
    case .br(let t, let args):
        let (nt, na) = f(0, t, args)
        return .br(target: nt, args: na)
    case .condBr(let c, let t, let ta, let e, let ea):
        let (nt, nta) = f(0, t, ta), (ne, nea) = f(1, e, ea)
        return .condBr(cond: c, then: nt, thenArgs: nta, else: ne, elseArgs: nea)
    case .switchOn(let s, let cases, let d, let da):
        let mapped = cases.enumerated().map { i, c -> SSASwitchCase in
            let (nt, na) = f(i, c.target, c.args)
            return SSASwitchCase(value: c.value, target: nt, args: na)
        }
        let (nd, nda) = f(cases.count, d, da)
        return .switchOn(scrutinee: s, cases: mapped, defaultTarget: nd, defaultArgs: nda)
    case .ret, .unreachable:
        return kind
    }
}

// A function's definitions, uses, predecessors and incoming edges, and the blocks a block dominates.
private struct Graph {
    var defs: [Int: SSAInstKind] = [:]
    var useBlocks: [Int: Set<Int>] = [:]     // value id → the blocks that read it (an edge argument in its source)
    var preds: [Int: [Int]] = [:]            // block → its predecessors, once per edge
    var incoming: [Int: [(target: Int, args: [SSAValue])]] = [:]
    var succ: [Int: [Int]] = [:]
    let entry: Int

    init(_ f: SSAFunction) {
        entry = f.blocks[0].id
        for b in f.blocks {
            for inst in b.insts {
                if let r = inst.result { defs[r.id] = inst.kind }
                _ = remapOperands(inst.kind) { useBlocks[$0.id, default: []].insert(b.id); return $0 }
            }
            _ = remapOperands(b.terminator.kind) { useBlocks[$0.id, default: []].insert(b.id); return $0 }
            let es = edges(b.terminator.kind)
            succ[b.id] = es.map(\.target)
            for e in es {
                preds[e.target, default: []].append(b.id)
                incoming[e.target, default: []].append(e)
            }
        }
    }

    // The blocks `d` dominates: those reachable from the entry, less those still reachable with `d` removed.
    func dominated(by d: Int) -> Set<Int> {
        func reach(avoiding: Int?) -> Set<Int> {
            var seen: Set<Int> = [entry]
            var work = [entry]
            while let b = work.popLast() {
                for s in succ[b] ?? [] where s != avoiding && seen.insert(s).inserted { work.append(s) }
            }
            return seen
        }
        return reach(avoiding: nil).subtracting(reach(avoiding: d))
    }
}

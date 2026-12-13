import ssair
import support

// The copy lint (`lint.copies`; `c-types.md`, "Finding copies"): a warning at each array write that copies because a
// copy made earlier in the same function marked its buffer shared. It runs after inlining and move inference, so it
// sees the copies the program makes: a copy that became a move marks nothing and is not reported. A share made in
// another function or on another fiber is left to the run-time copy report (`NOMU_COPY_REPORT`).
//
// A forward dataflow over each function. A value's buffers are named by atoms: at a local path inside the value
// (struct field and enum payload steps) sits what a root holds at a path. A root is a value with buffers of its own:
// a parameter, a call's or a write's result, a literal, a read from the heap. A copy, a block parameter, a field or
// payload read and a struct built from values pass their operands' atoms on. A struct local lives in a stack slot,
// so a slot whose only uses are this function's own loads and stores has its contents tracked by path. A copy that
// is no move marks the holders its operand's atoms name; a write whose buffer's atoms meet a mark copies.
//
// Between the copy and the write a local of this function holds the buffer (the write's operand, the copy, or a
// slot), and the collector keeps the mark on a buffer a local holds, so each warning names a write that copies
// whenever it writes a buffer the named copy marked.
public struct CopyLint: SSAPass {
    public let name = "copy-lint"
    private let ownFiles: Set<String>
    private let sink: DiagnosticSink

    // `ownFiles`: the module's source files. A write elsewhere (code inlined from another module) is not reported; a
    // copy elsewhere is named by the call in this module that it was inlined from. The warnings go to `sink`, one per
    // write, in source order.
    public init(ownFiles: Set<String>, into sink: DiagnosticSink) {
        self.ownFiles = ownFiles; self.sink = sink
    }

    public func run(_ module: inout SSAModule) {
        // One warning per write: specializations and inlined copies of a function repeat its writes. A function
        // spliced into its caller carries the call's span on every instruction (`Inline`), so a copy and a write at
        // one span came from one callee, whose own body reports them at their lines.
        var byWrite: [String: CopyFinding] = [:]
        for f in module.functions {
            var flow = CopyFlow(f, ownFiles: ownFiles)
            for finding in flow.findings()
            where ownFiles.contains(finding.write.file)
                && !(finding.write.file == finding.copy.file && finding.write == finding.copy) {
                let key = "\(finding.write.file):\(finding.write.startOffset):\(finding.write.endOffset)"
                if let kept = byWrite[key], kept.rank >= finding.rank { continue }
                byWrite[key] = finding
            }
        }
        let ordered = byWrite.values.sorted {
            ($0.write.file, $0.write.startOffset) < ($1.write.file, $1.write.startOffset)
        }
        for finding in ordered { sink.warning(finding.message, at: finding.write) }
    }
}

// A write that copies and the copy that marked its buffer. `rank` orders two findings for one write: a copy on every
// iteration first, then the copy made last.
private struct CopyFinding {
    let write: Span
    let copy: Span
    let message: String
    let rank: (Int, Int)
}

// At `local` inside a value sits what `root` holds at `path`. A root is a value id; a copy's result also carries a
// tag root (`tag`), so a write can tell whether it writes the copy or the original.
private struct Atom: Hashable {
    var local: [Int]
    var root: Int
    var path: [Int]
}

// A marked holder: what `root` holds at `path`, and every buffer below it.
private struct Holder: Hashable {
    var root: Int
    var path: [Int]
}

// A place in a tracked stack slot: the slot's id and the field steps into it.
private struct SlotPath: Hashable {
    var slot: Int
    var path: [Int]
}

// The facts at a point: the copies that marked each holder, and what each tracked slot place holds.
private struct FlowState: Equatable {
    var marks: [Holder: Set<Int>] = [:]
    var slots: [SlotPath: Set<Atom>] = [:]

    mutating func merge(_ other: FlowState) {
        for (k, v) in other.marks { marks[k, default: []].formUnion(v) }
        for (k, v) in other.slots { slots[k, default: []].formUnion(v) }
    }
}

private let writeBuiltins: Set<String> = ["__arraySet", "__arrayAppend", "__arrayUnique"]

private func tag(_ copy: Int) -> Int { -(copy + 1) }

// An enum payload step, apart from the field steps (which are non-negative).
private func payloadStep(_ caseIndex: Int, _ fieldIndex: Int) -> Int { -(caseIndex * 1024 + fieldIndex + 1) }

// What a value's field or payload `step` holds, from the value's atoms.
private func stepInto(_ atoms: Set<Atom>, _ step: Int) -> Set<Atom> {
    var out = Set<Atom>()
    for a in atoms {
        if a.local.isEmpty { out.insert(Atom(local: [], root: a.root, path: a.path + [step])) }
        else if a.local[0] == step { out.insert(Atom(local: Array(a.local.dropFirst()), root: a.root, path: a.path)) }
    }
    return out
}

private struct CopyFlow {
    let f: SSAFunction
    let ownFiles: Set<String>
    private var def: [Int: SSAInst] = [:]
    private var blockOf: [Int: Int] = [:]            // value id → the block defining it
    private var preds: [Int: [Int]] = [:]
    private var incoming: [Int: [SSAValue]] = [:]    // block parameter id → the values its edges pass
    private var params = Set<Int>()
    private var slotOf: [Int: SlotPath] = [:]        // an address into a tracked slot → its place
    private var atoms: [Int: Set<Atom>] = [:]
    private var grew = false
    private var order: [Int] = []                    // the blocks in reverse postorder
    private var loopOf: [Int: Int] = [:]             // block id → its loop (a cycle of blocks), when in one

    init(_ f: SSAFunction, ownFiles: Set<String>) {
        self.f = f
        self.ownFiles = ownFiles
        for p in f.params { params.insert(p.id) }
        for b in f.blocks {
            for p in b.params { blockOf[p.id] = b.id }
            for inst in b.insts { if let r = inst.result { def[r.id] = inst; blockOf[r.id] = b.id } }
        }
        let paramsOf = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, $0.params) })
        for b in f.blocks {
            func edge(_ target: Int, _ args: [SSAValue]) {
                preds[target, default: []].append(b.id)
                for (p, a) in zip(paramsOf[target] ?? [], args) { incoming[p.id, default: []].append(a) }
            }
            switch b.terminator.kind {
            case .br(let t, let args): edge(t, args)
            case .condBr(_, let t, let ta, let e, let ea): edge(t, ta); edge(e, ea)
            case .switchOn(_, let cases, let d, let da):
                for c in cases { edge(c.target, c.args) }
                edge(d, da)
            case .ret, .unreachable: break
            }
        }
        order = reversePostorder()
        loopOf = loops()
        trackSlots()
    }

    // MARK: Structure

    private func reversePostorder() -> [Int] {
        guard let entry = f.blocks.first?.id else { return [] }
        let succ = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, successors($0.terminator.kind)) })
        var seen = Set<Int>(), post: [Int] = []
        var stack: [(Int, Int)] = [(entry, 0)]
        seen.insert(entry)
        while let top = stack.last {
            let (b, i) = top
            let next = succ[b] ?? []
            if i < next.count {
                stack[stack.count - 1].1 = i + 1
                if seen.insert(next[i]).inserted { stack.append((next[i], 0)) }
            } else {
                post.append(b); stack.removeLast()
            }
        }
        return post.reversed()
    }

    // Each block in a cycle, by its strongly connected component (Tarjan's).
    private func loops() -> [Int: Int] {
        let succ = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, successors($0.terminator.kind)) })
        var index: [Int: Int] = [:], low: [Int: Int] = [:], onStack = Set<Int>(), stack: [Int] = []
        var next = 0, out: [Int: Int] = [:]
        func visit(_ b: Int) {
            index[b] = next; low[b] = next; next += 1
            stack.append(b); onStack.insert(b)
            for s in succ[b] ?? [] {
                if index[s] == nil { visit(s); low[b] = min(low[b]!, low[s]!) }
                else if onStack.contains(s) { low[b] = min(low[b]!, index[s]!) }
            }
            guard low[b] == index[b] else { return }
            var members: [Int] = []
            while let top = stack.popLast() {
                onStack.remove(top); members.append(top)
                if top == b { break }
            }
            if members.count > 1 || (succ[b] ?? []).contains(b) { for m in members { out[m] = b } }
        }
        for b in f.blocks where index[b.id] == nil { visit(b.id) }
        return out
    }

    // The stack slots whose addresses only this function's loads, stores and field addresses use.
    private mutating func trackSlots() {
        for bid in order {
            guard let b = f.blocks.first(where: { $0.id == bid }) else { continue }
            for inst in b.insts {
                guard let r = inst.result else { continue }
                switch inst.kind {
                case .stackAlloc: slotOf[r.id] = SlotPath(slot: r.id, path: [])
                case .fieldAddr(let base, let i):
                    if let p = slotOf[base.id] { slotOf[r.id] = SlotPath(slot: p.slot, path: p.path + [i]) }
                default: break
                }
            }
        }
        if slotOf.isEmpty { return }
        var escaped = Set<Int>()
        for b in f.blocks {
            for inst in b.insts {
                var allowed: Int? = nil
                switch inst.kind {
                case .fieldAddr(let base, _): allowed = base.id
                case .load(let a): allowed = a.id
                case .store(let a, let v) where a.id != v.id: allowed = a.id
                default: break
                }
                _ = remapOperands(inst.kind) { v in
                    if let p = slotOf[v.id], v.id != allowed { escaped.insert(p.slot) }
                    return v
                }
            }
            _ = remapOperands(b.terminator.kind) { v in
                if let p = slotOf[v.id] { escaped.insert(p.slot) }
                return v
            }
        }
        slotOf = slotOf.filter { !escaped.contains($0.value.slot) }
    }

    // MARK: The flow

    // Each write that copies because of a copy in this function, with that copy.
    mutating func findings() -> [CopyFinding] {
        let hasCopy = f.blocks.contains { b in
            b.insts.contains { if case .copyValue(_, false) = $0.kind { return true } else { return false } }
        }
        guard hasCopy else { return [] }
        let blocks = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, $0) })
        var out: [Int: FlowState] = [:]
        var changed = true
        while changed {
            changed = false
            grew = false
            for bid in order {
                guard let b = blocks[bid] else { continue }
                var st = entryState(b, out)
                for inst in b.insts { step(inst, &st) }
                if out[bid] != st { out[bid] = st; changed = true }
            }
            if grew { changed = true }
        }
        var found: [CopyFinding] = []
        for bid in order {
            guard let b = blocks[bid] else { continue }
            var st = entryState(b, out)
            for inst in b.insts {
                if let finding = check(inst, in: bid, st) { found.append(finding) }
                step(inst, &st)
            }
        }
        return found
    }

    private mutating func entryState(_ b: SSABlock, _ out: [Int: FlowState]) -> FlowState {
        var st = FlowState()
        for p in preds[b.id] ?? [] { if let o = out[p] { st.merge(o) } }
        for p in b.params where mayHoldArrays(p.type) {
            var a = Set<Atom>()
            for v in incoming[p.id] ?? [] { a.formUnion(atomsOf(v)) }
            add(p, a)
        }
        return st
    }

    private func atomsOf(_ v: SSAValue) -> Set<Atom> {
        if let a = atoms[v.id] { return a }
        if params.contains(v.id) && mayHoldArrays(v.type) { return [Atom(local: [], root: v.id, path: [])] }
        return []
    }

    private mutating func add(_ v: SSAValue, _ a: Set<Atom>) {
        let old = atoms[v.id] ?? []
        if !a.isSubset(of: old) { atoms[v.id] = old.union(a); grew = true }
    }

    // A value with buffers of its own: an earlier run of its instruction (a loop) left marks that name another buffer.
    private mutating func root(_ r: SSAValue, _ st: inout FlowState) {
        guard mayHoldArrays(r.type) else { return }
        st.marks = st.marks.filter { $0.key.root != r.id }
        add(r, [Atom(local: [], root: r.id, path: [])])
    }

    private mutating func step(_ inst: SSAInst, _ st: inout FlowState) {
        guard let r = inst.result else {
            if case .store(let addr, let v) = inst.kind, let p = slotOf[addr.id] {
                st.slots = st.slots.filter { !($0.key.slot == p.slot && $0.key.path.starts(with: p.path)) }
                st.slots[p] = atomsOf(v)
            }
            return
        }
        switch inst.kind {
        case .stackAlloc, .alloc, .fieldAddr, .elementAddr:
            return
        default:
            break
        }
        guard mayHoldArrays(r.type) else { return }
        switch inst.kind {
        case .copyValue(let v, let isMove):
            var a = atomsOf(v)
            if !isMove {
                st.marks = st.marks.filter { $0.key.root != tag(r.id) }
                for x in a { st.marks[Holder(root: x.root, path: x.path), default: []].insert(r.id) }
                a.insert(Atom(local: [], root: tag(r.id), path: []))
            }
            add(r, a)
        case .extractField(let base, let i):
            add(r, stepInto(atomsOf(base), i))
        case .extractPayload(let base, let ci, let fi):
            add(r, stepInto(atomsOf(base), payloadStep(ci, fi)))
        case .makeStruct(_, let fields):
            var a = Set<Atom>()
            for (i, v) in fields.enumerated() {
                for x in atomsOf(v) { a.insert(Atom(local: [i] + x.local, root: x.root, path: x.path)) }
            }
            add(r, a)
        case .makeEnum(_, let ci, let fields):
            var a = Set<Atom>()
            for (i, v) in fields.enumerated() {
                for x in atomsOf(v) {
                    a.insert(Atom(local: [payloadStep(ci, i)] + x.local, root: x.root, path: x.path))
                }
            }
            add(r, a)
        case .load(let addr):
            if let p = slotOf[addr.id], let a = lookup(st, p) { add(r, a) } else { root(r, &st) }
        default:
            root(r, &st)
        }
    }

    // What slot place `p` holds: the newest store to it or to a place around it (a store removes those inside its
    // place), with the stores to places inside it laid over.
    private func lookup(_ st: FlowState, _ p: SlotPath) -> Set<Atom>? {
        var around: (depth: Int, atoms: Set<Atom>)? = nil
        var inside: [(rest: [Int], atoms: Set<Atom>)] = []
        for (k, a) in st.slots where k.slot == p.slot {
            if p.path.starts(with: k.path) {
                if around == nil || k.path.count > around!.depth { around = (k.path.count, a) }
            } else if k.path.starts(with: p.path) {
                inside.append((Array(k.path.dropFirst(p.path.count)), a))
            }
        }
        guard around != nil || !inside.isEmpty else { return nil }
        var out = Set<Atom>()
        if let around {
            var a = around.atoms
            for s in p.path.dropFirst(around.depth) { a = stepInto(a, s) }
            out = a.filter { x in !inside.contains { x.local.starts(with: $0.rest) && !$0.rest.isEmpty } }
        }
        for i in inside {
            for x in i.atoms { out.insert(Atom(local: i.rest + x.local, root: x.root, path: x.path)) }
        }
        return out
    }

    // MARK: Findings

    private func check(_ inst: SSAInst, in block: Int, _ st: FlowState) -> CopyFinding? {
        guard case .call(let c) = inst.kind, case .direct(let name) = c.kind, writeBuiltins.contains(name),
              let buf = c.args.first else { return nil }
        let held = atomsOf(buf)
        var hit = Set<Int>()
        for x in held {
            for k in 0...x.path.count {
                hit.formUnion(st.marks[Holder(root: x.root, path: Array(x.path.prefix(k)))] ?? [])
            }
        }
        let loop = loopOf[block]
        let chosen = hit.compactMap { id -> (Int, SSAInst, Bool)? in
            guard let copy = def[id] else { return nil }
            return (id, copy, loop != nil && loopOf[blockOf[id] ?? -1] == loop)
        }.max { a, b in
            (a.2 ? 1 : 0, a.1.span.startOffset) < (b.2 ? 1 : 0, b.1.span.startOffset)
        }
        guard let (id, copy, sameLoop) = chosen else { return nil }

        let what: String
        switch name {
        case "__arraySet": what = "this assignment"
        case "__arrayAppend": what = "this append"
        default: what = "this write into an element"
        }
        var message = what + " copies the array"
        if sameLoop { message += " on every iteration" }
        else if loop != nil { message += " the first time through the loop" }
        let at = copyPosition(copy, in: blockOf[id], from: inst.span)
        if held.contains(where: { $0.root == tag(id) }) {
            message += ": it is a copy, made \(at), of " + source(copy)
            if let back = storedBack(copy) {
                message += "; it is stored back at \(position(back, from: inst.span)), and a write through that place "
                    + "would write in place"
            }
        } else {
            message += ": a copy of it was made \(at)"
        }
        return CopyFinding(write: inst.span, copy: copy.span, message: message,
                           rank: (sameLoop ? 1 : 0, copy.span.startOffset))
    }

    // `line:col`, with the file first when it is not `from`'s.
    private func position(_ s: Span, from: Span) -> String {
        let lc = "\(s.begin.line):\(s.begin.col)"
        return s.file == from.file ? lc : "\(s.displayFile):\(lc)"
    }

    // Where a copy was made: `at line:col`, or, for a copy inlined from another module, `in the call at line:col`,
    // the call in this module whose inlined body holds it. An inlined body is entered by a branch carrying the
    // call's span (`Inline`), so the first block before the copy's that ends at a span here is the call's.
    private func copyPosition(_ copy: SSAInst, in block: Int?, from: Span) -> String {
        if ownFiles.contains(copy.span.file) { return "at " + position(copy.span, from: from) }
        let ends = Dictionary(uniqueKeysWithValues: f.blocks.map { ($0.id, $0.terminator.span) })
        var seen = Set<Int>(), queue = block.map { preds[$0] ?? [] } ?? []
        while !queue.isEmpty {
            let b = queue.removeFirst()
            guard seen.insert(b).inserted else { continue }
            if let end = ends[b], ownFiles.contains(end.file) { return "in the call at " + position(end, from: from) }
            queue += preds[b] ?? []
        }
        return "at " + position(copy.span, from: from)
    }

    // The value a copy reads, through moves and copies.
    private func copySource(_ copy: SSAInst) -> SSAValue? {
        guard case .copyValue(var v, _) = copy.kind else { return nil }
        while case .copyValue(let u, _)? = def[v.id]?.kind { v = u }
        return v
    }

    // What a copy copied, as the message names it.
    private func source(_ copy: SSAInst) -> String {
        let generic = "a value that still holds the array"
        guard let v = copySource(copy) else { return generic }
        if params.contains(v.id) { return "a parameter the caller still holds" }
        guard let d = def[v.id] else { return generic }
        switch d.kind {
        case .load(let addr):
            if let p = slotOf[addr.id] {
                if !p.path.isEmpty { return "a field that still holds the array" }
                let roots = atomsOf(v).map(\.root).filter { $0 >= 0 }
                if !roots.isEmpty && roots.allSatisfy(params.contains) { return "a parameter the caller still holds" }
                return generic
            }
            switch def[addr.id]?.kind {
            case .fieldAddr?: return "a field that still holds the array"
            case .elementAddr?: return "an element that still holds the array"
            default: return generic
            }
        case .extractField: return "a field that still holds the array"
        case .extractPayload: return "an enum payload that still holds the array"
        case .globalRead: return "a global"
        case .arrayLit, .call, .makeStruct, .makeEnum:
            switch v.type {
            case .typeParam, .generic: return generic
            default: return "a value used later"
            }
        default: return generic
        }
    }

    // A later store into the place a copy read from: the read-modify-write a write through the place would avoid.
    private func storedBack(_ copy: SSAInst) -> Span? {
        guard let v = copySource(copy), case .load(let addr)? = def[v.id]?.kind else { return nil }
        let place = slotOf[addr.id]
        let field = def[addr.id]
        for b in f.blocks {
            for inst in b.insts {
                guard case .store(let a2, _) = inst.kind, inst.span.file == copy.span.file,
                      inst.span.startOffset > copy.span.startOffset else { continue }
                if let place, slotOf[a2.id] == place { return inst.span }
                if place == nil, case .fieldAddr(let b1, let i1)? = field?.kind,
                   case .fieldAddr(let b2, let i2)? = def[a2.id]?.kind, b1.id == b2.id, i1 == i2 { return inst.span }
            }
        }
        return nil
    }
}

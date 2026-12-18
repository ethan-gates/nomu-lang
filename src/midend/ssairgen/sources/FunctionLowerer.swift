import ast
import noir
import ssair
import support


final class FunctionLowerer {
    private let diags: DiagnosticSink
    private let ctx: ModuleContext
    private let sink: ClosureSink
    private let subsetFuncs: Set<String>   // task 149 — runtime-subset designation, by source name

    // Block storage under construction. A block is terminated once `term` is set; further statements
    // in a straight-line list are then skipped (dead).
    private struct BB {
        let id: Int
        var params: [(name: String, value: SSAValue)]   // block arguments, each tied to a variable
        var insts: [SSAInst]
        var term: SSATerm?
    }
    private var bbs: [Int: BB] = [:]
    private var order: [Int] = []
    private var curId = 0
    private var nextBlock = 0
    private var nextValue = 0
    private var scCounter = 0   // unique synthetic-variable ids: short-circuit && / || results, a mutating call's place

    // SSA construction state (Braun): current value per variable per block, sealed blocks, CFG preds.
    private var currentDef: [Int: [String: SSAValue]] = [:]
    private var sealed: Set<Int> = []
    private var preds: [Int: [Int]] = [:]
    private var varType: [String: Type] = [:]

    // Value-aggregate (struct/enum) locals live in a stack slot (Option B). `slots` maps such a
    // variable to its slot address (a `stackAlloc` value emitted into the entry block, so it dominates
    // every use); the slot is loop-invariant, so it never becomes a block parameter.
    private var slots: [String: SSAValue] = [:]
    private var entryId = 0

    private struct LoopCtx { let header: Int; let exit: Int }
    private var loopStack: [LoopCtx] = []
    // The lends of the `for` loops over arrays being lowered, innermost last (`lowerLoopSequence`): each ends after
    // its loop, and every one of them before a `return` inside them.
    private var loopLends: [[Lend]] = []
    private var lastSpan: Span

    private var fiberArgCounter = 0

    // In a method body, the receiver type + kind + its stored fields, so a bare `varRef` of a field
    // name (or `self`) resolves to a self-field access. `self` is registered as an ordinary variable
    // (a slot for a value receiver, a scalar pointer for a class receiver).
    private struct SelfCtx { let typeName: String; let kind: NamedKind; let fields: [NOIRField] }
    private var currentSelf: SelfCtx?
    // Whether other code can reach `self`'s storage while a call runs: a class or actor, a value receiver held by
    // pointer (a mutating method's, or a compiled-once body's buffer). Arguments read from its fields are lent.
    private var selfReachable = false
    // A mutating struct or enum method's second parameter: the object holding `self` (a heap object, or `self`'s own
    // stack slot or global), whose offset the caller passed with it. Stores through `self` take their barrier on it.
    private var selfOwner: SSAValue? = nil
    // The enclosing function's type parameters + bounds (empty unless it is an erased public generic,
    // task 100.4.3.3): used to resolve a requirement call on a `.typeParam` receiver to the bound that
    // declares the method, so it lowers to a witness dispatch.
    private var currentGenerics: [NOIRGenericParam] = []
    // In a compiled-once body, and in closures and fibers lifted from one: the symbol whose dictionary the code reads.
    private var erasedOwner: String?

    init(diags: DiagnosticSink, ctx: ModuleContext, sink: ClosureSink, subsetFuncs: Set<String> = []) {
        self.diags = diags
        self.ctx = ctx
        self.sink = sink
        self.subsetFuncs = subsetFuncs
        self.lastSpan = Span(startOffset: 0, endOffset: 0, map: nil)
    }

    func lower(_ f: NOIRFunc) -> SSAFunction? {
        currentGenerics = f.generics
        if !f.generics.isEmpty { erasedOwner = f.name }
        let params = beginFunction(f)
        return finishFunction(f, params: params, name: f.name)
    }

    // A type method: `self` is param 0. Reference receivers (class) pass `self` as the object pointer;
    // a struct/enum receiver passes `self` by pointer only when the method mutates it, else by value
    // (spilled to a slot for uniform field access). Self ABI is derivable at the egress from
    // `isMutating` + the receiver kind, so no extra flag is threaded.
    func lowerMethod(typeName: String, kind: NamedKind, ownerGenerics: [NOIRGenericParam] = [], _ f: NOIRFunc) -> SSAFunction? {
        lastSpan = f.span
        let entry = newBlock(); entryId = entry; seal(entry); curId = entry

        let fields = ctx.fields(typeName, kind) ?? []
        currentSelf = SelfCtx(typeName: typeName, kind: kind, fields: fields)

        // A method on a **generic value type** lowers erased (task 100.4.3.5.3): `self` is a value-buffer
        // receiver typed `.generic`, so self-field access GEPs by the backend's VWT-derived offset (the
        // same `.generic` path a composed value uses, 100.4.3.3.4), and the SSAFunction carries the
        // owner's type parameters (then the method's own) so the egress declares it under the erased
        // witness-passing ABI (`self` in the §4 value-param slot). The erased body is the compiled-once
        // cross-module copy; own-module calls still use the monomorphized specialization.
        if !ownerGenerics.isEmpty, kind == .struct_ || kind == .enum_ || kind == .class_ {
            // A conditional conformance's method needs its condition's witness tables too (task 118.4.3).
            let ownerGenerics = ownerGenerics.map { g in
                NOIRGenericParam(name: g.name, bounds: g.bounds + (f.condition?[g.name] ?? []), isShared: g.isShared,
                                 projection: g.projection)
            }
            currentGenerics = ownerGenerics + f.generics
            erasedOwner = ModuleContext.methodSymbol(typeName, f.name)
            let selfType = Type.generic(base: typeName, args: ownerGenerics.map { .typeParam($0.name) })
            let selfParam = newValue(selfType)
            // A value receiver (struct/enum) is a value buffer: the erased param IS the buffer pointer (a
            // slot). A **class** receiver is a reference: the erased param is the managed object pointer
            // itself (task 100.4.3.9), bound as `self` like a concrete class method; self-field access then
            // GEPs by the VWT-derived offset *past the object header*.
            if kind == .class_ { write("self", entry, selfParam) }
            else { slots["self"] = selfParam }
            selfReachable = true
            var params = [selfParam]
            // A mutating value receiver comes with the object holding it, as a concrete one does (below).
            if kind != .class_ && f.isMutating {
                let owner = newValue(.rawPtr)
                selfOwner = owner
                params.append(owner)
            }
            params += bindParams(f)
            return finishFunction(f, params: params, name: ModuleContext.methodSymbol(typeName, f.name),
                                  generics: ownerGenerics + f.generics)
        }

        // A non-generic type's method with type parameters of its own is its compiled-once copy: those parameters
        // are the function's, its other parameters concrete.
        if !f.generics.isEmpty {
            currentGenerics = f.generics
            erasedOwner = ModuleContext.methodSymbol(typeName, f.name)
        }
        let selfType = Type.named(typeName, kind)
        let selfParam = newValue(selfType)
        let byPointer = kind == .class_ || kind == .actor_ || f.isMutating
        selfReachable = byPointer
        if kind == .struct_ || kind == .enum_ {
            if byPointer {
                slots["self"] = selfParam                 // the param already is the slot address
            } else {
                let slot = entryStackAlloc(selfType)      // by value: spill for uniform field access
                emitVoid(.store(addr: slot, value: selfParam), f.span)
                slots["self"] = slot
            }
        } else {
            write("self", entry, selfParam)               // class/actor: a pointer scalar
        }

        var params = [selfParam]
        // A receiver held by pointer may sit inside a heap object a collection moves during the call, so it comes
        // with that object (`c-types.md` §3.6): the egress rebuilds `self` as a pointer derived from it.
        if byPointer && (kind == .struct_ || kind == .enum_) {
            let owner = newValue(.rawPtr)
            selfOwner = owner
            params.append(owner)
        }
        params += bindParams(f)
        return finishFunction(f, params: params, name: ModuleContext.methodSymbol(typeName, f.name))
    }

    // Shared prologue: entry block + parameters.
    private func beginFunction(_ f: NOIRFunc) -> [SSAValue] {
        lastSpan = f.span
        let entry = newBlock(); entryId = entry; seal(entry); curId = entry
        return bindParams(f)
    }

    private func bindParams(_ f: NOIRFunc) -> [SSAValue] {
        var params: [SSAValue] = []
        for p in f.params {
            let v = newValue(p.type)
            write(p.name, entryId, v)
            params.append(v)
        }
        return params
    }

    private func finishFunction(_ f: NOIRFunc, params: [SSAValue], name: String,
                                generics: [NOIRGenericParam]? = nil) -> SSAFunction? {
        lowerBlock(f.body)
        if bbs[curId]?.term == nil {       // fell off the end
            terminate(f.returnType == .void ? .ret(nil) : .unreachable, f.span)
        }
        let blocks = finalize(returnType: f.returnType)
        if diags.hasErrors { return nil }
        return SSAFunction(name: name, params: params, returnType: f.returnType,
                           blocks: blocks, isMutating: f.isMutating, span: f.span,
                           noSafepoint: subsetFuncs.contains(f.name), generics: generics ?? f.generics)
    }

    // MARK: Builder primitives

    private func newValue(_ t: Type) -> SSAValue { defer { nextValue += 1 }; return SSAValue(id: nextValue, type: t) }

    private func newBlock() -> Int {
        let id = nextBlock; nextBlock += 1
        bbs[id] = BB(id: id, params: [], insts: [], term: nil)
        order.append(id); preds[id] = []
        return id
    }

    private func addPred(_ block: Int, _ pred: Int) { preds[block, default: []].append(pred) }

    // End the current block with a branch to `target`, adding the edge. A block nothing reaches (sealed, with no
    // predecessor: every path into the join of an `if` or `switch` returned, broke or continued first) ends in
    // `unreachable` instead, so `target` takes no edge from it and its φs read nothing there.
    private func branch(to target: Int, _ span: Span) {
        if curId != entryId, sealed.contains(curId), preds[curId, default: []].isEmpty {
            terminate(.unreachable, span)
            return
        }
        terminate(.br(target: target, args: []), span)
        addPred(target, curId)
    }
    private func seal(_ block: Int) { sealed.insert(block) }
    private var terminated: Bool { bbs[curId]?.term != nil }

    private func emit(_ kind: SSAInstKind, _ type: Type, _ span: Span) -> SSAValue {
        let v = newValue(type)
        bbs[curId]?.insts.append(SSAInst(result: v, kind: kind, span: span))
        return v
    }
    private func emitVoid(_ kind: SSAInstKind, _ span: Span) {
        bbs[curId]?.insts.append(SSAInst(result: nil, kind: kind, span: span))
    }
    private func terminate(_ kind: SSATermKind, _ span: Span) {
        guard bbs[curId]?.term == nil else { return }
        bbs[curId]?.term = SSATerm(kind: kind, span: span)
    }

    private func fail(_ msg: String, _ span: Span) { diags.error("SSAIR lowering: " + msg, at: span) }

    // MARK: SSA construction (Braun et al.)

    private func write(_ name: String, _ block: Int, _ v: SSAValue) {
        currentDef[block, default: [:]][name] = v
        varType[name] = v.type
    }

    private func read(_ name: String, _ block: Int) -> SSAValue {
        if let v = currentDef[block]?[name] { return v }
        return readRecursive(name, block)
    }

    private func readRecursive(_ name: String, _ block: Int) -> SSAValue {
        let val: SSAValue
        if !sealed.contains(block) {
            val = newParam(block, name)                       // incomplete: back-edge preds unknown
        } else if let ps = preds[block], ps.count == 1 {
            val = read(name, ps[0])                            // single pred: forward directly
        } else if preds[block]?.isEmpty ?? true {
            fail("use of undefined variable '\(name)'", lastSpan)
            val = newValue(varType[name] ?? .error)
        } else {
            let p = newParam(block, name)                     // multiple preds: a join param
            write(name, block, p)                             // define before recursing — breaks cycles
            return p
        }
        write(name, block, val)
        return val
    }

    private func newParam(_ block: Int, _ name: String) -> SSAValue {
        let v = newValue(varType[name] ?? .error)
        bbs[block]?.params.append((name: name, value: v))
        return v
    }

    // MARK: Statements

    private func lowerBlock(_ stmts: [NOIRStmt]) {
        for s in stmts {
            if diags.hasErrors || terminated { return }
            lowerStmt(s)
        }
    }

    private func lowerStmt(_ stmt: NOIRStmt) {
        lastSpan = stmt.span
        switch stmt.kind {
        case .letBinding(let name, _, let value):
            if let v = lowerExpr(value) { bind(name, v, stmt.span, copies: readsPlace(value)) }

        case .assign(let target, let value):
            lowerAssign(target: target, value: value, span: stmt.span)

        case .ret(let e):
            var rv: SSAValue?
            if let e = e {
                guard let v = lowerCopied(e) else { return }
                rv = v
            }
            for lends in loopLends.reversed() { endLends(lends, stmt.span) }
            terminate(.ret(rv), stmt.span)

        case .ifStmt(let cond, let then, let els):
            lowerIf(cond: cond, then: then, els: els, span: stmt.span)

        case .whileStmt(let cond, let body):
            lowerWhile(cond: cond, body: body, span: stmt.span)

        case .breakStmt:
            guard let loop = loopStack.last else { fail("break outside a loop", stmt.span); return }
            branch(to: loop.exit, stmt.span)

        case .continueStmt:
            guard let loop = loopStack.last else { fail("continue outside a loop", stmt.span); return }
            branch(to: loop.header, stmt.span)

        case .switchStmt(let sw):
            lowerSwitch(sw, stmt.span)

        case .fiberStart(let call):
            lowerFiberStart(call, span: stmt.span)

        case .exprStmt(let e):
            _ = lowerExpr(e)
        }
    }

    // `fiber f(x)` — a fiber over a call. The arguments and receiver are evaluated here, on the
    // starting fiber, then captured; the call itself runs on the new fiber, and its result is dropped.
    private func lowerFiberStart(_ call: NOIRExpr, span: Span) {
        guard let eager = hoistCallOperands(call) else { return }
        startFiber([NOIRStmt(kind: .ret(eager), span: span)], resultType: call.type, span: span)
    }

    // `task f(x)` — build the `Task` and bind it to `binder`, then start a fiber that runs the call and
    // stores its result through `fulfill`. The arguments and receiver are evaluated here, as for `fiber`. The
    // expression's value is the `Task`.
    private func lowerTaskStart(binder: String, make: NOIRExpr, call: NOIRExpr, fulfill: NOIRExpr, span: Span) -> SSAValue? {
        guard let task = lowerExpr(make) else { return nil }
        bind(binder, task, span)
        guard let eager = hoistCallOperands(call) else { return nil }
        let run = call.type == .void
            ? NOIRStmt(kind: .exprStmt(eager), span: span)
            : NOIRStmt(kind: .letBinding(name: "\(binder).v", isMutable: false, value: eager), span: span)
        startFiber([run, NOIRStmt(kind: .exprStmt(fulfill), span: span)], resultType: .void, span: span)
        return readVar(binder, span)
    }

    // Evaluate a call's arguments and receiver here, binding each to a fresh local, and return the call over
    // those locals, for a fiber to make. Literals and top-level names stay as they are.
    private func hoistCallOperands(_ call: NOIRExpr) -> NOIRExpr? {
        func hoist(_ e: NOIRExpr) -> NOIRExpr? {
            switch e.kind {
            case .intLit, .doubleLit, .boolLit, .stringLit, .funcRef, .globalRef: return e
            default: break
            }
            guard let v = lowerExpr(e) else { return nil }
            let name = "$fiber\(fiberArgCounter)"; fiberArgCounter += 1
            bind(name, v, e.span)
            return NOIRExpr(type: e.type, span: e.span, kind: .varRef(name))
        }
        var eager = call
        switch call.kind {
        case .call(let callee, let args, let typeArgs):
            var out: [NOIRArg] = []
            for a in args {
                guard let v = hoist(a.value) else { return nil }
                out.append(NOIRArg(label: a.label, value: v))
            }
            eager = NOIRExpr(type: call.type, span: call.span, kind: .call(callee: callee, args: out, typeArgs: typeArgs))
        case .methodCall(let receiver, let method, let args, let typeArgs):
            guard let r = hoist(receiver) else { return nil }
            var out: [NOIRExpr] = []
            for a in args {
                guard let v = hoist(a) else { return nil }
                out.append(v)
            }
            eager = NOIRExpr(type: call.type, span: call.span,
                             kind: .methodCall(receiver: r, method: method, args: out, typeArgs: typeArgs))
        case .staticCall(let onType, let method, let args):
            var out: [NOIRExpr] = []
            for a in args {
                guard let v = hoist(a) else { return nil }
                out.append(v)
            }
            eager = NOIRExpr(type: call.type, span: call.span, kind: .staticCall(onType: onType, method: method, args: out))
        default: break
        }
        return eager
    }

    // Lift `body` to `fiber:N(env) -> resultType` and start it, capturing its free variables.
    private func startFiber(_ body: [NOIRStmt], resultType: Type, span: Span) {
        var used: [String] = []
        var bound = Set<String>()
        collectUses(body, &bound, &used)
        var seen = Set<String>()
        let capNames = used.filter { seen.insert($0).inserted && (slots[$0] != nil || varType[$0] != nil) }
        var caps: [(name: String, value: SSAValue)] = []
        for n in capNames { guard let v = readVar(n, span) else { return }; caps.append((n, v)) }

        let id = sink.nextId; sink.nextId += 1
        let env = buildEnv("fiber.\(id).env", caps, closure: false, span)

        // Lift `fiber:N(env) -> resultType { body }`. A compiled-once body's fiber drops the result in the body, so
        // the lifted body returns nothing, whatever the call's type.
        let startName = "fiber:\(id)"
        var lifted = body, ret = resultType
        if erasedOwner != nil, case .ret(let call?) = body.first?.kind, body.count == 1 {
            lifted = [NOIRStmt(kind: .exprStmt(call), span: span)]; ret = .void
        }
        if let f = child().lowerClosureBody(name: startName, envType: env.type, captureBase: env.captureBase,
                                            captures: caps.map { ($0.name, $0.value.type) },
                                            params: [], body: lifted, ret: ret, span: span) {
            sink.lifted.append(f)
        }

        emitVoid(.fiber(startFn: startName, env: env.value, resultType: ret), span)
    }

    // `if cond { then } else { els }` → a condBr to fresh then/else blocks that both branch to a
    // merge block. Each successor is sealed as soon as its (single) predecessor is known; the merge
    // is sealed once both arms have branched (its predecessors are then complete).
    private func lowerIf(cond: NOIRExpr, then: [NOIRStmt], els: [NOIRStmt]?, span: Span) {
        guard let condV = lowerExpr(cond) else { return }
        let thenB = newBlock()
        let elseB = els != nil ? newBlock() : nil
        let mergeB = newBlock()
        let falseTarget = elseB ?? mergeB

        terminate(.condBr(cond: condV, then: thenB, thenArgs: [], else: falseTarget, elseArgs: []), span)
        addPred(thenB, curId); addPred(falseTarget, curId)

        seal(thenB); curId = thenB
        lowerBlock(then)
        if !terminated { branch(to: mergeB, span) }

        if let els = els, let elseB = elseB {
            seal(elseB); curId = elseB
            lowerBlock(els)
            if !terminated { branch(to: mergeB, span) }
        }

        seal(mergeB); curId = mergeB
    }

    // Short-circuit `&&` / `||`, lowered like `var r = <skip-value>; if <takes-rhs> { r = rhs }`:
    //   a && b  evaluates b only when a is true;  the skip value (a false) is `false`.
    //   a || b  evaluates b only when a is false; the skip value (a true)  is `true`.
    // The result flows through a synthetic variable, so the Braun SSA construction builds the merge
    // phi automatically (exactly as an `if` that assigns the variable in one arm).
    private func lowerShortCircuit(_ op: BinOp, _ l: NOIRExpr, _ r: NOIRExpr, _ span: Span) -> SSAValue? {
        guard let lv = lowerExpr(l) else { return nil }
        let name = "$sc\(scCounter)"; scCounter += 1
        let rhsB = newBlock()
        let mergeB = newBlock()
        let skip = emit(.constBool(op == .or), .bool, span)   // value when the rhs is skipped
        write(name, curId, skip)
        // `&&` takes the rhs when lhs is true; `||` takes it when lhs is false.
        let (thenTarget, elseTarget) = op == .and ? (rhsB, mergeB) : (mergeB, rhsB)
        terminate(.condBr(cond: lv, then: thenTarget, thenArgs: [], else: elseTarget, elseArgs: []), span)
        addPred(rhsB, curId); addPred(mergeB, curId)

        seal(rhsB); curId = rhsB
        guard let rv = lowerExpr(r) else { return nil }
        write(name, curId, rv)
        branch(to: mergeB, span)

        seal(mergeB); curId = mergeB
        return read(name, mergeB)
    }

    // `while cond { body }` → header (re-tests each iteration) / body / exit. The header stays
    // **unsealed** while the condition and body lower, so a variable read in the header creates an
    // incomplete block parameter; the back-edge from the body completes its predecessors, and the
    // header is sealed after the body. This is the loop back-edge correctness the direct-construction
    // approach owns.
    private func lowerWhile(cond: NOIRExpr, body: [NOIRStmt], span: Span) {
        let headerB = newBlock()
        branch(to: headerB, span)

        curId = headerB                                   // header unsealed: back-edge pred still unknown
        guard let condV = lowerExpr(cond) else { return }
        let bodyB = newBlock()
        let exitB = newBlock()
        terminate(.condBr(cond: condV, then: bodyB, thenArgs: [], else: exitB, elseArgs: []), cond.span)
        addPred(bodyB, headerB); addPred(exitB, headerB)

        seal(bodyB); curId = bodyB
        loopStack.append(LoopCtx(header: headerB, exit: exitB))
        lowerBlock(body)
        if !terminated { branch(to: headerB, span) }
        loopStack.removeLast()

        seal(headerB)                                     // both preds (entry + back-edge) now known
        seal(exitB)                                       // preds: header + any `break` edges
        curId = exitB
    }

    // MARK: Expressions

    private func lowerExpr(_ e: NOIRExpr) -> SSAValue? {
        lastSpan = e.span
        switch e.kind {
        case .taskStart(let binder, let make, let call, let fulfill):
            return lowerTaskStart(binder: binder, make: make, call: call, fulfill: fulfill, span: e.span)
        case .intLit(let n):    return emit(.constInt(n), e.type, e.span)   // .int, or .uint8 in a byte context
        case .doubleLit(let x): return emit(.constDouble(x), .double, e.span)
        case .boolLit(let b):   return emit(.constBool(b), .bool, e.span)
        case .stringLit(let s): return emit(.constString(s), .stringBase, e.span)

        case .varRef(let name):
            return readVar(name, e.span, fieldType: e.type)

        case .globalRef(let name):
            return emit(.globalRead(name), e.type, e.span)

        case .binary(let op, let l, let r):
            if op == .and || op == .or { return lowerShortCircuit(op, l, r, e.span) }
            guard let lv = lowerExpr(l), let rv = lowerExpr(r) else { return nil }
            return emit(.binary(op, lv, rv), e.type, e.span)

        case .call(let callee, let args, let typeArgs):
            return lowerCall(callee: callee, args: args, typeArgs: typeArgs, type: e.type, span: e.span)

        case .staticCall(let onType, let method, let args):
            // In a compiled-once body a static requirement on a bounded `T` dispatches through the bound's witness
            // table, with no receiver. Monomorphization rewrites every other `.staticCall` to a concrete `.call`.
            if case .typeParam(let tp) = onType,
               let gp = currentGenerics.first(where: { $0.name == tp }),
               let bound = gp.bounds.first(where: { ctx.interfaceDeclares($0, method) }) {
                var argVals: [SSAValue] = [], lends: [Lend] = []
                for a in args { guard let v = lowerArg(a) else { return nil }; argVals.append(lendArg(a, v, &lends)) }
                let call = SSACall(kind: .staticWitness(typeParam: tp, interface: bound, method: method), args: argVals)
                return emitCall(call, e.type, lends, e.span)
            }
            fail("static requirement '\(onType).\(method)' was not resolved by monomorphization", e.span)
            return nil

        case .index(let base, let idx):
            return lowerIndex(base: base, idx: idx, elem: e.type, span: e.span)

        case .fieldAccess(let base, let field):
            return lowerFieldRead(base: base, field: field, type: e.type, span: e.span)

        case .construct(let typeName, let args):
            return lowerConstruct(typeName: typeName, args: args, type: e.type, span: e.span)

        case .enumInit(let typeName, let caseName, let args):
            return lowerEnumInit(typeName: typeName, caseName: caseName, args: args, type: e.type, span: e.span)

        case .arrayLit(let elements):
            guard case .array(let elem) = e.type else { fail("array literal is not of array type", e.span); return nil }
            var vals: [SSAValue] = []
            for el in elements { guard let v = lowerCopied(el) else { return nil }; vals.append(v) }
            return emit(.arrayLit(elements: vals, elem: elem), e.type, e.span)

        case .methodCall(let receiver, let method, let args, let typeArgs):
            return lowerMethodCall(receiver: receiver, method: method, args: args, typeArgs: typeArgs, type: e.type, span: e.span)

        case .box(let value, let interfaces):
            guard let v = lowerCopied(value) else { return nil }
            return emit(.box(value: v, interfaces: interfaces, onStack: false), e.type, e.span)

        case .closure(let params, let body):
            return lowerClosure(params: params, body: body, type: e.type, span: e.span)

        case .funcRef(let name):
            // A top-level function's C-ABI code address as a RawPtr (task 128.2). No operands; the egress
            // resolves the symbol. A runtime-tier primitive (the asm floor / pthread_create entry), not
            // first-class functions.
            return emit(.funcAddr(name), e.type, e.span)
        }
    }

    // Closure conversion. The captures are the body's free variables that name enclosing locals; each
    // is copied by value into a synthesized environment struct (`clo.N.env`). The body is lifted to a
    // top-level `SSAFunction` (`clo:N`) whose first parameter is that env — captures are read back from
    // it at entry. The closure value is `makeClosure(clo:N, env)`: a single managed pointer, so it never
    // rides across a safepoint as a first-class `{fn, env}` aggregate (I10 / 8.4.1).
    private func lowerClosure(params: [NOIRParam], body: [NOIRStmt], type: Type, span: Span) -> SSAValue? {
        var bound = Set(params.map(\.name))
        var used: [String] = []
        collectUses(body, &bound, &used)
        // Captures: free vars that are enclosing locals (a slot or an SSA-tracked variable/param),
        // de-duplicated in first-use order. A referenced self-field is not captured (closures over
        // `self` are not yet supported).
        var seen = Set<String>()
        let capNames = used.filter { seen.insert($0).inserted && (slots[$0] != nil || varType[$0] != nil) }

        var caps: [(name: String, value: SSAValue)] = []
        for n in capNames { guard let v = readVar(n, span) else { return nil }; caps.append((n, v)) }

        let id = sink.nextId; sink.nextId += 1
        let env = buildEnv("clo.\(id).env", caps, closure: true, span)

        var ret = Type.void
        if case .function(_, let r) = type { ret = r }
        let liftedName = "clo:\(id)"
        if let owner = erasedOwner { sink.recipeNeeds.append((owner, .closureEntry(type))) }
        if let lifted = child(subset: false).lowerClosureBody(name: liftedName, envType: env.type, captureBase: env.captureBase,
                                                              captures: caps.map { ($0.name, $0.value.type) },
                                                              params: params, body: body, ret: ret, span: span) {
            sink.lifted.append(lifted)
        }
        return emit(.makeClosure(funcName: liftedName, env: env.value, onStack: false), type, span)
    }

    // A lowerer for a body lifted from this one. In a compiled-once body it keeps the type parameters and the
    // dictionary's owner, since the lifted body reads the same dictionary.
    private func child(subset: Bool = true) -> FunctionLowerer {
        let c = FunctionLowerer(diags: diags, ctx: ctx, sink: sink, subsetFuncs: subset ? subsetFuncs : [])
        if let owner = erasedOwner { c.erasedOwner = owner; c.currentGenerics = currentGenerics }
        return c
    }

    // Build the environment of a closure or fiber at the site, holding `caps` from `captureBase` on: nil when there
    // are no captures. In a compiled-once body it is a class generic over the body's type parameters, sized and
    // described through the dictionary, and always built: field 0 holds the dictionary, and a closure's field 1 its
    // lifted body's code address, which the backend stores at `makeClosure`.
    private func buildEnv(_ name: String, _ caps: [(name: String, value: SSAValue)], closure: Bool,
                          _ span: Span) -> (type: Type, value: SSAValue?, captureBase: Int) {
        var fields = caps.map { SSAField(name: $0.name, type: $0.value.type, isMutable: false,
                                         fromTypeParameter: $0.value.type.mentionsTypeParameter) }
        guard let owner = erasedOwner else {
            let envType = Type.named(name, .class_)
            sink.envAggregates.append(SSAAggregate(name: name, kind: .class_, fields: fields, span: span))
            if caps.isEmpty { return (envType, nil, 0) }
            let e = emit(.alloc(envType), envType, span)
            storeCaptures(e, caps, from: 0, span)
            return (envType, e, 0)
        }
        let prefix = [SSAField(name: "$dictionary", type: .rawPtr, isMutable: false)]
            + (closure ? [SSAField(name: "$body", type: .rawPtr, isMutable: false)] : [])
        fields = prefix + fields
        let envType = Type.generic(base: name, args: currentGenerics.map { .typeParam($0.name) })
        sink.envAggregates.append(SSAAggregate(name: name, kind: .class_, fields: fields, span: span, generics: currentGenerics))
        sink.recipeNeeds.append((owner, .object(envType)))
        let e = emit(.alloc(envType), envType, span)
        let dict = emit(.dictionary, .rawPtr, span)
        emitVoid(.store(addr: emit(.fieldAddr(base: e, fieldIndex: 0), .rawPtr, span), value: dict), span)
        storeCaptures(e, caps, from: prefix.count, span)
        return (envType, e, prefix.count)
    }

    private func storeCaptures(_ env: SSAValue, _ caps: [(name: String, value: SSAValue)], from base: Int, _ span: Span) {
        for (i, cap) in caps.enumerated() {
            let v = copied(cap.value, span)
            let addr = emit(.fieldAddr(base: env, fieldIndex: base + i), cap.value.type, span)
            emitVoid(.writeBarrier(object: env, value: v), span)   // egress gates on the value being managed
            emitVoid(.store(addr: addr, value: v), span)
        }
    }

    // Lower a lifted closure body: env is parameter 0, captures are loaded from it into scope, then the
    // closure's own parameters follow. A fresh scope (no `self`, no enclosing locals).
    func lowerClosureBody(name: String, envType: Type, captureBase: Int = 0, captures: [(name: String, type: Type)],
                          params: [NOIRParam], body: [NOIRStmt], ret: Type, span: Span) -> SSAFunction? {
        lastSpan = span
        let entry = newBlock(); entryId = entry; seal(entry); curId = entry

        let envParam = newValue(envType)
        var fnParams = [envParam]
        for (i, cap) in captures.enumerated() {
            let addr = emit(.fieldAddr(base: envParam, fieldIndex: captureBase + i), cap.type, span)
            let v = emit(.load(addr), cap.type, span)
            bind(cap.name, v, span)
        }
        for p in params {
            let v = newValue(p.type)
            write(p.name, entry, v)
            fnParams.append(v)
        }

        lowerBlock(body)
        if bbs[curId]?.term == nil { terminate(ret == .void ? .ret(nil) : .unreachable, span) }
        let blocks = finalize(returnType: ret)
        if diags.hasErrors { return nil }
        return SSAFunction(name: name, params: fnParams, returnType: ret, blocks: blocks, isMutating: false, span: span,
                           generics: erasedOwner != nil ? currentGenerics : [], closureOf: erasedOwner)
    }

    // A method call, dispatched by receiver type:
    //  • `any I` / `any A & B` → dynamic `call .witness` through the box's witness slot;
    //  • `some I` → static dispatch on the hidden concrete underlying (unboxed);
    //  • actor → a fire-and-forget `actorSend`;
    //  • struct/enum/class → a `.direct` call to the method symbol with `self` prepended.
    // `typeArgs`: a generic method's own type arguments, left on a call of an imported type's method, which calls
    // its compiled-once copy.
    private func lowerMethodCall(receiver: NOIRExpr, method: String, args: [NOIRExpr], typeArgs methodArgs: [Type] = [],
                                 type: Type, span: Span) -> SSAValue? {
        // Dynamic dispatch through a boxed existential.
        if case .existential(let iface) = receiver.type {
            return lowerWitnessCall(receiver: receiver, interface: iface, method: method, args: args, type: type, span: span)
        }
        if case .composition(let ifaces) = receiver.type {
            return lowerWitnessCall(receiver: receiver, interface: ctx.compositionOwner(ifaces, method),
                                    method: method, args: args, type: type, span: span)
        }
        // A requirement call on a bounded type parameter `T: I` in an erased body (task 100.4.3.3.3):
        // dispatch through the bound whose interface declares the method — the backend routes it to the
        // PWT parameter for that (T, I). The abstract witness call carries the type-param receiver value.
        if case .typeParam(let tp) = receiver.type,
           let gp = currentGenerics.first(where: { $0.name == tp }),
           let bound = gp.bounds.first(where: { ctx.interfaceDeclares($0, method) }) {
            return lowerWitnessCall(receiver: receiver, interface: bound, method: method, args: args, type: type, span: span)
        }
        // `some I` devirtualizes to its concrete underlying.
        var recvType = receiver.type
        if case .opaque(_, let owner) = recvType, let u = ctx.opaqueUnderlyings[owner] { recvType = u }

        // An actor method call is an asynchronous message send (fire-and-forget, no value).
        if case .named(_, .actor_) = recvType {
            guard let recv = lowerExpr(receiver) else { return nil }
            var argVals: [SSAValue] = []
            for a in args { guard let v = lowerArg(a) else { return nil }; argVals.append(readsPlace(a) ? copied(v, a.span) : v) }
            emitVoid(.actorSend(receiver: recv, handler: method, args: argVals), span)
            return nil
        }

        // A residual generic in an erased body: the method's erased body, called with this frame's witnesses
        // for the receiver's type arguments. A class receiver is the object; a value receiver its buffer.
        if case .generic(let base, let typeArgs) = recvType {
            if !isGenericClass(recvType) && ctx.methodIsMutating(base, method) {
                return lowerMutatingCall(receiver: receiver, symbol: ModuleContext.methodSymbol(base, method), args: args,
                                         typeArgs: typeArgs + methodArgs, type: type, span: span)
            }
            guard let selfV = lowerExpr(receiver) else { return nil }
            var argVals = [selfV], lends: [Lend] = []
            for a in args { guard let v = lowerArg(a) else { return nil }; argVals.append(lendArg(a, v, &lends)) }
            let call = SSACall(kind: .direct(ModuleContext.methodSymbol(base, method)), args: argVals,
                               typeArgs: typeArgs + methodArgs)
            return emitCall(call, type, lends, span)
        }

        guard case .named(let typeName, let kind) = recvType,
              kind == .struct_ || kind == .enum_ || kind == .class_ else {
            fail("unsupported method-call receiver", span)
            return nil
        }
        let isMutating = ctx.methodIsMutating(typeName, method)
        let symbol = ModuleContext.methodSymbol(typeName, method)
        if kind != .class_ && isMutating {
            return lowerMutatingCall(receiver: receiver, symbol: symbol, args: args, typeArgs: methodArgs, type: type, span: span)
        }
        // `self` argument: a class is the object pointer; a read-only value receiver passes its value. A by-value
        // receiver read from a reachable place is lent like an argument.
        var lends: [Lend] = []
        var argVals: [SSAValue] = []
        guard let selfV = lowerExpr(receiver) else { return nil }
        argVals.append(kind == .class_ ? selfV : lendArg(receiver, selfV, &lends))
        for a in args {
            guard let v = lowerArg(a) else { return nil }
            argVals.append(lendArg(a, v, &lends))
        }
        return emitCall(SSACall(kind: .direct(symbol), args: argVals, typeArgs: methodArgs), type, lends, span)
    }

    // A call of a mutating struct or enum method: a modify access on the receiver's place (`c-types.md` §3.6). The
    // place's own operands are evaluated first, in source order, then the arguments, then the access begins, so an
    // argument's code runs before the place is addressed. An argument read from the receiver's place, or from below
    // it, is lent: the access then copies a buffer it holds, and the argument holds still. The method receives the
    // receiver's address and the object holding it: a heap object, or for a slot (a local, a spilled temporary) the
    // address itself.
    //
    // When other code can reach the place (`readsReachablePlace`), the call is a window on each buffer the access
    // made unique, which the call writes in place: each carries the exclusive bit during the call, and after it the
    // outermost buffer's place must still hold that buffer.
    private func lowerMutatingCall(receiver: NOIRExpr, symbol: String, args: [NOIRExpr], typeArgs: [Type] = [],
                                   type: Type, span: Span) -> SSAValue? {
        guard let place = stabilizedPlace(receiver) else { return nil }
        let receiverRoot = rootName(receiver)
        var lends: [Lend] = []
        var rest: [SSAValue] = []
        for a in args {
            guard let v = lowerArg(a) else { return nil }
            rest.append(lendArg(a, v, &lends, receiverRoot: receiverRoot))
        }
        let selfArgs: [SSAValue]
        let windowed = readsReachablePlace(receiver, receiverRoot: nil)
        if windowed { modifyPath = [] }
        let addressed = structAddr(place, forModify: true)
        let path = modifyPath ?? []
        modifyPath = nil
        if let addr = addressed {
            selfArgs = [addr, addrOwner ?? addr]
        } else if heldByBuffer(place.type) {
            // A compiled-once body's local value is a buffer of its own: its address.
            guard let buf = lowerExpr(place) else { return nil }
            selfArgs = [buf, buf]
        } else {
            guard let slot = spill(place) else { return nil }
            selfArgs = [slot, slot]
        }
        for step in path { emitVoid(.exclusive(step.buffer), span) }
        let call = SSACall(kind: .direct(symbol), args: selfArgs + rest, typeArgs: typeArgs)
        return emitCall(call, type, lends, span) { [self] in
            for (k, step) in path.enumerated().reversed() {
                let current = k == 0 ? step.place.map { emit(.load($0), step.buffer.type, span) } : nil
                emitVoid(.endExclusive(step.buffer, current: current), span)
            }
        }
    }

    // `e`, a mutating call's receiver, with its operands evaluated now: each index, and each class or actor reference
    // the place is reached through other than a local (`a.b` in `a.b.inner`), bound to a variable of this lowering's
    // own; an rvalue is held in a temporary. The modify access later reads the place through these.
    private func stabilizedPlace(_ e: NOIRExpr) -> NOIRExpr? {
        switch e.kind {
        case .varRef, .globalRef:
            return e
        case .index(let base, let idx):
            guard let b = stabilizedPlace(base), let i = lowerExpr(idx) else { return nil }
            return NOIRExpr(type: e.type, span: e.span, kind: .index(base: b, idx: placeOperand(i, idx)))
        case .fieldAccess(let base, let field):
            let b: NOIRExpr
            if isReferenceBase(base.type) {
                if case .varRef = base.kind { return e }
                guard let v = lowerExpr(base) else { return nil }
                b = placeOperand(v, base)
            } else {
                guard let s = stabilizedPlace(base) else { return nil }
                b = s
            }
            return NOIRExpr(type: e.type, span: e.span, kind: .fieldAccess(base: b, field: field))
        default:
            guard let v = lowerExpr(e) else { return nil }
            if isAggregate(e.type) {
                let slot = entryStackAlloc(e.type)
                emitVoid(.store(addr: slot, value: v), e.span)
                return placeOperand(slot, e, slot: true)
            }
            return placeOperand(v, e)
        }
    }

    // A variable of this lowering's own holding `v`, as an expression typed like `like`; with `slot`, `v` is a slot.
    private func placeOperand(_ v: SSAValue, _ like: NOIRExpr, slot: Bool = false) -> NOIRExpr {
        let name = "$place\(scCounter)"; scCounter += 1
        if slot { slots[name] = v } else { varType[name] = v.type; write(name, curId, v) }
        return NOIRExpr(type: like.type, span: like.span, kind: .varRef(name))
    }

    private func isReferenceBase(_ t: Type) -> Bool {
        switch t {
        case .named(_, .class_), .named(_, .actor_): return true
        default: return isGenericClass(t)
        }
    }

    // Materialize a value aggregate into a fresh slot and return its address (for a mutating call on
    // an rvalue receiver — the mutation is then local to the temporary, as by-value semantics dictate).
    private func spill(_ e: NOIRExpr) -> SSAValue? {
        guard let v = lowerExpr(e) else { return nil }
        let slot = entryStackAlloc(e.type)
        emitVoid(.store(addr: slot, value: v), e.span)
        return slot
    }

    // MARK: Self-field access

    // Read a variable by name: an aggregate slot loads the slot, an SSA-tracked variable reads its
    // current value, a bare self-field name resolves through `currentSelf`. `fieldType` is the read's
    // result type (needed for a self-field read).
    private func readVar(_ name: String, _ span: Span, fieldType: Type = .void) -> SSAValue? {
        if let slot = slots[name] {
            // An erased `.generic` value (a generic-type method's `self`, task 100.4.3.5.3) is held by a
            // value buffer: the slot already IS the buffer pointer that represents the value, so reading it
            // yields that pointer directly — never a load (the `.generic` convention, 100.4.3.3.4). A
            // `switch self` then reads the tag off the buffer with a single load. A concrete slot loads.
            if case .generic = slot.type { return slot }
            return emit(.load(slot), slot.type, span)
        }
        if varType[name] != nil { return read(name, curId) }
        if let idx = selfFieldIndex(name) { return selfFieldRead(name, idx, fieldType, span) }
        fail("unknown variable '\(name)'", span); return nil
    }

    private func selfFieldIndex(_ name: String) -> Int? {
        currentSelf?.fields.firstIndex { $0.name == name }
    }

    // The base for a self-field access: a class receiver's pointer, or a value receiver's slot address.
    private func selfBase() -> SSAValue? {
        guard let cs = currentSelf else { return nil }
        if cs.kind == .class_ || cs.kind == .actor_ { return read("self", curId) }
        return slots["self"]
    }

    private func selfFieldRead(_ name: String, _ idx: Int, _ type: Type, _ span: Span) -> SSAValue? {
        guard let base = selfBase() else { fail("no self for '\(name)'", span); return nil }
        let addr = emit(.fieldAddr(base: base, fieldIndex: idx), type, span)
        // An erased `self` (a generic-type method, task 100.4.3.5.3) is a value buffer: a field access
        // yields the field's **address** — the T representation — never a loaded first-class value, the
        // same convention `lowerFieldRead` uses for a `.generic` base (100.4.3.3.4). A field of a concrete
        // type is an ordinary value and loads.
        if case .generic = base.type, heldByBuffer(type) { return addr }
        return emit(.load(addr), type, span)
    }

    // Whether `v` is the newest instruction's result and a value that instruction built.
    private func isFresh(_ v: SSAValue) -> Bool {
        guard let last = bbs[curId]?.insts.last, last.result?.id == v.id else { return false }
        switch last.kind {
        case .makeStruct, .makeEnum, .call: return true
        default: return false
        }
    }

    // A second holder of `v`'s array buffers begins here: a binding, a store into a field or element, a capture or a
    // return. The copy is explicit (`copyValue`), so move inference can find the source's last use, and otherwise
    // the egress marks the buffers shared.
    private func copied(_ v: SSAValue, _ span: Span) -> SSAValue {
        guard ctx.holdsArrays(v.type) else { return v }
        return emit(.copyValue(v, isMove: false), v.type, span)
    }

    // `e` lowered as a copy into a new holder (`copied`). Only a read of a place (a variable, a field, an element, a
    // global) copies: any other expression's value is just built, with no other holder.
    private func lowerCopied(_ e: NOIRExpr) -> SSAValue? {
        guard let v = lowerExpr(e) else { return nil }
        return readsPlace(e) ? copied(v, e.span) : v
    }

    private func readsPlace(_ e: NOIRExpr) -> Bool {
        switch e.kind {
        case .varRef, .fieldAccess, .index, .globalRef: return true
        default: return false
        }
    }

    // A generic class is a reference: in an erased body it is the managed object pointer, like `self`.
    // An argument. A buffer-held value read out of a field or an element is an address into that object, which a
    // callee cannot hold across a stop: it passes a copy, a buffer of its own.
    private func lowerArg(_ e: NOIRExpr) -> SSAValue? {
        guard let v = lowerExpr(e) else { return nil }
        var inObject = false
        switch e.kind {
        case .fieldAccess, .index: inObject = true
        case .varRef(let name): inObject = selfFieldIndex(name) != nil
        default: break
        }
        return inObject && heldByBuffer(v.type) ? emit(.load(v), v.type, e.span) : v
    }

    private func isGenericClass(_ t: Type) -> Bool {
        if case .generic(let base, _) = t { return ctx.fields(base, .class_) != nil }
        return false
    }

    // In an erased body a type parameter or a composed generic value is represented by a pointer to its bytes.
    private func heldByBuffer(_ t: Type) -> Bool {
        switch t {
        case .typeParam: return true
        case .generic: return !isGenericClass(t)
        default: return false
        }
    }

    private var addrOwner: SSAValue? = nil      // `structAddr`'s result: the heap object its address is inside
    // While a mutating call's receiver is addressed: the buffers `structAddr` makes unique on the way, outermost first,
    // each with its place's address (nil for a variable), for the call's window.
    private var modifyPath: [(buffer: SSAValue, place: SSAValue?)]? = nil

    private func selfFieldWrite(_ name: String, _ idx: Int, _ value: NOIRExpr, _ span: Span) {
        guard let base = selfBase() else { fail("no self for '\(name)'", span); return }
        let addr = emit(.fieldAddr(base: base, fieldIndex: idx), value.type, span)
        guard let v = lowerCopied(value) else { return }
        if let owner = selfStoreOwner(base) { emitVoid(.writeBarrier(object: owner, value: v), span) }
        emitVoid(.store(addr: addr, value: v), span)
    }

    // Store an already-computed value into self field `idx` (used by compound assignment).
    private func writeSelfField(_ idx: Int, _ v: SSAValue, _ span: Span) {
        guard let base = selfBase() else { fail("no self", span); return }
        let addr = emit(.fieldAddr(base: base, fieldIndex: idx), v.type, span)
        if let owner = selfStoreOwner(base) { emitVoid(.writeBarrier(object: owner, value: v), span) }
        emitVoid(.store(addr: addr, value: v), span)
    }

    private var isReferenceSelf: Bool {
        currentSelf.map { $0.kind == .class_ || $0.kind == .actor_ } ?? false
    }

    // The object a store into `self`'s storage is barriered on: a class or actor `self`, or the object holding a
    // mutating value method's `self`. None for a value `self` held by value (a slot of this frame).
    private func selfStoreOwner(_ base: SSAValue) -> SSAValue? {
        isReferenceSelf ? base : selfOwner
    }

    // A stored-field read. A struct base is a value → `extractField`; a class/actor base is a managed
    // pointer → `fieldAddr` + `load`.
    private func lowerFieldRead(base: NOIRExpr, field: String, type: Type, span: Span) -> SSAValue? {
        // A residual composed generic (`Box<T>`) in an erased body is held by buffer (task 100.4.3.3.4).
        // Field access yields a buffer pointer to the field's bytes — the backend GEPs by the field's
        // offset (offset 0 for the first field; a later field's VWT-derived offset is deferred). The T
        // value the field holds is itself represented by that buffer pointer.
        if case .generic(let baseName, _) = base.type {
            let kind: NamedKind = isGenericClass(base.type) ? .class_ : .struct_
            guard let idx = ctx.fieldIndex(baseName, kind, field), let baseV = lowerExpr(base) else {
                fail("field access '\(field)' on generic '\(baseName)'", span); return nil
            }
            let addr = emit(.fieldAddr(base: baseV, fieldIndex: idx), type, span)
            return heldByBuffer(type) ? addr : emit(.load(addr), type, span)
        }
        guard case .named(let typeName, let kind) = base.type,
              let idx = ctx.fieldIndex(typeName, kind, field) else {
            fail("field access on a non-aggregate '\(field)'", span); return nil
        }
        if kind == .struct_ {
            // A struct in an addressable location (a slot / nested field) reads through `fieldAddr`+
            // `load` — cheaper than materializing the whole aggregate, and it keeps a pointer-bearing
            // struct out of a first-class SSA value (I10). A struct rvalue (a temporary, a by-value
            // param) has no address → project with `extractField`.
            if let addr = structAddr(base) {
                let fa = emit(.fieldAddr(base: addr, fieldIndex: idx), type, span)
                return emit(.load(fa), type, span)
            }
            guard let baseV = lowerExpr(base) else { return nil }
            return emit(.extractField(base: baseV, fieldIndex: idx), type, span)
        }
        guard let baseV = lowerExpr(base) else { return nil }   // class/actor: the managed pointer
        let addr = emit(.fieldAddr(base: baseV, fieldIndex: idx), type, span)
        return emit(.load(addr), type, span)
    }

    // Construct a struct (a by-value aggregate → `makeStruct`), a class (a managed heap object → an
    // explicit `alloc` the escape pass can un-heap, then a barriered store per field), or an actor (a
    // heap object like a class, then a `mailboxInit` in its reserved slot). Fields are emitted in
    // declared order, matched to the labelled constructor arguments (or, for an actor field, its
    // declared initializer).
    private func lowerConstruct(typeName: String, args: [NOIRArg], type: Type, span: Span) -> SSAValue? {
        // Constructing a residual composed generic (`Box<T>`) in an erased body: build the field values
        // in declared order (from the type template's layout) and emit `makeStruct` over the `.generic`
        // type — the backend allocates a derived-VWT-sized buffer and copies each field to its offset
        // (task 100.4.3.3.4). Enum construction (`Opt.some(x)`) is deferred (tagged layout).
        // A generic class in an erased body: allocated with the descriptor its dictionary holds for it, then each
        // field stored at its derived offset (task 251.3).
        if case .generic(let base, _) = type, let fields = ctx.fields(base, .class_) {
            let obj = emit(.alloc(type), type, span)
            for (idx, f) in fields.enumerated() {
                guard let arg = args.first(where: { $0.label == f.name }), let v = lowerCopied(arg.value) else {
                    fail("missing field '\(f.name)' constructing '\(base)'", span); return nil
                }
                let addr = emit(.fieldAddr(base: obj, fieldIndex: idx), f.type, span)
                emitVoid(.writeBarrier(object: obj, value: v), span)
                emitVoid(.store(addr: addr, value: v), span)
            }
            return obj
        }
        if case .generic(let base, _) = type {
            guard let fields = ctx.fields(base, .struct_) else {
                fail("100.4.3.3.4: constructing generic '\(base)' in an erased body is deferred (only struct and enum types are synthesized)", span); return nil
            }
            var vals: [SSAValue] = []
            for f in fields {
                guard let arg = args.first(where: { $0.label == f.name }), let v = lowerCopied(arg.value) else {
                    fail("missing field '\(f.name)' constructing '\(base)'", span); return nil
                }
                vals.append(v)
            }
            return emit(.makeStruct(type, fields: vals), type, span)
        }
        guard case .named(_, let kind) = type else { fail("cannot construct '\(typeName)'", span); return nil }

        if kind == .actor_ {
            guard let fields = ctx.actorFields[typeName] else { fail("unknown actor '\(typeName)'", span); return nil }
            let obj = emit(.alloc(type), type, span)
            for (idx, f) in fields.enumerated() {
                let v: SSAValue?
                if let initE = f.initializer { v = lowerCopied(initE) }                     // declared initializer
                else if let arg = args.first(where: { $0.label == f.name }) { v = lowerCopied(arg.value) }
                else { fail("missing field '\(f.name)' constructing actor '\(typeName)'", span); return nil }
                guard let fv = v else { return nil }
                let addr = emit(.fieldAddr(base: obj, fieldIndex: idx), f.type, span)
                emitVoid(.writeBarrier(object: obj, value: fv), span)
                emitVoid(.store(addr: addr, value: fv), span)
            }
            emitVoid(.mailboxInit(obj), span)
            return obj
        }

        guard let fields = ctx.fields(typeName, kind) else { fail("cannot construct '\(typeName)'", span); return nil }
        func fieldValue(_ f: NOIRField) -> SSAValue? {
            guard let arg = args.first(where: { $0.label == f.name }) else {
                fail("missing field '\(f.name)' constructing '\(typeName)'", span); return nil
            }
            return lowerCopied(arg.value)
        }
        if kind == .struct_ {
            var vals: [SSAValue] = []
            for f in fields { guard let v = fieldValue(f) else { return nil }; vals.append(v) }
            return emit(.makeStruct(type, fields: vals), type, span)
        }
        // class: alloc, then a barriered store into each field slot.
        let obj = emit(.alloc(type), type, span)
        for (idx, f) in fields.enumerated() {
            guard let v = fieldValue(f) else { return nil }
            let addr = emit(.fieldAddr(base: obj, fieldIndex: idx), f.type, span)
            emitVoid(.writeBarrier(object: obj, value: v), span)
            emitVoid(.store(addr: addr, value: v), span)
        }
        return obj
    }

    private func lowerEnumInit(typeName: String, caseName: String, args: [NOIRArg], type: Type, span: Span) -> SSAValue? {
        guard let caseIdx = ctx.enumCaseIndex(typeName, caseName),
              let payload = ctx.enumCases[typeName]?[caseIdx].fields else {
            fail("cannot construct '\(typeName).\(caseName)'", span); return nil
        }
        var vals: [SSAValue] = []
        for f in payload {
            guard let arg = args.first(where: { $0.label == f.name }) else {
                fail("missing payload field '\(f.name)' for '\(typeName).\(caseName)'", span); return nil
            }
            guard let v = lowerCopied(arg.value) else { return nil }
            vals.append(v)
        }
        return emit(.makeEnum(type, caseIndex: caseIdx, fields: vals), type, span)
    }

    // A call to a named global (a free function / builtin) is `.direct`; a call through a value — a
    // closure/function-typed local, param, self field, or field access — is `.indirect`. A void-typed
    // call produces no value.
    private func lowerCall(callee: NOIRExpr, args: [NOIRArg], typeArgs: [Type], type: Type, span: Span) -> SSAValue? {
        if case .varRef(let name) = callee.kind, name == "__arrayAppend" || name == "__arraySet", !isLocalName(name) {
            lowerArrayMutation(name, args, span: span)
            return nil
        }
        // An unchecked index read as a value elsewhere than `lowerIndex` (a place's operand) is the index itself.
        if case .varRef(NOIRExpr.uncheckedIndex) = callee.kind, args.count == 1 { return lowerExpr(args[0].value) }
        if case .varRef(NOIRExpr.loopSequence) = callee.kind, args.count == 2, case .boolLit(let writes) = args[1].value.kind {
            return lowerLoopSequence(args[0].value, bodyWrites: writes)
        }
        if case .varRef(NOIRExpr.loopSequenceEnd) = callee.kind {
            endLends(loopLends.popLast() ?? [], span)
            return nil
        }
        let kind: SSACallKind
        if case .varRef(let name) = callee.kind, !isLocalName(name) {
            kind = .direct(name)                                   // a global function / builtin
        } else {
            guard let fn = lowerExpr(callee) else { return nil }   // a function value
            kind = .indirect(fn)
        }
        // A builtin (`__…`) runs no code of the program's, so its arguments need no lend. A send keeps its value in
        // the channel for another fiber, a holder beside the caller's, so it copies the value (`copied`).
        var isBuiltin = false, keeps = false
        if case .direct(let name) = kind { isBuiltin = name.hasPrefix("__"); keeps = Self.keepingBuiltins.contains(name) }
        var argVals: [SSAValue] = [], lends: [Lend] = []
        for a in args {
            guard let v = lowerArg(a.value) else { return nil }
            if keeps { argVals.append(readsPlace(a.value) ? copied(v, a.value.span) : v); continue }
            argVals.append(isBuiltin ? v : lendArg(a.value, v, &lends))
        }
        let call = SSACall(kind: kind, args: argVals, typeArgs: typeArgs)
        return emitCall(call, type, lends, span)
    }

    // The builtins that keep their value argument: a channel's send, a task's result, a `select`'s send case.
    private static let keepingBuiltins: Set<String> = ["__channelSend", "__channelFulfill", "__selectSend"]

    // Whether a bare name refers to something in scope (a local, a slot, or a self field) rather than a
    // global function / builtin — i.e. whether a call on it is indirect.
    private func isLocalName(_ name: String) -> Bool {
        varType[name] != nil || slots[name] != nil || selfFieldIndex(name) != nil
    }

    private func lowerWitnessCall(receiver: NOIRExpr, interface: String, method: String,
                                  args: [NOIRExpr], type: Type, span: Span) -> SSAValue? {
        guard let box = lowerExpr(receiver) else { return nil }
        var argVals: [SSAValue] = [], lends: [Lend] = []   // `self` is the box (carried in the `.witness` kind), not an arg
        for a in args { guard let v = lowerArg(a) else { return nil }; argVals.append(lendArg(a, v, &lends)) }
        let call = SSACall(kind: .witness(receiver: box, interface: interface, method: method), args: argVals)
        return emitCall(call, type, lends, span)
    }

    // MARK: Lending

    // A call's arguments read from a place other code can reach while it runs (`readsReachablePlace`) are lent: each
    // array buffer they hold carries the lent bit for the call, unless it carries a copy-on-write bit already, so a
    // mutation through the place copies it first and the callee's parameter holds still. The lends end in reverse
    // after the call (`emitCall`), each cleared only by the lend that set it. An array is lent whole and a struct
    // field by field; any other value holding arrays (an enum, a type parameter's value) is copied instead, which
    // marks its buffers shared.
    private typealias Lend = (buffer: SSAValue, token: SSAValue)

    private func lendArg(_ e: NOIRExpr, _ v: SSAValue, _ lends: inout [Lend], receiverRoot: String? = nil) -> SSAValue {
        guard ctx.holdsArrays(v.type), readsReachablePlace(e, receiverRoot: receiverRoot) else { return v }
        guard isLendable(v.type) else { return copied(v, e.span) }
        lendBuffers(v, &lends, e.span)
        return v
    }

    // An array, or a struct whose array-holding fields are all lendable.
    private func isLendable(_ t: Type) -> Bool {
        switch t {
        case .array: return true
        case .named(let n, .struct_):
            return (ctx.structFields[n] ?? []).allSatisfy { !ctx.holdsArrays($0.type) || isLendable($0.type) }
        default: return false
        }
    }

    private func lendBuffers(_ v: SSAValue, _ lends: inout [Lend], _ span: Span) {
        switch v.type {
        case .array:
            lends.append((v, emit(.lend(v), .bool, span)))
        case .named(let n, .struct_):
            for (i, f) in (ctx.structFields[n] ?? []).enumerated() where ctx.holdsArrays(f.type) {
                lendBuffers(emit(.extractField(base: v, fieldIndex: i), f.type, span), &lends, span)
            }
        default:
            break
        }
    }

    // The array a `for` loop's iterator holds (`NOIRExpr.loopSequence`). Read from a place other code can reach, it is
    // lent until the loop ends, so a mutation through the place copies it first. Otherwise, when the body writes
    // nothing it is read from, the iterator holds it with no mark: only the body could change it, and a move out of
    // it is a last use, after which the loop never reads again. Otherwise it is copied, which marks it shared.
    private func lowerLoopSequence(_ e: NOIRExpr, bodyWrites: Bool) -> SSAValue? {
        var lends: [Lend] = []
        defer { loopLends.append(lends) }
        if readsReachablePlace(e, receiverRoot: nil) {
            guard let v = lowerExpr(e) else { return nil }
            lendBuffers(v, &lends, e.span)
            return v
        }
        return bodyWrites ? lowerCopied(e) : lowerExpr(e)
    }

    private func endLends(_ lends: [Lend], _ span: Span) {
        for l in lends.reversed() { emitVoid(.unlend(l.buffer, token: l.token), span) }
    }

    // Emit `call`, its result typed `type` (none when void), then `after`, then end `lends`.
    private func emitCall(_ call: SSACall, _ type: Type, _ lends: [Lend], _ span: Span,
                          after: () -> Void = {}) -> SSAValue? {
        let result: SSAValue?
        if type == .void { emitVoid(.call(call), span); result = nil } else { result = emit(.call(call), type, span) }
        after()
        for l in lends.reversed() { emitVoid(.unlend(l.buffer, token: l.token), span) }
        return result
    }

    // Whether `e` reads a place other code can reach while a call runs: a field of a class or actor, a field or element
    // below one, a field of `self` when `self` is reachable (`selfReachable`), or the local a mutating call's receiver
    // is reached from (`receiverRoot`), or a field or element of it. Any other local, a parameter and a global are out
    // of reach: closures capture by value, so no other code holds a local.
    private func readsReachablePlace(_ e: NOIRExpr, receiverRoot: String?) -> Bool {
        switch e.kind {
        case .varRef(let name):
            if name == "self" { return selfReachable }
            if varType[name] != nil || slots[name] != nil { return name == receiverRoot }
            return selfFieldIndex(name) != nil && selfReachable
        case .fieldAccess(let base, _):
            switch base.type {
            case .named(_, .class_), .named(_, .actor_): return true
            default: break
            }
            return isGenericClass(base.type) || readsReachablePlace(base, receiverRoot: receiverRoot)
        case .index(let base, _):
            return readsReachablePlace(base, receiverRoot: receiverRoot)
        default:
            return false
        }
    }

    // The variable a place expression starts from (`s` in `s.a[i].b`), or nil.
    private func rootName(_ e: NOIRExpr) -> String? {
        switch e.kind {
        case .varRef(let name): return name
        case .fieldAccess(let base, _), .index(let base, _): return rootName(base)
        default: return nil
        }
    }

    // `__arrayAppend(place, x)` / `__arraySet(place, i, x)`: a modify access on the array at `place` (a variable, a
    // field or an element). It reads the place's buffer, mutates it, and stores back the buffer the mutation
    // returns, which is a fresh one when the old buffer was full or marked.
    private func lowerArrayMutation(_ builtin: String, _ args: [NOIRArg], span: Span) {
        guard let place = args.first?.value, let p = arrayPlace(place) else { return }
        var argVals = [p.current]
        for a in args.dropFirst() {
            guard let v = lowerArg(a.value) else { return }
            argVals.append(readsPlace(a.value) ? copied(v, a.value.span) : v)
        }
        p.store(emit(.call(SSACall(kind: .direct(builtin), args: argVals)), place.type, span))
    }

    // An array place: its current buffer, and how to store a buffer back into it. A variable is read and rebound;
    // a field or an element is reached through its address, and a store into a heap object is barriered.
    private func arrayPlace(_ e: NOIRExpr) -> (current: SSAValue, store: (SSAValue) -> Void, address: SSAValue?)? {
        if case .varRef(let name) = e.kind, slots[name] == nil, varType[name] != nil {
            return (read(name, curId), { [self] v in write(name, curId, v) }, nil)
        }
        guard let addr = structAddr(e, forModify: true) else {
            fail("an array mutation needs a variable, a field or an element to store the array back into", e.span)
            return nil
        }
        let owner = addrOwner, span = e.span
        return (emit(.load(addr), e.type, span), { [self] v in
            if let owner { emitVoid(.writeBarrier(object: owner, value: v), span) }
            emitVoid(.store(addr: addr, value: v), span)
        }, addr)
    }

    // `a[i]` → an explicit bounds check against the array's length, then an element load. The check is
    // the `boundscheck` op (BCE's target); `elementAddr`/`load` carry the element type as the pointee.
    private func lowerIndex(base: NOIRExpr, idx: NOIRExpr, elem: Type, span: Span) -> SSAValue? {
        // An index the standard library has tested against the count already reads with no check.
        if case .call(let callee, let args, _) = idx.kind, case .varRef(NOIRExpr.uncheckedIndex) = callee.kind, args.count == 1 {
            guard let handle = lowerExpr(base), let idxV = lowerExpr(args[0].value) else { return nil }
            return emit(.load(emit(.elementAddr(base: handle, index: idxV), elem, span)), elem, span)
        }
        guard let handle = lowerExpr(base), let idxV = lowerExpr(idx) else { return nil }
        let len = emit(.arrayLen(handle), .int, span)
        emitVoid(.boundscheck(index: idxV, length: len), span)
        let addr = emit(.elementAddr(base: handle, index: idxV), elem, span)
        return emit(.load(addr), elem, span)
    }

    // MARK: Aggregates (Option B — slots) and assignment

    private func isAggregate(_ t: Type) -> Bool {
        if case .named(_, let k) = t { return k == .struct_ || k == .enum_ }
        return false
    }

    // A `stackAlloc` for a value-aggregate slot, always emitted into the entry block so it dominates
    // every use (and never grows the stack on a loop iteration). The slot value's type is the pointee
    // aggregate type (the address-of convention SSAIR uses for `alloc`/`fieldAddr`/`elementAddr`).
    private func entryStackAlloc(_ t: Type) -> SSAValue {
        let v = newValue(t)
        bbs[entryId]?.insts.append(SSAInst(result: v, kind: .stackAlloc(t), span: lastSpan))
        return v
    }

    // Bind a name to a freshly-produced value. An aggregate goes into a new stack slot (store the
    // value in); a scalar (or reference) is tracked by SSA construction.
    private func bind(_ name: String, _ source: SSAValue, _ span: Span, copies: Bool = true) {
        // A buffer-held value is a pointer that may be into a field: a binding owns a copy, so a later write
        // to the field leaves it alone. A value just built has no other owner. A binding of a value read from
        // another holder (`copies`) is a second holder of its array buffers (`copied`).
        let fresh = isFresh(source)
        let held = copies ? copied(source, span) : source
        let value = heldByBuffer(held.type) && !fresh ? emit(.load(held), held.type, span) : held
        // A fresh binding replaces any earlier one of the SAME NAME by kind. Locals are name-keyed here
        // (no lexical-scope stack yet), so a name reused across sibling scopes as a different kind —
        // aggregate `let w = Wrap(...)` in one block, scalar `var w = 0` in another — would otherwise keep
        // the stale aggregate slot, and `readVar` (which prefers `slots`) would load a Wrap for the scalar
        // `w`, emitting a type-mismatched compare. Clearing the opposite kind makes the latest binding win.
        // (This does not give correct lexical shadowing of an *outer* still-live binding — tracked separately.)
        if isAggregate(value.type) {
            let slot = entryStackAlloc(value.type)
            emitVoid(.store(addr: slot, value: value), span)
            slots[name] = slot
            varType[name] = nil
        } else {
            slots[name] = nil
            write(name, curId, value)
        }
    }

    private func lowerAssign(target: NOIRExpr, value: NOIRExpr, span: Span) {
        switch target.kind {
        case .varRef(let name):
            if let slot = slots[name] {
                guard let v = lowerCopied(value) else { return }
                emitVoid(.store(addr: slot, value: v), span)   // whole-aggregate reassignment
            } else if varType[name] != nil {
                guard let v = lowerCopied(value) else { return }
                if heldByBuffer(v.type) {
                    // The variable owns its buffer, so the bytes are copied in. An enum takes a new registered
                    // copy: its roots follow the case it had when registered.
                    if case .generic(let base, _) = v.type, ctx.enumCases[base] != nil {
                        write(name, curId, isFresh(v) ? v : emit(.load(v), v.type, span))
                    } else {
                        emitVoid(.store(addr: read(name, curId), value: v), span)
                    }
                } else {
                    write(name, curId, v)                      // scalar / reference SSA rebinding
                }
            } else if let idx = selfFieldIndex(name) {
                selfFieldWrite(name, idx, value, span)
            } else {
                fail("unknown assignment target '\(name)'", span)
            }

        case .fieldAccess(let base, let field):
            // A residual generic in an erased body: the field's address comes from the backend's derived
            // offset, past the header for a class. A class write takes the barrier.
            if case .generic(let baseName, _) = base.type {
                let isClass = isGenericClass(base.type)
                addrOwner = nil
                guard let idx = ctx.fieldIndex(baseName, isClass ? .class_ : .struct_, field),
                      let baseV = isClass ? lowerExpr(base) : (structAddr(base, forModify: true) ?? lowerExpr(base)) else {
                    fail("field assignment '\(field)' on generic '\(baseName)'", span); return
                }
                let owner = isClass ? baseV : addrOwner
                let addr = emit(.fieldAddr(base: baseV, fieldIndex: idx), value.type, span)
                guard let v = lowerCopied(value) else { return }
                if let owner { emitVoid(.writeBarrier(object: owner, value: v), span) }
                emitVoid(.store(addr: addr, value: v), span)
                return
            }
            guard case .named(let typeName, let kind) = base.type,
                  let idx = ctx.fieldIndex(typeName, kind, field) else {
                fail("field assignment on a non-aggregate '\(field)'", span); return
            }
            if kind == .struct_ {
                guard let baseAddr = structAddr(base, forModify: true) else {
                    fail("struct field assignment needs an addressable base", span); return
                }
                let owner = addrOwner
                let addr = emit(.fieldAddr(base: baseAddr, fieldIndex: idx), value.type, span)
                guard let v = lowerCopied(value) else { return }
                // A struct in a slot takes no barrier; one inside a heap object is a store into that object.
                if let owner { emitVoid(.writeBarrier(object: owner, value: v), span) }
                emitVoid(.store(addr: addr, value: v), span)
            } else {
                guard let ptr = lowerExpr(base) else { return }   // class/actor: the managed pointer
                let addr = emit(.fieldAddr(base: ptr, fieldIndex: idx), value.type, span)
                guard let v = lowerCopied(value) else { return }
                emitVoid(.writeBarrier(object: ptr, value: v), span)
                emitVoid(.store(addr: addr, value: v), span)
            }

        default:
            fail("unsupported assignment target", span)
        }
    }

    // The address of a struct lvalue (its slot, or a `fieldAddr` chain into one), or nil when the
    // expression is an rvalue struct with no address (a temporary, or a by-value param). Non-failing,
    // so callers can fall back to the value form; the assignment path reports the error itself.
    // Sets `addrOwner` to the heap object the address is inside, if the chain passes through one.
    // `forModify` is set by a caller that writes through the address: an array element then has one, in its
    // array's buffer, made unique and stored back into the array's place first. A read never copies a buffer, so it
    // reads an element by value.
    private func structAddr(_ e: NOIRExpr, forModify: Bool = false) -> SSAValue? {
        switch e.kind {
        case .index(let base, let idx) where forModify:
            guard let outer = arrayPlace(base), let i = lowerExpr(idx) else { return nil }
            let len = emit(.arrayLen(outer.current), .int, e.span)
            emitVoid(.boundscheck(index: i, length: len), e.span)
            let buf = emit(.call(SSACall(kind: .direct("__arrayUnique"), args: [outer.current])), base.type, e.span)
            outer.store(buf)
            modifyPath?.append((buf, outer.address))
            addrOwner = buf
            return emit(.elementAddr(base: buf, index: i), e.type, e.span)
        case .varRef(let name):
            addrOwner = nil
            if let slot = slots[name] {
                if name == "self" { addrOwner = selfOwner }
                return slot
            }
            if let idx = selfFieldIndex(name), let base = selfBase() {
                addrOwner = isReferenceSelf ? base : selfOwner
                return emit(.fieldAddr(base: base, fieldIndex: idx), e.type, e.span)
            }
            return nil
        case .fieldAccess(let base, let field):
            let idx: Int?, inClass: Bool
            switch base.type {
            case .named(let typeName, let kind):
                idx = ctx.fieldIndex(typeName, kind, field); inClass = kind != .struct_
            case .generic(let baseName, _):
                inClass = isGenericClass(base.type)
                idx = ctx.fieldIndex(baseName, inClass ? .class_ : .struct_, field)
            default:
                return nil
            }
            guard let idx else { return nil }
            // A struct nested in a struct GEPs into the same slot; a struct behind a class pointer
            // GEPs off the loaded pointer.
            guard let ba = (inClass ? lowerExpr(base) : structAddr(base, forModify: forModify)) else { return nil }
            if inClass { addrOwner = ba }
            return emit(.fieldAddr(base: ba, fieldIndex: idx), e.type, e.span)
        default:
            return nil
        }
    }

    // MARK: Match / switch

    // `switch subj { case .c(bindings): body ... }` → read the enum tag, then a `switchOn` to one
    // block per arm (exhaustive upstream, so the default is `unreachable`). Each arm extracts its
    // payload fields off the subject value and lowers its body, branching to a shared merge block.
    private func lowerSwitch(_ sw: NOIRSwitch, _ span: Span) {
        // A concrete enum (`.named`) or a residual composed generic enum (`.generic`, in an erased body —
        // task 100.4.3.3.4) held by buffer; both key their case table by the enum's declared name.
        let enumName: String
        if case .named(let n, .enum_) = sw.subject.type, ctx.enumCases[n] != nil { enumName = n }
        else if case .generic(let base, _) = sw.subject.type, ctx.enumCases[base] != nil { enumName = base }
        else { fail("switch subject must be an enum", sw.subject.span); return }
        guard let subjVal = lowerExpr(sw.subject) else { return }
        let tag = emit(.enumTag(subjVal), .int, span)

        var cases: [SSASwitchCase] = []
        var arms: [(block: Int, arm: NOIRCaseArm, caseIdx: Int)] = []
        let defaultB = newBlock()
        let mergeB = newBlock()
        for arm in sw.arms {
            guard let caseIdx = ctx.enumCaseIndex(enumName, arm.caseName) else {
                fail("unknown case '\(arm.caseName)' of '\(enumName)'", arm.span); continue
            }
            let ab = newBlock()
            cases.append(SSASwitchCase(value: caseIdx, target: ab, args: []))
            addPred(ab, curId)
            arms.append((ab, arm, caseIdx))
        }
        addPred(defaultB, curId)
        terminate(.switchOn(scrutinee: tag, cases: cases, defaultTarget: defaultB, defaultArgs: []), span)

        for (ab, arm, caseIdx) in arms {
            seal(ab); curId = ab
            for (i, binding) in arm.bindings.enumerated() {
                let pv = emit(.extractPayload(base: subjVal, caseIndex: caseIdx, fieldIndex: i), binding.type, arm.span)
                bind(binding.name, pv, arm.span)
            }
            lowerBlock(arm.body)
            if !terminated { branch(to: mergeB, arm.span) }
        }

        seal(defaultB); curId = defaultB; terminate(.unreachable, span)
        seal(mergeB); curId = mergeB
    }

    // MARK: Finalization

    // Turn the builder state into `SSABlock`s: seal everything, materialize block-argument lists on
    // every edge (each successor param `v` receives `read(v, pred)`), then delete trivial block
    // parameters (a param whose incoming arguments are all one value, ignoring self-references).
    private func finalize(returnType: Type) -> [SSABlock] {
        sealed.formUnion(order)

        // Fixpoint: reading a variable at a predecessor may itself introduce a parameter there, which
        // its own predecessors must then supply. Iterate until the parameter set is stable. The
        // termination test watches the *global* parameter count, not this block's — `read` forwards
        // through single-predecessor blocks and can add a parameter to a block deeper in the CFG
        // (leaving `b`'s own count unchanged), so a per-block check terminates early and leaves an
        // edge whose argument count disagrees with the target's final parameters (a nested-loop
        // live-in threaded through an inner header). Once a full pass adds no parameter anywhere, the
        // sets are stable and `fillArgs` below is a pure read.
        func totalParams() -> Int { order.reduce(0) { $0 + (bbs[$1]?.params.count ?? 0) } }
        var changed = true
        while changed {
            let before = totalParams()
            for b in order {
                guard let term = bbs[b]?.term else { continue }
                for succ in successors(term.kind) {
                    for param in bbs[succ]?.params ?? [] {
                        _ = read(param.name, b)
                    }
                }
            }
            changed = totalParams() != before
        }

        // Materialize the argument lists now that every block's parameters are fixed. Compute each
        // filled terminator into a local first: `fillArgs` reads `bbs`, so it must not run inside the
        // modifying access of the assignment back into `bbs`.
        for b in order {
            guard let term = bbs[b]?.term else { continue }
            let filled = fillArgs(term.kind, from: b)
            bbs[b]?.term = SSATerm(kind: filled, span: term.span)
        }

        var blocks = order.map { id -> SSABlock in
            let bb = bbs[id]!
            let term = bb.term ?? SSATerm(kind: returnType == .void ? .ret(nil) : .unreachable, span: lastSpan)
            return SSABlock(id: id, params: bb.params.map(\.value), insts: bb.insts, terminator: term)
        }
        blocks = pruneUnreachable(blocks)
        removeTrivialParams(&blocks)
        return blocks
    }

    // Drop blocks not reachable from the entry (e.g. the merge block after a match whose arms all
    // return). Unreachable blocks have no predecessors, so no edge references them.
    private func pruneUnreachable(_ blocks: [SSABlock]) -> [SSABlock] {
        guard let entry = blocks.first else { return blocks }
        var reachable: Set<Int> = [entry.id]
        var work = [entry.id]
        let byId = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        while let id = work.popLast() {
            for s in successors(byId[id]!.terminator.kind) where reachable.insert(s).inserted {
                work.append(s)
            }
        }
        return blocks.filter { reachable.contains($0.id) }
    }

    // Set each edge's argument list from the target block's parameters, read at this block.
    private func fillArgs(_ kind: SSATermKind, from block: Int) -> SSATermKind {
        func args(_ target: Int) -> [SSAValue] { (bbs[target]?.params ?? []).map { read($0.name, block) } }
        switch kind {
        case .br(let t, _):
            return .br(target: t, args: args(t))
        case .condBr(let cond, let t, _, let e, _):
            return .condBr(cond: cond, then: t, thenArgs: args(t), else: e, elseArgs: args(e))
        case .ret, .unreachable, .switchOn:
            return kind   // switch is not emitted in the SSA core
        }
    }
}

// MARK: - Trivial block-parameter elimination

// Delete a block parameter whose incoming arguments (across all predecessor edges) are all the same
// value, ignoring self-references — the block-argument analog of trivial-φ removal (Braun §3.1). This
// keeps the constructed SSA minimal, so the dump reads cleanly and later passes see no forwarding
// noise. Cascades (removing one parameter can make another trivial), so it iterates to a fixpoint.
private func removeTrivialParams(_ blocks: inout [SSABlock]) {
    var changed = true
    while changed {
        changed = false
        outer: for si in blocks.indices {
            let target = blocks[si].id
            for i in blocks[si].params.indices {
                let param = blocks[si].params[i]
                var incoming: [SSAValue] = []
                for b in blocks { incoming += edgeArgs(b.terminator.kind, toBlock: target, at: i) }
                if incoming.isEmpty { continue }
                let distinct = incoming.filter { $0.id != param.id }
                let ids = Set(distinct.map(\.id))
                guard ids.count == 1, let rep = distinct.first else { continue }

                blocks[si].params.remove(at: i)
                for bi in blocks.indices {
                    let k = removeEdgeArg(blocks[bi].terminator.kind, toBlock: target, at: i)
                    blocks[bi].terminator = SSATerm(kind: k, span: blocks[bi].terminator.span)
                }
                substitute(&blocks, [param.id: rep])
                changed = true
                break outer
            }
        }
    }
}

// The argument at position `i` on every edge from this terminator to `target`.
private func edgeArgs(_ kind: SSATermKind, toBlock target: Int, at i: Int) -> [SSAValue] {
    func at(_ args: [SSAValue]) -> [SSAValue] { i < args.count ? [args[i]] : [] }
    switch kind {
    case .br(let t, let args):
        return t == target ? at(args) : []
    case .condBr(_, let t, let ta, let e, let ea):
        return (t == target ? at(ta) : []) + (e == target ? at(ea) : [])
    case .switchOn(_, let cases, let d, let da):
        return cases.filter { $0.target == target }.flatMap { at($0.args) } + (d == target ? at(da) : [])
    case .ret, .unreachable:
        return []
    }
}

// Drop the argument at position `i` from every edge to `target`.
private func removeEdgeArg(_ kind: SSATermKind, toBlock target: Int, at i: Int) -> SSATermKind {
    func drop(_ args: [SSAValue], _ hit: Bool) -> [SSAValue] {
        guard hit, i < args.count else { return args }
        var a = args; a.remove(at: i); return a
    }
    switch kind {
    case .br(let t, let args):
        return .br(target: t, args: drop(args, t == target))
    case .condBr(let c, let t, let ta, let e, let ea):
        return .condBr(cond: c, then: t, thenArgs: drop(ta, t == target), else: e, elseArgs: drop(ea, e == target))
    case .switchOn(let s, let cases, let d, let da):
        let cs = cases.map { SSASwitchCase(value: $0.value, target: $0.target, args: drop($0.args, $0.target == target)) }
        return .switchOn(scrutinee: s, cases: cs, defaultTarget: d, defaultArgs: drop(da, d == target))
    case .ret, .unreachable:
        return kind
    }
}

// Replace value uses under `map` across every instruction operand and terminator argument.
private func substitute(_ blocks: inout [SSABlock], _ map: [Int: SSAValue]) {
    let f: (SSAValue) -> SSAValue = { map[$0.id] ?? $0 }
    for bi in blocks.indices {
        let insts = blocks[bi].insts.map {
            SSAInst(result: $0.result, kind: remapOperands($0.kind, f), span: $0.span)
        }
        blocks[bi].insts = insts
        let t = blocks[bi].terminator
        blocks[bi].terminator = SSATerm(kind: remapOperands(t.kind, f), span: t.span)
    }
}

import noir
import ast
import support
// NOIR generation: the lowering walk that turns the checked AST into a NOIR module. This is the
// core recursive descent — declarations → members → statements → expressions/calls — that runs
// during `Sema.check()` before the finished-module passes (`Mutation`, `Exhaustiveness`,
// `RuntimeSubset`).
//
// A capability namespace over `inout Sema`, matching the other extracted capabilities: each
// lowering step is a `static func` taking `_ s: inout Sema`. The type environment it queries
// (`resolve`, the symbol/interface oracle, `unify`/`substitute`) and the walk's scope/state
// accessors stay on `Sema` and are called as `s.…`; sibling lowering steps are called directly
// with `&s`.
enum NOIRGen {

    // MARK: - String surface (task 121)

    // The `StringBase` value the compiler-recognized byte-layer ops (`__string_*`, `print`, `concat`) consume.
    // A surface `String` is unwrapped to its `.base` field; a bare `StringBase` and any non-string pass through
    // unchanged. The unwrap is a single-field-wrapper field read, which the egress lowers to identity (the
    // wrapper and its field share the 16-byte `strTy` representation), so this is a type-level adapter with no
    // runtime cost. `String` may be the bare local type (inside `std/prelude`) or its imported per-origin key
    // (task 174.2.3), so the match goes through `Sema.isStringType`.
    static func asStringBase(_ s: inout Sema, _ e: NOIRExpr) -> NOIRExpr {
        if s.isStringType(e.type) {
            return NOIRExpr(type: .stringBase, span: e.span, kind: .fieldAccess(base: e, field: "base"))
        }
        return e
    }

    // A `StringBase` value wrapped back into a surface `String` (the inverse of `asStringBase`) — for the
    // results of builtins that produce a raw `StringBase` (`concat`, a string literal, `readLine`). The
    // wrapper's `String` identity is resolved at the site (`Sema.stringType`) so a consumer-module literal
    // carries the imported `String`'s per-origin identity (task 174.2.3).
    static func wrapString(_ s: inout Sema, _ e: NOIRExpr) -> NOIRExpr {
        let ty = s.stringType(at: e.span)
        let name = s.stringTypeName(at: e.span)
        return NOIRExpr(type: ty, span: e.span,
                        kind: .construct(typeName: name, args: [NOIRArg(label: "base", value: e)]))
    }

    // MARK: - Statements

    static func lowerBlock(_ s: inout Sema, _ block: Block) -> [NOIRStmt] {
        s.pushScope()
        let stmts = block.map { lowerStmt(&s, $0) }
        s.popScope()
        return stmts
    }

    static func lowerStmt(_ s: inout Sema, _ stmt: Stmt) -> NOIRStmt {
        switch stmt {
        case .binding(let b):
            // `let x: some I = expr` — a fresh opaque binding whose hidden underlying is
            // `expr`'s concrete type (M5 A3). Each such binding gets its own opaque identity.
            if let tref = b.type, tref.opaqueOf != nil {
                s.opaqueBindingCounter += 1
                let owner = "let:\(s.opaqueBindingCounter)"
                let ann = s.resolve(tref, opaqueOwner: owner)
                let value = checkExpr(&s, b.value)
                if case .opaque(let ifaces, _) = ann {
                    recordOpaque(&s, value, interfaces: ifaces, owner: owner, at: b.span)
                }
                s.declare(b.name, ann, isMutable: b.isMutable)
                return NOIRStmt(kind: .letBinding(name: b.name, isMutable: b.isMutable, value: value), span: b.span)
            }
            let annotated = b.type.map { s.resolve($0) }
            let ce = checkExpr(&s, b.value, expected: annotated)
            let value = coerce(&s, ce, to: annotated)
            checkAssignable(&s, value.type, to: annotated, role: "bind", at: b.span)
            let type = annotated ?? value.type
            s.declare(b.name, type, isMutable: b.isMutable)
            return NOIRStmt(kind: .letBinding(name: b.name, isMutable: b.isMutable, value: value), span: b.span)

        case .fiberStart(let call, let span):
            guard case .call = call else {
                s.diags.error("'fiber' takes a call", at: span)
                return NOIRStmt(kind: .exprStmt(checkExpr(&s, call)), span: span)
            }
            let c = checkExpr(&s, call)
            checkFiberArgs(&s, c, span)
            return NOIRStmt(kind: .fiberStart(call: c), span: span)

        case .assign(let lhs, let rhs, let span):
            // Array subscript write `a[i] = x`. An array is a value, so `a` must be a mutable place; the write
            // lowers to a builtin call on that place, which stores the (possibly copied) buffer back into it.
            if case .index(let arr, let idxE, _) = lhs {
                let a = checkExpr(&s, arr)
                guard case .array(let elem) = a.type else {
                    if a.type != .error { s.diags.error("cannot subscript-assign a value of type '\(a.type)' — only 'Array<T>' supports '[ ] ='", at: span) }
                    return NOIRStmt(kind: .exprStmt(checkExpr(&s, rhs)), span: span)
                }
                if !isMutablePlace(s, a) {
                    s.diags.error("cannot assign through a subscript of an immutable array — it must be a 'var', a 'var' field or an element of one", at: span)
                }
                let iIdx = checkExpr(&s, idxE, expected: .int)
                if iIdx.type != .int && iIdx.type != .error {
                    s.diags.error("array index must be an 'Int', got '\(iIdx.type)'", at: iIdx.span)
                }
                let ce = checkExpr(&s, rhs, expected: elem)
                let value = coerce(&s, ce, to: elem)
                checkAssignable(&s, value.type, to: elem, role: "assign", at: span)
                let callee = NOIRExpr(type: .void, span: span, kind: .varRef("__arraySet"))
                let call = NOIRExpr(type: .void, span: span, kind: .call(callee: callee,
                    args: [NOIRArg(label: nil, value: a), NOIRArg(label: nil, value: iIdx), NOIRArg(label: nil, value: value)], typeArgs: []))
                return NOIRStmt(kind: .exprStmt(call), span: span)
            }
            // A write to a computed property lowers to a setter accessor call (M5 A1).
            if case .member(let base, let field, let mspan) = lhs {
                let b = checkExpr(&s, base)
                // A property write through `any I` / `any A & B` — dispatched via the witness
                // set slot (M5 A1.4). A get-only requirement is a clean local error.
                if let iface = s.existentialInterfaces(b.type).first(where: { s.aggregatedProperties($0).contains { $0.name == field } }),
                   let prop = s.aggregatedProperties(iface).first(where: { $0.name == field }) {
                    let propType = s.resolve(prop.type)
                    guard prop.isSettable else {
                        s.diags.error("cannot assign to read-only property '\(field)' of 'any \(iface)'", at: span)
                        return NOIRStmt(kind: .exprStmt(checkExpr(&s, rhs, expected: propType)), span: span)
                    }
                    let value = checkExpr(&s, rhs, expected: propType)
                    let call = NOIRExpr(type: .void, span: span,
                                      kind: .methodCall(receiver: b, method: "\(field).set", args: [value]))
                    return NOIRStmt(kind: .exprStmt(call), span: span)
                }
                // A property write inside an interface default (self: interface) — routes to the
                // set slot; the concrete synthesized copy writes the real field/setter (M5).
                if case .named(let tn, .interface_) = b.type,
                   let prop = s.aggregatedProperties(tn).first(where: { $0.name == field }) {
                    let propType = s.resolve(prop.type)
                    guard prop.isSettable else {
                        s.diags.error("cannot assign to read-only property '\(field)' of '\(tn)'", at: span)
                        return NOIRStmt(kind: .exprStmt(checkExpr(&s, rhs, expected: propType)), span: span)
                    }
                    let value = checkExpr(&s, rhs, expected: propType)
                    let call = NOIRExpr(type: .void, span: span,
                                      kind: .methodCall(receiver: b, method: "\(field).set", args: [value]))
                    return NOIRStmt(kind: .exprStmt(call), span: span)
                }
                if case .named(let tn, let kind) = b.type, let info = s.computedProps[tn]?[field] {
                    guard info.hasSetter else {
                        s.diags.error("cannot assign to read-only computed property '\(field)'", at: span)
                        return NOIRStmt(kind: .exprStmt(checkExpr(&s, rhs, expected: info.type)), span: span)
                    }
                    let value = checkExpr(&s, rhs, expected: info.type)
                    // The setter mutates the value; on a value type it needs a mutable receiver.
                    if kind != .class_ {
                        s.methodCallSites.append(Sema.CallSite(callee: "\(tn).\(field).set",
                                                        receiverMutable: isMutablePlace(s, b), span: span))
                    }
                    let call = NOIRExpr(type: .void, span: span,
                                      kind: .methodCall(receiver: b, method: "\(field).set", args: [value]))
                    return NOIRStmt(kind: .exprStmt(call), span: span)
                }
                // Computed-property write on an applied generic type `Box<Int>` (task 151).
                if case .generic(let gbase, let gargs) = b.type, let info = s.computedProps[gbase]?[field] {
                    let propType = s.substitute(info.type, GenericInference.genericSubst(&s, gbase, gargs))
                    guard info.hasSetter else {
                        s.diags.error("cannot assign to read-only computed property '\(field)'", at: span)
                        return NOIRStmt(kind: .exprStmt(checkExpr(&s, rhs, expected: propType)), span: span)
                    }
                    let value = checkExpr(&s, rhs, expected: propType)
                    if s.kindOf(gbase) != .class_ {
                        s.methodCallSites.append(Sema.CallSite(callee: "\(gbase).\(field).set",
                                                        receiverMutable: isMutablePlace(s, b), span: span))
                    }
                    let call = NOIRExpr(type: .void, span: span,
                                      kind: .methodCall(receiver: b, method: "\(field).set", args: [value]))
                    return NOIRStmt(kind: .exprStmt(call), span: span)
                }
                let ftype = fieldType(&s, of: b.type, field: field, at: mspan)
                let target = NOIRExpr(type: ftype, span: mspan, kind: .fieldAccess(base: b, field: field))
                rejectLetFieldTarget(s, target)
                let ce = checkExpr(&s, rhs, expected: ftype)
                let value = coerce(&s, ce, to: ftype)
                checkAssignable(&s, value.type, to: ftype, role: "assign", at: span)
                return NOIRStmt(kind: .assign(target: target, value: value), span: span)
            }
            let target = checkExpr(&s, lhs)
            rejectLetFieldTarget(s, target)
            let ce = checkExpr(&s, rhs, expected: target.type)
            let value = coerce(&s, ce, to: target.type)
            checkAssignable(&s, value.type, to: target.type, role: "assign", at: span)
            return NOIRStmt(kind: .assign(target: target, value: value), span: span)

        case .compoundAssign(let op, let lhs, let rhs, let span):
            return CompoundAssignment.lower(&s, op, lhs, rhs, at: span)

        case .ret(let e, let span):
            // A `some I` return is not a coercion target — it yields the concrete value
            // unboxed and records the one hidden underlying type (M5 A3).
            if case .opaque(let ifaces, let owner) = s.currentReturnType {
                let v = e.map { checkExpr(&s, $0) }
                if let v { recordOpaque(&s, v, interfaces: ifaces, owner: owner, at: span) }
                return NOIRStmt(kind: .ret(v), span: span)
            }
            let rt = s.currentReturnType
            let ret = e.map { (x: Expr) -> NOIRExpr in let ce = checkExpr(&s, x, expected: rt); return coerce(&s, ce, to: rt) }
            if let ret { checkAssignable(&s, ret.type, to: rt, role: "return", at: span) }
            return NOIRStmt(kind: .ret(ret), span: span)

        case .ifStmt(let st):
            let cond = checkExpr(&s, st.cond)
            let then = lowerBlock(&s, st.thenBody)
            let els = st.elseBody.map { lowerBlock(&s, $0) }
            return NOIRStmt(kind: .ifStmt(cond: cond, then: then, else: els), span: st.span)

        case .whileStmt(let st):
            let cond = checkExpr(&s, st.cond)
            s.loopDepth += 1
            let body = lowerBlock(&s, st.body)
            s.loopDepth -= 1
            return NOIRStmt(kind: .whileStmt(cond: cond, body: body), span: st.span)

        case .forStmt(let st):
            return ForLoops.lower(&s, st)

        case .breakStmt(let span):
            if s.loopDepth == 0 { s.diags.error("'break' outside a loop", at: span) }
            return NOIRStmt(kind: .breakStmt, span: span)

        case .continueStmt(let span):
            if s.loopDepth == 0 { s.diags.error("'continue' outside a loop", at: span) }
            return NOIRStmt(kind: .continueStmt, span: span)

        case .switchStmt(let sw):
            return NOIRStmt(kind: .switchStmt(lowerSwitch(&s, sw)), span: sw.span)

        case .selectStmt(let sel):
            return lowerSelect(&s, sel)

        case .expr(let e):
            if case .taskStart(_, let span) = e {
                s.diags.error("the result of 'task' is unused; use 'fiber' to start a fiber with no result", at: span)
            }
            let ir = checkExpr(&s, e)
            return NOIRStmt(kind: .exprStmt(ir), span: ir.span)
        }
    }

    // `task f(x)`: the call runs on a new fiber, which stores its result in a `Task<T>` (the stdlib's), and the
    // expression gives the `Task`. A call returning nothing gives a `Task<Void>`. The arguments and the result
    // cross between fibers, so both must be shareable. The fiber's body is built here as NOIR for the lowerer:
    // `binder` names the `Task`, and `fulfill` stores `binder.v` (the call's result), or `Void()`.
    static func checkTaskStart(_ s: inout Sema, _ call: Expr, _ span: Span) -> NOIRExpr {
        guard case .call = call else {
            s.diags.error("'task' takes a call", at: span)
            _ = checkExpr(&s, call)
            return NOIRExpr(type: .error, span: span, kind: .intLit(0))
        }
        let c = checkExpr(&s, call)
        guard c.type != .error else { return NOIRExpr(type: .error, span: span, kind: .intLit(0)) }
        checkFiberArgs(&s, c, span, keyword: "task")
        let binder = "$task\(s.taskCounter)"; s.taskCounter += 1
        let result = "\(binder).v"
        s.pushScope()
        defer { s.popScope() }
        let value: Expr
        if c.type == .void {
            value = .call(.ident("Void", span: span), [], span: span)
        } else {
            s.declare(result, c.type)
            value = .ident(result, span: span)
        }
        let resultIR = checkExpr(&s, value)
        guard resultIR.type != .error else { return NOIRExpr(type: .error, span: span, kind: .intLit(0)) }
        if !s.isShareable(resultIR.type) {
            s.diags.error("type '\(resultIR.type)' is not shareable, so a 'task' cannot return it", at: span)
            return NOIRExpr(type: .error, span: span, kind: .intLit(0))
        }
        let taskName = s.importedTypeIdentity("Task", at: span)
        let taskType = Type.generic(base: taskName, args: [resultIR.type])
        let make = NOIRExpr(type: taskType, span: span,
                            kind: .call(callee: irVar("\(taskName).make", .function(params: [], ret: taskType), span),
                                        args: [], typeArgs: [resultIR.type]))
        s.declare(binder, taskType)
        let fulfill = checkExpr(&s, .call(.member(.ident(binder, span: span), "fulfill", span: span),
                                          [Arg(value: value)], span: span))
        return NOIRExpr(type: taskType, span: span, kind: .taskStart(binder: binder, make: make, call: c, fulfill: fulfill))
    }

    // `select` (`concurrency.md` §4), rewritten into runtime calls and a branch on the winning case:
    //
    //   let $selN.c0 = <channel>; let $selN.v1 = <value> …   each case's operands, once, in source order
    //   let $selN = __selectBegin(n)                          the select's area in the frame
    //   __selectRecv($selN, 0, $selN.c0.buf) …                each case, with no safepoint before the wait
    //   let $selN.w = __selectWait($selN, hasDefault, bufs…)  the winning case, or -1 for `default`; one buffer
    //                                                         per case, 0 for an `after` or `readLine()`
    //   if $selN.w == 0 { let v = __selectRecvResult($selN, 0); body } else if … else { default }
    //
    // Each channel case is checked as the call it names, so a receive gives `Option<T>` and a send's value is
    // checked against `T`. `after(ms)` and `readLine()` are recognized as cases here; `after` takes an `Int`,
    // and a `readLine()` case gives the line as a `String` (read even when unbound, so its block is freed). All of it sits in one block (an `if true`), so its temporaries stay scoped to the select.
    static func lowerSelect(_ s: inout Sema, _ sel: SelectStmt) -> NOIRStmt {
        let span = sel.span
        let tok = "$sel\(s.selectCounter)"; s.selectCounter += 1
        func block(_ stmts: [NOIRStmt]) -> NOIRStmt {
            NOIRStmt(kind: .ifStmt(cond: NOIRExpr(type: .bool, span: span, kind: .boolLit(true)), then: stmts, else: nil), span: span)
        }
        func int(_ v: Int) -> NOIRExpr { NOIRExpr(type: .int, span: span, kind: .intLit(v)) }
        if sel.arms.isEmpty {
            s.diags.error("a 'select' needs at least one case", at: span)
            return block([])
        }
        let channelName = s.importedTypeIdentity("Channel", at: span)
        enum Kind { case receive, send, after, line }
        struct Case { let kind: Kind; let elem: Type; let result: Type; let chan: String; let value: String? }
        var pre: [NOIRStmt] = []
        var cases: [Case] = []
        s.pushScope()
        defer { s.popScope() }
        for (i, arm) in sel.arms.enumerated() {
            if case .call(.ident("after", _), let args, _) = arm.op, args.count == 1, args[0].label == nil {
                if arm.binding != nil { s.diags.error("an 'after' case has no value to bind", at: arm.span) }
                let ms = checkExpr(&s, args[0].value, expected: .int)
                if ms.type != .int && ms.type != .error {
                    s.diags.error("'after' takes its milliseconds as an 'Int', not '\(ms.type)'", at: arm.span)
                }
                let value = "\(tok).v\(i)"
                pre.append(NOIRStmt(kind: .letBinding(name: value, isMutable: false, value: ms), span: arm.span))
                cases.append(Case(kind: .after, elem: .int, result: .void, chan: "", value: value))
                continue
            }
            if case .call(.ident("readLine", _), let args, _) = arm.op, args.isEmpty {
                cases.append(Case(kind: .line, elem: .int, result: .void, chan: "", value: nil))
                continue
            }
            let op = checkExpr(&s, arm.op)
            guard op.type != .error else { return block([]) }
            guard case .methodCall(let recv, let method, let args, _) = op.kind,
                  case .generic(let base, let targs) = recv.type, base == channelName, targs.count == 1,
                  (method == "receive" && args.isEmpty) || (method == "send" && args.count == 1) else {
                s.diags.error("a 'select' case is a channel's 'receive()' or 'send(_)', 'after(ms)' or 'readLine()'", at: arm.span)
                return block([])
            }
            let chan = "\(tok).c\(i)"
            pre.append(NOIRStmt(kind: .letBinding(name: chan, isMutable: false, value: recv), span: arm.span))
            if method == "send" {
                if arm.binding != nil { s.diags.error("a 'send' case has no value to bind", at: arm.span) }
                let value = "\(tok).v\(i)"
                pre.append(NOIRStmt(kind: .letBinding(name: value, isMutable: false, value: args[0]), span: arm.span))
                cases.append(Case(kind: .send, elem: targs[0], result: op.type, chan: chan, value: value))
            } else {
                cases.append(Case(kind: .receive, elem: targs[0], result: op.type, chan: chan, value: nil))
            }
        }
        let rawTok = irVar(tok, .rawPtr, span)
        pre.append(NOIRStmt(kind: .letBinding(name: tok, isMutable: false,
                                              value: s.ptrIntrinsic("__selectBegin", .rawPtr, [int(cases.count)], span)), span: span))
        var bufs: [NOIRExpr] = []
        for (i, c) in cases.enumerated() {
            if c.kind == .line {
                bufs.append(int(0))
                let args = [NOIRArg(label: nil, value: rawTok), NOIRArg(label: nil, value: int(i))]
                pre.append(NOIRStmt(kind: .exprStmt(NOIRExpr(type: .void, span: span,
                    kind: .call(callee: irVar("__selectLine", .void, span), args: args, typeArgs: []))), span: span))
                continue
            }
            if c.kind == .after {
                bufs.append(int(0))
                let args = [NOIRArg(label: nil, value: rawTok), NOIRArg(label: nil, value: int(i)),
                            NOIRArg(label: nil, value: irVar(c.value!, .int, span))]
                pre.append(NOIRStmt(kind: .exprStmt(NOIRExpr(type: .void, span: span,
                    kind: .call(callee: irVar("__selectAfter", .void, span), args: args, typeArgs: []))), span: span))
                continue
            }
            let chanType = Type.generic(base: channelName, args: [c.elem])
            let buf = checkFieldOf(&s, chanVar: c.chan, chanType: chanType, span)
            bufs.append(buf)
            var args: [NOIRArg] = [NOIRArg(label: nil, value: rawTok), NOIRArg(label: nil, value: int(i)), NOIRArg(label: nil, value: buf)]
            if let v = c.value { args.append(NOIRArg(label: nil, value: irVar(v, c.elem, span))) }
            let callee = irVar(c.kind == .send ? "__selectSend" : "__selectRecv", .void, span)
            pre.append(NOIRStmt(kind: .exprStmt(NOIRExpr(type: .void, span: span,
                                                         kind: .call(callee: callee, args: args, typeArgs: c.kind == .send ? [c.elem] : [c.elem, c.result]))), span: span))
        }
        let won = "\(tok).w"
        let hasDefault = NOIRExpr(type: .int, span: span, kind: .intLit(sel.defaultBody == nil ? 0 : 1))
        pre.append(NOIRStmt(kind: .letBinding(name: won, isMutable: false,
                                              value: s.ptrIntrinsic("__selectWait", .int, [rawTok, hasDefault] + bufs, span)), span: span))
        // The branch on the winner, built from the last case back.
        var tail: [NOIRStmt]? = sel.defaultBody.map { lowerBlock(&s, $0) }
        for (i, arm) in sel.arms.enumerated().reversed() {
            let c = cases[i]
            s.pushScope()
            var body: [NOIRStmt] = []
            if c.kind == .line {
                let raw = NOIRExpr(type: .stringBase, span: arm.span,
                                   kind: .call(callee: irVar("__selectLineResult", .stringBase, span),
                                               args: [NOIRArg(label: nil, value: rawTok), NOIRArg(label: nil, value: int(i))],
                                               typeArgs: []))
                let line = wrapString(&s, raw)
                if let b = arm.binding {
                    s.declare(b, line.type)
                    body.append(NOIRStmt(kind: .letBinding(name: b, isMutable: false, value: line), span: arm.span))
                } else {
                    body.append(NOIRStmt(kind: .exprStmt(line), span: arm.span))
                }
            } else if let b = arm.binding {
                let result = NOIRExpr(type: c.result, span: arm.span,
                                      kind: .call(callee: irVar("__selectRecvResult", .void, span),
                                                  args: [NOIRArg(label: nil, value: rawTok), NOIRArg(label: nil, value: int(i))],
                                                  typeArgs: [c.elem]))
                s.declare(b, c.result)
                body.append(NOIRStmt(kind: .letBinding(name: b, isMutable: false, value: result), span: arm.span))
            }
            body += lowerBlock(&s, arm.body)
            s.popScope()
            let cond = NOIRExpr(type: .bool, span: arm.span, kind: .binary(.eq, irVar(won, .int, span), int(i)))
            tail = [NOIRStmt(kind: .ifStmt(cond: cond, then: body, else: tail), span: arm.span)]
        }
        return block(pre + (tail ?? []))
    }

    // `chanVar.buf`, the channel's buffer, checked as an ordinary field access.
    static func checkFieldOf(_ s: inout Sema, chanVar: String, chanType: Type, _ span: Span) -> NOIRExpr {
        s.declare(chanVar, chanType)
        return checkExpr(&s, .member(.ident(chanVar, span: span), "buf", span: span))
    }

    // What `fiber f(x)` or `task f(x)` hands to the new fiber crosses a task boundary, so it must be shareable.
    static func checkFiberArgs(_ s: inout Sema, _ call: NOIRExpr, _ span: Span, keyword: String = "fiber") {
        var crossing: [NOIRExpr] = []
        switch call.kind {
        case .call(_, let args, _):            crossing = args.map(\.value)
        case .methodCall(let recv, _, let args, _): crossing = [recv] + args
        case .staticCall(_, _, let args):      crossing = args
        default: break
        }
        for e in crossing where e.type != .error && !s.isShareable(e.type) {
            s.diags.error("type '\(e.type)' is not shareable, so it cannot be passed to a '\(keyword)'", at: span)
        }
    }

    static func lowerSwitch(_ s: inout Sema, _ sw: SwitchStmt) -> NOIRSwitch {
        let subject = checkExpr(&s, sw.subject)
        // The subject's enum, if any, gives payload binding types. An applied generic enum
        // (`Option<Int>`) substitutes its type arguments into each payload binding (M5 5.2.3).
        let enumDecl: EnumDecl?
        var enumSubst: [String: Type] = [:]
        switch subject.type {
        case .named(let n, .enum_):
            enumDecl = s.enums[n]
        case .generic(let n, let a):
            enumDecl = s.enums[n]
            for (p, t) in zip(s.enums[n]?.generics ?? [], a) { enumSubst[p.name] = t }
        default:
            enumDecl = nil
        }
        let savedScope = s.genericScope, savedCheck = s.checksSharedArgs
        if let g = enumDecl?.generics, !g.isEmpty { s.genericScope = Set(g.map(\.name)); s.checksSharedArgs = false }
        defer { s.genericScope = savedScope; s.checksSharedArgs = savedCheck }
        var arms: [NOIRCaseArm] = []
        for arm in sw.cases {
            guard case .enumCase(let name, let names, _) = arm.pattern else { continue }
            let caseDecl = enumDecl?.cases.first { $0.name == name }
            let bindings: [NOIRBinding] = zip(names, caseDecl?.fields ?? []).map {
                NOIRBinding(name: $0.0, type: s.substitute(s.resolve($0.1.type), enumSubst))
            }
            s.pushScope()
            for b in bindings { s.declare(b.name, b.type) }
            let body = lowerBlock(&s, arm.body)
            s.popScope()
            arms.append(NOIRCaseArm(caseName: name, bindings: bindings, body: body, span: arm.span))
        }
        return NOIRSwitch(subject: subject, arms: arms)
    }

    // MARK: - Expressions

    // Coerce a concrete conformer to `any I` / `any A & B` where an existential is
    // expected, inserting a box (M5 A1.4/A1.5b). A conformance mismatch is diagnosed here.
    // A binding/return annotation must match the value's type once coercions have run
    // (existential/opaque targets already rewrote the type). Anything still unequal is a
    // mismatch — caught here rather than leaking to the C compiler, and (for generics, whose
    // instantiations share one C layout) rather than passing silently.
    static func checkAssignable(_ s: inout Sema, _ actual: Type, to expected: Type?, role: String, at span: Span) {
        guard let expected, actual != expected, actual != .error, expected != .error else { return }
        switch role {
        case "return": s.diags.error("cannot return value of type '\(actual)' where '\(expected)' is expected", at: span)
        case "assign": s.diags.error("cannot assign value of type '\(actual)' to '\(expected)'", at: span)
        default:       s.diags.error("cannot bind value of type '\(actual)' to '\(expected)'", at: span)
        }
    }

    static func coerce(_ s: inout Sema, _ e: NOIRExpr, to expected: Type?) -> NOIRExpr {
        let target: [String]
        switch expected {
        case .existential(let iface): target = [iface]
        case .composition(let ifaces): target = ifaces
        default: return e
        }
        // Already this existential/composition.
        if e.type == expected { return e }
        // An array conforms through the prelude's declaration of `Array`, and has no `any` witness table yet.
        if case .array = e.type {
            let shown = target.map { t in s.interfaceStore.constrained.first { $0.name == t }.map { "\($0.base)<…>" } ?? t }
            s.diags.error("cannot convert '\(OperatorCalls.shown(e.type))' to 'any \(shown.joined(separator: " & "))': an array cannot be boxed as 'any' yet", at: e.span)
            return NOIRExpr(type: .error, span: e.span, kind: e.kind)
        }
        // `any I<A = T>` (task 118.4.4): a type conforming to `I` with those bindings conforms to it.
        if target.count == 1, let c = s.interfaceStore.constrained.first(where: { $0.name == target[0] }) {
            let meets: Bool = {
                switch e.type {
                case .named, .generic: break
                default: return false
                }
                guard GenericInference.typeConforms(&s, e.type, to: c.base) else { return false }
                return c.fixed.allSatisfy { AssociatedTypes.binding(s, of: e.type, $0.key) == $0.value }
            }()
            guard meets else {
                s.diags.error("type '\(OperatorCalls.shown(e.type))' does not conform to '\(c.base)' with \(c.fixed.keys.sorted().map { "'\($0) = \(OperatorCalls.shown(c.fixed[$0]!))'" }.joined(separator: ", "))", at: e.span)
                return e
            }
            if case .named(let t, let kind) = e.type {
                s.conformsTo[t, default: []].insert(target[0])
                if s.conformancePairs.insert("\(t):\(target[0])").inserted {
                    s.conformanceList.append(NOIRConformance(typeName: t, typeKind: kind, interfaceName: target[0]))
                }
            }
            return NOIRExpr(type: expected!, span: e.span, kind: .box(value: e, interfaces: target))
        }
        switch e.type {
        case .named(let t, let kind):
            let missing = target.filter { s.conformsTo[t]?.contains($0) != true }
            if missing.isEmpty {
                if target.count > 1 { recordComposite(&s, t, kind, target) }
                return NOIRExpr(type: expected!, span: e.span, kind: .box(value: e, interfaces: target))
            }
            s.diags.error("type '\(t)' does not conform to '\(missing.joined(separator: " & "))'", at: e.span)
            return e
        // A generic type's application conforms as its template does; its witness, or a composition's, is built per
        // instantiation where the box is made.
        case .generic(let base, _):
            let missing = target.filter { s.allConformsTo[base]?.contains($0) != true || s.hasNonCovariantSelf($0) }
            if missing.isEmpty {
                return NOIRExpr(type: expected!, span: e.span, kind: .box(value: e, interfaces: target))
            }
            s.diags.error("type '\(e.type)' does not conform to '\(missing.joined(separator: " & "))'", at: e.span)
            return e
        case .existential(let src):
            // `any B` → `any A` where B refines A: re-box through the source witness's base
            // pointer (M5 A1.4). Composition targets/sources stay unsupported for now.
            if target.count == 1, target[0] == src || s.transitiveBases(src).contains(target[0]) {
                return NOIRExpr(type: expected!, span: e.span, kind: .box(value: e, interfaces: target))
            }
            s.diags.error("cannot convert 'any \(src)' to 'any \(target.joined(separator: " & "))' — 'any B' only widens to a base interface of B", at: e.span)
            return e
        case .composition:
            s.diags.error("existential upcast from a composition is not supported yet; box the concrete value directly", at: e.span)
            return e
        case .error:
            return e
        default:
            s.diags.error("cannot convert '\(e.type)' to 'any \(target.joined(separator: " & "))'", at: e.span)
            return e
        }
    }

    // Validate and record the hidden underlying of a `some I` site (M5 A3): the value must be
    // a concrete type conforming to every listed interface, and — across a function's returns —
    // must be the *same* concrete type each time (the one underlying).
    static func recordOpaque(_ s: inout Sema, _ v: NOIRExpr, interfaces: [String], owner: String, at span: Span) {
        // Look through an opaque initializer/return to its concrete underlying (M5 A3): a
        // `some I` value can be produced by returning / binding another opaque of a known
        // underlying, not only a concrete literal.
        var concrete = v.type
        if case .opaque(_, let innerOwner) = concrete {
            guard let u = s.opaqueUnderlyings[innerOwner] else {
                s.diags.error("cannot resolve the underlying type of this opaque value yet — declare the producing function before this use", at: span)
                return
            }
            concrete = u
        }
        guard case .named(let tn, _) = concrete else {
            if concrete != .error {
                s.diags.error("a 'some \(interfaces.joined(separator: " & "))' value must be a concrete type; got '\(v.type)'", at: span)
            }
            return
        }
        for i in interfaces where s.allConformsTo[tn]?.contains(i) != true {
            s.diags.error("type '\(tn)' does not conform to '\(i)', so it can't be returned as 'some \(interfaces.joined(separator: " & "))'", at: span)
        }
        if let existing = s.opaqueUnderlyings[owner], existing != concrete {
            s.diags.error("a 'some' type resolves to one concrete type — this also yields '\(existing)', not just '\(tn)'", at: span)
            return
        }
        s.opaqueUnderlyings[owner] = concrete
    }

    static func recordComposite(_ s: inout Sema, _ typeName: String, _ kind: NamedKind, _ ifaces: [String]) {
        let key = "\(typeName):\(ifaces.joined(separator: "&"))"
        if s.compositePairs.insert(key).inserted {
            s.compositeList.append(NOIRComposite(typeName: typeName, typeKind: kind, interfaces: ifaces))
        }
    }

    // `expected` carries a contextual type inward (binding annotation, return
    // position, call-argument slot) so leading-dot `.case` construction can infer
    // its enum (M4.10). nil elsewhere; most expressions ignore it.
    static func checkExpr(_ s: inout Sema, _ e: Expr, expected: Type? = nil) -> NOIRExpr {
        switch e {
        case .intLit(let v, let span):
            // An integer literal takes a `UInt8` context directly (`let b: UInt8 = 200`), with a
            // compile-time range check. Otherwise it is `Int`.
            if expected == .uint8 {
                if v < 0 || v > 255 {
                    s.diags.error("integer literal '\(v)' is out of range for UInt8 (0...255)", at: span)
                }
                return NOIRExpr(type: .uint8, span: span, kind: .intLit(v))
            }
            // A `UInt64` context takes a nonnegative literal directly. Literals are stored as a signed
            // 64-bit `Int`, so values in 2^63...2^64-1 are out of literal reach — build those with `~`
            // and shifts (e.g. `~UInt64(0)` for all-ones).
            if expected == .uint64 {
                if v < 0 {
                    s.diags.error("integer literal '\(v)' is out of range for UInt64 (must be nonnegative)", at: span)
                }
                return NOIRExpr(type: .uint64, span: span, kind: .intLit(v))
            }
            return NOIRExpr(type: .int,    span: span, kind: .intLit(v))
        case .doubleLit(let v, let span): return NOIRExpr(type: .double, span: span, kind: .doubleLit(v))
        case .boolLit(let v, let span):   return NOIRExpr(type: .bool,   span: span, kind: .boolLit(v))
        case .stringLit(let v, let span):
            // A literal is an `immortal` `StringBase` (built in codegen — `fromStaticUTF8`, no runtime call)
            // wrapped into the surface `String` struct (task 121). The wrap lowers to identity in the egress —
            // `String` and `StringBase` share `strTy`.
            return wrapString(&s, NOIRExpr(type: .stringBase, span: span, kind: .stringLit(v)))

        case .ident(let name, let span):
            if let t = s.lookup(name) {
                return NOIRExpr(type: t, span: span, kind: .varRef(name))
            }
            // Bare access to a property member of `self` — `p` means `self.p` (M5). Fires for
            // an interface default (self: interface, a property requirement) and for a computed
            // property on a concrete receiver; stored fields are already bound by name.
            if let selfTy = s.lookup("self"), s.bareMemberOfSelf(selfTy, name) {
                return checkExpr(&s, .member(.ident("self", span: span), name, span: span))
            }
            if let g = s.globalDecls[name] {
                s.checkVisible(name, g.visibility, declaredIn: g.span.file, at: span)
                return NOIRExpr(type: lowerGlobal(&s, name).type, span: span, kind: .globalRef(name))
            }
            if let sig = s.funcs[name] {
                s.checkVisible(name, sig.visibility, declaredIn: sig.declFile, at: span)
                return NOIRExpr(type: .function(params: sig.params, ret: sig.ret), span: span, kind: .varRef(name))
            }
            // An imported function referenced by value (task 100.2.3.2): resolve to its per-origin key.
            switch s.resolveExternal(name, qualifier: nil, kind: .function, at: span) {
            case .error: return NOIRExpr(type: .error, span: span, kind: .varRef(name))
            case .key(let k):
                if let sig = s.funcs[k] {
                    return NOIRExpr(type: .function(params: sig.params, ret: sig.ret), span: span, kind: .varRef(k))
                }
            case .notExternal: break
            }
            s.diags.error("undefined name '\(name)'", at: span)
            return NOIRExpr(type: .error, span: span, kind: .varRef(name))

        case .genericIdent(let name, _, let span):
            // Reached only when `Name<Args>` is used somewhere other than a construction or a
            // qualified enum case (those are intercepted by checkCall / the `.member` branch).
            s.diags.error("type arguments on '\(name)' are only valid when constructing it, e.g. '\(name)<...>(...)' or '\(name)<...>.case(...)'", at: span)
            return NOIRExpr(type: .error, span: span, kind: .varRef(name))

        case .member(let base, let field, let span):
            // Qualified no-payload enum construction: `EnumType.case` / `EnumType<Args>.case`.
            // (A payload case used bare falls through buildEnumInit as a wrong-arity error.)
            if let (typeName, explicit) = s.typeNameAndArgs(base), s.lookup(typeName) == nil,
               let enumName = s.enumNameForConstruction(typeName, at: span) {
                if let (vis, file) = s.typeVisibility(enumName) { s.checkVisible(enumName, vis, declaredIn: file, at: span) }
                return EnumConstruction.buildEnumInit(&s, enumName, field, [], explicit: explicit, expected: expected, at: span)
            }
            // `Runtime` has only calls: `Runtime.x` without one is an error (runtime tier only).
            if let (tn, _) = s.typeNameAndArgs(base), s.lookup(tn) == nil, s.isRuntimeNamespace(tn, at: span) {
                s.diags.error("type 'Runtime' has no property '\(field)'", at: span)
                return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            }
            // Pointer static properties (task 125): `RawPtr.null`, `Ptr<T>.null`.
            if let (tn, explicit) = s.typeNameAndArgs(base), s.lookup(tn) == nil, tn == "RawPtr" || tn == "Ptr" {
                return PointerIntrinsics.checkPointerStaticMember(&s, tn, explicit, field, span)
            }
            // Module-qualified value reference (task 100.2.3.2): `mod.fn` / `alias.fn`, where `mod` is an
            // imported module qualifier in this file. Resolves to the function's per-origin key.
            if case .ident(let q, _) = base, s.lookup(q) == nil, s.kindOf(q) == nil, s.fileQualifiers[span.file]?[q] != nil {
                switch s.resolveExternal(field, qualifier: q, kind: .function, at: span) {
                case .error: return NOIRExpr(type: .error, span: span, kind: .varRef(field))
                case .key(let k): return checkExpr(&s, .ident(k, span: span), expected: expected)
                case .notExternal:
                    s.diags.error("module '\(q)' has no member '\(field)'", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .varRef(field))
                }
            }
            let b = checkExpr(&s, base)
            // Pointer instance properties (task 125): `p.isNull`.
            if case .rawPtr = b.type, field == "isNull" { return s.ptrIntrinsic("__ptrIsNull", .bool, [b], span) }
            if case .ptr = b.type, field == "isNull" { return s.ptrIntrinsic("__ptrIsNull", .bool, [b], span) }
            // Numeric conversions (M6 stdlib), property-style: `i.double` widens Int→Double;
            // `d.int` narrows Double→Int, rounding to nearest (ties away from zero). These are the
            // only Int/Double conversions — arithmetic never converts implicitly.
            if b.type == .int, field == "double" {
                return BuiltinsSema.member("__int_double_double", b, span)
            }
            if b.type == .double, field == "int" {
                return BuiltinsSema.member("__double_int_int", b, span)
            }
            // Byte conversions: `i.uint8` truncates Int→UInt8 (low 8 bits); `b.int` zero-extends
            // UInt8→Int (unsigned, always 0...255). These are the only Int/UInt8 conversions.
            if b.type == .int, field == "uint8" {
                return BuiltinsSema.member("__int_uint8_uint8", b, span)
            }
            if b.type == .uint8, field == "int" {
                return BuiltinsSema.member("__uint8_int_int", b, span)
            }
            // Word conversions: `i.uint64` reinterprets Int→UInt64 (same 64 bits); `u.int` reinterprets
            // back. `b.uint64` zero-extends UInt8→UInt64; `u.uint8` truncates UInt64→UInt8 (low 8 bits).
            if b.type == .int, field == "uint64" {
                return BuiltinsSema.member("__int_uint64_uint64", b, span)
            }
            if b.type == .uint64, field == "int" {
                return BuiltinsSema.member("__uint64_int_int", b, span)
            }
            if b.type == .uint8, field == "uint64" {
                return BuiltinsSema.member("__uint8_uint64_uint64", b, span)
            }
            if b.type == .uint64, field == "uint8" {
                return BuiltinsSema.member("__uint64_uint8_uint8", b, span)
            }

            // String surface properties. `count` and `isEmpty` are Nomu computed properties on the `String`
            // struct (core.nomu) over the `StringBase` `count` op (`isEmpty` is `self.base.count == 0`), so for
            // a surface `String` they resolve through the computed-property path below. Only a bare `StringBase`
            // reaches a builtin gate here, and `count` is the one it needs (via `self.base.count`); task 121.1.4.
            if case .stringBase = b.type, field == "count" {
                return BuiltinsSema.member("__string_count_int", b, span)
            }
            // Array<T> builtin members (M6 stdlib). `count` is the element count; lowered to a builtin
            // call codegen recognizes by name (element type comes from the receiver's `.array` type).
            if case .array = b.type {
                switch field {
                case "count":
                    return BuiltinsSema.member("__array_count_int", b, span)
                default:
                    s.diags.error("value of type '\(b.type)' has no member '\(field)'", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                }
            }
            // A property-requirement read through `any I` / `any A & B` — via the getter slot.
            if let iface = s.existentialInterfaces(b.type).first(where: { s.aggregatedProperties($0).contains { $0.name == field } }),
               let prop = s.aggregatedProperties(iface).first(where: { $0.name == field }) {
                return NOIRExpr(type: s.resolve(prop.type), span: span,
                              kind: .methodCall(receiver: b, method: "\(field).get", args: []))
            }
            // A property-requirement read through `some I` — statically dispatched to the hidden
            // underlying (M5 A3). Emit the getter form uniformly; codegen resolves it to a direct
            // field load or a getter call once the underlying is known (so a forward reference to
            // a later-declared producer needs no underlying at check time). A `Self`-typed
            // property binds to the underlying when it is already resolved, else stays opaque.
            if case .opaque(let ifaces, let owner) = b.type,
               let iface = ifaces.first(where: { s.aggregatedProperties($0).contains { $0.name == field } }),
               let prop = s.aggregatedProperties(iface).first(where: { $0.name == field }) {
                let ty = s.resolve(prop.type, selfAs: s.opaqueUnderlyings[owner] ?? b.type)
                return NOIRExpr(type: ty, span: span, kind: .methodCall(receiver: b, method: "\(field).get", args: []))
            }
            // A property-requirement read through a bounded type parameter `T: I` — via the
            // bound's witness getter slot (M5 5.2.2).
            if case .typeParam(let t) = b.type,
               let iface = s.paramBounds(t).first(where: { s.aggregatedProperties($0).contains { $0.name == field } }),
               let prop = s.aggregatedProperties(iface).first(where: { $0.name == field }) {
                return NOIRExpr(type: s.resolve(prop.type, selfAs: b.type), span: span,
                              kind: .methodCall(receiver: b, method: "\(field).get", args: []))
            }
            // A property-requirement read inside an interface default (self: interface).
            if case .named(let tn, .interface_) = b.type,
               let prop = s.aggregatedProperties(tn).first(where: { $0.name == field }) {
                return NOIRExpr(type: s.resolve(prop.type), span: span, kind: .fieldAccess(base: b, field: field))
            }
            // A computed-property read lowers to a getter accessor call (M5 A1).
            if case .named(let tn, _) = b.type, let info = s.computedProps[tn]?[field] {
                return NOIRExpr(type: info.type, span: span,
                              kind: .methodCall(receiver: b, method: "\(field).get", args: []))
            }
            // A computed-property read on an applied generic type `Box<Int>` (task 151): the getter's
            // declared type substitutes `T` to the concrete argument.
            if case .generic(let gbase, let gargs) = b.type, let info = s.computedProps[gbase]?[field] {
                return NOIRExpr(type: s.substitute(info.type, GenericInference.genericSubst(&s, gbase, gargs)), span: span,
                              kind: .methodCall(receiver: b, method: "\(field).get", args: []))
            }
            // A field read on an applied generic type `Box<Int>` (M5 5.2.3): the field is stored
            // boxed; its declared `T` substitutes to the concrete argument for the result type.
            if case .generic(let gbase, let gargs) = b.type {
                let type = GenericInference.genericMemberType(&s, gbase, gargs, field, at: span)
                return NOIRExpr(type: type, span: span, kind: .fieldAccess(base: b, field: field))
            }
            let type = fieldType(&s, of: b.type, field: field, at: span)
            return NOIRExpr(type: type, span: span, kind: .fieldAccess(base: b, field: field))

        case .implicitMember(let name, let span):
            return EnumConstruction.buildImplicitEnum(&s, name, [], expected: expected, at: span)

        case .binary(let op, let l, let r, let span):
            // `&&` and `||` are built in on Bool; every other operator is a call of an operator function when an
            // operand is a user type, and the built-in rules on two scalars.
            guard op == .and || op == .or else {
                return OperatorCalls.checkBinary(&s, op, l, r, expected: expected, at: span)
            }
            let lhs = checkExpr(&s, l, expected: expected)
            let rhs = checkExpr(&s, r, expected: expected)
            let type = TypeChecks.binaryResult(s, op, lhs, rhs, at: span)
            return NOIRExpr(type: type, span: span, kind: .binary(op, lhs, rhs))

        case .unary(let op, let operand, let span):
            // `-x` / `~x` produce the operand's type, so an expected type flows in (`let m: UInt8 =
            // ~0`); `!x` operates on Bool, so its context does not describe the operand.
            return TypeChecks.checkUnary(&s, op, operand, at: span, expected: op == .not ? nil : expected)

        case .call(let callee, let args, let span):
            return checkCall(&s, callee: callee, args: args, span: span, expected: expected)

        case .closure(let params, let ret, let body, let span):
            let ps = params.map { NOIRParam(label: $0.label, name: $0.name, type: s.resolve($0.type), span: $0.span) }
            let retTy = s.resolve(ret)
            s.pushScope()
            for p in ps { s.declare(p.name, p.type) }
            let saved = s.currentReturnType; s.currentReturnType = retTy
            let savedLoop = s.loopDepth; s.loopDepth = 0   // `break`/`continue` can't cross into a closure
            let irBody = lowerBlock(&s, body)
            s.loopDepth = savedLoop
            s.currentReturnType = saved
            s.popScope()
            let type = Type.function(params: ps.map(\.type), ret: retTy)
            return NOIRExpr(type: type, span: span, kind: .closure(params: ps, body: irBody))

        case .arrayLit(let elems, let span):
            // Element type: unify the elements' types, or take it from an `Array<T>` annotation on
            // the left (needed for an empty literal, which has nothing to infer from).
            var expectedElem: Type? = nil
            if case .array(let e)? = expected { expectedElem = e }
            // An expected element with a hole (`.error`, a type parameter generic inference has yet to bind) only
            // guides the elements; the first element's type is the element type. A known one is each element's
            // target: an `Array<any I>` boxes its elements, as a `let x: any I` does.
            let hint = expectedElem?.mentionsError == true
            let irElems = elems.map { e -> NOIRExpr in
                let v = checkExpr(&s, e, expected: expectedElem)
                return hint ? v : coerce(&s, v, to: expectedElem)
            }
            var elemTy = hint ? (irElems.first?.type ?? expectedElem) : (expectedElem ?? irElems.first?.type)
            if elemTy == nil {
                s.diags.error("cannot infer the element type of an empty array literal — add an annotation like 'Array<Int>'", at: span)
                elemTy = .error
            }
            // Every element must match the element type. One that could not be boxed to an existential element
            // type has had its error from `coerce`.
            let boxes: Bool = { switch elemTy! { case .existential, .composition: return !hint; default: return false } }()
            for ir in irElems where !boxes && ir.type != .error && ir.type != elemTy! {
                s.diags.error("array element has type '\(ir.type)', expected '\(elemTy!)'", at: ir.span)
            }
            return NOIRExpr(type: .array(elemTy!), span: span, kind: .arrayLit(elements: irElems))

        case .index(let base, let idx, let span):
            let irBase = checkExpr(&s, base)
            let irIdx = checkExpr(&s, idx, expected: .int)
            if irIdx.type != .int && irIdx.type != .error {
                s.diags.error("array index must be an 'Int', got '\(irIdx.type)'", at: irIdx.span)
            }
            guard case .array(let elem) = irBase.type else {
                if irBase.type != .error {
                    s.diags.error("cannot subscript a value of type '\(irBase.type)' — only 'Array<T>' supports '[ ]'", at: span)
                }
                return NOIRExpr(type: .error, span: span, kind: .index(base: irBase, idx: irIdx))
            }
            return NOIRExpr(type: elem, span: span, kind: .index(base: irBase, idx: irIdx))

        case .taskStart(let call, let span):
            return checkTaskStart(&s, call, span)

        case .error(let span):
            // A parser error-recovery placeholder. The driver stops before Sema when the
            // parse sink holds errors, so this is unreachable in the normal flow; type it
            // `.error` (which suppresses further diagnostics) and emit no new diagnostic.
            return NOIRExpr(type: .error, span: span, kind: .intLit(0))
        }
    }

    // A method-requirement / interface-default call: check the args, resolve the requirement's
    // parameter and return types with `Self` bound to `selfAs`, and emit the witness `.methodCall`.
    // The dispatch paths (existential / opaque / bounded type-param / interface-default /
    // inherited-default) differ only in how they find `req` and what `Self` binds to.
    static func requirementCall(_ s: inout Sema, receiver recv: NOIRExpr, _ req: InterfaceMethod,
                                method name: String, selfAs: Type, _ args: [Arg], at span: Span) -> NOIRExpr {
        let irArgs = args.map { checkExpr(&s, $0.value) }
        checkArgTypes(s, irArgs, against: req.params.map { s.resolve($0.type, selfAs: selfAs) }, at: span)
        return NOIRExpr(type: s.resolve(req.returnType, selfAs: selfAs), span: span,
                      kind: .methodCall(receiver: recv, method: name, args: irArgs))
    }

    static func checkCall(_ s: inout Sema, callee: Expr, args: [Arg], span: Span, expected: Type? = nil) -> NOIRExpr {
        // ManagedBuffer<Header, Element>.create (task 180) — a compiler-synthesized static on the stdlib
        // generic class. It is declared (so `s.lookup` finds it), hence it is handled here rather than in
        // the `lookup == nil` built-in-pointer block below.
        if case .member(let base, let method, _) = callee,
           let (tn, explicit) = s.typeNameAndArgs(base), tn == "ManagedBuffer" {
            guard let gen = explicit, gen.count == 2 else {
                s.diags.error("'ManagedBuffer' needs two type arguments, e.g. 'ManagedBuffer<Header, Element>.\(method)(...)'", at: span)
                return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            }
            // `ManagedBuffer` is a `nomu/core` package type (task 174.5.1), visible through `import core`: the
            // create result's base must carry that per-origin key (`nomu/core@ManagedBuffer`) so
            // monomorphization finds the external template and names the instantiation under the same identity.
            let mbBase = s.externalTypeKey("ManagedBuffer", at: span) ?? "ManagedBuffer"
            return ManagedBufferIntrinsics.checkStatic(&s, base: mbBase, header: gen[0], element: gen[1], method, args, span)
        }
        // `StringBase.allocHeap(count)` (task 121.1.3) — a fresh `heap` StringBase backed by a managed byte
        // buffer (a `ManagedBuffer<EmptyHeader, UInt8>`). The producer op the Nomu `concat` builds on.
        if case .member(let base, let method, _) = callee,
           let (tn, _) = s.typeNameAndArgs(base), s.lookup(tn) == nil, tn == "StringBase", method == "allocHeap" {
            guard args.count == 1 else {
                s.diags.error("StringBase.allocHeap expects one argument (the byte count)", at: span)
                return NOIRExpr(type: .stringBase, span: span, kind: .intLit(0))
            }
            let n = checkExpr(&s, args[0].value, expected: .int)
            if n.type != .int, n.type != .error {
                s.diags.error("StringBase.allocHeap expects an Int byte count, got '\(n.type)'", at: n.span)
            }
            let c = NOIRExpr(type: .void, span: span, kind: .varRef("__stringAllocHeap"))
            return NOIRExpr(type: .stringBase, span: span,
                            kind: .call(callee: c, args: [NOIRArg(label: nil, value: n)], typeArgs: []))
        }
        // `StringBase.smallConcat(a, b)` (task 121.2) — build a `small` StringBase inline from two sources, the
        // ≤ 15-byte `concat` result (concat guards the size). No allocation; the result carries the `small` tag.
        if case .member(let base, let method, _) = callee,
           let (tn, _) = s.typeNameAndArgs(base), s.lookup(tn) == nil, tn == "StringBase", method == "smallConcat" {
            guard args.count == 2 else {
                s.diags.error("StringBase.smallConcat expects two StringBase arguments", at: span)
                return NOIRExpr(type: .stringBase, span: span, kind: .intLit(0))
            }
            let a0 = checkExpr(&s, args[0].value)
            let a1 = checkExpr(&s, args[1].value)
            let c = NOIRExpr(type: .void, span: span, kind: .varRef("__stringSmallConcat"))
            return NOIRExpr(type: .stringBase, span: span,
                            kind: .call(callee: c, args: [NOIRArg(label: nil, value: a0),
                                                          NOIRArg(label: nil, value: a1)], typeArgs: []))
        }
        // Qualified enum construction: `EnumType.case(args)` or `EnumType<Args>.case(args)`. A
        // `static fun` of the same enum takes precedence over case construction for that name.
        if case .member(let base, let caseName, _) = callee,
           let (typeName, explicit) = s.typeNameAndArgs(base), s.lookup(typeName) == nil,
           let enumName = s.enumNameForConstruction(typeName, at: span),
           s.staticMethodDecl(enumName, .enum_, caseName) == nil {
            return EnumConstruction.buildEnumInit(&s, enumName, caseName, args, explicit: explicit, expected: expected, at: span)
        }
        // Pointer static constructors (task 125): `RawPtr.alloc(...)`, `Ptr<T>.alloc(...)`.
        if case .member(let base, let method, _) = callee,
           let (tn, explicit) = s.typeNameAndArgs(base), s.lookup(tn) == nil {
            if tn == "RawPtr" { return PointerIntrinsics.checkRawPtrStatic(&s, method, args, span) }
            // Runtime intrinsics (`internals/runtime-subset.md` §5): `Runtime` exists only in the runtime tier.
            if s.isRuntimeNamespace(tn, at: span) {
                return RuntimeIntrinsics.checkStatic(&s, method, args, span)
            }
            if tn == "Ptr" {
                guard let elems = explicit, elems.count == 1 else {
                    s.diags.error("'Ptr' needs one type argument, e.g. 'Ptr<Int>.\(method)(...)'", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                }
                return PointerIntrinsics.checkPtrStatic(&s, elems[0], method, args, span)
            }
        }
        // Static interface-requirement call on a bounded type parameter: `T.zero()` where `T: I` and
        // `I` declares a `static fun zero` requirement. `Self` in the requirement binds to `T`; the
        // `.staticCall` is resolved by monomorphization to the concrete conformer's static method.
        if case .member(let base, let name, _) = callee, case .ident(let tp, _) = base,
           s.genericScope.contains(tp),
           let iface = s.paramBounds(tp).first(where: { s.aggregatedMethods($0).contains { $0.name == name && $0.isStatic } }),
           let req = s.aggregatedMethods(iface).first(where: { $0.name == name && $0.isStatic }) {
            let selfT = Type.typeParam(tp)
            let irArgs = args.map { checkExpr(&s, $0.value) }
            checkArgTypes(s, irArgs, against: req.params.map { s.resolve($0.type, selfAs: selfT) }, at: span)
            let ret = s.resolve(req.returnType, selfAs: selfT)
            return NOIRExpr(type: ret, span: span, kind: .staticCall(onType: selfT, method: name, args: irArgs))
        }
        // Static method: `Type.method(args)` — a type-associated function with no receiver; the call
        // lowers to a direct call of `Type.method`. An imported type is
        // written by its bare name here, so resolve it to its per-origin identity first (task 100.4.3.5.4)
        // — the call then targets `origin@Type.method`, the producer's static free-function symbol.
        if case .member(let base, let name, _) = callee,
           let (rawTn, explicit) = s.typeNameAndArgs(base), s.lookup(rawTn) == nil,
           case let tn = s.importedTypeIdentity(rawTn, at: span),
           let k = s.kindOf(tn), let m = s.staticMethodDecl(tn, k, name) {
            // A generic type's static method: `Box<Int>.make(...)`. The signature substitutes the
            // type args, and they ride on the call so monomorphization specializes the static free
            // function per instantiation (task 151). Without explicit args (`Box.make(v: 3)`) they are
            // inferred as a generic function's are: from the value arguments, then the expected type.
            if let arity = s.genericArity(tn) {
                guard let targs = explicit else {
                    // The type's parameters and the method's own, all inferred.
                    let gens = GenericInference.genericParamsOf(&s, tn) + m.generics
                    let saved = (s.genericScope, s.genericBounds, s.whereEnv), savedCheck = s.checksSharedArgs
                    s.genericScope = Set(gens.map(\.name)); s.checksSharedArgs = false
                    for g in gens { s.genericBounds[g.name] = g.bounds.map(\.name) }
                    s.whereEnv = s.resolveWhere(m.whereClauses, reporting: false)
                    var sig = Sema.FnSig(params: m.params.map { s.resolve($0.type) }, ret: s.resolve(m.returnType), generics: gens)
                    sig.whereClauses = s.whereEnv
                    (s.genericScope, s.genericBounds, s.whereEnv) = saved; s.checksSharedArgs = savedCheck
                    return GenericInference.inferStaticCall(&s, "\(tn).\(name)", shown: "\(rawTn).\(name)", sig, args,
                                                            expected: expected, at: span)
                }
                guard targs.count == arity else {
                    s.diags.error("generic type '\(rawTn)' expects \(arity) type argument(s), got \(targs.count)", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                }
                let (paramTypes, ret, whereClauses) = GenericInference.genericMethodSig(&s, tn, targs, m)
                if !m.generics.isEmpty {
                    // The type's arguments written, the method's own inferred; the free function takes both.
                    var sig = Sema.FnSig(params: paramTypes, ret: ret, generics: m.generics)
                    sig.whereClauses = whereClauses
                    let call = GenericInference.inferStaticCall(&s, "\(tn).\(name)", shown: "\(rawTn).\(name)", sig, args,
                                                                expected: expected, at: span)
                    guard case .call(let callee, let callArgs, let own) = call.kind else { return call }
                    return NOIRExpr(type: call.type, span: span, kind: .call(callee: callee, args: callArgs, typeArgs: targs + own))
                }
                let irArgs = checkArgs(&s, args, expectedParams: paramTypes)
                checkArgTypes(s, irArgs.map(\.value), against: paramTypes, at: span)
                GenericInference.dischargeWhere(&s, whereClauses, [:], owner: "\(rawTn).\(name)", at: span)
                let calleeType = Type.function(params: paramTypes, ret: ret)
                return NOIRExpr(type: ret, span: span,
                              kind: .call(callee: irVar("\(tn).\(name)", calleeType, span), args: irArgs, typeArgs: targs))
            }
            if !m.generics.isEmpty {
                let (params, ret, whereClauses) = GenericInference.ownGenericSig(&s, m)
                var sig = Sema.FnSig(params: params, ret: ret, generics: m.generics)
                sig.whereClauses = whereClauses
                return GenericInference.inferStaticCall(&s, "\(tn).\(name)", shown: "\(rawTn).\(name)", sig, args,
                                                        expected: expected, at: span)
            }
            let paramTypes = m.params.map { s.resolve($0.type) }
            let irArgs = checkArgs(&s, args, expectedParams: paramTypes)
            checkArgTypes(s, irArgs.map(\.value), against: paramTypes, at: span)
            let ret = s.resolve(m.returnType)
            let calleeType = Type.function(params: paramTypes, ret: ret)
            return NOIRExpr(type: ret, span: span,
                          kind: .call(callee: irVar("\(tn).\(name)", calleeType, span), args: irArgs, typeArgs: []))
        }
        // Module-qualified call (task 100.2.3.2): `mod.name(args)` / `mod.Type(args)`, where `mod` is an
        // imported module qualifier in this file. Resolves `name` to its per-origin key (a type takes
        // precedence — `mod.Type(...)` is construction) and re-dispatches on the key.
        if case .member(let base, let field, _) = callee, case .ident(let q, _) = base,
           s.lookup(q) == nil, s.kindOf(q) == nil, let mods = s.fileQualifiers[span.file]?[q] {
            // Probe the kind without erroring (a type takes precedence — `mod.Type(...)` is construction),
            // then resolve to the per-origin key and re-dispatch.
            let kind: Sema.ExternalKind? = mods.contains { s.moduleTypes[$0]?.contains(field) == true } ? .type
                : (mods.contains { s.moduleFuncs[$0]?.contains(field) == true } ? .function : nil)
            guard let kind = kind else {
                s.diags.error("module '\(q)' has no member '\(field)'", at: span)
                return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            }
            switch s.resolveExternal(field, qualifier: q, kind: kind, at: span) {
            case .key(let k): return checkCall(&s, callee: .ident(k, span: span), args: args, span: span, expected: expected)
            case .error, .notExternal: return NOIRExpr(type: .error, span: span, kind: .intLit(0))
            }
        }
        // `Type.member(...)` on a user type that is not a static method: a targeted diagnostic
        // instead of falling through to "undefined name 'Type'" (the type name is not a value).
        if case .member(let base, let name, _) = callee,
           let (tn, _) = s.typeNameAndArgs(base), s.lookup(tn) == nil, s.genericArity(tn) == nil,
           let k = s.kindOf(tn), k != .enum_ {
            if s.methodDecl(tn, k, name) != nil {
                s.diags.error("'\(name)' is an instance method of '\(tn)'; call it on a value, not on the type", at: span)
            } else {
                s.diags.error("type '\(tn)' has no static method '\(name)'", at: span)
            }
            return NOIRExpr(type: .error, span: span, kind: .intLit(0))
        }
        // Leading-dot enum construction: `.case(args)` — enum inferred from context.
        if case .implicitMember(let caseName, _) = callee {
            return EnumConstruction.buildImplicitEnum(&s, caseName, args, expected: expected, at: span)
        }
        // Member call: base.member(args) — an actor send or an instance method.
        if case .member(let base, let name, _) = callee {
            let recv = checkExpr(&s, base)
            // Array<T> builtin methods (M6 stdlib). `append(x)` grows the array, so the receiver must be a mutable
            // place; it lowers to a builtin call on that place (element type from the receiver's `.array` type). A
            // method that changes the array joins `arrayMutators`.
            if case .array(let elem) = recv.type {
                switch name {
                case "append":
                    guard args.count == 1 else {
                        s.diags.error("Array.append expects 1 argument, got \(args.count)", at: span)
                        return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                    }
                    if !isMutablePlace(s, recv) {
                        s.diags.error("cannot append to an immutable array — it must be a 'var', a 'var' field or an element of one", at: span)
                    }
                    let ce = checkExpr(&s, args[0].value, expected: elem)
                    let value = coerce(&s, ce, to: elem)
                    checkAssignable(&s, value.type, to: elem, role: "argument", at: span)
                    let ac = NOIRExpr(type: .void, span: span, kind: .varRef("__arrayAppend"))
                    return NOIRExpr(type: .void, span: span, kind: .call(callee: ac,
                        args: [NOIRArg(label: nil, value: recv), NOIRArg(label: nil, value: value)], typeArgs: []))
                case "uncheckedElement":
                    return checkUncheckedElement(&s, recv, elem: elem, args, at: span)
                default:
                    // The prelude's declaration of `Array` holds the rest.
                    if let call = checkArrayMethodCall(&s, recv, elem: elem, name, args, at: span) { return call }
                    s.diags.error("value of type '\(recv.type)' has no method '\(name)'", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                }
            }
            // ManagedBuffer instance accessors (task 180): capacity / headerPtr / elementPtr and the typed
            // reference accessors storeRef / ref / storeHeaderRef / headerRef.
            // The base is the `nomu/core` per-origin key once `ManagedBuffer` is a package type (174.5.1), so
            // strip any `origin@` before matching.
            if case .generic(let base, _) = recv.type, (ExternalName.decode(base)?.name ?? base) == "ManagedBuffer" {
                return ManagedBufferIntrinsics.checkMethod(&s, recv, name, args, span)
            }
            // RawPtr instance methods (task 125): free / advanced / store / load / asPtr.
            if case .rawPtr = recv.type {
                return PointerIntrinsics.checkRawPtrMethod(&s, recv, name, args, span, expected: expected)
            }
            // Ptr<T> instance methods (task 125): load / store / advanced / asRaw. T is fixed by the
            // receiver, so load/store need no annotation (unlike RawPtr).
            if case .ptr(let elem) = recv.type {
                return PointerIntrinsics.checkPtrMethod(&s, recv, elem, name, args, span)
            }
            // String byte-layer builtins (task 121). `bytePointer()` is the internal `StringBase` byte-address
            // op the Nomu byte layer reads through (StringBase only). The surface byte layer — `byte(at:)`,
            // `eq`, `lt`, `count`, `isEmpty` — is Nomu on the `String` struct (core.nomu) written over
            // `bytePointer`/`count`, so it is resolved through ordinary struct dispatch below, not intercepted
            // here (task 121.1.4).
            if case .stringBase = recv.type, name == "bytePointer" {
                return BuiltinsSema.method("__string_bytepointer_rawptr", recv, [], span)
            }
            // A method-requirement call through `any I` / `any A & B` — dispatched via the
            // witness slot (including requirements inherited by refinement, M5 A1.5).
            if let iface = s.existentialInterfaces(recv.type).first(where: { s.aggregatedMethods($0).contains { $0.name == name } }),
               let req = s.aggregatedMethods(iface).first(where: { $0.name == name }) {
                // Covariant `Self` erases to the receiver's own existential type: `c.clone()` on
                // `any B` yields `any B` (M5 5.6). Params are `Self`-free here (a contravariant
                // `Self` would have made the interface non-existential-legal).
                return requirementCall(&s, receiver: recv, req, method: name, selfAs: recv.type, args, at: span)
            }
            // A method-requirement call through `some I` — statically dispatched to the hidden
            // underlying (M5 A3). `Self` binds to the underlying concrete type (chosen: the
            // caller gets the concrete type back), falling back to the opaque type itself if the
            // underlying isn't resolved yet (a forward reference to a later-declared producer).
            if case .opaque(let ifaces, let owner) = recv.type,
               let iface = ifaces.first(where: { s.aggregatedMethods($0).contains { $0.name == name } }),
               let req = s.aggregatedMethods(iface).first(where: { $0.name == name }) {
                let selfBind = s.opaqueUnderlyings[owner] ?? recv.type
                return requirementCall(&s, receiver: recv, req, method: name, selfAs: selfBind, args, at: span)
            }
            // A requirement call through a bounded type parameter `T: I` — dispatched via the
            // witness passed for that bound (M5 5.2.2). `Self` binds to `T`.
            if case .typeParam(let t) = recv.type,
               let iface = s.paramBounds(t).first(where: { s.aggregatedMethods($0).contains { $0.name == name } }),
               let req = s.aggregatedMethods(iface).first(where: { $0.name == name }) {
                return requirementCall(&s, receiver: recv, req, method: name, selfAs: recv.type, args, at: span)
            }
            // Through a projection (`S.Iter`, task 118): the bounds its associated type declares. `Self` binds to the
            // projection, so the requirement's own associated types project from it again (`S.Iter.Element`).
            if case .projection = recv.type,
               let iface = AssociatedTypes.bounds(s, of: recv.type).first(where: { s.aggregatedMethods($0).contains { $0.name == name } }),
               let req = s.aggregatedMethods(iface).first(where: { $0.name == name }) {
                return requirementCall(&s, receiver: recv, req, method: name, selfAs: recv.type, args, at: span)
            }
            // Instance method on an applied generic type `Box<Int>` (task 151): resolve the method on
            // the template and substitute the instantiation's type args into its signature. The
            // `.methodCall` rides through, and monomorphization specializes the body per instantiation.
            if case .generic(let gbase, let gargs) = recv.type,
               let gkind = s.kindOf(gbase),
               let method = s.methodDecl(gbase, gkind, name) {
                let (paramTypes, ret, whereClauses) = GenericInference.genericMethodSig(&s, gbase, gargs, method)
                if gkind != .class_ {
                    s.methodCallSites.append(Sema.CallSite(callee: "\(gbase).\(name)",
                                                    receiverMutable: isMutablePlace(s, recv), span: span))
                }
                if !method.generics.isEmpty {
                    return GenericInference.genericMethodCall(&s, recv, method, params: paramTypes, ret: ret,
                                                              whereClauses: whereClauses, args, expected: expected, at: span)
                }
                let irArgs = args.map { checkExpr(&s, $0.value) }
                checkArgTypes(s, irArgs, against: paramTypes, at: span)
                // Only where the receiver is concrete: inside the type's own generic body its clause is assumed.
                if !recv.type.mentionsTypeParameter {
                    GenericInference.dischargeWhere(&s, whereClauses, [:], owner: name, at: span)
                }
                return NOIRExpr(type: ret, span: span, kind: .methodCall(receiver: recv, method: name, args: irArgs))
            }
            // A default requirement an applied generic type inherits, synthesized on its template.
            if case .generic(let gbase, _) = recv.type,
               let req = (s.inheritedDefaults[gbase] ?? []).first(where: { $0.name == name }) {
                return requirementCall(&s, receiver: recv, req, method: name, selfAs: recv.type, args, at: span)
            }
            if case .named(let typeName, let kind) = recv.type {
                // Actor send: base.handler(args).
                if kind == .actor_, let handler = s.actors[typeName]?.handlers.first(where: { $0.name == name }) {
                    let irArgs = args.map { checkExpr(&s, $0.value) }
                    checkArgTypes(s, irArgs, against: handler.params.map { s.resolve($0.type) }, at: span)
                    // A message crosses a task boundary to the actor's fiber, so its arguments must be shareable.
                    for e in irArgs where e.type != .error && !s.isShareable(e.type) {
                        s.diags.error("type '\(e.type)' is not shareable, so it cannot be passed to actor handler '\(name)'", at: span)
                    }
                    return NOIRExpr(type: s.resolve(handler.returnType), span: span,
                                  kind: .methodCall(receiver: recv, method: name, args: irArgs))
                }
                // Requirement call inside an interface default (self: interface). `Self` in the
                // requirement binds to the receiver's type (M5 A2).
                if kind == .interface_, let req = s.interfaceMethod(typeName, name) {
                    return requirementCall(&s, receiver: recv, req, method: name, selfAs: recv.type, args, at: span)
                }
                // Instance method on a struct/enum/class value.
                if let method = s.methodDecl(typeName, kind, name) {
                    // Value types (struct/enum) get the mutating-receiver check; classes are
                    // reference types, so a mutating method is callable on any binding.
                    if kind != .class_ {
                        s.methodCallSites.append(Sema.CallSite(callee: "\(typeName).\(name)",
                                                        receiverMutable: isMutablePlace(s, recv), span: span))
                    }
                    if !method.generics.isEmpty {
                        let (params, ret, whereClauses) = GenericInference.ownGenericSig(&s, method)
                        return GenericInference.genericMethodCall(&s, recv, method, params: params, ret: ret,
                                                                  whereClauses: whereClauses, args, expected: expected, at: span)
                    }
                    let irArgs = args.map { checkExpr(&s, $0.value) }
                    checkArgTypes(s, irArgs, against: method.params.map { s.resolve($0.type) }, at: span)
                    return NOIRExpr(type: s.resolve(method.returnType), span: span,
                                  kind: .methodCall(receiver: recv, method: name, args: irArgs))
                }
                // A default requirement this type inherits (synthesized as a concrete method).
                // `Self` in the requirement binds to the concrete receiver type (M5 A2).
                if let req = (s.inheritedDefaults[typeName] ?? []).first(where: { $0.name == name }) {
                    return requirementCall(&s, receiver: recv, req, method: name, selfAs: recv.type, args, at: span)
                }
            }
            if recv.type != .error {
                s.diags.error("value of type '\(recv.type)' has no method '\(name)'", at: span)
            }
            return NOIRExpr(type: .error, span: span, kind: .methodCall(receiver: recv, method: name,
                                                                       args: args.map { checkExpr(&s, $0.value) }))
        }

        if case .ident(let name, _) = callee {
            // print — accepts zero or one arg of any printable type.
            if name == "print" {
                // A `String` arg is unwrapped to its `StringBase` so the `print` builtin's string path reads
                // the 16-byte value directly (task 121); other printable types pass through.
                let irArgs = args.map { NOIRArg(label: $0.label, value: asStringBase(&s, checkExpr(&s, $0.value))) }
                return NOIRExpr(type: .void, span: span, kind: .call(callee: irVar(name, .void, span), args: irArgs, typeArgs: []))
            }

            // putByte(b: UInt8) — write one raw byte to stdout (libc-buffered, flushed at exit).
            // The low-level output primitive a string type builds its printing on.
            if name == "putByte" {
                guard args.count == 1 else {
                    s.diags.error("putByte expects one argument (a UInt8)", at: span)
                    return NOIRExpr(type: .void, span: span, kind: .intLit(0))
                }
                let a = checkExpr(&s, args[0].value, expected: .uint8)
                if a.type != .uint8, a.type != .error {
                    s.diags.error("putByte expects a UInt8, got '\(a.type)'", at: a.span)
                }
                return NOIRExpr(type: .void, span: span, kind: .call(callee: irVar(name, .void, span), args: [NOIRArg(label: nil, value: a)], typeArgs: []))
            }

            if name == "time_monotonic" {
                return NOIRExpr(type: .int, span: span, kind: .call(callee: irVar("__void_timemonotonic_int", .int, span), args: [], typeArgs:[]))
            }
            // readLine() — one line from stdin, without its newline (empty at end of input). The runtime returns
            // a raw `StringBase`; it is wrapped into the surface `String` like a literal.
            if name == "readLine" {
                if !args.isEmpty {
                    s.diags.error("readLine takes no arguments", at: span)
                }
                let raw = NOIRExpr(type: .stringBase, span: span,
                                   kind: .call(callee: irVar(name, .stringBase, span), args: [], typeArgs: []))
                return wrapString(&s, raw)
            }
            // addrOf(obj) — the raw address of a heap (reference-type) object as a RawPtr (task 150 rung 2).
            // A GC-internal seed for the mark-verify tracer: it hands the Nomu tracer a root to walk from.
            // Valid only on a non-moving heap (rung 2 NoGC); a moving collector would invalidate the alias.
            if name == "addrOf" {
                guard args.count == 1 else {
                    s.diags.error("addrOf expects one argument (a heap object)", at: span)
                    return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                }
                let a = checkExpr(&s, args[0].value)
                if a.type != .error, !s.isReferenceType(a.type) {
                    s.diags.error("addrOf expects a heap (reference-type) object, got '\(a.type)'", at: span)
                }
                return s.ptrIntrinsic("__gcObjAddr", .rawPtr, [a], span)
            }
            // A bare name that is not a same-module type/function may be imported (task 100.2.3.2):
            // rewrite it to its per-origin identity so the construction/call below resolves the right
            // module's symbol (and reports a not-imported / ambiguous / no-such-member error otherwise).
            var name = name
            if s.kindOf(name) == nil, s.funcs[name] == nil, s.genericArity(name) == nil {
                switch s.externalKeyForBare(name, at: span) {
                case .key(let k): name = k
                case .error: return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                case .notExternal: break
                }
            }
            // Construction of a generic type — infer the type arguments from the fields (M5 5.2.3).
            if s.genericArity(name) != nil {
                if let (vis, file) = s.typeVisibility(name) { s.checkVisible(name, vis, declaredIn: file, at: span) }
                return GenericInference.checkGenericConstruct(&s, name, args, expected: expected, at: span)
            }
            // Construction: TypeName(...) for struct/class/actor. Thread each field's declared type
            // in as the expected type of its argument (matched by label, else by position), so a
            // literal adopts a `UInt8`/`Double` field and a real mismatch is a clean diagnostic.
            if let k = s.kindOf(name), k != .enum_ {
                if let (vis, file) = s.typeVisibility(name) { s.checkVisible(name, vis, declaredIn: file, at: span) }
                let fields = s.constructorFields(name)
                let irArgs = args.enumerated().map { (i, a) -> NOIRArg in
                    let exp: Type? = fields.flatMap { fs in
                        a.label.flatMap { l in fs.first { $0.label == l }?.type } ?? (i < fs.count ? fs[i].type : nil)
                    }
                    let v = checkExpr(&s, a.value, expected: exp)
                    if let exp, v.type != exp, v.type != .error, exp != .error {
                        s.diags.error("argument of type '\(v.type)' does not match expected '\(exp)'", at: v.span)
                    }
                    return NOIRArg(label: a.label, value: v)
                }
                // An actor's fields are its handlers' state, used on the actor's fiber, so what fills them must be
                // shareable, as a message's arguments are.
                if k == .actor_ {
                    for a in irArgs where a.value.type != .error && !s.isShareable(a.value.type) {
                        s.diags.error("type '\(a.value.type)' is not shareable, so it cannot be passed to actor '\(name)'", at: span)
                    }
                }
                return NOIRExpr(type: .named(name, k), span: span, kind: .construct(typeName: name, args: irArgs))
            }
            // Named function / non-print builtin.
            if let sig = s.funcs[name] {
                s.checkVisible(name, sig.visibility, declaredIn: sig.declFile, at: span)
                if !sig.generics.isEmpty {
                    let irArgs = GenericInference.checkGenericCallArgs(&s, sig, args, expected: expected, at: span)
                    return GenericInference.checkGenericCall(&s, name, sig, irArgs, at: span, expected: expected)
                }
                let irArgs = checkArgs(&s, args, expectedParams: sig.params)
                checkArgTypes(s, irArgs.map(\.value), against: sig.params, at: span)
                let calleeType = Type.function(params: sig.params, ret: sig.ret)
                return NOIRExpr(type: sig.ret, span: span, kind: .call(callee: irVar(name, calleeType, span), args: irArgs, typeArgs: []))
            }
        }

        // Generic construction with explicit type arguments: `Box<Int>(value: 3)`.
        if case .genericIdent(let written, let refs, _) = callee {
            let explicit = refs.map { s.resolve($0) }
            var name = written
            if s.kindOf(name) == nil, s.funcs[name] == nil, s.genericArity(name) == nil {
                switch s.externalKeyForBare(name, at: span) {
                case .key(let k): name = k
                case .error: return NOIRExpr(type: .error, span: span, kind: .intLit(0))
                case .notExternal: break
                }
            }
            if GenericInference.genericTypeShape(&s, name) != nil {
                return GenericInference.checkGenericConstruct(&s, name, args, explicit: explicit, expected: expected, at: span)
            }
            if s.enums[name] != nil {
                s.diags.error("generic enum '\(name)' is constructed through a case, e.g. '\(name)<...>.case(...)'", at: span)
                return NOIRExpr(type: .error, span: span, kind: .construct(typeName: name, args: []))
            }
            s.diags.error("'\(name)' is not a generic type; explicit type arguments are not allowed here", at: span)
            return NOIRExpr(type: .error, span: span, kind: .construct(typeName: name, args: []))
        }

        // Fallback: type the callee; call it if it is a function value.
        let c = checkExpr(&s, callee)
        let irArgs = args.map { NOIRArg(label: $0.label, value: checkExpr(&s, $0.value)) }
        if case .function(_, let ret) = c.type {
            return NOIRExpr(type: ret, span: span, kind: .call(callee: c, args: irArgs, typeArgs: []))
        }
        if c.type != .error {
            s.diags.error("value of type '\(c.type)' is not callable", at: span)
        }
        return NOIRExpr(type: .error, span: span, kind: .call(callee: c, args: irArgs, typeArgs: []))
    }

    // MARK: - Type checks

    // Assigning to a `let` field is rejected (M4.10 field-level immutability). Bare
    // field writes inside methods are already caught by the AST Typechecker (self is
    // read-only); this covers `value.field = …` targets on struct/class values.
    static func rejectLetFieldTarget(_ s: borrowing Sema, _ target: NOIRExpr) {
        // A global is a `let`: neither it nor a field of it can be assigned.
        var root = target
        while case .fieldAccess(let base, _) = root.kind { root = base }
        if case .globalRef(let name) = root.kind {
            s.diags.error("cannot assign to global '\(name)' (a global is a 'let')", at: target.span)
            return
        }
        guard case .fieldAccess(let base, let field) = target.kind else { return }
        let typeName: String
        switch base.type {
        case .named(let n, .struct_), .named(let n, .class_): typeName = n   // concrete value/reference
        case .generic(let n, _):                              typeName = n   // an applied generic type (5.2.3)
        default:                                              return
        }
        let fields = s.structs[typeName]?.fields ?? s.classes[typeName]?.fields ?? []
        if let f = fields.first(where: { $0.name == field }), !f.isMutable {
            s.diags.error("cannot assign to 'let' field '\(field)'", at: target.span)
        }
    }

    static func fieldType(_ s: inout Sema, of type: Type, field: String, at span: Span) -> Type {
        // A field on an applied generic type `Box<Int>` — substitute the arguments (M5 5.2.3).
        if case .generic(let base, let args) = type {
            return GenericInference.genericMemberType(&s, base, args, field, at: span)
        }
        guard case .named(let name, let kind) = type else {
            if type != .error { s.diags.error("value of type '\(type)' has no field '\(field)'", at: span) }
            return .error
        }
        let fields: [VarField]
        switch kind {
        case .struct_: fields = s.structs[name]?.fields ?? []
        case .class_:  fields = s.classes[name]?.fields ?? []
        case .actor_:  fields = s.actors[name]?.fields.map { VarField(name: $0.name, type: $0.type, isMutable: true, span: $0.span) } ?? []
        case .enum_, .interface_:   fields = []
        }
        if let f = fields.first(where: { $0.name == field }) { return s.resolve(f.type) }
        s.diags.error("type '\(name)' has no field '\(field)'", at: span)
        return .error
    }

    static func checkArgTypes(_ s: borrowing Sema, _ args: [NOIRExpr], against params: [Type], at span: Span) {
        if args.count != params.count {
            s.diags.error("expected \(params.count) argument(s), got \(args.count)", at: span)
            return
        }
        for (a, p) in zip(args, params) where a.type != p && a.type != .error && p != .error {
            s.diags.error("argument of type '\(a.type)' does not match expected '\(p)'", at: a.span)
        }
    }

    // Check call args, threading a per-position expected type inward (for leading-dot
    // enum inference); `expectedParams` is nil where the slots aren't known.
    static func checkArgs(_ s: inout Sema, _ args: [Arg], expectedParams: [Type]?) -> [NOIRArg] {
        var out: [NOIRArg] = []
        for (i, a) in args.enumerated() {
            let exp = expectedParams.flatMap { i < $0.count ? $0[i] : nil }
            let ce = checkExpr(&s, a.value, expected: exp)
            out.append(NOIRArg(label: a.label, value: coerce(&s, ce, to: exp)))
        }
        return out
    }

    static func irVar(_ name: String, _ type: Type, _ span: Span) -> NOIRExpr {
        NOIRExpr(type: type, span: span, kind: .varRef(name))
    }

    // Whether a mutation can write back into `e` (an array mutation, or a mutating method's receiver): a `var` local, a
    // `var` field of `self` by its bare name, a `var` field of a class (through any binding) or of a mutable value, or
    // an element of a mutable array. `self` counts: a value type's method that mutates through it is inferred
    // mutating.
    static func isMutablePlace(_ s: borrowing Sema, _ e: NOIRExpr) -> Bool {
        switch e.kind {
        case .varRef(let name):
            return (name == "self" && !s.immutableSelf) || s.lookupMutablePlace(name)
        case .fieldAccess(let base, let field):
            let typeName: String
            switch base.type {
            case .named(let n, _), .generic(let n, _): typeName = n
            default: return false
            }
            if let c = s.classes[typeName] { return c.fields.first { $0.name == field }?.isMutable ?? false }
            if s.actors[typeName] != nil { return true }
            guard let f = s.structs[typeName]?.fields.first(where: { $0.name == field }), f.isMutable else { return false }
            return isMutablePlace(s, base)
        case .index(let base, _):
            return isMutablePlace(s, base)
        default:
            return false
        }
    }

    // MARK: - Declarations

    static func lowerDecl(_ s: inout Sema, _ decl: TopDecl) -> NOIRDecl {
        switch decl {
        case .structDecl(let sd):
            let fields = sd.fields.map { lowerField(s, $0) }
            var methods = lowerMethods(&s, sd.methods, selfType: .named(sd.name, .struct_), fields: fields)
            methods += lowerAccessors(&s, sd.properties, selfType: .named(sd.name, .struct_), fields: fields)
            methods += InterfaceModel.lowerInheritedDefaults(&s, sd.name, selfType: .named(sd.name, .struct_), fields: fields)
            lowerStaticMethods(&s, sd.methods, typeName: sd.name)
            InterfaceModel.lowerInheritedStaticDefaults(&s, sd.name, selfType: .named(sd.name, .struct_))
            return .structDecl(NOIRStruct(name: sd.name, fields: fields, methods: methods, span: sd.span))
        case .enumDecl(let e):
            let cases = e.cases.map { NOIREnumCase(name: $0.name, fields: $0.fields.map { lowerField(s, $0) }, span: $0.span) }
            var methods = lowerMethods(&s, e.methods, selfType: .named(e.name, .enum_), fields: [])
            methods += lowerAccessors(&s, e.properties, selfType: .named(e.name, .enum_), fields: [])
            methods += InterfaceModel.lowerInheritedDefaults(&s, e.name, selfType: .named(e.name, .enum_), fields: [])
            lowerStaticMethods(&s, e.methods, typeName: e.name)
            InterfaceModel.lowerInheritedStaticDefaults(&s, e.name, selfType: .named(e.name, .enum_))
            return .enumDecl(NOIREnum(name: e.name, cases: cases, methods: methods, span: e.span))
        case .classDecl(let c):
            let fields = c.fields.map { lowerField(s, $0) }
            var methods = lowerMethods(&s, c.methods, selfType: .named(c.name, .class_), fields: fields)
            methods += lowerAccessors(&s, c.properties, selfType: .named(c.name, .class_), fields: fields)
            methods += InterfaceModel.lowerInheritedDefaults(&s, c.name, selfType: .named(c.name, .class_), fields: fields)
            lowerStaticMethods(&s, c.methods, typeName: c.name)
            InterfaceModel.lowerInheritedStaticDefaults(&s, c.name, selfType: .named(c.name, .class_))
            return .classDecl(NOIRClass(name: c.name, fields: fields, methods: methods, span: c.span))
        case .actorDecl(let a):
            return .actorDecl(lowerActor(&s, a))
        case .funcDecl(let f):
            return .funcDecl(lowerFunc(&s, f))
        case .globalDecl(let g):
            return .globalDecl(lowerGlobal(&s, g.name))
        case .interfaceDecl:
            preconditionFailure("interfaces are validated in check(), not lowered (M5 A1)")
        case .extensionDecl:
            preconditionFailure("extensions must be merged before Sema (M4.12)")
        }
    }

    // MARK: - Globals

    // Check a global's declaration and initializer, once (`modules.md` §Initialization & entry point). An
    // initializer is an expression with no enclosing function, checked in a scope of its own. A read of a
    // global not yet checked checks it first, so initializers may name globals in any order; reading itself
    // (directly or through another global) is an error.
    @discardableResult
    static func lowerGlobal(_ s: inout Sema, _ name: String) -> NOIRGlobal {
        if let done = s.loweredGlobals[name] { return done }
        let g = s.globalDecls[name]!
        guard !s.globalsInProgress.contains(name) else {
            s.diags.error("global '\(name)' depends on its own value", at: g.span)
            return NOIRGlobal(name: name, type: .error, value: NOIRExpr(type: .error, span: g.span, kind: .intLit(0)),
                              isConstant: false, span: g.span)
        }
        s.globalsInProgress.insert(name)
        if g.isMutable {
            s.diags.error("top-level 'var' is not allowed: a global is a 'let'", at: g.span)
        }
        if g.visibility >= .package {
            s.diags.error("a global is 'private' or 'internal'; '\(g.visibility)' is not allowed", at: g.span)
        }
        s.pushScope()
        let annotated = g.type.map { s.resolve($0) }
        let savedSite = s.staticStorageSite
        if case .call(_, _, let span) = g.value { s.staticStorageSite = span } else { s.staticStorageSite = nil }
        let ce = checkExpr(&s, g.value, expected: annotated)
        s.staticStorageSite = savedSite
        let value = coerce(&s, ce, to: annotated)
        checkAssignable(&s, value.type, to: annotated, role: "bind", at: g.span)
        s.popScope()
        let type = annotated ?? value.type
        if type != .error, !globalTypeAllowed(&s, type, seen: []) {
            s.diags.error("a global holds an immutable value with no reference; '\(type)' is not one", at: g.type?.span ?? g.span)
        }
        // Fold: a constant initializer has every constant global it reads substituted in, so its value is a
        // closed expression codegen turns into static data.
        let constant = isConstantInit(s, value)
        let folded = constant ? substitutingConstants(s, value) : value
        if type != .error, !constant, mentionsString(s, type) {
            s.diags.error("a global holding a 'String' must be a literal; a 'String' computed at startup is not supported yet", at: g.span)
        }
        s.globalsInProgress.remove(name)
        let out = NOIRGlobal(name: name, type: type, value: folded, isConstant: constant, span: g.span)
        s.loweredGlobals[name] = out
        return out
    }

    // Whether a global's initializer folds at compile time: literals, arithmetic and comparisons on them, a
    // struct value or a payload-free enum case built from them, `RawPtr.null`, `Runtime.staticStorage`, and
    // reads of constant globals.
    // `&&` / `||` lower to branches, so they make an initializer a startup one.
    static func isConstantInit(_ s: borrowing Sema, _ e: NOIRExpr) -> Bool {
        switch e.kind {
        case .intLit, .doubleLit, .boolLit, .stringLit:
            return true
        case .binary(let op, let l, let r):
            return op != .and && op != .or && isConstantInit(s, l) && isConstantInit(s, r)
        case .construct(_, let args):
            guard case .named(_, .struct_) = e.type else { return false }
            return args.allSatisfy { isConstantInit(s, $0.value) }
        case .enumInit(_, _, let args):
            return args.isEmpty
        case .globalRef(let n):
            return s.loweredGlobals[n]?.isConstant ?? false
        case .call(let callee, let args, _):
            if isStaticStorage(callee) { return true }
            if case .varRef("__ptrNull") = callee.kind, args.isEmpty { return true }
            return false
        default:
            return false
        }
    }

    private static func isStaticStorage(_ callee: NOIRExpr) -> Bool {
        if case .varRef("__staticStorage") = callee.kind { return true }
        return false
    }

    // A constant initializer with each constant global it reads replaced by that global's (already folded)
    // value. Only the kinds `isConstantInit` admits occur.
    static func substitutingConstants(_ s: borrowing Sema, _ e: NOIRExpr) -> NOIRExpr {
        func sub(_ x: NOIRExpr) -> NOIRExpr { substitutingConstants(s, x) }
        switch e.kind {
        case .globalRef(let n):
            // A static-storage global stays a read: substituting its initializer would reserve a second block.
            guard let g = s.loweredGlobals[n] else { return e }
            if case .call(let callee, _, _) = g.value.kind, isStaticStorage(callee) { return e }
            return NOIRExpr(type: e.type, span: e.span, kind: g.value.kind)
        case .binary(let op, let l, let r):
            return NOIRExpr(type: e.type, span: e.span, kind: .binary(op, sub(l), sub(r)))
        case .construct(let t, let args):
            return NOIRExpr(type: e.type, span: e.span,
                            kind: .construct(typeName: t, args: args.map { NOIRArg(label: $0.label, value: sub($0.value)) }))
        default:
            return e
        }
    }

    // Whether a global's type holds a `String` anywhere (directly or in a struct or enum field).
    static func mentionsString(_ s: borrowing Sema, _ t: Type, seen: Set<String> = []) -> Bool {
        switch t {
        case .stringBase:
            return true
        case .named(let n, .struct_):
            guard !seen.contains(n), let d = s.structs[n] else { return false }
            return d.fields.contains { mentionsString(s, s.resolve($0.type), seen: seen.union([n])) }
        case .named(let n, .enum_):
            guard !seen.contains(n), let d = s.enums[n] else { return false }
            return d.cases.flatMap(\.fields).contains { mentionsString(s, s.resolve($0.type), seen: seen.union([n])) }
        default:
            return false
        }
    }

    // A global's type: an immutable value holding no GC-managed reference — numbers, `Bool`, `String`, and
    // non-generic structs and enums built only from those — or, in the runtime tier, `RawPtr`. Classes,
    // actors, arrays, closures and existentials are rejected (`internals/c-types.md` §3; task 224 open
    // question 1 for actor references).
    static func globalTypeAllowed(_ s: inout Sema, _ t: Type, seen: Set<String>) -> Bool {
        switch t {
        case .int, .uint8, .uint64, .double, .bool, .stringBase:
            return true
        case .rawPtr:
            return s.runtimeTier
        case .named(let n, .struct_):
            if seen.contains(n) { return true }
            guard let d = s.structs[n], d.generics.isEmpty else { return false }
            let fieldTypes = d.fields.map { s.resolve($0.type) }
            return fieldTypes.allSatisfy { globalTypeAllowed(&s, $0, seen: seen.union([n])) }
        case .named(let n, .enum_):
            if seen.contains(n) { return true }
            guard let d = s.enums[n], d.generics.isEmpty else { return false }
            let fieldTypes = d.cases.flatMap(\.fields).map { s.resolve($0.type) }
            return fieldTypes.allSatisfy { globalTypeAllowed(&s, $0, seen: seen.union([n])) }
        default:
            return false
        }
    }

    // MARK: - Generic decls (M5 5.2.1)

    // A generic bound must name an interface. A `Self`-mentioning (constraint-only) bound is now
    // allowed: monomorphization (M5 5.4) specializes `<T: I>` to a concrete `T` where `-> Self` is
    // a direct call — no Self-witness needed — so the 5.2.2 deferral is lifted (M5 5.6).
    static func validateBounds(_ s: borrowing Sema, _ generics: [GenericParam]) {
        for g in generics {
            for b in g.bounds where s.interfaces[b.name] == nil {
                s.diags.error("'\(b.name)' is not an interface — a generic bound must name an interface", at: b.span)
            }
        }
    }

    // Lower a generic type to one uniform IR shape (M5 5.2.3): its type parameters are in
    // scope while resolving fields (so a `T` field becomes `.typeParam("T")`), the bounds are
    // recorded, and the generic params ride onto the IR decl for codegen. Instance methods /
    // computed properties on a generic type are deferred — rejected with a clear message.
    static func lowerGenericDecl(_ s: inout Sema, _ decl: TopDecl) -> NOIRDecl {
        let generics: [GenericParam]
        let clauses: [WhereClause]
        switch decl {
        case .structDecl(let sd): generics = sd.generics; clauses = sd.whereClauses
        case .enumDecl(let e):   generics = e.generics; clauses = e.whereClauses
        case .classDecl(let c):  generics = c.generics; clauses = c.whereClauses
        default: preconditionFailure("lowerGenericDecl on a non-generic-capable decl")
        }
        let savedScope = s.genericScope; let savedBounds = s.genericBounds, savedShared = s.sharedParams, savedWhere = s.whereEnv
        s.genericScope = Set(generics.map(\.name))
        for g in generics { s.genericBounds[g.name] = g.bounds.map(\.name) }
        s.sharedParams = Set(generics.filter(\.isShared).map(\.name))
        // Its `where` clause holds in its members (task 118); reported here, once.
        s.whereEnv = Sema.WhereEnv()
        s.whereEnv = s.resolveWhere(clauses, reporting: true)
        defer { s.genericScope = savedScope; s.genericBounds = savedBounds; s.sharedParams = savedShared; s.whereEnv = savedWhere }
        validateBounds(s, generics)
        let irGenerics = generics.map { NOIRGenericParam(name: $0.name, bounds: $0.bounds.map(\.name), isShared: $0.isShared) }
        switch decl {
        case .structDecl(let sd):
            // Instance methods on a generic struct (task 151, slice 1). `self` is the applied generic
            // type `S<T…>`; fields and signatures resolve with the type's params in scope (set above),
            // so a `T` becomes `.typeParam`. Monomorphization specializes each method per instantiation.
            let selfT = Type.generic(base: sd.name, args: generics.map { .typeParam($0.name) })
            let fields = sd.fields.map { lowerField(s, $0) }
            let methods = lowerMethods(&s, sd.methods, selfType: selfT, fields: fields)
                        + lowerAccessors(&s, sd.properties, selfType: selfT, fields: fields)
                        + InterfaceModel.lowerInheritedDefaults(&s, sd.name, selfType: selfT, fields: fields)
            lowerStaticMethods(&s, sd.methods, typeName: sd.name, generics: irGenerics)
            InterfaceModel.lowerInheritedStaticDefaults(&s, sd.name, selfType: selfT, generics: irGenerics)
            return .structDecl(NOIRStruct(name: sd.name, generics: irGenerics,
                                        fields: fields, methods: methods, span: sd.span))
        case .classDecl(let c):
            let selfT = Type.generic(base: c.name, args: generics.map { .typeParam($0.name) })
            let fields = c.fields.map { lowerField(s, $0) }
            let methods = lowerMethods(&s, c.methods, selfType: selfT, fields: fields)
                        + lowerAccessors(&s, c.properties, selfType: selfT, fields: fields)
                        + InterfaceModel.lowerInheritedDefaults(&s, c.name, selfType: selfT, fields: fields)
            lowerStaticMethods(&s, c.methods, typeName: c.name, generics: irGenerics)
            InterfaceModel.lowerInheritedStaticDefaults(&s, c.name, selfType: selfT, generics: irGenerics)
            return .classDecl(NOIRClass(name: c.name, generics: irGenerics,
                                      fields: fields, methods: methods, span: c.span))
        case .enumDecl(let e):
            let selfT = Type.generic(base: e.name, args: generics.map { .typeParam($0.name) })
            let cases = e.cases.map { NOIREnumCase(name: $0.name, fields: $0.fields.map { lowerField(s, $0) }, span: $0.span) }
            let methods = lowerMethods(&s, e.methods, selfType: selfT, fields: [])
                        + lowerAccessors(&s, e.properties, selfType: selfT, fields: [])
                        + InterfaceModel.lowerInheritedDefaults(&s, e.name, selfType: selfT, fields: [])
            lowerStaticMethods(&s, e.methods, typeName: e.name, generics: irGenerics)
            InterfaceModel.lowerInheritedStaticDefaults(&s, e.name, selfType: selfT, generics: irGenerics)
            return .enumDecl(NOIREnum(name: e.name, generics: irGenerics, cases: cases, methods: methods, span: e.span))
        default: preconditionFailure("unreachable")
        }
    }

    static func rejectGenericMembers(_ s: inout Sema, _ methods: [FuncDecl], _ properties: [ComputedProperty], at span: Span) {
        if !methods.isEmpty || !properties.isEmpty {
            s.diags.error("methods and computed properties on a generic type aren't supported yet (M5 5.2.3)", at: span)
        }
    }

    // MARK: - Members

    static func lowerField(_ s: borrowing Sema, _ f: VarField) -> NOIRField {
        NOIRField(name: f.name, type: s.resolve(f.type), isMutable: f.isMutable, span: f.span)
    }

    // Lower each `fun` member with `self` (immutable) and the receiver's fields
    // declared by bare name, mirroring how actor handlers see their fields (T3).
    // Lower a body in its own scope: `self` (when present), the type's fields, and the params are
    // declared, and `currentReturnType` is set for the duration. The shared skeleton behind method,
    // static-method, accessor, free-function, and actor-handler lowering.
    static func withMethodScope(_ s: inout Sema, selfType: Type?, fields: [NOIRField],
                                params: [NOIRParam], returnType: Type, _ block: Block) -> [NOIRStmt] {
        s.pushScope()
        if let selfType { s.declare("self", selfType) }
        for f in fields { s.declareField(f.name, f.type, isMutable: f.isMutable) }
        for p in params { s.declare(p.name, p.type) }
        let saved = s.currentReturnType; s.currentReturnType = returnType
        let body = lowerBlock(&s, block)
        s.currentReturnType = saved
        s.popScope()
        return body
    }

    static func lowerMethods(_ s: inout Sema, _ methods: [FuncDecl], selfType: Type, fields: [NOIRField]) -> [NOIRFunc] {
        var out: [NOIRFunc] = []
        let ownerType: String? = {
            switch selfType {
            case .named(let n, _), .generic(let n, _): return n
            default:                                   return nil
            }
        }()
        for m in methods where !m.isStatic {
            let saved = (s.genericScope, s.genericBounds, s.sharedParams, s.whereEnv)
            defer { (s.genericScope, s.genericBounds, s.sharedParams, s.whereEnv) = saved }
            let typeParams = s.genericScope
            let own = enterMethodGenerics(&s, m)
            let methodWhere = s.resolveWhere(m.whereClauses, reporting: true)
            s.whereEnv = s.whereEnv.merged(methodWhere)
            let params = m.params.map { NOIRParam(label: $0.label, name: $0.name, type: s.resolve($0.type), span: $0.span) }
            // A `some I` method return keys its opaque identity by "m:Type.method" — the same
            // key the call site uses when it resolves the method's return type (M5 A3).
            let ret = s.resolve(m.returnType, opaqueOwner: ownerType.map { "m:\($0).\(m.name)" })
            let body = withMethodScope(&s, selfType: selfType, fields: fields, params: params, returnType: ret, m.body)
            out.append(NOIRFunc(name: m.name, generics: own, params: params, returnType: ret, body: body, isMutating: false,
                                span: m.span, condition: condition(methodWhere, on: typeParams)))
        }
        return out
    }

    // The interfaces a method's `where` clause requires of type parameters among `params`, a conditional conformance's
    // condition (task 118.4.3); nil when it requires none.
    static func condition(_ env: Sema.WhereEnv, on params: Set<String>) -> [String: [String]]? {
        var out: [String: [String]] = [:]
        for b in env.bounds {
            if case .typeParam(let n) = b.type, params.contains(n) { out[n, default: []] += b.interfaces }
        }
        return out.isEmpty ? nil : out
    }

    // A method's own type parameters (`fun map<U>`), in scope after its type's for its signature and body, with their
    // bounds. One named like a type parameter in scope already shadows it, an error (Swift 6's rule).
    static func enterMethodGenerics(_ s: inout Sema, _ m: FuncDecl) -> [NOIRGenericParam] {
        guard !m.generics.isEmpty else { return [] }
        for g in m.generics where s.genericScope.contains(g.name) {
            s.diags.error("type parameter '\(g.name)' of '\(m.name)' shadows its type's '\(g.name)'; give it another name", at: g.span)
        }
        validateBounds(s, m.generics)
        s.genericScope.formUnion(m.generics.map(\.name))
        for g in m.generics { s.genericBounds[g.name] = g.bounds.map(\.name) }
        s.sharedParams.formUnion(m.generics.filter(\.isShared).map(\.name))
        return m.generics.map { NOIRGenericParam(name: $0.name, bounds: $0.bounds.map(\.name), isShared: $0.isShared) }
    }

    // Lower each `static fun` member as a free function named `Type.method` — no `self` and no
    // fields in scope, so a body that references `self` or a bare field name is an undefined-name
    // error. The qualified name is unspellable by users, so it never collides with a real free
    // function; the call site `Type.method(...)` targets it as an ordinary direct call. An operator function
    // lowers under its own symbol (`Vec.$add`), one per overload.
    static func lowerStaticMethods(_ s: inout Sema, _ methods: [FuncDecl], typeName: String,
                                   generics: [NOIRGenericParam] = []) {
        let operatorSymbols = OperatorFunction.symbols(typeName, methods)
        for (m, operatorSymbol) in zip(methods, operatorSymbols) where m.isStatic {
            // An operator function with type parameters of its own is reported where it is registered.
            if OperatorFunction.isOperator(m.name), !m.generics.isEmpty { continue }
            let saved = (s.genericScope, s.genericBounds, s.sharedParams, s.whereEnv)
            defer { (s.genericScope, s.genericBounds, s.sharedParams, s.whereEnv) = saved }
            // A static method's own type parameters follow its type's: the free function takes both.
            var generics = generics + enterMethodGenerics(&s, m)
            let methodWhere = s.resolveWhere(m.whereClauses, reporting: true)
            s.whereEnv = s.whereEnv.merged(methodWhere)
            // A conditional conformance's static method takes its condition as bounds (task 118.4.3): it is specialized
            // only where called, and its compiled-once copy's dictionary holds the witness tables.
            if let extra = condition(methodWhere, on: Set(generics.map(\.name))) {
                generics = generics.map { NOIRGenericParam(name: $0.name, bounds: $0.bounds + (extra[$0.name] ?? []),
                                                           isShared: $0.isShared, projection: $0.projection) }
            }
            let params = m.params.map { NOIRParam(label: $0.label, name: $0.name, type: s.resolve($0.type), span: $0.span) }
            let ret = s.resolve(m.returnType)
            let body = withMethodScope(&s, selfType: nil, fields: [], params: params, returnType: ret, m.body)
            // On a generic type the free function carries the type's parameters, so monomorphization
            // treats it as a generic template and specializes it per instantiation (task 151). Such a
            // generic static method is also emitted **erased** for cross-module calls (task 100.4.3.8),
            // which Monomorphize gates on `.public`; mark it so (a generic type's members are the erasure
            // unit, as with its instance methods). A non-generic static method stays `.internal` — it is a
            // plain free function, linked by symbol, never erased.
            s.pendingStaticFuncs.append(.funcDecl(NOIRFunc(name: operatorSymbol ?? "\(typeName).\(m.name)", generics: generics,
                                                         params: params, returnType: ret, body: body,
                                                         isMutating: false,
                                                         visibility: generics.isEmpty ? .internal : .public,
                                                         span: m.span)))
        }
    }

    // The array methods that change the array; the prelude's declaration of `Array` holds none (`lowerArrayDecl`).
    static let arrayMutators: Set<String> = ["append"]

    // A scalar's declaration (`Sema.scalarDecls`): its static functions, typed over the scalar, and the static defaults
    // it inherits. It lays out nothing, and holds no instance methods or computed properties.
    static func lowerScalarDecl(_ s: inout Sema, _ d: StructDecl, _ scalar: Type) {
        if d.methods.contains(where: { !$0.isStatic }) || !d.properties.isEmpty {
            s.diags.error("the declaration of scalar '\(d.name)' holds static functions only", at: d.span)
        }
        // Its one field is the machine value the scalar is.
        if d.fields.count != 1 || s.resolve(d.fields[0].type) != scalar {
            s.diags.error("the declaration of scalar '\(d.name)' holds one field, its machine type", at: d.span)
        }
        lowerStaticMethods(&s, d.methods, typeName: d.name)
        InterfaceModel.lowerInheritedStaticDefaults(&s, d.name, selfType: scalar)
    }

    static func registerProps(_ s: inout Sema, _ typeName: String, _ props: [ComputedProperty], generics: [GenericParam] = []) {
        let saved = s.genericScope, savedCheck = s.checksSharedArgs; s.genericScope = Set(generics.map(\.name)); s.checksSharedArgs = false
        defer { s.genericScope = saved; s.checksSharedArgs = savedCheck }
        var table: [String: Sema.PropInfo] = [:]
        for p in props { table[p.name] = Sema.PropInfo(type: s.resolve(p.type), hasSetter: p.setter != nil) }
        s.computedProps[typeName] = table
    }

    // A computed property lowers to accessor methods on its type: a getter `prop.get`
    // (() -> T) and, if settable, a setter `prop.set` ((T) -> Void). The `.` keeps
    // their names out of any user method's namespace (Mangle 9-encodes it), and being
    // ordinary methods they reuse method codegen, self-passing, and mutation inference
    // (the setter is inferred mutating because it writes a field).
    static func lowerAccessors(_ s: inout Sema, _ props: [ComputedProperty], selfType: Type, fields: [NOIRField]) -> [NOIRFunc] {
        var out: [NOIRFunc] = []
        for p in props {
            let propType = s.resolve(p.type)
            let getBody = accessorBody(&s, p.getter, returnType: propType, selfType: selfType,
                                       fields: fields, params: [], span: p.span)
            out.append(NOIRFunc(name: "\(p.name).get", params: [], returnType: propType,
                              body: getBody, isMutating: false, span: p.span))
            if let setter = p.setter {
                let param = NOIRParam(label: setter.paramName, name: setter.paramName, type: propType, span: p.span)
                let setBody = accessorBody(&s, setter.body, returnType: .void, selfType: selfType,
                                           fields: fields, params: [param], span: p.span)
                out.append(NOIRFunc(name: "\(p.name).set", params: [param], returnType: .void,
                                  body: setBody, isMutating: false, span: p.span))
            }
        }
        return out
    }

    // Lowers an accessor body with `self`, the type's fields, and any accessor param in
    // scope (mirroring `lowerMethods`). A single-expression getter body is an implicit
    // `return` of that expression (the bare-body shorthand, and the common `get` form).
    static func accessorBody(_ s: inout Sema, _ block: Block, returnType: Type, selfType: Type,
                             fields: [NOIRField], params: [NOIRParam], span: Span) -> [NOIRStmt] {
        var block = block
        if returnType != .void, block.count == 1, case .expr(let e) = block[0] {
            block = [.ret(e, span: span)]
        }
        return withMethodScope(&s, selfType: selfType, fields: fields, params: params, returnType: returnType, block)
    }

    static func lowerFunc(_ s: inout Sema, _ f: FuncDecl) -> NOIRFunc {
        // A generic function's type parameters + bounds are in scope while lowering its body,
        // so `x: T` typechecks and `x.req()` dispatches through the bound's witness (M5 5.2.2).
        let savedScope = s.genericScope, savedBounds = s.genericBounds, savedShared = s.sharedParams, savedWhere = s.whereEnv
        s.genericScope = Set(f.generics.map(\.name))
        s.genericBounds = Dictionary(f.generics.map { ($0.name, $0.bounds.map(\.name)) }, uniquingKeysWith: { a, _ in a })
        s.sharedParams = Set(f.generics.filter(\.isShared).map(\.name))
        s.whereEnv = Sema.WhereEnv()
        s.whereEnv = s.resolveWhere(f.whereClauses, reporting: true)
        defer { s.genericScope = savedScope; s.genericBounds = savedBounds; s.sharedParams = savedShared; s.whereEnv = savedWhere }
        validateBounds(s, f.generics)
        let params = f.params.map { NOIRParam(label: $0.label, name: $0.name, type: s.resolve($0.type), span: $0.span) }
        let ret = s.resolve(f.returnType, opaqueOwner: "fn:\(f.name)")
        let body = withMethodScope(&s, selfType: nil, fields: [], params: params, returnType: ret, f.body)
        let irGenerics = f.generics.map { NOIRGenericParam(name: $0.name, bounds: $0.bounds.map(\.name), isShared: $0.isShared) }
        return NOIRFunc(name: f.name, generics: irGenerics, params: params, returnType: ret, body: body, isMutating: false, visibility: f.visibility, span: f.span)
    }

    static func lowerActor(_ s: inout Sema, _ a: ActorDecl) -> NOIRActor {
        let fields = a.fields.map { af in
            let type = s.resolve(af.type)
            return NOIRActorField(name: af.name, type: type,
                                  initializer: af.initializer.map { checkExpr(&s, $0, expected: type) }, span: af.span)
        }
        var handlers: [NOIRHandler] = []
        for h in a.handlers {
            let params = h.params.map { NOIRParam(label: $0.label, name: $0.name, type: s.resolve($0.type), span: $0.span) }
            let ret = s.resolve(h.returnType)
            // Actors are fire-and-forget message-send only (§9): a handler is a one-way message
            // sink and cannot return a value to the sender. There is no reply/ask mechanism; a value
            // from concurrent work comes from a `task` or a channel, not an actor.
            if ret != .void {
                s.diags.error("an actor 'on' handler cannot return a value — actor messages are fire-and-forget (a handler is a one-way message sink). To get a value from concurrent work, use a 'task' or a channel, not an actor", at: h.span)
            }
            s.pushScope()
            for f in fields { s.declareField(f.name, f.type, isMutable: true) }   // handler body sees actor fields by name
            for p in params { s.declare(p.name, p.type) }
            let saved = s.currentReturnType; s.currentReturnType = ret
            let body = lowerBlock(&s, h.body)
            s.currentReturnType = saved
            s.popScope()
            handlers.append(NOIRHandler(name: h.name, params: params, returnType: ret, body: body, span: h.span))
        }
        return NOIRActor(name: a.name, fields: fields, handlers: handlers, span: a.span)
    }
}

import ssair

// Barrier elision drops two kinds of write barrier, neither of which has anything to remember. The barrier
// remembers a mature object that may gain a young referent.
// - A barrier on an object allocated earlier in the same block with no safepoint between. A mutator allocation is
//   young: under the generational plan a TLAB takes only clean blocks, tagged nursery, and a collection the
//   allocation triggers runs before the object exists. Only a safepoint can collect, so the object is still young
//   at the store. LXR skips logging new objects in the same way. A constructor's stores (`TreeNode(left: l,
//   right: r)`: the arguments, then the allocation, then the stores) are the common case.
// - A barrier on an address into the function's frame (`frameAddresses`: a `stackAlloc` slot, an address into
//   one, a block parameter that receives only these), whose content the collector reads as roots at every
//   collection, recorded or promoted to SSA. A mutating method's store carries a barrier on its receiver's owner,
//   which may be a heap object; inlined into a caller whose receiver is a local or a field of one, the owner is
//   the caller's slot or an address into it. Kept, the barrier is a use of the slot that `recordedSlots` reads as
//   its address escaping, which keeps the slot in memory. Go's compiler skips the barrier on a store to a stack
//   address in the same way.
// Runs after inlining, which brings a constructor's stores and a mutating method's into the caller. The verifier's
// I7 accepts exactly the stores this leaves unbarriered.
public struct BarrierElision: SSAPass {
    public init() {}
    public var name: String { "barrier-elision" }

    public func run(_ module: inout SSAModule) {
        for fi in module.functions.indices {
            let frame = frameAddresses(module.functions[fi])
            for bi in module.functions[fi].blocks.indices {
                let old = module.functions[fi].blocks[bi].insts
                var young = Set<Int>()
                var insts: [SSAInst] = []
                insts.reserveCapacity(old.count)
                for inst in old {
                    if case .writeBarrier(let object, _) = inst.kind,
                       young.contains(object.id) || frame.contains(object.id) { continue }
                    if isSafepointInst(inst.kind) { young.removeAll() }
                    if case .alloc = inst.kind, let r = inst.result { young.insert(r.id) }
                    insts.append(inst)
                }
                if insts.count != old.count { module.functions[fi].blocks[bi].insts = insts }
            }
        }
    }
}

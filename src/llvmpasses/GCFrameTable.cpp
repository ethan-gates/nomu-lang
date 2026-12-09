// The frame table: Nomu's GC strategy and the printer that describes every frame to the runtime.
//
// LLVM's statepoint lowering records each stop's live locations in `StackMaps`; by default the AsmPrinter
// writes them as one `__llvm_stackmaps` blob per object, which references every function with stops, so the
// linker can neither drop a dead function's records nor tell a folded weak copy's records from the kept
// copy's. The `nomu` strategy is statepoint-example's settings under Nomu's name; its printer writes the
// stack maps as per-function atoms instead and returns true, so LLVM writes no blob. Functions are named
// `statepoint-example` through optimization and the statepoint rewrite, where LLVM's optimizer knows that
// name, and renamed to `nomu` for code generation (`nomuUseGCFrameTable`).
//
// Two sections, each entry an atom of its own:
//
//   __TEXT,__nomu_frmdir (live_support): per function { i32 function − here, i32 record − here }. The entry
//     references only its function, so the linker keeps it exactly when it keeps the function. Where copies
//     of a function exist (weak ones, perhaps one strong), every copy's entry names the copy the linker kept;
//     the link step keeps the one from the kept copy's object.
//   __TEXT,__nomu_frmrec: per function, reached only from its entry, so dropped with it:
//     { u32 function length, u32 stack size (UINT32_MAX: dynamic), i32 x19 save offset from the frame
//       pointer (0: not saved), u16 flags (1: base pointer, 2: saves x19 with no frame record), u16 stops },
//     then per stop { u32 return offset, u16 shaped roots, u16 roots }, then each stop's locations in order:
//     a shaped root { u32 descriptor type-id, i32 slot }, a root { i32 base slot, i32 derived slot }.
//     A slot is its offset times 4 plus its base register (0 SP, 1 x29, 2 x19). A type-id is the
//     descriptor's offset in `__DATA,__nomu_descs`, a link-time value.
//
// A function has an entry when it has stops, saves x19, or uses a base pointer (the copier's walk from a
// switch passes through runtime frames with no stops and needs their x19 saves). The facts come from each
// function's machine frame as the AsmPrinter emits it, and the length from a label at the function's end.
// Entries come out in code order. The link step (FrameDirectory.swift in the driver) drops the entries of
// copies the linker did not keep and checks the order. Reader: runtime/stackwalk.nomu. Design: `design/internals/frames-designs.md`, the frame table F2.

#include "NomuLLVMPasses.h"

#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/CodeGen/AsmPrinter.h"
#include "llvm/CodeGen/AsmPrinterHandler.h"
#include "llvm/CodeGen/GCMetadata.h"
#include "llvm/CodeGen/GCMetadataPrinter.h"
#include "llvm/CodeGen/MachineFrameInfo.h"
#include "llvm/CodeGen/MachineFunction.h"
#include "llvm/CodeGen/MachineRegisterInfo.h"
#include "llvm/CodeGen/StackMaps.h"
#include "llvm/CodeGen/TargetRegisterInfo.h"
#include "llvm/CodeGen/TargetSubtargetInfo.h"
#include "llvm/BinaryFormat/MachO.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/GCStrategy.h"
#include "llvm/IR/GlobalVariable.h"
#include "llvm/IR/Metadata.h"
#include "llvm/IR/Module.h"
#include "llvm/Transforms/Utils/ModuleUtils.h"
#include "llvm/IR/Function.h"
#include "llvm/MC/MCContext.h"
#include "llvm/MC/MCExpr.h"
#include "llvm/MC/MCSectionMachO.h"
#include "llvm/MC/MCStreamer.h"
#include "llvm/MC/SectionKind.h"
#include "llvm/Support/ErrorHandling.h"

#include <mutex>

using namespace llvm;

namespace {

class NomuGC : public GCStrategy {
public:
  NomuGC() {
    UseStatepoints = true;
    UseRS4GC = true;
    NeededSafePoints = false;
    UsesMetadata = true;   // the AsmPrinter asks for a strategy's printer only when set
  }
  std::optional<bool> isGCManagedPointer(const Type *Ty) const override {
    const PointerType *PT = cast<PointerType>(Ty);
    return PT->getAddressSpace() == 1;
  }
};

// What the table needs from one emitted function, gathered while the AsmPrinter emits it.
struct FunctionFacts {
  const Function *F = nullptr;
  MCSymbol *Start = nullptr;
  MCSymbol *End = nullptr;
  uint32_t StackSize = 0;
  int32_t X19 = 0;          // x19's save slot from the frame pointer; 0 when not saved
  uint16_t Flags = 0;       // 1: base pointer, 2: saves x19 with no frame record
};

MCRegister regNamed(const TargetRegisterInfo *TRI, StringRef A, StringRef B = "") {
  for (unsigned R = 1, E = TRI->getNumRegs(); R < E; ++R) {
    StringRef N = TRI->getName(R);
    if (N == A || (!B.empty() && N == B))
      return MCRegister(R);
  }
  return MCRegister();
}

// Gathers each function's facts and marks its end. Added by the printer at the start of assembly.
class FactsHandler : public AsmPrinterHandler {
public:
  FactsHandler(AsmPrinter &AP, std::vector<FunctionFacts> &Out) : AP(AP), Out(Out) {}

  void endModule() override {}

  void beginFunction(const MachineFunction *MF) override {
    FunctionFacts Facts;
    Facts.F = &MF->getFunction();
    Facts.Start = AP.CurrentFnSym;
    const TargetRegisterInfo *TRI = MF->getSubtarget().getRegisterInfo();
    const MachineFrameInfo &MFI = MF->getFrameInfo();
    // As StackMaps records it: a frame with run-time-sized objects or realignment has no fixed size.
    bool Dynamic = MFI.hasVarSizedObjects() || TRI->hasStackRealignment(*MF);
    uint64_t Size = Dynamic ? UINT64_MAX : MFI.getStackSize();
    Facts.StackSize = Size >= UINT32_MAX ? UINT32_MAX : uint32_t(Size);

    MCRegister X19 = regNamed(TRI, "X19"), FP = regNamed(TRI, "FP", "X29");
    if (X19) {
      // Save slots are frame objects at offsets from the incoming SP; x19's offset from the frame pointer is
      // the difference between its slot and the frame record's (whose first word the frame pointer addresses).
      std::optional<int64_t> X19Slot, FPSlot;
      for (const CalleeSavedInfo &I : MFI.getCalleeSavedInfo()) {
        if (I.isSpilledToReg())
          continue;
        if (I.getReg() == X19)
          X19Slot = MFI.getObjectOffset(I.getFrameIdx());
        else if (I.getReg() == FP)
          FPSlot = MFI.getObjectOffset(I.getFrameIdx());
      }
      if (X19Slot) {
        if (FPSlot && *X19Slot != *FPSlot)
          Facts.X19 = int32_t(*X19Slot - *FPSlot);
        else
          Facts.Flags |= 2;
      }
      // A base pointer: AArch64 reserves x19 for the whole function when it uses one.
      if (MF->getRegInfo().isReserved(X19))
        Facts.Flags |= 1;
    }
    Out.push_back(Facts);
  }

  void markFunctionEnd() override {
    MCSymbol *End = AP.OutContext.createTempSymbol("nomu_fn_end");
    AP.OutStreamer->emitLabel(End);
    Out.back().End = End;
  }

  void endFunction(const MachineFunction *) override {}

private:
  AsmPrinter &AP;
  std::vector<FunctionFacts> &Out;
};

const char *const ShapesMD = "nomu.shape.descriptors";

class NomuGCPrinter : public GCMetadataPrinter {
public:
  void beginAssembly(Module &M, GCModuleInfo &, AsmPrinter &AP) override {
    Mod = &M;
    AP.addAsmPrinterHandler(std::make_unique<FactsHandler>(AP, Functions));
  }

  bool emitStackMaps(StackMaps &SM, AsmPrinter &AP) override {
    emitTable(SM, AP);
    SM.getCSInfos().clear();
    SM.getFnInfos().clear();
    return true;
  }

private:
  Module *Mod = nullptr;
  std::vector<FunctionFacts> Functions;

  // The module's shape ordinals, as descriptor globals (`nomuUseGCFrameTable` moved them out of the table).
  SmallVector<const GlobalValue *, 16> shapeDescriptors() const {
    SmallVector<const GlobalValue *, 16> Out;
    if (const NamedMDNode *N = Mod->getNamedMetadata(ShapesMD))
      if (N->getNumOperands() == 1)
        for (const MDOperand &Op : N->getOperand(0)->operands())
          Out.push_back(cast<GlobalValue>(cast<ValueAsMetadata>(Op.get())->getValue()));
    return Out;
  }

  [[noreturn]] static void fail(const FunctionFacts &F, const Twine &Why) {
    report_fatal_error("frame table: " + F.F->getName() + ": " + Why);
  }

  // A slot location as the table stores it: its offset times 4 plus its base register.
  static int32_t slot(const FunctionFacts &F, const StackMaps::Location &L) {
    int64_t Reg = 0;
    switch (L.Reg) {
    case 31: Reg = 0; break;      // SP
    case 29: Reg = 1; break;      // x29, the frame pointer
    case 19:                      // x19, only as a base pointer
      if (!(F.Flags & 1))
        fail(F, "a root slot based on x19 in a function with no base pointer");
      Reg = 2;
      break;
    default:
      fail(F, "a root slot based on register " + Twine(L.Reg));
    }
    int64_t V = int64_t(L.Offset) * 4 + Reg;
    if (V < INT32_MIN || V > INT32_MAX)
      fail(F, "a root slot offset out of range");
    return int32_t(V);
  }

  // `To − (Base + Off)` as a 32-bit value. Base is the atom's own symbol: a relocation names symbols in the
  // object's symbol table, which keeps no temporary labels.
  static void emitRel(AsmPrinter &AP, const MCSymbol *To, const MCSymbol *Base, int64_t Off) {
    MCContext &Ctx = AP.OutContext;
    const MCExpr *E = MCBinaryExpr::createSub(MCSymbolRefExpr::create(To, Ctx), MCSymbolRefExpr::create(Base, Ctx), Ctx);
    if (Off)
      E = MCBinaryExpr::createSub(E, MCConstantExpr::create(Off, Ctx), Ctx);
    AP.OutStreamer->emitValue(E, 4);
  }

  void emitTable(StackMaps &SM, AsmPrinter &AP) {
    MCContext &Ctx = AP.OutContext;
    MCStreamer &OS = *AP.OutStreamer;

    // Each function's stops: StackMaps lists the call sites function by function, in FnInfos' order.
    DenseMap<const MCSymbol *, std::pair<size_t, size_t>> Stops;
    size_t Next = 0;
    for (auto &[Sym, Info] : SM.getFnInfos()) {
      Stops[Sym] = {Next, size_t(Info.RecordCount)};
      Next += Info.RecordCount;
    }
    StackMaps::CallsiteInfoList &CS = SM.getCSInfos();
    if (Next != CS.size())
      report_fatal_error("frame table: stack-map call sites do not match their functions' record counts");

    SmallVector<const GlobalValue *, 16> Shapes = shapeDescriptors();
    MCSymbol *DescStart = Ctx.getOrCreateSymbol("section$start$__DATA$__nomu_descs");

    MCSection *Dir = Ctx.getMachOSection("__TEXT", "__nomu_frmdir", MachO::S_ATTR_LIVE_SUPPORT,
                                         SectionKind::getReadOnly());
    MCSection *Rec = Ctx.getMachOSection("__TEXT", "__nomu_frmrec", 0, SectionKind::getReadOnly());

    for (const FunctionFacts &F : Functions) {
      auto It = Stops.find(F.Start);
      size_t First = 0, Count = 0;
      if (It != Stops.end())
        std::tie(First, Count) = It->second;
      if (Count == 0 && F.X19 == 0 && F.Flags == 0)
        continue;
      if (!F.End)
        fail(F, "no end label");
      if (Count > UINT16_MAX)
        fail(F, "too many stops");

      // The record. A linker-private label begins its own atom.
      MCSymbol *RecSym = Ctx.createLinkerPrivateSymbol("_nomu_frame_record");
      OS.switchSection(Rec);
      OS.emitValueToAlignment(Align(4));
      OS.emitLabel(RecSym);
      OS.emitValue(MCBinaryExpr::createSub(MCSymbolRefExpr::create(F.End, Ctx),
                                           MCSymbolRefExpr::create(F.Start, Ctx), Ctx), 4);
      uint32_t StackSize = F.StackSize;
      if (It != Stops.end()) {
        uint64_t S = SM.getFnInfos().lookup(F.Start).StackSize;
        StackSize = S >= UINT32_MAX ? UINT32_MAX : uint32_t(S);
      }
      OS.emitInt32(StackSize);
      OS.emitInt32(uint32_t(F.X19));
      OS.emitInt16(F.Flags);
      OS.emitInt16(uint16_t(Count));

      // Each stop's locations: meta constants (calling convention, flags, deopt count), then the deopt
      // values, which are (shape ordinal, slot) pairs for shaped roots, then (base, derived) pairs for the
      // GC pointers and the recorded allocas. Only spilled pointers (Indirect) are roots; a constant names no
      // object. Any other location would be a root the table cannot describe, so it stops the build.
      struct Shaped { const GlobalValue *Desc; int32_t Slot; };
      struct Root { int32_t Base, Derived; };
      SmallVector<SmallVector<Shaped, 4>, 16> AllShaped(Count);
      SmallVector<SmallVector<Root, 8>, 16> AllRoots(Count);
      for (size_t K = 0; K < Count; ++K) {
        const StackMaps::LocationVec &L = CS[First + K].Locations;
        size_t NumDeopt = 0;
        if (L.size() > 2) {
          if (L[2].Type != StackMaps::Location::Constant)
            fail(F, "a stop whose deopt count is not a constant");
          NumDeopt = size_t(L[2].Offset);
        }
        size_t DeoptEnd = 3 + NumDeopt;
        if (DeoptEnd > L.size() || NumDeopt % 2 != 0)
          fail(F, "a stop whose deopt values are not (shape ordinal, slot) pairs");
        for (size_t I = 3; I + 1 < DeoptEnd; I += 2) {
          if (L[I].Type != StackMaps::Location::Constant || L[I + 1].Type != StackMaps::Location::Direct)
            fail(F, "a shaped root that is not a constant ordinal and a stack slot");
          size_t Ordinal = size_t(L[I].Offset);
          if (Ordinal >= Shapes.size())
            fail(F, "shape ordinal " + Twine(Ordinal) + " has no entry in the shape table");
          AllShaped[K].push_back({Shapes[Ordinal], slot(F, L[I + 1])});
        }
        for (size_t I = DeoptEnd; I + 1 < L.size(); I += 2) {
          const StackMaps::Location &B = L[I], &D = L[I + 1];
          if (B.Type == StackMaps::Location::Direct) {
            (void)slot(F, B);    // an alloca: checked, not a root
            continue;
          }
          if (B.Type == StackMaps::Location::Constant || B.Type == StackMaps::Location::ConstantIndex)
            continue;            // names no object
          if (B.Type != StackMaps::Location::Indirect)
            fail(F, "a GC pointer held in a register across a stop");
          int32_t Base = slot(F, B);
          int32_t Derived = D.Type == StackMaps::Location::Indirect ? slot(F, D) : Base;
          AllRoots[K].push_back({Base, Derived});
        }
        if (AllShaped[K].size() > UINT16_MAX || AllRoots[K].size() > UINT16_MAX)
          fail(F, "too many roots at one stop");
      }
      for (size_t K = 0; K < Count; ++K) {
        OS.emitValue(CS[First + K].CSOffsetExpr, 4);
        OS.emitInt16(uint16_t(AllShaped[K].size()));
        OS.emitInt16(uint16_t(AllRoots[K].size()));
      }
      for (size_t K = 0; K < Count; ++K) {
        for (const Shaped &S : AllShaped[K]) {
          OS.emitValue(MCBinaryExpr::createSub(MCSymbolRefExpr::create(AP.getSymbol(S.Desc), Ctx),
                                               MCSymbolRefExpr::create(DescStart, Ctx), Ctx), 4);
          OS.emitInt32(uint32_t(S.Slot));
        }
        for (const Root &R : AllRoots[K]) {
          OS.emitInt32(uint32_t(R.Base));
          OS.emitInt32(uint32_t(R.Derived));
        }
      }

      // The directory entry, an atom of its own (a linker-private label starts one).
      OS.switchSection(Dir);
      OS.emitValueToAlignment(Align(4));
      MCSymbol *Entry = Ctx.createLinkerPrivateSymbol("_nomu_frame");
      OS.emitLabel(Entry);
      emitRel(AP, F.Start, Entry, 0);
      emitRel(AP, RecSym, Entry, 4);
    }
  }
};

} // namespace

extern "C" void nomuUseGCFrameTable(LLVMModuleRef Module) {
  static std::once_flag Once;
  std::call_once(Once, [] {
    static GCRegistry::Add<NomuGC> Strategy("nomu", "Nomu: statepoints, described by the frame table");
    static GCMetadataPrinterRegistry::Add<NomuGCPrinter> Printer("nomu", "Nomu's frame table");
  });
  llvm::Module &M = *unwrap(Module);
  for (Function &F : M)
    if (F.hasGC() && F.getGC() == "statepoint-example")
      F.setGC("nomu");

  // The shape table, `__nomu_shape_table` { count, then per ordinal the descriptor's offset in `__nomu_descs`
  // as `ptrtoint(descriptor) − ptrtoint(section start)` }, maps the shape ordinals in the stack maps to
  // descriptors and is kept through optimization (`llvm.used`). The printer names each descriptor in the
  // records, so the table moves into metadata here and leaves the object.
  GlobalVariable *G = M.getNamedGlobal("__nomu_shape_table");
  if (!G)
    return;
  SmallVector<Metadata *, 16> Descs;
  if (const auto *A = dyn_cast<ConstantArray>(G->getInitializer()))
    for (unsigned I = 1, E = A->getNumOperands(); I < E; ++I) {
      GlobalValue *GV = nullptr;
      if (auto *Sub = dyn_cast<ConstantExpr>(A->getOperand(I)); Sub && Sub->getOpcode() == Instruction::Sub)
        if (auto *P2I = dyn_cast<ConstantExpr>(Sub->getOperand(0)); P2I && P2I->getOpcode() == Instruction::PtrToInt)
          GV = dyn_cast<GlobalValue>(P2I->getOperand(0)->stripPointerCasts());
      if (!GV)
        report_fatal_error("frame table: shape table entry " + Twine(I - 1) + " names no descriptor");
      Descs.push_back(ValueAsMetadata::get(GV));
    }
  M.getOrInsertNamedMetadata(ShapesMD)->addOperand(MDTuple::get(M.getContext(), Descs));
  removeFromUsedLists(M, [G](Constant *C) { return C == G; });
  G->eraseFromParent();
}

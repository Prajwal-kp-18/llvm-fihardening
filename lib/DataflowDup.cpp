//===- DataflowDup.cpp - Countermeasure C: data-flow duplication ----------===//
//
// Every value in the function gets a shadow, computed independently of it,
// and checks compare the two where the value leaves the function's registers
// (SWIFT, nZDC re-loads). A fault in either chain shows up at the next check.
//
// The backend merges identical work, so every shadow chain starts from a root
// it can't see as equal to the original: an opaque copy (arguments, call
// results, anything not computed again), a re-load through the shadow
// address, a global's address loaded from a private constant global
// @<g>.fi.addr (given @g + K, the backend builds @g once and adds K to that
// register), and for a phi's constant incoming copy(C xor K) xor K, which the
// backend builds from another immediate. The rest are clones over their
// operands' shadows. An instruction whose operands are all their own shadows
// has none: its clone would be the same instruction, and would be merged.
//
// Shadows are built in reverse post-order, so a non-phi operand's shadow
// exists before its user; shadow phis start empty and are filled at the end
// (loops). Unreachable blocks are left alone. undef and poison operands
// become zero first, in the original too: each use of undef may differ, and
// both chains must see the same value. (A freeze of undef doesn't do that
// once lowered: see zeroUndef.)
//
// Checks go before each sync point, one per operand: a store's address, a
// call's arguments, a branch's condition, a returned value; also a volatile
// or atomic store's value. After a simple store, the location is read back
// through the shadow address and compared with the shadow value, which
// catches a skipped or misdirected store. FP compares its bits, so NaN equals
// itself. A constant there goes through an opaque copy, which the check and
// the use both read: otherwise the backend builds it again for the use.
//
//===----------------------------------------------------------------------===//

#include "FIHarden.h"
#include "llvm/ADT/PostOrderIterator.h"
#include "llvm/ADT/Statistic.h"
#include "llvm/ADT/StringExtras.h"
#include "llvm/Analysis/OptimizationRemarkEmitter.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"

using namespace llvm;

#define DEBUG_TYPE "fi-harden"

STATISTIC(NumShadows, "Values given a shadow");
STATISTIC(NumDataflowChecks, "Values checked against their shadow");

bool fiharden::isShadow(const Instruction &I) {
  return I.getMetadata("fi.shadow");
}

// Marks I as part of a shadow chain, so the other countermeasures leave it
// alone.
static Instruction *tag(Instruction *I) {
  I->setMetadata("fi.shadow", MDNode::get(I->getContext(), {}));
  return I;
}

static void nameAfter(Value *V, const Value *Orig, StringRef Suffix) {
  if (Orig->hasName())
    V->setName(Orig->getName() + Suffix);
}

// Why V can't have an opaque copy; empty if it can.
static StringRef whyNoCopy(const Value *V) {
  if (!fiharden::hasOpaqueCopy(V->getType()))
    return "no opaque copy of its type";
  // The verifier allows a swifterror value only in loads, stores and calls.
  if (V->isSwiftError())
    return "swifterror";
  return "";
}

// Whether I's shadow may be a clone over its operands' shadows. Anything else
// gets a copy of its result:
// - freeze: two freezes of undef may pick different values;
// - alloca: a second alloca would be another object;
// - calls, except pure intrinsics. llvm.objectsize and llvm.is.constant are
//   what the backend can prove about their argument, and through a shadow it
//   proves less: objectsize becomes -1, is.constant false;
// - FP with contract, reassoc or afn: the backend may fuse or reassociate one
//   chain and not the other, and they'd round differently.
static bool clonable(const Instruction &I) {
  if (isa<FreezeInst, AllocaInst>(I))
    return false;
  if (isa<CallInst>(I)) {
    auto *II = dyn_cast<IntrinsicInst>(&I);
    if (!II || II->getIntrinsicID() == Intrinsic::objectsize ||
        II->getIntrinsicID() == Intrinsic::is_constant)
      return false;
  }
  if (auto *FP = dyn_cast<FPMathOperator>(&I))
    if (FP->hasAllowContract() || FP->hasAllowReassoc() || FP->hasApproxFunc())
      return false;
  return fiharden::skipReason(I).empty();
}

// The operands that leave the function's registers at I, checked before it.
// (The walk checks only a simple store's address, and reads the value back
// after it, and an indirect call's target too.) A call's arguments, except an
// intrinsic's that C clones (they reach a check through the clone), an
// assume-like one's (they reach no code), and localescape's: it must stay in
// the entry block, and a check would split the block before it.
static iterator_range<Use *> leaving(Instruction *I) {
  Use *Ops = I->op_begin();
  if (isa<StoreInst, AtomicRMWInst, AtomicCmpXchgInst>(I))
    return I->operands();
  if (isa<ReturnInst, CondBrInst, SwitchInst, IndirectBrInst>(I))
    return {Ops, Ops + std::min(1u, I->getNumOperands())};
  auto *CB = dyn_cast<CallBase>(I);
  if (!CB)
    return {Ops, Ops};
  if (auto *II = dyn_cast<IntrinsicInst>(CB);
      II && (II->isAssumeLikeIntrinsic() || clonable(*II) ||
             II->getIntrinsicID() == Intrinsic::localescape))
    return {Ops, Ops};
  return CB->args();
}

// Whether F's entry block has llvm.localescape after something other than an
// alloca. It must stay in the entry block, and a check before it would split
// the block in front of it. Clang puts it right after the allocas.
static bool lateEscape(Function &F) {
  bool Other = false;
  for (Instruction &I : F.getEntryBlock()) {
    if (auto *II = dyn_cast<IntrinsicInst>(&I);
        II && II->getIntrinsicID() == Intrinsic::localescape)
      return Other;
    Other |= !isa<AllocaInst>(I);
  }
  return false;
}

namespace {

// One function's shadows and checks.
class Dataflow {
  Function &F;
  fiharden::Checker &C;
  OptimizationRemarkEmitter &ORE;
  DenseMap<Value *, Value *> Shadow; // only values with a shadow of their own
  SmallPtrSet<BasicBlock *, 4> Dead;
  unsigned Checks = 0;

public:
  Dataflow(Function &F, fiharden::Checker &C, OptimizationRemarkEmitter &ORE)
      : F(F), C(C), ORE(ORE) {}

  bool run() {
    // A naked function's body is asm, and its arguments can't be used. A
    // garbage collector doesn't know C's copies of pointers: after a moving
    // collection a check would compare a relocated pointer with a stale copy.
    StringRef Why =
        F.hasFnAttribute(Attribute::Naked) ? "naked function"
        : F.hasGC() ? "function with a garbage collector, which wouldn't "
                      "relocate C's copies of pointers"
        : lateEscape(F) ? "llvm.localescape after an instruction that isn't an "
                          "alloca: a check there would move it out of the "
                          "entry block"
                        : "";
    if (!Why.empty()) {
      ORE.emit([&] {
        return OptimizationRemarkMissed(DEBUG_TYPE, "NoShadow", &F)
               << "@" << F.getName() << " has no shadows: " << Why;
      });
      return false;
    }

    // Every other non-void instruction in F at the end is C's. (Void ones
    // aren't kept: a check before a br X erases it, and its address may be
    // reused.)
    SmallPtrSet<Instruction *, 32> Original;
    for (Instruction &I : instructions(F))
      if (!I.getType()->isVoidTy())
        Original.insert(&I);

    ReversePostOrderTraversal<Function *> RPOT(&F);
    SmallVector<BasicBlock *> Blocks(RPOT.begin(), RPOT.end());
    SmallPtrSet<BasicBlock *, 16> Live(Blocks.begin(), Blocks.end());
    for (BasicBlock &BB : F)
      if (!Live.contains(&BB))
        Dead.insert(&BB);
    bool Zeroed = zeroUndef(Blocks);

    // Collected first: the walk adds instructions. Not a br X: it has nothing
    // to check, and a read-back's check before it erases it.
    SmallVector<Instruction *> Program;
    for (BasicBlock *BB : Blocks)
      for (Instruction &I : *BB)
        if (!isa<UncondBrInst>(I))
          Program.push_back(&I);

    IRBuilder<> B(&*F.getEntryBlock().getFirstInsertionPt());
    for (Argument &A : F.args()) {
      StringRef Why = whyNoCopy(&A);
      if (Why.empty()) {
        set(&A, fiharden::opaqueCopy(B, &A));
        continue;
      }
      ORE.emit([&] {
        return OptimizationRemarkMissed(DEBUG_TYPE, "NoShadow", &F)
               << "argument %"
               << (A.hasName() ? A.getName().str() : utostr(A.getArgNo()))
               << " has no shadow: " << Why;
      });
    }

    for (Instruction *I : Program) {
      if (auto *SI = dyn_cast<StoreInst>(I); SI && SI->isSimple()) {
        if (Value *Addr = check(SI, SI->getOperandUse(1)))
          readBack(SI, Addr);
        else
          unchecked(SI, 0, "address has no shadow");
        continue;
      }
      for (Use &U : leaving(I))
        check(I, U);
      if (auto *CB = dyn_cast<CallBase>(I); CB && CB->isIndirectCall())
        check(I, CB->getCalledOperandUse());
      if (!I->getType()->isVoidTy())
        set(I, build(I));
    }

    for (Instruction *I : Program)
      if (auto *PN = dyn_cast<PHINode>(I))
        if (auto *S = cast_or_null<PHINode>(Shadow.lookup(PN)))
          fill(PN, S);

    // asm sideeffect isn't dead code to the backend, so a copy nothing reads
    // would stay in the binary: C's instructions without users go, a copy's
    // casts with it. (Void ones are the checks' branches and the trap.)
    // ponytail: a dead cycle of shadow phis stays; mark from the checks if
    // overhead shows one.
    SmallVector<Instruction *> Mine;
    for (Instruction &I : instructions(F))
      if (!Original.contains(&I) && !I.getType()->isVoidTy())
        Mine.push_back(&I);
    SmallPtrSet<Value *, 32> Surviving;
    for (auto &[V, S] : Shadow)
      Surviving.insert(S);
    for (bool Erased = true; Erased;) {
      Erased = false;
      for (Instruction *&I : reverse(Mine))
        if (I && I->use_empty()) {
          Surviving.erase(I);
          I->eraseFromParent();
          I = nullptr;
          Erased = true;
        }
    }

    unsigned Shadows = Surviving.size();
    NumShadows += Shadows;
    NumDataflowChecks += Checks;
    ORE.emit([&] {
      return OptimizationRemark(DEBUG_TYPE, "Dataflow", &F)
             << "data flow duplicated: " << ore::NV("Shadows", Shadows)
             << " shadows, " << ore::NV("Checks", Checks) << " checks";
    });
    return Zeroed || !Mine.empty();
  }

  // V's shadow, V itself if it has none. A global's address is loaded at B
  // from its root global, and a constant expression over globals rebuilt at B
  // over those loads. Not a thread-local's address (it isn't a link-time
  // constant) or a dllimport's: the code reads that from the import table,
  // and a root would hold the import thunk's, or a symbol the linker doesn't
  // define.
  Value *shadowOf(Value *V, IRBuilderBase &B) {
    if (auto *GV = dyn_cast<GlobalValue>(V))
      return GV->isThreadLocal() || GV->hasDLLImportStorageClass()
                 ? GV
                 : rootOf(GV, B);
    if (auto *CE = dyn_cast<ConstantExpr>(V)) {
      Instruction *S = CE->getAsInstruction();
      if (!shadowOperands(S->operands(), B, /*KeepConstants=*/false)) {
        S->deleteValue();
        return V;
      }
      return tag(B.Insert(S));
    }
    if (Value *S = Shadow.lookup(V))
      return S;
    return V;
  }

private:
  void set(Value *V, Value *S) {
    if (S != V)
      Shadow[V] = S;
  }

  Value *unchecked(Instruction *I, unsigned Op, StringRef Why) {
    ORE.emit([&] {
      return OptimizationRemarkMissed(DEBUG_TYPE, "Unchecked", I)
             << I->getOpcodeName() << " operand " << utostr(Op)
             << " not checked: " << Why;
    });
    return nullptr;
  }

  // Traps before Before unless X equals Y. Integers and pointers compare
  // directly, FP on its bits.
  void trapUnlessEqual(IRBuilderBase &B, Value *X, Value *Y,
                       Instruction *Before) {
    if (Type *T = X->getType(); T->isFloatingPointTy()) {
      Type *Int = B.getIntNTy(T->getPrimitiveSizeInBits());
      X = B.CreateBitCast(X, Int);
      Y = B.CreateBitCast(Y, Int);
    }
    C.trapUnless(B.CreateICmpEQ(X, Y), /*Expected=*/true, Before);
    ++Checks;
  }

  // Checks U, an operand of I, against its shadow before I. A constant goes
  // through a copy, in I too, compared with the constant's shadow. Returns the
  // shadow, or null if U isn't checked. An immarg, an intrinsic's metadata or
  // token, and a branch on a constant (it decides nothing) stay as they are.
  // So does any other constant of an intrinsic, called or invoked, or of asm,
  // with a remark: it may have to be an immediate (an "i" operand, memset's
  // size for its inline expansion) or a constant (a statepoint's counts).
  // ponytail: so memset's constant size or global address goes unchecked;
  // copy the ones that needn't be immediates if that matters.
  Value *check(Instruction *I, Use &U) {
    auto *K = dyn_cast<Constant>(U);
    auto *CB = dyn_cast<CallBase>(I);
    if (U->getType()->isMetadataTy() || U->getType()->isTokenTy() ||
        (K && isa<CondBrInst, SwitchInst>(I)) ||
        (K && CB && CB->paramHasAttr(U.getOperandNo(), Attribute::ImmArg)))
      return nullptr;
    if (!fiharden::hasOpaqueCopy(U->getType()))
      return unchecked(I, U.getOperandNo(), "no opaque copy of its type");
    if (K && CB &&
        (CB->isInlineAsm() || CB->getIntrinsicID() != Intrinsic::not_intrinsic))
      return unchecked(I, U.getOperandNo(), "constant of an intrinsic or asm");
    IRBuilder<> B(I);
    Value *V = K ? fiharden::opaqueCopy(B, K) : U.get();
    Value *S = shadowOf(U, B);
    if (S == V)
      return unchecked(I, U.getOperandNo(), "no shadow");
    U.set(V);
    trapUnlessEqual(B, V, S, I);
    return S;
  }

  // Reads SI's location back through the shadow address Addr, after SI, and
  // traps unless it holds the stored value's shadow.
  void readBack(StoreInst *SI, Value *Addr) {
    Value *V = SI->getValueOperand();
    if (!fiharden::hasOpaqueCopy(V->getType())) {
      unchecked(SI, 0, "no opaque copy of its type");
      return;
    }
    Instruction *Next = SI->getNextNode();
    IRBuilder<> B(Next);
    B.SetCurrentDebugLocation(SI->getDebugLoc());
    LoadInst *Back = B.CreateAlignedLoad(V->getType(), Addr, SI->getAlign());
    trapUnlessEqual(B, Back, shadowOf(V, B), Next);
  }

  Value *noShadow(Instruction *I, StringRef Why) {
    ORE.emit([&] {
      return OptimizationRemarkMissed(DEBUG_TYPE, "NoShadow", I)
             << I->getOpcodeName() << " has no shadow: " << Why;
    });
    return I;
  }

  // Nothing goes at the end of a dead block, or before a catchswitch: it must
  // start its block.
  bool leftAlone(BasicBlock *BB) {
    return Dead.contains(BB) || BB->getTerminator()->isEHPad();
  }

  // Replaces each scalar undef or poison operand with zero, which both chains
  // then share; a freeze's too. Not with a freeze: the backend selects freeze
  // as a plain copy, a copy of undef is undef again, and each reader of it
  // (the check, the copy, the use) reads whatever its register holds, so the
  // check traps with no fault. Not in an EH pad (its operands are the
  // personality's) or an assume-like intrinsic (a lifetime marker takes an
  // alloca or poison). Returns whether it replaced any.
  bool zeroUndef(ArrayRef<BasicBlock *> Blocks) {
    bool Changed = false;
    for (BasicBlock *BB : Blocks)
      for (Instruction &I : *BB) {
        auto *II = dyn_cast<IntrinsicInst>(&I);
        if (I.isEHPad() || (II && II->isAssumeLikeIntrinsic()))
          continue;
        for (Use &U : I.operands())
          if (Type *T = U->getType();
              isa<UndefValue>(U) &&
              (T->isIntOrPtrTy() || T->isFloatingPointTy())) {
            U.set(Constant::getNullValue(T));
            Changed = true;
          }
      }
    return Changed;
  }

  // I's shadow, right after I, with I's debug location; I if it has none.
  // A phi's shadow starts empty.
  Value *build(Instruction *I) {
    if (I->isTerminator())
      return noShadow(I, "result of a terminator");
    // The verifier wants these followed by their ret: no copy between.
    if (auto *Call = dyn_cast<CallInst>(I)) {
      if (Call->isMustTailCall())
        return noShadow(I, "musttail call");
      if (Call->getIntrinsicID() == Intrinsic::experimental_deoptimize)
        return noShadow(I, "deoptimize call");
    }
    if (auto *PN = dyn_cast<PHINode>(I)) {
      if (StringRef Why = whyNoCopy(PN); !Why.empty())
        return noShadow(I, Why);
      PHINode *S = PHINode::Create(PN->getType(), PN->getNumIncomingValues());
      S->insertAfter(PN->getIterator());
      S->setDebugLoc(PN->getDebugLoc());
      nameAfter(S, PN, ".shadow");
      return tag(S);
    }

    IRBuilder<> B(I->getNextNode());
    B.SetCurrentDebugLocation(I->getDebugLoc());
    if (auto *LI = dyn_cast<LoadInst>(I); LI && LI->isSimple()) {
      Value *Addr = shadowOf(LI->getPointerOperand(), B);
      // The same load again would be merged.
      if (Addr == LI->getPointerOperand())
        return copy(I, B);
      LoadInst *S = B.CreateAlignedLoad(LI->getType(), Addr, LI->getAlign());
      nameAfter(S, I, ".shadow");
      return tag(S);
    }
    if (!clonable(*I))
      return copy(I, B);

    Instruction *S = I->clone();
    // A call's arguments only, and not its constant ones: an immarg must stay
    // an immediate, and localrecover needs the function itself.
    auto *Call = dyn_cast<CallBase>(S);
    if (!shadowOperands(Call ? Call->args() : S->operands(), B,
                        /*KeepConstants=*/Call)) {
      S->deleteValue();
      return I;
    }
    B.Insert(S);
    nameAfter(S, I, ".shadow");
    return tag(S);
  }

  // Sets each of Ops to its shadow, made at B. Returns whether any differs.
  bool shadowOperands(iterator_range<Use *> Ops, IRBuilderBase &B,
                      bool KeepConstants) {
    bool Differs = false;
    for (Use &U : Ops) {
      if (KeepConstants && isa<Constant>(U))
        continue;
      Value *S = shadowOf(U, B);
      Differs |= S != U;
      U.set(S);
    }
    return Differs;
  }

  Value *copy(Instruction *I, IRBuilderBase &B) {
    if (StringRef Why = whyNoCopy(I); !Why.empty())
      return noShadow(I, Why);
    return fiharden::opaqueCopy(B, I);
  }

  // GV's address, loaded at B from @<GV>.fi.addr, made on first use. A
  // global of that name that isn't a root (the program's own) isn't reused:
  // LLVM gives the new root another name. Unnamed globals would share the
  // name, so each gets its own.
  // ponytail: after such a clash, each use gets a new root; a few bytes each.
  Value *rootOf(GlobalValue *GV, IRBuilderBase &B) {
    Module &M = *F.getParent();
    std::string Name = (GV->getName() + ".fi.addr").str();
    GlobalVariable *Addr = GV->hasName() ? M.getNamedGlobal(Name) : nullptr;
    if (!Addr || !Addr->hasPrivateLinkage() || !Addr->isConstant() ||
        !Addr->hasInitializer() || Addr->getInitializer() != GV)
      Addr = new GlobalVariable(M, GV->getType(), /*isConstant=*/true,
                                GlobalValue::PrivateLinkage, GV, Name);
    LoadInst *Root = B.CreateLoad(GV->getType(), Addr);
    nameAfter(Root, GV, ".root");
    return tag(Root);
  }

  // copy(C xor K) xor K, K = 0x55 in C's width; FP and pointers on their bits.
  static Value *constantRoot(IRBuilderBase &B, Constant *C,
                             const DataLayout &DL) {
    Type *T = C->getType();
    unsigned Bits = DL.getTypeSizeInBits(T);
    Constant *K = B.getInt(APInt(Bits, 0x55, /*isSigned=*/false,
                                 /*implicitTrunc=*/true));
    Value *X = B.CreateXor(B.CreateBitOrPointerCast(C, K->getType()), K);
    return B.CreateBitOrPointerCast(
        B.CreateXor(fiharden::opaqueCopy(B, X), K), T);
  }

  // Fills S from PN's incoming list as it is now. Each predecessor's shadow is
  // made once, at its end: a switch may reach PN twice from one block, and
  // both entries must be the same value. A dead predecessor keeps the
  // original value.
  void fill(PHINode *PN, PHINode *S) {
    SmallDenseMap<BasicBlock *, Value *, 4> Done;
    bool Same = true;
    for (unsigned I = 0, E = PN->getNumIncomingValues(); I != E; ++I) {
      BasicBlock *Pred = PN->getIncomingBlock(I);
      Value *V = PN->getIncomingValue(I);
      auto [It, New] = Done.try_emplace(Pred, V);
      if (New && !leftAlone(Pred)) {
        IRBuilder<> B(Pred->getTerminator());
        B.SetCurrentDebugLocation(PN->getDebugLoc());
        auto *C = dyn_cast<ConstantData>(V);
        It->second = C ? constantRoot(B, C, F.getDataLayout())
                       : shadowOf(V, B);
      }
      S->addIncoming(It->second, Pred);
      Same &= It->second == V;
    }
    if (!Same)
      return;

    // S would be PN again (say, invoke results merged by PN): a copy of PN is
    // a root instead, after the phis. A catchswitch block has no room for it.
    BasicBlock *BB = PN->getParent();
    Value *Copy = PN;
    if (auto Pos = BB->getFirstInsertionPt(); Pos != BB->end()) {
      IRBuilder<> B(BB, Pos);
      B.SetCurrentDebugLocation(PN->getDebugLoc());
      Copy = fiharden::opaqueCopy(B, PN);
      Shadow[PN] = Copy;
    } else {
      noShadow(PN, "no room for a copy in a catchswitch block");
      Shadow.erase(PN);
    }
    S->replaceAllUsesWith(Copy);
    S->eraseFromParent();
  }
};

} // namespace

bool fiharden::hardenDataflow(Function &F, Checker &C,
                              OptimizationRemarkEmitter &ORE) {
  return Dataflow(F, C, ORE).run();
}

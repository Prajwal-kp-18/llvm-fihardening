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
// (loops). Unreachable blocks are left alone. undef and poison operands are
// frozen first, in the original too: each use of undef may differ, and both
// chains must see the same value.
//
//===----------------------------------------------------------------------===//

#include "FIHarden.h"
#include "llvm/ADT/PostOrderIterator.h"
#include "llvm/ADT/Statistic.h"
#include "llvm/ADT/StringExtras.h"
#include "llvm/Analysis/OptimizationRemarkEmitter.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"

using namespace llvm;

#define DEBUG_TYPE "fi-harden"

STATISTIC(NumShadows, "Values given a shadow");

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

namespace {

// One function's shadows.
class Dataflow {
  Function &F;
  fiharden::Checker &C;
  OptimizationRemarkEmitter &ORE;
  DenseMap<Value *, Value *> Shadow; // only values with a shadow of their own
  SmallPtrSet<BasicBlock *, 4> Dead;

public:
  unsigned Shadows = 0; // values given a shadow other than themselves
  unsigned Checks = 0;

  Dataflow(Function &F, fiharden::Checker &C, OptimizationRemarkEmitter &ORE)
      : F(F), C(C), ORE(ORE) {}

  bool run() {
    // A naked function's body is asm, and its arguments can't be used.
    if (F.hasFnAttribute(Attribute::Naked)) {
      ORE.emit([&] {
        return OptimizationRemarkMissed(DEBUG_TYPE, "NoShadow", &F)
               << "@" << F.getName() << " has no shadows: naked function";
      });
      return false;
    }

    ReversePostOrderTraversal<Function *> RPOT(&F);
    SmallVector<BasicBlock *> Blocks(RPOT.begin(), RPOT.end());
    SmallPtrSet<BasicBlock *, 16> Live(Blocks.begin(), Blocks.end());
    for (BasicBlock &BB : F)
      if (!Live.contains(&BB))
        Dead.insert(&BB);
    bool Froze = freezeUndef(Blocks);

    // Collected first: the walk adds instructions.
    SmallVector<Instruction *> Program;
    for (BasicBlock *BB : Blocks)
      for (Instruction &I : *BB)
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

    for (Instruction *I : Program)
      if (!I->getType()->isVoidTy())
        set(I, build(I));

    for (Instruction *I : Program)
      if (auto *PN = dyn_cast<PHINode>(I))
        if (auto *S = cast_or_null<PHINode>(Shadow.lookup(PN)))
          fill(PN, S);

    NumShadows += Shadows;
    return Froze || Shadows;
  }

  // V's shadow, V itself if it has none. A global's address is loaded at B
  // from its root global, and a constant expression over globals rebuilt at B
  // over those loads.
  Value *shadowOf(Value *V, IRBuilderBase &B) {
    if (auto *GV = dyn_cast<GlobalValue>(V))
      return GV->isThreadLocal() ? GV : rootOf(GV, B);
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
    if (S == V)
      return;
    Shadow[V] = S;
    ++Shadows;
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

  // Replaces each scalar undef or poison operand with its own freeze, which
  // both chains then share: before the user, or at the end of a phi's
  // predecessor. Not in an EH pad (it must start its block), a freeze, or an
  // assume-like intrinsic (a lifetime marker takes an alloca or poison).
  bool freezeUndef(ArrayRef<BasicBlock *> Blocks) {
    bool Changed = false;
    for (BasicBlock *BB : Blocks)
      for (Instruction &I : *BB) {
        auto *II = dyn_cast<IntrinsicInst>(&I);
        if (I.isEHPad() || isa<FreezeInst>(I) ||
            (II && II->isAssumeLikeIntrinsic()))
          continue;
        for (Use &U : I.operands()) {
          Type *T = U->getType();
          if (!isa<UndefValue>(U) ||
              !(T->isIntOrPtrTy() || T->isFloatingPointTy()))
            continue;
          auto *PN = dyn_cast<PHINode>(&I);
          BasicBlock *Pred = PN ? PN->getIncomingBlock(U) : nullptr;
          if (Pred && leftAlone(Pred))
            continue;
          IRBuilder<> B(Pred ? Pred->getTerminator() : &I);
          B.SetCurrentDebugLocation(I.getDebugLoc());
          Value *Frozen = B.CreateFreeze(U);
          // Every entry from Pred must be the same value.
          if (PN)
            PN->setIncomingValueForBlock(Pred, Frozen);
          else
            U.set(Frozen);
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
    if (auto *Call = dyn_cast<CallInst>(I); Call && Call->isMustTailCall())
      return noShadow(I, "musttail call");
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

  // GV's address, loaded at B from @<GV>.fi.addr, made on first use.
  Value *rootOf(GlobalValue *GV, IRBuilderBase &B) {
    Module &M = *F.getParent();
    std::string Name = (GV->getName() + ".fi.addr").str();
    // Unnamed globals would share the name, so each gets its own.
    GlobalVariable *Addr = GV->hasName() ? M.getNamedGlobal(Name) : nullptr;
    if (!Addr)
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
      --Shadows;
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

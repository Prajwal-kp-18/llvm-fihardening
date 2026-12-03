# Design

How fi-harden works, why each part is the way it is, what was considered and left out, and what
it doesn't protect. The tests that pin a claim are named in parentheses;
[VERIFICATION.md](VERIFICATION.md) has the evidence beyond the lit suite.

## Overview

```
clang -O2 -fpass-plugin=FIHarden.so
  PipelineStart   KeepOutOfLine: marked functions get noinline
  ...             the whole IR pipeline: inliner, GVN, SimplifyCFG, ...
  OptimizerLast   fi-harden: select functions; per function C (dataflow), then A (branches), then B (compares)
  ...             globaldce, constmerge, cg-profile, rel-lookup-table-converter,
                  lower-comment-string, annotation-remarks
  backend         CodeGenPrepare, SelectionDAG, MachineCSE, branch folding, if-conversion
```

| File | Part |
|---|---|
| `lib/Selection.cpp` | Which functions to harden, and which instructions to leave alone |
| `lib/OpaqueCopy.cpp` | The opaque copy, the barrier everything else relies on |
| `lib/Check.cpp` | The check (compare, branch) and the function's trap block |
| `lib/DataflowDup.cpp` | Countermeasure C: shadows of values, checked where values leave the registers |
| `lib/BranchHardening.cpp` | Countermeasure A: re-check both edges of a conditional branch |
| `lib/CompareHardening.cpp` | Countermeasure B: check a compare's value against its inverse |
| `lib/FIHarden.cpp` | Options, the passes, and where they're registered in the pipeline |

`fi-harden` is a module pass because selection reads the module's `llvm.global.annotations`. It's
a *required* pass, so it also runs at `-O0` and on `optnone` functions. Three more passes test the
layers on their own: `fi-harden-skips` reports what the skip rules leave alone, `fi-harden-copies`
runs every compare on opaque copies, and `fi-harden-checks` turns hand-written
`fi.check(i1, i1)` calls into checks. Every decision is a remark: `Selected`, `Branch` and
`Compare` when something is hardened (and `Dataflow`, "data flow duplicated: N shadows, M
checks", per function), `Skipped` and `Switch` when it isn't (and `NoShadow` and `Unchecked`, for
a value C gave no shadow and an operand it couldn't check).

## Choosing what to harden

A function is hardened when it's marked `__attribute__((annotate("fi_harden")))`, named in the
`allowlist=` file, or when `all` is given. The allowlist has one IR name per line (mangled for
C++), `#` comments, and names missing from the module are fine, so one list serves every source
file. Declarations and the trap handler `fi_trap` are never hardened: a check in the handler
would trap into itself. (`selection.ll`)

Hardening is opt-in because real users harden `verify_pin`, not `printf`, and the overhead should
stay where the decisions are. GCC hardens every function; `all` does that here, mostly for testing.

Under clang, marked and allowlisted functions get `noinline` at PipelineStart. fi-harden runs
after the inliner, and once a marked function is inlined into an unmarked caller nothing marks
the instructions that came from it, so its decision would run unhardened there. A marked
`always_inline` function is an error, since it asks for the opposite. With `all` inlining is left
alone, because every caller is hardened too. (`inline.c`)

The countermeasures are listed by name (`branches`, `compares`, `dataflow`); naming none means all of them.
The allowlist is a pass parameter, not a `cl::opt`, because opt in LLVM 24 parses its options
before it loads plugins. Under clang the same parameters go through `-mllvm -fi-harden=a,b`.
(`params.ll`, `clang.c`)

## What countermeasures leave alone

A countermeasure never duplicates or re-evaluates, in order: EH pads, `invoke`, `callbr`,
`va_arg`, atomics, volatile accesses, compares whose operands have no opaque copy (vectors, values
over 64 bits), anything with side effects, and anything that reads or writes memory. Hardening must
not change what a fault-free run does, and the old pass broke programs exactly here: an atomic
increment ran twice, `va_arg` advanced twice, a volatile MMIO register was read twice, and a check
landed before a `landingpad`. The first seven are absolute; the one exception, for
ordinary loads, goes between them and the last two. A countermeasure never executes a load again,
except countermeasure C (below): a simple (non-volatile, non-atomic) load may be executed again,
and a simple store's location read back. A and B copy a loaded value; they never load it again.
(`test/defects/`)

Every skip emits a missed remark with its reason, so nothing is left out silently.
`-passes=fi-harden-skips` lists them for a whole file.

## Opaque copies

An opaque copy is `call iN asm sideeffect "", "=r,0"(iN %x)`: an empty asm whose output is tied to
its input register. It's GCC's `detach_value()` and OpenTitan's `launder32()`. No pass can prove a
copy equal to `%x` or to another copy, so a check that compares copies isn't folded to `true` or
merged with the original compare. (`opaque-copy.ll`)

- **Types.** Pointers go in as they are. Integers and floating point go in as an integer of
  power-of-two width, at least 8 bits: x86 can't allocate a register for an `i17`. Nothing over 64
  bits and no vectors: wider operands span several registers, and AArch64 didn't keep all of an
  `i128`. Compares on those are skipped with a remark.
- **`sideeffect`.** GCC's barrier isn't volatile. OpenTitan saw a non-volatile barrier merged during
  register allocation, so this one is. Without it, LLVM 23 still keeps every check, but schedules
  the copies away from them, and `compares.c`'s assembly checks fail.
- **It hides the output, not the input.** A pass that runs after a copy is inserted can still
  rewrite its operand. On the true edge of `br (a == b)`, GVN turns `copy(b)` into `copy(a)`, and
  the re-check then compares `a` with itself. That's why fi-harden runs after every IR
  optimisation. (`branches.ll`, prefix `LATE`)

Every barrier decision is in `OpaqueCopy.cpp`, so switching to something else (an intrinsic, say)
touches nothing else.

## The trap path

A check is a compare and a conditional branch to the function's trap block. There's no call on
the check path, so skipping one instruction can't disable it. The trap block is
`call @llvm.trap` followed by `unreachable`, which is legal because `llvm.trap` doesn't return. The
old pass put `unreachable` after a call that did return, so reaching it was UB and the optimiser
deleted the checks as dead. (`trap.ll`, `defects/11-unreachable.ll`)

`llvm.trap` lowers to `brk #1` on AArch64 and `udf` on Arm. With `trap=call`, the trap block first
calls `void fi_trap(void)` to log or reset; skipping that call, or returning from it, still reaches
the trap. [`runtime/fi_trap.c`](../runtime/fi_trap.c) is a reference handler that spins in two
loops, so one fault can't get it out. With `-g`, the trap block gets a line-0 location in the
function's scope, because a call to an `fi_trap` that has debug info needs one. (`debuginfo.c`)

There's one trap block per function, created on first use. GCC gives each check its own, but llc
tail-merges separate trap blocks into one anyway, and with one block, one per check or tail merging
off, llc -O2 keeps every compare and branch on AArch64 and Thumb-2. Merged checks are harmless
too. When a check falls through into another and both are just `cmp` + `bne` to the same trap,
Thumb-2 if-conversion makes them `cmp; it eq; cmpeq; bne` (AArch64: `ccmp; b.ne`), one branch for
both. Skipping it disables both checks, but a check matters only after a fault, so that takes two;
skipping the `cmpeq` leaves the first compare's flags. C's checks merge like this, and the audit
counts each. A and B put a check's copies in its block, where inline asm keeps it from being
predicated, so their checks keep a branch each. (`trap.ll`)

## Countermeasure A: conditional branches

After `br %c, T, F`, both edges are split. Each new block recomputes `%c` from opaque copies of its
operands and traps unless the result matches the edge: true on the way to `T`, false on the way to
`F`. It's GCC's `-fharden-conditional-branches`. It catches a skipped or inverted branch and a
corrupted flag, and it favours neither edge. (`branches.ll`, `branches.c`)

- The compare is re-emitted with the same predicate, so NaN needs no special case. Constant
  operands stay immediates.
- Any other condition (a load, a call, an argument, an `and` of compares) is checked through a copy
  of the `i1` itself. That still catches a skipped or inverted branch, but not a fault while
  computing the `i1`.
- Branches on a constant, or with the same block on both edges, have nothing to protect.
- `switch` is left alone with a remark, as GCC does: each case edge would need its own compare and
  the default edge one per case. `select` conditions are B's.

GCC copies the operands *before* the branch, because later optimisations "may use values inferred
from the compares". At OptimizerLast none run, so the copies stay on the edges, in the check
blocks, where if-conversion can't merge the checks.

In the backend, llc's SimplifyCFG hoists copies that both successors start with. That's harmless:
each of those checks continues to a successor of the original branch, never into another check.
Branch folding tail-merges identical check blocks (an unrolled loop's false edges can share one).
Each branch still reaches a re-check of the registers it compared, but there are fewer check
blocks in the binary than branches, which is why the audit counts decisions, not blocks.

At `-O2`, `a && b && c` reaches fi-harden as one `and` of compares, so A gives it the weaker
copied-`i1` check. Each compare in the `and` has a value use, so B checks it against its inverse.
With `branches` alone, a fault inside the condition (an AArch64 `ccmp` chain) goes unchecked.

## Countermeasure B: compares used as values

A compare whose result is used other than by a branch (returned, stored, a `select` condition, an
operand of an `and`) gets this right after it:

```llvm
%c      = icmp eq i32 %a, %b
%c.copy = opaque copy of %c          ; every non-branch user now reads this
%c.inv  = icmp ne i32 copy(%a), copy(%b)
%ok     = icmp eq i1 %c.copy, not(copy(%c.inv))
br i1 %ok, label %fi.ok, label %fi.trap
```

It's GCC's `-fharden-compares`. (`compares.ll`, `compares.c`)

- **Users read the copy.** Otherwise CodeGenPrepare sinks a fresh compare next to each user in
  another block. On AArch64, `return a == b` re-ran `cmp` + `cset` after the check, and skipping
  that `cset` went unchecked.
- **The check is "equal to the negated inverse", not "differs from the inverse".** For `i1`s
  they're the same, but the backend compares whole registers, often the very register that's
  returned, and only the first catches one left holding junk. With "differs", skipping the
  `and w0, w8, #1` that puts the boolean in the return register let a wrong PIN through on AArch64
  and Thumb-2. Fault injection found this (see VERIFICATION.md).
- **The inverse is negated through a copy.** Otherwise the backend folds the negation into the
  inverse compare, recomputes the original predicate, and a fault that zeroes both results passes.
- **NaN.** `getInversePredicate` gets NaN right: `olt`'s inverse is `uge`, so a NaN gives false,
  then true. Every FP predicate has an inverse in LLVM, so no FP compare is skipped for lack of one
  (GCC skips those when NaNs are honoured). The inverse keeps the compare's flags (`nnan`,
  `samesign`), so both lower the same way.
- **Branch uses stay A's**, and compares used only by branches are left to A, which runs first.
  A and B never check the same use, and A's re-checks aren't checked again.
- **Compares are processed last first.** Splitting a block after a compare then moves only the code
  up to the next check, not the rest of the block. A block of 16k compares took 12 s before this
  and takes 0.4 s now.

B protects computing the boolean and the register it's checked in. It doesn't protect moving the
value after the check, into another register or to memory: at `-O0` the result is stored to a
local and loaded back, and skipping that store or load still changes the outcome. That's data-flow
duplication's job: C.

## Countermeasure C: data flow

A and B recompute from the same operands, so a fault that corrupts an operand before the check
reaches the original and the re-check alike. C gives values a second, independently computed
*shadow* and traps unless the two are equal where a value leaves the function's registers. Not
every value gets one: "What's skipped" below lists the rest.
`FIHardenPass` runs C first, then A, then B; each hardens only the program's own instructions,
never another's shadows or checks. (`dataflow.ll`, `dataflow.c`)

Shadows, walking reachable blocks in reverse post-order (phis are created empty and filled at the
end, for loops):

| Value | Its shadow |
|---|---|
| Argument | Opaque copy, at entry |
| Simple load | The same load through the shadow address, right after the original |
| Instruction the skip rules accept (arithmetic, casts, compares, GEP, select, pure intrinsics, `extractvalue`/`insertvalue`) | A clone over the shadow operands |
| `phi` | A shadow `phi` of the incoming shadows |
| Call result, volatile or atomic load, `freeze`, `alloca`, anything else | Opaque copy of the result |
| FP instruction with `contract`, `reassoc` or `afn` | Opaque copy: the backend may fuse one chain and not the other |
| Constant operand | The constant itself; as a `phi` incoming, `copy(C xor K) xor K` |
| Address of a global | A load from a private constant global holding the address; none for a thread-local or `dllimport` global |
| `undef` or `poison` operand | Zero, in the original too |

An instruction whose operands are all their own shadows isn't cloned. Sync points, each checked
with `trapUnless(original == shadow)`:

| Where | Check |
|---|---|
| Simple store | Address before; after, a load through the shadow address equals the shadow value |
| Volatile or atomic store, `atomicrmw`, `cmpxchg` | Address and value before, no read-back |
| `musttail` call, `llvm.experimental.deoptimize` call | Each argument before; no result copy, since the `ret` must follow directly |
| Call (inline asm and memory intrinsics too) | Each argument before |
| `br`, `switch`, `indirectbr` | Condition or address |
| `ret` | The returned value |

Floating point compares as bits, so a NaN doesn't trap. A constant used at a sync point goes
through an opaque copy that the check and the use both read. A value with no shadow or a type C
can't compare (vector, aggregate, over 64 bits) gets a missed remark.

**Why the roots matter.** The backend merges identical work, so a shadow chain needs a root it
can't see as equal to the original: a re-load through another address, an opaque copy, or a
constant built differently. Checked with `llc -O2` on Thumb-2 and AArch64:

- A clone with the same operands is merged by DAG CSE and its check folds away.
- A re-load through an opaque address and a read-back after a store both stay (no forwarding).
- `@g + K`, opaque copy, `- K` doesn't build the address again: the backend materialises `@g` once
  and adds K. Loading the address from a private constant global does (`movw/movt` next to the
  original's `movw/movt`).
- `copy(1 xor 90) xor 90` builds `movs r1, #91` next to the original's `movs r0, #1`.

Decisions:

- **Re-load and read back stores** (nZDC), not copy-after-load (SWIFT). A copy reads the flipped
  register, so it misses a flipped load result; the read-back also catches a skipped store, the one
  skip C can't otherwise see. Memory itself isn't duplicated.
- **`undef` and `poison` become zero**, not a shared `freeze`. The backend lowers `freeze poison` to
  a copy of an `IMPLICIT_DEF`, so each reader can see a different register, and the check compared
  two of them. The differential test found this fault-free (dead-argument elimination passes
  `poison` for arguments the callee never reads); see VERIFICATION.md.
- **Intrinsic calls and invokes keep their constant operands** (`gc.statepoint` and patchpoint need
  them constant).
- **Functions with a `gc` attribute are skipped whole**, like naked ones: a moving collector
  wouldn't relocate C's pointer copies. Clang's C code never has one. So are functions with
  `llvm.localescape` after anything but an alloca: it must stay in the entry block, and a check
  before it would split it off. Clang puts it right after the allocas.
- **C doesn't check control flow**; A does. C alone isn't meant to stop a skipped branch.
- **Shadows aren't passed across calls.** Each hardened function starts from copies.
- **Default.** Naming no countermeasure applies A, B and C.
- **The audit counts C's checks.** The backend can merge two adjacent checks into one branch
  (`it eq; cmpeq; bne` on Thumb-2, `ccmp; b.ne` on AArch64), so each predicated compare right before
  a check that reads the flags (not `cbz` or `tbz`) counts one more. A single fault still can't pass: skipping the second compare leaves the
  first's flags. (`audit.c`)

## Running last, and surviving the backend

fi-harden runs at OptimizerLast, after every IR optimisation. In an experiment on LLVM 18, a
hand-written re-check run through `-O2` lost its meaning: the copies were hoisted into one, and GVN
replaced `b` with `a` on the edge where it knew `a == b`, so the "re-check" compared a copy of `a`
with `a`. With the same IR run only through `llc -O2`, the Thumb-2 output kept a genuine re-check.
(`branches.ll` `LATE` shows the GVN rewrite on LLVM 23.)

What still runs after it is pinned by `clang.c`: at `-O2`, `globaldce`, `constmerge`, `cg-profile`,
`rel-lookup-table-converter`, `lower-comment-string` and `annotation-remarks`; at `-O0`, only the
last two. None of them merges, folds or moves compares and branches. Then the backend:

| Backend step | What it would do to a check | Why it doesn't |
|---|---|---|
| SelectionDAG CSE, DAGCombine | Merge the re-check with the original, fold `x == x` | The copies are `INLINEASM` nodes it can't see through |
| CodeGenPrepare | Sink a fresh, unchecked compare next to a user | B's users read the checked copy |
| SimplifyCFG (in llc) | Hoist the copies both edges start with | Harmless, see A |
| Branch folding | Tail-merge identical check blocks and trap blocks | Each branch still reaches a re-check; the audit counts decisions |
| Thumb-2 if-conversion, AArch64 `ccmp` | Merge two checks into one predicated branch | It does merge C's, which is single-fault safe (see the trap path). A's and B's hold their copies, and inline asm can't be predicated |
| MachineCSE, register allocation | Merge identical copies | `sideeffect` asm |

`test/countermeasures/branches.c` and `compares.c`, and `test/binary/audit.c`, check the result in
AArch64 and Thumb-2 assembly and objects at `-O0` and `-O2`. Their `-O0` inputs drop `optnone`,
so llc optimises them: a check that survives in an `optnone` function could still be optimised
away in a real build. The old suite never noticed, because clang `-O0` marks every function
`optnone`; `optnone.ll` keeps the inputs free of it.

**LTO.** With `-flto`, the compile step's OptimizerLast is followed by link-time optimisation,
and link-time GVN turned the true edge's `copy(b)` into `copy(a)`. `-flto` and `-flto=thin` are
refused when something would be hardened; a file with nothing marked still builds. (`clang.c`)
Supporting LTO means hardening in the link step instead: ThinLTO's backend runs OptimizerLast,
while full LTO's link step has its own last extension point (FullLinkTimeOptimizationLast).

## The binary audit

`eval/audit.py` checks that every check the remarks promise is in the object file. Each `Branch`
remark promises two checks (both edges) and each `Compare` remark one. Per function, it counts
conditional branches (and predicated returns) with an outcome that reaches the trap (`brk #1` or
`udf`, through unconditional branches, the trap block's prologue and `bl fi_trap`). In a function
with `Branch` remarks, a decision whose two outcomes both reach a check first counts 2, even when
tail merging made several decisions share one check block. (Without A, C puts a check after most
branches, and that credit would count one twice; with A, a decision A didn't harden, such as a
lowered `switch`, can still get it.) Every other check counts 1. It fails if a function counts fewer
than promised, or is missing. It reads AArch64 and Arm objects only and refuses others, since on
another target none of its patterns would match and every check would look missing. (`audit.c`,
including objects that must fail it)

Simply counting branches to the trap doesn't work. llc tail-merges identical check blocks (in an
unrolled loop on Thumb-2, 9 branches shared 11 check instructions), `-O0` reaches the trap through a
`b` stub, Thumb-2 returns with `it ne; bxne lr` and falls through into the trap, and with
`trap=call` shrink-wrapping puts a prologue in the trap block.

It counts checks, not what they compare: a check weakened to compare a value with itself still
counts, which is why the assembly tests pin the shapes. It can't tell a check from the program's
own `__builtin_trap`, which can only make it count more.

## Considered and not done

| Idea | Why not, or not yet |
|---|---|
| Harden before the optimiser, as ASPIS does | GVN and SimplifyCFG undo the re-checks (see above) |
| Copy operands before the branch, as GCC does | Not needed at OptimizerLast, and copies on the edges keep each check's copies in its block |
| One trap block per check, as GCC does | llc tail-merges them anyway; one per function keeps every check |
| Call a handler and continue, as GlitchResistor does | Skipping the one `bl` disables the check; an inline trap has no call to skip |
| Re-check from volatile re-loads, as GlitchResistor does | Changes memory traffic (MMIO), covers loaded values only; opaque copies cover any value |
| Non-volatile asm barrier, as GCC uses | OpenTitan saw one merged during register allocation |
| Trap if the compare "differs from its inverse" | A skipped `and` left junk that still differed (see B) |
| Harden `switch` | Each case edge needs its own compare; left alone with a remark, as GCC does |
| Re-check each compare of an `&&` chain in A | B does it when `compares` is on; with `branches` alone it's open |
| Copies of vectors and values over 64 bits | Split into `i64` pieces if 128-bit compares (AArch64 `long double`) need hardening |
| Support `-flto` | Refused for now; harden in the link step to support it |
| Machine-level duplication after register allocation | `-fpass-plugin` only reaches the IR pipeline; this needs a pass in the target's codegen pipeline, an in-tree patch |
| An Alive2 proof that the fault-free hardened code refines the original | Not tried; the differential tests are the evidence instead |

## What it doesn't protect

- **One fault per run.** Each check is built to catch one fault. Two can defeat it: one to change
  the decision and one to skip the check's branch or the trap instruction. Double faults will be
  measured, not claimed.
- **Faults before the copies (A and B alone).** The re-check recomputes from the same operands. A
  fault that corrupts them earlier (a faulted load of a PIN digit, a corrupted argument) gives both
  the original and the re-check the same wrong input. C's shadows cover this, except in its windows.
- **Deoptimize.** A call to `llvm.experimental.deoptimize` gets no shadow, like `musttail`: its
  arguments are checked, its result isn't checked at the `ret`.
- **C's windows.** Five remain:
  - arguments before the entry copy, and call results before their copy;
  - a constant materialised once and used by both chains (a large immediate, outside phis);
  - faults in memory itself, which the threat model doesn't include;
  - two faults: one in the data and one to skip the check;
  - a value that is `poison` in a valid program and reaches a sync point (a stored `poison`):
    comparing it is UB in IR. Operands that are `undef` or `poison` in the source become zero, but
    one that turns up at run time isn't handled; the differential tests are the guard.
- **Memory shared with an interrupt handler, DMA or another thread.** C's re-loads and read-backs
  assume nothing else writes the location between a load and its re-load, or a store and its
  read-back. A write in between traps with no fault. Such a variable must be `volatile` or atomic
  (a data race in C11 otherwise, but common on bare metal): C copies those and doesn't read them
  again.
- **Addresses that aren't static.** A global's root is a read-only constant holding its link-time
  address. Under Arm ROPI or RWPI (`-fropi`, `-frwpi`) the code computes addresses relative to
  where the code or the data was loaded, the roots keep the link-time ones, and once they differ
  every hardened global access traps with no fault. Don't use `dataflow` there (name `branches`
  and `compares`; the default includes it). The IR doesn't record the relocation model, so C can't
  detect it.
- **Code that isn't marked.** Only marked functions are hardened. If an unmarked caller does
  `if (verify_pin(p)) grant();`, its branch is unprotected: mark the function that makes the
  decision.
- **What's skipped.** `switch` (for A and B), compares on vectors or values over 64 bits, and
  branch conditions that aren't compares (checked through a copy of the `i1` only). Without
  `dataflow`, a compare with an `undef` operand keeps it on both sides, and the backend may pick a
  different value for each (UB input anyway). C gives no shadow to a vector compare, a value it
  would copy whose type has no opaque copy (vectors, aggregates, over 64 bits), thread-local and
  `dllimport` addresses, the results of `invoke`, `callbr`, `musttail` calls and deoptimize,
  `swifterror` values, or anything computed only from values without a shadow; a sync point that
  reads one gets an `Unchecked` remark instead of a check. It skips naked functions, functions
  with a `gc` attribute and those with a late `llvm.localescape`. Vectors happen in ordinary code:
  at `-O2` on AArch64 and x86-64 the byte loop of `verify_pin` in
  [`test/binary/audit.c`](../test/binary/audit.c) is vectorised into one `<4 x i8>` compare of all
  four digits. A and B check only its reduced result. C checks none of it: the vector compare and
  the `freeze` after it get no shadow, so nothing computed from them does, and `verify_pin` gets 0
  of C's checks at AArch64 `-O2`. Thumb-2 has no vector unit, so the Cortex-M results don't hit
  this. The follow-up, with a differential-test run: copy the result of an instruction whose
  operands all lack shadows (which also covers thread-local addresses and `invoke` results'
  users), and let C clone vector compares, which needs shadows, not A and B's opaque copies.
- **Clones.** IPO clones, such as function specialisation and hot/cold splitting, would be
  unannotated and unhardened. None appeared in the test programs at `-O2` or `-O3`.
- **Side channels.** Computing a secret-dependent compare again, and its inverse, may leak more
  through power or EM (Cojocar, Papagiannopoulos and Timmers, CARDIS 2017). Out of scope, and not
  measured.
- **Not measured yet:** physical glitches and double faults. Simulated skips and register bit
  flips on a Cortex-M3, and the code-size and instruction overhead, are in
  [RESULTS.md](RESULTS.md).

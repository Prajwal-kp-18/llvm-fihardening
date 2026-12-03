# FI Hardening Pass for LLVM

Out-of-tree LLVM pass plugin that hardens security decisions in C code against fault-injection
attacks, by re-checking conditional branches and comparisons from opaque copies of their operands.

**Status: being rebuilt.** Countermeasures A (`branches`), B (`compares`) and C (`dataflow`) work, an audit
checks that every check reaches the object file on AArch64 and Thumb-2, differential tests show
hardening changes no fault-free run, and a fault simulator measures it on a Cortex-M3 against GCC's
flags and FISSC's hand-hardened VerifyPIN. [`docs/DESIGN.md`](docs/DESIGN.md) explains how it works
and why, [`docs/VERIFICATION.md`](docs/VERIFICATION.md) has the correctness evidence, and
[`docs/RESULTS.md`](docs/RESULTS.md) the fault-simulation results and overhead.

Blog: [Building fault-injection hardening in LLVM](https://prajwal-kp.vercel.app/blog/building-fault-injection-hardening-llvm)

## Threat model

| | |
|---|---|
| **Attacker** | Physical access to the device. Glitches clock or voltage, or fires an EM pulse or laser, at a chosen time. |
| **Fault models** | (a) **Instruction skip**: one instruction doesn't execute (then two). (b) **Register corruption**: a single bit-flip, or a set/reset of a register, after an instruction. (c) **Branch inversion**: a conditional branch goes the wrong way (a consequence of a and b). |
| **Assets** | Security decisions: PIN and password checks, signature-verification results, secure-boot decisions, loop counters in crypto code. |
| **Attacker wins when** | The program reaches a *bad outcome*, such as accepting a wrong PIN. "Some output differs" isn't a win; a crash or a detected fault (trap) is a loss for the attacker. |
| **Target** | Arm Cortex-M (Thumb-2). Developed on x86-64, also tested on AArch64. |
| **Out of scope** | Soft errors and silent-data-corruption rates (reliability), Spectre and other side channels, memory-safety bugs. |

Every claim this project makes is measured against these fault models on the final binary, not on
LLVM IR.

## Prior art

| | What it does | What this project reuses | What it does differently |
|---|---|---|---|
| **GCC** `-fharden-conditional-branches`, `-fharden-compares` (GCC 12+, [`gimple-harden-conditionals.cc`](https://gcc.gnu.org/git/?p=gcc.git;a=blob;f=gcc/gimple-harden-conditionals.cc)) | Runs late, just before RTL expansion. For each conditional branch, detaches the operands *before* the branch, splits both successor edges, and in each new block evaluates the *reversed* compare and traps if it disagrees with the edge taken. For a compare whose result is a value, computes the reversed compare and traps if both results are equal. "Detaching" is an empty `asm` whose output is tied to its input, so the compiler can't tell the copy equals the original. | The two check shapes, the detach barrier, and hardening after the optimisations that would undo it. | GCC detaches the operands before the branch, because "the compiler may use values inferred from the compares"; this project copies them on each edge and runs after every IR optimisation, where nothing uses that equality any more (a test shows GVN would). GCC gives each check its own trap block; this project uses one per function, since llc merges them anyway. GCC skips FP compares that have no inverse once NaNs are honoured; LLVM's `CmpInst::getInversePredicate` always has one (`oeq` ↔ `une`), so no FP compare is skipped for lack of one. GCC's barrier asm is not volatile; this project defaults to `asm sideeffect`, because OpenTitan saw a non-volatile barrier merged during register allocation. GCC hardens every function; this project hardens only the ones you mark. |
| **GlitchResistor** (UCSB, DSN 2021, [repo](https://github.com/ucsb-seclab/glitch_resistor)) | Legacy-PM passes at `EP_OptimizerLast`. For each conditional-branch edge, a block re-executes the condition's backward slice (the `icmp` and the loads feeding it, all made `volatile`) and calls a user-supplied `gr_glitch_detected()` on a mismatch. Also loop-guard re-checks, high-Hamming-distance constants, return-value and global-integrity protection, random delays. Opt-out per function. Validated with a ChipWhisperer-Lite on an STM32F0. | Inserting after IR optimisation; a re-check on each edge; its physical results as a comparison point. | On a mismatch GlitchResistor *calls* a handler and then continues to the protected block, so skipping that one `bl` defeats the check; this project branches to an inline trap. It doesn't make the program's own loads volatile; it re-checks from opaque register copies. Opt-in selection. New pass manager, so it works with `clang -fpass-plugin` on current LLVM (the legacy-PM extension points it uses no longer exist). |
| **ASPIS** (Politecnico di Milano, TODAES 2024, [repo](https://github.com/HEAPLab/ASPIS)) | New-PM plugins (LLVM 21) against soft errors: data duplication (EDDI, sEDDI, FDSC) and control-flow signatures (CFCSS, RASM, RACFED). Functions and globals are selected with `annotate("to_harden"/"exclude"/...)`, read from `llvm.global.annotations`. A driver script hardens `-O0` IR with `opt`, then optimises; mismatches call `DataCorruption_Handler`/`SigMismatch_Handler`. | Annotation-based selection read from `llvm.global.annotations`; its control-flow-signature passes as the reference if this project ever adds signatures. | Attacker fault model, not single-event upsets. Hardens *after* optimisation inside a normal `clang -O2` build, instead of before it through a separate script. Targeted re-checks of security decisions instead of duplicating all data. Inline trap instead of a handler call. |

## Contribution

The techniques aren't new. Reversed-condition re-checks ship in GCC and appear in GlitchResistor;
instruction and data duplication go back to EDDI and SWIFT. What this project adds is the
combination and the evidence: (1) Clang/LLVM parity with GCC's `-fharden-compares` and
`-fharden-conditional-branches`, as a plugin that runs inside an ordinary
`clang -O2 -fpass-plugin=…` build; (2) tests showing the checks survive the whole `-O2` IR
pipeline *and* the backend on AArch64 and Thumb-2, checked in the generated assembly; and (3) a
binary-level fault-simulation comparison against GCC's flags and the FISSC hand-hardened VerifyPIN
variants on the same Cortex-M target, reporting absolute counts of bad outcomes. Over GCC that's
Clang support plus published measurements; over GlitchResistor, checks that a single skipped call
can't disable, on the current pass manager; over ASPIS, an attacker fault model and hardening that
runs after optimisation instead of before it.

Point (2) is checked on every build, by the assembly tests and the binary audit. Point (3) has
first results in [`docs/RESULTS.md`](docs/RESULTS.md): on FISSC's VerifyPIN with one wrong digit,
no single instruction skip gets the PIN accepted with A (2 do with clang alone), as with GCC's
flags. The register bit flips that still get it accepted are data-flow faults, which A and B don't
claim to cover; with C added (A+B+C), none does, with either PIN.

### Known critiques

- **"Instruction duplication: leaky and not too fault-tolerant"** (Cojocar, Papagiannopoulos,
  Timmers, CARDIS 2017). They argue duplication protects weakly in practice and increases
  side-channel leakage. This project doesn't duplicate instructions to survive skips: it re-checks a
  decision with the *reversed* condition on opaque copies, so a fault has to produce two consistent
  wrong results to go unnoticed. It claims single-fault protection only, measures double faults
  separately, and leaves side-channel leakage out of scope as a stated cost.
- **"Is this a credible threat model for upstream LLVM?"** (asked of an Aug 2025 RFC for Arm32 skip-fault
  mitigation). The case rests on GCC already shipping the same reversed-condition checks "to detect
  some power-deprivation hardware attacks" (GCC 13 release notes), on binary-level evaluation
  against several fault models, and on claiming nothing the measurements don't show.

## Build

Needs LLVM 23 or newer; older versions are rejected at configure time. Point CMake at the LLVM you
want, since a plain `cmake` may find a different one:

```sh
cmake -S . -B build -G Ninja -DLLVM_DIR=/usr/lib/llvm-23/lib/cmake/llvm
ninja -C build
```

Run the tests (needs LLVM's `lit` and `FileCheck`, from the `llvm-23-tools` package):

```sh
ninja -C build check-fi
```

They include a differential test: random programs built with and without hardening must behave
the same. Its Csmith half runs when `csmith` is on `PATH`, and the fault-simulator test when Python
has `unicorn`, `capstone` and `pyelftools` (`pip install unicorn==2.1.2 capstone==6.0.0a11
pyelftools`; Ubuntu 24.04's `python3-unicorn` doesn't import on Python 3.12).

Or do all of that in Docker, which installs LLVM 23 from apt.llvm.org. CI runs this same build:

```sh
docker build -f docker-repro/Dockerfile -t fihardening .
```

## Usage

To harden a function, mark it and build with the plugin. Mark the function that makes the
decision: a branch in an unmarked caller isn't hardened.

```c
__attribute__((annotate("fi_harden"))) int verify_pin(const char *pin) { ... }
```

```sh
clang -O2 -fpass-plugin=build/FIHarden.so -Rpass=fi-harden -c in.c
opt -load-pass-plugin=build/FIHarden.so -passes='fi-harden<branches;compares;dataflow>' in.ll -S -o out.ll
```

`-Rpass=fi-harden` reports each hardened function, branch and compare.

`branches` re-checks both edges of every conditional branch in a hardened function: each edge
recomputes the condition from opaque copies and traps unless it matches the edge taken (GCC's
`-fharden-conditional-branches`). `compares` checks every compare whose result is used as a value
(returned, stored, a `select` condition, an operand of `&&`) against its inverse, recomputed from
opaque copies, and traps unless the result equals the inverse negated (GCC's `-fharden-compares`).
The value's users then read a copy of the checked result, so the backend can't recompute it
unchecked. A compare used only by branches is left to `branches`. `dataflow` gives the values in
a hardened function a second, independently computed shadow (a load is loaded again, a store read
back) and traps unless original and shadow are equal at stores, calls, branches and returns, so a
fault in an operand before a check shows up too. Some values get no shadow; see Limits.

Under clang, marked and allowlisted functions are kept out of line (`noinline`): hardening runs
after the inliner, and a copy inlined into an unmarked caller would go unhardened. A marked
`always_inline` function is an error. With `all`, inlining is left alone, since every caller is
hardened too. `-flto` is refused when there's something to harden: link-time optimisation runs
after the compile step's hardening and would weaken the checks.

| Parameter (`fi-harden<...>`, or `-mllvm -fi-harden=a,b` under clang) | Effect |
|---|---|
| `branches`, `compares`, `dataflow` | Countermeasures to apply. Naming none applies all three (A+B+C). |
| `all` | Harden every defined function, not only the marked ones. |
| `allowlist=<file>` | Also harden the functions named in `<file>`: one IR name per line, mangled for C++. |
| `trap=call` | A failed check calls `void fi_trap(void)` before it traps, to log or reset; [`runtime/fi_trap.c`](runtime/fi_trap.c) is a reference. Skipping the call or returning from it still traps. |

A failed check branches to the function's trap block, `llvm.trap` (`brk` on AArch64, `udf` on Arm):
the check path itself is a compare and a branch, with no call to skip.

The trap handler `fi_trap` is never hardened. Add `-pass-remarks=fi-harden` (opt)
or `-Rpass=fi-harden` (clang) to see what was hardened, and `-pass-remarks-missed=fi-harden` /
`-Rpass-missed=fi-harden` to see what was left alone and why. `-passes=fi-harden-skips` lists every
instruction countermeasures must leave alone: atomics, volatile accesses, EH pads,
`invoke`/`callbr`, `va_arg`, compares on vectors or on values over 64 bits, and anything with side
effects or memory access. `-passes=fi-harden-copies` runs every compare on opaque copies of its
operands (`asm sideeffect "", "=r,0"`), the barrier that keeps checks from being folded away, and
`-passes=fi-harden-checks` turns each `call void @fi.check(i1 %cond, i1 %expected)` into a check.

To check that the backend kept every check, audit the object against its remarks. The audit reads
AArch64 and Arm (Thumb-2) objects, so build for one of them (or `--target=thumbv7m-none-eabi`):

```sh
clang --target=aarch64-linux-gnu -O2 -fpass-plugin=build/FIHarden.so -c in.c -o in.o \
  -fsave-optimization-record -foptimization-record-file=in.opt.yaml
eval/audit.py in.o in.opt.yaml
```

It counts, per function, the checks still in the disassembly (`llvm-objdump` on `PATH`): both edges
of every hardened branch, sharing tail-merged check blocks, and one per hardened compare. It fails if
any is missing, and refuses an object for another architecture. It counts checks, not what they
compare; the asm tests in `test/` pin that.

```
lib/            pass plugin sources
runtime/        reference fi_trap handler for trap=call
eval/           binary audit, differential tests, fault injection, corpus runs,
                fault simulator and its campaigns (eval/cm: bare-metal Cortex-M harness)
docs/           design, verification and results
test/           lit + FileCheck tests: plugin/ (options, selection, clang), primitives/ (opaque
                copies, trap path), countermeasures/ (A, B, C), binary/ (audit, fault simulator,
                differential tests), defects/ (old bugs)
docker-repro/   reproducible build, also used by CI
```

## Limits

What the tests show, and no more ([`docs/DESIGN.md`](docs/DESIGN.md#what-it-doesnt-protect) has
the details):

- **One fault per run.** Each check catches one fault; two can defeat it (change the decision, then
  skip the check). Double faults aren't measured yet.
- **Windows that remain.** C leaves five: arguments before their entry copy and call results
  before theirs, a constant materialised once and used by both chains, faults in memory itself, two
  faults (data, then the check), and a `poison` that appears at run time and reaches a sync point.
  A and B alone share their operands, so a faulted load of a PIN digit feeds both the same value.
  [`docs/DESIGN.md`](docs/DESIGN.md#what-it-doesnt-protect) lists them.
- **Only marked functions.** Unmarked callers, `switch`, compares on vectors or values over 64
  bits, and IPO clones of marked functions aren't hardened; `-flto` is refused. At `-O2` on AArch64
  and x86-64 a byte-by-byte PIN loop is vectorised: A and B check only its reduced result, and C
  none of it (`verify_pin` in [`test/binary/audit.c`](test/binary/audit.c) gets 0 of C's checks at
  AArch64 `-O2`).
- **Values C doesn't shadow.** A vector compare, a value C would copy whose type has no opaque copy
  (vectors, aggregates, over 64 bits), thread-local and `dllimport` addresses, `invoke` results, and
  anything computed only from values without a shadow, such as the chain after a vectorised loop's
  compare. A check that would read one gets a missed remark instead (`-Rpass-missed=fi-harden`).
  The follow-up: copy the result of an instruction whose operands all lack shadows, and let C
  clone vector compares.
- **Static addresses only.** C's roots hold each global's link-time address in a read-only
  constant. Don't use `dataflow` with Arm ROPI or RWPI (`-fropi`, `-frwpi`): once the code or data
  is loaded away from its link address, the shadow's address differs from the one the code
  computes, and every hardened global access traps with no fault. The IR doesn't record the
  relocation model, so C can't refuse it; name `branches,compares` there, since the default
  includes `dataflow`.
- **Memory shared with interrupts, DMA or threads.** C's re-loads and read-backs assume no one
  writes the location between a load and its re-load, or a store and its read-back. Make a
  variable shared with an interrupt handler, DMA or another thread `volatile` or atomic: C copies
  those and doesn't read them again. Otherwise a write in between traps with no fault.
- **Side channels.** Recomputing a secret-dependent compare may leak more through power or EM
  (Cojocar et al., CARDIS 2017). Out of scope, and not measured.
- **Physical faults** aren't measured; simulated ones on a Cortex-M3 are
  ([`docs/RESULTS.md`](docs/RESULTS.md)). With every function of an Embench kernel hardened, A+B
  costs 15 to 65% more code and 0 to 22% more instructions, and A+B+C 199 to 349% more code and 133
  to 230% more instructions.

License: [MIT](LICENSE)

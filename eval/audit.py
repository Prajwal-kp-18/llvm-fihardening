#!/usr/bin/env python3
"""Binary audit: did every check fi-harden inserted reach the object file?

usage: audit.py OBJECT REMARKS.yaml

REMARKS.yaml is clang's -fsave-optimization-record output for OBJECT. Each
hardened branch (remark Branch) promises a check on both edges, each hardened
compare (remark Compare) one check. The audit disassembles OBJECT with
llvm-objdump and, per function, counts the checks still there:

- A check is a conditional branch (or predicated return) with an outcome that
  reaches the trap: brk #0x1 on AArch64, udf #254 (trap) on Thumb-2, through
  unconditional branches and the trap block's own prologue and bl fi_trap.
- In a function with Branch remarks, any other conditional branch is a
  decision. If both its outcomes reach a check before any other branch, call
  or return, it was re-checked on both edges: it counts 2. llc tail-merges
  identical check blocks, so several decisions can share one; each still
  counts 2. Without A, C's checks put a check after most branches, and this
  credit would count a shared one twice. With A, a decision it didn't harden
  (a lowered switch) can still be credited.
- Every other check (a compare's) counts 1.
- A check merged with its neighbours counts them too: if-conversion can turn
  two adjacent checks into `cmp; it eq; cmpeq; bne trap`, and conditional
  compares into `cmp; ccmp ..., eq; b.ne trap`. Each predicated compare right
  before a check that reads the flags (not cbz or tbz; walking back over it*
  instructions) counts 1 more. That is still single-fault safe: skipping the
  second compare leaves the first one's flags, so a fault needs a second one
  to pass.

Countermeasure C promises one check per Checks of its Dataflow remark.

It fails if a function counts fewer than its remarks promise, or a hardened
function is missing. It reads AArch64 and Arm (Thumb-2) objects only, and
refuses others (such as clang's default x86-64) rather than report every
check missing. It counts checks, not what they compare: one weakened to
compare a value with itself still counts, so the asm tests in test/ pin the
shapes. And it can't tell a check from the program's own __builtin_trap,
which can only make it count more.
"""

import re
import subprocess
import sys

CC = r"(eq|ne|hs|cs|lo|cc|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)"
CONDITIONAL = re.compile(rf"(b\.{CC}|b{CC}(\.w)?|cbn?z|tbn?z|bx{CC}|pop{CC}(\.w)?)$")
JUMP = re.compile(r"b(\.w)?$")
TRAP = re.compile(r"brk$|trap$")
PREDICATED = re.compile(rf"(cm[pn]{CC}(\.w)?|ccm[pn])$")
TARGET = re.compile(r"0x([0-9a-f]+) <")
SITES = {"Branch": 2, "Compare": 1}


def promised(remarks):
    """{function: checks its fi-harden remarks promise}, and the functions
    with Branch remarks (A's)."""
    want, branchy = {}, set()
    for doc in open(remarks).read().split("\n--- "):
        keys = dict(re.findall(r"^(Pass|Name|Function):\s+'?([^'\n]*)'?$", doc, re.M))
        checks = re.search(r"^  - Checks:\s+'?(\d+)", doc, re.M)
        if keys.get("Pass") == "fi-harden" and "Function" in keys:
            fn = keys["Function"]
            n = int(checks[1]) if keys["Name"] == "Dataflow" and checks else SITES.get(keys["Name"], 0)
            want[fn] = want.get(fn, 0) + n
            if keys["Name"] == "Branch":
                branchy.add(fn)
    return want, branchy


def disassemble(obj):
    """{function: [(address, mnemonic, operands, relocation)]}."""
    out = subprocess.run(["llvm-objdump", "-d", "-r", "--no-show-raw-insn", obj],
                         capture_output=True, text=True, check=True).stdout
    # The patterns above are Arm's; on another target nothing would match and
    # every check would look missing.
    fmt = re.search(r"file format (\S+)", out)
    fmt = fmt[1] if fmt else "unknown"
    if not re.search(r"arm|aarch64", fmt):
        sys.exit(f"{obj}: can't audit {fmt} objects: only AArch64 and Arm (Thumb-2)")
    funcs, insns = {}, None
    for line in out.splitlines():
        if m := re.match(r"[0-9a-f]+ <(.+)>:$", line):
            insns = funcs[m[1]] = []
        elif insns and (m := re.match(r"\s+[0-9a-f]+:\s+R_\S+\s+(\S+)", line)):
            insns[-1][3] = m[1]
        elif insns is not None and (m := re.match(r"\s+([0-9a-f]+):\s+(\S+)\s*(.*)", line)):
            insns.append([int(m[1], 16), m[2], m[3], ""])
    return funcs


def count(insns, decisions):
    """Checks in one function, counted as the module docstring says; decisions
    if A hardened its branches."""
    at = {a: i for i, (a, *_) in enumerate(insns)}

    def target(i):
        m = TARGET.findall(insns[i][2])
        return int(m[-1], 16) if m and int(m[-1], 16) in at else None

    def transfers(i):
        mn, ops = insns[i][1], insns[i][2]
        return (CONDITIONAL.match(mn) or JUMP.match(mn) or mn in ("ret", "br", "bl", "blr", "blx")
                or (mn == "bx") or (mn.startswith("pop") and "pc" in ops))

    def walk(addr, stop):
        """The index where straight-line code from addr meets stop or a transfer."""
        seen = set()
        while addr in at and addr not in seen:
            seen.add(addr)
            i = at[addr]
            mn = insns[i][1]
            if stop(i):
                return i
            if JUMP.match(mn) and target(i) is not None:
                addr = target(i)
            elif mn == "bl" and "fi_trap" in insns[i][2] + insns[i][3]:
                addr = insns[i + 1][0] if i + 1 < len(insns) else None
            elif transfers(i):
                return i
            else:
                addr = insns[i + 1][0] if i + 1 < len(insns) else None
        return None

    def outcomes(i):
        nxt = insns[i + 1][0] if i + 1 < len(insns) else None
        return [target(i), nxt]

    def reaches_trap(addr):
        i = walk(addr, lambda i: bool(TRAP.match(insns[i][1])))
        return i is not None and bool(TRAP.match(insns[i][1]))

    conditional = [i for i, x in enumerate(insns) if CONDITIONAL.match(x[1])]
    checks = {i for i in conditional if any(reaches_trap(a) for a in outcomes(i))}
    reached, covered = set(), 0
    for i in conditional:
        if i in checks or not decisions:
            continue
        firsts = [walk(a, lambda j: CONDITIONAL.match(insns[j][1])) for a in outcomes(i)]
        if all(j in checks for j in firsts):
            covered += 1
            reached.update(firsts)
    merged = 0
    for i in checks:
        if re.match(r"[ct]bn?z$", insns[i][1]):
            continue
        j = i - 1
        while j >= 0 and insns[j][1].startswith("it"):
            j -= 1
        while j >= 0 and PREDICATED.match(insns[j][1]):
            merged += 1
            j -= 1
            while j >= 0 and insns[j][1].startswith("it"):
                j -= 1
    return 2 * covered + len(checks - reached) + merged


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    (want, branchy), funcs = promised(sys.argv[2]), disassemble(sys.argv[1])
    if not want:
        sys.exit(f"no fi-harden remarks in {sys.argv[2]}")
    failed = False
    for fn, n in sorted(want.items()):
        got = count(funcs[fn], fn in branchy) if fn in funcs else None
        ok = got is not None and got >= n
        failed |= not ok
        print(f"{'ok  ' if ok else 'FAIL'} {fn}: {n} promised, "
              f"{'missing from the object' if got is None else f'{got} found'}")
    sys.exit(failed)


if __name__ == "__main__":
    main()

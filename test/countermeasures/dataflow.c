// Countermeasure C's shadows must survive the backend (DAG CSE, MachineCSE,
// store-to-load forwarding) on AArch64 and Thumb-2, or a check compares a
// value with itself and folds away. Pinned per function: reload keeps two
// loads on different bases, put reloads after its store, get builds the
// address of g twice (g and .Lg.fi.addr), phi keeps its constant root
// (copy(1 ^ 0x55) ^ 0x55, so 84 and an xor with 85, an immediate on Thumb-2
// and a mov on AArch64). Each function keeps its trap.
// RUN: clang --target=aarch64-linux-gnu -O2 -fpass-plugin=%fi_plugin -mllvm -fi-harden=dataflow -S -o - %s | FileCheck %s --check-prefix=A64
// RUN: clang --target=thumbv7m-none-eabi -O2 -fpass-plugin=%fi_plugin -mllvm -fi-harden=dataflow -S -o - %s | FileCheck %s --check-prefix=T2

int g;
void ext(void);

__attribute__((annotate("fi_harden")))
int reload(const int *p) { return *p + 1; }
// A64-LABEL: reload:
// The shadow pointer is a register copy; the shape below (mov, then the two
// loads) is the backend's, the property is that the loads use different bases.
// A64:         mov [[B2:x[0-9]+]], x0
// A64:         ldr w{{[0-9]+}}, [x0]
// A64:         ldr w{{[0-9]+}}, [[[B2]]]
// A64:         brk #0x1
// T2-LABEL: reload:
// T2:          mov [[B2:r[0-9]+]], r0
// T2:          ldr r{{[0-9]+}}, [r0]
// T2:          ldr r{{[0-9]+}}, [[[B2]]]
// T2:          .inst.n 0xdefe

__attribute__((annotate("fi_harden")))
void put(int *p, int v) { *p = v; }
// A64-LABEL: put:
// A64:         str w{{[0-9]+}}, [x{{[0-9]+}}]
// A64:         ldr w{{[0-9]+}}, [x{{[0-9]+}}]
// A64:         ret
// A64:         brk #0x1
// T2-LABEL: put:
// T2:          str r{{[0-9]+}}, [r{{[0-9]+}}]
// T2:          ldr r{{[0-9]+}}, [r{{[0-9]+}}]
// T2:          .inst.n 0xdefe

__attribute__((annotate("fi_harden")))
int get(void) { return g; }
// A64-LABEL: get:
// A64-DAG:     adrp {{x[0-9]+}}, g
// A64-DAG:     adrp {{x[0-9]+}}, .Lg.fi.addr
// A64:         brk #0x1
// T2-LABEL: get:
// T2-DAG:      movw {{r[0-9]+}}, :lower16:g
// T2-DAG:      movw {{r[0-9]+}}, :lower16:.Lg.fi.addr
// T2:          .inst.n 0xdefe

__attribute__((annotate("fi_harden")))
int phi(int c, int a) { int r = 1; if (c) { ext(); r = a; } return r; }
// A64-LABEL: phi:
// A64:         mov w{{[0-9]+}}, #84
// A64:         mov w{{[0-9]+}}, #85
// A64:         eor w{{[0-9]+}}, w{{[0-9]+}}, w{{[0-9]+}}
// A64:         brk #0x1
// T2-LABEL: phi:
// T2:          movs r{{[0-9]+}}, #84
// T2:          eor {{.*}}#85
// T2:          .inst.n 0xdefe

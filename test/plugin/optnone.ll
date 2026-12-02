; Test inputs don't carry optnone unless the test says why: llc doesn't
; optimise an optnone function, so a check that survives in a test could
; still be optimised away in a real -O2 build. The old suite never noticed,
; because clang -O0 marks every function optnone.
; Hand-written IR, anywhere under test/: none at all.
; RUN: not grep -rnE --include='*.ll' '^(attributes|define) .*optnone' %S/..
; clang -O0 adds optnone unless -disable-O0-optnone. Only clang.c keeps it, to
; show fi-harden still runs on optnone functions.
; RUN: grep -rE --include='*.c' 'RUN: +clang .*-O0 ' %S/.. | grep -v disable-O0-optnone | FileCheck %s
; CHECK-NOT: RUN{{:}}
; CHECK:     clang.c:// RUN{{:}} clang -O0 -fpass-plugin
; CHECK-NOT: RUN{{:}}

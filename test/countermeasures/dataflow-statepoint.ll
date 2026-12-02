; Countermeasure C around calls whose shape the verifier constrains. Apart
; from dataflow.ll because Thumb-2 can't lower a statepoint, and
; llvm.experimental.deoptimize lowers to one.
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>,verify' -S %s | FileCheck %s
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>' \
; RUN:   -pass-remarks-missed=fi-harden -disable-output %s 2>&1 \
; RUN:   | FileCheck %s --check-prefix=REMARK --implicit-check-not='not checked'
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;branches;compares;dataflow>' %s \
; RUN:   | llc -O2 -mtriple=aarch64-linux-gnu -o /dev/null

declare void @func()
declare i32 @__gxx_personality_v0(...)
declare i32 @llvm.experimental.deoptimize.i32(...)

; Like a musttail call, a deoptimize must be followed by its ret: its
; arguments are checked before it, and nothing goes after it.
; REMARK:      call has no shadow: deoptimize call
; REMARK-NEXT: ret operand 0 not checked: no shadow
; CHECK-LABEL: @deopt(
; CHECK:       icmp eq i32 %a, %a.copy
; CHECK:       %r = call i32 (...) @llvm.experimental.deoptimize.i32(i32 %a) [ "deopt"(i32 %a) ]
; CHECK-NEXT:  ret i32 %r
define i32 @deopt(i32 %a) {
  %r = call i32 (...) @llvm.experimental.deoptimize.i32(i32 %a) [ "deopt"(i32 %a) ]
  ret i32 %r
}

; An invoked intrinsic keeps its constants, as a called one does: a
; statepoint's counts of transition and deopt arguments must stay constants
; (they aren't immarg), and so does its target.
; REMARK:      invoke operand 2 not checked: constant of an intrinsic or asm
; REMARK-NEXT: invoke operand 5 not checked: constant of an intrinsic or asm
; REMARK-NEXT: invoke operand 6 not checked: constant of an intrinsic or asm
; (A relocate's clone would be itself, an invoke's result has no copy.)
; REMARK:      ret operand 0 not checked: no shadow
; CHECK-LABEL: @sp_invoke(
; CHECK:       invoke token {{.*}} @llvm.experimental.gc.statepoint.p0(i64 0, i32 0, ptr elementtype(void ()) @func, i32 0, i32 0, i32 0, i32 0) [ "gc-live"(ptr addrspace(1) %p) ]
define ptr addrspace(1) @sp_invoke(ptr addrspace(1) %p) gc "statepoint-example" personality ptr @__gxx_personality_v0 {
entry:
  %tok = invoke token (i64, i32, ptr, i32, i32, ...) @llvm.experimental.gc.statepoint.p0(i64 0, i32 0, ptr elementtype(void ()) @func, i32 0, i32 0, i32 0, i32 0) [ "gc-live"(ptr addrspace(1) %p) ]
          to label %ok unwind label %lp
ok:
  %q = call ptr addrspace(1) @llvm.experimental.gc.relocate.p1(token %tok, i32 0, i32 0)
  ret ptr addrspace(1) %q
lp:
  %l = landingpad token cleanup
  ret ptr addrspace(1) null
}

; A patchpoint's target too.
; REMARK:      invoke operand 2 not checked: constant of an intrinsic or asm
; REMARK:      ret operand 0 not checked: no shadow
; CHECK-LABEL: @pp_invoke(
; CHECK:       invoke i64 {{.*}} @llvm.experimental.patchpoint.i64(i64 1, i32 20, ptr inttoptr (i64 4660 to ptr), i32 1, i64 %a)
define i64 @pp_invoke(i64 %a) personality ptr @__gxx_personality_v0 {
entry:
  %r = invoke i64 (i64, i32, ptr, i32, ...) @llvm.experimental.patchpoint.i64(i64 1, i32 20, ptr inttoptr (i64 4660 to ptr), i32 1, i64 %a)
          to label %ok unwind label %lp
ok:
  ret i64 %r
lp:
  %l = landingpad { ptr, i32 } cleanup
  ret i64 0
}

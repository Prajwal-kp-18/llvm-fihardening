; Countermeasure C around a catchswitch, which must start its block: nothing
; goes before it or after it. Apart from dataflow.ll because a phi in a
; catchswitch block lowers only on Windows (funclet EH).
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>,verify' -S %s | FileCheck %s
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>' \
; RUN:   -pass-remarks-missed=fi-harden -disable-output %s 2>&1 | FileCheck %s --check-prefix=REMARK
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>' %s \
; RUN:   | llc -O0 -mtriple=aarch64-pc-windows-msvc -o /dev/null

; REMARK: phi has no shadow: no room for a copy in a catchswitch block

declare { i32, i32 } @pair()
declare void @ext2()
declare i32 @__CxxFrameHandler3(...)

; %p's incoming from the catchswitch keeps the constant, so %p would be its own
; shadow: it's copied instead. %q would be too, and its block has no room.
; CHECK-LABEL: @catchsw(
; CHECK:       %q = phi i32 [ %r, %entry ]
; CHECK-NEXT:  %cs = catchswitch
; CHECK:       %p = phi i32 [ 5, %dispatch ]
; CHECK-NEXT:  %cp = catchpad
; CHECK-NEXT:  %p.copy = call i32 asm sideeffect "", "=r,0"(i32 %p)
; CHECK:       %x.shadow = phi i32 [ {{%[0-9]+}}, %entry ], [ %p.copy, %handler ]
define i32 @catchsw() personality ptr @__CxxFrameHandler3 {
entry:
  %s = call { i32, i32 } @pair()
  %r = extractvalue { i32, i32 } %s, 0
  invoke void @ext2() to label %done unwind label %dispatch
dispatch:
  %q = phi i32 [ %r, %entry ]
  %cs = catchswitch within none [label %handler] unwind to caller
handler:
  %p = phi i32 [ 5, %dispatch ]
  %cp = catchpad within %cs [ptr null, i32 64, ptr null]
  catchret from %cp to label %done
done:
  %x = phi i32 [ 0, %entry ], [ %p, %handler ]
  ret i32 %x
}

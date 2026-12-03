; Countermeasure C: every value gets a second copy computed independently of
; it (a re-load, a clone over its operands' shadows, an opaque copy, a shadow
; phi), from roots the backend can't see as equal to the original, and checks
; compare the two where the value leaves the function's registers: stores,
; calls, branches and returns.
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>,verify' -S %s | FileCheck %s
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>' -pass-remarks=fi-harden \
; RUN:   -pass-remarks-missed=fi-harden -disable-output %s 2>&1 \
; RUN:   | FileCheck %s --check-prefix=REMARK --implicit-check-not='not checked'
; A and B leave C's checks and shadows alone, and every kind lowers on both
; targets with all three.
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;branches;compares;dataflow>,verify' \
; RUN:   -S %s | FileCheck %s --check-prefix=ALL3
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;branches;compares;dataflow>' %s \
; RUN:   | llc -O2 -mtriple=aarch64-linux-gnu -o /dev/null
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;branches;compares;dataflow>' %s \
; RUN:   | llc -O2 -mtriple=thumbv7m-none-eabi -o /dev/null
; No check reads an IMPLICIT_DEF (@poison_arg).
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>' %s \
; RUN:   | llc -O2 -mtriple=thumbv7m-none-eabi -stop-after=finalize-isel -o - \
; RUN:   | FileCheck %s --check-prefix=MIR

; A global's address is loaded from a private constant global, one per global.
; None for a thread-local global (its address isn't a link-time constant), a
; dllimport one (the code reads its address from the import table; a root
; would hold the import thunk's, or a symbol the linker doesn't define), an
; intrinsic, or a constant argument of an intrinsic.
; A program global with a root's name isn't taken for one: @h gets a root of
; its own.
; CHECK: @h.fi.addr = global ptr null
; CHECK: @g.fi.addr = private constant ptr @g
; CHECK-NOT: @tls.fi.addr
; CHECK-NOT: @imp.fi.addr
; CHECK-NOT: @impv.fi.addr
; CHECK-NOT: @llvm.umax.i32.fi.addr
; CHECK-NOT: @escaper.fi.addr
; CHECK: @h.fi.addr.{{[0-9]+}} = private constant ptr @h

; REMARK-NOT: has no shadow
; REMARK: argument %v has no shadow: no opaque copy of its type
; REMARK: ret operand 0 not checked: no opaque copy of its type
; REMARK: invoke has no shadow: result of a terminator
; REMARK: ret operand 0 not checked: no shadow
; REMARK: call has no shadow: musttail call
; REMARK: ret operand 0 not checked: no shadow
; REMARK: argument %err has no shadow: swifterror
; REMARK: alloca has no shadow: swifterror
; REMARK: @naked has no shadows: naked function
; REMARK: @esc has no shadows: llvm.localescape after an instruction that isn't an alloca

@g = global [2 x i32] zeroinitializer
@tls = thread_local global i32 0
@impv = external dllimport global i32
@h = global i32 42
@h.fi.addr = global ptr null

declare i32 @ext(i32)
declare void @ext2(i32, i32)
declare i32 @mt2(i32)
declare ptr @extp()
declare dllimport void @imp()
declare i32 @__gxx_personality_v0(...)

; Arguments are copied at entry; arithmetic is cloned over the shadows, and a
; constant operand stays an immediate.
; CHECK-LABEL: @arith(
; CHECK:       %a.copy = call i32 asm sideeffect "", "=r,0"(i32 %a)
; CHECK:       %b.copy = call i32 asm sideeffect "", "=r,0"(i32 %b)
; CHECK:       %s = add i32 %a, %b
; CHECK-NEXT:  %s.shadow = add i32 %a.copy, %b.copy, !fi.shadow
; CHECK:       %t = mul i32 %s, 3
; CHECK-NEXT:  %t.shadow = mul i32 %s.shadow, 3, !fi.shadow
define i32 @arith(i32 %a, i32 %b) {
  %s = add i32 %a, %b
  %t = mul i32 %s, 3
  ret i32 %t
}

; A simple load is executed again through the shadow address: same type and
; alignment, none of the original's metadata.
; CHECK-LABEL: @load(
; CHECK:       %v = load i32, ptr %p, align 2, !invariant.load
; CHECK-NEXT:  %v.shadow = load i32, ptr %p.copy, align 2, !fi.shadow
define i32 @load(ptr %p) {
  %v = load i32, ptr %p, align 2, !invariant.load !{}
  ret i32 %v
}

; Each use of a global loads its address from the root global; a constant
; expression over it is rebuilt as an instruction.
; CHECK-LABEL: @global(
; CHECK:       %v = load i32, ptr @g
; CHECK-NEXT:  %g.root = load ptr, ptr @g.fi.addr
; CHECK-NEXT:  %v.shadow = load i32, ptr %g.root
; CHECK:       %w = load i32, ptr getelementptr inbounds (i8, ptr @g, i64 4)
; CHECK-NEXT:  %g.root1 = load ptr, ptr @g.fi.addr
; CHECK-NEXT:  [[GEP:%[0-9]+]] = getelementptr inbounds i8, ptr %g.root{{[0-9]*}}, i64 4
; CHECK-NEXT:  %w.shadow = load i32, ptr [[GEP]]
define i32 @global() {
  %v = load i32, ptr @g
  %w = load i32, ptr getelementptr inbounds (i8, ptr @g, i64 4)
  %s = add i32 %v, %w
  ret i32 %s
}

; CHECK-LABEL: @collide(
; CHECK:       %v = load i32, ptr @h
; CHECK-NEXT:  %h.root = load ptr, ptr @h.fi.addr.{{[0-9]+}}
; CHECK-NEXT:  %v.shadow = load i32, ptr %h.root
define i32 @collide() {
  %v = load i32, ptr @h
  ret i32 %v
}

; A pure intrinsic is cloned: its arguments get shadows, not the callee, and an
; immarg stays the immediate.
; CHECK-LABEL: @intrinsic(
; CHECK:       %m = call i32 @llvm.umax.i32(i32 %a, i32 %b)
; CHECK-NEXT:  %m.shadow = call i32 @llvm.umax.i32(i32 %a.copy, i32 %b.copy)
; CHECK:       %z = call i32 @llvm.ctlz.i32(i32 %m, i1 false)
; CHECK-NEXT:  %z.shadow = call i32 @llvm.ctlz.i32(i32 %m.shadow, i1 false)
define i32 @intrinsic(i32 %a, i32 %b) {
  %m = call i32 @llvm.umax.i32(i32 %a, i32 %b)
  %z = call i32 @llvm.ctlz.i32(i32 %m, i1 false)
  ret i32 %z
}

; localrecover needs the function itself, so an intrinsic's constant arguments
; stay. No check goes before localescape: it must stay in the entry block.
; CHECK-LABEL: @escaper(
; CHECK-NOT:   icmp
; CHECK-LABEL: @recover(
; CHECK:       %r = call ptr @llvm.localrecover(ptr @escaper, ptr %fp, i32 0)
; CHECK-NEXT:  %r.shadow = call ptr @llvm.localrecover(ptr @escaper, ptr %fp.copy, i32 0)
define void @escaper() {
  %a = alloca i32
  call void (...) @llvm.localescape(ptr %a)
  ret void
}

define ptr @recover(ptr %fp) {
  %r = call ptr @llvm.localrecover(ptr @escaper, ptr %fp, i32 0)
  ret ptr %r
}

; objectsize and is.constant are what the backend can prove about their
; argument, and it proves less through a shadow, so a clone would differ (-1
; for objectsize, false for is.constant of a lowered objectsize): copied.
; CHECK-LABEL: @objsize(
; CHECK:       %n = call i64 @llvm.objectsize.i64.p0(ptr %x, i1 false, i1 true, i1 false)
; CHECK-NEXT:  %n.copy = call i64 asm
; CHECK-NOT:   %n.shadow
define i64 @objsize() {
  %x = alloca [16 x i8]
  %n = call i64 @llvm.objectsize.i64.p0(ptr %x, i1 false, i1 true, i1 false)
  ret i64 %n
}

; CHECK-LABEL: @isconst(
; CHECK:       %c = call i1 @llvm.is.constant.i64(i64 %n)
; CHECK-NEXT:  [[Z:%[0-9]+]] = zext i1 %c to i8
; CHECK-NEXT:  %c.copy = call i8 asm sideeffect "", "=r,0"(i8 [[Z]])
; CHECK-NOT:   %c.shadow
define i1 @isconst() {
  %x = alloca [16 x i8]
  %n = call i64 @llvm.objectsize.i64.p0(ptr %x, i1 false, i1 true, i1 false)
  %c = call i1 @llvm.is.constant.i64(i64 %n)
  ret i1 %c
}

; No root for a thread-local global, so threadlocal.address isn't cloned, and a
; load through its result is copied: the same load again would be merged.
; CHECK-LABEL: @tls_load(
; CHECK-NOT:   %p.shadow
; CHECK:       %v = load i32, ptr %p
; CHECK-NEXT:  %v.copy = call i32 asm
define i32 @tls_load() {
  %p = call ptr @llvm.threadlocal.address.p0(ptr @tls)
  %v = load i32, ptr %p
  ret i32 %v
}

; Nor for a dllimport global: the stored address is read back and compared
; with itself, and a load through it is copied, as for a thread-local.
; CHECK-LABEL: @dllimp(
; CHECK:       store ptr @imp, ptr %slot
; CHECK-NEXT:  [[RB:%.*]] = load ptr, ptr %slot.copy
; CHECK-NEXT:  icmp eq ptr [[RB]], @imp
; CHECK:       %v = load i32, ptr @impv
; CHECK-NEXT:  %v.copy = call i32 asm
define i32 @dllimp(ptr %slot) {
  store ptr @imp, ptr %slot
  %v = load i32, ptr @impv
  ret i32 %v
}

; A call's result is copied. Each argument is checked before the call, and a
; constant one goes through a copy, which the check and the call both read:
; otherwise the backend builds the constant again for the call.
; CHECK-LABEL: @call(
; CHECK:       [[A:%.*]] = icmp eq i32 %a, %a.copy
; CHECK-NEXT:  br i1 [[A]], label %fi.ok, label %fi.trap
; CHECK:       %r = call i32 @ext(i32 %a)
; CHECK-NEXT:  {{.*}}%r.copy = call i32 asm
; CHECK:       [[K:%.*]] = call i32 asm sideeffect "", "=r,0"(i32 5)
; CHECK:       icmp eq i32 [[K]], 5
; CHECK:       call void @ext2(i32 %a, i32 [[K]])
define i32 @call(i32 %a) {
  %r = call i32 @ext(i32 %a)
  call void @ext2(i32 %a, i32 5)
  ret i32 %r
}

; An alloca is copied, never allocated twice; loads re-read through the copy.
; CHECK-LABEL: @slot(
; CHECK:       %x = alloca i32
; CHECK-NEXT:  %x.copy = call ptr asm sideeffect "", "=r,0"(ptr %x)
; CHECK-NOT:   alloca
; CHECK:       %v.shadow = load i32, ptr %x.copy
define i32 @slot(i32 %a) {
  %x = alloca i32
  store i32 %a, ptr %x
  %v = load i32, ptr %x
  ret i32 %v
}

; Two freezes of undef may pick different values: a freeze is copied.
; CHECK-LABEL: @fr(
; CHECK:       %f = freeze i32 %a
; CHECK-NEXT:  %f.copy = call i32 asm
; CHECK-NOT:   %f.shadow
define i32 @fr(i32 %a) {
  %f = freeze i32 %a
  ret i32 %f
}

; The backend may fuse one chain and not the other: FP with contract, reassoc
; or afn is copied. Plain FP is cloned.
; CHECK-LABEL: @fma(
; CHECK:       %f = fmul contract float %x, %y
; CHECK:       %f.copy = call i32 asm
; CHECK-NOT:   %f.shadow
define float @fma(float %x, float %y) {
  %f = fmul contract float %x, %y
  ret float %f
}

; CHECK-LABEL: @fadd(
; CHECK:       %f = fadd float %x, %y
; CHECK-NEXT:  %f.shadow = fadd float
define float @fadd(float %x, float %y) {
  %f = fadd float %x, %y
  ret float %f
}

; A phi's constant incoming is copy(C xor K) xor K, K = 0x55, at the end of the
; predecessor: the backend builds it from another immediate.
; (entry ends in an unconditional br, which isn't a sync point, so it keeps its
; name after the checks; the latch's br gets a check and is split, hence the
; regex.)
; CHECK-LABEL: @phi(
; CHECK:       [[K:%[0-9a-z.]+]] = call i32 asm sideeffect "", "=r,0"(i32 84)
; CHECK-NEXT:  [[R:%[0-9a-z.]+]] = xor i32 [[K]], 85
; CHECK-NEXT:  br label %loop
; CHECK:       %i = phi i32 [ 1, %entry ], [ %i.next, {{%[^ ,]+}} ]
; CHECK-NEXT:  %i.shadow = phi i32 [ [[R]], %entry ], [ %i.next.shadow, {{%[^ ,]+}} ]
define i32 @phi(i32 %n) {
entry:
  br label %loop
loop:
  %i = phi i32 [ 1, %entry ], [ %i.next, %loop ]
  %i.next = add i32 %i, 1
  %c = icmp ult i32 %i.next, %n
  br i1 %c, label %loop, label %exit
exit:
  ret i32 %i
}

; K is 1 for an i1; FP and pointer constants are rooted on their bits. (The
; store reads %b and %p, so their shadows aren't removed as unused.)
; CHECK-LABEL: @phi_kinds(
; CHECK:       "=r,0"(i8 0)
; CHECK:       xor i1 {{%[0-9]+}}, true
; CHECK:       "=r,0"(i64 4607182418800017493)
; CHECK:       [[D:%[0-9]+]] = xor i64 {{%[0-9]+}}, 85
; CHECK-NEXT:  bitcast i64 [[D]] to double
; CHECK:       "=r,0"(i64 85)
; CHECK:       [[P:%[0-9]+]] = xor i64 {{%[0-9]+}}, 85
; CHECK-NEXT:  inttoptr i64 [[P]] to ptr
define double @phi_kinds(i1 %c, double %y, ptr %q) {
entry:
  br i1 %c, label %t, label %j
t:
  br label %j
j:
  %b = phi i1 [ true, %entry ], [ %c, %t ]
  %d = phi double [ 1.0, %entry ], [ %y, %t ]
  %p = phi ptr [ null, %entry ], [ %q, %t ]
  store i1 %b, ptr %p
  ret double %d
}

; A global incoming is rooted at the end of its predecessor, and a constant
; expression over one rebuilt there over the root.
; CHECK-LABEL: @phi_glob(
; CHECK:       [[R0:%g.root[0-9]*]] = load ptr, ptr @g.fi.addr
; CHECK-NEXT:  br i1 %c, label %t, label %j
; CHECK:       {{^}}t:
; CHECK-NEXT:  [[R1:%g.root[0-9]*]] = load ptr, ptr @g.fi.addr
; CHECK-NEXT:  [[G1:%[0-9]+]] = getelementptr inbounds i8, ptr [[R1]], i64 4
; CHECK:       %p.shadow = phi ptr [ [[R0]], {{%[^ ,]+}} ], [ [[G1]], %t ]
; CHECK:       %r.shadow = phi ptr [ %q.copy, {{%[^ ,]+}} ], [ {{%[0-9]+}}, %t ]
define ptr @phi_glob(i1 %c, ptr %q) {
entry:
  br i1 %c, label %t, label %j
t:
  br label %j
j:
  %p = phi ptr [ @g, %entry ], [ getelementptr inbounds (i8, ptr @g, i64 4), %t ]
  %r = phi ptr [ %q, %entry ], [ getelementptr inbounds (i8, ptr @g, i64 4), %t ]
  store i32 3, ptr %r
  ret ptr %p
}

; Two edges from one predecessor share one root (7 xor 0x55 = 82); an edge
; from an unreachable block keeps the original value.
; (The checks split entry before the switch, hence [[SW]].)
; CHECK-LABEL: @preds(
; CHECK:       "=r,0"(i32 82)
; CHECK-NOT:   "=r,0"(i32 82)
; CHECK:       %p.shadow = phi i32 [ [[R7:%[0-9a-z.]+]], [[SW:%[^ ,]+]] ], [ [[R7]], [[SW]] ], [ %x.copy, %d ], [ 0, %dead ]
define i32 @preds(i32 %x) {
entry:
  switch i32 %x, label %d [ i32 1, label %j
                            i32 2, label %j ]
d:
  br label %j
dead:
  br label %j
j:
  %p = phi i32 [ 7, %entry ], [ 7, %entry ], [ %x, %d ], [ 0, %dead ]
  ret i32 %p
}

; An undef or poison operand becomes zero, in the original too, which both
; chains share.
; CHECK-LABEL: @undef_op(
; CHECK:       %s = add i32 %a, 0
; CHECK-NEXT:  %s.shadow = add i32 %a.copy, 0
define i32 @undef_op(i32 %a) {
  %s = add i32 %a, undef
  ret i32 %s
}

; A phi's undef incoming too, whose shadow is then a constant's root (0 xor
; 0x55 = 85).
; CHECK-LABEL: @undef_phi(
; CHECK:       [[K:%[0-9]+]] = call i32 asm sideeffect "", "=r,0"(i32 85)
; CHECK-NEXT:  [[R:%[0-9]+]] = xor i32 [[K]], 85
; CHECK:       %p = phi i32 [ 0, [[E:%[^ ,]+]] ], [ %x, %t ]
; CHECK-NEXT:  %p.shadow = phi i32 [ [[R]], [[E]] ], [ %x.copy, %t ]
define i32 @undef_phi(i1 %c, i32 %x) {
entry:
  br i1 %c, label %t, label %j
t:
  br label %j
j:
  %p = phi i32 [ undef, %entry ], [ %x, %t ]
  ret i32 %p
}

; Not a freeze, and a freeze's poison becomes zero too: the backend selects
; freeze as a plain copy, and a copy of undef is undef again, an
; IMPLICIT_DEF. Each reader of a frozen poison, the check and the copy among
; them, then reads whatever its register holds, and the check traps with no
; fault. (Dead-argument elimination passes poison for an unused argument;
; this trapped on Thumb-2 and AArch64.)
; CHECK-LABEL: @poison_arg(
; CHECK:       %f = freeze i32 0
; CHECK-NEXT:  %f.copy = call i32 asm
; CHECK:       [[Z:%[0-9]+]] = call i32 asm sideeffect "", "=r,0"(i32 0)
; CHECK-NEXT:  icmp eq i32 [[Z]], 0
; CHECK:       call void @ext2(i32 [[Z]], i32 %f)
; MIR-LABEL:   name: poison_arg
; MIR-NOT:     IMPLICIT_DEF
; MIR:         tBL
define void @poison_arg() {
  %f = freeze i32 poison
  call void @ext2(i32 poison, i32 %f)
  ret void
}

; Zeroing poison here would break the module: a lifetime marker takes an
; alloca or poison.
; CHECK-LABEL: @lifetime_poison(
; CHECK:       call void @llvm.lifetime.start.p0(ptr poison)
define void @lifetime_poison() {
  call void @llvm.lifetime.start.p0(ptr poison)
  ret void
}

; Volatile and atomic loads aren't executed again: copied.
; CHECK-LABEL: @vload(
; CHECK:       %v = load volatile i32, ptr %p
; CHECK-NEXT:  %v.copy = call i32 asm
; CHECK-NOT:   load
define i32 @vload(ptr %p) {
  %v = load volatile i32, ptr %p
  ret i32 %v
}

; CHECK-LABEL: @aload(
; CHECK:       %v = load atomic i32, ptr %p acquire
; CHECK-NEXT:  %v.copy = call i32 asm
; CHECK-NOT:   load
define i32 @aload(ptr %p) {
  %v = load atomic i32, ptr %p acquire, align 4
  ret i32 %v
}

; A vector has no opaque copy: no shadow, and its ret isn't checked.
define <4 x i32> @vec(<4 x i32> %v) {
  ret <4 x i32> %v
}

; Nothing can go after a terminator.
define i32 @inv(i32 %x) personality ptr @__gxx_personality_v0 {
entry:
  %r = invoke i32 @ext(i32 %x) to label %ok unwind label %lpad
ok:
  ret i32 %r
lpad:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

; A phi of values without shadows would get itself as shadow: it's copied.
; CHECK-LABEL: @phi_inv(
; CHECK:       %p = phi i32 [ %r1, {{%[^ ,]+}} ], [ %r2, {{%[^ ,]+}} ]
; CHECK-NEXT:  %p.copy = call i32 asm sideeffect "", "=r,0"(i32 %p)
; CHECK-NOT:   %p.shadow
define i32 @phi_inv(i1 %c) personality ptr @__gxx_personality_v0 {
entry:
  br i1 %c, label %a, label %b
a:
  %r1 = invoke i32 @ext(i32 1) to label %j unwind label %lpad
b:
  %r2 = invoke i32 @ext(i32 2) to label %j unwind label %lpad
j:
  %p = phi i32 [ %r1, %a ], [ %r2, %b ]
  ret i32 %p
lpad:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

; Nothing can go between a musttail call and its ret: its arguments are
; checked before it, and nothing after it.
; CHECK-LABEL: @mt(
; CHECK:       icmp eq i32 %a, %a.copy
; CHECK:       %r = musttail call i32 @mt2(i32 %a)
; CHECK-NEXT:  ret i32 %r
define i32 @mt(i32 %a) {
  %r = musttail call i32 @mt2(i32 %a)
  ret i32 %r
}

; The verifier allows a swifterror value only in loads, stores and calls.
define void @swifterr(ptr swifterror %err) {
  %e = alloca swifterror ptr
  ret void
}

; A naked function's body is asm, and its arguments can't be used.
; CHECK-LABEL: @naked(
; CHECK-NOT:   .copy
define i32 @naked(i32 %a, i32 %b) naked {
  call void asm sideeffect "", ""()
  unreachable
}

; localescape must stay in the entry block, and a check before it would split
; it off: with anything but allocas before it, the function is left alone.
; (Clang puts it right after the allocas.)
; CHECK-LABEL: @esc(
; CHECK-NOT:   .copy
; CHECK-NOT:   icmp
; CHECK:       ret void
define void @esc(i32 %x) {
  %a = alloca i32
  store i32 %x, ptr %a
  call void (...) @llvm.localescape(ptr %a)
  ret void
}

; A simple store: the address is checked before it, and the location read back
; through the shadow address after it and compared with the shadow value.
; REMARK:      hardening store: dataflow
; REMARK-NEXT: data flow duplicated: 2 shadows, 2 checks
; CHECK-LABEL: @store(
; CHECK:       [[A:%.*]] = icmp eq ptr %p, %p.copy
; CHECK-NEXT:  br i1 [[A]], label %fi.ok, label %fi.trap
; CHECK:       store i32 %v, ptr %p, align 4
; CHECK-NEXT:  [[RB:%.*]] = load i32, ptr %p.copy, align 4
; CHECK-NEXT:  [[V:%.*]] = icmp eq i32 [[RB]], %v.copy
; CHECK-NEXT:  br i1 [[V]], label %fi.ok{{[0-9]+}}, label %fi.trap
define void @store(ptr %p, i32 %v) {
  store i32 %v, ptr %p, align 4
  ret void
}

; Before a br X, the read-back's check becomes the branch.
; CHECK-LABEL: @store_br(
; CHECK:       store i32 %v, ptr %p, align 4
; CHECK-NEXT:  [[RB:%.*]] = load i32, ptr %p.copy, align 4
; CHECK-NEXT:  [[V:%.*]] = icmp eq i32 [[RB]], %v.copy
; CHECK-NEXT:  br i1 [[V]], label %next, label %fi.trap
define void @store_br(ptr %p, i32 %v) {
  store i32 %v, ptr %p
  br label %next
next:
  ret void
}

; A store through an address without a shadow isn't read back either: the
; backend would forward the store to the load.
; REMARK:      store operand 1 not checked: no shadow
; REMARK-NEXT: store operand 0 not checked: address has no shadow
; CHECK-LABEL: @store_noaddr(
; CHECK:       store i32 %v, ptr %q
; CHECK-NOT:   load
define void @store_noaddr(i32 %v) personality ptr @__gxx_personality_v0 {
entry:
  %q = invoke ptr @extp() to label %ok unwind label %lpad
ok:
  store i32 %v, ptr %q
  ret void
lpad:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

; A constant address goes through a copy, checked against the global's root;
; the location is read back through the root and compared with the constant.
; CHECK-LABEL: @store_const(
; CHECK:       %g.copy = call ptr asm sideeffect "", "=r,0"(ptr @g)
; CHECK-NEXT:  %g.root = load ptr, ptr @g.fi.addr
; CHECK-NEXT:  [[A:%.*]] = icmp eq ptr %g.copy, %g.root
; CHECK-NEXT:  br i1 [[A]], label %fi.ok, label %fi.trap
; CHECK:       store i32 1, ptr %g.copy
; CHECK-NEXT:  [[RB:%.*]] = load i32, ptr %g.root
; CHECK-NEXT:  icmp eq i32 [[RB]], 1
define void @store_const() {
  store i32 1, ptr @g
  ret void
}

; FP compares its bits, so a NaN equals itself.
; CHECK-LABEL: @store_nan(
; CHECK:       store double +qnan, ptr %p
; CHECK-NEXT:  [[RB:%.*]] = load double, ptr %p.copy
; CHECK-NEXT:  [[B:%.*]] = bitcast double [[RB]] to i64
; CHECK-NEXT:  icmp eq i64 [[B]], 9221120237041090560
define void @store_nan(ptr %p) {
  store double 0x7FF8000000000000, ptr %p
  ret void
}

; A volatile or atomic store isn't read back, which would be a second
; volatile or atomic access: its value is checked before it too, a constant one
; through a copy.
; CHECK-LABEL: @vstore(
; CHECK:       icmp eq i32 %v, %v.copy
; CHECK:       icmp eq ptr %p, %p.copy
; CHECK:       store volatile i32 %v, ptr %p
; CHECK-NOT:   load
; CHECK:       [[K:%.*]] = call i32 asm sideeffect "", "=r,0"(i32 7)
; CHECK:       icmp eq i32 [[K]], 7
; CHECK:       store volatile i32 [[K]], ptr %p
; CHECK-NOT:   load
; CHECK:       icmp eq i32 %v, %v.copy
; CHECK:       icmp eq ptr %p, %p.copy
; CHECK:       store atomic i32 %v, ptr %p release
; CHECK-NOT:   load
define void @vstore(ptr %p, i32 %v) {
  store volatile i32 %v, ptr %p
  store volatile i32 7, ptr %p
  store atomic i32 %v, ptr %p release, align 4
  ret void
}

; atomicrmw and cmpxchg: the address and values are checked before, nothing is
; read back, and the result is copied.
; CHECK-LABEL: @rmw(
; CHECK:       icmp eq ptr %p, %p.copy
; CHECK:       icmp eq i32 %v, %v.copy
; CHECK:       %o = atomicrmw add ptr %p, i32 %v seq_cst
; CHECK-NEXT:  %o.copy = call i32 asm
; CHECK-NOT:   load
define i32 @rmw(ptr %p, i32 %v) {
  %o = atomicrmw add ptr %p, i32 %v seq_cst
  ret i32 %o
}

; REMARK:      cmpxchg has no shadow: no opaque copy of its type
; CHECK-LABEL: @cas(
; CHECK:       icmp eq ptr %p, %p.copy
; CHECK:       icmp eq i32 %e, %e.copy
; CHECK:       icmp eq i32 %n, %n.copy
; CHECK:       cmpxchg ptr %p, i32 %e, i32 %n seq_cst seq_cst
; CHECK-NOT:   load
define void @cas(ptr %p, i32 %e, i32 %n) {
  %r = cmpxchg ptr %p, i32 %e, i32 %n seq_cst seq_cst
  ret void
}

; CHECK-LABEL: @ibr(
; CHECK:       [[A:%.*]] = icmp eq ptr %a, %a.copy
; CHECK-NEXT:  br i1 [[A]], label %fi.ok, label %fi.trap
; CHECK:       indirectbr ptr %a, [label %x]
define void @ibr(ptr %a) {
  indirectbr ptr %a, [label %x]
x:
  ret void
}

; An asm's constant stays, since it may have to be an immediate ("i"), and gets
; a remark.
; REMARK:      call operand 1 not checked: constant of an intrinsic or asm
; REMARK-NEXT: call operand 0 not checked: constant of an intrinsic or asm
; CHECK-LABEL: @asm(
; CHECK:       icmp eq i32 %a, %a.copy
; CHECK-NOT:   "=r,0"(i32 3)
; CHECK:       call void asm sideeffect "", "r,i"(i32 %a, i32 3)
; CHECK-NOT:   "=r,0"(i32 5)
; CHECK:       call void asm sideeffect "", "r"(i32 5)
define void @asm(i32 %a) {
  call void asm sideeffect "", "r,i"(i32 %a, i32 3)
  call void asm sideeffect "", "r"(i32 5)
  ret void
}

; Intrinsics with effects are sync points too; a metadata argument stays.
; CHECK-LABEL: @wreg(
; CHECK:       icmp eq i32 %v, %v.copy
; CHECK:       call void @llvm.write_register.i32(metadata !{{[0-9]+}}, i32 %v)
define void @wreg(i32 %v) {
  call void @llvm.write_register.i32(metadata !{!"sp"}, i32 %v)
  ret void
}

; An indirect call's target is checked too, as an indirectbr's address.
; CHECK-LABEL: @icall(
; CHECK:       icmp eq i32 %a, %a.copy
; CHECK:       [[F:%.*]] = icmp eq ptr %fp, %fp.copy
; CHECK-NEXT:  br i1 [[F]], label %fi.ok{{[0-9]*}}, label %fi.trap
; CHECK:       call void %fp(i32 %a)
define void @icall(ptr %fp, i32 %a) {
  call void %fp(i32 %a)
  ret void
}

; So does an intrinsic's: a copy of memset's size would cost it its inline
; expansion. An immarg is an immediate and gets no remark.
; REMARK:      call operand 0 not checked: constant of an intrinsic or asm
; REMARK-NEXT: call operand 1 not checked: constant of an intrinsic or asm
; REMARK-NEXT: call operand 2 not checked: constant of an intrinsic or asm
; REMARK-NEXT: data flow duplicated: 0 shadows, 0 checks
; CHECK-LABEL: @memset(
; CHECK:       call void @llvm.memset.p0.i64(ptr @g, i8 0, i64 4, i1 false)
define void @memset() {
  call void @llvm.memset.p0.i64(ptr @g, i8 0, i64 4, i1 false)
  ret void
}

; An immarg stays the immediate.
; CHECK-LABEL: @memcpy(
; CHECK:       icmp eq ptr %d, %d.copy
; CHECK:       icmp eq ptr %s, %s.copy
; CHECK:       icmp eq i64 %n, %n.copy
; CHECK:       call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 %n, i1 false)
define void @memcpy(ptr %d, ptr %s, i64 %n) {
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 %n, i1 false)
  ret void
}

; A returned constant goes through a copy too.
; CHECK-LABEL: @ret1(
; CHECK:       [[K:%.*]] = call i32 asm sideeffect "", "=r,0"(i32 1)
; CHECK-NEXT:  [[C:%.*]] = icmp eq i32 [[K]], 1
; CHECK-NEXT:  br i1 [[C]], label %fi.ok, label %fi.trap
; CHECK:       ret i32 [[K]]
define i32 @ret1() {
  ret i32 1
}

; CHECK-LABEL: @retf(
; CHECK:       [[X:%[0-9]+]] = bitcast i64 %x.copy to double
; CHECK:       [[Y:%[0-9]+]] = bitcast i64 %y.copy to double
; CHECK:       %s = fadd double %x, %y
; CHECK-NEXT:  %s.shadow = fadd double [[X]], [[Y]]
; CHECK-NEXT:  [[O:%.*]] = bitcast double %s to i64
; CHECK-NEXT:  [[S:%.*]] = bitcast double %s.shadow to i64
; CHECK-NEXT:  icmp eq i64 [[O]], [[S]]
define double @retf(double %x, double %y) {
  %s = fadd double %x, %y
  ret double %s
}

; CHECK-LABEL: @br(
; CHECK:       %c.shadow = icmp eq i32 %a.copy, %b.copy
; CHECK-NEXT:  [[C:%.*]] = icmp eq i1 %c, %c.shadow
; CHECK-NEXT:  br i1 [[C]], label %fi.ok, label %fi.trap
; CHECK:       br i1 %c, label %t, label %f
define void @br(i32 %a, i32 %b) {
  %c = icmp eq i32 %a, %b
  br i1 %c, label %t, label %f
t:
  ret void
f:
  ret void
}

; A branch on a constant decides nothing.
; CHECK-LABEL: @brconst(
; CHECK-NEXT:  br i1 true, label %t, label %f
define void @brconst() {
  br i1 true, label %t, label %f
t:
  ret void
f:
  ret void
}

; CHECK-LABEL: @sw(
; CHECK:       [[C:%.*]] = icmp eq i32 %x, %x.copy
; CHECK-NEXT:  br i1 [[C]], label %fi.ok, label %fi.trap
; CHECK:       switch i32 %x
define void @sw(i32 %x) {
  switch i32 %x, label %d [ i32 1, label %a ]
a:
  ret void
d:
  ret void
}

; Assume-like intrinsics aren't checked, and the copies of %c and %x, which
; nothing reads then, are removed (asm sideeffect isn't dead code to the
; backend).
; REMARK:      hardening lifetime: dataflow
; REMARK-NEXT: data flow duplicated: 0 shadows, 0 checks
; CHECK-LABEL: @lifetime(
; CHECK-NOT:   .copy
; CHECK:       call void @llvm.lifetime.start.p0(ptr %x)
; CHECK-NEXT:  call void @llvm.assume(i1 %c)
; CHECK-NEXT:  call void @llvm.lifetime.end.p0(ptr %x)
; CHECK-NEXT:  ret void
define void @lifetime(i1 %c) {
  %x = alloca i32
  call void @llvm.lifetime.start.p0(ptr %x)
  call void @llvm.assume(i1 %c)
  call void @llvm.lifetime.end.p0(ptr %x)
  ret void
}

; With A and B too: B checks the compare's value use but not its shadow, and A
; re-checks the program's branch but not C's checks. Last in the file, so the
; ALL3-NOT runs to its end.
; ALL3-LABEL: @both(
; ALL3:        %c.inv =
; ALL3-NOT:    .shadow.inv
; ALL3:        fi.true:
; ALL3-NOT:    fi.true{{[0-9]+}}:
define i1 @both(i32 %a, i32 %b) {
entry:
  %c = icmp eq i32 %a, %b
  br i1 %c, label %t, label %f
t:
  ret i1 %c
f:
  ret i1 false
}

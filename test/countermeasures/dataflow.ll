; Countermeasure C, shadows: every value gets a second copy computed
; independently of it (a re-load, a clone over its operands' shadows, an
; opaque copy, a shadow phi), from roots the backend can't see as equal to the
; original. The checks that compare the two come later.
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>,verify' -S %s | FileCheck %s
; RUN: opt -load-pass-plugin=%fi_plugin -passes='fi-harden<all;dataflow>' \
; RUN:   -pass-remarks-missed=fi-harden -disable-output %s 2>&1 | FileCheck %s --check-prefix=REMARK

; A global's address is loaded from a private constant global, one per global.
; None for a thread-local global (its address isn't a link-time constant), an
; intrinsic, or a constant argument of an intrinsic.
; CHECK: @g.fi.addr = private constant ptr @g
; CHECK-NOT: @tls.fi.addr
; CHECK-NOT: @llvm.umax.i32.fi.addr
; CHECK-NOT: @escaper.fi.addr

; REMARK-NOT: has no shadow
; REMARK: argument %v has no shadow: no opaque copy of its type
; REMARK: invoke has no shadow: result of a terminator
; REMARK: call has no shadow: musttail call
; REMARK: argument %err has no shadow: swifterror
; REMARK: alloca has no shadow: swifterror
; REMARK: @naked has no shadows: naked function

@g = global [2 x i32] zeroinitializer
@tls = thread_local global i32 0

declare i32 @ext(i32)
declare void @ext2()
declare i32 @mt2(i32)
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
; stay.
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

; CHECK-LABEL: @call(
; CHECK:       %r = call i32 @ext(i32 %a)
; CHECK-NEXT:  {{.*}}%r.copy = call i32 asm
define i32 @call(i32 %a) {
  %r = call i32 @ext(i32 %a)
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

; K is 1 for an i1; FP and pointer constants are rooted on their bits.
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
  ret double %d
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

; An undef operand becomes one freeze, in the original too, which both chains
; share through its copy.
; CHECK-LABEL: @undef_op(
; CHECK:       [[F:%[0-9]+]] = freeze i32 undef
; CHECK-NEXT:  [[FC:%[0-9]+]] = call i32 asm sideeffect "", "=r,0"(i32 [[F]])
; CHECK-NEXT:  %s = add i32 %a, [[F]]
; CHECK-NEXT:  %s.shadow = add i32 %a.copy, [[FC]]
define i32 @undef_op(i32 %a) {
  %s = add i32 %a, undef
  ret i32 %s
}

; A phi's undef incoming is frozen at the end of the predecessor.
; CHECK-LABEL: @undef_phi(
; CHECK:       [[F:%[0-9]+]] = freeze i32 undef
; CHECK-NEXT:  [[FC:%[0-9]+]] = call i32 asm sideeffect "", "=r,0"(i32 [[F]])
; CHECK-NEXT:  br i1 %c
; CHECK:       %p = phi i32 [ [[F]], %entry ], [ %x, %t ]
; CHECK-NEXT:  %p.shadow = phi i32 [ [[FC]], %entry ], [ %x.copy, %t ]
define i32 @undef_phi(i1 %c, i32 %x) {
entry:
  br i1 %c, label %t, label %j
t:
  br label %j
j:
  %p = phi i32 [ undef, %entry ], [ %x, %t ]
  ret i32 %p
}

; Freezing poison here would break the module: a lifetime marker takes an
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
; CHECK:       %p = phi i32 [ %r1, %a ], [ %r2, %b ]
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

; Nothing can go between a musttail call and its ret.
; CHECK-LABEL: @mt(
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

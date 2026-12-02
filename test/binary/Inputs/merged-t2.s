	.syntax unified
	.arch armv7-m
	.thumb
	.thumb_func
	.globl f
f:
	cmp r0, r1
	it eq
	cmpeq r2, r3
	bne .Ltrap
	bx lr
.Ltrap:
	.inst.n 0xdefe

	.globl f
	.type f,@function
f:
	cmp w0, w1
	ccmp w2, w3, #0, eq
	b.ne .Ltrap
	ret
.Ltrap:
	brk #0x1

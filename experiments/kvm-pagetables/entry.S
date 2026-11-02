# entry.S - guest entry point and page-fault IDT stub.

	.code64
	.section .text.start, "ax"
	.globl _start
_start:
	call kmain
1:	hlt
	jmp 1b

	.text
	.globl pf_stub
# The CPU pushes an error code for #PF, so on entry: (%rsp) = error code.
pf_stub:
	push %rax
	push %rcx
	push %rdx
	push %rsi
	push %rdi
	push %r8
	push %r9
	push %r10
	push %r11
	mov 72(%rsp), %rdi     # error code -> first argument
	sub $8, %rsp           # keep the stack 16-byte aligned for the call
	call page_fault
	add $8, %rsp
	pop %r11
	pop %r10
	pop %r9
	pop %r8
	pop %rdi
	pop %rsi
	pop %rdx
	pop %rcx
	pop %rax
	add $8, %rsp           # drop the error code
	iretq

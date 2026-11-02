# entry.S - the guest side of junction/kvm: entering guest mode, the
# `syscall` target, and exception stubs.
#
# The stubs save nothing. They leave every register as it was and exit to the
# monitor with a single `out`, which reads %eax but writes nothing. The monitor
# reads the registers (and, for exceptions, the frame on the IST stack) and
# resumes the guest by setting rip/rsp/rflags directly, so no iret or sysret
# is ever executed.

#define PORT_SYSCALL   0xe0
#define PORT_EXCEPTION 0xe1

	.text

# int kvm_enter(Vcpu *v)
# Saves the callee-saved registers, stack pointer and flags into *v, points
# the guest at label 1, then switches to the monitor stack and runs
# kvm_host_loop(v) forever. The guest starts at label 1 with the same
# registers and stack, so kvm_enter "returns 0" there, in guest mode.
	.globl kvm_enter
	.type kvm_enter, @function
kvm_enter:
	mov %rbx, 0(%rdi)
	mov %rbp, 8(%rdi)
	mov %r12, 16(%rdi)
	mov %r13, 24(%rdi)
	mov %r14, 32(%rdi)
	mov %r15, 40(%rdi)
	mov %rsp, 48(%rdi)          # points at our return address
	pushfq
	popq 56(%rdi)
	lea 1f(%rip), %rax
	mov %rax, 64(%rdi)
	mov 72(%rdi), %rsp          # monitor stack, 16-byte aligned
	call kvm_host_loop
	ud2
1:	xor %eax, %eax
	ret
	.size kvm_enter, .-kvm_enter

# LSTAR target. On entry: rcx = return rip, r11 = rflags, rax = number.
	.globl kvm_syscall_stub
	.type kvm_syscall_stub, @function
kvm_syscall_stub:
	outl %eax, $PORT_SYSCALL
	ud2
	.size kvm_syscall_stub, .-kvm_syscall_stub

# Exception stubs for vectors 0..31, 16 bytes apart. All run on IST1, so the
# app's stack (and its red zone) is never touched. After the pushes:
#   0(%rsp) vector  8(%rsp) error code  16(%rsp) rip  24 cs  32 rflags  40 rsp
.macro EXC vec
	.balign 16
	.if (\vec == 8) || (\vec >= 10 && \vec <= 14) || (\vec == 17) || (\vec == 21) || (\vec == 29) || (\vec == 30)
	.else
	pushq $0                    # no CPU error code: push a dummy
	.endif
	pushq $\vec
	outl %eax, $PORT_EXCEPTION
2:	hlt
	jmp 2b
.endm

	.balign 16
	.globl kvm_exception_stubs
kvm_exception_stubs:
	.irp v, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
	EXC \v
	.endr

	.section .note.GNU-stack,"",@progbits

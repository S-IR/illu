.equ ILLU_SYSCALL_BIT, 0x8000000000000000
.include "lib/syscalls/user_resume.inc"

.macro SYSCALL_STUB name, nr
.global \name
\name:
    # System V callers enter here; the CPU syscall ABI is rax,rdi,rsi,rdx,r10,r8,r9.
    movabs $(ILLU_SYSCALL_BIT + \nr), %rax
    syscall
    ret
.endm

SYSCALL_STUB  syscall_mmap,  0
.global syscall_prot_domain_create
syscall_prot_domain_create:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 1), %rax
    syscall
    ret

.global syscall_prot_domain_edit
syscall_prot_domain_edit:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 2), %rax
    syscall
    ret

SYSCALL_STUB  syscall_prot_domain_destroy, 3


.global syscall_grant_spawn
syscall_grant_spawn:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 4), %rax
    syscall
    ret

SYSCALL_STUB  syscall_grant_edit, 5

SYSCALL_STUB  syscall_wait_on, 6

.global syscall_contract_create
syscall_contract_create:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 7), %rax
    syscall
    ret

.global syscall_contract_memory_access
syscall_contract_memory_access:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 8), %rax
    syscall
    ret

SYSCALL_STUB  syscall_ring_create, 9

.global syscall_ring_submit
syscall_ring_submit:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 10), %rax
    syscall
    ret

.global syscall_ring_reap
syscall_ring_reap:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 11), %rax
    syscall
    ret

SYSCALL_STUB  syscall_ring_destroy, 12

SYSCALL_STUB  syscall_ring_wait, 13

.global syscall_prot_domain_supply
syscall_prot_domain_supply:
    # System V arg4 is rcx; syscall arg4 is r10.
    mov %rcx, %r10
    movabs $(ILLU_SYSCALL_BIT + 14), %rax
    syscall
    ret

.global cpu_current_index
cpu_current_index:
    rdtscp
    mov %ecx, %eax
    ret

SYSCALL_STUB  syscall_debug_print, 1000

.global user_resume
user_resume:
    USER_RESUME_BODY

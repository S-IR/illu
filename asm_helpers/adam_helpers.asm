.include "lib/syscalls/user_resume.inc"

.text

.global _start
_start:
    cmp $FAULT_REASON, %rdi
    jne 1f
    mov SA_RSP(%rsi), %rsp
    sub $USER_RED_ZONE, %rsp
    and $-16, %rsp
    pushq $0
    mov SA_GSBASE(%rsi), %rax
    wrgsbase %rax
    mov SA_FSBASE(%rsi), %rax
    wrfsbase %rax
    mov %rsi, %rcx
    xor %esi, %esi
    jmp adam_entry
1:
    cmp $RESUME_REASON, %rdi
    jne adam_entry
    USER_RESUME_BODY


.global mmio_read_u8
mmio_read_u8:
    movzbl (%rdi), %eax
    ret

.global mmio_read_u16
mmio_read_u16:
    movzwl (%rdi), %eax
    ret

.global mmio_read_u32
mmio_read_u32:
    movl (%rdi), %eax
    ret

.global mmio_write_u8
mmio_write_u8:
    movb %sil, (%rdi)
    ret

.global mmio_write_u16
mmio_write_u16:
    movw %si, (%rdi)
    ret

.global mmio_write_u32
mmio_write_u32:
    movl %esi, (%rdi)
    ret

.global cpu_pause
cpu_pause:
    pause
    ret

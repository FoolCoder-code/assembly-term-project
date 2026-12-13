; Terminal helpers (ADR 0008). System V ABI.
; long term_is_tty(long fd)                                     -> 1 if fd is a terminal, else 0
; size_t term_sanitize(const char *src, size_t len, char *dst)  -> bytes written
;   Copies src without terminal control characters: C0 except \n and \t, DEL, C1,
;   and bytes 0x80..0x9F that are not part of a UTF-8 character. dst may be src.
default rel

global term_is_tty:function
global term_sanitize:function

SYS_IOCTL   equ 16
TCGETS      equ 0x5401
TERMIOS_CAP equ 64

section .text

term_is_tty:
    sub rsp, TERMIOS_CAP
    mov eax, SYS_IOCTL          ; only a terminal answers TCGETS
    mov esi, TCGETS
    mov rdx, rsp
    syscall
    add rsp, TERMIOS_CAP
    test rax, rax
    setz al
    movzx eax, al
    ret

term_sanitize:
    mov r8, rdx                 ; start of dst
    lea r9, [rdi + rsi]         ; end of src
.next:
    cmp rdi, r9
    jae .done
    movzx eax, byte [rdi]
    cmp al, 0x20
    jae .printable
    cmp al, 10
    je .keep
    cmp al, 9
    je .keep
    jmp .drop
.printable:
    cmp al, 0x7F
    jb .keep
    je .drop
    cmp al, 0xC2                ; rcx = length of the UTF-8 character
    jb .stray
    mov ecx, 2
    cmp al, 0xDF
    jbe .multi
    mov ecx, 3
    cmp al, 0xEF
    jbe .multi
    mov ecx, 4
    cmp al, 0xF4
    ja .stray
.multi:
    lea r10, [rdi + rcx]
    cmp r10, r9
    ja .stray
    mov r11d, 1
.check:
    movzx eax, byte [rdi + r11]
    and al, 0xC0
    cmp al, 0x80
    jne .stray
    inc r11
    cmp r11, rcx
    jb .check
    cmp byte [rdi], 0xC2        ; C2 80..9F is a C1 control
    jne .copy
    cmp byte [rdi + 1], 0xA0
    jae .copy
    add rdi, 2
    jmp .next
.copy:
    mov al, [rdi]
    mov [rdx], al
    inc rdi
    inc rdx
    dec ecx
    jnz .copy
    jmp .next
.stray:
    movzx eax, byte [rdi]
    cmp al, 0x9F                ; a lone 0x80..0x9F acts as a control on some terminals
    jbe .drop
.keep:
    mov [rdx], al
    inc rdx
.drop:
    inc rdi
    jmp .next
.done:
    mov rax, rdx
    sub rax, r8
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

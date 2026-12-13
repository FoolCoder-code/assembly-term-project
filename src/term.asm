; Terminal helpers (ADR 0008). System V ABI.
; long term_is_tty(long fd)                                     -> 1 if fd is a terminal, else 0
; size_t term_sanitize(const char *src, size_t len, char *dst)  -> bytes written
;   Copies src without terminal control characters: C0 except \n and \t, DEL, C1,
;   and bytes 0x80..0x9F that are not part of a UTF-8 character. dst may be src.
; void term_wait(long fd, long dim)
;   Draws a spinner on stdout until fd is readable or broken, then erases it.
default rel

global term_is_tty:function
global term_sanitize:function
global term_wait:function

SYS_IOCTL   equ 16
TCGETS      equ 0x5401
TERMIOS_CAP equ 64
SYS_WRITE   equ 1
SYS_POLL    equ 7
POLLIN      equ 1
STDOUT      equ 1
EINTR       equ 4
FIRST_MS    equ 200             ; a quicker reply draws nothing
FRAME_MS    equ 100
FRAMES      equ 10

section .data
frames:     db "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"  ; 3 bytes each
dim_on:     db 27, "[2m"
label:      db " thinking"
label_len   equ $ - label
dim_off:    db 27, "[0m"
cr:         db 13
erase:      db 13, 27, "[K"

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

%macro OUT 2                    ; %1 = address, %2 = length
    mov eax, SYS_WRITE
    mov edi, STDOUT
    lea rsi, [%1]
    mov edx, %2
    syscall
%endmacro

term_wait:
    push rbx                    ; next frame
    push r12                    ; dim
    push r13                    ; timeout
    sub rsp, 16                 ; struct pollfd
    mov [rsp], edi
    mov dword [rsp + 4], POLLIN
    mov r12, rsi
    xor ebx, ebx
    mov r13d, FIRST_MS
.poll:
    mov eax, SYS_POLL
    mov rdi, rsp
    mov esi, 1
    mov edx, r13d
    syscall
    cmp rax, -EINTR
    je .poll
    test rax, rax
    jnz .ready                  ; data, end of stream or an error: the read reports it
    mov r13d, FRAME_MS
    OUT cr, 1
    test r12, r12
    jz .frame
    OUT dim_on, 4
.frame:
    mov rax, rbx                ; frames[rbx % FRAMES]
    xor edx, edx
    mov ecx, FRAMES
    div rcx
    inc rbx
    lea rsi, [frames]
    lea rax, [rdx + rdx * 2]
    add rsi, rax
    mov eax, SYS_WRITE
    mov edi, STDOUT
    mov edx, 3
    syscall
    OUT label, label_len
    test r12, r12
    jz .poll
    OUT dim_off, 4
    jmp .poll
.ready:
    test rbx, rbx
    jz .out                     ; nothing was drawn
    OUT erase, 4
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

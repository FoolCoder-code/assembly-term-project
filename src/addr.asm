; Parse "a.b.c.d:port" (dotted IPv4 only, no DNS).
; long parse_addr(const char *str, uint32_t *ip, uint16_t *port)
;   Returns 0 and writes ip and port in host byte order, or -1 and writes nothing.
;   Port 0 is rejected. System V ABI.
default rel

global parse_addr:function

section .text

parse_addr:
    mov r8, rdx                  ; port pointer (rdx is reused below)
    xor r9d, r9d                 ; ip being built
    mov ecx, 4                   ; octets left
.octet:
    mov r10d, 255
    call parse_number
    test rax, rax
    js .bad
    shl r9d, 8
    or r9d, eax
    dec ecx
    jz .colon
    cmp byte [rdi], '.'
    jne .bad
    inc rdi
    jmp .octet
.colon:
    cmp byte [rdi], ':'
    jne .bad
    inc rdi
    mov r10d, 65535
    call parse_number
    test rax, rax
    jle .bad                     ; malformed or port 0
    cmp byte [rdi], 0
    jne .bad
    mov [rsi], r9d
    mov [r8], ax
    xor eax, eax
    ret
.bad:
    mov rax, -1
    ret

; parse_number: rdi=cursor r10=max -> rax=value or -1; rdi ends at the first non-digit.
; At least one digit is required. Clobbers rdx.
parse_number:
    xor eax, eax
    movzx edx, byte [rdi]
    sub edx, '0'
    cmp edx, 9
    ja .none
.digit:
    imul rax, rax, 10
    add rax, rdx
    cmp rax, r10                 ; checked on every digit, so it cannot overflow
    ja .none
    inc rdi
    movzx edx, byte [rdi]
    sub edx, '0'
    cmp edx, 9
    jbe .digit
    ret
.none:
    mov rax, -1
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

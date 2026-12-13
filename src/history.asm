; Conversation history, stored in the REQUEST payload format of ADR 0005:
; 0x00, then one record per turn: role (1 byte), length (4 bytes, big-endian), text.
; Roles: 1 user, 2 assistant. The buffer is the payload, so sending it needs no conversion.
;
; long history_init(uint8_t *buf, size_t cap)                        -> length (1), or -2
; long history_append(uint8_t *buf, size_t len, size_t cap,
;                     long role, const char *text, size_t text_len)  -> new length
;   -1 unknown role, -2 no room. On either, the buffer is unchanged.
; long history_next(const uint8_t *buf, size_t len, size_t offset,
;                   uint8_t *role, const char **text, size_t *text_len)
;   Start with offset 0. Returns the next offset and writes the turn, 0 at the end,
;   or -1 if the payload is malformed. Safe on untrusted input. System V ABI.
; long history_drop_first(uint8_t *buf, size_t len)                  -> new length
;   Removes the oldest turn. -1 if there is none; the buffer is then unchanged.
default rel

global history_init:function
global history_append:function
global history_next:function
global history_drop_first:function

ROLE_USER      equ 1
ROLE_ASSISTANT equ 2
RECORD_HEADER  equ 5

section .text

history_init:
    test rsi, rsi
    jz .full
    mov byte [rdi], 0
    mov eax, 1
    ret
.full:
    mov rax, -2
    ret

history_append:
    cmp rcx, ROLE_USER
    jb .bad_role
    cmp rcx, ROLE_ASSISTANT
    ja .bad_role
    mov rax, rdx                 ; room left = cap - len; len <= cap always
    sub rax, rsi
    sub rax, RECORD_HEADER
    jb .full
    cmp r9, rax
    ja .full

    add rdi, rsi                 ; end of the history
    mov [rdi], cl
    mov eax, r9d
    bswap eax
    mov [rdi + 1], eax
    add rdi, RECORD_HEADER
    lea rax, [rsi + RECORD_HEADER]
    add rax, r9
    mov rsi, r8
    mov rcx, r9
    rep movsb
    ret
.bad_role:
    mov rax, -1
    ret
.full:
    mov rax, -2
    ret

history_next:
    test rdx, rdx
    jnz .record
    test rsi, rsi                ; offset 0: check the marker first
    jz .bad
    cmp byte [rdi], 0
    jne .bad
    mov edx, 1
.record:
    mov rax, rsi                 ; bytes left
    sub rax, rdx
    jb .bad
    jz .end
    sub rax, RECORD_HEADER
    jb .bad
    movzx r10d, byte [rdi + rdx]
    cmp r10d, ROLE_USER
    jb .bad
    cmp r10d, ROLE_ASSISTANT
    ja .bad
    mov r11d, [rdi + rdx + 1]
    bswap r11d
    cmp r11, rax                 ; the text must fit in what is left
    ja .bad

    mov [rcx], r10b
    lea rax, [rdi + rdx + RECORD_HEADER]
    mov [r8], rax
    mov [r9], r11
    lea rax, [rdx + RECORD_HEADER]
    add rax, r11
    ret
.end:
    xor eax, eax
    ret
.bad:
    mov rax, -1
    ret

history_drop_first:
    push rbx
    push r12
    sub rsp, 40                  ; [rsp] text, [rsp+8] length, [rsp+16] role; aligns too
    mov rbx, rdi
    mov r12, rsi
    xor edx, edx
    lea rcx, [rsp + 16]
    mov r8, rsp
    lea r9, [rsp + 8]
    call history_next            ; rax = where the second record starts
    test rax, rax
    jle .none
    mov rcx, r12
    sub rcx, rax                 ; bytes after the first record
    lea rsi, [rbx + rax]
    lea rdi, [rbx + 1]           ; dst < src, so a forward copy is safe
    lea rdx, [rcx + 1]
    rep movsb
    mov rax, rdx
    jmp .out
.none:
    mov rax, -1
.out:
    add rsp, 40
    pop r12
    pop rbx
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

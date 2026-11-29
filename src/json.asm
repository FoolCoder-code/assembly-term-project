; JSON escape and unescape. No libc. Raw bytes only.
;
; json_escape(const char *src, size_t src_len, char *dst, size_t dst_cap)
;   Returns rax = number of bytes written (>= 0).
;   Returns -2 if dst_cap is too small. On that return, nothing is written.
;
; json_unescape(const char *src, size_t src_len, char *dst, size_t dst_cap)
;   Returns rax = number of bytes written (>= 0).
;   Returns -1 for a malformed escape or -2 if dst_cap is too small.
;   On both error returns, nothing is written.

default rel

global json_escape:function
global json_unescape:function

utf8_1_limit        equ 128
utf8_2_limit        equ 2048
utf8_3_limit        equ 65536
utf8_1_prefix       equ 192
utf8_2_prefix       equ 224
utf8_3_prefix       equ 240
utf8_continuation   equ 128
utf8_cont_mask      equ 63
combining_offset    equ 65536
high_surrogate_min  equ 55296
high_surrogate_max  equ 56319
low_surrogate_min   equ 56320
low_surrogate_max   equ 57343
normal_cp_min       equ 57344
control_char_limit  equ 32

section .text

; --- json_escape ---
; Two passes: first compute the output length and validate, then write.
json_escape:
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi
    mov r12, rsi
    mov r14, rdx
    mov r15, rcx

    ; pass 1: compute output length
    xor r9, r9
    xor r10, r10
.el_count:
    cmp r10, r12
    jge .el_check
    movzx eax, byte [rbx + r10]
    cmp al, 34
    je .el_two
    cmp al, 92
    je .el_two
    cmp al, 10
    je .el_two
    cmp al, 13
    je .el_two
    cmp al, 9
    je .el_two
    cmp al, 32
    jb .el_six
    inc r9
    jmp .el_next
.el_two:
    add r9, 2
    jmp .el_next
.el_six:
    add r9, 6
.el_next:
    inc r10
    jmp .el_count

.el_check:
    cmp r9, r15
    ja .el_too_small

    ; pass 2: write
    xor r10, r10
    mov r13, r14
.el_write:
    cmp r10, r12
    jge .el_ok
    movzx eax, byte [rbx + r10]
    cmp al, 34
    je .el_w_quote
    cmp al, 92
    je .el_w_backslash
    cmp al, 10
    je .el_w_newline
    cmp al, 13
    je .el_w_cr
    cmp al, 9
    je .el_w_tab
    cmp al, 32
    jb .el_w_ctrl
    mov [r13], al
    inc r13
    jmp .el_w_next
.el_w_quote:
    mov byte [r13], 92
    mov byte [r13 + 1], 34
    add r13, 2
    jmp .el_w_next
.el_w_backslash:
    mov byte [r13], 92
    mov byte [r13 + 1], 92
    add r13, 2
    jmp .el_w_next
.el_w_newline:
    mov byte [r13], 92
    mov byte [r13 + 1], 'n'
    add r13, 2
    jmp .el_w_next
.el_w_cr:
    mov byte [r13], 92
    mov byte [r13 + 1], 'r'
    add r13, 2
    jmp .el_w_next
.el_w_tab:
    mov byte [r13], 92
    mov byte [r13 + 1], 't'
    add r13, 2
    jmp .el_w_next
.el_w_ctrl:
    movzx ecx, byte [rbx + r10]
    mov byte [r13], 92
    mov byte [r13 + 1], 'u'
    mov byte [r13 + 2], '0'
    mov byte [r13 + 3], '0'
    mov dl, cl
    shr dl, 4
    cmp dl, 10
    jb .el_w_hi_ok
    add dl, 'a' - 10
    jmp .el_w_hi_store
.el_w_hi_ok:
    add dl, '0'
.el_w_hi_store:
    mov byte [r13 + 4], dl
    mov dl, cl
    and dl, 15
    cmp dl, 10
    jb .el_w_lo_ok
    add dl, 'a' - 10
    jmp .el_w_lo_store
.el_w_lo_ok:
    add dl, '0'
.el_w_lo_store:
    mov byte [r13 + 5], dl
    add r13, 6
    jmp .el_w_next
.el_w_next:
    inc r10
    jmp .el_write

.el_ok:
    mov rax, r9
    jmp .el_done

.el_too_small:
    xor rax, rax
    sub rax, 2

.el_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --- json_unescape ---
; Two passes: first validate and compute output length, then write.
json_unescape:
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi
    mov r12, rsi
    mov r14, rcx
    mov r15, rdx

    ; pass 1: validate and count output length
    xor r9, r9
    xor r10, r10
.ue_count:
    cmp r10, r12
    jge .ue_pass1_done
    mov al, [rbx + r10]
    cmp al, 92
    jne .ue_raw
    inc r10
    cmp r10, r12
    jge .ue_malformed
    mov al, [rbx + r10]
    cmp al, 'n'
    je .ue_simple
    cmp al, 'r'
    je .ue_simple
    cmp al, 't'
    je .ue_simple
    cmp al, 'b'
    je .ue_simple
    cmp al, 'f'
    je .ue_simple
    cmp al, 34
    je .ue_simple
    cmp al, 92
    je .ue_simple
    cmp al, '/'
    je .ue_simple
    cmp al, 'u'
    je .ue_uni
    jmp .ue_malformed
.ue_simple:
    inc r9
    inc r10
    jmp .ue_count
.ue_raw:
    inc r9
    inc r10
    jmp .ue_count

.ue_uni:
    ; r10 points at 'u'; digits at r10 + 1 .. r10 + 4
    mov rdx, r10
    add rdx, 5
    cmp rdx, r12
    ja .ue_malformed
    mov r11, r10
    add r11, 1
    mov rcx, 0
    mov r8d, 4
.ue_parse_hex:
    movzx rax, byte [rbx + r11]
    call .ue_hex_value
    cmp rax, -1
    je .ue_malformed
    shl ecx, 4
    or ecx, eax
    inc r11
    dec r8d
    cmp r8d, 0
    jne .ue_parse_hex
    mov r10, r11

    cmp ecx, high_surrogate_min
    jb .ue_len_check
    cmp ecx, high_surrogate_max
    jbe .ue_high_surrogate
    cmp ecx, normal_cp_min
    jb .ue_malformed

.ue_len_check:
    cmp ecx, utf8_1_limit
    jb .ue_add1
    cmp ecx, utf8_2_limit
    jb .ue_add2
    cmp ecx, utf8_3_limit
    jb .ue_add3
    add r9, 4
    jmp .ue_count
.ue_add1:
    inc r9
    jmp .ue_count
.ue_add2:
    add r9, 2
    jmp .ue_count
.ue_add3:
    add r9, 3
    jmp .ue_count

.ue_high_surrogate:
    ; ecx holds the high surrogate. First make sure the low escape
    ; exists: '\\' 'u' + 4 hex digits starting at r10 (current cursor).
    mov rdx, r10
    add rdx, 6
    cmp rdx, r12
    ja .ue_malformed
    mov al, [rbx + r10]
    cmp al, 92
    jne .ue_malformed
    mov al, [rbx + r10 + 1]
    cmp al, 'u'
    jne .ue_malformed

    ; save the high surrogate for the combine step
    mov rdx, rcx

    ; parse the low surrogate digits starting at r10 + 2
    mov r11, r10
    add r11, 2
    mov rcx, 0
    mov r8d, 4
.ue_parse_low:
    movzx rax, byte [rbx + r11]
    call .ue_hex_value
    cmp rax, -1
    je .ue_malformed
    shl ecx, 4
    or ecx, eax
    inc r11
    dec r8d
    cmp r8d, 0
    jne .ue_parse_low
    mov r10, r11

    cmp ecx, low_surrogate_min
    jb .ue_malformed
    cmp ecx, low_surrogate_max
    ja .ue_malformed

    ; the combined code point always needs 4 bytes of UTF-8
    add r9, 4
    jmp .ue_count

.ue_pass1_done:
    cmp r9, r14
    ja .ue_too_small

    ; pass 2: write
    xor r10, r10
    mov r13, r15
.ue_write:
    cmp r10, r12
    jge .ue_ok
    mov al, [rbx + r10]
    cmp al, 92
    jne .ue_w_raw
    inc r10
    mov al, [rbx + r10]
    cmp al, 'n'
    je .ue_w_nl
    cmp al, 'r'
    je .ue_w_cr
    cmp al, 't'
    je .ue_w_tab
    cmp al, 'b'
    je .ue_w_backspace
    cmp al, 'f'
    je .ue_w_formfeed
    cmp al, 34
    je .ue_w_quote
    cmp al, 92
    je .ue_w_backslash
    cmp al, '/'
    je .ue_w_slash
    cmp al, 'u'
    je .ue_w_uni

.ue_w_raw:
    mov [r13], al
    inc r13
    inc r10
    jmp .ue_write
.ue_w_nl:
    mov byte [r13], 10
    inc r13
    inc r10
    jmp .ue_write
.ue_w_cr:
    mov byte [r13], 13
    inc r13
    inc r10
    jmp .ue_write
.ue_w_tab:
    mov byte [r13], 9
    inc r13
    inc r10
    jmp .ue_write
.ue_w_backspace:
    mov byte [r13], 8
    inc r13
    inc r10
    jmp .ue_write
.ue_w_formfeed:
    mov byte [r13], 12
    inc r13
    inc r10
    jmp .ue_write
.ue_w_quote:
    mov byte [r13], 34
    inc r13
    inc r10
    jmp .ue_write
.ue_w_backslash:
    mov byte [r13], 92
    inc r13
    inc r10
    jmp .ue_write
.ue_w_slash:
    mov byte [r13], '/'
    inc r13
    inc r10
    jmp .ue_write

.ue_w_uni:
    ; r10 points at 'u'; digits at r10 + 1 .. r10 + 4
    mov r11, r10
    add r11, 1
    mov rcx, 0
    mov r8d, 4
.ue_w_parse_hex:
    movzx rax, byte [rbx + r11]
    call .ue_hex_value
    shl ecx, 4
    or ecx, eax
    inc r11
    dec r8d
    cmp r8d, 0
    jne .ue_w_parse_hex
    mov r10, r11

    cmp ecx, high_surrogate_min
    jb .ue_w_finalize
    cmp ecx, high_surrogate_max
    jbe .ue_w_high_surrogate
    cmp ecx, normal_cp_min
    jb .ue_malformed

.ue_w_finalize:
    ; ecx holds the code point; write UTF-8
    cmp ecx, utf8_1_limit
    jb .ue_w_utf8_1
    cmp ecx, utf8_2_limit
    jb .ue_w_utf8_2
    cmp ecx, utf8_3_limit
    jb .ue_w_utf8_3
    mov eax, ecx
    shr eax, 18
    or eax, utf8_3_prefix
    mov byte [r13], al
    mov eax, ecx
    shr eax, 12
    and eax, utf8_cont_mask
    or eax, utf8_continuation
    mov byte [r13 + 1], al
    mov eax, ecx
    shr eax, 6
    and eax, utf8_cont_mask
    or eax, utf8_continuation
    mov byte [r13 + 2], al
    mov eax, ecx
    and eax, utf8_cont_mask
    or eax, utf8_continuation
    mov byte [r13 + 3], al
    add r13, 4
    jmp .ue_write
.ue_w_utf8_3:
    mov eax, ecx
    shr eax, 12
    or eax, utf8_2_prefix
    mov byte [r13], al
    mov eax, ecx
    shr eax, 6
    and eax, utf8_cont_mask
    or eax, utf8_continuation
    mov byte [r13 + 1], al
    mov eax, ecx
    and eax, utf8_cont_mask
    or eax, utf8_continuation
    mov byte [r13 + 2], al
    add r13, 3
    jmp .ue_write
.ue_w_utf8_2:
    mov eax, ecx
    shr eax, 6
    or eax, utf8_1_prefix
    mov byte [r13], al
    mov eax, ecx
    and eax, utf8_cont_mask
    or eax, utf8_continuation
    mov byte [r13 + 1], al
    add r13, 2
    jmp .ue_write
.ue_w_utf8_1:
    mov byte [r13], cl
    inc r13
    jmp .ue_write

.ue_w_high_surrogate:
    ; ecx holds the high surrogate; the low escape is at r10
    mov rdx, rcx
    mov r11, r10
    add r11, 2
    mov rcx, 0
    mov r8d, 4
.ue_w_parse_low:
    movzx rax, byte [rbx + r11]
    call .ue_hex_value
    shl ecx, 4
    or ecx, eax
    inc r11
    dec r8d
    cmp r8d, 0
    jne .ue_w_parse_low
    mov r10, r11

    ; combine: 0x10000 + ((hi - high_surrogate_min) << 10) + (lo - low_surrogate_min)
    mov rax, rdx
    sub rax, high_surrogate_min
    shl rax, 10
    add rax, rcx
    sub rax, low_surrogate_min
    add rax, 65536
    mov rcx, rax
jmp .ue_w_finalize


.ue_ok:
    mov rax, r13
    sub rax, r15
    jmp .ue_done

.ue_malformed:
    xor rax, rax
    sub rax, 1
    jmp .ue_done

.ue_too_small:
    xor rax, rax
    sub rax, 2

.ue_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; hex digit: al in, rax out (0..15), or -1 if invalid
.ue_hex_value:
    movzx rax, al
    cmp rax, '0'
    jb .ue_hex_bad
    cmp rax, '9'
    jbe .ue_hex_digit
    cmp rax, 'A'
    jb .ue_hex_bad
    cmp rax, 'F'
    jbe .ue_hex_upper
    cmp rax, 'a'
    jb .ue_hex_bad
    cmp rax, 'f'
    jbe .ue_hex_lower
.ue_hex_bad:
    xor rax, rax
    sub rax, 1
    ret
.ue_hex_digit:
    sub rax, '0'
    ret
.ue_hex_lower:
    sub rax, 'a'
    add rax, 10
    ret
.ue_hex_upper:
    sub rax, 'A'
    add rax, 10
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

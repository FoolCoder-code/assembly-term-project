; HTTP/1.0 client for llama-swap: build a chat request, read the reply, extract content.
; Errors: -1 malformed, -2 buffer too small, -3 status not 200, -4 reply larger than buffer; socket errors are -errno.
; http_build_request(dst, cap, host, host_len, body, body_len)      -> bytes written
; http_build_chat_body(dst, cap, model, model_len, text, text_len)  -> bytes written (text is JSON-escaped)
; http_build_history_body(dst, cap, model, model_len, history, len)  -> bytes written (ADR 0005 payload)
;   -1 if the history is malformed, -2 if dst is too small. Worst case under 7 bytes per history byte.
; http_read_reply(fd, buf, cap)                                      -> bytes read until EOF
; http_extract_content(src, len, dst, cap)                           -> bytes of unescaped "content"
; http_format_usage(src, len, dst, cap)                              -> bytes of the usage line, 0 if none or no room
default rel

extern json_escape
extern json_unescape
extern recv_some
extern history_next

global http_build_request:function
global http_build_chat_body:function
global http_build_history_body:function
global http_read_reply:function
global http_extract_content:function
global http_format_usage:function

section .data
req_head:       db "POST /v1/chat/completions HTTP/1.0", 13, 10, "Host: "
req_head_len    equ $ - req_head
req_mid:        db 13, 10, "Content-Type: application/json", 13, 10, "Content-Length: "
req_mid_len     equ $ - req_mid
req_tail:       db 13, 10, "Connection: close", 13, 10, 13, 10
req_tail_len    equ $ - req_tail
chat_pre1:      db '{"model":"'
chat_pre1_len   equ $ - chat_pre1
chat_pre2:      db '","stream":false,"messages":[{"role":"user","content":"'
chat_pre2_len   equ $ - chat_pre2
chat_post:      db '"}]}'
chat_post_len   equ $ - chat_post
hist_mid:       db '","stream":false,"messages":['
hist_mid_len    equ $ - hist_mid
msg_user:       db '{"role":"user","content":"'
msg_user_len    equ $ - msg_user
msg_asst:       db '{"role":"assistant","content":"'
msg_asst_len    equ $ - msg_asst
msg_end:        db '"}'
msg_end_len     equ $ - msg_end
comma:          db ','
hist_end:       db ']}'
hist_end_len    equ $ - hist_end
content_key:    db '"content":'
content_key_len equ $ - content_key
usage_key:      db '"usage":'
usage_key_len   equ $ - usage_key
prompt_key:     db '"prompt_tokens":'
prompt_key_len  equ $ - prompt_key
compl_key:      db '"completion_tokens":'
compl_key_len   equ $ - compl_key
total_key:      db '"total_tokens":'
total_key_len   equ $ - total_key
prompt_label:   db 10, "[tokens: prompt "
prompt_label_len equ $ - prompt_label
compl_label:    db ", completion "
compl_label_len equ $ - compl_label
total_label:    db ", total "
total_label_len equ $ - total_label

section .text

; http_build_request: rdi=dst rsi=cap rdx=host rcx=host_len r8=body r9=body_len
http_build_request:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32                  ; room for the decimal Content-Length

    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rbp, r9

    mov rax, rbp                 ; count decimal digits of body_len into r10
    mov r10d, 1
    mov ecx, 10
.count:
    cmp rax, 10
    jb .count_done
    xor edx, edx
    div rcx
    inc r10
    jmp .count
.count_done:

    mov rax, rbp                 ; write the digits backwards into [rsp .. rsp+r10)
    lea r8, [rsp + r10]
.write_digit:
    xor edx, edx
    div rcx
    add dl, '0'
    dec r8
    mov [r8], dl
    test rax, rax
    jnz .write_digit

    mov r11, r14                 ; total = head + host + mid + digits + tail + body
    add r11, rbp
    add r11, r10
    add r11, req_head_len + req_mid_len + req_tail_len
    cmp r11, r12
    ja .req_small

    mov rdi, rbx
    lea rsi, [req_head]
    mov rcx, req_head_len
    rep movsb
    mov rsi, r13                 ; host
    mov rcx, r14
    rep movsb
    lea rsi, [req_mid]
    mov rcx, req_mid_len
    rep movsb
    mov rsi, rsp                 ; Content-Length digits
    mov rcx, r10
    rep movsb
    lea rsi, [req_tail]
    mov rcx, req_tail_len
    rep movsb
    mov rsi, r15                 ; body
    mov rcx, rbp
    rep movsb
    mov rax, r11
    jmp .req_out

.req_small:
    mov rax, -2
.req_out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; http_build_chat_body: rdi=dst rsi=cap rdx=model rcx=model_len r8=text r9=text_len
; text_len is pushed first, so it sits at [rsp+48] once the other pushes are done.
http_build_chat_body:
    push r9
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp

    mov rbx, rdi                 ; cursor
    mov r12, rdi                 ; start
    lea r13, [rdi + rsi]         ; end
    mov r14, rdx
    mov r15, rcx
    mov rbp, r8

    lea rsi, [chat_pre1]
    mov edx, chat_pre1_len
    call put_bytes
    test rax, rax
    js .cb_out
    mov rsi, r14
    mov rdx, r15
    call escape_into
    test rax, rax
    js .cb_out
    lea rsi, [chat_pre2]
    mov edx, chat_pre2_len
    call put_bytes
    test rax, rax
    js .cb_out
    mov rsi, rbp
    mov rdx, [rsp + 48]          ; text_len
    call escape_into
    test rax, rax
    js .cb_out
    lea rsi, [chat_post]
    mov edx, chat_post_len
    call put_bytes
    test rax, rax
    js .cb_out
    mov rax, rbx
    sub rax, r12
.cb_out:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    add rsp, 8
    ret

; http_build_history_body: rdi=dst rsi=cap rdx=model rcx=model_len r8=history r9=history_len
%macro PUT 2                    ; %1 = address, %2 = length
    lea rsi, [%1]
    mov edx, %2
    call put_bytes
    test rax, rax
    js .hb_out
%endmacro

http_build_history_body:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24                  ; [rsp] text, [rsp+8] text length, [rsp+16] role

    mov rbx, rdi                 ; cursor
    mov r12, rdi                 ; start
    lea r13, [rdi + rsi]         ; end
    mov r14, r8                  ; history
    mov r15, r9
    mov rbp, rdx                 ; model, until it is written
    mov [rsp], rcx

    PUT chat_pre1, chat_pre1_len
    mov rsi, rbp
    mov rdx, [rsp]
    call escape_into
    test rax, rax
    js .hb_out
    PUT hist_mid, hist_mid_len

    xor ebp, ebp                 ; history offset
.turn:
    mov rdi, r14
    mov rsi, r15
    mov rdx, rbp
    lea rcx, [rsp + 16]
    mov r8, rsp
    lea r9, [rsp + 8]
    call history_next wrt ..plt
    test rax, rax
    js .hb_out                   ; -1 malformed
    jz .turns_done
    test rbp, rbp                ; a comma before every turn but the first
    mov rbp, rax
    jz .open
    PUT comma, 1
.open:
    cmp byte [rsp + 16], 1
    jne .assistant
    PUT msg_user, msg_user_len
    jmp .content
.assistant:
    PUT msg_asst, msg_asst_len
.content:
    mov rsi, [rsp]
    mov rdx, [rsp + 8]
    call escape_into
    test rax, rax
    js .hb_out
    PUT msg_end, msg_end_len
    jmp .turn
.turns_done:
    PUT hist_end, hist_end_len
    mov rax, rbx
    sub rax, r12
.hb_out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; put_bytes: copy rdx bytes from rsi to the cursor rbx; end in r13. Returns 0 or -2.
put_bytes:
    mov rcx, r13
    sub rcx, rbx
    cmp rdx, rcx
    ja .pb_small
    mov rdi, rbx
    mov rcx, rdx
    rep movsb
    mov rbx, rdi
    xor eax, eax
    ret
.pb_small:
    mov rax, -2
    ret

; escape_into: json_escape rsi/rdx into the cursor rbx; end in r13. Returns 0 or -2.
escape_into:
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rbx
    mov rcx, r13
    sub rcx, rbx
    call json_escape wrt ..plt
    test rax, rax
    js .ei_err
    add rbx, rax
    xor eax, eax
.ei_err:
    ret

; http_read_reply: rdi=fd rsi=buf rdx=cap
http_read_reply:
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14, r14                 ; bytes so far
.loop:
    mov rdx, r13
    sub rdx, r14                 ; space left
    jz .full                     ; a 0-length recv would look like EOF, so stop first
    mov rdi, rbx
    lea rsi, [r12 + r14]
    call recv_some wrt ..plt
    test rax, rax
    js .out
    jz .done
    add r14, rax
    jmp .loop
.full:
    sub rsp, 8                   ; buf is full: probe one byte to tell EOF from overflow
    mov rdi, rbx
    mov rsi, rsp
    mov edx, 1
    call recv_some wrt ..plt
    add rsp, 8
    test rax, rax
    js .out
    jz .done
    mov rax, -4
    jmp .out
.done:
    mov rax, r14
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; http_extract_content: rdi=src rsi=len rdx=dst rcx=cap
http_extract_content:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp

    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx

    cmp r12, 12                  ; "HTTP/1.0 200" needs 12 bytes
    jb .malformed
    cmp dword [rbx], 0x50545448  ; "HTTP"
    jne .malformed
    cmp byte [rbx + 4], '/'
    jne .malformed
    cmp byte [rbx + 5], '1'
    jne .malformed
    cmp byte [rbx + 6], '.'
    jne .malformed
    cmp dword [rbx + 8], 0x30303220 ; " 200"
    jne .bad_status

    xor r15, r15                 ; find "\r\n\r\n"
.find_hdr:
    lea rax, [r15 + 4]
    cmp rax, r12
    ja .malformed
    cmp dword [rbx + r15], 0x0A0D0A0D
    je .got_hdr
    inc r15
    jmp .find_hdr
.got_hdr:
    lea r15, [r15 + 4]
    mov rbp, r15

.find_key:                       ; find `"content":` in the body
    lea rax, [rbp + content_key_len]
    cmp rax, r12
    ja .malformed
    lea rsi, [rbx + rbp]
    lea rdi, [rel content_key]
    mov ecx, content_key_len
    call mem_eq
    test eax, eax
    jnz .got_key
    inc rbp
    jmp .find_key
.got_key:
    add rbp, content_key_len
.skip_ws:
    cmp rbp, r12
    jae .malformed
    cmp byte [rbx + rbp], ' '
    jne .after_ws
    inc rbp
    jmp .skip_ws
.after_ws:
    cmp byte [rbx + rbp], '"'
    jne .malformed
    inc rbp
    mov r15, rbp                 ; string starts here

.scan:                           ; find the closing quote, skipping escapes
    cmp rbp, r12
    jae .malformed
    cmp byte [rbx + rbp], '\'
    je .skip_esc
    cmp byte [rbx + rbp], '"'
    je .string_end
    inc rbp
    jmp .scan
.skip_esc:
    add rbp, 2
    jmp .scan
.string_end:
    lea rdi, [rbx + r15]         ; json_unescape(src, len, dst, cap)
    mov rsi, rbp
    sub rsi, r15
    mov rdx, r13
    mov rcx, r14
    call json_unescape wrt ..plt
    jmp .out

.bad_status:
    mov rax, -3
    jmp .out
.malformed:
    mov rax, -1
.out:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; http_format_usage: rdi=src rsi=len rdx=dst rcx=cap
; Writes "\n[tokens: prompt P, completion C, total T]" from the reply's usage object.
; A raw "usage": can only be a key: inside a string its quotes would be escaped.
%macro USAGE_FIELD 2            ; %1 = label, %2 = key
    lea rsi, [%1]
    mov edx, %1_len
    call put_bytes
    test rax, rax
    js .none
    mov rsi, rbp                ; search from the start of the usage object
    lea r10, [%2]
    mov r9d, %2_len
    call find_after
    test rax, rax
    jz .none
    call put_digits
    test rax, rax
    js .none
%endmacro

http_format_usage:
    push rbx
    push rbp
    push r12
    push r13
    push r14

    lea r14, [rdi + rsi]        ; end of the reply
    mov rbx, rdx                ; output cursor
    mov r12, rdx                ; output start
    lea r13, [rdx + rcx]        ; output end

    mov rsi, rdi
    lea r10, [usage_key]
    mov r9d, usage_key_len
    call find_after
    test rax, rax
    jz .none
    call skip_spaces
    cmp rax, r14
    jae .none
    cmp byte [rax], '{'         ; "usage": null has no numbers
    jne .none
    mov rbp, rax

    USAGE_FIELD prompt_label, prompt_key
    USAGE_FIELD compl_label, compl_key
    USAGE_FIELD total_label, total_key

    cmp rbx, r13
    jae .none
    mov byte [rbx], ']'
    inc rbx
    mov rax, rbx
    sub rax, r12
    jmp .out
.none:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; find_after: first r10/r9 key at or after rsi, before r14 -> pointer just past it, or 0
find_after:
    lea rax, [rsi + r9]
    cmp rax, r14
    ja .fa_none
    push rsi
    mov rdi, r10
    mov rcx, r9
    call mem_eq
    pop rsi
    test eax, eax
    jnz .fa_found
    inc rsi
    jmp find_after
.fa_found:
    lea rax, [rsi + r9]
    ret
.fa_none:
    xor eax, eax
    ret

; skip_spaces: rax -> rax at the first byte that is not a space, or r14
skip_spaces:
    cmp rax, r14
    jae .ss_done
    cmp byte [rax], ' '
    jne .ss_done
    inc rax
    jmp skip_spaces
.ss_done:
    ret

; put_digits: copy the number at rax (after spaces) to the cursor. Returns 0, or -1 if none or no room.
put_digits:
    call skip_spaces
    mov rsi, rax
    xor edx, edx                ; digit count
.pd_count:
    lea rax, [rsi + rdx]
    cmp rax, r14
    jae .pd_copy
    movzx eax, byte [rax]
    sub eax, '0'
    cmp eax, 9
    ja .pd_copy
    inc rdx
    jmp .pd_count
.pd_copy:
    test rdx, rdx
    jz .pd_none
    jmp put_bytes               ; tail call: returns 0 or -2
.pd_none:
    mov rax, -1
    ret

; mem_eq: rsi, rdi, rcx -> eax = 1 if the rcx bytes are equal, else 0
mem_eq:
    test rcx, rcx
    jz .eq
    mov r8b, [rsi]
    cmp r8b, [rdi]
    jne .ne
    inc rsi
    inc rdi
    dec rcx
    jmp mem_eq
.eq:
    mov eax, 1
    ret
.ne:
    xor eax, eax
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

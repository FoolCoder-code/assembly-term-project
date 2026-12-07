; HTTP/1.0 client for llama-swap: build a chat request, read the reply, extract content.
; Errors: -1 malformed, -2 buffer too small, -3 status not 200, -4 reply larger than buffer; socket errors are -errno.
; http_build_request(dst, cap, host, host_len, body, body_len)      -> bytes written
; http_build_chat_body(dst, cap, model, model_len, text, text_len)  -> bytes written (text is JSON-escaped)
; http_read_reply(fd, buf, cap)                                      -> bytes read until EOF
; http_extract_content(src, len, dst, cap)                           -> bytes of unescaped "content"
default rel

extern json_escape
extern json_unescape
extern recv_some

global http_build_request:function
global http_build_chat_body:function
global http_read_reply:function
global http_extract_content:function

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
content_key:    db '"content":'
content_key_len equ $ - content_key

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

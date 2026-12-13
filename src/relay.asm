; Relay: one REQUEST frame in, one call to the upstream, the reply out in RESPONSE frames (ADR 0010).
; Usage: relay BIND_IP:PORT UPSTREAM_IP:PORT MODEL
; Exit: 1 if it cannot listen or accept, 2 on a usage error. Otherwise it serves until killed.
; One child per connection. Protocol: ADR 0001. Upstream call: ADR 0003.
default rel

extern parse_addr
extern tcp_listen
extern tcp_accept
extern tcp_connect_timeout
extern tcp_set_timeouts
extern tcp_set_deadline
extern tcp_close
extern send_all
extern recv_some
extern frame_read
extern frame_write
extern http_build_history_body
extern history_next
extern http_build_request
extern http_read_line
extern http_check_status
extern http_sse_line
extern http_format_usage

global _start

FRAME_MAX   equ 65536
MODEL_MAX   equ 256
; Worst case: a frame of empty turns grows under 7x, a model byte up to 6x.
BODY_CAP    equ 7 * FRAME_MAX + 6 * MODEL_MAX + 4096
REQ_CAP     equ BODY_CAP + 4096                      ; plus the HTTP headers
REPLY_CAP   equ 1 << 20     ; the longest line of the upstream reply
USAGE_CAP   equ 128

; Seconds, ADR 0004. relay-fast (tests) assembles with -D overrides.
%ifndef CLIENT_RECV_S
%define CLIENT_RECV_S    10
%define CLIENT_SEND_S    10
%define CLIENT_TOTAL_S   30      ; all reads from one client
%define UPSTREAM_CONN_S  5
%define UPSTREAM_SEND_S  10
%define UPSTREAM_RECV_S  300     ; cold model load plus generation
%endif
EAGAIN      equ 11
REAP_S      equ 1           ; how often an idle relay collects finished children
WNOHANG     equ 1
CHILD_MAX   equ 8           ; live children; more clients wait in the backlog
CLOCK_MONOTONIC equ 1
RESULT_OK   equ 0           ; other values are ERR codes
RESULT_GONE equ 255

ROLE_USER     equ 1
TYPE_REQUEST  equ 1
TYPE_RESPONSE equ 2
TYPE_ERR      equ 3
FLAG_MORE     equ 0x02
FLAG_FIN      equ 0x04

ERR_HEADER    equ 1
ERR_TOO_LARGE equ 2
ERR_CONNECT   equ 3
ERR_UPSTREAM  equ 4        ; also a 200 reply that cannot be parsed
ERR_REPLY_BIG equ 5
ERR_TIMEOUT   equ 6

; %1 = label, %2 = code, %3 = message. An ERR payload is a big-endian code, then the text.
%macro ERR_MSG 3
%1: db 0, %2, %3
%1_len equ $ - %1
%endmacro

section .rodata
ERR_MSG err_header,   ERR_HEADER,    "malformed header"
ERR_MSG err_request,  ERR_HEADER,    "malformed request"
ERR_MSG err_large,    ERR_TOO_LARGE, "payload too large"
ERR_MSG err_connect,  ERR_CONNECT,   "upstream connection failed"
ERR_MSG err_status,   ERR_UPSTREAM,  "upstream status not 200"
ERR_MSG err_bad,      ERR_UPSTREAM,  "bad upstream reply"
ERR_MSG err_big,      ERR_REPLY_BIG, "upstream response too large"
ERR_MSG err_timeout,  ERR_TIMEOUT,   "upstream timed out"
msg_usage:  db "usage: relay BIND_IP:PORT UPSTREAM_IP:PORT MODEL", 10
msg_usage_len equ $ - msg_usage
log_listen: db "relay: listening on "
log_listen_len equ $ - log_listen
log_up:     db ", upstream "
log_up_len  equ $ - log_up
log_model:  db ", model "
log_model_len equ $ - log_model
log_turns:  db "relay: turns="
log_turns_len equ $ - log_turns
log_bytes:  db " bytes="
log_bytes_len equ $ - log_bytes
log_result: db " result="
log_result_len equ $ - log_result
log_ok:     db "ok"
log_err:    db "err-"
log_gone:   db "gone"
log_nl:     db 10
msg_listen: db "relay: cannot listen or accept", 10
msg_listen_len equ $ - msg_listen

section .bss
bind_ip:    resd 1
bind_port:  resw 1
up_ip:      resd 1
up_port:    resw 1
up_host:    resq 1          ; the upstream argument, sent as the Host header
up_host_len: resq 1
model:      resq 1
model_len:  resq 1
rtype:      resb 1
rflags:     resb 1
live:       resq 1          ; children not yet reaped
result:     resb 1          ; for the log line of this request
turns:      resq 1
nbytes:     resq 1
started:    resq 2          ; struct timespec
ended:      resq 2
logline:    resb 128
bind_text:  resq 1
iov:        resq 14         ; the startup line: seven (address, length) pairs
role:       resb 1          ; one turn of the request, for history_next
turn_text:  resq 1
turn_len:   resq 1
request:    resb FRAME_MAX  ; payload from the client
content:    resb FRAME_MAX  ; one piece of reply text
usage_text: resb USAGE_CAP  ; the usage line, sent in the last frame
usage_len:  resq 1
sent:       resq 1          ; reply bytes sent to the client
lstate:     resq 2          ; http_read_line: unread part of reply
line:       resq 1
body:       resb BODY_CAP
http_req:   resb REQ_CAP
reply:      resb REPLY_CAP

section .text

_start:
    cmp qword [rsp], 4
    jne usage

    mov rdi, [rsp + 16]
    mov [bind_text], rdi
    lea rsi, [bind_ip]
    lea rdx, [bind_port]
    call parse_addr
    test rax, rax
    js usage

    mov rdi, [rsp + 24]
    mov [up_host], rdi
    lea rsi, [up_ip]
    lea rdx, [up_port]
    call parse_addr
    test rax, rax
    js usage
    mov rdi, [up_host]
    call strlen
    mov [up_host_len], rax

    mov rdi, [rsp + 32]
    mov [model], rdi
    call strlen
    cmp rax, MODEL_MAX
    ja usage
    mov [model_len], rax

    mov edi, [bind_ip]
    movzx esi, word [bind_port]
    call tcp_listen
    test rax, rax
    js listen_failed
    mov rbx, rax                ; listening fd
    mov rdi, rax
    mov esi, REAP_S             ; accept returns EAGAIN after this, to reap
    xor edx, edx
    call tcp_set_timeouts
    call log_start

accept_loop:
    xor edx, edx
    cmp qword [live], CHILD_MAX
    jae .full                   ; no room: sleep until a child exits
    mov edx, WNOHANG
.full:
    call reap
    cmp qword [live], CHILD_MAX
    jae accept_loop
    mov rdi, rbx
    call tcp_accept
    cmp rax, -EAGAIN
    je accept_loop
    test rax, rax
    js listen_failed
    mov r12, rax                ; client fd
    mov eax, 57                 ; fork
    syscall
    test rax, rax
    jz child
    js .parent
    inc qword [live]
.parent:
    mov rdi, r12                ; parent: the child owns it now; on a failed fork, hang up
    call tcp_close
    jmp accept_loop

; One connection per child (ADR 0007).
child:
    mov rdi, rbx
    call tcp_close              ; the listening socket is the parent's
    mov rdi, r12
    call serve
    mov rdi, r12
    call tcp_close
    mov eax, 60                 ; exit
    xor edi, edi
    syscall

listen_failed:
    lea rsi, [msg_listen]
    mov edx, msg_listen_len
    mov ebx, 1
    jmp die
usage:
    lea rsi, [msg_usage]
    mov edx, msg_usage_len
    mov ebx, 2
die:
    mov eax, 1                  ; write(stderr)
    mov edi, 2
    syscall
    mov eax, 60                 ; exit
    mov edi, ebx
    syscall

; reap: rdx=WNOHANG, or 0 to wait for the first child. Collects every child that has exited.
reap:
    mov eax, 61                 ; wait4(-1, NULL, rdx, NULL)
    mov edi, -1
    xor esi, esi
    xor r10d, r10d
    syscall
    test rax, rax
    jle .done
    dec qword [live]
    mov edx, WNOHANG            ; only the first wait may sleep
    jmp reap
.done:
    ret

; next_line: r12=upstream fd -> rax = length of the next line, at [line]
next_line:
    mov rdi, r12
    lea rsi, [reply]
    mov edx, REPLY_CAP
    lea rcx, [lstate]
    lea r8, [line]
    jmp http_read_line wrt ..plt

; strlen: rdi=str -> rax
strlen:
    xor eax, eax
.next:
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .next
.done:
    ret

; serve: rdi=client fd. Runs one exchange. The caller closes the fd.
serve:
    push rbx                    ; client fd
    push r12                    ; request length, then upstream fd
    push r13                    ; scratch length or result
    mov rbx, rdi

    mov byte [result], RESULT_GONE
    mov qword [turns], 0
    mov qword [nbytes], 0
    lea rsi, [started]
    call now

    mov esi, CLIENT_RECV_S
    mov rdi, rbx
    mov edx, CLIENT_SEND_S
    call tcp_set_timeouts
    mov rdi, rbx
    mov esi, CLIENT_TOTAL_S
    call tcp_set_deadline

    mov rdi, rbx
    lea rsi, [request]
    lea rdx, [rtype]
    lea rcx, [rflags]
    call frame_read
    cmp rax, -1
    je .bad_header
    cmp rax, -2
    je .too_large
    test rax, rax
    js .done                    ; the client left: nobody to answer
    mov r12, rax
    mov [nbytes], rax
    cmp byte [rtype], TYPE_REQUEST
    jne .bad_header
    test byte [rflags], FLAG_MORE
    jnz .bad_header             ; this relay does not join frames

    xor r13d, r13d              ; walk the history: offset
    mov byte [role], 0          ; stays 0 if there are no turns
.check_turn:
    lea rdi, [request]
    mov rsi, r12
    mov rdx, r13
    lea rcx, [role]
    lea r8, [turn_text]
    lea r9, [turn_len]
    call history_next
    test rax, rax
    js .bad_request
    jz .checked
    mov r13, rax
    inc qword [turns]
    jmp .check_turn
.checked:
    cmp byte [role], ROLE_USER  ; the last turn is the new line
    jne .bad_request

    lea rdi, [body]
    mov esi, BODY_CAP
    mov rdx, [model]
    mov rcx, [model_len]
    lea r8, [request]
    mov r9, r12
    call http_build_history_body ; cannot fail: checked above, and BODY_CAP covers the worst case
    test rax, rax
    js .bad_reply

    mov r9, rax                 ; body length
    lea rdi, [http_req]
    mov esi, REQ_CAP
    mov rdx, [up_host]
    mov rcx, [up_host_len]
    lea r8, [body]
    call http_build_request
    test rax, rax
    js .bad_reply
    mov r13, rax                ; request length

    mov edi, [up_ip]
    movzx esi, word [up_port]
    mov edx, UPSTREAM_CONN_S
    call tcp_connect_timeout
    test rax, rax
    js .no_upstream
    mov r12, rax                ; upstream fd

    mov rdi, rax
    mov esi, UPSTREAM_RECV_S
    mov edx, UPSTREAM_SEND_S
    call tcp_set_timeouts

    mov rdi, r12
    lea rsi, [http_req]
    mov rdx, r13
    call send_all
    test rax, rax
    js .upstream_err

    mov qword [lstate], 0
    mov qword [lstate + 8], 0
    mov qword [usage_len], 0
    mov qword [sent], 0
    call next_line              ; blocks while the model loads
    test rax, rax
    js .upstream_err
    mov rdi, [line]
    mov rsi, rax
    call http_check_status
    cmp rax, -3
    je .bad_status
    test rax, rax
    js .bad_reply
.header:
    call next_line
    test rax, rax
    js .upstream_err
    jnz .header

.event:
    call next_line
    test rax, rax
    js .upstream_err
    mov r13, rax                ; line length
    mov rdi, [line]
    mov rsi, r13
    lea rdx, [usage_text]
    mov ecx, USAGE_CAP
    call http_format_usage
    test rax, rax
    jz .text
    mov [usage_len], rax
.text:
    mov rdi, [line]
    mov rsi, r13
    lea rdx, [content]
    mov ecx, FRAME_MAX
    sub rcx, [sent]             ; all pieces together fit in one frame
    call http_sse_line
    cmp rax, -5                 ; [DONE]
    je .finished
    cmp rax, -2
    je .reply_big
    test rax, rax
    js .bad_reply
    jz .event                   ; never an empty piece
    mov r13, rax
    mov r8, rax
    mov rdi, rbx
    mov esi, TYPE_RESPONSE
    mov edx, FLAG_MORE
    lea rcx, [content]
    call frame_write
    test rax, rax
    jnz .done                   ; the client left; exiting closes the upstream too
    add [sent], r13
    jmp .event

.finished:
    mov r8, [usage_len]
    mov rax, [sent]
    add rax, r8
    cmp rax, FRAME_MAX
    jbe .last
    xor r8d, r8d                ; no room for the usage line
.last:
    mov rdi, rbx
    mov esi, TYPE_RESPONSE
    mov edx, FLAG_FIN
    lea rcx, [usage_text]
    call frame_write
    test rax, rax
    jnz .done
    mov byte [result], RESULT_OK
    jmp .done

.upstream_err:
    cmp rax, -4                 ; a line larger than the buffer (-4 is never -EINTR: recv retries it)
    je .reply_big
    cmp rax, -7                 ; the stream ended before [DONE]
    je .bad_reply
    cmp rax, -EAGAIN            ; an expired send or recv
    je .timed_out
    jmp .no_upstream

.bad_header:
    lea rcx, [err_header]
    mov r8d, err_header_len
    jmp .reject
.bad_request:
    lea rcx, [err_request]
    mov r8d, err_request_len
    jmp .reject
.too_large:
    lea rcx, [err_large]
    mov r8d, err_large_len
    jmp .reject
.no_upstream:
    lea rcx, [err_connect]
    mov r8d, err_connect_len
    jmp .send_err
.timed_out:
    lea rcx, [err_timeout]
    mov r8d, err_timeout_len
    jmp .send_err
.bad_status:
    lea rcx, [err_status]
    mov r8d, err_status_len
    jmp .send_err
.bad_reply:
    lea rcx, [err_bad]
    mov r8d, err_bad_len
    jmp .send_err
.reply_big:
    lea rcx, [err_big]
    mov r8d, err_big_len
.send_err:
    mov al, [rcx + 1]           ; the ERR code
    mov [result], al
    mov rdi, rbx
    mov esi, TYPE_ERR
    xor edx, edx
    call frame_write
    jmp .done

; The client may still be sending. Closing with unread data sends RST, which can
; destroy the ERR frame, so half-close and drain first.
; The total deadline also bounds this drain.
.reject:
    mov al, [rcx + 1]
    mov [result], al
    mov rdi, rbx
    mov esi, TYPE_ERR
    xor edx, edx
    call frame_write
    mov eax, 48                 ; shutdown(fd, SHUT_WR)
    mov rdi, rbx
    mov esi, 1
    syscall
.drain:
    mov rdi, rbx
    lea rsi, [request]
    mov edx, FRAME_MAX
    call recv_some
    test rax, rax
    jg .drain

.done:
    call log_request
    pop r13
    pop r12
    pop rbx
    ret

%macro EMIT 2                   ; %1 = address, %2 = length; appends at rdi
    lea rsi, [%1]
    mov ecx, %2
    rep movsb
%endmacro

; now: rsi=struct timespec to fill
now:
    push rdi
    mov eax, 228                ; clock_gettime
    mov edi, CLOCK_MONOTONIC
    syscall
    pop rdi
    ret

; put_number: append rax in decimal at rdi
put_number:
    mov ecx, 10
    xor r8d, r8d
.split:
    xor edx, edx
    div rcx
    add dl, '0'
    push rdx
    inc r8d
    test rax, rax
    jnz .split
.digits:
    pop rax
    stosb
    dec r8d
    jnz .digits
    ret

; "relay: turns=N bytes=N result=R S.Ts", one write so that children do not interleave
log_request:
    lea rsi, [ended]
    call now
    lea rdi, [logline]
    EMIT log_turns, log_turns_len
    mov rax, [turns]
    call put_number
    EMIT log_bytes, log_bytes_len
    mov rax, [nbytes]
    call put_number
    EMIT log_result, log_result_len
    movzx eax, byte [result]
    cmp al, RESULT_OK
    jne .not_ok
    EMIT log_ok, 2
    jmp .time
.not_ok:
    cmp al, RESULT_GONE
    jne .code
    EMIT log_gone, 4
    jmp .time
.code:
    push rax
    EMIT log_err, 4
    pop rax
    call put_number
.time:
    mov al, ' '
    stosb
    mov rax, [ended]            ; tenths of a second since the start
    sub rax, [started]
    imul rax, rax, 10
    mov rcx, rax
    mov rax, [ended + 8]
    sub rax, [started + 8]
    cqo
    mov r8, 100000000
    idiv r8                     ; -9..9, rounded toward zero
    test rdx, rdx
    jns .floor
    dec rax
.floor:
    add rax, rcx
    mov ecx, 10
    xor edx, edx
    div rcx
    push rdx
    call put_number
    mov al, '.'
    stosb
    pop rax
    add al, '0'
    stosb
    mov al, 's'
    stosb
    mov al, 10
    stosb
    lea rsi, [logline]
    mov rdx, rdi
    sub rdx, rsi
    mov eax, 1                  ; write(stderr)
    mov edi, 2
    syscall
    ret

; "relay: listening on A, upstream B, model M", from the arguments, in one writev
%macro IOV 3                    ; %1 = slot, %2 = address, %3 = length
    lea rax, [%2]
    mov [iov + %1 * 16], rax
    mov qword [iov + %1 * 16 + 8], %3
%endmacro

log_start:
    IOV 0, log_listen, log_listen_len
    mov rax, [bind_text]
    mov [iov + 16], rax
    mov rdi, rax
    call strlen
    mov [iov + 24], rax
    IOV 2, log_up, log_up_len
    mov rax, [up_host]
    mov [iov + 48], rax
    mov rax, [up_host_len]
    mov [iov + 56], rax
    IOV 4, log_model, log_model_len
    mov rax, [model]
    mov [iov + 80], rax
    mov rax, [model_len]
    mov [iov + 88], rax
    IOV 6, log_nl, 1
    mov eax, 20                 ; writev(stderr, iov, 7)
    mov edi, 2
    lea rsi, [iov]
    mov edx, 7
    syscall
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

; TCP helpers. System V ABI: args in rdi, rsi, rdx, rcx, r8, r9; return in rax; negative = -errno.
; long tcp_connect(uint32_t ip, uint16_t port)     ; host order, e.g. 0x7F000001, 9000; returns fd
; long send_all(long fd, const void *buf, size_t n) ; sends all n bytes; returns 0 or -errno
; long recv_some(long fd, void *buf, size_t n)      ; one recv; bytes, 0 if peer closed, or -errno
; long tcp_close(long fd)
; long tcp_listen(uint32_t ip, uint16_t port)      ; host order; returns a listening fd
; long tcp_accept(long fd)                         ; returns the connected fd
; long tcp_connect_timeout(uint32_t ip, uint16_t port, long secs)  ; -EINPROGRESS on expiry
; long tcp_set_timeouts(long fd, long recv_secs, long send_secs)   ; 0 secs = wait forever
;   An expired recv or send returns -EAGAIN; a closed peer returns 0 from recv.
; long tcp_set_deadline(long fd, long secs)        ; 0 secs = no deadline; one fd at a time
;   Once it passes, recv_some on that fd returns -ETIMEDOUT, even with data.
default rel

global tcp_connect:function
global send_all:function
global recv_some:function
global tcp_close:function
global tcp_listen:function
global tcp_accept:function
global tcp_connect_timeout:function
global tcp_set_timeouts:function
global tcp_set_deadline:function

section .bss
deadline_fd: resq 1
deadline:    resq 2             ; CLOCK_MONOTONIC { sec, nsec }; sec 0 = none

section .text

; long tcp_connect(uint32_t ip, uint16_t port)  ; ip、port 是 host 位元組序
tcp_connect:
    xor edx, edx                ; 0 = 不限時，接著走 tcp_connect_timeout
tcp_connect_timeout:            ; rdx = connect 逾時秒數
    push rbx
    push r12
    push r13
    sub rsp, 16                 ; 放 sockaddr_in
    mov r13, rdx

    mov word [rsp], 2          ; sin_family: AF_INET
    rol si, 8                   ; port 轉網路位元組序
    mov [rsp + 2], si           ; sin_port
    bswap edi                   ; ip 轉網路位元組序
    mov [rsp + 4], edi          ; sin_addr
    mov qword [rsp + 8], 0      ; sin_zero

    mov eax, 41                 ; Syscall: socket
    mov edi, 2                  ; AF_INET
    mov esi, 1                  ; SOCK_STREAM
    xor edx, edx                ; 協定 0
    syscall
    test rax, rax
    js .out                     ; 失敗，rax 已是 -errno
    mov rbx, rax                ; 存下 fd

    mov rdi, rax                ; Linux 的 SO_SNDTIMEO 也限制 connect
    mov esi, 21                 ; SO_SNDTIMEO
    mov rdx, r13
    call set_timeout
    test rax, rax
    js .fail

    mov eax, 42                 ; Syscall: connect
    mov rdi, rbx                ; fd
    mov rsi, rsp                ; sockaddr_in
    mov edx, 16                 ; addrlen
    syscall
    test rax, rax
    jns .connected

.fail:
    mov r12, rax                ; 存下 connect 錯誤
    mov eax, 3                  ; Syscall: close
    mov rdi, rbx
    syscall
    mov rax, r12                ; 回傳錯誤
    jmp .out

.connected:
    mov rax, rbx                ; 回傳 fd
.out:
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    ret

; long tcp_set_timeouts(long fd, long recv_secs, long send_secs)
tcp_set_timeouts:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx                ; send_secs
    mov rdx, rsi
    mov esi, 20                 ; SO_RCVTIMEO
    call set_timeout
    test rax, rax
    js .out
    mov rdi, rbx
    mov esi, 21                 ; SO_SNDTIMEO
    mov rdx, r12
    call set_timeout
.out:
    pop r12
    pop rbx
    ret

; set_timeout: rdi=fd esi=SO_RCVTIMEO|SO_SNDTIMEO rdx=seconds -> 0 or -errno
set_timeout:
    sub rsp, 16                 ; struct timeval { sec, usec }
    mov [rsp], rdx
    mov qword [rsp + 8], 0
    mov edx, esi                ; optname
    mov esi, 1                  ; SOL_SOCKET
    mov r10, rsp
    mov r8d, 16
    mov eax, 54                 ; setsockopt
    syscall
    add rsp, 16
    ret

; long send_all(long fd, const void *buf, size_t len)  ; 0 或 -errno
send_all:
    mov r10d, 0x4000            ; flags: MSG_NOSIGNAL，對端關閉回 -EPIPE 而非 SIGPIPE
    xor r8d, r8d                ; dest_addr: 0（已連線）
    xor r9d, r9d                ; addrlen: 0
.loop:
    test rdx, rdx               ; 還有沒送完的資料？
    jz .done
    mov eax, 44                 ; Syscall: sendto
    syscall
    cmp rax, -4                 ; -EINTR：被中斷，重試
    je .loop
    test rax, rax
    js .ret                     ; 其他錯誤，直接回傳
    add rsi, rax                ; 只送出一部分：往前移
    sub rdx, rax                ; 剩下的長度減少
    jmp .loop
.done:
    xor eax, eax
.ret:
    ret

; long recv_some(long fd, void *buf, size_t len)  ; 收到的 bytes、0（對端關閉）或 -errno
recv_some:
    xor r10d, r10d              ; flags: 0
    xor r8d, r8d                ; src_addr: 0（已連線）
    xor r9d, r9d                ; src_addrlen: 0
.again:
    mov eax, 45                 ; Syscall: recvfrom
    syscall
    cmp rax, -4                 ; -EINTR：重試
    je .again
    test rax, rax
    jle .ret
    cmp qword [deadline], 0
    je .ret
    cmp rdi, [deadline_fd]
    jne .ret

    push rax
    sub rsp, 16                 ; now { sec, nsec }
    mov eax, 228                ; clock_gettime(CLOCK_MONOTONIC, rsp)
    mov edi, 1
    mov rsi, rsp
    syscall
    mov rax, [rsp]
    mov rcx, [rsp + 8]
    add rsp, 16
    cmp rax, [deadline]
    jl .in_time
    jg .expired
    cmp rcx, [deadline + 8]
    jl .in_time
.expired:
    pop rax
    mov rax, -110               ; -ETIMEDOUT
.ret:
    ret
.in_time:
    pop rax
    ret

; long tcp_set_deadline(long fd, long secs)
tcp_set_deadline:
    mov [deadline_fd], rdi
    mov qword [deadline], 0
    test rsi, rsi
    jz .done
    push rsi
    mov eax, 228                ; clock_gettime(CLOCK_MONOTONIC, deadline)
    mov edi, 1
    lea rsi, [deadline]
    syscall
    pop rsi
    add [deadline], rsi
.done:
    xor eax, eax
    ret

; long tcp_close(long fd)
tcp_close:
    mov eax, 3                  ; Syscall: close
    syscall
    ret

; long tcp_listen(uint32_t ip, uint16_t port)  ; ip and port in host order
tcp_listen:
    push rbx
    push r12
    sub rsp, 24                 ; sockaddr_in (16) + int 1 for SO_REUSEADDR

    mov word [rsp], 2           ; AF_INET
    rol si, 8                   ; port to network order
    mov [rsp + 2], si
    bswap edi                   ; ip to network order
    mov [rsp + 4], edi
    mov qword [rsp + 8], 0
    mov dword [rsp + 16], 1

    mov eax, 41                 ; socket(AF_INET, SOCK_STREAM, 0)
    mov edi, 2
    mov esi, 1
    xor edx, edx
    syscall
    test rax, rax
    js .out
    mov rbx, rax

    mov eax, 54                 ; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &1, 4)
    mov rdi, rbx
    mov esi, 1
    mov edx, 2
    lea r10, [rsp + 16]
    mov r8d, 4
    syscall
    test rax, rax
    js .fail

    mov eax, 49                 ; bind
    mov rdi, rbx
    mov rsi, rsp
    mov edx, 16
    syscall
    test rax, rax
    js .fail

    mov eax, 50                 ; listen
    mov rdi, rbx
    mov esi, 8                  ; backlog
    syscall
    test rax, rax
    js .fail

    mov rax, rbx
    jmp .out
.fail:
    mov r12, rax                ; keep the error across close
    mov eax, 3
    mov rdi, rbx
    syscall
    mov rax, r12
.out:
    add rsp, 24
    pop r12
    pop rbx
    ret

; long tcp_accept(long fd)  ; retries an interrupted or already-aborted connection
tcp_accept:
    mov eax, 43                 ; accept(fd, NULL, NULL)
    xor esi, esi
    xor edx, edx
    syscall
    cmp rax, -4                 ; -EINTR
    je tcp_accept
    cmp rax, -103               ; -ECONNABORTED
    je tcp_accept
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

; TCP helpers. System V ABI: args in rdi, rsi, rdx, r8, r9; return in rax; negative = -errno.
; long tcp_connect(uint32_t ip, uint16_t port)     ; host order, e.g. 0x7F000001, 9000; returns fd
; long send_all(long fd, const void *buf, size_t n) ; sends all n bytes; returns 0 or -errno
; long recv_some(long fd, void *buf, size_t n)      ; one recv; bytes, 0 if peer closed, or -errno
; long tcp_close(long fd)
default rel

global tcp_connect:function
global send_all:function
global recv_some:function
global tcp_close:function

section .text

; long tcp_connect(uint32_t ip, uint16_t port)  ; ip、port 是 host 位元組序
tcp_connect:
    push rbx
    push r12
    sub rsp, 16                 ; 放 sockaddr_in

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

    mov eax, 42                 ; Syscall: connect
    mov rdi, rbx                ; fd
    mov rsi, rsp                ; sockaddr_in
    mov edx, 16                 ; addrlen
    syscall
    test rax, rax
    jns .connected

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
    pop r12
    pop rbx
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
    ret

; long tcp_close(long fd)
tcp_close:
    mov eax, 3                  ; Syscall: close
    syscall
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

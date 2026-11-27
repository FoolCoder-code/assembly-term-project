; TCP helpers on raw Linux syscalls, no libc.
; System V calling convention so Python ctypes can call them: args rdi, rsi, rdx, r8, r9;
; return rax; negative return values are -errno.

default rel

global tcp_connect:function
global send_all:function
global recv_some:function
global tcp_close:function

section .text

; long tcp_connect(uint32_t ip, uint16_t port)  ; ip and port in host order
tcp_connect:
    push rbx
    push r12
    sub rsp, 16                 ; struct sockaddr_in

    mov word [rsp], 2          ; sin_family = AF_INET
    rol si, 8                   ; port to network order
    mov [rsp + 2], si
    bswap edi                   ; ip to network order
    mov [rsp + 4], edi
    mov qword [rsp + 8], 0

    mov eax, 41                 ; socket(AF_INET, SOCK_STREAM, 0)
    mov edi, 2
    mov esi, 1
    xor edx, edx
    syscall
    test rax, rax
    js .out
    mov rbx, rax

    mov eax, 42                 ; connect(fd, &addr, 16)
    mov rdi, rbx
    mov rsi, rsp
    mov edx, 16
    syscall
    test rax, rax
    jns .connected

    mov r12, rax                ; keep -errno across close
    mov eax, 3
    mov rdi, rbx
    syscall
    mov rax, r12
    jmp .out

.connected:
    mov rax, rbx
.out:
    add rsp, 16
    pop r12
    pop rbx
    ret

; long send_all(long fd, const void *buf, size_t len)  ; 0 or -errno
send_all:
    mov r10d, 0x4000            ; MSG_NOSIGNAL: closed peer gives -EPIPE, not SIGPIPE
    xor r8d, r8d
    xor r9d, r9d
.loop:
    test rdx, rdx
    jz .done
    mov eax, 44                 ; sendto(fd, buf, len, flags, NULL, 0)
    syscall
    cmp rax, -4                 ; -EINTR: retry
    je .loop
    test rax, rax
    js .ret
    add rsi, rax                ; partial send: advance and go on
    sub rdx, rax
    jmp .loop
.done:
    xor eax, eax
.ret:
    ret

; long recv_some(long fd, void *buf, size_t len)  ; bytes, 0 on peer close, or -errno
recv_some:
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
.again:
    mov eax, 45                 ; recvfrom(fd, buf, len, 0, NULL, NULL)
    syscall
    cmp rax, -4                 ; -EINTR: retry
    je .again
    ret

; long tcp_close(long fd)
tcp_close:
    mov eax, 3
    syscall
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

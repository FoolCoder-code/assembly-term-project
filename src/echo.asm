; Echo client: usage `echo PORT` connects to 127.0.0.1:PORT.
; Reads up to 4096 bytes from stdin, sends them, reads back the same bytes
; (or until the peer closes), and writes them to stdout.
; Exit: 0 ok, 1 network or read error, 2 bad usage.

default rel

extern tcp_connect
extern send_all
extern recv_some
extern tcp_close

section .bss
buf: resb 4096

section .text
global _start

_start:
    cmp qword [rsp], 2          ; argc must be 2
    jne .usage
    mov rsi, [rsp + 16]         ; argv[1]

    xor eax, eax                ; parse decimal port into eax
.digit:
    movzx ecx, byte [rsi]
    test ecx, ecx
    jz .parsed
    sub ecx, '0'
    cmp ecx, 9
    ja .usage                   ; unsigned: also rejects chars below '0'
    imul eax, eax, 10
    add eax, ecx
    cmp eax, 65535
    ja .usage
    inc rsi
    jmp .digit
.parsed:
    test eax, eax
    jz .usage

    mov esi, eax
    mov edi, 0x7F000001         ; 127.0.0.1
    call tcp_connect
    test rax, rax
    js .fail
    mov rbx, rax

    xor eax, eax                ; read(0, buf, 4096)
    xor edi, edi
    lea rsi, [buf]
    mov edx, 4096
    syscall
    test rax, rax
    jle .close_fail             ; error or empty stdin
    mov r12, rax                ; r12 = bytes to echo

    mov rdi, rbx
    lea rsi, [buf]
    mov rdx, r12
    call send_all
    test rax, rax
    js .close_fail

    lea r14, [buf]              ; r14 = end of received data
    mov r13, r12                ; r13 = bytes still expected
.recv:
    test r13, r13
    jz .print
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r13
    call recv_some
    test rax, rax
    js .close_fail
    jz .print                   ; peer closed early: print what we have
    add r14, rax
    sub r13, rax
    jmp .recv

.print:
    mov eax, 1                  ; write(1, buf, received)
    mov edi, 1
    lea rsi, [buf]
    mov rdx, r14
    sub rdx, rsi
    syscall
    ; shortcut: a short write to stdout is not retried, add a loop if stdout can block

    mov rdi, rbx
    call tcp_close
    xor edi, edi
    jmp .exit

.close_fail:
    mov rdi, rbx
    call tcp_close
.fail:
    mov edi, 1
    jmp .exit
.usage:
    mov edi, 2
.exit:
    mov eax, 60
    syscall

section .note.GNU-stack noalloc noexec nowrite progbits

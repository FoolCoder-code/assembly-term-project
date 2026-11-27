; Echo client. Usage: `echo PORT` connects to 127.0.0.1:PORT.
; Reads up to 4096 bytes from stdin, sends them, reads the same count back (or until the peer closes), prints to stdout.
; Exit: 0 ok, 1 network or read error, 2 usage error.
default rel

extern tcp_connect
extern send_all
extern recv_some
extern tcp_close

section .bss
buf: resb 4096                  ; 收發共用的緩衝區

section .text
global _start

_start:
    cmp qword [rsp], 2          ; argc 必須是 2
    jne .usage
    mov rsi, [rsp + 16]         ; argv[1]

    xor eax, eax                ; 把十進位 port 解析到 eax
.digit:
    movzx ecx, byte [rsi]
    test ecx, ecx
    jz .parsed
    sub ecx, '0'
    cmp ecx, 9
    ja .usage                   ; 無號比較：同時擋掉 '0' 以下的字元
    imul eax, eax, 10
    add eax, ecx
    cmp eax, 65535
    ja .usage
    inc rsi
    jmp .digit
.parsed:
    test eax, eax
    jz .usage

    mov esi, eax                ; port
    mov edi, 0x7F000001         ; 127.0.0.1
    call tcp_connect
    test rax, rax
    js .fail
    mov rbx, rax                ; fd（tcp_* 保留 rbx 與 r12-r15）

    xor eax, eax                ; Syscall: read(0, buf, 4096)
    xor edi, edi                ; fd 0 = stdin
    lea rsi, [buf]
    mov edx, 4096
    syscall
    test rax, rax
    jle .close_fail             ; 錯誤或 stdin 為空
    mov r12, rax                ; r12 = 要 echo 的長度

    mov rdi, rbx
    lea rsi, [buf]
    mov rdx, r12
    call send_all
    test rax, rax
    js .close_fail

    lea r14, [buf]              ; r14 = 已收資料的結尾
    mov r13, r12                ; r13 = 還差幾 bytes
.recv:
    test r13, r13
    jz .print
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r13
    call recv_some
    test rax, rax
    js .close_fail
    jz .print                   ; 對端提早關閉：印出已收到的
    add r14, rax
    sub r13, rax
    jmp .recv

.print:
    mov eax, 1                  ; Syscall: write(1, buf, 已收長度)
    mov edi, 1                  ; fd 1 = stdout
    lea rsi, [buf]
    mov rdx, r14
    sub rdx, rsi
    syscall
    ; shortcut: stdout 只寫一次，短寫不重試；stdout 可能阻塞時加迴圈

    mov rdi, rbx
    call tcp_close
    xor edi, edi                ; 結束碼 0
    jmp .exit

.close_fail:
    mov rdi, rbx
    call tcp_close
.fail:
    mov edi, 1                  ; 網路錯誤
    jmp .exit
.usage:
    mov edi, 2                  ; 用法錯誤
.exit:
    mov eax, 60                 ; Syscall: exit
    syscall

section .note.GNU-stack noalloc noexec nowrite progbits

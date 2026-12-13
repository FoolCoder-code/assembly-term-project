; Render the Markdown of a reply on a color terminal (ADR 0008). System V ABI.
; void md_feed(long fd, const char *src, size_t len)   ; writes what can be decided, holds the rest
; void md_end(long fd)                                 ; writes the held bytes as typed and starts over
; One renderer per process. The input is already free of terminal controls (term_sanitize).
default rel

global md_feed:function
global md_end:function

SYS_WRITE   equ 1
OUT_CAP     equ 4096
PEND_CAP    equ 65536 + 16      ; a span can hold a whole reply

START       equ 0               ; at the start of a line, the prefix may still be a marker
TEXT        equ 1
STAR        equ 2               ; one '*' is held
BOLD        equ 3               ; "**..." is held
CODE        equ 4               ; "`..." is held

section .data
bold:       db 27, "[1m"
bold_len    equ $ - bold
color:      db 27, "[36m"
color_len   equ $ - color
reset:      db 27, "[0m"
reset_len   equ $ - reset
bullet:     db "• "
bullet_len  equ $ - bullet

section .bss
fd:         resq 1
out_len:    resq 1
pend_len:   resq 1
state:      resb 1
fence:      resb 1              ; inside a ``` block
closing:    resb 1              ; this line ends the block
heading:    resb 1
prefix:     resb 8              ; bytes replayed as text
out:        resb OUT_CAP
pend:       resb PEND_CAP

%macro PUT 2                    ; %1 = address, %2 = length
    lea rsi, [%1]
    mov rcx, %2
    call put
%endmacro

section .text

md_feed:
    push rbx
    push r12
    mov [fd], rdi
    mov rbx, rsi
    lea r12, [rsi + rdx]
.next:
    cmp rbx, r12
    jae .done
    movzx edi, byte [rbx]
    inc rbx
    call process
    jmp .next
.done:
    call flush
    pop r12
    pop rbx
    ret

md_end:
    mov [fd], rdi
    call end_of_line
    mov byte [fence], 0
    mov byte [closing], 0
    jmp flush

; end_of_line: write what is held, as typed, and drop the line's style
end_of_line:
    cmp byte [state], START
    jne .held
    cmp qword [pend_len], 0
    je .held
    cmp byte [fence], 0
    je .held
    PUT color, color_len
.held:
    call emit_pend
    mov al, [fence]
    or al, [heading]
    jz .done
    PUT reset, reset_len
.done:
    mov byte [heading], 0
    mov byte [state], START
    ret

; process: dil = next byte
process:
    cmp dil, 10
    jne .not_newline
    call end_of_line
    cmp byte [closing], 0
    je .newline
    mov byte [closing], 0
    mov byte [fence], 0
.newline:
    mov dil, 10
    jmp put_byte
.not_newline:
    cmp qword [pend_len], PEND_CAP
    jb .room
    push rdi
    call emit_pend
    pop rdi
    mov byte [state], TEXT
.room:
    cmp byte [state], TEXT
    je text
    ja .span
    call push_byte              ; START
    jmp classify
.span:
    cmp byte [state], STAR
    jne .held
    cmp dil, '*'
    jne .lone
    mov byte [state], BOLD
    jmp push_byte
.lone:
    push rdi                    ; put uses dil
    call emit_pend
    pop rdi
    mov byte [state], TEXT
    jmp text
.held:
    call push_byte
    mov rax, [pend_len]
    cmp byte [state], CODE
    je .code
    cmp rax, 4                  ; BOLD closes on "**"
    jb .done
    lea rcx, [pend]
    cmp word [rcx + rax - 2], "**"
    jne .done
    mov byte [state], TEXT
    cmp rax, 4
    je emit_pend                ; "****" holds nothing
    mov edi, 2
    lea rsi, [bold]
    mov edx, bold_len
    jmp emit_span
.code:
    cmp dil, '`'
    jne .done
    mov byte [state], TEXT
    cmp rax, 2
    je emit_pend
    mov edi, 1
    lea rsi, [color]
    mov edx, color_len
    jmp emit_span
.done:
    ret

; text: dil = byte of ordinary text
text:
    cmp byte [fence], 0
    jne put_byte
    cmp dil, '*'
    je .star
    cmp dil, '`'
    jne put_byte
    mov byte [state], CODE
    jmp push_byte
.star:
    mov byte [state], STAR
    jmp push_byte

; classify: pend is the start of a line. Decide what it is, or wait for more.
classify:
    lea r8, [pend]
    mov r9, [pend_len]
    xor r10d, r10d              ; leading spaces
.spaces:
    cmp r10, r9
    jae .wait
    cmp byte [r8 + r10], ' '
    jne .marker
    inc r10
    jmp .spaces
.marker:
    lea r8, [r8 + r10]          ; the rest, r11 bytes
    mov r11, r9
    sub r11, r10
    mov al, [r8]
    xor ecx, ecx                ; how many bytes repeat the first one
.same:
    cmp rcx, r11
    jae .counted
    cmp [r8 + rcx], al
    jne .counted
    inc rcx
    jmp .same
.counted:
    cmp al, '`'
    jne .not_tick
    cmp rcx, r11
    jne .plain
    cmp r11, 3
    jb .wait
    ja .plain
    cmp byte [fence], 0
    je .opens
    mov byte [closing], 1
.opens:
    mov byte [fence], 1
    jmp .fenced
.not_tick:
    cmp byte [fence], 0
    jne .fenced
    cmp al, '#'
    jne .not_hash
    cmp rcx, 6
    ja .replay
    cmp rcx, r11
    je .wait
    cmp byte [r8 + rcx], ' '
    jne .replay
    mov byte [heading], 1
    mov qword [pend_len], 0
    mov byte [state], TEXT
    PUT bold, bold_len
    ret
.not_hash:
    cmp al, '-'
    je .item
    cmp al, '*'
    jne .replay
.item:
    cmp r11, 1
    je .wait
    cmp byte [r8 + 1], ' '
    jne .replay
    mov qword [pend_len], 0
    mov byte [state], TEXT
    PUT pend, r10               ; the indent
    PUT bullet, bullet_len
    ret
.plain:                         ; backticks that are not a fence
    cmp byte [fence], 0
    je .replay
.fenced:                        ; a line inside, or at the edge of, a block
    mov byte [state], TEXT
    PUT color, color_len
    jmp emit_pend
.replay:                        ; not a marker: indent as it is, then the rest as text
    push rbx
    push r12
    mov rbx, r11                ; at most 7 bytes
    xor r12d, r12d
    lea rsi, [r8]
    lea rdi, [prefix]
    mov rcx, r11
    rep movsb
    PUT pend, r10
    mov qword [pend_len], 0
    mov byte [state], TEXT
.again:
    lea rax, [prefix]
    movzx edi, byte [rax + r12]
    call process
    inc r12
    cmp r12, rbx
    jb .again
    pop r12
    pop rbx
.wait:
    ret

; push_byte: append dil to pend
push_byte:
    mov rax, [pend_len]
    lea rcx, [pend]
    mov [rcx + rax], dil
    inc qword [pend_len]
    ret

emit_pend:
    mov rcx, [pend_len]
    mov qword [pend_len], 0
    lea rsi, [pend]
    jmp put

; emit_span: edi = marker length, rsi/edx = style. Writes pend without its two markers.
emit_span:
    push rdi
    mov rcx, rdx
    call put
    pop rdi
    mov rcx, [pend_len]
    sub rcx, rdi
    sub rcx, rdi
    lea rsi, [pend]
    add rsi, rdi
    call put
    mov qword [pend_len], 0
    PUT reset, reset_len
    cmp byte [heading], 0
    je .done
    PUT bold, bold_len          ; the reset took the heading's bold with it
.done:
    ret

; put: rsi = bytes, rcx = count
put:
    test rcx, rcx
    jz .done
    mov dil, [rsi]
    call put_byte
    inc rsi
    dec rcx
    jmp put
.done:
    ret

; put_byte: dil. Keeps rsi and rcx for put.
put_byte:
    mov rax, [out_len]
    lea rdx, [out]
    mov [rdx + rax], dil
    inc qword [out_len]
    cmp rax, OUT_CAP - 1
    je flush
    ret

flush:
    push rsi
    push rcx
    mov rdx, [out_len]
    test rdx, rdx
    jz .done
    mov eax, SYS_WRITE
    mov rdi, [fd]
    lea rsi, [out]
    syscall
    mov qword [out_len], 0
.done:
    pop rcx
    pop rsi
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

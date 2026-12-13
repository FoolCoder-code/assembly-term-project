; Line editor for a terminal (ADR 0008). System V ABI.
; long line_edit(char *buf, size_t cap, long bold)
;   Draws the ">>> " prompt and reads one edited line from fd 0, echoing on fd 1.
;   Returns its length, -1 to quit (Ctrl-C or Ctrl-D on an empty line, or end of input),
;   or -2 if more than cap bytes were typed.
;   The terminal is raw only inside this call.
default rel

global line_edit:function

SYS_READ    equ 0
SYS_WRITE   equ 1
SYS_IOCTL   equ 16
TCGETS      equ 0x5401
TCSETS      equ 0x5402
TIOCGWINSZ  equ 0x5413
EINTR       equ 4
ICRNL       equ 0x100           ; c_iflag, offset 0
RAW_LFLAGS  equ 0x800B          ; ISIG | ICANON | ECHO | IEXTEN, offset 12
VTIME_AT    equ 22              ; c_cc starts at offset 17
VMIN_AT     equ 23

PROMPT_COLS equ 4
TAB_COLS    equ 8
IN_CAP      equ 4096
LINE_CAP    equ 65537
STORE_CAP   equ 1 << 18         ; earlier lines, each as [length][text][length]

section .data
sgr_bold:   db 27, "[1m"
sgr_reset:  db 27, "[0m"
prompt:     db ">>> "
clear_down: db 13, 27, "[J"
newline:    db 13, 10

; 2-column and 0-column code points, as (first, last) pairs.
wide:       dd 0x1100, 0x115F, 0x2E80, 0x303E, 0x3041, 0x33FF, 0x3400, 0x4DBF, 0x4E00, 0x9FFF
            dd 0xA000, 0xA4CF, 0xAC00, 0xD7A3, 0xF900, 0xFAFF, 0xFE30, 0xFE4F, 0xFF00, 0xFF60
            dd 0xFFE0, 0xFFE6, 0x1F300, 0x1F64F, 0x1F900, 0x1F9FF, 0x20000, 0x3FFFD
wide_end:
zero:       dd 0x0300, 0x036F, 0x200B, 0x200F, 0x20D0, 0x20FF, 0xFE00, 0xFE0F, 0xFE20, 0xFE2F
zero_end:

section .bss
saved:      resb 64             ; struct termios as found
raw:        resb 64
winsize:    resw 4
inbuf:      resb IN_CAP         ; read but not yet used; kept for the next line
inpos:      resq 1
inlen:      resq 1
line:       resq 1              ; the caller's buffer
cap:        resq 1
len:        resq 1
cur:        resq 1              ; cursor, a byte offset
cols:       resq 1
crow:       resq 1              ; screen rows between the prompt and the cursor
bold:       resb 1
dirty:      resb 1              ; the screen is behind the buffer
drawn:      resb 1
over:       resb 1              ; something did not fit
saw_cr:     resb 1              ; swallow the LF of a CR LF
chr:        resb 4              ; the character being typed
clen:       resb 1              ; redraw: bytes of the character being placed
stored:     resq 1              ; bytes used in store
sel:        resq 1              ; recalled record in store; == stored for the new line
draftlen:   resq 1
draft:      resb LINE_CAP
store:      resb STORE_CAP
out:        resb LINE_CAP + 256

section .text

line_edit:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [line], rdi
    mov [cap], rsi
    mov [bold], dl
    xor eax, eax
    mov [len], rax
    mov [cur], rax
    mov [crow], rax
    mov [drawn], al
    mov [over], al
    mov byte [dirty], 1
    mov rax, [stored]
    mov [sel], rax
    call raw_on
    call window_width

.key:
    call getbyte
    test eax, eax
    js .quit
    mov r12b, [saw_cr]
    mov byte [saw_cr], 0
    cmp al, 13
    jne .not_cr
    mov byte [saw_cr], 1
    jmp .enter
.not_cr:
    cmp al, 10
    jne .not_lf
    test r12b, r12b
    jnz .key
    jmp .enter
.not_lf:
    cmp al, 27
    je .escape
    cmp al, 3
    je .ctrl_c
    cmp al, 4
    je .ctrl_d
    cmp al, 1
    je .home
    cmp al, 5
    je .end
    cmp al, 8
    je .backspace
    cmp al, 127
    je .backspace
    cmp al, 21
    je .clear
    cmp al, 9
    je .single
    cmp al, 32
    jb .key                     ; other control keys do nothing
    cmp al, 0x80
    jb .single

    mov ebx, 2                  ; ebx = bytes of the UTF-8 character
    cmp al, 0xC2
    jb .key
    cmp al, 0xDF
    jbe .multi
    mov ebx, 3
    cmp al, 0xEF
    jbe .multi
    mov ebx, 4
    cmp al, 0xF4
    ja .key
.multi:
    mov [chr], al
    mov r13d, 1
.more:
    call getbyte
    test eax, eax
    js .quit
    mov ecx, eax
    and ecx, 0xC0
    cmp ecx, 0x80
    jne .key
    lea rcx, [chr]
    mov [rcx + r13], al
    inc r13d
    cmp r13d, ebx
    jb .more
    jmp .insert
.single:
    mov [chr], al
    mov ebx, 1
.insert:
    mov rax, [len]
    add rax, rbx
    cmp rax, [cap]
    jbe .fits
    mov byte [over], 1
    jmp .key
.fits:
    mov rcx, [len]              ; move the tail right, from its end
    sub rcx, [cur]
    mov rsi, [line]
    add rsi, [len]
    dec rsi
    lea rdi, [rsi + rbx]
    std
    rep movsb
    cld
    lea rsi, [chr]
    mov rdi, [line]
    add rdi, [cur]
    mov rcx, rbx
    rep movsb
    add [len], rbx
    add [cur], rbx
    jmp .changed

.escape:                        ; CSI: ESC [ params final; SS3: ESC O final
    call getbyte
    test eax, eax
    js .quit
    cmp al, '['
    je .csi
    cmp al, 'O'
    jne .key
    call getbyte
    test eax, eax
    js .quit
    xor r13d, r13d
    jmp .final
.csi:
    xor r13d, r13d              ; the number, or -1 for several parameters
.param:
    call getbyte
    test eax, eax
    js .quit
    cmp al, 0x40
    jae .final
    cmp al, '0'
    jb .param
    cmp al, '9'
    ja .several
    test r13d, r13d
    js .param
    imul r13d, r13d, 10
    lea r13d, [r13 + rax - '0']
    and r13d, 0xFFFF
    jmp .param
.several:
    mov r13d, -1
    jmp .param
.final:
    test r13d, r13d
    js .key
    cmp al, 'A'
    je .up
    cmp al, 'B'
    je .down
    cmp al, 'C'
    je .right
    cmp al, 'D'
    je .left
    cmp al, 'H'
    je .home
    cmp al, 'F'
    je .end
    cmp al, '~'
    jne .key
    cmp r13d, 1
    je .home
    cmp r13d, 7
    je .home
    cmp r13d, 4
    je .end
    cmp r13d, 8
    je .end
    cmp r13d, 3
    je .delete
    jmp .key

.left:
    mov rax, [cur]
    test rax, rax
    jz .key
    call prev_char
    mov [cur], rax
    jmp .changed
.right:
    mov rax, [cur]
    cmp rax, [len]
    jae .key
    call next_char
    mov [cur], rax
    jmp .changed
.home:
    mov qword [cur], 0
    jmp .changed
.end:
    mov rax, [len]
    mov [cur], rax
    jmp .changed
.backspace:
    mov rax, [cur]
    test rax, rax
    jz .key
    call prev_char
    mov rbx, [cur]              ; delete [rax, rbx)
    jmp .remove
.ctrl_d:
    cmp qword [len], 0
    je .quit
.delete:
    mov rax, [cur]
    cmp rax, [len]
    jae .key
    call next_char
    mov rbx, rax
    mov rax, [cur]
.remove:
    mov [cur], rax
    mov rdi, [line]
    mov rsi, rdi
    add rdi, rax
    add rsi, rbx
    mov rcx, [len]
    sub rcx, rbx
    rep movsb
    sub rbx, rax
    sub [len], rbx
    jmp .changed
.ctrl_c:
    cmp qword [len], 0
    je .quit
.clear:
    mov qword [len], 0
    mov qword [cur], 0
    mov byte [over], 0
    jmp .changed

.up:
    mov rax, [sel]
    test rax, rax
    jz .key
    cmp rax, [stored]
    jne .older
    mov rsi, [line]             ; keep what was being typed
    lea rdi, [draft]
    mov rcx, [len]
    mov [draftlen], rcx
    rep movsb
.older:
    lea rcx, [store]
    mov eax, [rcx + rax - 4]
    add rax, 8
    sub [sel], rax
    call recall
    jmp .changed
.down:
    mov rax, [sel]
    cmp rax, [stored]
    jae .key
    lea rcx, [store]
    mov eax, [rcx + rax]
    add rax, 8
    add [sel], rax
    mov rax, [sel]
    cmp rax, [stored]
    jne .newer
    lea rsi, [draft]
    mov rdi, [line]
    mov rcx, [draftlen]
    mov [len], rcx
    mov [cur], rcx
    rep movsb
    jmp .changed
.newer:
    call recall
.changed:
    mov byte [dirty], 1
    jmp .key

.enter:
    mov rax, [len]              ; leave the cursor after the line
    mov [cur], rax
    call redraw
    lea rsi, [newline + 1]
    mov edx, 1
    call write_out
    mov r12, -2
    cmp byte [over], 0
    jne .leave
    call remember
    mov r12, [len]
    jmp .leave
.quit:
    mov r12, -1
.leave:
    call raw_off
    mov rax, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; getbyte: -> eax = next input byte, or -1. Redraws before it has to wait.
getbyte:
    mov rax, [inpos]
    cmp rax, [inlen]
    jb .have
    cmp byte [dirty], 0
    je .read
    call redraw
.read:
    mov eax, SYS_READ
    xor edi, edi
    lea rsi, [inbuf]
    mov edx, IN_CAP
    syscall
    cmp rax, -EINTR
    je .read
    test rax, rax
    jle .end
    mov [inlen], rax
    xor eax, eax
.have:
    lea rcx, [inbuf]
    mov [inpos], rax
    inc qword [inpos]
    movzx eax, byte [rcx + rax]
    ret
.end:
    mov eax, -1
    ret

; prev_char / next_char: rax = offset in the line -> start of the neighbouring character
prev_char:
    mov rcx, [line]
.back:
    dec rax
    jz .done
    mov dl, [rcx + rax]
    and dl, 0xC0
    cmp dl, 0x80
    je .back
.done:
    ret

next_char:
    mov rcx, [line]
.forward:
    inc rax
    cmp rax, [len]
    jae .done
    mov dl, [rcx + rax]
    and dl, 0xC0
    cmp dl, 0x80
    je .forward
.done:
    ret

; recall: copy the record at [sel] into the line
recall:
    lea rsi, [store]
    add rsi, [sel]
    mov ecx, [rsi]
    add rsi, 4
    mov [len], rcx
    mov [cur], rcx
    mov byte [over], 0
    mov rdi, [line]
    rep movsb
    ret

; remember: append the line to the store, unless it is empty or repeats the last one
remember:
    mov rcx, [len]
    test rcx, rcx
    jz .done
    cmp rcx, STORE_CAP - 8
    ja .done
    mov rax, [stored]
    test rax, rax
    jz .room
    lea rdx, [store]
    cmp [rdx + rax - 4], ecx
    jne .room
    lea rdi, [rdx + rax - 4]
    sub rdi, rcx
    mov rsi, [line]
    repe cmpsb
    je .done
.room:
    mov rax, [stored]           ; drop the oldest lines until it fits
    add rax, [len]
    add rax, 8
    cmp rax, STORE_CAP
    jbe .append
    mov eax, [store]
    add rax, 8
    lea rsi, [store]
    add rsi, rax
    lea rdi, [store]
    mov rcx, [stored]
    sub rcx, rax
    mov [stored], rcx
    rep movsb
    jmp .room
.append:
    lea rdi, [store]
    add rdi, [stored]
    mov rcx, [len]
    mov [rdi], ecx
    add rdi, 4
    mov rsi, [line]
    rep movsb
    mov rcx, [len]
    mov [rdi], ecx
    add rcx, 8
    add [stored], rcx
.done:
    ret

raw_on:
    mov eax, SYS_IOCTL
    xor edi, edi
    mov esi, TCGETS
    lea rdx, [saved]
    syscall
    lea rsi, [saved]
    lea rdi, [raw]
    mov ecx, 64
    rep movsb
    and dword [raw], ~ICRNL     ; CR and LF arrive as typed
    and dword [raw + 12], ~RAW_LFLAGS
    mov byte [raw + VTIME_AT], 0
    mov byte [raw + VMIN_AT], 1
    mov eax, SYS_IOCTL
    xor edi, edi
    mov esi, TCSETS
    lea rdx, [raw]
    syscall
    ret

raw_off:
    mov eax, SYS_IOCTL
    xor edi, edi
    mov esi, TCSETS
    lea rdx, [saved]
    syscall
    ret

window_width:
    mov eax, SYS_IOCTL
    mov edi, 1
    mov esi, TIOCGWINSZ
    lea rdx, [winsize]
    syscall
    mov ecx, 80
    test rax, rax
    jnz .set
    movzx eax, word [winsize + 2]
    cmp eax, TAB_COLS
    jb .set
    mov ecx, eax
.set:
    mov [cols], rcx
    ret

; write_out: rsi=bytes, rdx=count -> all of them to stdout
write_out:
    mov eax, SYS_WRITE
    mov edi, 1
    syscall
    cmp rax, -EINTR
    je write_out
    test rax, rax
    jle .done
    add rsi, rax
    sub rdx, rax
    jnz write_out
.done:
    ret

; The output is built at rdi.
%macro EMIT 2                   ; %1 = address, %2 = length
    lea rsi, [%1]
    mov ecx, %2
    rep movsb
%endmacro

; csi: append ESC [ rax final, with the final byte in dl
csi:
    mov byte [rdi], 27
    mov byte [rdi + 1], '['
    add rdi, 2
    mov r8b, dl
    mov ecx, 10
    xor r9d, r9d
.split:
    xor edx, edx
    div rcx
    add dl, '0'
    push rdx
    inc r9d
    test rax, rax
    jnz .split
.digits:
    pop rax
    mov [rdi], al
    inc rdi
    dec r9d
    jnz .digits
    mov [rdi], r8b
    inc rdi
    ret

; decode: rsi = a whole UTF-8 character -> eax = code point, ecx = its bytes
decode:
    movzx eax, byte [rsi]
    mov ecx, 1
    cmp al, 0x80
    jb .done
    mov ecx, 2
    mov edx, 0x1F
    cmp al, 0xE0
    jb .lead
    mov ecx, 3
    mov edx, 0x0F
    cmp al, 0xF0
    jb .lead
    mov ecx, 4
    mov edx, 0x07
.lead:
    and eax, edx
    mov edx, 1
.next:
    movzx r8d, byte [rsi + rdx]
    and r8d, 0x3F
    shl eax, 6
    or eax, r8d
    inc edx
    cmp edx, ecx
    jb .next
.done:
    ret

; width: eax = code point, rbx = column -> edx = columns it takes
width:
    cmp eax, 9
    jne .table
    mov rax, rbx                ; a tab goes to the next stop, but never wraps
    xor edx, edx
    mov r8d, TAB_COLS
    div r8
    mov r8, TAB_COLS
    sub r8, rdx
    mov rdx, [cols]
    sub rdx, rbx
    dec rdx
    cmp rdx, r8
    cmovg rdx, r8
    mov eax, 9
    ret
.table:
    lea r8, [zero]
.zero:
    cmp eax, [r8]
    jb .not_zero
    cmp eax, [r8 + 4]
    ja .not_zero
    xor edx, edx
    ret
.not_zero:
    add r8, 8
    lea rdx, [zero_end]
    cmp r8, rdx
    jb .zero
    lea r8, [wide]
.wide:
    cmp eax, [r8]
    jb .not_wide
    cmp eax, [r8 + 4]
    ja .not_wide
    mov edx, 2
    ret
.not_wide:
    add r8, 8
    lea rdx, [wide_end]
    cmp r8, rdx
    jb .wide
    mov edx, 1
    ret

; redraw: the prompt and the line, then put the terminal cursor where ours is.
; rbx = column, r12 = row, r13 = offset, r14/r15 = row and column of the cursor
redraw:
    push rbx
    push r12
    push r13
    push r14
    push r15
    lea rdi, [out]
    cmp byte [drawn], 0
    je .prompt                  ; the first time we are already at the start of a row
    mov rax, [crow]
    test rax, rax
    jz .clear
    mov dl, 'A'
    call csi
.clear:
    EMIT clear_down, 4
.prompt:
    cmp byte [bold], 0
    je .plain
    EMIT sgr_bold, 4
    EMIT prompt, PROMPT_COLS
    EMIT sgr_reset, 4
    jmp .text
.plain:
    EMIT prompt, PROMPT_COLS
.text:
    mov rsi, [line]
    mov rcx, [len]
    rep movsb

    mov ebx, PROMPT_COLS
    xor r12d, r12d
    xor r13d, r13d
    xor r14d, r14d
    xor r15d, r15d
.place:
    cmp r13, [len]
    jae .placed
    mov rsi, [line]
    add rsi, r13
    call decode
    mov [clen], cl              ; width clobbers rcx; chr may hold half a typed character
    call width
    lea rax, [rbx + rdx]
    cmp rax, [cols]
    jle .same_row
    inc r12
    xor ebx, ebx
.same_row:
    cmp r13, [cur]
    jne .advance
    mov r14, r12
    mov r15, rbx
.advance:
    add rbx, rdx
    movzx eax, byte [clen]
    add r13, rax
    jmp .place
.placed:
    cmp rbx, [cols]             ; a full last row: move to the next one ourselves
    jl .cursor
    EMIT newline, 2
    inc r12
    xor ebx, ebx
.cursor:
    mov rax, [cur]
    cmp rax, [len]
    jb .move
    mov r14, r12                ; at the end: the terminal is already there
    mov r15, rbx
    jmp .flush
.move:
    mov rax, r12
    sub rax, r14
    jz .column
    mov dl, 'A'
    call csi
.column:
    mov byte [rdi], 13
    inc rdi
    mov rax, r15
    test rax, rax
    jz .flush
    mov dl, 'C'
    call csi
.flush:
    mov [crow], r14             ; shortcut: a line taller than the screen redraws badly
    mov byte [drawn], 1
    mov byte [dirty], 0
    lea rsi, [out]
    mov rdx, rdi
    sub rdx, rsi
    call write_out
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section .note.GNU-stack noalloc noexec nowrite progbits

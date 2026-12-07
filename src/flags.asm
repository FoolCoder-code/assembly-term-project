; flags CLI：送出一個自訂 type / flags 的 frame，把收到的回覆 frame 印到 stdout
; 用法：build/flags PORT TYPE FLAGS < payload
default rel

; ---- 其他檔案的函數（呼叫時要寫 call xxx wrt ..plt）----
extern tcp_connect          ; tcp.asm
extern tcp_close            ; tcp.asm
extern frame_write          ; frame.asm
extern frame_read           ; frame.asm
extern frame_pack_header    ; frame.asm

global _start               ; 程式進入點，ld 會找這個名字

; ---- 常數 ----
FRAME_MAX   equ 65536
BUF_SIZE    equ FRAME_MAX + 1   ; 多 1 byte，read_stdin 才分得出「剛好 65536」和「超過」
HEADER_SIZE equ 8
PORT_MAX    equ 65535
TYPE_MAX    equ 3
FLAGS_MAX   equ 15              ; 只允許 bit 0~3（ACK、MORE、FIN、PING）
LOCALHOST   equ 0x7F000001      ; 127.0.0.1，host 位元組序

SYS_READ    equ 0
SYS_WRITE   equ 1
SYS_EXIT    equ 60
STDIN       equ 0
STDOUT      equ 1
STDERR      equ 2

EXIT_OK     equ 0
EXIT_NET    equ 1
EXIT_USAGE  equ 2

; ---- 錯誤訊息（印到 stderr；10 是換行 '\n'）----
section .data
msg_usage:      db "usage: flags PORT TYPE FLAGS < payload", 10
msg_usage_len   equ $ - msg_usage
msg_bad_type:   db "bad type: use 1-3", 10
msg_bad_type_len equ $ - msg_bad_type
msg_bad_flags:  db "bad flags: use 0-15", 10
msg_bad_flags_len equ $ - msg_bad_flags
msg_too_long:   db "payload too long: max 65536 bytes", 10
msg_too_long_len equ $ - msg_too_long

; ---- 執行時才寫入的 buffer（.bss啟動時全部是 0）----
section .bss
buf:    resb BUF_SIZE       ; 送和收共用：先放 stdin 的 payload，送完再拿來收回覆
hdr:    resb HEADER_SIZE    ; 印出用的 header（frame_pack_header 寫進來）
rtype:  resb 1              ; frame_read 寫入收到的 type
rflags: resb 1              ; frame_read 寫入收到的 flags

section .text


parse_uint:                
mov rax , 0 ;               ; 累計值 = 0
cmp byte [rdi] , 0 ;        ; 第一個字元就是 0 → 空字串
je .bad ;                   ; 空字串不合法（不然 "" 會被當成 0）
.while:
    movzx  ecx , byte [rdi] ; 讀 1 個字元到 ecx，高位補 0（rcx 的高 32 bit 也會清成 0）
    cmp ecx , 0             ; 是字串結尾的 0 嗎？
    je .done                ; 是 → 讀完了，rax 就是結果
    sub ecx , '0'           ; ASCII 轉數字：'0'~'9'（48~57）→ 0~9
    cmp ecx ,  9            ; 減完後應該是 0~9
    ja .bad                 ; 無號比較：大於 9，或比 '0' 小（減完變負數 = 很大的無號數）都擋掉
    imul  rax , rax , 10 ;  ; rax = rax × 10，往左移一個十進位位數
    add rax , rcx           ; 加上這一位數字
    cmp rax , rsi ;         ; 跟上限 max 比較
    ja .bad                 ; 超過 max → 不合法；每位都檢查，所以不會溢位
    inc rdi                 ; 指標往後移到下一個字元
    jmp .while              ; 繼續讀

.bad:
    mov rax , -1 ;          ; 格式錯誤：回傳 -1
.done:
    ret ;                   ; 回傳 rax（成功 = 數字，失敗 = -1）


read_stdin:                
mov r8, rdi ;               ; r8 = buf 指標（rdi 等一下要放 read 的 fd，會被蓋掉）
mov r9, rsi ;               ; r9 = cap = BUF_SIZE = 65537（rsi 等一下要放寫入位置）
mov r10 , 0 ;               ; r10 = got，已經讀了幾個 byte；r8~r10 不會被 syscall 破壞

.while:
    cmp r10 , r9 ;          ; buffer 滿了嗎？（got == 65537）
    jae .toolong            ; 讀滿了還沒到 EOF → payload 超過 65536
    .again:                 ; EINTR 重試從這裡開始：rax 要重新設定成 SYS_READ
    mov eax, SYS_READ       ; syscall 編號：read
    mov edi, STDIN          ; fd 0
    lea rsi, [r8 + r10]     ; 寫到 buf + got，接在已經讀到的資料後面
    mov rdx, r9             ; 最多讀 cap - got 個 byte，
    sub rdx, r10            ; 保證不會寫超過 buffer
    syscall                 ; rax = 讀到幾個 byte / 0 = EOF / < 0 = -errno；會破壞 rcx、r11
    cmp rax , -4            ; -EINTR（被訊號打斷，跟專案的 -4 無關，只是數字一樣）
    je .again               ; 重讀一次
    cmp rax , 0 ;
    jl .error ;             ; < 0：讀取錯誤
    jz .success             ; = 0：EOF，全部讀完了
    add r10 , rax           ; got += 這次讀到的數量
    jmp .while              ; 未到EOF，繼續讀

    .toolong:
        mov rax , -2 ;      ; 太長
        jmp .done
    .error:
        mov rax , -4 ;      ; 讀取錯誤：把各種 -errno 統一成 -4
        jmp .done
    .success:
        mov rax , r10 ;     ; 回傳總共讀到幾個 byte（0 ~ 65536）
    .done:
        ret

_start:                     ; 程式進入點：不是被 call 進來的，最後用 exit 結束，不 ret
    ; ---- 1. 檢查參數數量 ----
    cmp qword [rsp] , 4         ; argc 必須是 4（程式名稱 + PORT TYPE FLAGS）
    jne .usage                  ; 數量不對 → 印用法，exit 2

    ; ---- 2. 解析 PORT ----
    mov rdi , [rsp + 16]        ; argv[1]：PORT 字串的位址（用 mov 拿出指標的值）
    mov rsi , PORT_MAX          ; 上限 65535
    call parse_uint             ; 同一個檔案：直接 call，不加 wrt ..plt
    cmp rax , 0
    jle .usage                  ; 有號比較：-1（格式錯誤）和 0（port 0 不能連）都擋掉
    mov r12 , rax               ; r12 = port（要跨越之後的 call，放 callee-saved）

    ; ---- 3. 解析 TYPE ----
    mov rdi , [rsp + 24]        ; argv[2]：TYPE 字串的位址
    mov rsi , TYPE_MAX          ; 上限 3
    call parse_uint
    cmp rax , 1
    jl .bad_type                ; 有號比較：-1 和 0 都擋掉（type 只能 1~3）
    mov r13 , rax               ; r13 = type

    ; ---- 4. 解析 FLAGS ----
    mov rdi , [rsp + 32]        ; argv[3]：FLAGS 字串的位址
    mov rsi , FLAGS_MAX         ; 上限 15（只允許 bit 0~3）
    call parse_uint
    cmp rax , 0
    jl .bad_flags               ; 有號比較：只擋 -1，flags 0 是合法的
    mov r14 , rax               ; r14 = flags
                                ; 參數都檢查完了，還沒連線，所以參數錯誤時什麼都不會送出

    ; ---- 5. 讀 payload ----
    lea rdi , [buf]             ; buffer 的位址（用 lea 拿位址）
    mov rsi , BUF_SIZE          ; 65537：多 1 byte 用來偵測超過上限
    call read_stdin             ; 同一個檔案：直接 call
    cmp rax , -2
    je .too_long                ; 超過 65536 → 印錯誤，exit 2
    cmp rax , 0
    jl .fail                    ; 讀取錯誤（-4）→ exit 1；這時還沒連線，不用 close
    mov r15 , rax               ; r15 = payload 長度（0 ~ 65536）

    ; ---- 6. 連線 ----
    mov edi, LOCALHOST
    mov esi, r12d ; port
    call tcp_connect wrt ..plt  ; rax = socket 號碼 / < 0 = -errno（失敗時它自己已經 close 了）
    cmp rax, 0
    jl .fail
    mov rbx, rax ;socket號碼

    ; ---- 7. 送 frame ----
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    lea rcx, [buf]
    mov r8, r15
    call frame_write wrt ..plt
    cmp rax, 0
    jl .close_fail

    ; ---- 8. 收回覆 ----
    mov rdi , rbx               ; socket 號碼
    lea rsi , [buf]             ; payload 寫到 buf（送出的資料已經不用了，可以重複使用）
    lea rdx , [rtype]           ; 指標：type 寫到這裡
    lea rcx , [rflags]          ; 指標：flags 寫到這裡
    call frame_read wrt ..plt   ; rax = payload 長度 / < 0 = 錯誤
    cmp rax , 0
    jl .close_fail              ; 失敗：buf、rtype、rflags 的內容不可信，不能印
    mov r15 , rax               ; r15 = 收到的 payload 長度（送出的長度已經用不到）

    ; ---- 9. 重建 header（frame_read 只給拆開的值，要組回 8 bytes 才能印出完整 frame）----
    lea rdi , [hdr]             ; 指標：8 bytes header 寫到這裡
    movzx esi , byte [rtype]    ; type：從記憶體讀 1 byte，高位補 0
    movzx edx , byte [rflags]   ; flags
    mov ecx , r15d              ; length
    call frame_pack_header wrt ..plt   ; 剛收到的 frame 一定合法，不用檢查回傳值

    ; ---- 10. 印 header 到 stdout ----
    mov eax , SYS_WRITE
    mov edi , STDOUT
    lea rsi , [hdr]
    mov edx , HEADER_SIZE
    syscall                     ; 回來後 rax = 寫出的 byte 數，rcx、r11 被破壞

    ; ---- 11. 印 payload 到 stdout ----
    mov eax , SYS_WRITE         ; 一定要重新設定：上一次 syscall 已經把 rax 改掉了
    mov edi , STDOUT
    lea rsi , [buf]
    mov rdx , r15               ; 收到的 payload 長度（0 也可以，write 0 byte 什麼都不做）
    syscall
    ; shortcut: 跟 echo.asm 一樣，stdout 只寫一次、短寫不重試

    ; ---- 12. 關閉連線，exit 0 ----
    mov rdi , rbx
    call tcp_close wrt ..plt
    mov edi , EXIT_OK
    jmp .exit

    ; ---- 出口：用法錯誤（印訊息到 stderr，exit 2）----
    ; 每個 label 只負責放好「印哪一條訊息」，再跳到共用的 .print_err
.usage:
    lea rsi , [msg_usage]
    mov edx , msg_usage_len
    jmp .print_err
.bad_type:
    lea rsi , [msg_bad_type]
    mov edx , msg_bad_type_len
    jmp .print_err
.bad_flags:
    lea rsi , [msg_bad_flags]
    mov edx , msg_bad_flags_len
    jmp .print_err
.too_long:
    lea rsi , [msg_too_long]
    mov edx , msg_too_long_len
    ; 下一個就是 .print_err，不用 jmp
.print_err:
    mov eax , SYS_WRITE
    mov edi , STDERR            ; 錯誤訊息印到 stderr，不會混進 stdout
    syscall
    mov edi , EXIT_USAGE
    jmp .exit

    ; ---- 出口：網路 / 讀取錯誤（exit 1）----
.close_fail:                    ; 已經連線（rbx 有 fd）才能跳來這裡
    mov rdi , rbx
    call tcp_close wrt ..plt
    ; 不 jmp，直接往下執行 .fail
.fail:                          ; 還沒連線就失敗：沒有 fd 要關
    mov edi , EXIT_NET
.exit:                          ; edi = 結束碼
    mov eax , SYS_EXIT
    syscall







section .note.GNU-stack noalloc noexec nowrite progbits   ; 照抄，避免 linker 警告

;_start 對照表（build/flags PORT TYPE FLAGS < payload）
;參數      位置          意思
;argc      [rsp]         命令列參數的個數（值），必須是 4
;argv[0]   [rsp+8]       指標：程式名稱字串 "build/flags"（用不到）
;port      [rsp+16]      指標：PORT 字串，例如 "9000"，要用 parse_uint 轉成 1~65535
;type      [rsp+24]      指標：TYPE 字串，例如 "1"，要用 parse_uint 轉成 1~3
;flags     [rsp+32]      指標：FLAGS 字串，例如 "5"，要用 parse_uint 轉成 0~15
;payload   fd 0 (stdin)  要送出的資料，用 read_stdin 讀到 EOF，最多 65536 bytes
;輸出      位置          意思
;回覆      fd 1 (stdout) 成功時：收到的 frame（8 bytes header + payload 原始 bytes）
;錯誤訊息  fd 2 (stderr) 失敗時：一行錯誤說明；這時 stdout 什麼都不印
;結束碼    exit (edi)    意思
;0         成功
;1         網路錯誤（連不上、送出失敗、收到不合法或中斷的 frame）、stdin 讀取錯誤
;2         用法錯誤（argc 不是 4、port/type/flags 不合法、payload 超過 65536）


;parse_uint 對照表（只在 flags.asm 內部用，不加 global）
;參數      暫存器   意思
;str       rdi      指標：要轉換的字串（以 0 結尾，就是 argv[i]，例如 "9000"）
;max       rsi      允許的最大值（值），例如 65535、3、15
;回傳 rax  意思
;>= 0      轉出來的數字（0 ~ max）
;-1        格式錯誤：空字串、有不是 '0'~'9' 的字元、或超過 max


;read_stdin 對照表（只在 flags.asm 內部用，不加 global）
;參數      暫存器   意思
;buf       rdi      指標：讀進來的資料寫到這裡（至少要有 cap 個 byte）
;cap       rsi      buffer 大小（值），傳 BUF_SIZE = 65537
;回傳 rax  意思
;>= 0      讀到的 byte 數（0 ~ 65536，0 = stdin 是空的，也合法）
;-2        太長：buffer 讀滿了還沒到 EOF（payload 超過 65536）
;-4        讀取錯誤（read 回 < 0，而且不是 EINTR）






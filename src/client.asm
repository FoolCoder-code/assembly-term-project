; 聊天 client：一行一輪，把對話紀錄用 REQUEST frame 送給 relay，印出回覆（ADR 0005）
; 用法：build/client IP:PORT [MAX_TOKENS]
; MAX_TOKENS：歷史的 token 上限。沒有 tokenizer，用 bytes 估計：3 bytes 算 1 token
default rel

; ---- 其他檔案的函數（呼叫時要寫 call xxx wrt ..plt）----
extern tcp_connect          ; tcp.asm
extern tcp_close            ; tcp.asm
extern frame_write          ; frame.asm
extern frame_read           ; frame.asm
extern history_init         ; history.asm
extern history_append       ; history.asm
extern history_drop_first   ; history.asm
extern term_is_tty          ; term.asm
extern term_sanitize        ; term.asm
extern term_wait            ; term.asm
extern md_feed              ; markdown.asm
extern md_end               ; markdown.asm
extern line_edit            ; lineedit.asm

global _start               ; 程式進入點，ld 會找這個名字
global parse_addr:function  ; 公開給 ctypes 測試用（build/libclient.so）


; 寫一段固定文字：%1 = fd、%2 = 位址、%3 = 長度
%macro PRINT 3
    mov eax , SYS_WRITE
    mov edi , %1
    lea rsi , [%2]
    mov edx , %3
    syscall
%endmacro

; 這一行（buf，長度 r15）剛好是指令 %1 就跳到 %3
%macro COMMAND 3
    cmp r15 , %2
    jne %%no
    lea rsi , [buf]
    lea rdi , [%1]
    mov ecx , %2
    repe cmpsb
    je %3
%%no:
%endmacro

; 有顏色才印控制序列：%1 = out_color 或 err_color、%2 = fd、%3 = 序列、%4 = 長度
%macro STYLE 4
    cmp byte [%1] , 0
    je %%off
    PRINT %2, %3, %4
%%off:
%endmacro

; 保存 callee-saved 暫存器。push 5 個，所以之後 call 別人時 stack 是對齊的
    %macro SAVE_REGS 0
        push rbx
        push r12
        push r13
        push r14
        push r15
    %endmacro

    ; 還原，順序跟 SAVE_REGS 相反
    %macro RESTORE_REGS 0
        pop r15
        pop r14
        pop r13
        pop r12
        pop rbx
    %endmacro


; ---- 常數 ----
FRAME_MAX   equ 65536
BUF_SIZE    equ FRAME_MAX + 1   ; 多 1 byte，剛好 65536 bytes 的一行後面的 '\n' 才有地方讀進來
OCTET_MAX   equ 255             ; IP 每一段的上限
PORT_MAX    equ 65535
NUM_SIZE    equ 5               ; fmt_uint 的 buffer：65535 最多 5 位數
LINE_MAX    equ FRAME_MAX - 6   ; 扣掉 marker（1）和紀錄 header（5）
HIST_CAP    equ 2 * FRAME_MAX + 5   ; 放得下一個滿的 REQUEST 再加一個滿的回覆
RECORD_HDR  equ 5
BYTES_PER_TOKEN equ 3
TOKENS_MAX  equ 1000000

FLAG_MORE   equ 0x02            ; 後面還有 frame（ADR 0010）
ROLE_USER   equ 1               ; history 的角色（ADR 0005）
ROLE_ASSISTANT equ 2
REQUEST     equ 1               ; frame type（ADR 0001）
RESPONSE    equ 2
ERR         equ 3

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
msg_usage:          db "usage: client IP:PORT [MAX_TOKENS]", 10
msg_usage_len       equ $ - msg_usage
msg_bad_addr:       db "bad address: use IP:PORT, e.g. 127.0.0.1:9000", 10
msg_bad_addr_len    equ $ - msg_bad_addr
msg_too_long:       db "line too long: max 65530 bytes", 10
msg_too_long_len    equ $ - msg_too_long
msg_net:            db "network error", 10
msg_net_len         equ $ - msg_net
msg_bad_reply:      db "bad reply from relay", 10
msg_bad_reply_len   equ $ - msg_bad_reply
msg_relay_err:      db "relay error "      ; 後面接錯誤碼，所以沒有換行
msg_relay_err_len   equ $ - msg_relay_err
cmd_clear:          db "/clear"
cmd_clear_len       equ $ - cmd_clear
cmd_bye:            db "/bye"
cmd_bye_len         equ $ - cmd_bye
cmd_help:           db "/help"
cmd_help_len        equ $ - cmd_help
cmd_ask:            db "/?"
cmd_ask_len         equ $ - cmd_ask
msg_help:           db "Commands:", 10
                    db "  /clear      Forget the conversation", 10
                    db "  /bye        Exit (also Ctrl-D)", 10
                    db "  /help, /?   Show this help", 10
msg_help_len        equ $ - msg_help
banner_pre:         db "Relay at "
banner_pre_len      equ $ - banner_pre
banner_post:        db 10, "Send a message (/? for help)", 10, 10
banner_post_len     equ $ - banner_post
no_color:           db "NO_COLOR="
no_color_len        equ $ - no_color
sgr_dim:            db 27, "[2m"
sgr_red:            db 27, "[31m"
sgr_yellow:         db 27, "[33m"
sgr_reset:          db 27, "[0m"
SGR4                equ 4           ; "\e[1m"、"\e[2m"、"\e[0m" 的長度
SGR5                equ 5           ; "\e[31m"、"\e[33m" 的長度
msg_cleared:        db "history cleared", 10
msg_cleared_len     equ $ - msg_cleared
msg_dropped:        db "history full: dropped the oldest turns", 10
msg_dropped_len     equ $ - msg_dropped
usage_head:         db "[tokens: "        ; relay 加在回覆最後一行（ADR 0003）
usage_head_len      equ $ - usage_head
msg_colon:          db ": "                ; 錯誤碼和訊息中間
msg_colon_len       equ $ - msg_colon
nl:                 db 10                  ; 單獨一個換行


; ---- 執行時才寫入的 buffer（.bss 啟動時全部是 0）----
section .bss
buf:    resb BUF_SIZE       ; 送和收共用：先放讀到的一行，送完再拿來收回覆
hist:   resb HIST_CAP       ; 對話紀錄，本身就是 REQUEST 的 payload（ADR 0005）
ip:     resd 1              ; parse_addr 寫入的 IP（host 位元組序）
port:   resw 1              ; parse_addr 寫入的 port
soft:   resd 1              ; token 上限換算成 bytes
out_tty: resb 1             ; stdout 是不是終端機
out_color: resb 1           ; 這個 stream 要不要上色
err_color: resb 1
stored: resq 1              ; 回覆去掉 usage 行之後的長度
chatting: resb 1            ; stdin 和 stdout 都是終端機：有橫幅和提示符號
err_tty: resb 1             ; stderr 是不是終端機
answer: resb FRAME_MAX      ; 這一輪收到的回覆內文（原文，各段接起來）
clean:  resb FRAME_MAX      ; print_part 去掉控制字元後的內容
alen:   resq 1              ; answer 的長度
shown:  resq 1              ; answer 裡已經印出的長度
rtype:  resb 1              ; frame_read 寫入收到的 type
rflags: resb 1              ; frame_read 寫入收到的 flags（只看 MORE）
numbuf: resb NUM_SIZE       ; fmt_uint 把錯誤碼轉成文字寫在這裡


section .text
;parse_num 對照表（只在 client.asm 內部用，不加 global）
;參數      暫存器   意思
;str       rdi      指標：從這裡開始讀數字
;max       rsi      允許的最大值（值），例如 255、65535
;回傳 rax  意思
;>= 0      讀到的數字（0 ~ max）
;-1        一個數字都沒有，或超過 max
;回傳 rdx  意思
;指標      成功時：停下來的那個字元的位置（第一個不是 '0'~'9' 的字元）
parse_num:                  ; leaf function：只用 caller-saved 暫存器，不用 push/pop
    mov rax , 0             ; 累計值 = 0
    mov r8 , rdi            ; 記住起點，最後用來判斷有沒有讀到數字
    .while:
    movzx r9 , byte[rdi]    ; 讀 1 個字元，高位補 0
    sub r9, '0'             ; ASCII 轉數字：'0'~'9'（48~57）→ 0~9
    cmp r9 , 9              ; 減完後應該是 0~9
    ja .done                ; 無號比較：不是數字（'.'、':'、結尾的 0 減完是負數 = 很大的無號數）→ 停下來，不是錯誤
    imul rax, rax, 10       ; rax = rax × 10，往左移一個十進位位數
    add rax , r9            ; 加上這一位數字
    cmp rax , rsi           ; 跟上限 max 比較
    ja .error               ; 超過 max → 不合法；每位都檢查，所以不會溢位
    inc rdi                 ; 指標往後移到下一個字元
    jmp .while              ; 繼續讀

    .done:
    cmp rdi, r8             ; 停下來的位置 == 起點？
    je .error               ; 是 → 一個數字都沒讀到（例如 "1..2" 或 "a.b"）
    mov rdx , rdi           ; 第二個回傳值：停下來的那個字元的位置
    ret                     ; rax 已經是結果
    .error:
    mov rax , -1            ; 沒有數字或超過 max：回傳 -1
    ret

;parse_addr 對照表（global，給 ctypes 測試用）
;參數      暫存器   意思
;str       rdi      指標：要解析的字串（以 0 結尾，就是 argv[1]），例如 "127.0.0.1:9000"
;ip        rsi      指標：成功時把 IP 寫到這裡（4 bytes，host 位元組序，例如 127.0.0.1 = 0x7F000001）
;port      rdx      指標：成功時把 port 寫到這裡（2 bytes，1~65535）
;回傳 rax  意思
;0         成功
;-1        格式錯誤：不是「4 段 0~255 用 '.' 隔開 + ':' + 1~65535」，或結尾多了別的字元；失敗時 ip、port 都不會被寫
parse_addr:
    SAVE_REGS               ; 會 call parse_num，要跨 call 記住 5 個值 → 用 callee-saved；push 5 個剛好對齊
    mov rbx , rdi           ; rbx = 目前讀到哪裡（一開始是字串開頭）
    mov r12 , rsi           ; r12 = ip 要寫到哪裡
    mov r13 , rdx           ; r13 = port 要寫到哪裡（call parse_num 會蓋掉 rsi、rdx，所以先搬走）
    mov r14, 0              ; r14 = IP 累計值
    mov r15, 0              ; r15 = 已經讀了幾段
    .for:
    mov rdi, rbx            ; 從目前的位置開始讀
    mov rsi, OCTET_MAX      ; 每一段 0~255
    call parse_num          ; 同一個檔案：直接 call；rax = 數字 / -1，rdx = 停下來的位置
    cmp rax , 0
    jl .error               ; 沒有數字或超過 255
    shl r14d, 8             ; 前面的段往左移 1 byte
    or r14d, eax            ; 放進這一段，例如 127.0.0.1 → 0x7F000001（host 位元組序）
    mov rbx , rdx           ; rbx 指向分隔字元（下一次 call 會蓋掉 rdx，所以存起來）
    inc r15                 ; 第 r15 段讀完了
    cmp r15 , 4
    je .readPort            ; 4 段都讀完 → 後面要接 ':'
    cmp byte [rbx] , '.'    ; 第 1~3 段後面要接 '.'
    jne .error              ; 擋掉段數太少（"1.2.3:80"）和段數太多（"1.2.3.4.5:80"）
    inc rbx                 ; 跳過 '.'
    jmp .for

    .readPort:
    cmp byte [rbx] , ':'    ; 第 4 段後面要接 ':'
    jne .error
    inc rbx                 ; 跳過 ':'
    mov rdi, rbx
    mov rsi, PORT_MAX       ; port 上限 65535
    call parse_num
    cmp rax, 0
    jle .error              ; 有號比較：-1（格式錯誤）和 0（port 0 不能連）都擋掉
    cmp byte [rdx], 0       ; port 後面必須是字串結尾
    jne .error              ; 擋掉 "1.2.3.4:80x"
    mov [r12] , r14d        ; 全部檢查通過才寫入：IP 4 bytes
    mov [r13] , ax          ; port 2 bytes（寫 eax 會多蓋到後面 2 bytes）
    xor rax , rax           ; 成功回 0
    jmp .out

    .error:
    mov rax, -1             ; 格式錯誤；ip、port 都沒被寫
    .out:
    RESTORE_REGS            ; 還原，順序跟 SAVE_REGS 相反
    ret


;read_line 對照表（只在 client.asm 內部用，不加 global）
;參數      暫存器   意思
;buf       rdi      指標：讀進來的這一行寫到這裡（至少要有 cap 個 byte）
;cap       rsi      buffer 大小（值），傳 BUF_SIZE = 65537
;回傳 rax  意思
;>= 0      這一行的長度（不含 '\n'，0 ~ 65536；0 = 空行）
;-1        EOF，沒有下一行了
;-2        太長：超過 65536 bytes 還沒遇到 '\n' 或 EOF；剩下的部分已經讀掉丟棄
;-4        讀取錯誤（read 回 < 0，而且不是 EINTR）
read_line:                  ; leaf function（只有 syscall）：r8~r10 不會被 syscall 破壞，不用 push/pop
    mov r8 , rdi            ; r8 = buf 指標（rdi 等一下要放 read 的 fd，會被蓋掉）
    mov r9 , rsi            ; r9 = cap = BUF_SIZE = 65537
    mov r10 , 0             ; r10 = got，已經讀了幾個 byte

    .while:
    cmp r10, r9             ; buffer 滿了嗎？（got == 65537）
    jae .toolong            ; 讀滿了還沒遇到 '\n' 或 EOF → 這一行超過 65536
    .readStd:               ; EINTR 重試從這裡開始：rax 要重新設定成 SYS_READ
    mov eax , SYS_READ      ; syscall 編號：read
    mov edi , STDIN         ; fd 0
    lea rsi, [r8+r10]       ; 寫到 buf + got
    mov rdx , 1             ; 一次只讀 1 byte：看到 '\n' 就停，不會多讀到下一行
    syscall                 ; rax = 1 / 0 = EOF / < 0 = -errno；會破壞 rcx、r11
    cmp rax, -4             ; -EINTR（被訊號打斷，跟專案的 -4 無關，只是數字一樣）
    je .readStd             ; 重讀一次
    cmp rax, 0
    je .eof                 ; = 0：EOF
    jl .error               ; < 0：讀取錯誤

    cmp byte [r8+r10], 10   ; 剛讀到的是 '\n' 嗎？（中文的 UTF-8 每個 byte 都 >= 0x80，不會誤判）
    je .done                ; 是 → 這一行結束；不 inc，所以 '\n' 不算進長度
    inc r10                 ; got += 1
    jmp .while              ; 繼續讀

    .eof:
    test r10 , r10          ; 沒有換行但有內容，也算一行
    jnz .done
    mov rax , -1            ; 什麼都沒讀到：結束
    ret
    .done:
    mov rax , r10           ; 回傳這一行的長度（0 ~ 65536）
    ret
    .toolong:               ; 把這一行剩下的讀掉，不然會變成下一行
    mov eax , SYS_READ
    mov edi , STDIN
    mov rsi , r8
    mov edx , 1
    syscall
    cmp rax , -4            ; -EINTR
    je .toolong
    cmp rax , 0
    jle .dropped            ; EOF 或錯誤：下一次 read_line 會再看到
    cmp byte [r8] , 10
    jne .toolong
    .dropped:
    mov rax , -2            ; 太長
    ret
    .error:
    mov rax , -4            ; 讀取錯誤：把各種 -errno 統一成 -4
    ret




;fmt_uint 對照表（只在 client.asm 內部用，不加 global）
;參數      暫存器   意思
;end       rdi      指標：buffer 的尾巴（最後一個 byte 的下一個位置），數字會從這裡往前寫
;value     rsi      要轉換的數字（值），0 ~ 65535
;回傳 rax  意思
;指標      第一個數字字元的位置；長度 = end − rax
fmt_uint:
    mov rax , rsi           ; 被除數 = value（div 固定拿 rdx:rax 來除）
    mov ecx , 10            ; 除數 10

    .while:
    mov edx , 0             ; div 除的是 rdx:rax，rdx 一定要先清成 0，不然會算錯甚至當掉
    div rcx                 ; rax = 商，rdx = 餘數（0~9，就是目前的個位數）
    add dl , '0'            ; 數字 0~9 → 字元 '0'~'9'
    dec rdi                 ; 從尾巴往前一格
    mov [rdi] , dl          ; 寫入這一位
    test rax , rax          ; 商還沒變 0 → 還有更高的位數
    jnz .while              ; 先做再檢查，所以 value = 0 也會寫出 "0"

    mov rax , rdi           ; 回傳第一個數字字元的位置
    ret



;print_part：把 [rdi, rdi+rsi) 印到 stdout；終端機上先把去掉控制字元的內容寫到 clean
print_part:
    cmp byte [out_tty] , 0
    je .write
    lea rdx , [clean]
    call term_sanitize wrt ..plt
    mov rsi , rax
    lea rdi , [clean]
.write:
    mov rdx , rsi
    mov rsi , rdi
    mov eax , SYS_WRITE
    mov edi , STDOUT
    syscall
    ret

;print_reply：回覆的內文。上色的終端機轉 Markdown，其他照 print_part
print_reply:
    cmp byte [out_color] , 0
    je print_part
    lea rdx , [clean]
    call term_sanitize wrt ..plt
    mov rdx , rax
    lea rsi , [clean]
    mov edi , STDOUT
    jmp md_feed wrt ..plt

;end_markdown：印出 markdown 扣住的字、關掉顏色
end_markdown:
    cmp byte [out_color] , 0
    je .done
    mov edi , STDOUT
    jmp md_end wrt ..plt
.done:
    ret

;keep：把 buf 的前 rdi 個 byte 接到 answer 後面（呼叫者先確認放得下）
keep:
    mov rcx , rdi
    lea rsi , [buf]
    lea rdi , [answer]
    add rdi , [alen]
    add [alen] , rcx
    rep movsb
    ret

;whole_chars：rax = answer 去掉結尾不完整 UTF-8 字元後的長度（半個字等下一段再印）
whole_chars:
    mov rax , [alen]
    mov ecx , 1                 ; 往回看幾個 byte
.back:
    cmp rcx , rax
    ja .all
    mov rdx , rax
    sub rdx , rcx
    lea r8 , [answer]           ; 有索引的位址不能直接寫 [answer + rdx]（.so 會連結失敗）
    movzx edx , byte [r8 + rdx]
    mov r8d , edx
    and r8d , 0xC0
    cmp r8d , 0x80              ; 10xxxxxx：字的中間，繼續往回找開頭
    jne .lead
    inc ecx
    cmp ecx , 3
    jbe .back
    ret
.lead:
    mov r8d , 1                 ; 這個字應該有幾個 byte
    cmp edx , 0xC0
    jb .need
    inc r8d
    cmp edx , 0xE0
    jb .need
    inc r8d
    cmp edx , 0xF0
    jb .need
    inc r8d
.need:
    cmp r8d , ecx
    jbe .all
    sub rax , rcx
.all:
    ret

;end_line：這一輪印過內文就換行
end_line:
    call end_markdown
    cmp qword [alen] , 0
    je .done
    PRINT STDOUT, nl, 1
.done:
    ret


;strip_usage 對照表（只在 client.asm 內部用）
;參數      暫存器   意思
;buf       rdi      回覆的內容
;len       rsi      回覆的長度
;回傳 rax  拿掉最後一行的 "[tokens: ...]"（連同它前面的 '\n'）之後的長度；沒有這一行就是 len
strip_usage:                ; leaf function
    mov rax , rsi
    test rsi , rsi
    jz .done
    cmp byte [rdi+rsi-1] , ']'
    jne .done
    mov rcx , rsi
    .back:                  ; 往回找最後一個 '\n'
    dec rcx
    js .found               ; 整個回覆只有一行：rcx = -1
    cmp byte [rdi+rcx] , 10
    jne .back
    .found:
    lea rdx , [rcx+1]       ; 最後一行的開頭
    mov r8 , rsi
    sub r8 , rdx
    cmp r8 , usage_head_len
    jb .done
    lea rsi , [rdi+rdx]
    lea rdi , [usage_head]
    mov ecx , usage_head_len
    repe cmpsb
    jne .done
    xor eax , eax
    test rdx , rdx
    jz .done
    lea rax , [rdx-1]       ; 換行也不存
    .done:
    ret


;_start 對照表（build/client IP:PORT）
;參數      位置          意思
;argc      [rsp]         命令列參數的個數（值），必須是 2
;argv[0]   [rsp+8]       指標：程式名稱字串（用不到）
;addr      [rsp+16]      指標：IP:PORT 字串，例如 "100.64.0.1:9000"，要用 parse_addr 拆成 ip 和 port
;line      fd 0 (stdin)  一行一輪，直到 EOF；'\n' 不送出，最多 65530 bytes
;輸出      位置          意思
;回覆      fd 1 (stdout) 收到 RESPONSE 時：payload 原始 bytes；有 MORE 就邊收邊印，最後加一個 '\n'
;錯誤訊息  fd 2 (stderr) 一輪失敗時印一行說明（ERR 印 "relay error 碼: 訊息"），這輪不存，繼續下一行
;結束碼    exit (edi)    意思
;0         stdin 結束（中間某一輪失敗也是 0）
;1         stdin 讀取錯誤
;2         用法錯誤（argc 不是 2、IP:PORT 不合法）
;暫存器    rbx = socket、r13 = 已確定的歷史長度、r14 = 加上這一行的長度、r15 = 這行 / 回覆的長度
_start:
                            
                            
    ; ---- 1. 檢查參數數量 ----
    mov dword [soft] , FRAME_MAX    ; 沒給上限：只受一個 frame 限制
    cmp qword [rsp] , 2         ; argc 是 2（程式名稱 + IP:PORT）或 3
    je .args_ok
    cmp qword [rsp] , 3
    jne .usage
    mov rdi , [rsp + 24]        ; argv[2]：MAX_TOKENS
    mov rsi , TOKENS_MAX
    call parse_num
    cmp rax , 0
    jle .usage
    cmp byte [rdx] , 0          ; 後面不能有別的字元
    jne .usage
    imul eax , eax , BYTES_PER_TOKEN
    mov [soft] , eax
.args_ok:

    ; ---- 2. 解析 IP:PORT ----
    mov rdi , [rsp + 16]        ; argv[1]：IP:PORT 字串的位址（用 mov 拿出指標的值）
    lea rsi , [ip]              ; 指標：ip 寫到這裡
    lea rdx , [port]            ; 指標：port 寫到這裡
    call parse_addr             ; 同一個檔案：直接 call，不加 wrt ..plt
    cmp rax , 0
    jne .bad_addr

    mov edi , STDOUT
    call term_is_tty wrt ..plt
    mov [out_tty] , al
    mov edi , STDERR
    call term_is_tty wrt ..plt
    mov [err_tty] , al
    ; NO_COLOR 有設而且不是空的 → 全部不上色。envp 在 argv 後面
    mov rax , [rsp]
    lea rbx , [rsp + rax*8 + 16]    ; envp[0]
.env:
    mov rsi , [rbx]
    test rsi , rsi
    jz .color_on
    lea rdi , [no_color]
    mov ecx , no_color_len
    repe cmpsb                  ; 遇到第一個不同就停，不會讀超過字串結尾的 0
    jne .env_next
    cmp byte [rsi] , 0
    jne .color_done             ; 有值：保持 0
.env_next:
    add rbx , 8
    jmp .env
.color_on:
    mov al , [out_tty]
    mov [out_color] , al
    mov al , [err_tty]
    mov [err_color] , al
.color_done:

    mov edi , STDIN
    call term_is_tty wrt ..plt
    and al , [out_tty]
    mov [chatting] , al
    jz .banner_done
    PRINT STDOUT, banner_pre, banner_pre_len
    mov rsi , [rsp + 16]        ; argv[1]，解析過了
    xor edx , edx
.addr_len:
    cmp byte [rsi+rdx] , 0
    je .addr_done
    inc edx
    jmp .addr_len
.addr_done:
    mov eax , SYS_WRITE
    mov edi , STDOUT
    syscall
    PRINT STDOUT, banner_post, banner_post_len
.banner_done:

    lea rdi , [hist]
    mov esi , HIST_CAP
    call history_init wrt ..plt
    mov r13 , rax               ; r13 = 歷史長度（1，只有 marker）

    ; ---- 3. 讀一行 ----
.next_line:
    mov qword [alen] , 0
    mov qword [shown] , 0
    lea rdi , [buf]
    mov rsi , BUF_SIZE          ; 65537：多 1 byte 給剛好 65536 bytes 那一行的 '\n'
    cmp byte [chatting] , 0
    je .read
    movzx edx , byte [out_color]
    call line_edit wrt ..plt    ; 終端機：可以編輯的一行，回傳值同 read_line
    jmp .got_line
.read:
    call read_line
.got_line:
    cmp rax , -1
    je .bye                     ; EOF → exit 0
    cmp rax , -2
    je .too_long
    cmp rax , 0
    jl .stdin_fail              ; 讀取錯誤（-4）→ exit 1
    cmp rax , LINE_MAX
    ja .too_long                ; 歷史全丟掉也放不下
    mov r15 , rax               ; r15 = 這一行的長度

    ; ---- 3.3 指令：整行剛好是指令才算，不送出 ----
    COMMAND cmd_clear, cmd_clear_len, .clear
    COMMAND cmd_bye, cmd_bye_len, .quit
    COMMAND cmd_help, cmd_help_len, .help
    COMMAND cmd_ask, cmd_ask_len, .help

    ; ---- 3.5 放不下就丟最舊的一輪（問和答兩筆），再把這一行接上去 ----
    xor r12d , r12d             ; 有沒有丟過
.fit:
    lea rax , [r13 + r15 + RECORD_HDR]
    cmp rax , FRAME_MAX
    ja .drop                    ; byte 上限：一定要丟
    mov ecx , [soft]
    cmp rax , rcx
    jbe .fits
    cmp r13 , 1                 ; token 上限：只丟歷史，這一行本身超過也照送
    jbe .fits
.drop:
    lea rdi , [hist]
    mov rsi , r13
    call history_drop_first wrt ..plt
    lea rdi , [hist]
    mov rsi , rax
    call history_drop_first wrt ..plt   ; 紀錄一定成對，所以兩次都有東西可丟
    mov r13 , rax
    mov r12d , 1
    jmp .fit
.fits:
    test r12d , r12d
    jz .append
    STYLE err_color, STDERR, sgr_yellow, SGR5
    PRINT STDERR, msg_dropped, msg_dropped_len
    STYLE err_color, STDERR, sgr_reset, SGR4
.append:
    lea rdi , [hist]
    mov rsi , r13
    mov edx , HIST_CAP
    mov ecx , ROLE_USER
    lea r8 , [buf]
    mov r9 , r15
    call history_append wrt ..plt   ; 一定放得下
    mov r14 , rax               ; r14 = payload 長度；成功收到回覆才算進 r13

    ; ---- 4. 連線（一行一個連線）----
    mov edi , [ip]              ; IP（host 位元組序，tcp_connect 自己會轉）
    movzx esi , word [port]     ; port 只有 2 bytes，用 movzx 讀，高位補 0
    call tcp_connect wrt ..plt  ; rax = socket 號碼 / < 0 = -errno（失敗時它自己已經 close 了）
    cmp rax , 0
    jl .net_fail
    mov rbx , rax               ; rbx = socket 號碼

    ; ---- 5. 送 REQUEST（flags 固定 0，ADR 0001）----
    mov rdi , rbx
    mov esi , REQUEST
    mov edx , 0                 ; flags
    lea rcx , [hist]
    mov r8 , r14                ; 長度
    call frame_write wrt ..plt
    cmp rax , 0
    jl .close_fail              ; 已經連線了，要先 close

    ; ---- 5.5 終端機上等回覆時畫 spinner ----
    cmp byte [out_tty] , 0
    je .receive
    mov rdi , rbx
    movzx esi , byte [out_color]
    call term_wait wrt ..plt

.receive:
    ; ---- 6. 收回覆 ----
    mov rdi , rbx
    lea rsi , [buf]             ; 送出的那一行已經用不到，buf 拿來收回覆
    lea rdx , [rtype]           ; 指標：type 寫到這裡
    lea rcx , [rflags]          ; 指標：flags 寫到這裡
    call frame_read wrt ..plt   ; rax = payload 長度 / < 0 = 錯誤
    cmp rax , 0
    jl .close_fail              ; 失敗：buf、rtype 的內容不可信，不能印
    mov r15 , rax               ; r15 = 收到的 payload 長度（送出的長度已經用不到）

    ; 有 MORE：回覆的一段。接到 answer，完整的字馬上印，再收下一個 frame
    cmp byte [rtype] , RESPONSE
    jne .closed
    test byte [rflags] , FLAG_MORE
    jz .closed
    mov rax , [alen]
    add rax , r15
    cmp rax , FRAME_MAX
    ja .too_big                 ; 各段加起來超過上限
    mov rdi , r15
    call keep
    call whole_chars            ; rax = answer 裡到最後一個完整字元的長度
    mov r12 , rax
    mov rsi , rax
    sub rsi , [shown]
    lea rdi , [answer]
    add rdi , [shown]
    call print_reply
    mov [shown] , r12
    jmp .receive
.too_big:
    mov rdi , rbx
    call tcp_close wrt ..plt
    jmp .bad_reply

    ; ---- 7. 關閉連線 ----
.closed:
    mov rdi , rbx
    call tcp_close wrt ..plt    ; 之後的錯誤都跳 .bad_reply，不能再跳 .close_fail（會 close 兩次）

    ; ---- 8. 依照 type 分流 ----
    cmp byte [rtype] , RESPONSE
    je .got_response
    cmp byte [rtype] , ERR
    je .got_err
    jmp .bad_reply              ; type 1（REQUEST）只能 client → relay，relay 回這個是錯的

    ; ---- 9. 最後一個 RESPONSE：剩下的內文和 usage 行 ----
.got_response:
    ; 先存進歷史（原文），再處理要印的內容
    lea rdi , [buf]
    mov rsi , r15
    call strip_usage            ; rax = 要存的內文長度
    mov [stored] , rax
    mov rdi , rax
    add rax , [alen]
    cmp rax , FRAME_MAX
    ja .bad_reply
    call keep
    lea rdi , [hist]
    mov rsi , r14
    mov edx , HIST_CAP
    mov ecx , ROLE_ASSISTANT
    lea r8 , [answer]
    mov r9 , [alen]
    call history_append wrt ..plt
    mov r13 , rax               ; 這一輪確定存下來了

    mov rsi , [alen]            ; 還沒印的內文
    sub rsi , [shown]
    lea rdi , [answer]
    add rdi , [shown]
    call print_reply
    call end_markdown           ; 回覆到此為止，扣住的字照原樣印
    mov r12 , [stored]
    cmp r12 , r15
    je .reply_end               ; 沒有 usage 行
    lea rax , [buf]
    cmp byte [rax + r12] , 10   ; 跳過換行本身
    jne .dim
    PRINT STDOUT, nl, 1         ; 換行在變暗之前印
    inc r12
.dim:
    STYLE out_color, STDOUT, sgr_dim, SGR4
    lea rdi , [buf]
    add rdi , r12
    mov rsi , r15
    sub rsi , r12
    call print_part
    STYLE out_color, STDOUT, sgr_reset, SGR4
.reply_end:
    PRINT STDOUT, nl, 1
    ; shortcut: 跟 flags.asm 一樣，stdout 短寫不重試
    cmp byte [chatting] , 0     ; 互動模式：回覆後空一行
    je .next_line
    PRINT STDOUT, nl, 1
    jmp .next_line

.clear:
    lea rdi , [hist]
    mov esi , HIST_CAP
    call history_init wrt ..plt
    mov r13 , rax
    STYLE err_color, STDERR, sgr_yellow, SGR5
    PRINT STDERR, msg_cleared, msg_cleared_len
    STYLE err_color, STDERR, sgr_reset, SGR4
    jmp .next_line
.help:
    PRINT STDOUT, msg_help, msg_help_len
    jmp .next_line

    ; ---- 10. ERR：印 "relay error 碼: 訊息" 到 stderr ----
.got_err:
    cmp r15 , 2
    jb .bad_reply               ; 無號比較：payload 至少要有 2 bytes 的錯誤碼
    movzx r12d , word [buf]     ; 錯誤碼，big-endian（例如 4 在線路上是 00 04）
    rol r12w , 8                ; 對調 2 個 byte → host 位元組序；r12 是 callee-saved，syscall 不會動它
    call end_line               ; 回覆印到一半：先換行

    STYLE err_color, STDERR, sgr_red, SGR5
    mov eax , SYS_WRITE
    mov edi , STDERR
    lea rsi , [msg_relay_err]
    mov edx , msg_relay_err_len
    syscall

    lea rdi , [numbuf + NUM_SIZE]   ; 尾巴：fmt_uint 從這裡往前寫
    mov rsi , r12
    call fmt_uint               ; rax = 第一個數字字元的位置
    mov rsi , rax
    lea rdx , [numbuf + NUM_SIZE]
    sub rdx , rsi               ; 長度 = 尾巴 − 開頭
    mov eax , SYS_WRITE
    mov edi , STDERR
    syscall

    mov eax , SYS_WRITE
    mov edi , STDERR
    lea rsi , [msg_colon]
    mov edx , msg_colon_len
    syscall

    sub r15 , 2                 ; 訊息長度 = payload 長度 − 2（上面已經確認 >= 2）
    cmp byte [err_tty] , 0
    je .print_err
    lea rdi , [buf + 2]
    mov rsi , r15
    mov rdx , rdi
    call term_sanitize wrt ..plt
    mov r15 , rax
.print_err:
    mov eax , SYS_WRITE
    mov edi , STDERR
    lea rsi , [buf + 2]         ; 訊息在錯誤碼後面
    mov rdx , r15
    syscall

    mov eax , SYS_WRITE
    mov edi , STDERR
    lea rsi , [nl]
    mov edx , 1
    syscall
    STYLE err_color, STDERR, sgr_reset, SGR4
    jmp .next_line

    ; ---- 出口：每個 label 只放好 rsi = 訊息、edx = 長度、r14d = 結束碼，再跳 .die ----
.usage:
    lea rsi , [msg_usage]
    mov edx , msg_usage_len
    mov r14d , EXIT_USAGE
    jmp .die
.bad_addr:
    lea rsi , [msg_bad_addr]
    mov edx , msg_bad_addr_len
    mov r14d , EXIT_USAGE
    jmp .die
.stdin_fail:
    lea rsi , [msg_net]
    mov edx , msg_net_len
    mov r14d , EXIT_NET
    ; 下一個就是 .die，不用 jmp
.die:                           ; 結束整個程式
    mov eax , SYS_WRITE
    mov edi , STDERR            ; 錯誤訊息印到 stderr，不會混進 stdout
    syscall                     ; syscall 只破壞 rax、rcx、r11，r14 還在
    mov edi , r14d              ; 結束碼
    jmp .exit
.bye:                           ; EOF：互動模式先換行
    cmp byte [chatting] , 0
    je .quit
    PRINT STDOUT, nl, 1
.quit:
    mov edi , EXIT_OK
.exit:                          ; edi = 結束碼
    mov eax , SYS_EXIT
    syscall

    ; ---- 只有這一輪失敗：印訊息，讀下一行 ----
.too_long:
    lea rsi , [msg_too_long]
    mov edx , msg_too_long_len
    jmp .skip
.close_fail:                    ; 已經連線（rbx 有 fd）才能跳來這裡
    mov rdi , rbx
    call tcp_close wrt ..plt    ; call 會破壞 rsi、rdx，所以訊息要在這之後才放
    ; 不 jmp，直接往下執行 .net_fail
.net_fail:
    lea rsi , [msg_net]
    mov edx , msg_net_len
    jmp .skip
.bad_reply:                     ; 連線已經關了，不能再 close
    lea rsi , [msg_bad_reply]
    mov edx , msg_bad_reply_len
.skip:                          ; rsi = 訊息、edx = 長度
    mov r12 , rsi
    mov r15d , edx
    call end_line
    STYLE err_color, STDERR, sgr_red, SGR5
    mov eax , SYS_WRITE
    mov edi , STDERR
    mov rsi , r12
    mov edx , r15d
    syscall
    STYLE err_color, STDERR, sgr_reset, SGR4
    jmp .next_line




section .note.GNU-stack noalloc noexec nowrite progbits   ; 避免 linker 警告


;tcp_connect 對照表（tcp.asm，別的檔案 → extern + wrt ..plt）
;參數      暫存器   意思
;ip        rdi      IP（只看 edi，host 位元組序，例如 0x7F000001）
;port      rsi      port（只看 si，host 位元組序，例如 9000）
;回傳 rax  意思
;>= 0      socket 號碼（fd）
;< 0       錯誤（-errno），例如 -111 = 連線被拒；失敗時它已經自己 close 了


;frame_write 對照表（frame.asm，別的檔案 → extern + wrt ..plt）
;參數      暫存器   意思
;fd        rdi      socket 號碼
;type      rsi      frame 的 type（只看 sil）；client 固定傳 REQUEST = 1
;flags     rdx      frame 的 flags（只看 dl）；client 固定傳 0（ADR 0001）
;payload   rcx      payload 在哪裡（buf 的位址）
;length    r8       payload 有幾個 byte（0 ~ 65536）
;回傳 rax  意思
;0         成功，header 和 payload 全部送出
;-1        type 或 flags 不合法，什麼都沒送
;-2        length 超過 65536，什麼都沒送
;-4        網路錯誤，可能已經送出一部分


;frame_read 對照表（frame.asm，別的檔案 → extern + wrt ..plt）
;參數      暫存器   意思
;fd        rdi      socket 號碼
;payload   rsi      payload 要寫到哪裡（呼叫者要準備至少 65536 bytes）
;type      rdx      指標：成功時把 type 寫到這裡（1 byte）
;flags     rcx      指標：成功時把 flags 寫到這裡（1 byte）
;回傳 rax  意思
;>= 0      成功，值 = payload 的長度（0 也是合法的）
;-1        header 不合法（version、type、reserved、保留 flag bit 有錯），payload 沒讀
;-2        length 超過 65536，payload 一個 byte 都沒讀
;-3        讀到一半對方關閉連線
;-4        網路錯誤


;tcp_close 對照表（tcp.asm，別的檔案 → extern + wrt ..plt）
;參數      暫存器   意思
;fd        rdi      要關閉的 socket 號碼
;回傳 rax  0 成功 / < 0 錯誤（-errno）；client 不檢查

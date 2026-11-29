;中文說明文，英文我看不懂



default rel

extern recv_some
extern send_all

global frame_pack_header:function ;宣告
global frame_parse_header:function ;宣告
global frame_read:function 
global frame_write:function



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
section .data
    FRAME_MAX     equ 65536
    VERSION equ 1 ;
    TYPE_MAX equ 3;
    TYPE_MIN equ 1 ;
    HEADER_SIZE equ 8


    

section .text

;frame_pack_header
;輸入: rdi:buf , sil:type , dl:flags , ecx:length
;ret rax
;如果長度過長將直接ret -2
;如果type錯誤ret -1
frame_pack_header: ;funtion1
    cmp ecx , FRAME_MAX ; 比較有沒有超過最大長度
    ja .length_error
    cmp sil , TYPE_MIN ; type < 1 不合法
    jb .header_error
    cmp sil , TYPE_MAX ; type > 3 不合法
    ja .header_error
    mov byte [rdi + 0] , VERSION ;
    mov byte [rdi + 1] , sil ;type
    mov byte [rdi + 2] , dl
    mov byte  [rdi + 3] , 0 ;rsv 
    bswap ecx ; 翻轉ecx
    mov dword [rdi + 4] , ecx ;length
    ;header寫入到此

.correctly:
    xor rax , rax ; 0
    ret 

.length_error:
    mov rax, -2          
    ret

.header_error:
    mov rax, -1
    ret



;frame_parse_header
;輸入: rdi:buf , rsi:type ptr , rdx:flags ptr , rcx:length ptr
;ret 在三個數入的地址
;ret -1 if header 不合法
;ret -2 if length 過大
;ret 0 if success
frame_parse_header: ;funtion2


    mov byte r8B , [rdi + 0] ;version 
    cmp r8B , VERSION ;
    jne .header_error

    mov byte r9B , [rdi + 1] ;
    cmp r9B , TYPE_MIN ; type < 1 不合法
    jb .header_error
    cmp r9B , TYPE_MAX ; type > 3 不合法
    ja .header_error

    mov byte r10B , [rdi + 2] ; flag ;
    test r10B, 0F0h
    jne .header_error ;

    mov byte r11B  , [rdi + 3] ;res
    cmp r11B , 0 ;
    jne .header_error 


    mov dword r8D ,  [rdi + 4] ;length
    bswap r8D ;
    cmp r8D ,  FRAME_MAX 
    ja .length_error

.correctly:
    mov [rsi] , r9B;
    mov [rdx] , r10b ;
    mov [rcx] , r8D;
    xor  rax , rax ;
    ret

.length_error:
    mov rax , -2 ;
    ret

.header_error:
    mov rax , -1 ;
    ret


;frame_read
;輸入 : rdi : socket num , rsi : payload ptr , rdx : type ptr, rcx : flag ptr 

frame_read:
    SAVE_REGS 
    sub rsp , 16 ; 保留給header 8 和length
    mov rbx , rdi ;socket num
    mov r12 , rsi ; payload ptr
    mov r13 , rdx ; type ptr
    mov r14 , rcx ;  flag ptr
    
    mov rdi , rbx ;
    mov rsi , rsp ;
    mov  rdx ,  HEADER_SIZE ;
    call read_exact ;
    cmp rax , 0 ;
    jne .error

    mov rdi , rsp ;
    mov rsi , r13 ;
    mov rdx , r14 
    lea rcx , [rsp + 8] ;
    call frame_parse_header ;
    cmp rax , 0 ;
    jne .error

    mov rdi , rbx ;
    mov rsi , r12 ;
    mov edx , [rsp + 8] ;
    call read_exact ;
    cmp rax , 0 ;
    jne .error

    mov eax , [rsp + 8] ;
    jmp .done

    .error:
        mov rax , rax ;對其好看用

    .done:
        add rsp , 16 ;
        RESTORE_REGS ;
        ret




;read_exact
;輸入 :  rdi :socket num, rsi : buf ptr , rdx : size n
;ret 0 if success
;ret -3 if disconnect
;ret -4 if 網路錯誤
read_exact:
    SAVE_REGS ;
    mov rbx , rdi ;
    mov r12 , rsi ;
    mov r13 , rdx ;size n
    mov r14 , rdx ; size minus
    mov r15 , 0 ;got
    mov rax , 0 ;
    .while:
                       
        mov rdi , rbx ; 復原socket num
        add r15 , rax ;增加收到的數量got
        add r12 , rax 
        mov rsi , r12 ;調整buf位址 
        sub r14 , rax ;
        mov rdx , r14; 
        cmp r15 , r13 
        je .done ;
        ja  .error_break       ; 超過了：不應該發生，直接回傳錯誤
        
        call recv_some wrt ..plt ; 呼叫TCP獲取
        cmp rax , 0 ;
        je .disconnect_break ; 斷線
        jl .error_break ;
 
            jmp .while 

    .done:
    xor rax , rax ;
    jmp .out 

        
    .disconnect_break:
        mov rax , -3
        jmp .out 

    .error_break:
        mov rax , -4
        jmp .out 


    .out:
        RESTORE_REGS ; 復原
        ret


; frame_write
;輸入 : rdi : socket num , sil : type , dl : flags , rcx : payload ptr , r8 : length
;ret 0 if success
;ret -1 if type 或 flags 不合法（什麼都沒送）
;ret -2 if length 過大（什麼都沒送）
;ret -4 if 網路錯誤（send_all 回 < 0）
frame_write:
    SAVE_REGS
    sub rsp , 16 ; 保留給header 8，另外 8 只是對齊用
    mov rbx , rdi ; socket 號碼
    mov r12 , rsi ; type
    mov r13 , rdx ; flags
    mov r14 , rcx ; payload ptr
    mov r15 , r8 ; length
    test r13b , 11110000b ; 只看 flags 那 1 byte，bit 4~7 是保留位，不能是 1
    jnz .flagerror

    ; 呼叫前參數設定
    mov rdi , rsp ; header buf 位址（stack 上的 8 bytes）
    mov rsi , r12 ; type
    mov rdx , r13 ; flags
    mov rcx , r15 ; length
    call frame_pack_header ; 同檔案，直接 call
    cmp rax , 0 ;
    jne .out ; -1 或 -2，rax 已經是錯誤碼，直接回傳，什麼都沒送

    ; 送 header
    mov rdi , rbx ; socket 號碼
    mov rsi , rsp ; header buf
    mov rdx , HEADER_SIZE ; 8
    call send_all wrt ..plt ; 別的檔案，要加 wrt ..plt
    cmp rax , 0 ;
    jl .neterror ; -errno 要換成 -4，免得跟 -1、-2 撞

    ; 送 payload（length 0 時 send_all 會直接回 0）
    mov rdi , rbx ; socket 號碼
    mov rsi , r14 ; payload ptr
    mov rdx , r15 ; length
    call send_all wrt ..plt ;
    cmp rax , 0 ;
    jl .neterror

    xor rax , rax ; 成功回 0
    jmp .out

    .neterror:
        mov rax , -4 ;
        jmp .out

    .flagerror:
        mov rax , -1 ;

    .out:
        add rsp , 16 ; 先還 stack
        RESTORE_REGS ; 再 pop
        ret









section .note.GNU-stack noalloc noexec nowrite progbits   ; 照抄，避免 linker 警告


;recv_some 對照表
 ;參數	暫存器	意思
;fd	rdi	socket 號碼
;buf	rsi	收到的資料要寫到哪裡
;n	rdx	最多收幾個 byte（buf 的剩餘空間）
;回傳 rax	意思
;> 0	這次實際收到幾個 byte，範圍是 1 到 n，不會超過 n
;0	對方關閉了連線
;< 0	錯誤（-errno）。例如 -104 是連線被重置，-11 是超時（如果有設定的話）



;frame_read 對照表
;參數      暫存器   意思
;fd        rdi      socket 號碼
;payload   rsi      payload 要寫到哪裡（呼叫者要準備至少 65536 bytes）
;type      rdx      指標：成功時把 type 寫到這裡
;flags     rcx      指標：成功時把 flags 寫到這裡
;回傳 rax  意思
;>= 0      成功，值 = payload 的長度（0 也是合法的）
;-1        header 不合法（parse 回的），payload 沒讀
;-2        length 超過 65536（parse 回的），payload 一個 byte 都沒讀
;-3        讀到一半對方關閉連線（read_exact 回的）
;-4        網路錯誤（read_exact 回的）



;read_exact 對照表
;參數      暫存器   意思
;fd        rdi      socket 號碼
;buf       rsi      要寫到哪裡
;n         rdx      一定要讀滿幾個 byte
;回傳 rax  0 成功 / -3 斷線 / -4 網路錯誤



;frame_parse_header 對照表
;參數      暫存器   意思
;buf       rdi      8 bytes header 的位址
;type      rsi      指標：type 寫到這
;flags     rdx      指標：flags 寫到這
;length    rcx      指標：length 寫到這（4 bytes）
;回傳 rax  0 成功 / -1 header 不合法 / -2 太長



;frame_write 對照表
;參數      暫存器   意思
;fd        rdi      socket 號碼
;type      rsi      frame 的 type（只看 sil，1~3）
;flags     rdx      frame 的 flags（只看 dl，0~15）
;payload   rcx      payload 在哪裡（呼叫者準備好的 buffer 位址）
;length    r8       payload 有幾個 byte（0 ~ 65536）
;回傳 rax  意思
;0         成功，header 和 payload 全部送出
;-1        type 不合法（pack 回的），什麼都沒送
;-2        length 超過 65536（pack 回的），什麼都沒送
;-4        網路錯誤（send_all 回 < 0），可能已經送出一部分



;frame_pack_header 對照表
;參數      暫存器   意思
;buf       rdi      指標：8 bytes header 寫到這裡
;type      rsi      frame 的 type（只看 sil，1~3）
;flags     rdx      frame 的 flags（只看 dl，目前不檢查）
;length    rcx      payload 長度（只看 ecx，0 ~ 65536）
;回傳 rax  0 成功 / -1 type 不合法 / -2 太長（失敗時 buf 沒被動）



;send_all 對照表（tcp.asm，別的檔案 → extern + wrt ..plt）
;參數      暫存器   意思
;fd        rdi      socket 號碼
;buf       rsi      要送的資料在哪裡
;n         rdx      要送幾個 byte（0 會直接回 0）
;回傳 rax  0 全部送完 / < 0 錯誤（-errno）
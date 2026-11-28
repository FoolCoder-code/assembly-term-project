;中文說明文，英文我看不懂



default rel

extern recv_some

global frame_pack_header:function ;宣告
global frame_parse_header:function ;宣告
global frame_read:function 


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
# 架構說明

[English](architecture.md) | 繁體中文

終端機（terminal）上的用戶端（client）透過自訂的訊框協定（frame protocol）和中繼伺服器（relay）溝通。中繼伺服器用 HTTP 呼叫 OpenAI 相容端點（OpenAI-compatible endpoint），再把回覆送回來。兩個程式都用 x86-64 NASM 寫成，直接使用系統呼叫（system call）。

設計背後的決策寫在英文的架構決策紀錄（Architecture Decision Record, ADR）：[0001](adr/0001-frame-protocol.md)、[0002](adr/0002-client-and-relay.md)、[0003](adr/0003-relay-to-llama-swap.md)、[0004](adr/0004-relay-timeouts.md)、[0005](adr/0005-conversation-history.md)、[0006](adr/0006-no-history-summary.md)、[0007](adr/0007-relay-process-model.md)、[0008](adr/0008-terminal-interface.md)、[0009](adr/0009-test-strategy.md) 和 [0010](adr/0010-streamed-replies.md)。

## 組成元件

```mermaid
flowchart LR
    user([使用者]) --> client[用戶端]
    client -- "訊框，經 TCP 和 Tailscale" --> relay[中繼伺服器]
    relay -- "HTTP" --> swap[OpenAI 相容端點]
    swap --> model[模型]

    subgraph local [你的電腦]
        user
        client
    end
    subgraph server [家用伺服器]
        relay
        swap
        model
    end
```

## 一次請求（request）

```mermaid
sequenceDiagram
    participant U as 使用者
    participant C as 用戶端
    participant R as 中繼伺服器
    participant L as 端點

    U->>C: 一行文字
    C->>R: REQUEST 訊框（對話紀錄和新的這一行）
    R->>R: JSON 跳脫，組 HTTP 請求
    R->>L: POST /v1/chat/completions（stream true）
    loop 串流的每個事件
        L-->>R: data: 行，帶一小段內容
        R-->>C: 有 MORE 的 RESPONSE 訊框（或 ERR 訊框）
        C-->>U: 印出這一段
    end
    L-->>R: data: [DONE]
    R-->>C: 最後一個 RESPONSE 訊框（用量行）
    C->>C: 把完整回覆存進紀錄
```

中繼伺服器接受連線之後，任何一步失敗都會送出 ERR 訊框。錯誤碼列在 ADR 0001。串流（streaming）的細節在 ADR 0010。

## 信任邊界（trust boundary）

| 區段 | 協定（protocol） | 保護 |
|---|---|---|
| 使用者到用戶端 | 終端機 | 本機 |
| 用戶端到中繼伺服器 | TCP 上的訊框 | Tailscale 加密連線。中繼伺服器沒有身分驗證（authentication）。 |
| 中繼伺服器到端點 | 明文 HTTP | 未加密，應放在同一台機器或信任的網路 |

從網路收到的每個長度欄位，使用前都會檢查。負載（payload）的上限定在 ADR 0001。

## 模組（module）

| 模組 | 使用者 | 用途 |
|---|---|---|
| tcp | 用戶端、中繼 | socket：連線、監聽、接受、送出全部位元組、接收、逾時（timeout）、關閉 |
| addr | 用戶端、中繼 | 解析 `IP:port` |
| frame | 用戶端、中繼 | 打包與解析標頭（header），讀一個完整的訊框 |
| history | 用戶端、中繼 | 附加與走訪對話的每一輪 |
| term | 用戶端 | 偵測終端機、清掉要印出文字裡的控制字元、顯示等待動畫（spinner） |
| lineedit | 用戶端 | 在原始模式（raw mode）下編輯一行，叫回之前的行 |
| markdown | 用戶端 | 回覆邊到邊排版 Markdown |
| json | 中繼 | 跳脫（escape）文字，把 JSON 字串還原成 UTF-8 |
| http | 中繼 | 組請求、逐行讀串流、取出每段 `content` |
| relay | 中繼 | 接受連線，跑一次交換 |
| client | 用戶端 | 聊天迴圈：讀一行、送出紀錄、印出並存下回覆 |

## 不在範圍內

工作階段（session）、TLS 和 DNS。

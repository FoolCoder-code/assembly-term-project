# assembly-term-project

[English](README.md) | 繁體中文

學校的期末專題：一個終端機（terminal）聊天用戶端（client）和一個中繼伺服器（relay），全部用 x86-64 NASM 寫成，直接使用 Linux 系統呼叫（system call），不連結 libc。用戶端把每一行送給中繼伺服器，中繼伺服器向 OpenAI 相容端點（OpenAI-compatible endpoint）要回覆，再送回來。

## 需求

x86-64 的 Linux，安裝 `nasm`、`ld`（binutils）和 `make`。測試另外需要 Python 3。

## 建置（build）與測試

```bash
make
```

第一次測試前先設定 Python：

```bash
python -m venv .venv
```

```bash
.venv/bin/pip install -r requirements.txt
```

```bash
make test
```

## 執行中繼伺服器

```bash
build/relay 0.0.0.0:9000 127.0.0.1:8100 your-model-name
```

| 參數（argument） | 意義 |
|---|---|
| `0.0.0.0:9000` | 中繼伺服器監聽（listen）的位址和通訊埠（port） |
| `127.0.0.1:8100` | OpenAI 相容端點的位址和通訊埠 |
| `your-model-name` | 送給端點的模型名稱，最多 256 位元組（byte） |

端點可以是任何用明文 HTTP、不需要 API 金鑰（API key）、以串流（streaming）回覆 `POST /v1/chat/completions` 的伺服器。程式不支援 TLS，所以要求 HTTPS 的雲端服務不能直接用。只實測過 llama-swap。

位址只能是 IPv4 數字，不做名稱查詢。參數錯誤時結束碼（exit status）是 2，無法監聽時是 1。每個請求（request）會在標準錯誤（stderr）記一行紀錄（log），不含訊息內容。

中繼伺服器沒有身分驗證（authentication），也沒有加密（encryption）。只在你信任的網路上監聽，例如你的 Tailscale 網路。

### 在家用伺服器上

在跑端點的同一台機器上執行中繼伺服器。更新時：拉取、建置、停掉舊的，再啟動：

```bash
git pull
```

```bash
make
```

```bash
build/relay 0.0.0.0:9000 127.0.0.1:8100 your-model-name
```

## 執行用戶端

```bash
build/client 127.0.0.1:9000
```

把 `127.0.0.1` 換成中繼伺服器的 IPv4 位址，例如它的 Tailscale 位址。

| 參數 | 意義 |
|---|---|
| `IP:PORT` | 中繼伺服器 |
| `MAX_TOKENS` | 選填，1 到 1000000。把對話紀錄（history）裁到大約這麼多個詞元（token）。程式沒有分詞器（tokenizer）：3 位元組的紀錄算一個詞元。 |

輸入一行後按 Enter。模型邊寫，回覆就邊印出來；在有顏色的終端機上會做基本的 Markdown 排版。用戶端會把目前為止的對話跟著每一行送出（[ADR 0005](docs/adr/0005-conversation-history.md)）。紀錄放不進一個訊框（frame）時，會丟掉最舊的幾輪並告知你。

| 指令 | 效果 |
|---|---|
| `/clear` | 清掉對話 |
| `/bye` 或 Ctrl-D | 離開 |
| `/?`、`/help` | 列出指令 |

方向鍵可以編輯目前這一行，也可以叫回之前輸入的行。用戶端也能讀管線（pipe）輸入，一行算一輪：

```bash
echo "What is a syscall?" | build/client 127.0.0.1:9000
```

## 文件

以下連結的文件是英文。

- [架構說明（中文）](docs/architecture.zh-TW.md)
- [訊框協定（frame protocol）](docs/adr/0001-frame-protocol.md)
- [用戶端與中繼伺服器](docs/adr/0002-client-and-relay.md)
- [中繼伺服器到模型端點](docs/adr/0003-relay-to-llama-swap.md)
- [對話紀錄](docs/adr/0005-conversation-history.md)
- [終端機介面](docs/adr/0008-terminal-interface.md)
- [參與開發](CONTRIBUTING.md)
- [詞彙表（glossary）](GLOSSARY.md)

## 目錄結構

| 路徑 | 內容 |
|---|---|
| `src/` | NASM 原始碼：每個模組（module）一個檔案，另有 `client.asm` 和 `relay.asm` |
| `tests/` | pytest 測試 |
| `docs/` | 架構說明和決策紀錄（decision record） |
| `build/` | 建置產物（不提交） |
| `Makefile` | 建置入口 |

## AI 使用揭露

本專案使用 AI 助理（Claude Code），範圍包括：

- 所有文件編輯
- 部分程式碼
- 全部測試

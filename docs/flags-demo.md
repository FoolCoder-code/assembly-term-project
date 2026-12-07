# Flags CLI：tcpdump 手動檢查

用 `tcpdump` 親眼確認：`build/flags` 設定的每個 flag bit，都出現在線路上 header 的第 2 個 byte（從 0 開始數）。

## 用法

```
build/flags PORT TYPE FLAGS < payload
```

| 參數 | 範圍 | 意思 |
|---|---|---|
| PORT | 1~65535 | 連到 127.0.0.1 的哪個 port |
| TYPE | 1~3 | 1 = REQUEST，2 = RESPONSE，3 = ERR |
| FLAGS | 0~15（十進位） | 把要的 bit 加起來：ACK = 1、MORE = 2、FIN = 4、PING = 8 |
| stdin | 0~65536 bytes | payload，原封不動送出（可以有 NUL、中文） |

成功時，stdout 會印出收到的回覆 frame（8 bytes header + payload 的原始 bytes），看的時候要接 `| xxd`。

| 結束碼 | 意思 |
|---|---|
| 0 | 成功 |
| 1 | 網路錯誤：連不上、送出失敗、回覆不合法或中途斷線 |
| 2 | 用法錯誤：參數個數不對，或 port、type、flags 不合法，或 payload 超過 65536 |

## 準備

```bash
make
sudo apt install tcpdump      # 沒裝過才需要
```

需要開 3 個終端機。

## 步驟

**終端機 A：假的對方。** 收一個 frame，回傳一個 RESPONSE（payload 是 `ok`）：

```bash
python3 -c '
import socket, struct
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 9000)); s.listen(1)
c, _ = s.accept()
h = c.recv(8); n = struct.unpack(">I", h[4:])[0]
p = b""
while len(p) < n: p += c.recv(n - len(p))
print("收到 header:", h.hex(" "), " payload:", p)
c.sendall(struct.pack(">BBBBI", 1, 2, 0, 0, 2) + b"ok"); c.close()
'
```

**終端機 B：抓封包。** 只看 port 9000，用十六進位顯示內容：

```bash
sudo tcpdump -i lo -nn -X 'tcp port 9000'
```

**終端機 C：送出 frame。** type 1（REQUEST），flags 5（ACK + FIN），payload `hi`：

```bash
printf 'hi' | build/flags 9000 1 5 | xxd
echo "exit=${PIPESTATUS[1]}"   # $? 會是 xxd 的結束碼；PIPESTATUS[1] 才是 build/flags 的
```

## 怎麼看結果

在終端機 B 找到 `127.0.0.1.xxxxx > 127.0.0.1.9000` 而且 `length 10` 的那個封包。十六進位內容的最後 10 個 byte 應該是：

```
0101 0500 0000 0002 6869
```

| byte | 值 | 欄位 |
|---|---|---|
| 0 | `01` | version，永遠是 1 |
| 1 | `01` | type = REQUEST |
| 2 | `05` | **flags = 0b0000_0101 = ACK + FIN** |
| 3 | `00` | reserved，永遠是 0 |
| 4~7 | `00 00 00 02` | length = 2，big-endian（大的位數在前面） |
| 8~9 | `68 69` | payload `hi` |

前面那一大段是 IP 和 TCP 的 header，跟我們的 frame 無關。

終端機 C 應該顯示收到的回覆，結束碼是 0：

```
00000000: 0102 0000 0000 0002 6f6b                 ........ok
exit=0
```

## 再試幾種 flags

每次都要重新啟動終端機 A，然後把終端機 C 的 FLAGS 換掉。第 2 個 byte 應該跟著變：

| 指令 | byte 2 |
|---|---|
| `printf 'hi' \| build/flags 9000 1 1` | `01`（ACK） |
| `printf 'hi' \| build/flags 9000 1 2` | `02`（MORE） |
| `printf 'hi' \| build/flags 9000 1 4` | `04`（FIN） |
| `printf 'hi' \| build/flags 9000 1 8` | `08`（PING） |
| `printf 'hi' \| build/flags 9000 1 15` | `0f`（全部） |

## 錯誤參數（不用開 A、B）

```bash
build/flags 9000 1 16; echo "exit=$?"   # bad flags: use 0-15     exit=2
build/flags 9000 4 0;  echo "exit=$?"   # bad type: use 1-3       exit=2
build/flags;           echo "exit=$?"   # usage: ...              exit=2
```

這三種情況都不會連線，所以 tcpdump 什麼都抓不到。

import ctypes
import pathlib
import socket
import struct
import subprocess
import threading

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
CLIENT_BIN = BUILD / "client"

FRAME_MAX = 65536
REQUEST, RESPONSE, ERR = 1, 2, 3
EXIT_OK, EXIT_NET, EXIT_USAGE, EXIT_RELAY = 0, 1, 2, 3
BAD = -1                                           # parse_addr 格式錯誤的回傳值
UNTOUCHED_IP, UNTOUCHED_PORT = 0xAAAAAAAA, 0xAAAA  # 輸出變數的初始值，用來確認失敗時沒被寫


@pytest.fixture(scope="session", autouse=True)
def build():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True, capture_output=True)


# =====================================================================
# parse_addr（ctypes 直接呼叫 build/libclient.so）
# long parse_addr(const char *str, uint32_t *ip, uint16_t *port)
# =====================================================================

@pytest.fixture(scope="session")
def lib(build):
    l = ctypes.CDLL(str(BUILD / "libclient.so"))
    l.parse_addr.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_uint32),
                             ctypes.POINTER(ctypes.c_uint16)]
    l.parse_addr.restype = ctypes.c_long
    return l


def parse(lib, s):
    """呼叫 parse_addr，回傳 (回傳值, ip, port)。"""
    ip = ctypes.c_uint32(UNTOUCHED_IP)
    port = ctypes.c_uint16(UNTOUCHED_PORT)
    rc = lib.parse_addr(s, ctypes.byref(ip), ctypes.byref(port))
    return rc, ip.value, port.value


@pytest.mark.parametrize("s,ip,port", [
    (b"127.0.0.1:9000", 0x7F000001, 9000),         # 一般情況；ip 是 host 位元組序
    (b"100.64.0.1:80", 0x64400001, 80),            # Tailscale 的位址範圍
    (b"0.0.0.0:1", 0x00000000, 1),                 # 每段最小值、port 最小值
    (b"255.255.255.255:65535", 0xFFFFFFFF, 65535), # 每段最大值、port 最大值
    (b"1.2.3.4:5", 0x01020304, 5),                 # 確認每一段的位置沒放錯
    (b"010.0.0.1:0080", 0x0A000001, 80),           # 前面的 0 不影響
])
def test_parse_addr_valid(lib, s, ip, port):
    assert parse(lib, s) == (0, ip, port)


@pytest.mark.parametrize("s", [
    b"",                                           # 空字串
    b"1.2.3.4",                                    # 沒有 port
    b"1.2.3.4:",                                   # ':' 後面沒有數字
    b":80",                                        # 沒有 IP
    b"1.2.3:80",                                   # 段數太少
    b"1.2.3.4.5:80",                               # 段數太多
    b"256.0.0.1:80",                               # 某一段超過 255
    b"1.2.3.999:80",
    b"1..3.4:80",                                  # 中間有一段是空的
    b".1.2.3:80",                                  # 第一段是空的
    b"1.2.3.4:0",                                  # port 0 不能連
    b"1.2.3.4:65536",                              # port 超過上限
    b"1.2.3.4:99999999999999999999",               # 很長的數字：每位都檢查，不會溢位繞回小數字
    b"1.2.3.4:80x",                                # port 後面多了字元
    b"1.2.3.4:80 ",                                # 後面有空白
    b" 1.2.3.4:80",                                # 前面有空白
    b"1.2.3.4;80",                                 # 分隔字元錯了
    b"1.2.3.4.80",
    b"localhost:80",                               # 沒有 DNS（ADR 0002）
    b"a.b.c.d:80",
    b"-1.2.3.4:80",                                # 負號
])
def test_parse_addr_bad_input(lib, s):
    assert parse(lib, s) == (BAD, UNTOUCHED_IP, UNTOUCHED_PORT)   # 失敗時 ip、port 都不會被寫


# =====================================================================
# build/client 執行檔（黑箱測試）：用假的 relay 當對方，檢查線路上的 bytes、stdout、stderr
# 用法：build/client IP:PORT < 一行
# 結束碼：0 成功 / 1 網路錯誤或回覆不合法 / 2 用法錯誤 / 3 relay 回了 ERR
# =====================================================================

def make_frame(type_, flags, payload):
    return struct.pack(">BBBBI", 1, type_, flags, 0, len(payload)) + payload


def make_err(code, message):
    """ERR 的 payload：2 bytes big-endian 錯誤碼 + UTF-8 訊息（ADR 0001）。"""
    return make_frame(ERR, 0, struct.pack(">H", code) + message)


def one_turn(line):
    """ADR 0005 payload：0x00，然後一筆 user 紀錄（role 1、4 bytes big-endian 長度、內容）。"""
    return b"\x00\x01" + struct.pack(">I", len(line)) + line


MAX_LINE = FRAME_MAX - 6                       # 扣掉 marker 和紀錄的 header


def recv_exactly(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            break
        data += chunk
    return data


class FakeRelay:
    """假裝是 relay：收一個 frame，記下 header 和 payload，再回一個（或不回）。"""

    def __init__(self, reply=None):
        self.reply = reply                 # 要回傳的 bytes；None = 收完直接關閉，不回
        self.header = None
        self.payload = None
        self.connected = False
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.sock.settimeout(5)
        self.port = self.sock.getsockname()[1]
        self.addr = f"127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        try:
            c, _ = self.sock.accept()
        except OSError:                    # timeout 或被關閉：代表 client 沒有連過來
            return
        self.connected = True
        with c:
            c.settimeout(5)
            self.header = recv_exactly(c, 8)
            if len(self.header) == 8:
                n = struct.unpack(">I", self.header[4:])[0]
                self.payload = recv_exactly(c, n)
            if self.reply is not None:
                c.sendall(self.reply)

    def close(self):
        if self.sock.fileno() == -1:               # 已經關過了（測試裡關一次，fixture 收尾又關一次）
            return
        self.thread.join(0.05)
        if not self.connected:                     # client 可能已經連進 backlog、thread 還沒 accept
            self.sock.setblocking(False)
            try:
                self.sock.accept()[0].close()
                self.connected = True
            except OSError:
                pass
        try:
            self.sock.shutdown(socket.SHUT_RDWR)   # 叫醒還卡在 accept 的 thread，不用等 5 秒 timeout
        except OSError:
            pass
        self.sock.close()
        self.thread.join(5)


@pytest.fixture
def relay_factory():
    relays = []

    def make(reply=None):
        r = FakeRelay(reply)
        relays.append(r)
        return r

    yield make
    for r in relays:
        r.close()


def run_client(*args, stdin=b""):
    return subprocess.run([str(CLIENT_BIN), *map(str, args)],
                          input=stdin, capture_output=True, timeout=10)


def closed_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


# --- 驗收條件 2：一行進去，完整的回覆出來 ---

def test_sends_one_request_frame(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=b"hi\n")
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.header == bytes([1, REQUEST, 0, 0, 0, 0, 0, 8])   # type 1、flags 0（ADR 0001）
    assert relay.payload == one_turn(b"hi")                         # '\n' 不送出


def test_prints_response_with_newline(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"hello there"))
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
    assert r.stdout == b"hello there\n"
    assert r.stderr == b""


def test_only_first_line_is_sent(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=b"first\nsecond\n")
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(b"first")


def test_line_without_newline_is_sent(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=b"no newline")                # 直接 EOF
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(b"no newline")


@pytest.mark.parametrize("stdin", [b"\n", b""], ids=["empty-line", "eof"])
def test_empty_line_sends_empty_payload(relay_factory, stdin):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=stdin)
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(b"")


def test_empty_response_prints_only_newline(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b""))
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
    assert r.stdout == b"\n"


def test_reply_bytes_are_unchanged(relay_factory):
    reply = bytes(range(256))                      # 包括 NUL、'\n' 和 0x80 以上的 byte
    relay = relay_factory(reply=make_frame(RESPONSE, 0, reply))
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
    assert r.stdout == reply + b"\n"


# --- 驗收條件 4：中文輸入和輸出 ---

def test_chinese_input_is_sent_unchanged(relay_factory):
    line = "你好，請用中文回答。".encode()
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=line + b"\n")
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(line)                        # 長度是 UTF-8 bytes，不是字數


def test_chinese_reply_is_printed_unchanged(relay_factory):
    reply = "你好！我是助理。🙂".encode()
    relay = relay_factory(reply=make_frame(RESPONSE, 0, reply))
    r = run_client(relay.addr, stdin="你好\n".encode())
    assert r.returncode == EXIT_OK
    assert r.stdout.decode() == "你好！我是助理。🙂\n"


# --- 邊界值：這一行的長度 ---

def test_max_line(relay_factory):
    line = b"x" * MAX_LINE
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=line + b"\n")
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(line)


@pytest.mark.parametrize("stdin", [b"x" * (MAX_LINE + 1), b"x" * (MAX_LINE + 1) + b"\n",
                                   b"x" * (FRAME_MAX + 1)],
                         ids=["eof", "newline", "over-the-read-buffer"])
def test_line_too_long_sends_nothing(relay_factory, stdin):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=stdin)
    assert r.returncode == EXIT_USAGE
    assert b"too long" in r.stderr
    assert r.stdout == b""
    relay.close()
    assert not relay.connected                     # 在連線之前就擋掉了


# --- 驗收條件 3：ERR frame → 印出錯誤，非 0 結束碼 ---

@pytest.mark.parametrize("code,message", [
    (1, b"malformed header"),
    (2, b"payload too large"),
    (3, b"upstream connection failed"),
    (4, b"upstream status 503"),
    (5, b"upstream response too large"),
    (300, b"big-endian"),                          # 0x012C：byte 順序反了會印成 11265
    (65535, b"max"),
    (4, "上游錯誤".encode()),                       # 中文錯誤訊息
    (4, b""),                                      # 只有錯誤碼，沒有訊息
])
def test_err_frame_prints_error(relay_factory, code, message):
    relay = relay_factory(reply=make_err(code, message))
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_RELAY
    assert r.stderr == b"relay error " + str(code).encode() + b": " + message + b"\n"
    assert r.stdout == b""                         # 錯誤不能混進 stdout


@pytest.mark.parametrize("payload", [b"", b"\x00"], ids=["empty", "one-byte"])
def test_err_frame_without_code_is_bad_reply(relay_factory, payload):
    relay = relay_factory(reply=make_frame(ERR, 0, payload))       # 錯誤碼至少要 2 bytes
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_NET
    assert b"bad reply" in r.stderr
    assert r.stdout == b""


def test_request_frame_from_relay_is_bad_reply(relay_factory):
    relay = relay_factory(reply=make_frame(REQUEST, 0, b"x"))      # REQUEST 只能 client → relay
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_NET
    assert b"bad reply" in r.stderr
    assert r.stdout == b""


# --- 網路錯誤 / 回覆不合法 → exit 1，stdout 什麼都不印 ---

@pytest.mark.parametrize("reply", [
    bytes([2, RESPONSE, 0, 0, 0, 0, 0, 2]) + b"no",                # version 2
    bytes([1, 0, 0, 0, 0, 0, 0, 2]) + b"no",                       # type 0
    bytes([1, 4, 0, 0, 0, 0, 0, 2]) + b"no",                       # type 4
    bytes([1, RESPONSE, 0, 1, 0, 0, 0, 2]) + b"no",                # reserved 不是 0
    make_frame(RESPONSE, 0x10, b"no"),                             # 保留的 flag bit
    struct.pack(">BBBBI", 1, RESPONSE, 0, 0, FRAME_MAX + 1),       # length 超過上限
], ids=["version", "type-0", "type-4", "reserved", "flag-bit", "too-large"])
def test_malformed_reply_is_not_printed(relay_factory, reply):
    relay = relay_factory(reply=reply)
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""                         # 失敗時輸出不可信，不能印


def test_relay_closes_without_reply(relay_factory):
    relay = relay_factory(reply=None)
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_NET
    assert b"network error" in r.stderr
    assert r.stdout == b""


def test_truncated_reply(relay_factory):
    reply = make_frame(RESPONSE, 0, b"hello")[:-2]                 # payload 少 2 bytes 就關閉
    relay = relay_factory(reply=reply)
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""


def test_connection_refused():
    r = run_client(f"127.0.0.1:{closed_port()}", stdin=b"hi\n")
    assert r.returncode == EXIT_NET
    assert b"network error" in r.stderr
    assert r.stdout == b""


# --- 驗收條件 1：IP:PORT 不合法 → exit 2，而且完全不連線 ---

@pytest.mark.parametrize("fmt", [
    "localhost:{}", "127.0.0:{}", "127.0.0.1.1:{}", "127.0.0.256:{}",
    "127.0.0.1:{}x", "127.0.0.1;{}", "127.0.0.1",
])
def test_bad_address_does_not_connect(relay_factory, fmt):
    relay = relay_factory()
    r = run_client(fmt.format(relay.port), stdin=b"hi\n")
    assert r.returncode == EXIT_USAGE
    assert b"bad address" in r.stderr
    assert r.stdout == b""
    relay.close()
    assert not relay.connected


@pytest.mark.parametrize("args", [[], ["127.0.0.1:9000", "extra"]], ids=["none", "too-many"])
def test_wrong_arg_count_is_usage_error(args):
    r = run_client(*args, stdin=b"hi\n")
    assert r.returncode == EXIT_USAGE
    assert b"usage" in r.stderr
    assert r.stdout == b""

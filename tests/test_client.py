import ctypes
import pathlib
import select
import socket
import struct
import subprocess
import threading
import time

import pytest

from ptyrun import Session, run_tty

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
CLIENT_BIN = BUILD / "client"

FRAME_MAX = 65536
REQUEST, RESPONSE, ERR = 1, 2, 3
EXIT_OK, EXIT_USAGE = 0, 2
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
# 一行一輪，直到 EOF。某一輪失敗只印訊息，繼續下一行
# 結束碼：0 stdin 結束 / 2 用法錯誤
# =====================================================================

def make_frame(type_, flags, payload):
    return struct.pack(">BBBBI", 1, type_, flags, 0, len(payload)) + payload


def make_err(code, message):
    """ERR 的 payload：2 bytes big-endian 錯誤碼 + UTF-8 訊息（ADR 0001）。"""
    return make_frame(ERR, 0, struct.pack(">H", code) + message)


def history(*turns):
    """ADR 0005 payload：0x00，然後每筆 (role, 內容)；role 1 = user、2 = assistant。"""
    return b"\x00" + b"".join(bytes([role]) + struct.pack(">I", len(text)) + text
                              for role, text in turns)


def one_turn(line):
    return history((1, line))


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
    """假裝是 relay：每個連線收一個 frame、記下來，再回對應的 reply（None = 直接關閉）。"""

    def __init__(self, *replies):
        self.replies = replies or (None,)
        self.header = None
        self.payload = None                # 最後一次收到的
        self.payloads = []
        self.connected = False
        self.delay = 0                     # 回覆前等幾秒
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(len(self.replies))
        self.sock.settimeout(5)
        self.port = self.sock.getsockname()[1]
        self.addr = f"127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        for reply in self.replies:
            try:
                c, _ = self.sock.accept()
            except OSError:                # timeout 或被關閉：代表 client 沒有連過來
                return
            self.connected = True
            with c:
                c.settimeout(5)
                self.header = recv_exactly(c, 8)
                if len(self.header) == 8:
                    n = struct.unpack(">I", self.header[4:])[0]
                    self.payload = recv_exactly(c, n)
                    self.payloads.append(self.payload)
                time.sleep(self.delay)
                if isinstance(reply, list):    # 分段送；Event = 等測試放行
                    for part in reply:
                        if isinstance(part, threading.Event):
                            part.wait(5)
                        else:
                            c.sendall(part)
                            time.sleep(0.02)
                elif reply is not None:
                    c.sendall(reply)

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

    def make(reply=None, *more):
        r = FakeRelay(reply, *more)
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


def test_line_without_newline_is_sent(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=b"no newline")                # 直接 EOF
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(b"no newline")


def test_empty_line_sends_an_empty_turn(relay_factory):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=b"\n")
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert relay.payload == one_turn(b"")


def test_end_of_input_does_not_connect(relay_factory):
    relay = relay_factory()
    r = run_client(relay.addr, stdin=b"")
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, b"", b"")
    relay.close()
    assert not relay.connected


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


@pytest.mark.parametrize("length", [MAX_LINE + 1, FRAME_MAX, FRAME_MAX + 1, 3 * FRAME_MAX])
def test_line_too_long_is_refused_and_the_next_one_is_sent(relay_factory, length):
    relay = relay_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_client(relay.addr, stdin=b"x" * length + b"\nhi\n")
    relay.thread.join(5)
    assert (r.returncode, r.stdout) == (EXIT_OK, b"ok\n")
    assert r.stderr == b"line too long: max 65530 bytes\n"
    assert relay.payloads == [one_turn(b"hi")]     # 太長那行的尾巴不能變成下一行


def test_line_too_long_at_end_of_input(relay_factory):
    relay = relay_factory()
    r = run_client(relay.addr, stdin=b"x" * (FRAME_MAX + 1))
    assert r.returncode == EXIT_OK
    assert b"too long" in r.stderr
    relay.close()
    assert not relay.connected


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
    assert r.returncode == EXIT_OK
    assert r.stderr == b"relay error " + str(code).encode() + b": " + message + b"\n"
    assert r.stdout == b""                         # 錯誤不能混進 stdout


@pytest.mark.parametrize("payload", [b"", b"\x00"], ids=["empty", "one-byte"])
def test_err_frame_without_code_is_bad_reply(relay_factory, payload):
    relay = relay_factory(reply=make_frame(ERR, 0, payload))       # 錯誤碼至少要 2 bytes
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
    assert b"bad reply" in r.stderr
    assert r.stdout == b""


def test_request_frame_from_relay_is_bad_reply(relay_factory):
    relay = relay_factory(reply=make_frame(REQUEST, 0, b"x"))      # REQUEST 只能 client → relay
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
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
    assert r.returncode == EXIT_OK
    assert r.stdout == b""                         # 失敗時輸出不可信，不能印


def test_relay_closes_without_reply(relay_factory):
    relay = relay_factory(reply=None)
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
    assert b"network error" in r.stderr
    assert r.stdout == b""


def test_truncated_reply(relay_factory):
    reply = make_frame(RESPONSE, 0, b"hello")[:-2]                 # payload 少 2 bytes 就關閉
    relay = relay_factory(reply=reply)
    r = run_client(relay.addr, stdin=b"hi\n")
    assert r.returncode == EXIT_OK
    assert r.stdout == b""


def test_connection_refused():
    r = run_client(f"127.0.0.1:{closed_port()}", stdin=b"hi\n")
    assert r.returncode == EXIT_OK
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


@pytest.mark.parametrize("args", [[], ["127.0.0.1:9000", "10", "extra"]], ids=["none", "too-many"])
def test_wrong_arg_count_is_usage_error(args):
    r = run_client(*args, stdin=b"hi\n")
    assert r.returncode == EXIT_USAGE
    assert b"usage" in r.stderr
    assert r.stdout == b""


# --- 多輪對話 ---

def reply_frame(text):
    return make_frame(RESPONSE, 0, text)


def test_history_grows_by_two_turns_per_round(relay_factory):
    relay = relay_factory(reply_frame(b"r1"), reply_frame(b"r2"), reply_frame(b"r3"))
    r = run_client(relay.addr, stdin=b"one\ntwo\nthree")
    relay.thread.join(5)
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, b"r1\nr2\nr3\n", b"")
    assert relay.payloads == [
        history((1, b"one")),
        history((1, b"one"), (2, b"r1"), (1, b"two")),
        history((1, b"one"), (2, b"r1"), (1, b"two"), (2, b"r2"), (1, b"three")),
    ]


@pytest.mark.parametrize("reply,stored", [
    (b"hi\n[tokens: prompt 1, completion 2, total 3]", b"hi"),
    (b"a\nb\n[tokens: x]", b"a\nb"),
    (b"\n[tokens: x]", b""),
    (b"[tokens: x]", b""),
    (b"hi\n[tokens: x", b"hi\n[tokens: x"),               # 沒有 ']'
    (b"[tokens: x]\nbye", b"[tokens: x]\nbye"),           # 不是最後一行
    (b"see [tokens: x]", b"see [tokens: x]"),             # 不是從行首開始
    (b"a\n[tokens:x]", b"a\n[tokens:x]"),
    (b"", b""),
])
def test_usage_line_is_printed_but_not_stored(relay_factory, reply, stored):
    relay = relay_factory(reply_frame(reply), reply_frame(b"ok"))
    r = run_client(relay.addr, stdin=b"q\nnext\n")
    relay.thread.join(5)
    assert r.stdout == reply + b"\nok\n"
    assert relay.payloads[1] == history((1, b"q"), (2, stored), (1, b"next"))


@pytest.mark.parametrize("bad,message", [
    (make_err(3, b"down"), b"relay error 3: down\n"),
    (None, b"network error\n"),
    (bytes([2, RESPONSE, 0, 0, 0, 0, 0, 0]), b"network error\n"),
    (make_frame(REQUEST, 0, b"x"), b"bad reply from relay\n"),
], ids=["err-frame", "closed", "bad-header", "wrong-type"])
def test_a_failed_turn_is_not_stored(relay_factory, bad, message):
    relay = relay_factory(reply_frame(b"r1"), bad, reply_frame(b"r3"))
    r = run_client(relay.addr, stdin=b"one\ntwo\nthree\n")
    relay.thread.join(5)
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, b"r1\nr3\n", message)
    assert relay.payloads[2] == history((1, b"one"), (2, b"r1"), (1, b"three"))


# --- 歷史滿了：丟最舊的一輪（ADR 0005）---

DROPPED = b"history full: dropped the oldest turns\n"


def chat(relay_factory, lines, replies):
    relay = relay_factory(*map(reply_frame, replies))
    r = run_client(relay.addr, stdin=b"".join(line + b"\n" for line in lines))
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    assert r.stdout == b"".join(reply + b"\n" for reply in replies)
    return relay.payloads, r.stderr


@pytest.mark.parametrize("extra,dropped", [(0, False), (1, True)], ids=["exact-fit", "one-over"])
def test_history_is_dropped_only_when_the_request_does_not_fit(relay_factory, extra, dropped):
    last = b"b" * 100
    reply = b"x" * (FRAME_MAX - len(history((1, b"q"), (2, b""), (1, last))) + extra)
    payloads, err = chat(relay_factory, [b"q", last], [reply, b"ok"])
    if dropped:
        assert payloads[1] == one_turn(last)
        assert err == DROPPED
    else:
        assert payloads[1] == history((1, b"q"), (2, reply), (1, last))
        assert len(payloads[1]) == FRAME_MAX
        assert err == b""


def test_only_as_many_old_turns_as_needed_are_dropped(relay_factory):
    big = b"x" * 30000
    payloads, err = chat(relay_factory, [b"1", b"2", b"3"], [big, big, b"ok"])
    assert err == b""
    payloads, err = chat(relay_factory, [b"1", b"2", b"b" * 10000], [big, big, b"ok"])
    assert payloads[2] == history((1, b"2"), (2, big), (1, b"b" * 10000))
    assert err == DROPPED


def test_a_reply_that_fills_a_frame_is_dropped_next_time(relay_factory):
    payloads, err = chat(relay_factory, [b"a", b"b", b"c"], [b"r1", b"y" * FRAME_MAX, b"ok"])
    assert payloads[2] == one_turn(b"c")
    assert err == DROPPED


def test_longest_line_empties_the_history(relay_factory):
    line = b"z" * MAX_LINE
    payloads, err = chat(relay_factory, [b"a", line, b"c"], [b"r1", b"r2", b"ok"])
    assert payloads[1] == one_turn(line)
    assert payloads[2] == one_turn(b"c")           # 那一輪本身也放不下了
    assert err == DROPPED * 2


# --- /clear 指令 ---

CLEARED = b"history cleared\n"


def test_clear_empties_the_history(relay_factory):
    relay = relay_factory(reply_frame(b"r1"), reply_frame(b"r2"), reply_frame(b"r3"))
    r = run_client(relay.addr, stdin=b"one\n/clear\ntwo\nthree\n")
    relay.thread.join(5)
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, b"r1\nr2\nr3\n", CLEARED)
    assert relay.payloads == [                     # /clear 本身不送出
        one_turn(b"one"),
        one_turn(b"two"),
        history((1, b"two"), (2, b"r2"), (1, b"three")),
    ]


def test_clear_alone_does_not_connect(relay_factory):
    relay = relay_factory()
    r = run_client(relay.addr, stdin=b"/clear")
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, b"", CLEARED)
    relay.close()
    assert not relay.connected


@pytest.mark.parametrize("line", [b"/", b"/clea", b"/clearx", b"/clear ", b"/clear all",
                                  b" /clear", b"/CLEAR", b"/h", b"/byee", b"/??"])
def test_other_slash_lines_are_sent_as_text(relay_factory, line):
    relay = relay_factory(reply_frame(b"ok"))
    r = run_client(relay.addr, stdin=line + b"\n")
    relay.thread.join(5)
    assert (r.returncode, r.stderr) == (EXIT_OK, b"")
    assert relay.payload == one_turn(line)


# --- token 上限（第二個參數）：用 bytes 估計，3 bytes 算 1 token ---

def budget_chat(relay_factory, budget, lines, replies):
    relay = relay_factory(*map(reply_frame, replies))
    r = run_client(relay.addr, budget, stdin=b"".join(line + b"\n" for line in lines))
    relay.thread.join(5)
    assert r.returncode == EXIT_OK
    return relay.payloads, r.stderr


@pytest.mark.parametrize("extra,dropped", [(0, False), (1, True)], ids=["at-budget", "one-over"])
def test_token_budget_drops_the_oldest_turn(relay_factory, extra, dropped):
    # 第二個 request：1 + (5+1) + (5+4) + (5+len) bytes；30 token = 90 bytes
    last = b"b" * (90 - len(history((1, b"q"), (2, b"rrrr"), (1, b""))) + extra)
    payloads, err = budget_chat(relay_factory, 30, [b"q", last], [b"rrrr", b"ok"])
    if dropped:
        assert (payloads[1], err) == (one_turn(last), DROPPED)
    else:
        assert (payloads[1], err) == (history((1, b"q"), (2, b"rrrr"), (1, last)), b"")


def test_a_line_over_the_token_budget_is_still_sent(relay_factory):
    payloads, err = budget_chat(relay_factory, 1, [b"a long first line"], [b"ok"])
    assert (payloads, err) == ([one_turn(b"a long first line")], b"")


def test_byte_limit_still_applies_with_a_large_token_budget(relay_factory):
    payloads, err = budget_chat(relay_factory, 1000000, [b"q", b"b"], [b"y" * FRAME_MAX, b"ok"])
    assert (payloads[1], err) == (one_turn(b"b"), DROPPED)


@pytest.mark.parametrize("budget", ["0", "", "x", "12x", "-1", "1000001", "99999999999999999999"])
def test_bad_token_budget_is_usage_error(relay_factory, budget):
    relay = relay_factory()
    r = run_client(relay.addr, budget, stdin=b"hi\n")
    assert (r.returncode, r.stdout) == (EXIT_USAGE, b"")
    assert b"usage" in r.stderr
    relay.close()
    assert not relay.connected


# --- 終端機上的安全輸出（ADR 0008）---

EVIL = "a\x1b[2Jb\x07c\u009bd\n中文\t".encode()
SAFE = "a[2Jbcd\n中文\t".encode()


def test_reply_on_a_terminal_has_no_controls(relay_factory):
    relay = relay_factory(reply_frame(EVIL), reply_frame(b"ok"))
    rc, screen, _, err = run_tty([CLIENT_BIN, relay.addr], b"q\nnext\n", env={"NO_COLOR": "1"})
    relay.thread.join(5)
    assert (rc, err) == (EXIT_OK, b"")
    assert SAFE in screen and b"\x1b[2J" not in screen and b"\x07" not in screen
    assert relay.payloads[1] == history((1, b"q"), (2, EVIL), (1, b"next"))   # 紀錄保留原文


def test_piped_reply_is_left_alone(relay_factory):
    relay = relay_factory(reply_frame(EVIL))
    assert run_client(relay.addr, stdin=b"q\n").stdout == EVIL + b"\n"


def test_error_message_on_a_terminal_has_no_controls(relay_factory):
    relay = relay_factory(make_err(4, b"\x1b[31mred\x07"))
    rc, screen, out, _ = run_tty([CLIENT_BIN, relay.addr], b"q\n", tty=("stderr",),
                                 env={"NO_COLOR": "1"})
    assert (rc, out) == (EXIT_OK, b"")
    assert b"relay error 4: [31mred" in screen and b"\x07" not in screen


# --- 互動模式：橫幅、提示符號、指令（ADR 0008）---

PROMPT = b">>> "


@pytest.fixture
def session():
    open_sessions = []

    def start(*args, **kwargs):
        kwargs.setdefault("env", {"NO_COLOR": "1"})
        open_sessions.append(Session([CLIENT_BIN, *args], **kwargs))
        return open_sessions[-1]

    yield start
    for s in open_sessions:
        s.close()


@pytest.mark.parametrize("quit_key", [b"/bye\n", b"\x04"], ids=["bye", "ctrl-d"])
def test_banner_prompt_and_exit(relay_factory, session, quit_key):
    relay = relay_factory(reply_frame(b"ok"))
    s = session(relay.addr)
    s.expect(b"Relay at " + relay.addr.encode() + b"\nSend a message (/? for help)\n\n" + PROMPT)
    s.send(b"hi\n")
    s.expect(b"ok\n\n" + PROMPT)
    s.send(quit_key)
    rc, screen, _, err = s.finish()
    assert (rc, err) == (EXIT_OK, b"")
    assert screen.endswith(b"\n")                  # shell 的提示符號從新的一行開始
    assert relay.payloads == [one_turn(b"hi")]


@pytest.mark.parametrize("command", [b"/?", b"/help"])
def test_help_lists_the_commands_and_sends_nothing(relay_factory, session, command):
    relay = relay_factory()
    s = session(relay.addr)
    s.expect(PROMPT)
    s.send(command + b"\n")
    for name in (b"/clear", b"/bye", b"/help"):
        s.expect(name)
    s.expect(PROMPT)
    s.send(b"/bye\n")
    assert s.finish()[0] == EXIT_OK
    relay.close()
    assert not relay.connected


def test_piped_input_has_no_banner_or_prompt(relay_factory):
    relay = relay_factory(reply_frame(b"ok"))
    rc, screen, _, err = run_tty([CLIENT_BIN, relay.addr], b"hi\n", env={"NO_COLOR": "1"})
    assert (rc, screen, err) == (EXIT_OK, b"ok\n", b"")


def test_piped_output_has_no_banner_or_prompt(relay_factory, session):
    relay = relay_factory(reply_frame(b"ok"))
    s = session(relay.addr, tty=("stdin",))
    s.send(b"hi\n\x04")
    rc, _, out, err = s.finish()
    assert (rc, out, err) == (EXIT_OK, b"ok\n", b"")


def test_help_and_bye_work_with_piped_input(relay_factory):
    relay = relay_factory()
    r = run_client(relay.addr, stdin=b"/help\n/bye\nnever sent\n")
    assert (r.returncode, r.stderr) == (EXIT_OK, b"")
    assert r.stdout.startswith(b"Commands:\n") and b"/bye" in r.stdout
    relay.close()
    assert not relay.connected


# --- 顏色（ADR 0008）---

BOLD, DIM, RED, YELLOW, RESET = b"\x1b[1m", b"\x1b[2m", b"\x1b[31m", b"\x1b[33m", b"\x1b[0m"
USAGE = b"[tokens: prompt 1, completion 2, total 3]"


@pytest.mark.parametrize("env", [{}, {"NO_COLOR": ""}, {"A": "1", "NO_COLORS": "1"}],
                         ids=["unset", "empty", "other-names"])
def test_usage_line_is_dim(relay_factory, env):
    relay = relay_factory(reply_frame(b"hi\n" + USAGE), reply_frame(b"plain"))
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"q\nq\n", env=env)
    assert (rc, screen) == (EXIT_OK, b"hi\n" + DIM + USAGE + RESET + b"\nplain\n")


def test_prompt_is_bold(relay_factory, session):
    relay = relay_factory()
    s = session(relay.addr, env={})
    s.expect(BOLD + PROMPT + RESET)


def test_errors_are_red_and_notices_yellow(relay_factory):
    relay = relay_factory(make_err(3, b"down"), None)
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"a\n/clear\nb\n", tty=("stderr",), env={})
    assert screen == (RED + b"relay error 3: down\n" + RESET
                      + YELLOW + b"history cleared\n" + RESET
                      + RED + b"network error\n" + RESET)


def test_dropped_notice_is_yellow(relay_factory):
    relay = relay_factory(reply_frame(b"y" * FRAME_MAX), reply_frame(b"ok"))
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"a\nb\n", tty=("stderr",), env={})
    assert screen == YELLOW + DROPPED + RESET


@pytest.mark.parametrize("env", [{"NO_COLOR": "1"}, {"X": "", "NO_COLOR": "0"}])
def test_no_color_turns_color_off(relay_factory, env):
    relay = relay_factory(reply_frame(b"hi\n" + USAGE))
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"q\n", env=env)
    assert screen == b"hi\n" + USAGE + b"\n"


def test_pipes_get_no_color(relay_factory):
    relay = relay_factory(make_err(3, b"down"), reply_frame(b"hi\n" + USAGE))
    r = subprocess.run([str(CLIENT_BIN), relay.addr], input=b"a\nb\n", capture_output=True,
                       env={}, timeout=10)
    assert (r.stdout, r.stderr) == (b"hi\n" + USAGE + b"\n", b"relay error 3: down\n")


# --- 等待指示（ADR 0008）---

SPIN = b"\r\xe2\xa0\x8b thinking"             # 第一格 ⠋
ERASE = b"\r\x1b[K"


def slow(relay_factory, reply, seconds=0.8):
    relay = relay_factory(reply)
    relay.delay = seconds
    return relay


def test_spinner_shows_while_waiting_and_is_erased(relay_factory):
    relay = slow(relay_factory, reply_frame(b"ok"))
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"q\n", env={"NO_COLOR": "1"})
    assert rc == EXIT_OK
    assert screen.startswith(SPIN) and screen.endswith(ERASE + b"ok\n")
    assert screen.count(b" thinking") >= 3 and "⠙".encode() in screen     # 會動


def test_spinner_is_dim(relay_factory):
    relay = slow(relay_factory, reply_frame(b"ok"))
    screen = run_tty([CLIENT_BIN, relay.addr], b"q\n", env={})[1]
    assert screen.startswith(b"\r" + DIM + "⠋ thinking".encode() + RESET)


@pytest.mark.parametrize("reply", [make_err(3, b"down"), None], ids=["err-frame", "closed"])
def test_spinner_is_erased_before_an_error(relay_factory, reply):
    relay = slow(relay_factory, reply)
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"q\n", tty=("stdout", "stderr"),
                               env={"NO_COLOR": "1"})
    assert rc == EXIT_OK and screen.startswith(SPIN)
    assert screen.index(ERASE) < screen.index(b"error")


def test_no_spinner_when_output_is_a_pipe(relay_factory):
    relay = slow(relay_factory, reply_frame(b"ok"))
    assert run_client(relay.addr, stdin=b"q\n").stdout == b"ok\n"


# --- 串流回覆（ADR 0010）：MORE 的 frame 一段一段來 ---

MORE, FIN = 0x02, 0x04
LAST_USAGE = b"\n[tokens: prompt 1, completion 2, total 3]"


def piece(text):
    return make_frame(RESPONSE, MORE, text)


def last(text=b""):
    return make_frame(RESPONSE, FIN, text)


@pytest.mark.parametrize("parts,printed,stored", [
    ([piece(b"he"), piece(b"llo"), last(LAST_USAGE)], b"hello" + LAST_USAGE, b"hello"),
    ([piece(b"hi"), last()], b"hi", b"hi"),
    ([piece(b"a\n"), piece(b"b"), last()], b"a\nb", b"a\nb"),
    ([last(LAST_USAGE)], LAST_USAGE, b""),
], ids=["usage", "no-usage", "newlines", "usage-only"])
def test_pieces_are_joined(relay_factory, parts, printed, stored):
    relay = relay_factory(parts, reply_frame(b"ok"))
    r = run_client(relay.addr, stdin=b"q\nnext\n")
    relay.thread.join(5)
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, printed + b"\nok\n", b"")
    assert relay.payloads[1] == history((1, b"q"), (2, stored), (1, b"next"))


def test_a_piece_is_printed_before_the_reply_ends(relay_factory):
    release = threading.Event()
    relay = relay_factory([piece(b"first"), release, last()])
    p = subprocess.Popen([str(CLIENT_BIN), relay.addr], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE)
    p.stdin.write(b"q\n")
    p.stdin.close()
    assert select.select([p.stdout], [], [], 3)[0], "nothing printed yet"
    assert p.stdout.read1(100) == b"first"
    release.set()
    assert p.stdout.read() == b"\n" and p.wait(5) == EXIT_OK


@pytest.mark.parametrize("cut", [1, 2])
def test_a_character_split_between_two_pieces_survives_a_terminal(relay_factory, cut):
    text = "目的".encode()                  # 的 = E7 9A 84，後兩個 byte 落在 0x80..0x9F
    relay = relay_factory([piece(text[:3 + cut]), piece(text[3 + cut:]), last()])
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"q\n", env={"NO_COLOR": "1"})
    assert rc == EXIT_OK and screen.endswith(text + b"\n")


@pytest.mark.parametrize("end,message", [
    (make_err(4, b"bad upstream reply"), b"relay error 4: bad upstream reply\n"),
    (b"", b"network error\n"),
    (make_frame(REQUEST, 0, b"x"), b"bad reply from relay\n"),
], ids=["err-frame", "closed", "wrong-type"])
def test_a_failure_after_some_pieces_ends_the_line(relay_factory, end, message):
    relay = relay_factory([piece(b"part"), end], reply_frame(b"ok"))
    r = run_client(relay.addr, stdin=b"one\ntwo\n")
    relay.thread.join(5)
    assert (r.returncode, r.stdout, r.stderr) == (EXIT_OK, b"part\nok\n", message)
    assert relay.payloads[1] == one_turn(b"two")


def test_pieces_over_the_frame_limit_are_a_bad_reply(relay_factory):
    relay = relay_factory([piece(b"x" * FRAME_MAX), piece(b"y"), last()])
    r = run_client(relay.addr, stdin=b"q\n")
    assert (r.stdout, r.stderr) == (b"x" * FRAME_MAX + b"\n", b"bad reply from relay\n")


# --- Markdown（ADR 0008）：只有上色的終端機才轉 ---

MARKDOWN = [piece(b"# Hi\n- **bo"), piece(b"ld**\n"), last(b"[tokens: prompt 1, completion 2, total 3]")]


def test_markdown_is_rendered_on_a_color_terminal(relay_factory):
    relay = relay_factory(MARKDOWN, reply_frame(b"ok"))
    rc, screen, _, _ = run_tty([CLIENT_BIN, relay.addr], b"q\nnext\n", env={})
    relay.thread.join(5)
    assert rc == EXIT_OK
    assert BOLD + b"Hi" + RESET + b"\n" + "• ".encode() + BOLD + b"bold" + RESET + b"\n" in screen
    assert relay.payloads[1] == history((1, b"q"), (2, b"# Hi\n- **bold**\n"), (1, b"next"))


@pytest.mark.parametrize("env", [{"NO_COLOR": "1"}], ids=["no-color"])
def test_markdown_stays_as_typed_without_color(relay_factory, env):
    relay = relay_factory(MARKDOWN)
    screen = run_tty([CLIENT_BIN, relay.addr], b"q\n", env=env)[1]
    assert b"# Hi\n- **bold**\n" in screen


def test_markdown_stays_as_typed_in_a_pipe(relay_factory):
    relay = relay_factory(MARKDOWN)
    assert run_client(relay.addr, stdin=b"q\n").stdout.startswith(b"# Hi\n- **bold**\n")


def test_an_open_marker_is_printed_before_an_error(relay_factory):
    relay = relay_factory([piece(b"a **b"), make_err(4, b"bad upstream reply")])
    screen = run_tty([CLIENT_BIN, relay.addr], b"q\n", tty=("stdout", "stderr"), env={})[1]
    assert screen.index(b"**b") < screen.index(b"relay error 4")

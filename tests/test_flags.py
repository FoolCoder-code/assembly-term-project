import ctypes
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"

# --- parse_uint：已改成不公開（沒有 global），測試先註解掉 ---
# 要再測它，把 flags.asm 的 global parse_uint:function 加回來，再取消下面的註解。
# 目前 CLI 測試（test_cli_bad_type / bad_flags / bad_port）會間接測到它。
#
# BAD = -1                                           # parse_uint 格式錯誤的回傳值
#
#
# @pytest.fixture(scope="session")
# def lib():
#     subprocess.run(["make", "-C", str(ROOT), "all"], check=True)
#     l = ctypes.CDLL(str(BUILD / "libflags.so"))
#     # long parse_uint(const char *str, unsigned long max)
#     l.parse_uint.argtypes = [ctypes.c_char_p, ctypes.c_ulong]
#     l.parse_uint.restype = ctypes.c_long
#     return l
#
#
# # --- parse_uint：正常情況 ---
#
# @pytest.mark.parametrize("s,max_,expected", [
#     (b"9000", 65535, 9000),                        # 一般的 port
#     (b"1", 3, 1),                                  # type 最小值
#     (b"3", 3, 3),                                  # type 剛好等於上限
#     (b"0", 15, 0),                                 # flags 0 是合法的
#     (b"15", 15, 15),                               # flags 剛好等於上限
#     (b"65535", 65535, 65535),                      # port 剛好等於上限
#     (b"007", 15, 7),                               # 前面的 0 不影響
# ])
# def test_parse_uint_valid(lib, s, max_, expected):
#     assert lib.parse_uint(s, max_) == expected
#
#
# # --- parse_uint：超過上限 ---
#
# @pytest.mark.parametrize("s,max_", [
#     (b"16", 15),                                   # flags 上限 + 1
#     (b"4", 3),                                     # type 上限 + 1
#     (b"65536", 65535),                             # port 上限 + 1
#     (b"255", 15),
#     (b"99999999999999999999999", 65535),           # 很長的數字：每位都檢查，不會溢位繞回小數字
# ])
# def test_parse_uint_above_max_is_rejected(lib, s, max_):
#     assert lib.parse_uint(s, max_) == BAD
#
#
# # --- parse_uint：格式錯誤 ---
#
# @pytest.mark.parametrize("s", [
#     b"",                                           # 空字串
#     b"abc",                                        # 完全不是數字
#     b"1a",                                         # 數字後面接字母
#     b"a1",                                         # 字母後面接數字
#     b"-1",                                         # 負號（比 '0' 小的字元）
#     b" 1",                                         # 前面有空白
#     b"1 ",                                         # 後面有空白
#     b"0x5",                                        # 十六進位不支援
#     b":",                                          # '9' 的下一個字元（cmp ecx, '9' 的錯誤會放行它）
#     b"/",                                          # '0' 的前一個字元
# ])
# def test_parse_uint_bad_format_is_rejected(lib, s):
#     assert lib.parse_uint(s, 65535) == BAD


# =====================================================================
# build/flags 執行檔（黑箱測試）：用假 peer 當對方，檢查線路上的 bytes 和 stdout
# 用法：build/flags PORT TYPE FLAGS < payload
# 結束碼：0 成功 / 1 網路或讀取錯誤 / 2 用法錯誤
# =====================================================================

import socket
import struct
import threading

FLAGS_BIN = BUILD / "flags"
FRAME_MAX = 65536
REQUEST, RESPONSE, ERR = 1, 2, 3
EXIT_OK, EXIT_NET, EXIT_USAGE = 0, 1, 2


def make_frame(type_, flags, payload):
    return struct.pack(">BBBBI", 1, type_, flags, 0, len(payload)) + payload


def recv_exactly(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            break
        data += chunk
    return data


class FakePeer:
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
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        try:
            c, _ = self.sock.accept()
        except OSError:                    # timeout 或被關閉：代表 CLI 沒有連過來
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
        if not self.connected:                     # CLI 可能已經連進 backlog、thread 還沒 accept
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
def peer_factory():
    peers = []

    def make(reply=None):
        p = FakePeer(reply)
        peers.append(p)
        return p

    yield make
    for p in peers:
        p.close()


def run_cli(*args, stdin=b""):
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True, capture_output=True)
    return subprocess.run([str(FLAGS_BIN), *map(str, args)],
                          input=stdin, capture_output=True, timeout=10)


def closed_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


# --- 驗收條件 1：每個 flag bit 都落在線路上正確的位置 ---

@pytest.mark.parametrize("flags", [0, 1, 2, 4, 8, 5, 15],
                         ids=["none", "ACK", "MORE", "FIN", "PING", "ACK+FIN", "all"])
def test_cli_flag_bits_land_in_byte_2(peer_factory, flags):
    peer = peer_factory(reply=make_frame(RESPONSE, 0, b"ok"))
    r = run_cli(peer.port, REQUEST, flags, stdin=b"hi")
    peer.thread.join(5)
    assert r.returncode == EXIT_OK
    assert peer.header == bytes([1, REQUEST, flags, 0, 0, 0, 0, 2])
    assert peer.payload == b"hi"


@pytest.mark.parametrize("type_", [REQUEST, RESPONSE, ERR])
def test_cli_type_lands_in_byte_1(peer_factory, type_):
    peer = peer_factory(reply=make_frame(RESPONSE, 0, b""))
    r = run_cli(peer.port, type_, 0, stdin=b"x")
    peer.thread.join(5)
    assert r.returncode == EXIT_OK
    assert peer.header[1] == type_


# --- 驗收條件 2：payload 原封不動，包括 NUL 和非 ASCII ---

PAYLOADS = [bytes(range(256)), "你好，世界".encode(), b"\x00\x00", b"a\x00b\n\xff"]
PAYLOAD_IDS = ["all-bytes", "chinese", "nuls", "mixed"]


@pytest.mark.parametrize("payload", PAYLOADS, ids=PAYLOAD_IDS)
def test_cli_sent_payload_unchanged(peer_factory, payload):
    peer = peer_factory(reply=make_frame(RESPONSE, 0, b""))
    r = run_cli(peer.port, REQUEST, 0, stdin=payload)
    peer.thread.join(5)
    assert r.returncode == EXIT_OK
    assert peer.header[4:8] == len(payload).to_bytes(4, "big")
    assert peer.payload == payload


@pytest.mark.parametrize("payload", PAYLOADS, ids=PAYLOAD_IDS)
def test_cli_prints_reply_frame_unchanged(peer_factory, payload):
    reply = make_frame(RESPONSE, 0x09, payload)
    peer = peer_factory(reply=reply)
    r = run_cli(peer.port, REQUEST, 0, stdin=b"q")
    peer.thread.join(5)
    assert r.returncode == EXIT_OK
    assert r.stdout == reply                       # header 重建後要跟原本的一模一樣
    assert r.stderr == b""


# --- 邊界值：payload 長度 ---

def test_cli_empty_payload(peer_factory):
    peer = peer_factory(reply=make_frame(RESPONSE, 0, b""))
    r = run_cli(peer.port, REQUEST, 0, stdin=b"")
    peer.thread.join(5)
    assert r.returncode == EXIT_OK
    assert peer.header == bytes([1, REQUEST, 0, 0, 0, 0, 0, 0])
    assert peer.payload == b""
    assert r.stdout == make_frame(RESPONSE, 0, b"")


def test_cli_max_payload(peer_factory):
    payload = bytes(range(256)) * (FRAME_MAX // 256)
    peer = peer_factory(reply=make_frame(RESPONSE, 0, payload))
    r = run_cli(peer.port, REQUEST, 0, stdin=payload)
    peer.thread.join(5)
    assert r.returncode == EXIT_OK
    assert peer.payload == payload
    assert r.stdout == make_frame(RESPONSE, 0, payload)


def test_cli_payload_too_long_sends_nothing(peer_factory):
    peer = peer_factory(reply=make_frame(RESPONSE, 0, b""))
    r = run_cli(peer.port, REQUEST, 0, stdin=b"x" * (FRAME_MAX + 1))
    assert r.returncode == EXIT_USAGE
    assert b"too long" in r.stderr
    assert r.stdout == b""
    peer.close()
    assert not peer.connected                      # 檢查在連線之前就擋掉了


# --- 驗收條件 3：參數錯誤 → 非 0 結束碼 + 錯誤訊息，而且完全不連線 ---

@pytest.mark.parametrize("type_", ["0", "4", "255", "abc", "", "-1", "1x"])
def test_cli_bad_type(peer_factory, type_):
    peer = peer_factory()
    r = run_cli(peer.port, type_, 0, stdin=b"hi")
    assert r.returncode == EXIT_USAGE
    assert b"bad type" in r.stderr
    assert r.stdout == b""
    peer.close()
    assert not peer.connected


@pytest.mark.parametrize("flags", ["16", "255", "abc", "", "-1", "0x5"])
def test_cli_bad_flags(peer_factory, flags):
    peer = peer_factory()
    r = run_cli(peer.port, REQUEST, flags, stdin=b"hi")
    assert r.returncode == EXIT_USAGE
    assert b"bad flags" in r.stderr
    assert r.stdout == b""
    peer.close()
    assert not peer.connected


@pytest.mark.parametrize("args", [
    [], ["9000"], ["9000", "1"], ["9000", "1", "0", "extra"],
], ids=["none", "port-only", "no-flags", "too-many"])
def test_cli_wrong_arg_count_is_usage_error(args):
    r = run_cli(*args)
    assert r.returncode == EXIT_USAGE
    assert b"usage" in r.stderr
    assert r.stdout == b""


@pytest.mark.parametrize("port", ["0", "65536", "abc", ""])
def test_cli_bad_port_is_usage_error(port):
    r = run_cli(port, REQUEST, 0)
    assert r.returncode == EXIT_USAGE
    assert b"usage" in r.stderr


# --- 網路錯誤 → exit 1，stdout 什麼都不印 ---

def test_cli_connection_refused():
    r = run_cli(closed_port(), REQUEST, 0, stdin=b"hi")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""


def test_cli_peer_closes_without_reply(peer_factory):
    peer = peer_factory(reply=None)
    r = run_cli(peer.port, REQUEST, 0, stdin=b"hi")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""


def test_cli_malformed_reply_is_not_printed(peer_factory):
    bad = bytes([2, RESPONSE, 0, 0, 0, 0, 0, 2]) + b"no"     # version 2
    peer = peer_factory(reply=bad)
    r = run_cli(peer.port, REQUEST, 0, stdin=b"hi")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""                          # 失敗時輸出不可信，不能印


def test_cli_reply_with_reserved_flag_is_rejected(peer_factory):
    bad = make_frame(RESPONSE, 0x10, b"no")
    peer = peer_factory(reply=bad)
    r = run_cli(peer.port, REQUEST, 0, stdin=b"hi")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""


def test_cli_truncated_reply(peer_factory):
    reply = make_frame(RESPONSE, 0, b"hello")[:-2]            # payload 少 2 bytes 就關閉
    peer = peer_factory(reply=reply)
    r = run_cli(peer.port, REQUEST, 0, stdin=b"hi")
    assert r.returncode == EXIT_NET
    assert r.stdout == b""

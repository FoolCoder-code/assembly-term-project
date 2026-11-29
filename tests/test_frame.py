import ctypes
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"

FRAME_MAX = 65536
REQUEST, RESPONSE, ERR = 1, 2, 3


@pytest.fixture(scope="session")
def lib():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)
    l = ctypes.CDLL(str(BUILD / "libframe.so"))
    # long frame_pack_header(void *buf, uint8_t type, uint8_t flags, uint32_t length)
    l.frame_pack_header.argtypes = [ctypes.c_void_p, ctypes.c_uint8, ctypes.c_uint8, ctypes.c_uint32]
    l.frame_pack_header.restype = ctypes.c_long
    # long frame_parse_header(const void *buf, uint8_t *type, uint8_t *flags, uint32_t *length)
    l.frame_parse_header.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_uint8),
                                     ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint32)]
    l.frame_parse_header.restype = ctypes.c_long
    return l


MALFORMED, TOO_LARGE = -1, -2
UNTOUCHED = 0xAA                                   # 輸出變數的初始值，用來確認失敗時沒被寫


def parse(lib, header):
    """呼叫 frame_parse_header，回傳 (回傳值, type, flags, length)。"""
    assert len(header) == 8
    t = ctypes.c_uint8(UNTOUCHED)
    f = ctypes.c_uint8(UNTOUCHED)
    n = ctypes.c_uint32(0xAAAAAAAA)
    rc = lib.frame_parse_header(header, ctypes.byref(t), ctypes.byref(f), ctypes.byref(n))
    return rc, t.value, f.value, n.value


def pack(lib, type_, flags, length):
    """呼叫 frame_pack_header，回傳 (回傳值, buffer 的 8 個 byte)。buffer 先填 0xAA，才看得出有沒有被寫。"""
    buf = ctypes.create_string_buffer(b"\xaa" * 8, 8)
    rc = lib.frame_pack_header(ctypes.addressof(buf), type_, flags, length)
    return rc, buf.raw


# --- 正常情況 ---

def test_pack_request_header(lib):
    rc, raw = pack(lib, REQUEST, 0, 2)
    assert rc == 0
    assert raw == bytes([1, 1, 0, 0, 0, 0, 0, 2])


def test_pack_writes_type_and_flags(lib):
    rc, raw = pack(lib, RESPONSE, 0x05, 0)
    assert rc == 0
    assert raw == bytes([1, 2, 5, 0, 0, 0, 0, 0])


def test_length_is_big_endian(lib):
    rc, raw = pack(lib, REQUEST, 0, 0x1234)
    assert rc == 0
    assert raw[4:] == b"\x00\x00\x12\x34"          # 大的位數在前；little-endian 會是 34 12 00 00


def test_length_at_max_is_accepted(lib):
    rc, raw = pack(lib, REQUEST, 0, FRAME_MAX)
    assert rc == 0
    assert raw[4:] == b"\x00\x01\x00\x00"          # 65536 = 0x00010000


# --- length 太大：要回錯誤，而且 buffer 一個 byte 都不能動 ---

@pytest.mark.parametrize("length", [FRAME_MAX + 1, 0x7FFFFFFF, 0xFFFFFFFF])
def test_length_above_max_is_rejected_and_buffer_untouched(lib, length):
    rc, raw = pack(lib, REQUEST, 0, length)
    assert rc == -2
    assert raw == b"\xaa" * 8


# --- pack：type 不合法 ---

@pytest.mark.parametrize("type_", [0, 4, 255])
def test_pack_invalid_type_is_rejected_and_buffer_untouched(lib, type_):
    rc, raw = pack(lib, type_, 0, 2)
    assert rc == MALFORMED
    assert raw == b"\xaa" * 8


# --- parse：正常情況 ---

def test_parse_request_header(lib):
    assert parse(lib, bytes([1, 1, 0, 0, 0, 0, 0, 2])) == (0, REQUEST, 0, 2)


def test_parse_reads_length_as_big_endian(lib):
    rc, _, _, length = parse(lib, bytes([1, 2, 0, 0, 0x00, 0x00, 0x12, 0x34]))
    assert rc == 0
    assert length == 0x1234


def test_parse_accepts_all_defined_flags(lib):
    assert parse(lib, bytes([1, 3, 0x0F, 0, 0, 0, 0, 0])) == (0, ERR, 0x0F, 0)


def test_parse_accepts_length_at_max(lib):
    assert parse(lib, bytes([1, 1, 0, 0, 0x00, 0x01, 0x00, 0x00])) == (0, REQUEST, 0, FRAME_MAX)


@pytest.mark.parametrize("type_,flags,length", [
    (REQUEST, 0, 0), (RESPONSE, 0x05, 300), (ERR, 0x0F, FRAME_MAX),
])
def test_pack_then_parse_roundtrip(lib, type_, flags, length):
    rc, raw = pack(lib, type_, flags, length)
    assert rc == 0
    assert parse(lib, raw) == (0, type_, flags, length)


# --- parse：不合法的 header，要回錯誤，而且三個輸出都不能動 ---

@pytest.mark.parametrize("header", [
    bytes([0, 1, 0, 0, 0, 0, 0, 2]),        # version 0
    bytes([2, 1, 0, 0, 0, 0, 0, 2]),        # version 2
    bytes([1, 0, 0, 0, 0, 0, 0, 2]),        # type 0
    bytes([1, 4, 0, 0, 0, 0, 0, 2]),        # type 4
    bytes([1, 0xFF, 0, 0, 0, 0, 0, 2]),     # type 255（用有號比較會出錯的值）
    bytes([1, 1, 0x10, 0, 0, 0, 0, 2]),     # 保留 flag bit 4
    bytes([1, 1, 0x80, 0, 0, 0, 0, 2]),     # 保留 flag bit 7
    bytes([1, 1, 0, 1, 0, 0, 0, 2]),        # reserved 不是 0
], ids=["ver0", "ver2", "type0", "type4", "type255", "flag-bit4", "flag-bit7", "reserved"])
def test_parse_malformed_header_is_rejected(lib, header):
    assert parse(lib, header) == (MALFORMED, UNTOUCHED, UNTOUCHED, 0xAAAAAAAA)


@pytest.mark.parametrize("length", [FRAME_MAX + 1, 0x7FFFFFFF, 0xFFFFFFFF])
def test_parse_length_above_max_is_rejected(lib, length):
    header = bytes([1, 1, 0, 0]) + length.to_bytes(4, "big")
    assert parse(lib, header) == (TOO_LARGE, UNTOUCHED, UNTOUCHED, 0xAAAAAAAA)


# --- 共用：socketpair 和分段送 ---
# socketpair 做一對已連好的 socket：Python 從 peer 送，asm 從 ours.fileno() 收。

import socket
import struct
import threading
import time

CLOSED, NET_ERROR = -3, -4


@pytest.fixture
def pair():
    ours, peer = socket.socketpair()
    yield ours, peer
    ours.close()
    peer.close()


def send_in_pieces(sock, pieces, close_after=False, delay=0.02):
    """另一個 thread 分段送，每段之間停一下，讓 recv 一次只拿到一段。"""
    def run():
        for p in pieces:
            time.sleep(delay)
            sock.sendall(p)
        if close_after:
            time.sleep(delay)
            sock.shutdown(socket.SHUT_WR)
    t = threading.Thread(target=run, daemon=True)
    t.start()
    return t


# --- read_exact：已改成不公開（沒有 global），測試先註解掉 ---
# 要再測它，把 frame.asm 的 global read_exact:function 加回來，再取消下面的註解。
#
# @pytest.fixture
# def read_exact(lib):
#     # long read_exact(long fd, void *buf, size_t n)
#     lib.read_exact.argtypes = [ctypes.c_long, ctypes.c_void_p, ctypes.c_size_t]
#     lib.read_exact.restype = ctypes.c_long
#     return lib.read_exact
#
#
# def call_read_exact(read_exact, fd, n, bufsize=64):
#     buf = ctypes.create_string_buffer(b"\xaa" * bufsize, bufsize)
#     rc = read_exact(fd, ctypes.addressof(buf), n)
#     return rc, buf.raw
#
#
# def test_read_exact_all_at_once(read_exact, pair):
#     ours, peer = pair
#     peer.sendall(b"ABCDEFGH")
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 8)
#     assert rc == 0
#     assert raw[:8] == b"ABCDEFGH"
#
#
# def test_read_exact_one_byte_at_a_time(read_exact, pair):
#     ours, peer = pair
#     t = send_in_pieces(peer, [bytes([c]) for c in b"ABCDEFGH"])
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 8)
#     t.join(5)
#     assert rc == 0
#     assert raw[:8] == b"ABCDEFGH"
#
#
# def test_read_exact_uneven_pieces(read_exact, pair):
#     ours, peer = pair
#     t = send_in_pieces(peer, [b"ABC", b"DE", b"FGH"])
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 8)
#     t.join(5)
#     assert rc == 0
#     assert raw[:8] == b"ABCDEFGH"
#
#
# def test_read_exact_does_not_write_past_n(read_exact, pair):
#     ours, peer = pair
#     peer.sendall(b"ABCDEFGH")
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 8)
#     assert rc == 0
#     assert raw[8:] == b"\xaa" * (len(raw) - 8)
#
#
# def test_read_exact_leaves_extra_bytes_for_next_read(read_exact, pair):
#     ours, peer = pair
#     peer.sendall(b"ABCDEFGHIJ")                      # 送 10，只要 8
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 8)
#     assert rc == 0
#     assert raw[:8] == b"ABCDEFGH"
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 2)
#     assert rc == 0
#     assert raw[:2] == b"IJ"                          # 多的 2 bytes 沒有不見
#
#
# def test_read_exact_zero_bytes_returns_ok_without_waiting(read_exact, pair):
#     ours, _ = pair                                   # 什麼都不送
#     rc, raw = call_read_exact(read_exact, ours.fileno(), 0)
#     assert rc == 0                                   # length 0 的 frame 是合法的
#     assert raw == b"\xaa" * len(raw)
#
#
# def test_read_exact_peer_closes_midway(read_exact, pair):
#     ours, peer = pair
#     t = send_in_pieces(peer, [b"ABCDE"], close_after=True)   # 只送 5 就關
#     rc, _ = call_read_exact(read_exact, ours.fileno(), 8)
#     t.join(5)
#     assert rc == CLOSED
#
#
# def test_read_exact_bad_fd_is_network_error(read_exact):
#     rc, _ = call_read_exact(read_exact, -1, 8)       # recvfrom(-1) → -EBADF
#     assert rc == NET_ERROR


# --- frame_read：從 socket 讀出一整個 frame ---

PAYLOAD_BUF = FRAME_MAX + 16          # 比上限多 16 bytes，用來檢查有沒有寫超過


@pytest.fixture
def frame_read(lib):
    # long frame_read(long fd, void *payload, uint8_t *type, uint8_t *flags)
    lib.frame_read.argtypes = [ctypes.c_long, ctypes.c_void_p,
                               ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8)]
    lib.frame_read.restype = ctypes.c_long
    return lib.frame_read


def make_frame(type_, flags, payload, length=None):
    """組出一個 frame 的 bytes。length 可以另外指定，用來做「header 說謊」的情況。"""
    n = len(payload) if length is None else length
    return struct.pack(">BBBBI", 1, type_, flags, 0, n) + payload


def call_frame_read(frame_read, fd):
    """回傳 (rc, type, flags, payload buffer 全部內容)。所有輸出都先填 0xAA。"""
    buf = ctypes.create_string_buffer(b"\xaa" * PAYLOAD_BUF, PAYLOAD_BUF)
    t = ctypes.c_uint8(UNTOUCHED)
    f = ctypes.c_uint8(UNTOUCHED)
    rc = frame_read(fd, ctypes.addressof(buf), ctypes.byref(t), ctypes.byref(f))
    return rc, t.value, f.value, buf.raw


# 正常情況

def test_frame_read_whole_frame(frame_read, pair):
    ours, peer = pair
    peer.sendall(make_frame(REQUEST, 0, b"hi"))
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    assert (rc, t, f) == (2, REQUEST, 0)
    assert raw[:2] == b"hi"
    assert raw[2:] == b"\xaa" * (PAYLOAD_BUF - 2)    # 只寫 length 個 byte，後面沒動


def test_frame_read_one_byte_at_a_time(frame_read, pair):
    """issue #4 驗收條件：一個 frame 分成很多小段送來，也要完整讀到。"""
    ours, peer = pair
    data = make_frame(RESPONSE, 0x05, b"hello")
    t_ = send_in_pieces(peer, [bytes([b]) for b in data], delay=0.005)
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    t_.join(5)
    assert (rc, t, f) == (5, RESPONSE, 0x05)
    assert raw[:5] == b"hello"


def test_frame_read_split_inside_header_and_payload(frame_read, pair):
    ours, peer = pair
    data = make_frame(REQUEST, 0, b"abcdefgh")
    t_ = send_in_pieces(peer, [data[:3], data[3:10], data[10:]])   # 切在 header 中間、payload 中間
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    t_.join(5)
    assert (rc, t, f) == (8, REQUEST, 0)
    assert raw[:8] == b"abcdefgh"


def test_frame_read_empty_payload(frame_read, pair):
    ours, peer = pair
    peer.sendall(make_frame(ERR, 0, b""))
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    assert (rc, t, f) == (0, ERR, 0)
    assert raw == b"\xaa" * PAYLOAD_BUF              # length 0：payload buffer 完全沒動


def test_frame_read_max_payload(frame_read, pair):
    ours, peer = pair
    payload = bytes(range(256)) * (FRAME_MAX // 256)  # 剛好 65536 bytes
    t_ = send_in_pieces(peer, [make_frame(REQUEST, 0, payload)], delay=0)
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    t_.join(5)
    assert rc == FRAME_MAX
    assert raw[:FRAME_MAX] == payload
    assert raw[FRAME_MAX:] == b"\xaa" * 16


def test_frame_read_two_frames_back_to_back(frame_read, pair):
    """兩個 frame 黏在一起送：第一次只能拿走第一個，第二個要留給下一次。"""
    ours, peer = pair
    peer.sendall(make_frame(REQUEST, 0, b"one") + make_frame(RESPONSE, 0, b"second"))
    rc, t, _, raw = call_frame_read(frame_read, ours.fileno())
    assert (rc, t, raw[:3]) == (3, REQUEST, b"one")
    rc, t, _, raw = call_frame_read(frame_read, ours.fileno())
    assert (rc, t, raw[:6]) == (6, RESPONSE, b"second")


# 被拒絕：payload 不能讀，也不能寫

@pytest.mark.parametrize("length", [FRAME_MAX + 1, 70000, 0xFFFFFFFF])
def test_frame_read_too_large_is_rejected_before_reading_payload(frame_read, pair, length):
    """issue #4 驗收條件：length 超過上限要拒絕，而且不寫任何 buffer。"""
    ours, peer = pair
    peer.sendall(make_frame(REQUEST, 0, b"", length=length) + b"EXTRA")
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    assert rc == TOO_LARGE
    assert (t, f) == (UNTOUCHED, UNTOUCHED)
    assert raw == b"\xaa" * PAYLOAD_BUF              # payload buffer 一個 byte 都沒寫
    ours.setblocking(False)
    assert ours.recv(16) == b"EXTRA"                 # header 後面的 bytes 還在 socket 裡 = 沒去讀 payload


def test_frame_read_malformed_header(frame_read, pair):
    ours, peer = pair
    peer.sendall(bytes([2, 1, 0, 0, 0, 0, 0, 2]) + b"hi")   # version 2
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    assert rc == MALFORMED
    assert (t, f) == (UNTOUCHED, UNTOUCHED)
    assert raw == b"\xaa" * PAYLOAD_BUF


# 斷線和錯誤

def test_frame_read_peer_closes_during_header(frame_read, pair):
    ours, peer = pair
    t_ = send_in_pieces(peer, [b"\x01\x01\x00"], close_after=True)   # header 只送 3 bytes
    rc, *_ = call_frame_read(frame_read, ours.fileno())
    t_.join(5)
    assert rc == CLOSED


def test_frame_read_peer_closes_during_payload(frame_read, pair):
    ours, peer = pair
    data = make_frame(REQUEST, 0, b"hello")
    t_ = send_in_pieces(peer, [data[:-2]], close_after=True)          # payload 少送 2 bytes
    rc, *_ = call_frame_read(frame_read, ours.fileno())
    t_.join(5)
    assert rc == CLOSED


def test_frame_read_bad_fd_is_network_error(frame_read):
    rc, *_ = call_frame_read(frame_read, -1)        # recvfrom(-1) → -EBADF
    assert rc == NET_ERROR


# --- frame_write：組 header，送 header 再送 payload ---

@pytest.fixture
def frame_write(lib):
    # long frame_write(long fd, uint8_t type, uint8_t flags, const void *payload, size_t length)
    lib.frame_write.argtypes = [ctypes.c_long, ctypes.c_uint8, ctypes.c_uint8,
                                ctypes.c_char_p, ctypes.c_size_t]
    lib.frame_write.restype = ctypes.c_long
    return lib.frame_write


def recv_exactly(sock, n):
    """從 socket 收滿 n bytes（測試這邊也要用迴圈，TCP 一次不一定給完）。"""
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        assert chunk, "peer closed early"
        data += chunk
    return data


def assert_nothing_sent(sock):
    """socket 裡一個 byte 都沒有 = 函數什麼都沒送。"""
    sock.setblocking(False)
    with pytest.raises(BlockingIOError):
        sock.recv(16)


# 正常情況

def test_frame_write_request(frame_write, pair):
    ours, peer = pair
    assert frame_write(ours.fileno(), REQUEST, 0, b"hi", 2) == 0
    assert recv_exactly(peer, 10) == bytes([1, 1, 0, 0, 0, 0, 0, 2]) + b"hi"


@pytest.mark.parametrize("flags", [0x01, 0x02, 0x04, 0x08, 0x0F])
def test_frame_write_flag_bit_lands_in_byte_2(frame_write, pair, flags):
    ours, peer = pair
    assert frame_write(ours.fileno(), RESPONSE, flags, b"x", 1) == 0
    raw = recv_exactly(peer, 9)
    assert raw[1] == RESPONSE
    assert raw[2] == flags


@pytest.mark.parametrize("payload", [
    bytes(range(256)), "你好".encode(), b"\x00\x00", b"a\x00b",
], ids=["all-bytes", "chinese", "nuls", "nul-inside"])
def test_frame_write_payload_unchanged(frame_write, pair, payload):
    ours, peer = pair
    assert frame_write(ours.fileno(), REQUEST, 0, payload, len(payload)) == 0
    raw = recv_exactly(peer, 8 + len(payload))
    assert raw[4:8] == len(payload).to_bytes(4, "big")
    assert raw[8:] == payload


def test_frame_write_sends_only_length_bytes(frame_write, pair):
    """buffer 比 length 長，也只能送 length 個 byte。"""
    ours, peer = pair
    assert frame_write(ours.fileno(), REQUEST, 0, b"abcdef", 3) == 0
    assert recv_exactly(peer, 11)[8:] == b"abc"
    assert_nothing_sent(peer)


def test_frame_write_then_frame_read_roundtrip(frame_write, frame_read, pair):
    ours, peer = pair
    assert frame_write(peer.fileno(), ERR, 0x05, b"\x00\x01oops", 6) == 0
    rc, t, f, raw = call_frame_read(frame_read, ours.fileno())
    assert (rc, t, f) == (6, ERR, 0x05)
    assert raw[:6] == b"\x00\x01oops"


# 邊界值

def test_frame_write_empty_payload(frame_write, pair):
    ours, peer = pair
    assert frame_write(ours.fileno(), ERR, 0, b"", 0) == 0
    assert recv_exactly(peer, 8) == bytes([1, 3, 0, 0, 0, 0, 0, 0])
    assert_nothing_sent(peer)                        # 只有 header，沒有多送


def test_frame_write_max_payload(frame_write, pair):
    ours, peer = pair
    payload = bytes(range(256)) * (FRAME_MAX // 256)
    result = []
    t = threading.Thread(target=lambda: result.append(
        frame_write(ours.fileno(), REQUEST, 0, payload, FRAME_MAX)), daemon=True)
    t.start()                                        # 65544 bytes 可能塞滿 socket buffer，要邊送邊收
    raw = recv_exactly(peer, 8 + FRAME_MAX)
    t.join(5)
    assert result == [0]
    assert raw[4:8] == b"\x00\x01\x00\x00"
    assert raw[8:] == payload


# 被拒絕：要回錯誤，而且一個 byte 都不能送

@pytest.mark.parametrize("length", [FRAME_MAX + 1, 0xFFFFFFFF])
def test_frame_write_too_large_sends_nothing(frame_write, pair, length):
    ours, peer = pair
    assert frame_write(ours.fileno(), REQUEST, 0, b"", length) == TOO_LARGE
    assert_nothing_sent(peer)


@pytest.mark.parametrize("type_", [0, 4, 255])
def test_frame_write_invalid_type_sends_nothing(frame_write, pair, type_):
    ours, peer = pair
    assert frame_write(ours.fileno(), type_, 0, b"hi", 2) == MALFORMED
    assert_nothing_sent(peer)


@pytest.mark.parametrize("flags", [0x10, 0x80, 0xFF])
def test_frame_write_reserved_flag_bit_sends_nothing(frame_write, pair, flags):
    ours, peer = pair
    assert frame_write(ours.fileno(), REQUEST, flags, b"hi", 2) == MALFORMED
    assert_nothing_sent(peer)


# 網路錯誤：一律回 -4，不能把 -errno 原樣傳出來

def test_frame_write_peer_closed_is_network_error(frame_write, pair):
    ours, peer = pair
    peer.close()
    assert frame_write(ours.fileno(), REQUEST, 0, b"hi", 2) == NET_ERROR   # 不是 -32（EPIPE）


def test_frame_write_bad_fd_is_network_error(frame_write):
    assert frame_write(-1, REQUEST, 0, b"hi", 2) == NET_ERROR              # 不是 -9（EBADF）

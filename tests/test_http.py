import ctypes
import json
import pathlib
import socket
import subprocess
import threading
import time

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"

ERR_MALFORMED, ERR_TOO_SMALL, ERR_STATUS, ERR_TOO_LARGE = -1, -2, -3, -4
HOST = b"127.0.0.1:8080"
MODEL = b"qwen-test"


@pytest.fixture(scope="session")
def lib():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)
    l = ctypes.CDLL(str(BUILD / "libhttp.so"))
    vp, sz, lo = ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long
    # long http_build_request(char *dst, size_t cap, const char *host, size_t host_len, const char *body, size_t body_len)
    l.http_build_request.argtypes = [vp, sz, vp, sz, vp, sz]
    l.http_build_request.restype = lo
    # long http_read_reply(long fd, char *buf, size_t cap)
    l.http_read_reply.argtypes = [lo, vp, sz]
    l.http_read_reply.restype = lo
    # long http_extract_content(const char *src, size_t len, char *dst, size_t cap)
    l.http_extract_content.argtypes = [vp, sz, vp, sz]
    l.http_extract_content.restype = lo
    # long http_format_usage(const char *src, size_t len, char *dst, size_t cap)
    l.http_format_usage.argtypes = [vp, sz, vp, sz]
    l.http_format_usage.restype = lo
    # long http_build_history_body(char *dst, size_t cap, const char *model, size_t model_len,
    #                              const uint8_t *history, size_t history_len)
    l.http_build_history_body.argtypes = [vp, sz, vp, sz, vp, sz]
    l.http_build_history_body.restype = lo
    if hasattr(l, "http_sse_line"):
        # long http_read_line(long fd, char *buf, size_t cap, size_t state[2], char **line)
        l.http_read_line.argtypes = [lo, vp, sz, ctypes.POINTER(sz), ctypes.POINTER(vp)]
        l.http_read_line.restype = lo
        # long http_check_status(const char *line, size_t len)
        l.http_check_status.argtypes = [vp, sz]
        l.http_check_status.restype = lo
        # long http_sse_line(const char *line, size_t len, char *dst, size_t cap)
        l.http_sse_line.argtypes = [vp, sz, vp, sz]
        l.http_sse_line.restype = lo
    l.tcp_connect.argtypes = [ctypes.c_uint32, ctypes.c_uint16]
    l.tcp_connect.restype = lo
    l.send_all.argtypes = [lo, vp, sz]
    l.send_all.restype = lo
    l.tcp_close.argtypes = [lo]
    l.tcp_close.restype = lo
    return l


def call_buf(fn, cap, *args):
    """Call fn(dst, cap, *args) where args are (bytes) pairs passed as (ptr, len)."""
    buf = ctypes.create_string_buffer(cap)
    rc = fn(ctypes.addressof(buf), cap, *args)
    return rc, buf.raw[:rc] if rc >= 0 else b""


def build_request(lib, body, cap=4096):
    return call_buf(lib.http_build_request, cap, HOST, len(HOST), body, len(body))


def extract(lib, reply, cap=4096):
    buf = ctypes.create_string_buffer(cap)
    rc = lib.http_extract_content(reply, len(reply), ctypes.addressof(buf), cap)
    return rc, buf.raw[:rc] if rc >= 0 else b""


def reply_200(content_json_fragment: bytes) -> bytes:
    body = b'{"choices":[{"message":{"role":"assistant","content":"' + content_json_fragment + b'"}}]}'
    return b"HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n" + body


# --- build request ---

def test_request_has_required_headers_and_path(lib):
    body = b'{"x":1}'
    rc, req = build_request(lib, body)
    assert rc == len(req)
    head, _, rest = req.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n")
    assert lines[0] == b"POST /v1/chat/completions HTTP/1.0"
    assert b"Host: 127.0.0.1:8080" in lines
    assert b"Content-Type: application/json" in lines
    assert b"Content-Length: 7" in lines
    assert b"Connection: close" in lines
    assert rest == body


def test_request_content_length_counts_utf8_bytes(lib):
    body = json.dumps({"c": "你好"}, ensure_ascii=False).encode("utf-8")
    rc, req = build_request(lib, body)
    head = req.partition(b"\r\n\r\n")[0]
    assert f"Content-Length: {len(body)}".encode() in head
    assert req.endswith(body)


def test_request_too_small_returns_error(lib):
    rc, _ = build_request(lib, b"{}", cap=20)
    assert rc == ERR_TOO_SMALL


# --- read reply ---

def serve_once(payload: bytes):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(1)

    def run():
        c, _ = s.accept()
        c.sendall(payload)
        c.close()
        s.close()

    threading.Thread(target=run, daemon=True).start()
    return s.getsockname()[1]


def test_read_reply_reads_until_close(lib):
    payload = reply_200(b"ok")
    port = serve_once(payload)
    fd = lib.tcp_connect(0x7F000001, port)
    buf = ctypes.create_string_buffer(4096)
    n = lib.http_read_reply(fd, ctypes.addressof(buf), 4096)
    lib.tcp_close(fd)
    assert n == len(payload)
    assert buf.raw[:n] == payload


def test_read_reply_too_large_returns_error(lib):
    payload = b"x" * 200
    port = serve_once(payload)
    fd = lib.tcp_connect(0x7F000001, port)
    buf = ctypes.create_string_buffer(64)
    n = lib.http_read_reply(fd, ctypes.addressof(buf), 64)
    lib.tcp_close(fd)
    assert n == ERR_TOO_LARGE


def test_read_reply_exactly_filling_buffer_is_ok(lib):
    payload = b"y" * 64
    port = serve_once(payload)
    fd = lib.tcp_connect(0x7F000001, port)
    buf = ctypes.create_string_buffer(64)
    n = lib.http_read_reply(fd, ctypes.addressof(buf), 64)
    lib.tcp_close(fd)
    assert n == 64
    assert buf.raw == payload


def test_read_reply_one_byte_over_buffer_is_too_large(lib):
    port = serve_once(b"z" * 65)
    fd = lib.tcp_connect(0x7F000001, port)
    buf = ctypes.create_string_buffer(64)
    n = lib.http_read_reply(fd, ctypes.addressof(buf), 64)
    lib.tcp_close(fd)
    assert n == ERR_TOO_LARGE


# --- extract content ---


def test_extract_content_from_llama_cpp_shaped_reply(lib):
    # Representative llama.cpp server shape (HTTP/1.1, reasoning_content, usage); not a captured reply.
    body = json.dumps({
        "choices": [{"finish_reason": "stop", "index": 0, "message": {
            "role": "assistant",
            "reasoning_content": 'think "content": here',
            "content": "答案 is 42",
        }}],
        "created": 1764000000, "model": "qwen-test", "object": "chat.completion",
        "usage": {"completion_tokens": 5, "prompt_tokens": 9, "total_tokens": 14},
    }, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    reply = (b"HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n"
             b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body)
    rc, text = extract(lib, reply)
    assert text == "答案 is 42".encode("utf-8")

def test_extract_content_unescapes_reply(lib):
    rc, text = extract(lib, reply_200(b"Hello \\u4e2d\\u6587 \\n"))
    assert rc == len(text)
    assert text == "Hello 中文 \n".encode("utf-8")


def test_extract_content_with_surrogate_pair(lib):
    rc, text = extract(lib, reply_200(b"\\uD83D\\uDE00"))
    assert text == "😀".encode("utf-8")


def test_extract_content_handles_escaped_quote_inside_content(lib):
    rc, text = extract(lib, reply_200(b'a \\"quoted\\" b'))
    assert text == b'a "quoted" b'


def test_extract_non_200_status_is_error(lib):
    reply = b'HTTP/1.0 500 Internal Server Error\r\n\r\n{"error":"x"}'
    assert extract(lib, reply)[0] == ERR_STATUS


def test_extract_missing_content_is_malformed(lib):
    reply = b'HTTP/1.0 200 OK\r\n\r\n{"choices":[]}'
    assert extract(lib, reply)[0] == ERR_MALFORMED


def test_extract_garbage_status_line_is_malformed(lib):
    assert extract(lib, b"nope")[0] == ERR_MALFORMED


def test_extract_too_small_returns_error(lib):
    rc, _ = extract(lib, reply_200(b"abcdefgh"), cap=3)
    assert rc == ERR_TOO_SMALL


# --- end to end, against a fake server that replays a reply ---

def test_full_exchange_with_fake_server(lib):
    reply = reply_200(b"pong \\u4e2d")
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(1)
    received = bytearray()

    def run():
        c, _ = s.accept()
        while chunk := c.recv(4096):
            received.extend(chunk)
            if b"\r\n\r\n" in received and len(received) >= received.index(b"\r\n\r\n") + 4 + int(
                    received.split(b"Content-Length: ")[1].split(b"\r\n")[0]):
                break
        c.sendall(reply)
        c.close()
        s.close()

    threading.Thread(target=run, daemon=True).start()

    _, body = build_history_body(lib, history((1, "ping 中".encode("utf-8"))))
    _, req = build_request(lib, body)
    fd = lib.tcp_connect(0x7F000001, s.getsockname()[1])
    assert lib.send_all(fd, req, len(req)) == 0
    buf = ctypes.create_string_buffer(4096)
    n = lib.http_read_reply(fd, ctypes.addressof(buf), 4096)
    lib.tcp_close(fd)
    assert n > 0
    rc, text = extract(lib, buf.raw[:n])
    assert text == "pong 中".encode("utf-8")
    assert bytes(received).startswith(b"POST /v1/chat/completions HTTP/1.0\r\n")
    assert json.loads(bytes(received).partition(b"\r\n\r\n")[2])["messages"][0]["content"] == "ping 中"


# --- token usage line ---

CAPTURED = ROOT / "tests" / "fixtures" / "llama_reply.http"


def usage_line(lib, reply, cap=256):
    buf = ctypes.create_string_buffer(cap + 1)
    n = lib.http_format_usage(reply, len(reply), ctypes.addressof(buf), cap)
    assert 0 <= n <= cap
    assert buf.raw[cap] == 0  # nothing written past cap
    return buf.raw[:n]


def reply_with(body: bytes) -> bytes:
    return b"HTTP/1.0 200 OK\r\n\r\n" + body


def test_usage_line_from_the_captured_reply(lib):
    assert usage_line(lib, CAPTURED.read_bytes()) == \
        b"\n[tokens: prompt 23, completion 47, total 70]"


def test_usage_line_without_spaces(lib):
    body = b'{"usage":{"prompt_tokens":1,"completion_tokens":2,"total_tokens":3}}'
    assert usage_line(lib, reply_with(body)) == b"\n[tokens: prompt 1, completion 2, total 3]"


@pytest.mark.parametrize("body", [
    b'{"choices":[]}',                                              # no usage
    b'{"usage": null}',
    b'{"usage": {}}',
    b'{"usage": {"prompt_tokens": 1, "completion_tokens": 2}}',     # total missing
    b'{"usage": {"prompt_tokens": "1", "completion_tokens": 2, "total_tokens": 3}}',
    b'{"usage": {"prompt_tokens": ',                                # cut off
    b'{"usage":',
    b"",
    # the key inside a string is escaped, so it must not match
    b'{"content": "\\"usage\\": {\\"prompt_tokens\\": 9}"}',
])
def test_no_usage_line(lib, body):
    assert usage_line(lib, reply_with(body)) == b""


def test_usage_line_that_does_not_fit_is_dropped(lib):
    full = usage_line(lib, CAPTURED.read_bytes())
    assert usage_line(lib, CAPTURED.read_bytes(), cap=len(full)) == full
    for cap in (0, 1, len(full) - 1):
        assert usage_line(lib, CAPTURED.read_bytes(), cap=cap) == b""


# --- chat body from a history ---

def history(*turns):
    """An ADR 0005 payload from (role, text) pairs; role 1 is user, 2 is assistant."""
    return b"\x00" + b"".join(bytes([role]) + len(text).to_bytes(4, "big") + text
                              for role, text in turns)


def build_history_body(lib, payload, cap=4096, model=MODEL):
    buf = ctypes.create_string_buffer(cap + 1)
    n = lib.http_build_history_body(ctypes.addressof(buf), cap, model, len(model), payload, len(payload))
    assert n <= cap and buf.raw[cap] == 0  # nothing written past cap
    return n, buf.raw[:max(n, 0)]


def test_history_body_has_every_turn_with_its_role(lib):
    said = [(1, '我叫 "小明" \\ ok'), (2, "你好\n小明\t\x01"), (1, "我叫什麼？")]
    rc, body = build_history_body(lib, history(*[(r, t.encode()) for r, t in said]))
    assert rc == len(body)
    assert json.loads(body) == {
        "model": MODEL.decode(), "stream": False,
        "messages": [{"role": {1: "user", 2: "assistant"}[r], "content": t} for r, t in said]}


def test_history_body_with_no_turns_or_empty_text(lib):
    assert json.loads(build_history_body(lib, history())[1])["messages"] == []
    assert json.loads(build_history_body(lib, history((1, b"")))[1])["messages"] == \
        [{"role": "user", "content": ""}]


def test_history_body_escapes_the_model_name(lib):
    body = build_history_body(lib, history((1, b"x")), model=b'a"b')[1]
    assert json.loads(body)["model"] == 'a"b'


def test_history_body_too_small_at_every_size(lib):
    payload = history((1, b'say "hi"'), (2, b"ok"), (1, b"again"))
    full = build_history_body(lib, payload)[1]
    assert build_history_body(lib, payload, cap=len(full)) == (len(full), full)
    for cap in range(len(full)):
        assert build_history_body(lib, payload, cap=cap)[0] == ERR_TOO_SMALL


@pytest.mark.parametrize("payload", [b"", b"hi", history((1, b"a")) + b"junk", history((3, b"a"))])
def test_history_body_rejects_a_malformed_payload(lib, payload):
    assert build_history_body(lib, payload)[0] == ERR_MALFORMED


def test_largest_history_of_empty_turns_grows_under_seven_times(lib):
    count = (65536 - 1) // 5  # the most records one frame can carry
    rc, body = build_history_body(lib, history(*[(2, b"")] * count), cap=7 * 65536)
    assert rc == len(body) and len(json.loads(body)["messages"]) == count


# --- streamed reply (ADR 0010) ---

STREAM = ROOT / "tests" / "fixtures" / "llama_stream.http"
SSE_DONE, LINE_TOO_LONG, STREAM_END = -5, -4, -7


class Lines:
    def __init__(self, lib, sock, cap=4096):
        self.lib, self.sock, self.cap = lib, sock, cap
        self.buf = ctypes.create_string_buffer(cap)
        self.state = (ctypes.c_size_t * 2)()
        self.line = ctypes.c_void_p()

    def next(self):
        n = self.lib.http_read_line(self.sock.fileno(), self.buf, self.cap, self.state,
                                    ctypes.byref(self.line))
        return n if n < 0 else ctypes.string_at(self.line, n)


def test_read_line_splits_on_newlines_with_or_without_cr(lib):
    a, b = socket.socketpair()
    with a, b:
        a.sendall(b"one\r\ntwo\n\nlast")
        a.close()
        r = Lines(lib, b)
        assert [r.next() for _ in range(4)] == [b"one", b"two", b"", STREAM_END]


def test_read_line_joins_a_line_split_across_two_receives(lib):
    a, b = socket.socketpair()
    with a, b:
        def feed():
            a.sendall(b"data: {\"con")
            time.sleep(0.1)
            a.sendall(b"tent\": 1}\n")

        threading.Thread(target=feed).start()
        assert Lines(lib, b).next() == b'data: {"content": 1}'


def test_read_line_reuses_the_buffer_for_a_long_stream(lib):
    a, b = socket.socketpair()
    with a, b:
        lines = [bytes([97 + i % 26]) * (i % 30) for i in range(200)]
        a.sendall(b"".join(line + b"\n" for line in lines))
        a.close()
        r = Lines(lib, b, cap=32)
        assert [r.next() for _ in range(200)] == lines


def test_read_line_longer_than_the_buffer(lib):
    a, b = socket.socketpair()
    with a, b:
        a.sendall(b"x" * 40 + b"\n")
        assert Lines(lib, b, cap=32).next() == LINE_TOO_LONG


@pytest.mark.parametrize("line,want", [
    (b"HTTP/1.0 200 OK", 0), (b"HTTP/1.1 200 OK", 0),
    (b"HTTP/1.0 500 Internal Server Error", ERR_STATUS),
    (b"HTTP/1.0", ERR_MALFORMED), (b"nope nope nope", ERR_MALFORMED), (b"", ERR_MALFORMED),
])
def test_check_status(lib, line, want):
    assert lib.http_check_status(line, len(line)) == want


def sse(lib, line, cap=4096):
    buf = ctypes.create_string_buffer(cap + 1)
    n = lib.http_sse_line(line, len(line), ctypes.addressof(buf), cap)
    assert n <= cap and buf.raw[cap] == 0
    return n if n < 0 else buf.raw[:n]


def event(delta):
    return b"data: " + json.dumps({"choices": [{"delta": delta}]}, ensure_ascii=False).encode()


def test_sse_content_delta_is_unescaped(lib):
    assert sse(lib, event({"content": 'a "b" \\ \n 中'})) == 'a "b" \\ \n 中'.encode()
    assert sse(lib, b'data:{"choices":[{"delta":{"content":"\\u4e2d"}}]}') == "中".encode()


@pytest.mark.parametrize("line", [
    b"", b": keep-alive", b"event: message",
    event({"role": "assistant", "content": ""}), event({}), event({"content": None}),
    event({"reasoning_content": "secret thought"}),
    event({"reasoning_content": 'say "content": "x"'}),
    b'data: {"choices": [], "usage": {"total_tokens": 3}}',
])
def test_sse_line_without_text(lib, line):
    assert sse(lib, line) == b""


def test_sse_done(lib):
    assert sse(lib, b"data: [DONE]") == SSE_DONE
    assert sse(lib, b"data:[DONE]") == SSE_DONE


@pytest.mark.parametrize("line", [
    b"data: ", b"data: hello", b'data: {"choices"', b'data: {"content": 5}',
    b'data: {"content": "open}', b'data: {"content": "\\q"}',
])
def test_sse_malformed_line(lib, line):
    assert sse(lib, line) == ERR_MALFORMED


def test_sse_text_that_does_not_fit(lib):
    assert sse(lib, event({"content": "abcd"}), cap=4) == b"abcd"
    assert sse(lib, event({"content": "abcd"}), cap=3) == ERR_TOO_SMALL


def test_sse_captured_stream(lib):
    head, _, body = STREAM.read_bytes().partition(b"\r\n\r\n")
    a, b = socket.socketpair()
    with a, b:
        threading.Thread(target=lambda: (a.sendall(head + b"\r\n\r\n" + body), a.close())).start()
        r = Lines(lib, b)
        status = r.next()
        assert lib.http_check_status(status, len(status)) == 0
        while r.next() != b"":
            pass
        text, results, usage = b"", [], b""
        while (line := r.next()) != STREAM_END:
            got = sse(lib, line)
            results.append(got)
            if isinstance(got, bytes):
                text += got
            usage = usage_line(lib, line) or usage
    assert text == "你好，很高興認識你！".encode()
    assert [r for r in results if isinstance(r, int)] == [SSE_DONE]
    assert usage == b"\n[tokens: prompt 32, completion 74, total 106]"

import ctypes
import json
import os
import pathlib
import re
import resource
import signal
import socket
import struct
import subprocess
import threading
import time

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
CAPTURED = ROOT / "tests" / "fixtures" / "llama_stream.http"
REQUEST, RESPONSE, ERR = 1, 2, 3
MORE, FIN = 0x02, 0x04
LOCALHOST = 0x7F000001


@pytest.fixture(scope="session", autouse=True)
def built():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)


# --- address parser (ctypes) ---

def parse(text):
    lib = ctypes.CDLL(str(BUILD / "libaddr.so"))
    lib.parse_addr.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_uint32),
                               ctypes.POINTER(ctypes.c_uint16)]
    lib.parse_addr.restype = ctypes.c_long
    ip, port = ctypes.c_uint32(), ctypes.c_uint16()
    rc = lib.parse_addr(text.encode(), ctypes.byref(ip), ctypes.byref(port))
    return rc, ip.value, port.value


@pytest.mark.parametrize("text,ip,port", [
    ("127.0.0.1:8100", LOCALHOST, 8100),
    ("0.0.0.0:1", 0, 1),
    ("255.255.255.255:65535", 0xFFFFFFFF, 65535),
    ("100.64.1.2:9000", 0x64400102, 9000),
])
def test_parse_addr_ok(text, ip, port):
    assert parse(text) == (0, ip, port)


@pytest.mark.parametrize("text", [
    "", "127.0.0.1", "127.0.0.1:", ":80", "127.0.1:80", "1.2.3.4.5:80", "256.0.0.1:80",
    "1..2.3:80", "1.2.3.4:0", "1.2.3.4:65536", "1.2.3.4:80x", "a.b.c.d:80", " 1.2.3.4:80",
    "1.2.3.4:99999999999999999999",
])
def test_parse_addr_bad(text):
    assert parse(text)[0] == -1


# --- the relay executable (black box) ---

def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class FakeLlama:
    """Accepts connections and answers each with a fixed raw HTTP reply, in parallel."""

    def __init__(self, reply, gate=None, delay=0):
        self.delay = delay
        self.reply = reply
        self.gate = gate  # a Semaphore that holds back each reply
        self.requests = []
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.answer, args=(c,), daemon=True).start()

    def answer(self, c):
        with c:
            data = b""
            while True:
                head, sep, body = data.partition(b"\r\n\r\n")
                if sep:
                    length = int(head.split(b"Content-Length: ")[1].split(b"\r\n")[0])
                    if len(body) >= length:
                        break
                chunk = c.recv(65536)
                if not chunk:
                    break
                data += chunk
            self.requests.append(data)
            if self.gate:
                self.gate.acquire()
            time.sleep(self.delay)
            parts = self.reply if isinstance(self.reply, list) else [self.reply]
            try:
                for part in parts:
                    if isinstance(part, threading.Event):
                        part.wait(5)
                    else:
                        c.sendall(part)
            except OSError:
                pass


OK_HEAD = b"HTTP/1.0 200 OK\r\nContent-Type: text/event-stream\r\n\r\n"
DONE = b"data: [DONE]\n\n"


def data(obj):
    return b"data: " + json.dumps(obj, ensure_ascii=False).encode() + b"\n\n"


def delta(**fields):
    return data({"choices": [{"index": 0, "delta": fields}]})


def usage_event(prompt, completion, total):
    return data({"choices": [], "usage": {"prompt_tokens": prompt,
                                          "completion_tokens": completion, "total_tokens": total}})


def http_reply(*pieces, status=b"200 OK", usage=None):
    """A streamed reply with one content delta per piece (ADR 0010)."""
    head = OK_HEAD.replace(b"200 OK", status)
    return head + b"".join(delta(content=p) for p in pieces) + (usage or b"") + DONE


@pytest.fixture
def relay():
    procs, fakes = [], []

    def start(reply=None, upstream_port=None, model="test-model", gate=None, binary="relay",
              delay=0, preexec_fn=None, log=None):
        if reply is not None:
            fakes.append(FakeLlama(reply, gate, delay))
            upstream_port = fakes[-1].port
        port = free_port()
        p = subprocess.Popen([str(BUILD / binary), f"127.0.0.1:{port}",
                              f"127.0.0.1:{upstream_port}", model],
                             start_new_session=True, preexec_fn=preexec_fn,
                             stderr=log.open("wb") if log else None)
        procs.append(p)
        deadline = time.time() + 5
        while True:
            try:
                socket.create_connection(("127.0.0.1", port), timeout=1).close()
                break
            except OSError:
                assert p.poll() is None and time.time() < deadline, "relay did not start"
                time.sleep(0.02)
        return port, (fakes[-1] if reply is not None else None), p

    yield start
    for p in procs:
        try:
            os.killpg(p.pid, signal.SIGKILL)  # the relay and its children
        except ProcessLookupError:
            pass
        p.wait()
    for f in fakes:
        f.sock.close()


def frame(type_, payload=b"", flags=0, length=None):
    n = len(payload) if length is None else length
    return struct.pack(">BBBBI", 1, type_, flags, 0, n) + payload


def history(*turns):
    """An ADR 0005 payload from (role, text) pairs; role 1 is user, 2 is assistant."""
    return b"\x00" + b"".join(bytes([role]) + struct.pack(">I", len(text)) + text
                              for role, text in turns)


def ask(line=b"hi", flags=0):
    return frame(REQUEST, history((1, line)), flags=flags)


def read_all(c):
    data = b""
    while chunk := c.recv(65536):
        data += chunk
    return data


def frames(raw):
    """Split a byte stream into (type, flags, payload)."""
    out = []
    while raw:
        version, type_, flags, reserved, length = struct.unpack(">BBBBI", raw[:8])
        assert (version, reserved) == (1, 0) and len(raw) >= 8 + length
        out.append((type_, flags, raw[8:8 + length]))
        raw = raw[8 + length:]
    return out


def exchange(port, raw):
    """Send raw bytes, read to EOF, return (type, payload) of the reply with its pieces joined."""
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(raw)
        got = frames(read_all(c))
    *pieces, (type_, flags, payload) = got
    assert all((t, f) == (RESPONSE, MORE) and p for t, f, p in pieces)
    assert flags == (FIN if type_ == RESPONSE else 0)
    if type_ == ERR:
        assert not pieces
        return type_, payload
    return type_, b"".join(p for _, _, p in pieces) + payload


def err_code(reply):
    type_, payload = reply
    assert type_ == ERR
    assert payload[2:].decode()  # there is a UTF-8 message
    return struct.unpack(">H", payload[:2])[0]


def test_reply_round_trip(relay):
    port, llama, _ = relay(http_reply("你好 \"there\"\n"))
    line = "嗨 \"quoted\" \\ back"
    assert exchange(port, ask(line.encode())) == (RESPONSE, "你好 \"there\"\n".encode())
    head, _, body = llama.requests[-1].partition(b"\r\n\r\n")
    assert head.startswith(b"POST /v1/chat/completions HTTP/1.0\r\n")
    assert f"Host: 127.0.0.1:{llama.port}".encode() in head
    assert f"Content-Length: {len(body)}".encode() in head
    sent = json.loads(body)
    assert sent["model"] == "test-model"
    assert sent["stream"] is True and sent["stream_options"] == {"include_usage": True}
    assert sent["messages"] == [{"role": "user", "content": line}]


def test_largest_line(relay):
    port, llama, _ = relay(http_reply("ok"))
    line = b"\x01" * (65536 - 6)  # escapes to six bytes each
    assert exchange(port, ask(line)) == (RESPONSE, b"ok")
    body = llama.requests[-1].partition(b"\r\n\r\n")[2]
    assert json.loads(body)["messages"][0]["content"] == line.decode()


def test_largest_number_of_turns(relay):
    port, llama, _ = relay(http_reply("ok"))
    payload = history(*[(2, b"")] * 13106, (1, b""))  # the most JSON per payload byte
    assert len(payload) == 65536
    assert exchange(port, frame(REQUEST, payload)) == (RESPONSE, b"ok")
    body = llama.requests[-1].partition(b"\r\n\r\n")[2]
    assert len(json.loads(body)["messages"]) == 13107


def test_every_turn_reaches_the_model(relay):
    port, llama, _ = relay(http_reply("小明"))
    turns = [(1, "我叫小明".encode()), (2, b"ok"), (1, "我叫什麼？".encode())]
    assert exchange(port, frame(REQUEST, history(*turns))) == (RESPONSE, "小明".encode())
    body = llama.requests[-1].partition(b"\r\n\r\n")[2]
    assert [(m["role"], m["content"]) for m in json.loads(body)["messages"]] == \
        [("user", "我叫小明"), ("assistant", "ok"), ("user", "我叫什麼？")]


@pytest.mark.parametrize("payload", [
    b"hi",                                  # the old plain-line format
    b"",
    b"\x00",                                # no turns
    history((2, b"a")),                     # the last turn is not the user's
    history((1, b"a"), (2, b"b")),
    history((3, b"a")),                     # unknown role
    history((1, b"a"))[:-1],                # a length that runs past the payload
    history((1, b"a")) + b"x",
], ids=["plain-line", "empty", "no-turns", "assistant-only", "assistant-last",
        "role-3", "cut-off", "junk-after"])
def test_bad_history_is_err_1(relay, payload):
    port, llama, _ = relay(http_reply("ok"))
    reply = exchange(port, frame(REQUEST, payload))
    assert (err_code(reply), reply[1][2:]) == (1, b"malformed request")
    assert llama.requests == []
    assert exchange(port, ask()) == (RESPONSE, b"ok")


def test_serves_clients_one_after_another(relay):
    port, _, _ = relay(http_reply("ok"))
    for _ in range(3):
        assert exchange(port, ask()) == (RESPONSE, b"ok")


def test_non_200_is_err_4(relay):
    port, _, _ = relay(http_reply("no", status=b"500 Internal Server Error"))
    assert err_code(exchange(port, ask())) == 4


@pytest.mark.parametrize("reply", [
    b"", b"HTTP/1.0 200 OK\r\n\r\n", OK_HEAD + delta(content="x")[:-9],
    OK_HEAD + b"data: nonsense\n\n" + DONE, b"HTTP/1.0 200 OK\r\n\r\n{}",
], ids=["empty", "no-events", "cut-event", "bad-event", "not-a-stream"])
def test_malformed_upstream_reply_is_err_4(relay, reply):
    port, _, _ = relay(reply)
    assert err_code(exchange(port, ask())) == 4


def test_refused_upstream_is_err_3(relay):
    port, _, _ = relay(upstream_port=free_port())
    assert err_code(exchange(port, ask())) == 3


def test_upstream_reply_over_buffer_is_err_5(relay):
    port, _, _ = relay(http_reply("x" * (1 << 20)))
    assert err_code(exchange(port, ask())) == 5


def test_content_over_frame_limit_is_err_5(relay):
    port, _, _ = relay(http_reply("x" * 65537))
    assert err_code(exchange(port, ask())) == 5


def test_content_at_frame_limit_is_sent(relay):
    port, _, _ = relay(http_reply("x" * 65536))
    assert exchange(port, ask()) == (RESPONSE, b"x" * 65536)


@pytest.mark.parametrize("raw", [
    b"\x09\x01\x00\x00\x00\x00\x00\x00",        # wrong version
    frame(RESPONSE, b"hi"),                     # only REQUEST is accepted
    ask(flags=0x02),                            # MORE: the relay does not join frames
])
def test_bad_header_is_err_1(relay, raw):
    port, _, _ = relay(http_reply("ok"))
    assert err_code(exchange(port, raw)) == 1
    assert exchange(port, ask()) == (RESPONSE, b"ok")


def test_over_length_is_err_2_without_waiting_for_the_payload(relay):
    port, _, _ = relay(http_reply("ok"))
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(frame(REQUEST, length=65537))
        data = read_all(c)  # the relay half-closes after the ERR frame
    assert data[1] == ERR and struct.unpack(">H", data[8:10])[0] == 2


@pytest.mark.parametrize("raw", [b"", b"\x01\x01\x00", frame(REQUEST, b"abc", length=10)])
def test_client_that_gives_up_early(relay, raw):
    port, _, p = relay(http_reply("ok"))
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(raw)
    assert exchange(port, ask()) == (RESPONSE, b"ok")
    assert p.poll() is None


def test_client_that_disconnects_mid_reply(relay):
    gate = threading.Semaphore(0)
    port, llama, p = relay(http_reply("x" * 65536), gate=gate)
    c = socket.create_connection(("127.0.0.1", port), timeout=5)
    c.sendall(ask())
    deadline = time.time() + 5
    while not llama.requests:  # the relay has read the frame and called upstream
        assert time.time() < deadline
        time.sleep(0.01)
    c.close()  # the header write then draws an RST, and the payload write hits EPIPE
    gate.release(2)
    assert exchange(port, ask())[0] == RESPONSE
    assert p.poll() is None


# relay-fast has 1-second timeouts and a 2-second total deadline.

def test_silent_client_is_dropped_and_the_next_one_is_served(relay):
    port, _, _ = relay(http_reply("ok"), binary="relay-fast")
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(b"\x01\x01\x00\x00")  # half a header, then silence
        assert c.recv(100) == b""  # closed without a reply
    assert exchange(port, ask()) == (RESPONSE, b"ok")


def test_silent_upstream_is_err_6(relay):
    port, _, _ = relay(http_reply("ok"), gate=threading.Semaphore(0), binary="relay-fast")
    assert err_code(exchange(port, ask())) == 6


def test_upstream_that_stalls_mid_reply_is_err_6(relay):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        s.listen(1)

        def serve():
            c, _ = s.accept()
            c.recv(65536)
            c.sendall(b"HTTP/1.1 200 OK\r\n")
            c.recv(1)  # hold the connection until the relay closes it
            c.close()

        threading.Thread(target=serve, daemon=True).start()
        port, _, _ = relay(upstream_port=s.getsockname()[1], binary="relay-fast")
        assert err_code(exchange(port, ask())) == 6


def test_upstream_connect_timeout_is_err_3(relay):
    with socket.socket() as s, socket.socket() as filler:
        s.bind(("127.0.0.1", 0))
        s.listen(0)
        filler.connect(s.getsockname())
        port, _, _ = relay(upstream_port=s.getsockname()[1], binary="relay-fast")
        assert err_code(exchange(port, ask())) == 3


@pytest.mark.parametrize("header,rejected", [
    (frame(REQUEST, length=40), False),    # trickle the payload of a valid request
    (b"\x09" + bytes(7), True),            # trickle into the drain after ERR 1
])
def test_trickling_client_is_cut_at_the_total_deadline(relay, header, rejected):
    port, _, _ = relay(http_reply("ok"), binary="relay-fast")

    def trickle(c):  # one byte every 0.3 s, never gives up by itself
        for _ in range(40):
            try:
                c.send(b"x")
            except OSError:
                return
            time.sleep(0.3)

    with socket.create_connection(("127.0.0.1", port), timeout=5) as slow:
        slow.sendall(header)
        if rejected:
            reply = read_all(slow)  # ERR, then the relay half-closes and drains
            assert reply[1] == ERR and reply[9] == 1
        threading.Thread(target=trickle, args=(slow,), daemon=True).start()
        start = time.monotonic()
        assert exchange(port, ask()) == (RESPONSE, b"ok")  # waits its turn
        assert time.monotonic() - start < 4


@pytest.mark.parametrize("args", [
    [],
    ["127.0.0.1:9000", "127.0.0.1:8100"],
    ["127.0.0.1", "127.0.0.1:8100", "m"],
    ["127.0.0.1:9000", "localhost:8100", "m"],
    ["127.0.0.1:9000", "127.0.0.1:8100", "m" * 257],
])
def test_usage_error(args):
    r = subprocess.run([str(BUILD / "relay"), *args], capture_output=True, timeout=5)
    assert r.returncode == 2
    assert b"usage" in r.stderr


def test_port_in_use_is_exit_1():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        s.listen(1)
        r = subprocess.run([str(BUILD / "relay"), f"127.0.0.1:{s.getsockname()[1]}",
                            "127.0.0.1:8100", "m"], capture_output=True, timeout=5)
    assert r.returncode == 1


def test_replays_the_captured_stream(relay):
    port, _, _ = relay(CAPTURED.read_bytes())
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(ask())
        got = frames(read_all(c))
    pieces = [p.decode() for t, f, p in got[:-1] if (t, f) == (RESPONSE, MORE)]
    assert pieces == ["你好", "，", "很高", "興", "認識", "你", "！"]  # no reasoning, no empty one
    assert got[-1] == (RESPONSE, FIN, b"\n[tokens: prompt 32, completion 74, total 106]")


def test_usage_that_does_not_fit_in_the_reply_is_left_out(relay):
    port, _, _ = relay(http_reply("x" * 65530, usage=usage_event(1, 2, 3)))
    assert exchange(port, ask()) == (RESPONSE, b"x" * 65530)


def test_pieces_are_forwarded_while_the_model_is_still_writing(relay):
    release = threading.Event()
    port, _, _ = relay([OK_HEAD + delta(content="first"), release, delta(content="second") + DONE])
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(ask())
        want = frame(RESPONSE, b"first", flags=MORE)   # header and payload may arrive apart
        got = b""
        while len(got) < len(want):
            got += c.recv(len(want) - len(got))
        assert got == want
        release.set()
        assert frames(read_all(c)) == [(RESPONSE, MORE, b"second"), (RESPONSE, FIN, b"")]


@pytest.mark.parametrize("ending,code", [(b"", 4), (b"data: oops\n\n", 4)],
                         ids=["closed", "bad-line"])
def test_upstream_that_fails_mid_stream(relay, ending, code):
    port, _, _ = relay(OK_HEAD + delta(content="part") + ending)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(ask())
        first, (type_, flags, payload) = frames(read_all(c))
    assert first == (RESPONSE, MORE, b"part")
    assert (type_, flags, struct.unpack(">H", payload[:2])[0]) == (ERR, 0, code)


def test_pieces_over_the_frame_limit_are_err_5(relay):
    port, _, _ = relay(http_reply("x" * 65536, "y"))
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(ask())
        got = frames(read_all(c))
    assert got[0] == (RESPONSE, MORE, b"x" * 65536)
    assert got[1][0] == ERR and struct.unpack(">H", got[1][2][:2])[0] == 5


def test_client_that_disconnects_mid_stream(relay, tmp_path):
    release = threading.Event()
    rest = [delta(content="y" * 1000)] * 20 + [DONE]
    log = tmp_path / "log"
    port, _, p = relay([OK_HEAD + delta(content="x"), release, b"".join(rest)], log=log)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(ask())
        assert c.recv(100)
    release.set()
    deadline = time.time() + 5
    while b"result=gone" not in log.read_bytes():
        assert time.time() < deadline, log.read_bytes()
        time.sleep(0.02)
    wait_for_children(p, 0)
    assert p.poll() is None


# --- the chat client against the real relay ---

def run_client(port, line):
    return subprocess.run([str(BUILD / "client"), f"127.0.0.1:{port}"],
                          input=line, capture_output=True, timeout=10)


def test_client_line_in_reply_out(relay):
    port, llama, _ = relay(http_reply("你好！"))
    r = run_client(port, "嗨\n".encode())
    assert (r.returncode, r.stdout, r.stderr) == (0, "你好！\n".encode(), b"")
    body = llama.requests[-1].partition(b"\r\n\r\n")[2]
    assert json.loads(body)["messages"] == [{"role": "user", "content": "嗨"}]


def test_client_prints_the_relay_error(relay):
    port, _, _ = relay(upstream_port=free_port())
    r = run_client(port, b"hi\n")
    assert (r.returncode, r.stdout) == (0, b"")
    assert r.stderr == b"relay error 3: upstream connection failed\n"


def test_client_remembers_the_first_turn(relay):
    port, llama, _ = relay(http_reply("好"))
    r = run_client(port, "我叫小明\n我叫什麼？\n".encode())
    assert (r.returncode, r.stdout, r.stderr) == (0, "好\n好\n".encode(), b"")
    body = llama.requests[-1].partition(b"\r\n\r\n")[2]
    assert [(m["role"], m["content"]) for m in json.loads(body)["messages"]] == \
        [("user", "我叫小明"), ("assistant", "好"), ("user", "我叫什麼？")]


def sent_messages(request):
    body = request.partition(b"\r\n\r\n")[2]
    return [(m["role"], m["content"]) for m in json.loads(body)["messages"]]


def test_usage_line_does_not_reach_the_model(relay):
    port, llama, _ = relay(http_reply("ok", usage=usage_event(1, 2, 3)))
    r = run_client(port, b"one\ntwo\n")
    assert r.stdout == b"ok\n[tokens: prompt 1, completion 2, total 3]\n" * 2
    assert sent_messages(llama.requests[1]) == [("user", "one"), ("assistant", "ok"), ("user", "two")]


def test_client_full_history_drops_the_oldest_turn(relay):
    reply = "x" * 30000
    port, llama, _ = relay(http_reply(reply))
    lines = [c * 10000 for c in "abc"]
    r = run_client(port, "".join(line + "\n" for line in lines).encode())
    assert (r.returncode, r.stdout) == (0, (reply + "\n").encode() * 3)
    assert r.stderr == b"history full: dropped the oldest turns\n"
    assert sent_messages(llama.requests[2]) == \
        [("user", lines[1]), ("assistant", reply), ("user", lines[2])]


# --- one child per connection (ADR 0007) ---

def wait_for_requests(llama, n):
    deadline = time.time() + 5
    while len(llama.requests) < n:
        assert time.time() < deadline
        time.sleep(0.01)


def test_a_slow_reply_does_not_block_the_next_client(relay):
    gate = threading.Semaphore(0)
    port, llama, _ = relay(http_reply("ok"), gate=gate)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as first:
        first.sendall(ask(b"first"))
        wait_for_requests(llama, 1)
        with socket.create_connection(("127.0.0.1", port), timeout=5) as second:
            second.sendall(ask(b"second"))
            wait_for_requests(llama, 2)  # it reaches the model while the first one waits
            gate.release(2)
            assert b"ok" in read_all(second)
        assert b"ok" in read_all(first)


def test_a_child_does_not_hold_the_listening_socket(relay):
    gate = threading.Semaphore(0)
    port, llama, p = relay(http_reply("ok"), gate=gate)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
        c.sendall(ask())
        wait_for_requests(llama, 1)
        p.kill()  # only the parent; its child is still waiting for the model
        p.wait()
        with pytest.raises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", port), timeout=5)
        gate.release()
        assert b"ok" in read_all(c)


@pytest.mark.skipif(os.geteuid() == 0, reason="root ignores RLIMIT_NPROC")
def test_a_failed_fork_closes_the_connection_and_the_relay_stays(relay):
    no_fork = lambda: resource.setrlimit(resource.RLIMIT_NPROC, (1, 1))
    port, llama, p = relay(http_reply("ok"), preexec_fn=no_fork)
    for _ in range(2):
        with socket.create_connection(("127.0.0.1", port), timeout=5) as c:
            assert c.recv(100) == b""
    assert p.poll() is None and llama.requests == []


def children(p):
    """PIDs of the relay's children, zombies included."""
    return pathlib.Path(f"/proc/{p.pid}/task/{p.pid}/children").read_text().split()


def wait_for_children(p, n):
    deadline = time.time() + 5
    while len(children(p)) != n:
        assert time.time() < deadline, children(p)
        time.sleep(0.02)


def test_no_zombies_after_many_connections(relay):
    port, _, p = relay(http_reply("ok"))
    for _ in range(50):
        assert exchange(port, ask()) == (RESPONSE, b"ok")
    wait_for_children(p, 0)  # without another connection to wake the relay


def test_connections_over_the_child_limit_wait(relay):
    port, _, p = relay(http_reply("ok"))
    wait_for_children(p, 0)  # the readiness probe's child is gone
    silent = [socket.create_connection(("127.0.0.1", port), timeout=5) for _ in range(8)]
    wait_for_children(p, 8)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as ninth:
        ninth.sendall(ask())
        ninth.settimeout(0.5)
        with pytest.raises(TimeoutError):
            ninth.recv(100)
        assert len(children(p)) == 8
        silent.pop().close()  # one child exits, so there is room
        ninth.settimeout(5)
        assert b"ok" in read_all(ninth)
    for c in silent:
        c.close()
    wait_for_children(p, 0)
    assert exchange(port, ask()) == (RESPONSE, b"ok")


def test_clients_that_connect_together_share_the_wait(relay):
    port, llama, _ = relay(http_reply("ok"), delay=1)
    results = []
    threads = [threading.Thread(target=lambda: results.append(exchange(port, ask())))
               for _ in range(5)]
    with socket.create_connection(("127.0.0.1", port), timeout=10):  # and one that stalls
        started = time.time()
        for t in threads:
            t.start()
        for t in threads:
            t.join(10)
        took = time.time() - started
    assert results == [(RESPONSE, b"ok")] * 5
    assert took < 2.5, took  # one reply time, not five


# --- the log on stderr (ADR 0008) ---

def logged(log, pattern):
    """Wait for a log line that matches the whole pattern; return the match."""
    deadline = time.time() + 5
    while True:
        for line in log.read_text().splitlines():
            if m := re.fullmatch(pattern, line):
                return m
        assert time.time() < deadline, log.read_text()
        time.sleep(0.02)


def test_startup_line_names_the_addresses_and_the_model(relay, tmp_path):
    log = tmp_path / "log"
    port, llama, _ = relay(http_reply("ok"), model="my-model", log=log)
    logged(log, f"relay: listening on 127.0.0.1:{port}, upstream 127.0.0.1:{llama.port}, model my-model")


def test_a_request_logs_one_line_without_its_text(relay, tmp_path):
    log = tmp_path / "log"
    port, _, _ = relay(http_reply("secretreply"), delay=1.2, log=log)
    payload = history((1, b"secretone"), (2, b"two"), (1, b"secretthree"))
    assert exchange(port, frame(REQUEST, payload))[0] == RESPONSE
    took = logged(log, rf"relay: turns=3 bytes={len(payload)} result=ok (\d+\.\d)s")[1]
    assert 1.2 <= float(took) < 2.0
    assert "secret" not in log.read_text()


@pytest.mark.parametrize("raw,line", [
    (frame(REQUEST, history((1, b"a"), (2, b"b"))), "turns=2 bytes=13 result=err-1"),
    (frame(REQUEST, b"hi"), "turns=0 bytes=2 result=err-1"),
    (frame(REQUEST, length=65537), "turns=0 bytes=0 result=err-2"),
], ids=["assistant-last", "plain-line", "too-large"])
def test_a_rejected_request_logs_its_code(relay, tmp_path, raw, line):
    log = tmp_path / "log"
    port, _, _ = relay(http_reply("ok"), log=log)
    assert exchange(port, raw)[0] == ERR
    logged(log, rf"relay: {line} \d+\.\ds")


@pytest.mark.parametrize("reply,code", [(None, 3), (b"HTTP/1.1 500 X\r\n\r\n", 4)])
def test_an_upstream_failure_logs_its_code(relay, tmp_path, reply, code):
    log = tmp_path / "log"
    port, _, _ = relay(reply, upstream_port=free_port(), log=log)
    assert err_code(exchange(port, ask())) == code
    logged(log, rf"relay: turns=1 bytes=8 result=err-{code} \d+\.\ds")


def test_a_client_that_leaves_is_logged_as_gone(relay, tmp_path):
    log = tmp_path / "log"
    relay(http_reply("ok"), log=log)  # the readiness probe connects and leaves
    logged(log, r"relay: turns=0 bytes=0 result=gone \d+\.\ds")

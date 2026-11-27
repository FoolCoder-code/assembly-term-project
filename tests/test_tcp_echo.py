import ctypes
import pathlib
import socket
import subprocess
import threading
import time

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
LOCALHOST = 0x7F000001


@pytest.fixture(scope="session", autouse=True)
def built():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)


@pytest.fixture(scope="session")
def lib(built):
    l = ctypes.CDLL(str(BUILD / "libtcp.so"))
    l.tcp_connect.argtypes = [ctypes.c_uint32, ctypes.c_uint16]
    l.tcp_connect.restype = ctypes.c_long
    l.send_all.argtypes = [ctypes.c_long, ctypes.c_char_p, ctypes.c_size_t]
    l.send_all.restype = ctypes.c_long
    l.recv_some.argtypes = [ctypes.c_long, ctypes.c_void_p, ctypes.c_size_t]
    l.recv_some.restype = ctypes.c_long
    l.tcp_close.argtypes = [ctypes.c_long]
    l.tcp_close.restype = ctypes.c_long
    return l


@pytest.fixture
def server():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(1)
    yield s
    s.close()


def port_of(s):
    return s.getsockname()[1]


def closed_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = port_of(s)
    s.close()
    return p


def run_in_thread(fn):
    t = threading.Thread(target=fn, daemon=True)
    t.start()
    return t


# --- the echo executable (black box) ---

def test_echo_binary_roundtrip(server):
    def echo_once():
        c, _ = server.accept()
        c.sendall(c.recv(4096))
        c.close()

    t = run_in_thread(echo_once)
    r = subprocess.run([str(BUILD / "echo"), str(port_of(server))],
                       input=b"hello", capture_output=True, timeout=5)
    t.join(5)
    assert r.returncode == 0
    assert r.stdout == b"hello"


def test_echo_binary_without_port_is_usage_error():
    r = subprocess.run([str(BUILD / "echo")], capture_output=True, timeout=5)
    assert r.returncode == 2


def test_echo_binary_connection_refused():
    r = subprocess.run([str(BUILD / "echo"), str(closed_port())],
                       input=b"x", capture_output=True, timeout=5)
    assert r.returncode == 1


# --- the functions, called from Python through ctypes ---

def test_connect_refused_returns_minus_econnrefused(lib):
    assert lib.tcp_connect(LOCALHOST, closed_port()) == -111


def test_send_all_large_payload_arrives_intact(lib, server):
    payload = bytes(range(256)) * 16384          # 4 MiB
    received = bytearray()

    def drain():
        c, _ = server.accept()
        while chunk := c.recv(65536):
            received.extend(chunk)
        c.close()

    t = run_in_thread(drain)
    fd = lib.tcp_connect(LOCALHOST, port_of(server))
    assert fd >= 0
    assert lib.send_all(fd, payload, len(payload)) == 0
    lib.tcp_close(fd)
    t.join(10)
    assert bytes(received) == payload


def test_recv_some_returns_data_then_zero_on_close(lib, server):
    def serve():
        c, _ = server.accept()
        c.sendall(b"abc")
        c.close()

    t = run_in_thread(serve)
    fd = lib.tcp_connect(LOCALHOST, port_of(server))
    buf = ctypes.create_string_buffer(16)
    n = lib.recv_some(fd, ctypes.addressof(buf), 16)
    assert buf.raw[:n] == b"abc"
    assert lib.recv_some(fd, ctypes.addressof(buf), 16) == 0
    lib.tcp_close(fd)
    t.join(5)


def test_send_to_closed_peer_returns_error_and_does_not_kill_us(lib, server):
    def accept_and_close():
        c, _ = server.accept()
        c.close()

    t = run_in_thread(accept_and_close)
    fd = lib.tcp_connect(LOCALHOST, port_of(server))
    t.join(5)
    chunk = b"x" * 65536
    result = 0
    for _ in range(200):
        result = lib.send_all(fd, chunk, len(chunk))
        if result < 0:
            break
        time.sleep(0.01)
    lib.tcp_close(fd)
    assert result in (-32, -104)                  # -EPIPE or -ECONNRESET; SIGPIPE would have killed pytest

import ctypes
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"


@pytest.fixture(scope="session")
def lib():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)
    l = ctypes.CDLL(str(BUILD / "libterm.so"))
    l.term_sanitize.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p]
    l.term_sanitize.restype = ctypes.c_size_t
    return l


def sanitize(lib, data):
    out = ctypes.create_string_buffer(len(data) + 1)
    n = lib.term_sanitize(data, len(data), out)
    assert n <= len(data) and out.raw[n:] == bytes(len(data) + 1 - n)  # nothing past n
    in_place = ctypes.create_string_buffer(data, len(data) + 1)
    assert lib.term_sanitize(in_place, len(data), in_place) == n
    assert in_place.raw[:n] == out.raw[:n]
    return out.raw[:n]


@pytest.mark.parametrize("text", [
    "", "plain text", "line\nline\ttab", "中文，。！？", "é ñ   Ѐ", "🙂👨‍👩‍👧", "a​b",
])
def test_text_is_unchanged(lib, text):
    assert sanitize(lib, text.encode()) == text.encode()


def test_c0_controls_and_del_are_removed(lib):
    controls = bytes(c for c in range(32) if c not in b"\n\t") + b"\x7f"
    assert sanitize(lib, b"a" + controls + b"b") == b"ab"


def test_an_escape_sequence_is_defused(lib):
    assert sanitize(lib, b"\x1b[2J\x1b]0;title\x07x\r") == b"[2J]0;titlex"


def test_c1_controls_are_removed(lib):
    c1 = "".join(chr(c) for c in range(0x80, 0xA0))
    assert sanitize(lib, f"a{c1}b".encode()) == b"ab"


@pytest.mark.parametrize("data,want", [
    (b"a\x9bb", b"ab"),                      # a bare CSI byte
    (b"\xc0\x9b", b"\xc0"),                  # not a UTF-8 lead byte
    (b"\xe4\x9b", b"\xe4"),                  # a cut-off character
    (b"\xe4\xb8", b"\xe4\xb8"),              # cut off, but no byte in the C1 range
    (b"\xff\x80a\xbf", b"\xffa\xbf"),
])
def test_invalid_utf8_keeps_no_c1_byte(lib, data, want):
    assert sanitize(lib, data) == want

import ctypes
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"

ERR_MALFORMED, ERR_TOO_SMALL = -1, -2


@pytest.fixture(scope="session")
def lib():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)
    l = ctypes.CDLL(str(BUILD / "libjson.so"))
    # long json_escape(const char *src, size_t src_len, char *dst, size_t dst_cap)
    l.json_escape.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
    l.json_escape.restype = ctypes.c_long
    # long json_unescape(const char *src, size_t src_len, char *dst, size_t dst_cap)
    l.json_unescape.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
    l.json_unescape.restype = ctypes.c_long
    return l


def escape(lib, text, capacity=256):
    buf = ctypes.create_string_buffer(capacity)
    rc = lib.json_escape(text, len(text), ctypes.addressof(buf), capacity)
    return rc, buf.raw[:rc] if rc >= 0 else b""


def unescape(lib, text, capacity=256):
    buf = ctypes.create_string_buffer(capacity)
    rc = lib.json_unescape(text, len(text), ctypes.addressof(buf), capacity)
    return rc, buf.raw[:rc] if rc >= 0 else b""


# --- escape ---

def test_escape_plain_text_passes_through(lib):
    assert escape(lib, b"hello world") == (11, b"hello world")


def test_escape_quote_and_backslash(lib):
    assert escape(lib, b'a"b\\c') == (7, b'a\\"b\\\\c')


def test_escape_newline_cr_tab(lib):
    assert escape(lib, b"a\nb\rc\td") == (10, b"a\\nb\\rc\\td")


def test_escape_other_control_chars(lib):
    assert escape(lib, b"\x01\x1f") == (12, b"\\u0001\\u001f")


def test_escape_non_ascii_passes_through(lib):
    # Chinese text in UTF-8. Passes through byte-for-byte.
    assert escape(lib, "你好".encode("utf-8")) == (6, "你好".encode("utf-8"))


def test_escape_buffer_exact_fit(lib):
    assert escape(lib, b"a\\b", 4) == (4, b"a\\\\b")


def test_escape_buffer_too_small_returns_error(lib):
    # needs 6 bytes: a b \\\\ c d
    rc, _ = escape(lib, b"ab\\cd", 4)
    assert rc == ERR_TOO_SMALL


def test_unescape_simple_escapes(lib):
    assert unescape(lib, b'a\\nb\\tc\\rd\\"e\\\\f') == (11, b'a\nb\tc\rd"e\\f')


def test_unescape_unicode_ascii(lib):
    assert unescape(lib, b"\\u0041") == (1, b"A")


def test_unescape_unicode_chinese(lib):
    assert unescape(lib, b"\\u4e2d\\u6587") == (6, "中文".encode("utf-8"))


def test_unescape_surrogate_pair(lib):
    assert unescape(lib, b"\\uD83D\\uDE00") == (4, "😀".encode("utf-8"))


def test_unescape_non_ascii_passes_through(lib):
    assert unescape(lib, "你好".encode("utf-8")) == (6, "你好".encode("utf-8"))


def test_unescape_buffer_exact_fit(lib):
    assert unescape(lib, b"\\u4f60", 3) == (3, "你".encode("utf-8"))


def test_unescape_buffer_too_small_returns_error(lib):
    assert unescape(lib, b"\\u00e9", 1)[0] == ERR_TOO_SMALL


def test_unescape_unknown_escape_is_rejected(lib):
    assert unescape(lib, b"\\q")[0] == ERR_MALFORMED


def test_unescape_truncated_unicode_is_rejected(lib):
    assert unescape(lib, b"\\u12")[0] == ERR_MALFORMED


def test_unescape_high_surrogate_without_pair_is_rejected(lib):
    assert unescape(lib, b"\\uD83D")[0] == ERR_MALFORMED


def test_unescape_orphan_low_surrogate_is_rejected(lib):
    assert unescape(lib, b"\\uDE00")[0] == ERR_MALFORMED


def test_unescape_trailing_backslash_is_rejected(lib):
    assert unescape(lib, b"abc\\")[0] == ERR_MALFORMED


# --- roundtrip ---

@pytest.mark.parametrize("text", [
    b"plain text",
    b'He said "hi"\nand left\ttab',
    "你好".encode("utf-8"),
    b"mixed \x01 control " + "中文".encode("utf-8"),
])
def test_escape_then_unescape_roundtrip(lib, text):
    rc, esc = escape(lib, text)
    assert rc == len(esc)
    rc2, dec = unescape(lib, esc)
    assert rc2 == len(dec)
    assert dec == text

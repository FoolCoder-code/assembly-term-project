import ctypes
import pathlib
import struct
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
USER, ASSISTANT = 1, 2
MALFORMED, FULL = -1, -2
FRAME_MAX = 65536


@pytest.fixture(scope="session")
def lib():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True)
    l = ctypes.CDLL(str(BUILD / "libhistory.so"))
    vp, sz, lo = ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long
    l.history_init.argtypes = [vp, sz]
    l.history_append.argtypes = [vp, sz, sz, lo, ctypes.c_char_p, sz]
    l.history_next.argtypes = [vp, sz, sz, ctypes.POINTER(ctypes.c_uint8),
                               ctypes.POINTER(vp), ctypes.POINTER(sz)]
    l.history_drop_first.argtypes = [vp, sz]
    for fn in (l.history_init, l.history_append, l.history_next, l.history_drop_first):
        fn.restype = lo
    return l


class History:
    def __init__(self, lib, cap=FRAME_MAX):
        self.lib, self.cap = lib, cap
        self.buf = ctypes.create_string_buffer(cap)
        self.len = lib.history_init(self.buf, cap)

    def append(self, role, text):
        rc = self.lib.history_append(self.buf, self.len, self.cap, role, text, len(text))
        if rc >= 0:
            self.len = rc
        return rc

    def bytes(self):
        return self.buf.raw[:self.len]


def turns(lib, payload):
    """Iterate a payload; return (result, turns). result is 0 at a clean end, -1 if malformed."""
    buf = ctypes.create_string_buffer(payload, len(payload))
    role, text, n = ctypes.c_uint8(), ctypes.c_void_p(), ctypes.c_size_t()
    offset, out = 0, []
    while True:
        rc = lib.history_next(buf, len(payload), offset, ctypes.byref(role),
                              ctypes.byref(text), ctypes.byref(n))
        if rc <= 0:
            return rc, out
        assert offset < rc <= len(payload)
        out.append((role.value, ctypes.string_at(text, n.value)))
        offset = rc


def record(role, text, length=None):
    return struct.pack(">BI", role, len(text) if length is None else length) + text


def test_new_history_is_only_the_marker(lib):
    h = History(lib)
    assert h.bytes() == b"\x00"
    assert turns(lib, h.bytes()) == (0, [])


def test_init_without_room_is_full(lib):
    assert lib.history_init(ctypes.create_string_buffer(1), 0) == FULL


def test_appended_turns_use_the_wire_format(lib):
    h = History(lib)
    h.append(USER, "我叫小明".encode())
    h.append(ASSISTANT, b"hi\n\x00there")
    h.append(USER, b"")
    want = [(USER, "我叫小明".encode()), (ASSISTANT, b"hi\n\x00there"), (USER, b"")]
    assert h.bytes() == b"\x00" + b"".join(record(r, t) for r, t in want)
    assert turns(lib, h.bytes()) == (0, want)


def test_append_that_exactly_fills_the_buffer(lib):
    h = History(lib, cap=1 + 5 + 3)
    assert h.append(USER, b"abc") == h.cap


@pytest.mark.parametrize("text", [b"abcd", b"x" * 100])
def test_append_past_capacity_changes_nothing(lib, text):
    h = History(lib, cap=1 + 5 + 3)
    before = h.buf.raw
    assert h.append(USER, text) == FULL
    assert h.buf.raw == before and h.len == 1


def test_append_with_a_huge_length_is_full(lib):
    h = History(lib, cap=64)
    assert lib.history_append(h.buf, h.len, h.cap, USER, b"a", 2**64 - 1) == FULL


@pytest.mark.parametrize("role", [0, 3, 255, 257])
def test_append_rejects_an_unknown_role(lib, role):
    h = History(lib)
    assert h.append(role, b"hi") == MALFORMED
    assert h.bytes() == b"\x00"


@pytest.mark.parametrize("payload", [
    b"",                                        # no marker
    b"hi",                                      # an old-style plain line
    b"\x01" + record(USER, b"hi"),              # wrong marker
    b"\x00\x01",                                # record header cut off
    b"\x00\x01\x00\x00\x00",
    b"\x00" + record(0, b"hi"),
    b"\x00" + record(3, b"hi"),
    b"\x00" + record(USER, b"hi", length=3),    # runs past the payload
    b"\x00" + record(USER, b"hi", length=0xFFFFFFFF),
    b"\x00" + record(USER, b"hi") + b"x",       # junk after a good record
])
def test_malformed_payload(lib, payload):
    assert turns(lib, payload)[0] == MALFORMED


def drop_first(lib, h):
    rc = lib.history_drop_first(h.buf, h.len)
    if rc >= 0:
        h.len = rc
    return rc


def test_drop_first_keeps_the_later_turns(lib):
    h = History(lib)
    for role, text in [(USER, b"a" * 100), (ASSISTANT, b"bb"), (USER, b"ccc")]:
        h.append(role, text)
    assert drop_first(lib, h) == 1 + 7 + 8
    assert h.bytes() == b"\x00" + record(ASSISTANT, b"bb") + record(USER, b"ccc")


def test_drop_first_until_empty(lib):
    h = History(lib)
    h.append(USER, b"hi")
    assert drop_first(lib, h) == 1
    assert h.bytes() == b"\x00"
    assert drop_first(lib, h) == MALFORMED
    assert h.bytes() == b"\x00"

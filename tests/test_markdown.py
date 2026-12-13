import ctypes
import os
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent

B, C, R = b"\x1b[1m", b"\x1b[36m", b"\x1b[0m"    # bold, code color, reset
DOT = "•".encode()


@pytest.fixture(scope="module")
def lib():
    subprocess.run(["make", "-C", str(ROOT), "all"], check=True, capture_output=True)
    l = ctypes.CDLL(str(ROOT / "build" / "libmarkdown.so"))
    # void md_feed(long fd, const char *src, size_t len);  void md_end(long fd)
    l.md_feed.argtypes = [ctypes.c_long, ctypes.c_char_p, ctypes.c_size_t]
    l.md_end.argtypes = [ctypes.c_long]
    return l


class Out:
    def __init__(self, lib):
        self.lib = lib
        self.r, self.w = os.pipe()
        os.set_blocking(self.r, False)

    def read(self):
        data = b""
        try:
            while chunk := os.read(self.r, 65536):
                data += chunk
        except BlockingIOError:
            pass
        return data

    def feed(self, text):
        self.lib.md_feed(self.w, text, len(text))
        return self.read()

    def end(self):
        self.lib.md_end(self.w)
        return self.read()

    def close(self):
        os.close(self.r)
        os.close(self.w)


@pytest.fixture
def out(lib):
    o = Out(lib)
    yield o
    o.end()     # the renderer is global: leave it clean
    o.close()


CASES = [
    (b"plain text", b"plain text"),
    (b"# Title\nbody", B + b"Title" + R + b"\nbody"),
    (b"### Deep **one**\n", B + b"Deep " + B + b"one" + R + B + R + b"\n"),
    (b"#hashtag", b"#hashtag"),
    (b"####### seven", b"####### seven"),
    (b"a **bold** b", b"a " + B + b"bold" + R + b" b"),
    (b"**bold** start", B + b"bold" + R + b" start"),
    (b"run `ls -l` now", b"run " + C + b"ls -l" + R + b" now"),
    (b"`code` first", C + b"code" + R + b" first"),
    (b"- one\n* two\n  - three", DOT + b" one\n" + DOT + b" two\n  " + DOT + b" three"),
    (b"-5 degrees", b"-5 degrees"),
    (b"a - b * c", b"a - b * c"),
    (b"2**10 is big\nnext", b"2**10 is big\nnext"),
    (b"a `lone tick\n**lone", b"a `lone tick\n**lone"),
    (b"**** and ``", b"**** and ``"),
    (b"*not bold*", b"*not bold*"),
    (b"```py\nx = **1**\n# no\n```\n**y**",
     C + b"```py" + R + b"\n" + C + b"x = **1**" + R + b"\n" + C + b"# no" + R + b"\n"
     + C + b"```" + R + b"\n" + B + b"y" + R),
    ("中文 **粗體** 字".encode(), "中文 ".encode() + B + "粗體".encode() + R + " 字".encode()),
]


@pytest.mark.parametrize("text,want", CASES, ids=range(len(CASES)))
def test_render(out, text, want):
    assert out.feed(text) + out.end() == want


@pytest.mark.parametrize("text,want", CASES, ids=range(len(CASES)))
def test_any_split_renders_the_same(out, text, want):
    for cut in range(len(text) + 1):
        assert out.feed(text[:cut]) + out.feed(text[cut:]) + out.end() == want, cut
    assert b"".join(out.feed(text[i:i + 1]) for i in range(len(text))) + out.end() == want


def test_text_streams_until_a_marker_opens(out):
    assert out.feed(b"Hello wor") == b"Hello wor"
    assert out.feed(b"ld **bo") == b"ld "
    assert out.feed(b"ld** ok") == B + b"bold" + R + b" ok"


def test_an_open_code_block_is_reset_at_the_end(out):
    assert out.feed(b"```\ncode") == C + b"```" + R + b"\n" + C + b"code"
    assert out.end() == R
    assert out.feed(b"**b**") == B + b"b" + R       # the next reply starts fresh


def test_a_long_held_span_is_printed_in_full(out):
    text = b"**" + b"x" * 65000
    assert out.feed(text) + out.end() == text

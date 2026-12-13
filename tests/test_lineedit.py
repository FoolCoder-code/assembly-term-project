"""The line editor (ADR 0008), driven through the client on a pseudo-terminal."""
import fcntl
import struct
import subprocess
import termios

import pytest

from ptyrun import Session
from test_client import CLIENT_BIN, FakeRelay, RESPONSE, history, make_frame, one_turn

PROMPT = b">>> "
LEFT, RIGHT, UP, DOWN = b"\x1b[D", b"\x1b[C", b"\x1b[A", b"\x1b[B"
HOME, END, DELETE, BACKSPACE = b"\x1b[H", b"\x1b[F", b"\x1b[3~", b"\x7f"
CTRL_C, CTRL_D = b"\x03", b"\x04"


@pytest.fixture
def chat():
    """chat(n) starts a client at a terminal, with a relay that answers n turns."""
    opened = []

    def start(turns=1, columns=80):
        relay = FakeRelay(*[make_frame(RESPONSE, 0, b"ok")] * turns)
        s = Session([CLIENT_BIN, relay.addr], tty=("stdin", "stdout", "stderr"),
                    env={"NO_COLOR": "1"})
        fcntl.ioctl(s.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, columns, 0, 0))
        opened.append((s, relay))
        s.expect(PROMPT)
        return s, relay

    yield start
    for s, relay in opened:
        s.close()
        relay.close()


def type_line(s, keys):
    s.send(keys + b"\r")
    s.expect(b"ok\n\n" + PROMPT)


@pytest.mark.parametrize("keys,line", [
    (b"hello", "hello"),
    (b"ac" + LEFT + b"b", "abc"),
    (b"abc" + LEFT + LEFT + RIGHT + b"X", "abXc"),
    (b"bc" + HOME + b"a" + END + b"d", "abcd"),
    (b"bc\x01a\x05d", "abcd"),                          # Ctrl-A, Ctrl-E
    (b"b\x1bOHa\x1bOFc", "abc"),                        # other Home and End codes
    (b"b\x1b[1~a\x1b[4~c", "abc"),
    (b"abXc" + LEFT + BACKSPACE, "abc"),
    (b"abXc" + LEFT + b"\x08", "abc"),
    (b"aXbc" + HOME + RIGHT + DELETE, "abc"),
    (BACKSPACE + DELETE + LEFT + b"a" + RIGHT + DELETE, "a"),
    ("中X文".encode() + LEFT + BACKSPACE, "中文"),
    ("中文".encode() + LEFT + "和".encode(), "中和文"),
    ("a🙂b".encode() + LEFT + BACKSPACE, "ab"),
    (b"ab\x1b[5~\x1b[1;5Cc\x1bx\x02d", "abcd"),          # unknown keys do nothing
    (b"a\tb", "a\tb"),                                   # a pasted tab is kept
    (b"abc\x15xy", "xy"),                               # Ctrl-U clears the line
], ids=["plain", "left", "right", "home-end", "ctrl-a-e", "ss3", "vt", "backspace", "ctrl-h",
        "delete", "at-the-ends", "cjk-backspace", "cjk-insert", "emoji", "unknown-keys", "tab", "ctrl-u"])
def test_editing(chat, keys, line):
    s, relay = chat()
    type_line(s, keys)
    assert relay.payload == one_turn(line.encode())


def test_keys_split_across_reads(chat):
    s, relay = chat()
    for byte in b"ac" + LEFT + "中".encode():
        s.send(bytes([byte]))
    type_line(s, b"")
    assert relay.payload == one_turn("a中c".encode())


def test_up_and_down_recall_earlier_lines(chat):
    s, relay = chat(6)
    type_line(s, b"one")
    type_line(s, b"two")
    for keys, sent in [(UP, b"two"), (UP + UP + UP + UP + UP, b"one"),
                       (b"dra" + UP + DOWN, b"dra"), (UP + UP + DOWN + b"!", b"dra!")]:
        type_line(s, keys)
        assert relay.payloads[-1].endswith(sent), (keys, relay.payloads[-1][-20:])


def test_a_long_paste_arrives_complete(chat):
    s, relay = chat()
    line = b"0123456789" * 2000
    type_line(s, line)
    assert relay.payload == one_turn(line)


def test_pasted_lines_are_sent_one_by_one(chat):
    s, relay = chat(2)
    s.send(b"first\nsecond\r\n")
    s.expect(b"ok\n\n")
    s.expect(b"ok\n\n" + PROMPT)
    assert relay.payloads == [one_turn(b"first"),
                              history((1, b"first"), (2, b"ok"), (1, b"second"))]


def test_a_line_over_the_limit_is_refused(chat):
    s, relay = chat()
    s.send(b"x" * 70000 + b"\r")
    s.expect(b"line too long", timeout=30)
    s.expect(PROMPT)
    type_line(s, b"hi")
    assert relay.payloads == [one_turn(b"hi")]


def test_ctrl_c_clears_the_line_then_exits(chat):
    s, relay = chat()
    s.send(b"draft" + CTRL_C)
    s.expect(PROMPT)
    type_line(s, b"hi")
    assert relay.payload == one_turn(b"hi")
    s.send(CTRL_C)
    assert s.proc.wait(5) == 0


def test_ctrl_d_exits_only_on_an_empty_line(chat):
    s, relay = chat()
    type_line(s, b"ab" + CTRL_D)
    assert relay.payload == one_turn(b"ab")
    s.send(CTRL_D)
    assert s.proc.wait(5) == 0


def mode(s):
    return termios.tcgetattr(s.slave)[3] & (termios.ICANON | termios.ECHO | termios.ISIG)


@pytest.mark.parametrize("quit_keys", [b"/bye\r", CTRL_C, CTRL_D], ids=["bye", "ctrl-c", "ctrl-d"])
def test_the_terminal_settings_are_restored(chat, quit_keys):
    s, _ = chat()
    normal = termios.ICANON | termios.ECHO | termios.ISIG
    s.send(b"x")
    s.expect(b"x")
    assert mode(s) == 0                   # raw while a line is typed
    s.send(b"\x7f" + quit_keys)
    assert s.proc.wait(5) == 0
    assert mode(s) == normal


def test_redraw_of_a_wrapped_line(chat):
    """On a 10-column terminal, check the screen a small emulator ends up with."""
    s, relay = chat(columns=10)
    s.send("abcdefgh中文".encode() + HOME + b"0")
    s.expect(b"\x1b[5C")                  # the cursor is back after the "0"
    screen = render(s.seen, 10)
    assert screen[-2:] == [">>> 0abcde", "fgh中文"]
    type_line(s, b"")


def render(data, columns):
    """The rows a terminal would show: printing, CR, LF, and CSI A, C, J."""
    rows, row, col = [[]], 0, 0
    text = data.decode(errors="replace")
    i = 0
    while i < len(text):
        c = text[i]
        if c == "\x1b" and text[i + 1:i + 2] == "[":
            j = i + 2
            while j < len(text) and not text[j].isalpha():
                j += 1
            n = int(text[i + 2:j] or 0)
            if text[j:j + 1] == "A":
                row -= n or 1
            elif text[j:j + 1] == "C":
                col += n or 1
            elif text[j:j + 1] == "J":
                del rows[row][col:]
                del rows[row + 1:]
            i = j + 1
            continue
        if c == "\r":
            col = 0
        elif c == "\n":
            row, col = row + 1, 0
        else:
            width = 2 if ord(c) >= 0x2E80 else 1
            if col + width > columns:
                row, col = row + 1, 0
            while len(rows) <= row:
                rows.append([])
            line = rows[row]
            line.extend(" " * (col - len(line)))
            line[col:col + width] = [c] + [""] * (width - 1)
            col += width
        while len(rows) <= row:
            rows.append([])
        i += 1
    return ["".join(r) for r in rows]

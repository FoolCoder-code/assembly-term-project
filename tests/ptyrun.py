"""Run a program on a pseudo-terminal."""
import os
import select
import subprocess
import termios
import time


def open_pty():
    master, slave = os.openpty()
    attrs = termios.tcgetattr(slave)
    attrs[1] &= ~termios.OPOST  # keep "\n" as written, so tests compare exact bytes
    termios.tcsetattr(slave, termios.TCSANOW, attrs)
    return master, slave


class Session:
    """A process with the named streams on one terminal and the rest on pipes."""

    def __init__(self, argv, tty=("stdin", "stdout"), env=None):
        self.master, self.slave = open_pty()
        streams = {name: self.slave if name in tty else subprocess.PIPE
                   for name in ("stdin", "stdout", "stderr")}
        self.proc = subprocess.Popen([str(a) for a in argv], env=env, **streams)
        self.seen = b""   # everything the terminal got
        self._checked = 0

    def send(self, data):
        while data:  # keep draining, or a long paste and its echo block each other
            readable, writable, _ = select.select([self.master], [self.master], [], 5)
            assert readable or writable, "the program stopped reading"
            if readable:
                self.seen += os.read(self.master, 65536)
            if writable:
                data = data[os.write(self.master, data[:512]):]

    def _read(self, timeout):
        if not select.select([self.master], [], [], timeout)[0]:
            return False
        self.seen += os.read(self.master, 65536)
        return True

    def expect(self, text, timeout=5):
        """Wait until text appears after what the last expect matched."""
        deadline = time.time() + timeout
        while (at := self.seen.find(text, self._checked)) < 0:
            assert time.time() < deadline, (text, self.seen[self._checked:])
            self._read(0.05)
        self._checked = at + len(text)

    def finish(self, stdin=None):
        """Wait for the exit; return (status, terminal bytes, piped stdout, piped stderr)."""
        out, err = self.proc.communicate(stdin, timeout=10)
        while self._read(0):
            pass
        self.close()
        return self.proc.returncode, self.seen, out, err

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()
        for fd in (self.master, self.slave):
            try:
                os.close(fd)
            except OSError:
                pass


def run_tty(argv, stdin=b"", tty=("stdout",), env=None):
    return Session(argv, tty, env).finish(stdin)

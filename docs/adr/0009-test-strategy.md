# 0009: How the project is tested

Status: accepted

## Context

The programs are x86-64 NASM without libc. Assembly has no test framework, and a wrong byte or register is easy to miss by reading.

## Decision

Python and pytest drive every test. `make test` builds everything and runs them.

### Functions: ctypes against a shared object

A module that does not start a program (`tcp`, `frame`, `json`, `http`, `history`, `term`) is also linked into a shared object with `ld -shared`. The test loads it with `ctypes` and calls the function directly.

This works without libc because `ctypes` only needs an ELF shared object with exported symbols and functions that follow the System V calling convention. Python's own process loads the file and makes the call. The assembly code asks the kernel for what it needs with `syscall`, so it has nothing to resolve from a C library. Each exported function is declared `global name:function`, and calls between object files go through the PLT (`call name wrt ..plt`).

The test declares the argument and result types. It should also check what the function must not do, such as writing past the end of a buffer.

### Programs: black box with a fake peer

The client and the relay are tested as processes: start the program, speak to it over a socket or a terminal, and check the bytes, the output and the exit status.

Use a fake peer when the behaviour needs a whole program: command-line arguments, `_start`, processes, signals, timeouts, or the order of network traffic. A fake peer is also the only way to produce a peer that misbehaves: a wrong header, silence, one byte at a time, or a closed connection. The fake relay tests the client, and the fake llama-swap tests the relay. Some tests run the real client against the real relay.

Terminal behaviour needs a real terminal, so those tests run the program on a pseudo-terminal (`tests/ptyrun.py`).

Long time limits are shortened at build time: `relay-fast` is the same source assembled with 1-second timeouts.

### What tests do not cover

No test talks to the real llama-swap or model. A captured reply stands in for it, and a manual run on the home server checks the rest.

## Consequences

- The tests need Python, but the programs do not.
- A crash in a function under `ctypes` kills the whole pytest run, not one test.

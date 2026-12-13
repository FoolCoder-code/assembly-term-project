# 0008: Terminal interface

Status: accepted

## Context

The client printed replies and errors as plain bytes, and the relay printed nothing while it ran. The goal is an app that feels like `ollama run`, written with raw syscalls and no libraries.

## Decision

A stream gets the features below only when it is a terminal. Pipes and files get plain bytes, so scripts and tests see the same output as before. The client checks stdin, stdout and stderr each on its own.

### Screen

```text
Relay at 100.64.0.1:9000
Send a message (/? for help)

>>> What is a syscall?
⠹ thinking
A **system call** is how a program asks the kernel for work.
[tokens: prompt 23, completion 47, total 70]

>>> /bye
```

- The banner and the `>>> ` prompt appear when stdin and stdout are terminals. A blank line follows each reply.
- Commands: `/?` and `/help` list the commands, `/clear` empties the history, `/bye` exits with status 0. Ctrl-D on an empty line also exits. Any other line that starts with `/` is sent as text.
- While the client waits for the reply, a braille spinner and `thinking` show on stdout. They are erased before anything else prints.

### Color

| Text | Style |
|---|---|
| Prompt | bold |
| Usage line, spinner | dim |
| Notices (`history cleared`, dropped turns) | yellow |
| Errors | red |

Color is off for a stream that is not a terminal, and everywhere when `NO_COLOR` is set and not empty.

### Safe output

On a terminal the client removes the control characters in replies and error messages: C0 except newline and tab, DEL, the C1 range, and bytes 0x80 to 0x9F that are not part of a UTF-8 character. The history keeps the reply as received.

### Line editing

Left, Right, Home, End, Backspace and Delete edit the line, also with 2-column characters such as Chinese. Up and Down recall earlier lines. Ctrl-C clears a typed line and exits on an empty one. The terminal is in raw mode only while a line is being typed.

### Markdown

The client renders as the reply arrives: headings and `**bold**` as bold, `` `code` `` and fenced code blocks in color, and `-` or `*` list markers as `•`. A marker without its partner prints as typed.

- Text prints as soon as it arrives. The start of a line waits until it is clear whether it is a heading, a list item or a fence, and an open `**` or `` ` `` waits for its partner until the line or the reply ends.
- A heading loses its `#` marks. Fence lines stay, in the code color. Code is not parsed for other markers.
- Rendering happens only where color is on. A pipe, `NO_COLOR` and the stored history keep the text as the model wrote it.

### Relay log

The relay writes to stderr, one `write` per line:

```text
relay: listening on 0.0.0.0:9000, upstream 127.0.0.1:8100, model my-model
relay: turns=3 bytes=128 result=ok 1.2s
relay: turns=0 bytes=0 result=err-2 0.0s
```

`turns` and `bytes` describe the request, and are 0 when it was refused unread. `result` is `ok`, `err-N` with the code of [ADR 0001](0001-frame-protocol.md), or `gone` when the client left. Message text is never logged.

## Consequences

- The client needs a second input path: the editor for terminals, the plain reader for pipes.
- Terminal behaviour is tested through a pseudo-terminal.

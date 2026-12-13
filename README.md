# assembly-term-project

English | [繁體中文](README.zh-TW.md)

A school term project: a terminal chat client and a relay, both written in x86-64 NASM with raw Linux syscalls and no libc. The client sends each line to the relay. The relay asks an OpenAI-compatible endpoint for a reply and sends it back.

## Requirements

Linux on x86-64, with `nasm`, `ld` (binutils) and `make`. The tests also need Python 3.

## Build and test

```bash
make
```

Set up Python once for the tests:

```bash
python -m venv .venv
```

```bash
.venv/bin/pip install -r requirements.txt
```

```bash
make test
```

## Run the relay

```bash
build/relay 0.0.0.0:9000 127.0.0.1:8100 your-model-name
```

| Argument | Meaning |
|---|---|
| `0.0.0.0:9000` | Address and port the relay listens on |
| `127.0.0.1:8100` | Address and port of the OpenAI-compatible endpoint |
| `your-model-name` | Model name sent to the endpoint, at most 256 bytes |

The endpoint can be any server that answers `POST /v1/chat/completions` with a streamed reply over plain HTTP, without an API key. There is no TLS, so a hosted service that requires HTTPS does not work directly. Only llama-swap has been tested.

Addresses are IPv4 numbers. There is no name lookup. The relay exits with status 2 for bad arguments and 1 when it cannot listen. It logs one line per request to stderr, without the message text.

The relay has no authentication and no encryption. Listen only on a network you trust, such as your Tailscale network.

### On the home server

Run the relay on the machine that runs the endpoint. To update it, pull, build, stop the old relay and start it again:

```bash
git pull
```

```bash
make
```

```bash
build/relay 0.0.0.0:9000 127.0.0.1:8100 your-model-name
```

## Run the client

```bash
build/client 127.0.0.1:9000
```

Replace `127.0.0.1` with the relay's IPv4 address, for example its Tailscale address.

| Argument | Meaning |
|---|---|
| `IP:PORT` | The relay |
| `MAX_TOKENS` | Optional, 1 to 1000000. Trim the history to about this many tokens. There is no tokenizer: 3 bytes of history count as one token. |

Type a line and press Enter. The reply prints while the model writes it, with basic Markdown formatting on a color terminal. The client sends the conversation so far with each line ([ADR 0005](docs/adr/0005-conversation-history.md)). When the history no longer fits in one frame, it drops the oldest turns and says so.

| Command | Effect |
|---|---|
| `/clear` | Forget the conversation |
| `/bye`, or Ctrl-D | Exit |
| `/?`, `/help` | List the commands |

The arrow keys edit the line and recall earlier ones. The client also reads piped input, one line per turn:

```bash
echo "What is a syscall?" | build/client 127.0.0.1:9000
```

## Documentation

- [Architecture](docs/architecture.md)
- [Frame protocol](docs/adr/0001-frame-protocol.md)
- [Client and relay](docs/adr/0002-client-and-relay.md)
- [Relay to the model endpoint](docs/adr/0003-relay-to-llama-swap.md)
- [Conversation history](docs/adr/0005-conversation-history.md)
- [Terminal interface](docs/adr/0008-terminal-interface.md)
- [Contributing](CONTRIBUTING.md)
- [Glossary](GLOSSARY.md)

## Repository layout

| Path | Contents |
|---|---|
| `src/` | NASM source: one file per module, plus `client.asm` and `relay.asm` |
| `tests/` | pytest tests |
| `docs/` | Architecture notes and decision records |
| `build/` | Build output (not committed) |
| `Makefile` | Build entry point |

## AI use disclosure

This project used an AI assistant (Claude Code) for, among other things:

- All documentation editing
- Part of the source code
- All tests

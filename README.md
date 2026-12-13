# assembly-term-project

A school term project: a terminal chat client and a relay, both written in x86-64 NASM with raw Linux syscalls and no libc. The client sends each line to the relay. The relay asks a llama-swap service for a reply and sends it back.

The client keeps the conversation history and sends it with each line ([ADR 0005](docs/adr/0005-conversation-history.md)). When the history no longer fits in one frame, the client drops the oldest turns and says so. Type `/clear` to empty the history, `/?` for the other commands. In a terminal the arrow keys edit the line and recall earlier ones.

The relay logs one line per request to stderr, without the message text.

`client IP:PORT MAX_TOKENS` also trims the history to about MAX_TOKENS tokens. There is no tokenizer, so the client counts 3 bytes of history as one token.

## Documentation

- [Architecture](docs/architecture.md)
- [Frame protocol](docs/adr/0001-frame-protocol.md)
- [Client and relay](docs/adr/0002-client-and-relay.md)
- [Relay to llama-swap](docs/adr/0003-relay-to-llama-swap.md)
- [Glossary](GLOSSARY.md)

## Repository layout

| Path | Contents |
|---|---|
| `src/` | NASM source: one file per module, plus `client.asm` and `relay.asm` |
| `tests/` | pytest tests |
| `docs/` | Architecture notes and decision records |
| `build/` | Build output (not committed) |
| `Makefile` | Build entry point |

# 0002: Client and relay

Status: accepted

## Context

The goal is a terminal chat program written in x86-64 NASM that talks to a llama-swap service on a home server. The project uses raw Linux syscalls and no libc. llama-swap speaks HTTP and is reachable from the client machine through Tailscale.

## Decision

Build two NASM programs that share one transport layer.

- The **client** reads one line from the terminal, sends it to the relay as a frame, and prints the reply.
- The **relay** runs on the home server. It receives frames, calls llama-swap over HTTP on the same machine, and sends the reply back as a frame.
- The client reaches the relay over TCP through Tailscale, by IP address.
- The frame format is defined in [ADR 0001](0001-frame-protocol.md). The relay-to-llama-swap call is defined in [ADR 0003](0003-relay-to-llama-swap.md).

### Where each job lives

| Job | Client | Relay |
|---|---|---|
| Terminal input and output | yes | no |
| Frame send and receive | yes | yes |
| JSON escape and unescape | no | yes |
| HTTP request and response | no | yes |
| Accept connections | no | yes |

### Alternatives considered

- **The client speaks HTTP to llama-swap directly.** This needs no relay, but the custom frame protocol would not be used by the chat path.
- **A Python gateway instead of an assembly relay.** This moves JSON and HTTP parsing out of assembly, which is the part of the project meant to be written in assembly.

## Consequences

- The only network path that leaves a machine is client to relay. Tailscale encrypts it, so the programs need no TLS.
- The hop from relay to llama-swap is plain HTTP on the same machine.
- The relay has no authentication. It must bind only to an address the operator chooses, and Tailscale access rules limit who can reach it.
- The relay serves one connection at a time and keeps no state between requests.
- The client holds the conversation history ([ADR 0005](0005-conversation-history.md)). Sessions, TLS and DNS are out of scope. Streaming ([ADR 0010](0010-streamed-replies.md)) and concurrency ([ADR 0007](0007-relay-process-model.md)) came later.

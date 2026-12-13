# Architecture

English | [繁體中文](architecture.zh-TW.md)

A terminal client talks to a relay through a custom frame protocol. The relay calls an OpenAI-compatible endpoint over HTTP and returns the reply. Both programs are written in x86-64 NASM with raw syscalls.

The decisions behind this design are in [ADR 0001](adr/0001-frame-protocol.md), [ADR 0002](adr/0002-client-and-relay.md), [ADR 0003](adr/0003-relay-to-llama-swap.md), [ADR 0004](adr/0004-relay-timeouts.md), [ADR 0005](adr/0005-conversation-history.md), [ADR 0006](adr/0006-no-history-summary.md), [ADR 0007](adr/0007-relay-process-model.md), [ADR 0008](adr/0008-terminal-interface.md), [ADR 0009](adr/0009-test-strategy.md) and [ADR 0010](adr/0010-streamed-replies.md).

## Components

```mermaid
flowchart LR
    user([User]) --> client[Client]
    client -- "frames over TCP, Tailscale" --> relay[Relay]
    relay -- "HTTP" --> swap[OpenAI-compatible endpoint]
    swap --> model[Model]

    subgraph local [Your machine]
        user
        client
    end
    subgraph server [Home server]
        relay
        swap
        model
    end
```

## One request

```mermaid
sequenceDiagram
    participant U as User
    participant C as Client
    participant R as Relay
    participant L as Endpoint

    U->>C: one line of text
    C->>R: REQUEST frame (history and new line)
    R->>R: JSON-escape, build HTTP request
    R->>L: POST /v1/chat/completions (stream true)
    loop each event of the stream
        L-->>R: data: line with a piece of content
        R-->>C: RESPONSE frame with MORE (or ERR frame)
        C-->>U: print the piece
    end
    L-->>R: data: [DONE]
    R-->>C: last RESPONSE frame (usage line)
    C->>C: store the whole reply
```

If anything fails after the relay accepts the connection, the relay sends an ERR frame. The error codes are listed in ADR 0001.

## Trust boundaries

| Hop | Protocol | Protection |
|---|---|---|
| User to client | Terminal | Local |
| Client to relay | Frames over TCP | Tailscale encrypts the link. The relay has no authentication. |
| Relay to endpoint | Plain HTTP | Unencrypted. Keep it on one machine or a trusted network. |

Every length field that arrives over the network is checked before it is used. The maximum payload is set in ADR 0001.

## Modules

| Module | Used by | Purpose |
|---|---|---|
| tcp | client, relay | Sockets: connect, listen, accept, send all bytes, receive, timeouts, close |
| addr | client, relay | Parse `IP:port` |
| frame | client, relay | Pack and parse headers, read a complete frame |
| history | client, relay | Append and walk the turns of a conversation |
| term | client | Detect a terminal, clean the text printed on it, show the spinner |
| lineedit | client | Edit a line in raw mode and recall earlier ones |
| markdown | client | Render the Markdown of a reply as it arrives |
| json | relay | Escape text, unescape JSON strings to UTF-8 |
| http | relay | Build the request, read the stream line by line, extract each `content` |
| relay | relay | Accept a connection, run one exchange |
| client | client | Chat loop: read a line, send the history, print and store the reply |

## Out of scope

Sessions, TLS and DNS.

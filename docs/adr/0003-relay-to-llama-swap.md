# 0003: Relay to llama-swap

Status: accepted. [ADR 0004](0004-relay-timeouts.md) amends the timeout rule: the upstream timeout is long, not absent. [ADR 0010](0010-streamed-replies.md) replaces the streaming rule.

## Context

The relay must turn a REQUEST frame into a call to llama-swap and turn the answer into a RESPONSE or ERR frame. llama-swap exposes an OpenAI-compatible HTTP API. The relay is written in assembly, so the HTTP and JSON handling must stay as small as possible.

## Decision

The relay makes one plain HTTP call per request.

- **Endpoint:** `POST /v1/chat/completions`.
- **Protocol:** HTTP/1.0 with `Connection: close`. The relay reads the response until the server closes the connection. An HTTP/1.0 reply is never chunked.
- **Streaming:** on ([ADR 0010](0010-streamed-replies.md)). The request body sets `"stream": true` and `stream_options.include_usage`.
- **Headers:** every request sends `Host`, `Content-Type: application/json` and `Content-Length`.
- **Content-Length:** counts UTF-8 bytes, not characters.
- **Body:** each turn of the request becomes one message with its role ([ADR 0005](0005-conversation-history.md)). Each text is JSON-escaped first: `"`, `\`, newlines and other control characters.
- **Status:** the relay accepts only status 200. Any other status becomes ERR code 4.
- **Reply:** the relay finds the reply text in the `content` field of each event and unescapes it, including `\uXXXX` and surrogate pairs, into UTF-8.
- **Usage:** if the stream has a `usage` object, the relay sends a line `[tokens: prompt P, completion C, total T]` in the last frame. It leaves the line out when `usage` is missing or the line does not fit in one frame. A client that stores history must remove the line.
- **Buffers:** one line of the response and the whole reply text have fixed limits. A longer one becomes ERR code 5.
- **Connection failure:** a failed connect to llama-swap becomes ERR code 3.
- **Timeouts:** the relay sets no short receive timeout, because llama-swap may need time to load a model on the first request.

## Consequences

- The relay parses no chunked bodies.
- The model name is a relay setting. The ADR does not fix how the relay receives it.

# 0003: Relay to llama-swap

Status: accepted. [ADR 0004](0004-relay-timeouts.md) amends the timeout rule: the upstream timeout is long, not absent.

## Context

The relay must turn a REQUEST frame into a call to llama-swap and turn the answer into a RESPONSE or ERR frame. llama-swap exposes an OpenAI-compatible HTTP API. The relay is written in assembly, so the HTTP and JSON handling must stay as small as possible.

## Decision

The relay makes one plain HTTP call per request.

- **Endpoint:** `POST /v1/chat/completions`.
- **Protocol:** HTTP/1.0 with `Connection: close`. The relay reads the response until the server closes the connection. This avoids chunked transfer decoding.
- **Streaming:** off. The request body sets `"stream": false`.
- **Headers:** every request sends `Host`, `Content-Type: application/json` and `Content-Length`.
- **Content-Length:** counts UTF-8 bytes, not characters.
- **Body:** each turn of the request becomes one message with its role ([ADR 0005](0005-conversation-history.md)). Each text is JSON-escaped first: `"`, `\`, newlines and other control characters.
- **Status:** the relay accepts only status 200. Any other status becomes ERR code 4.
- **Reply:** the relay finds the reply text in the response `content` field and unescapes it, including `\uXXXX` and surrogate pairs, into UTF-8.
- **Usage:** if the reply has a `usage` object, the relay appends a line `[tokens: prompt P, completion C, total T]` to the reply text. It leaves the line out when `usage` is missing or the line does not fit in one frame. A client that stores history must remove the line.
- **Usage when streaming:** checked on the home server. With `stream_options.include_usage`, the chunk before `[DONE]` has an empty `choices` array and the `usage` object; earlier chunks have `"usage": null` or none.
- **Buffers:** the response buffer has a fixed size. A response that does not fit becomes ERR code 5.
- **Connection failure:** a failed connect to llama-swap becomes ERR code 3.
- **Timeouts:** the relay sets no short receive timeout, because llama-swap may need time to load a model on the first request.

## Consequences

- The relay parses no chunked bodies and no event streams.
- The user waits for the whole reply before anything is printed.
- The model name is a relay setting. The ADR does not fix how the relay receives it.
- Changing to streaming later needs a new decision and a new ADR.

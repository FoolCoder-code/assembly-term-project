# 0010: Streamed replies

Status: accepted. It replaces the "streaming off" rule of [ADR 0003](0003-relay-to-llama-swap.md).

## Context

The user saw nothing until the whole reply was ready. llama-swap can send the reply in pieces.

A capture from the home server, `tests/fixtures/llama_stream.http`, shows the format of a request made with HTTP/1.0, `"stream": true` and `stream_options.include_usage`:

- The response is HTTP/1.0 with `Content-Type: text/event-stream`, no `Content-Length` and **no chunked encoding**. It ends when the server closes.
- Comment lines that start with `:` (`: keep-alive`) come before and between events.
- Each event is one `data:` line with a JSON object.
- The first delta has a role and an empty `content`. A thinking model then sends many `reasoning_content` deltas before the first `content` delta.
- The finish event has an empty `delta` and `"usage": null`. The next event has an empty `choices` array and the `usage` object.
- The last line is `data: [DONE]`.

## Decision

- **Parsing:** the relay reads the stream line by line. There is no chunked decoder, because an HTTP/1.0 reply is never chunked.
- **Reasoning:** `reasoning_content` is not forwarded. The client's spinner covers that time.
- **Frames:** each non-empty `content` delta becomes one RESPONSE frame with `MORE`. The stream ends with one RESPONSE frame without `MORE` and with `FIN`. Its payload is the usage line, or empty. `MORE` keeps the meaning it has in [ADR 0001](0001-frame-protocol.md): the receiver joins the payloads.
- **Size:** all pieces together are at most 65536 bytes. A longer reply is ERR 5.
- **Errors mid-stream:** the relay sends an ERR frame and closes. A stream that ends without `[DONE]` or does not parse is ERR 4, and silence past the time limit is ERR 6.
- **The client** prints each piece as it arrives. After an ERR frame it ends the line, prints the error, does not store the turn and reads the next line, as [ADR 0005](0005-conversation-history.md) says.

## Consequences

- An old client prints only the first piece from a streaming relay. A new client also works with an old relay. Update the clients first and restart the relay last.
- The relay holds one line of the response at a time, not the whole response. The 1 MiB buffer now limits the length of a line.
- A UTF-8 character can be split between two frames in general, so the client holds back an unfinished one before it prints.

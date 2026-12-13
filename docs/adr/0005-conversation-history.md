# 0005: Conversation history

Status: accepted.

## Context

A follow-up question works only if the model sees the earlier turns. The relay sends the whole history to llama-swap on every turn, whichever side stores it, so the choice does not change model speed.

Three facts constrain it:

- The relay serves one connection at a time. [ADR 0004](0004-relay-timeouts.md) cuts off a client after 10 s of silence or 30 s in total.
- A frame payload is at most 65536 bytes.
- Fork per client is not built yet. Forked processes do not share memory.

## Options

| | A: client holds history | B: relay, per connection | C: relay, by session id |
|---|---|---|---|
| Connections | One per turn, as now | One per chat, many turns | One per turn |
| REQUEST payload | New record format | One line, roles implied | Session id and one line |
| History limit | One frame (65536 bytes) | Relay buffer size | Relay buffer size |
| Without fork | Works | **An open chat locks out every other client** | Works |
| With fork | Works unchanged | Works, one history per child | **Breaks**: needs shared memory or a file |
| Timeouts (ADR 0004) | Unchanged | Needs an idle limit, and a new deadline per request | Unchanged |
| History is lost when | the client exits | the connection closes or the relay restarts | the relay restarts |
| Client work | Store turns, build records, strip the usage line | Loop on one connection | Keep and send an id |

## Decision

**A: the client holds the history.** It is the only option that does not depend on fork and does not undo the relay's time limits.

### REQUEST payload

```text
0x00, then one record per turn:
  role    1 byte    1 = user, 2 = assistant
  length  4 bytes   big-endian
  text    length bytes of UTF-8
```

- The last record is a user record. It is the new line.
- The leading `0x00` separates this format from the old one. A typed line never starts with it, so the relay rejects an old-style request with ERR 1.
- A wrong marker, an unknown role, a length that runs past the payload, or a last record that is not a user turn is ERR 1.
- Role 3 is reserved for a system prompt. There is none yet.
- RESPONSE stays plain text.

### The client

- It reads the line first, then connects, so ADR 0004 holds.
- Before it stores a reply, it removes the usage line: a final line that starts with `[tokens: ` and ends with `]`.
- After an ERR frame or a network error it prints the message, does not store the turn, and reads the next line.
- End of input exits with status 0.

### A full history

The client drops the oldest user and assistant pair until the request fits in one frame, and says so. A single line that does not fit is refused. Joining frames with `MORE` is not used.

The client takes an optional token budget as its second argument and drops pairs in the same way when the history is over it. It estimates 3 bytes as one token. It does not use the reported `usage`: that counts reasoning tokens, which are not stored, and it arrives only after a request. A new line that is over the budget on its own is still sent.

## Consequences

- The relay keeps no state, so fork per client needs no change for history.
- The history disappears when the client exits.
- Most of the client changes. The `flags` demo can no longer chat with the relay with a plain payload.
- One frame limits the whole history to about 65536 bytes, including the new line.
- The relay's buffers must cover the worst case of many small records.

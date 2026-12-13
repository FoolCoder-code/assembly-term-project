# 0004: Relay timeouts

Status: accepted

## Context

The relay serves one connection at a time. A client that connects and stays silent, sends a few bytes at a time, or stops reading blocks every other client. A stalled upstream does the same. The upstream also needs time: llama-swap loads a model on the first request (about 23 s measured on the home server, 2 s once loaded), and a non-streamed reply sends no bytes until generation ends.

## Decision

Use socket timeouts (`SO_RCVTIMEO`, `SO_SNDTIMEO`) for every stage, and one total deadline for reading the client's request. The values are constants in the source.

| Stage | Limit | On expiry |
|---|---|---|
| Client header, each `recv` | 10 s | Close without a reply |
| Client payload, each `recv` | 10 s | Close without a reply |
| All reads from the client (header, payload, drain after a rejected request) | 30 s in total from accept | Close |
| Upstream connect | 5 s | ERR 3 |
| Upstream send, each `send` | 10 s | ERR 6 |
| Upstream reply, each `recv` | 300 s | ERR 6 |
| Client send, each `send` | 10 s | Close |

ERR code 6 is new and means "upstream timed out".

The total deadline uses `CLOCK_MONOTONIC` and is checked after each `recv`, in `tcp.asm`. A client that goes silent just before the deadline is cut at the next `recv` timeout, so reading from one client takes at most 40 s.

A timeout must be distinguishable from a closed connection: a timed-out `recv` or `send` returns `-EAGAIN`, a timed-out connect returns `-EINPROGRESS`, and a passed deadline returns `-ETIMEDOUT`.

### Alternatives considered

- **`poll` before each `recv`.** It gives an exact deadline with one mechanism, but every read needs the remaining time computed and one more syscall. The extra precision does not matter here.
- **Socket timeouts only.** A client that sends one byte every few seconds resets the timer each time and never expires.
- **`alarm` and a `SIGALRM` handler.** It needs signal setup, and `recv_some` retries on `EINTR`.

## Consequences

- One stalled client holds the relay for at most 40 s while the relay reads from it. Upstream and send time come on top.
- The client limits assume one exchange per connection (ADR 0001). If #31 keeps a connection open between turns, it must set a separate idle limit.
- A reply that takes longer than 300 s to generate, cold load included, fails.
- The client must read the user's line **before** it connects. A client that connects first and waits for typing is closed after 10 s.
- This amends the "no short receive timeout" point of ADR 0003: the upstream timeout is long, not absent.

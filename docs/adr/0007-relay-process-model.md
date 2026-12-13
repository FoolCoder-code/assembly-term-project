# 0007: One relay child per connection

Status: accepted

## Context

The relay served one connection at a time, so one slow reply made every other client wait. [ADR 0001](0001-frame-protocol.md) recorded that concurrency needs a new decision.

## Decision

The relay calls `fork` after each `accept`. The child closes the listening socket, serves the one connection, and exits. The parent closes its copy of the connected socket and accepts again. If `fork` fails, the parent closes the connection and keeps running.

### Reaping

The parent collects finished children with `wait4` and `WNOHANG` before each `accept`. The listening socket has a 1-second receive timeout, so `accept` returns even when no client arrives and a finished child stays a zombie for about 1 second at most.

`SA_NOCLDWAIT` or an ignored `SIGCHLD` would reap without code, but then the parent cannot count its children. A `SIGCHLD` handler would avoid the wake-up each second, but it needs a signal restorer and shares the count with the main loop.

### Limit

At most **8** children are alive. At the limit the parent waits for one to exit before it accepts again, so new connections wait in the listen backlog. There is no new ERR code: a waiting client sees a slower reply.

### llama-swap

llama-swap forwards parallel requests to the model server. It has a per-model `concurrencyLimit`, 10 by default according to [the change that added it](https://github.com/mostlygeek/llama-swap/pull/123), and answers 429 above it. The relay's limit stays below that. How many requests the model server computes at once depends on its own settings; the rest queue there.

## Consequences

- A slow or stalled client holds one child, not the whole relay.
- The time limits of [ADR 0004](0004-relay-timeouts.md) apply to each child on its own.
- Children share no memory. The relay keeps no state between requests, so nothing is needed.
- An idle relay wakes once per second.

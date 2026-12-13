# 0001: Frame protocol

Status: accepted

## Context

The client and the relay exchange messages over one TCP connection. TCP is a byte stream, so each side needs a way to find where a message starts and ends. The protocol must also let us experiment with flag bits, and it must be small enough to parse in assembly.

## Decision

Every message is a **frame**: an 8-byte header followed by a payload.

### Header

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 1 | version | Always `1`. |
| 1 | 1 | type | See Types. |
| 2 | 1 | flags | See Flags. |
| 3 | 1 | reserved | Always `0`. |
| 4 | 4 | length | Payload size in bytes, **big-endian** (network order). |

The payload follows the header directly. A frame with `length` 0 has no payload.

On x86-64 the length is stored in network order, so the code converts it with `bswap` after reading and before writing.

### Types

| Value | Name | Direction | Payload |
|---|---|---|---|
| 1 | REQUEST | client to relay | Conversation records, see [ADR 0005](0005-conversation-history.md) |
| 2 | RESPONSE | relay to client | UTF-8 text of the reply |
| 3 | ERR | relay to client | 2-byte big-endian error code, then UTF-8 message |

Value 0 and values above 3 are invalid.

### Flags

| Bit | Mask | Name | Meaning |
|---|---|---|---|
| 0 | `0x01` | ACK | The frame acknowledges a previous frame. |
| 1 | `0x02` | MORE | The payload continues in the next frame of the same type. The receiver joins the payloads. |
| 2 | `0x04` | FIN | The sender closes the connection after this frame. |
| 3 | `0x08` | PING | The frame only tests the connection. The payload is ignored. |
| 4 to 7 | | reserved | Always `0`. |

The chat client sends flags `0`. The flags CLI sets any combination of the defined bits.

### Limits

- The maximum payload is **65536 bytes**.
- A receiver reads and checks the header first. If `length` is above the maximum, it rejects the frame **before it reads the payload** or touches any buffer.
- A receiver rejects a frame with a wrong version, an invalid type, a non-zero reserved byte, or a reserved flag bit set.

### Errors

A receiver that rejects a frame sends an ERR frame and closes the connection.

| Code | Meaning |
|---|---|
| 1 | Malformed header or request ([ADR 0005](0005-conversation-history.md)) |
| 2 | Payload too large |
| 3 | Upstream connection failed |
| 4 | Upstream returned a status other than 200 |
| 5 | Upstream response too large |
| 6 | Upstream timed out (see [ADR 0004](0004-relay-timeouts.md)) |

### Exchange

The client opens a connection, sends one REQUEST, and reads the reply: RESPONSE frames joined by MORE, the last one without it, or an ERR at any point ([ADR 0010](0010-streamed-replies.md)). The relay then closes the connection. The relay serves several connections at once ([ADR 0007](0007-relay-process-model.md)).

## Consequences

- A fixed 8-byte header keeps parsing to a few loads and compares.
- The size limit bounds every buffer in the relay and the client.
- Multi-turn state lives in the client ([ADR 0005](0005-conversation-history.md)).
- The reply uses MORE to arrive in pieces. A request is always one frame.

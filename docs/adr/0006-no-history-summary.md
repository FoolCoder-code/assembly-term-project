# 0006: No automatic summary of dropped turns

Status: accepted

## Context

When the history is over a limit, the client drops the oldest user and assistant pair ([ADR 0005](0005-conversation-history.md)). A model-written summary could replace the dropped turns.

## Cost

- One extra request for each trim, on a relay that answers one client at a time. A warm reply takes up to a few seconds and a cold model more than 20 s.
- Once the history is full, most new turns trigger a trim, so most turns would pay that cost.
- The client would need a second request type or a fixed prompt, a system record that the trim never drops (role 3 is reserved and unused), and error handling for a summary that fails.
- A summary can be wrong, and the user cannot see that it is.

## Decision

Do not build it. A frame holds 65536 bytes, about 20 000 tokens, which is enough for the chats this project is for. `/clear` starts over.

## Consequences

- The model forgets the oldest turns. The client says when it drops them.
- Reopen this only with a concrete chat that the limit breaks.

# Glossary

**client**
The terminal program that reads lines from the user and sends each one, with the history, to the relay.

**relay**
The server program on the home server. It receives frames from the client, calls the upstream over HTTP, and sends the reply back as a frame.

**upstream**
The OpenAI-compatible HTTP endpoint the relay calls, for example llama-swap.

**frame**
One message on the wire: an 8-byte header followed by a payload. See ADR 0001.

**header**
The first 8 bytes of a frame: version, type, flags, a reserved byte, and the payload length.

**payload**
The bytes after the header. Its size is the header's length field.

**type**
The header field that says what the frame is: REQUEST, RESPONSE, or ERR.

**flag**
One bit in the header's flags byte: ACK, MORE, FIN, or PING.

**turn**
One message of the conversation, with its role: what the user typed, or what the model answered.

**history**
The earlier turns that the client keeps and sends with each new line. See ADR 0005.

# HTTP and WebSocket protocol

This page explains the bytes and checks used by the implementation. It is a guide to **this code's behavior**, including places where it implements only a subset of HTTP and WebSocket.

## One TCP connection, two phases

A WebSocket connection begins as a TCP connection carrying HTTP/1.1. The client sends a `GET /ws` request with upgrade headers. The server replies with status `101 Switching Protocols`. From the byte immediately after the response's final `\r\n\r\n`, both sides exchange WebSocket frames instead of HTTP messages.

There is no second TCP connection for the WebSocket phase. The server keeps the upgraded socket in its poll loop; the optional terminal client passes its socket to `chat`.

## HTTP request reading

The server buffers incoming bytes until it sees the exact four-byte sequence `\r\n\r\n`. The 8,192-byte limit includes this terminator. It does not read or parse an HTTP body. If bytes of the first WebSocket frame arrive with the upgrade request, the server keeps them for frame parsing. The optional terminal client uses `readHeaders`, which reads one byte at a time through the response terminator.

The request parser requires a request line with exactly three space-separated fields:

```text
GET <path> HTTP/1.1
```

The method and version must match exactly. The path must begin with `/`. Header names are compared without regard to ASCII case. For a header value, surrounding spaces and tabs are trimmed. The parser uses the **first** matching header if a name appears more than once. `Connection` and `Upgrade` values are split on commas and checked for the required tokens without regard to ASCII case.

The parser is intentionally small: it does not validate every HTTP/1.1 rule, require `Host`, combine duplicate fields, decode chunked bodies, or support other methods. Malformed unrelated header lines without a colon are skipped by header lookup.

## Routes and HTTP responses

| Request | Response | Socket afterward |
| --- | --- | --- |
| Valid `GET /` without upgrade | `200 OK` with the HTML chat page. | Closed. |
| Valid `GET /style.css` without upgrade | `200 OK` with the stylesheet. | Closed. |
| Valid `GET /ws` without upgrade | `426 Upgrade Required` with a short text body. | Closed. |
| Valid `GET /ws` with correct upgrade fields | `101 Switching Protocols` with WebSocket headers. | Reused for frames. |
| Valid `GET` for another exact path | `404 Not Found` with a short text body. | Closed. |
| Invalid request line, headers, or upgrade | `400 Bad Request` when a response can be written. | Closed. |
| Browser upgrade from another origin | `403 Forbidden`. | Closed. |
| Request headers over 8,192 bytes | `431 Request Header Fields Too Large`. | Closed. |

Ordinary HTTP responses include `Content-Type`, `Content-Length`, and `Connection: close`. The page response uses `text/html; charset=utf-8`; error responses use plain text. The `101` response has upgrade headers instead of a body. There is no HTTP keep-alive path.

## Upgrade request and response

The included client sends a request with this shape, where `<port>` and `<key>` are filled in at runtime:

```http
GET /ws HTTP/1.1
Host: 127.0.0.1:<port>
Upgrade: websocket
Connection: Upgrade
Sec-WebSocket-Version: 13
Sec-WebSocket-Key: <key>

```

The actual wire representation uses `\r\n` after every line, including the empty line at the end. The key is the Base64 encoding of 16 securely generated random bytes. The server checks that:

1. `Upgrade` includes the `websocket` token.
2. `Connection` includes the `Upgrade` token.
3. `Sec-WebSocket-Version` is exactly `13`.
4. `Sec-WebSocket-Key` is valid standard Base64 and decodes to exactly 16 bytes.

The server then sends:

```http
HTTP/1.1 101 Switching Protocols
Upgrade: websocket
Connection: Upgrade
Sec-WebSocket-Accept: <accept>

```

`Sec-WebSocket-Accept` is calculated from the **text** of the client's key, not the decoded 16 bytes:

```text
accept = Base64(SHA1(key_text + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
```

For the common test key `dGhlIHNhbXBsZSBub25jZQ==`, the expected result is `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`. A unit test checks this exact result.

The included client checks the exact expected `101` status line, compares the returned accept value with the value it calculated, and checks that `Upgrade` equals `websocket` without regard to case. It does not check every possible response header, such as `Connection`, and it does not negotiate extensions or subprotocols.

Browsers supply an `Origin` header. The server accepts `http://127.0.0.1:<port>` or `http://localhost:<port>` for the listening port and rejects other origins. The included terminal client sends no `Origin` header.

## Frame layout

After upgrade, a frame begins with at least two bytes:

```text
byte 0: FIN (1 bit) | RSV1..3 (3 bits) | opcode (4 bits)
byte 1: MASK (1 bit) | payload length marker (7 bits)
then:   optional extended payload length
then:   optional 4-byte masking key
then:   payload bytes
```

| Length marker | Additional bytes | Meaning |
| ---: | ---: | --- |
| `0` to `125` | 0 | Marker is the payload length. |
| `126` | 2 | Unsigned 16-bit length in network byte order. |
| `127` | 8 | Unsigned 64-bit length in network byte order; top bit must be zero. |

The reader rejects non-minimal extended lengths: a 16-bit form for a value below `126`, or a 64-bit form for a value below `65,536`. It also rejects nonzero RSV bits because this program negotiates no extensions.

WebSocket clients must mask frames they send; servers must not. The server's frame reader therefore requires `MASK = 1`, and the client's reader requires `MASK = 0`. The client generates a fresh four-byte masking key for each outgoing frame. For payload byte `i`, the wire byte is:

```text
wire[i] = original[i] XOR mask[i mod 4]
```

The receiver applies the same XOR operation to recover the original byte. The sender masks payload in 4,096-byte chunks. An unmasked server frame is written without an extra payload copy.

For example, a client sending the two ASCII bytes `Hi` in one final text frame could use masking key `01 02 03 04` (hex). `H` is `48` hex and `i` is `69` hex, so the masked payload is `49 6b`. The complete frame would be:

```text
81 82 01 02 03 04 49 6b
│  │  └─────────┘ └───┘
│  │    mask key   masked payload
│  └─ MASK=1, payload length=2
└──── FIN=1, opcode=1 (text)
```

For the same `Hi` message sent by the server, no mask is present: `81 02 48 69`. These are illustrative bytes; the real client generates a random mask key for each frame.

The terminal client's `readFrame` takes a caller-provided 65,536-byte payload buffer. The server's `parseFrame` works on each connection's input buffer and permits at most 4,096 payload bytes. Both reject oversized advertised lengths before reading the payload. `parseFrame` returns `null` until a complete frame has arrived, allowing the server to keep handling other sockets.

## Supported opcodes

| Opcode | Meaning | Current behavior |
| ---: | --- | --- |
| `0x0` | Continuation | Append to an in-progress text message. Invalid without one. |
| `0x1` | Text | Start a text message; relay it when final and valid. |
| `0x2` | Binary | Send close status `1003` and close that connection. |
| `0x8` | Close | Reply with a close frame and close that connection. |
| `0x9` | Ping | Send a pong with the same payload. |
| `0xA` | Pong | Accept and ignore. |
| Other | Reserved or unsupported | Send close status `1002` and close that connection. |

Control frames (`0x8`, `0x9`, `0xA`) must be final and carry at most 125 payload bytes. The frame reader rejects a control frame that breaks either rule. It also rejects a frame whose mask bit does not match the sender's role.

### Fragmented text

An incoming text message may be sent as a text frame with `FIN = 0`, followed by one or more continuation frames. The final continuation has `FIN = 1`. The server appends payload bytes until that final frame, then validates the assembled bytes as UTF-8 and relays the message. A control frame may occur between fragments and is handled immediately.

The server's accumulated message cannot exceed 4,096 bytes; the optional terminal client accepts incoming messages up to 65,536 bytes. A second text start while a fragmented message is open, or a continuation without an open message, is a protocol error. Outgoing messages are sent as single final text frames.

### Chat payload

Each text message contains a display name, one newline byte, and message text: `name\nmessage`. Both parts must be nonempty UTF-8. Names can be at most 48 bytes and cannot contain ASCII controls; text can be at most 4,000 bytes. The complete payload can be at most 4,096 bytes. The server relays the same payload to all connected clients, including its sender, and stores no history.

### Ping and pong

On a ping, the receiver sends a pong containing exactly the received payload. The program does not send scheduled pings of its own. A received pong is ignored. Ping and pong are not printed as chat messages.

### Closing

`/quit` in the terminal client sends a close frame containing the two-byte status code `1000`. Closing a browser tab also closes its WebSocket. A received close frame is answered with a close frame carrying the same payload, then that connection ends. A one-byte close payload is rejected as malformed. The current implementation does not otherwise validate close status codes or reason text.

For errors, the chat loop uses these close codes when it can write a frame:

| Code | Sent for |
| ---: | --- |
| `1002` | A WebSocket protocol error, such as invalid masking, reserved bits, illegal continuation, or unsupported opcode. |
| `1003` | An incoming binary message. |
| `1007` | A completed text message with invalid UTF-8 or invalid chat payload. |
| `1009` | A frame or reassembled message above the size limit. |

A socket that disappears before a complete frame is removed from the server's client list. The terminal client reports an `EndOfStream` error if it is waiting inside `readFrame`.

## Protocol boundaries

This code implements the parts needed for local text chat. It does not support WebSocket extensions, compression, subprotocols, binary messages, a generic URL client, arbitrary HTTP methods, or a complete HTTP/1.1 parser. Origin checking applies to browser upgrades that supply an `Origin` header; it is not user authentication. For operational consequences, see [scope and limits](usage.md#scope-and-limits).

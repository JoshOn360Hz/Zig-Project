# Architecture and code tour

The project builds one executable from four modules: `http`, `socket`, `websocket`, and `server`. `build.zig` connects their imports, and the browser page and stylesheet are embedded in the server module at compile time.

```mermaid
sequenceDiagram
    participant A as Browser A
    participant S as Zig server
    participant B as Browser B
    A->>S: GET /ws, WebSocket upgrade
    S-->>A: 101 Switching Protocols
    B->>S: GET /ws, WebSocket upgrade
    S-->>B: 101 Switching Protocols
    A->>S: masked text frame: name + newline + message
    S->>A: unmasked text frame (broadcast includes sender)
    S->>B: unmasked text frame (broadcast to other clients)
```

The browser first requests `/` for the HTML page. Its JavaScript opens `/ws` on the same host and sends text using the room's `name\nmessage` format. The server sends each accepted message to every upgraded connection, including the sender. Messages remain only in the browser tab's DOM; the server has no storage.

## File responsibilities

| File | Responsibility |
| --- | --- |
| `build.zig` | Registers named Zig modules and creates executable, run, and test steps. |
| `src/main.zig` | Parses `serve` or `connect` arguments and implements the optional terminal client. |
| `src/server.zig` | Serves HTTP, upgrades WebSockets, manages clients, validates chat messages, and broadcasts them. |
| `src/http.zig` | Parses HTTP upgrade requests and computes `Sec-WebSocket-Accept`. |
| `src/websocket.zig` | Parses incremental frames and writes masked or unmasked frames. |
| `src/socket.zig` | Provides loopback TCP, read/write, `poll`, and terminal I/O wrappers over libc. |
| `src/web/index.html` | Contains the chat page and browser WebSocket client. |
| `src/web/style.css` | Provides the dark purple visual design and responsive layouts. |

## Server event loop

`server.serve` binds a TCP listener to `127.0.0.1` and calls `poll` on the listener and active client sockets. It supports up to 32 clients. Each `Client` has an 8,192-byte input buffer, a buffer for assembling chat messages, and state for the HTTP upgrade and fragmented WebSocket messages. `readClient` appends available bytes to the input buffer. If an HTTP header block or WebSocket frame is incomplete, it remains buffered for the next poll iteration; other ready sockets can still be processed.

After the header terminator (`\r\n\r\n`) arrives, `processHttp` routes `/` and `/style.css` to the embedded assets, and handles `/ws` as a WebSocket upgrade. Other paths receive `404`. `http.parseRequest` validates the request line and upgrade headers. If an `Origin` header is present, `allowedOrigin` restricts it to the local page on the selected port. On a successful upgrade, `processHttp` consumes the HTTP headers but leaves any following bytes in the buffer for frame parsing.

For upgraded connections, `processFrames` calls `websocket.parseFrame`. An incomplete frame remains buffered; text fragments are copied into the client's message buffer until the final fragment arrives. The server then validates UTF-8 and the `name\nmessage` payload format before `broadcast` sends an unmasked text frame to every upgraded client, including the sender. Ping frames receive a pong; close frames are acknowledged. Invalid, unsupported, or oversized frames close the connection with an appropriate status code.

`broadcast` writes synchronously to each client socket. A slow client can therefore block the event loop and delay reads or writes for other clients. The server is bound to loopback and is intended for local use.

## Terminal client

`main.connect` opens a TCP connection, sends a WebSocket upgrade request for `/ws`, and validates the response before calling `chat`. The chat loop polls the socket and stdin. Each input line is sent as `Terminal\nmessage` in a masked text frame; incoming messages are printed as `Name: message`. `/quit` sends a normal close frame. The terminal client uses `websocket.readFrame`, which reads a complete frame with `readExact`; unlike the server's incremental parser, it can wait for the remaining bytes from a slow peer.

## Buffers and limits

| Buffer or limit | Size |
| --- | ---: |
| HTTP headers and each server connection's input | 8,192 bytes |
| Server assembled chat payload | 4,096 bytes |
| Browser message text | 4,000 bytes |
| Browser display name | 48 UTF-8 bytes |
| Terminal input line | 4,000 bytes |
| Terminal incoming frame and assembled message | 65,536 bytes |
| Simultaneous server connections | 32 |

`Request.path` and `Request.websocket_key` borrow slices from the HTTP input buffer. `ParsedFrame.frame.payload` also borrows from the client's input buffer. `processFrames` copies text fragments into the separate message buffer before `Client.consume` shifts the remaining input bytes.

## Where to change things

- Browser layout and behavior live in `src/web/index.html` and `src/web/style.css`; rebuild after editing because both files are embedded at compile time.
- HTTP routing, origin checks, message validation, and room management are in `src/server.zig`.
- Frame parsing, masking, and control-frame handling are in `src/websocket.zig`.
- CLI parsing and the terminal client are in `src/main.zig`.
- Add new Zig modules and their imports in `build.zig`.

For handshake and frame-format details, see the [protocol guide](protocol.md). Build and test commands are in [development](development.md).

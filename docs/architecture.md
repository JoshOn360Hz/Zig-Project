# Architecture and code tour

Zig WebSocket Chat has one executable and four named internal modules: `http`, `socket`, `websocket`, and `server`. `build.zig` wires their imports. The browser page and stylesheet are embedded in the server module at compile time.

For a less technical tour of the whole app and the reasons behind these choices, start with [How it works](how-it-works.md).

## Message flow

```mermaid
sequenceDiagram
    participant A as Browser A
    participant S as Zig server
    participant B as Browser B
    A->>S: GET /ws, WebSocket upgrade
    B->>S: GET /ws, WebSocket upgrade
    A->>S: masked text frame: name + newline + message
    S->>A: unmasked text frame
    S->>B: unmasked text frame
```

The browser first requests `/` for the HTML page. Its JavaScript opens `/ws` on the same host and sends text using the room's `name\nmessage` format. The server sends each accepted message to every upgraded connection, including the sender. Messages remain only in the browser tab's DOM; the server has no history store.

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

`server.serve` binds `127.0.0.1` and uses `poll` for the listener and up to 32 client sockets. Each client has an 8,192-byte input buffer, an assembled-message buffer, and connection state. A read takes currently available bytes; an incomplete HTTP request or WebSocket frame stays in the client's buffer until more bytes arrive. The listener keeps accepting while other clients chat.

After `\r\n\r\n`, the server routes `/` to the embedded HTML page, `/style.css` to its stylesheet, `/ws` to a WebSocket upgrade, and other paths to `404`. `http.parseRequest` validates the upgrade fields. When a browser supplies `Origin`, the server accepts only its local page origin for the chosen port. A successful upgrade keeps any bytes following the HTTP headers as the start of the first frame.

`websocket.parseFrame` checks frame headers and returns `null` for an incomplete frame. The server assembles fragmented text, validates UTF-8 and the `name\nmessage` format, then broadcasts one text frame to all connected clients. It replies to ping and close frames and closes clients that break protocol or size rules. `websocket.sendFrame` always writes a final frame; the server sends unmasked frames.

Each outbound frame is written synchronously. This keeps the code small but means a stalled reader can delay the event loop. The room is bound to loopback and intended for local use.

## Terminal client

`main.connect` opens `/ws`, checks the upgrade response, and runs `chat`. That loop polls the socket and stdin. It converts each input line to `Terminal\nmessage`, sends a masked text frame, and displays incoming room messages as `Name: message`. `/quit` sends a normal close frame. The terminal client uses `websocket.readFrame`, which reads a complete frame and can wait for remaining bytes from a slow peer.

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

`Request.path` and `Request.key` reference the HTTP input buffer. `ParsedFrame.frame.payload` references the client's input buffer and is consumed before that buffer is shifted. The server copies text fragments to its assembled-message buffer before broadcasting.

## Where to change things

- Edit `src/web/index.html` and `src/web/style.css` for browser layout and interaction. Rebuild to embed the updated assets.
- Edit `src/server.zig` for routes, chat validation, room behavior, and connection limits.
- Edit `src/websocket.zig` for frame handling, keeping masking and control-frame rules intact.
- Edit `src/main.zig` for CLI behavior and the terminal client.
- Update the named imports in `build.zig` when adding a Zig module.

See [protocol details](protocol.md) before changing handshake or frame behavior, and [development](development.md) for verification steps.

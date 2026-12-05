# How Zig WebSocket Chat works

This guide traces a browser message through the HTTP upgrade, WebSocket parser, and room broadcast. For setup instructions, see the [README](../README.md).

## The idea in one minute

One Zig process serves the browser assets and manages the chat room. Each browser tab opens its own WebSocket connection. The server validates each message and broadcasts it to all connected clients, including the sender.

```mermaid
flowchart LR
    A[Browser tab A] -- message --> S[Zig server]
    S -- same message --> A
    S -- same message --> B[Browser tab B]
    S -- same message --> C[Optional terminal client]
```

The server listens on `127.0.0.1`, so it is reachable from **this computer only**. Copy link gives you the page address for another tab or window here; it won't let someone on another computer reach the server.

There is no account or database. Your display name is saved in your browser; chat messages are not saved. A refresh clears that tab's visible messages, and a reconnect cannot recover messages sent while it was disconnected.

### Terms used in this guide

| Term | Meaning here |
| --- | --- |
| HTTP | The request-and-response protocol that delivers the page and stylesheet. |
| TCP connection | A continuous stream of bytes between a client and the server. |
| Socket | The handle Zig uses to read from or write to one TCP connection. |
| WebSocket | A long-lived connection that lets either side send a message at any time. |
| Frame | The WebSocket envelope around part or all of a message. |
| Loopback | The `127.0.0.1` address for reaching a service on the same computer. |

## What happens when you start it

From the project directory:

```sh
zig build
./zig-out/bin/zig-ws serve
```

`zig build` reads [build.zig](../build.zig), compiles the Zig modules, embeds the HTML and CSS into the executable, and writes `zig-out/bin/zig-ws`. The `serve` command listens on port `9001` by default; pass a port to use a different one. Open `http://127.0.0.1:9001/` in your browser.

The browser first makes two HTTP requests:

1. `GET /` receives the chat page from [index.html](../src/web/index.html).
2. `GET /style.css` receives its styles from [style.css](../src/web/style.css).
3. The page's JavaScript opens a WebSocket connection at `/ws` for live messages.

The files are embedded with Zig's `@embedFile`, so the server needs no separate asset folder at runtime. After changing either web file, run `zig build` again and restart the server to see the new version.

### Why HTTP first, then WebSocket?

HTTP delivers the page and stylesheet. For chat, the browser's JavaScript requests an **upgrade** on `/ws`. After the server replies `101 Switching Protocols`, the same TCP connection carries WebSocket frames in both directions; the browser does not need to poll an HTTP endpoint for messages.

The upgrade request includes a browser-generated key. The server validates the required headers and calculates `Sec-WebSocket-Accept`. This completes the WebSocket handshake; it does **not** provide authentication or encryption. The [protocol guide](protocol.md) shows the headers and calculation.

The project implements the HTTP and WebSocket features this local chat needs rather than relying on a web framework. This keeps the handshake, frame handling, and room behavior visible in the Zig code, but it is not a general-purpose HTTP or WebSocket server.

## Follow one message

Suppose you enter **test** as your name and type **Hello**.

1. The page encodes the name and message as `test\nHello`; the first newline separates the name from the text.
2. The browser sends the payload in a WebSocket text frame and masks the frame, as required for client-to-server traffic.
3. The server reads bytes from that client's socket into its input buffer. If only part of the frame has arrived, it leaves those bytes buffered and processes the frame after a later read.
4. [websocket.zig](../src/websocket.zig) parses the frame header, checks its length and mask, and unmasks the payload. [server.zig](../src/server.zig) reassembles the text if it spans multiple frames.
5. The server validates the complete payload as UTF-8 and checks that the name, message, and total size meet the room's limits.
6. The server broadcasts `test\nHello` to every upgraded client, including the sender. Server-to-client frames are unmasked.
7. Each browser splits the payload at the first newline and renders the name and text. The sender sees the message after it has passed through the server.

The browser inserts the name and text with `textContent`, so message contents are rendered as text rather than interpreted as HTML. Each browser creates its own timestamp on receipt; timestamps are not part of the server payload.

### What if a connection or message fails?

An incomplete frame remains in that client's buffer while the poll loop handles other sockets. For a malformed frame, binary message, invalid payload, or size-limit violation, the server sends the applicable WebSocket close code when possible and disconnects that client. The [protocol guide](protocol.md#closing) lists the codes. Invalid HTTP requests receive an HTTP error; browser upgrades from a disallowed origin receive `403 Forbidden`.

If the WebSocket closes, the page shows **Reconnecting** and retries after about 1.5 seconds. The message input stays disabled until the new connection is open. The server does not retain history, so a reconnect cannot replay missed messages.

### Why use `name\nmessage` instead of JSON?

The room needs only a name and message, so it uses `name\nmessage` rather than a structured format. The parser splits at the first newline; additional newlines remain part of the message. The terminal client uses the same representation. This format has no message IDs, server timestamps, or fields for future metadata.

### Why send a message back to its sender?

The server broadcasts each validated message to all clients, including its sender. The page therefore renders a message only after receiving it back from the server; it does not create an optimistic local copy. The UI identifies “my” messages by display name, so tabs using the same name may both style those messages as their own.

## How several people fit into one Zig process

The server stores a `Client` record for each connection and uses `poll` to find sockets with data ready. The listener, HTTP requests, browser WebSockets, and optional terminal clients are handled by the same event loop.

Each connection has fixed-size input and message buffers. Incomplete requests and frames remain in the input buffer between poll iterations, allowing the server to process other ready connections. The 32-client limit bounds the memory used for client state and buffers.

Broadcast writes are synchronous and happen one client at a time. A client that stops reading can block the event loop; a server intended for broader use would need queued writes and connection timeouts.

## Why the code is split into Zig modules

[build.zig](../build.zig) gives the code named modules rather than making every file import another file path directly:

```mermaid
flowchart LR
    M[main] --> S[server]
    M --> H[http]
    M --> W[websocket]
    M --> K[socket]
    S --> H
    S --> W
    S --> K
    W --> K
```

In source, `@import("websocket")` refers to the named module. `build.zig` maps that name to a source file and declares its dependencies. The module boundaries assign protocol, socket, server, and command-line responsibilities to separate files:

| Part | Its job | Why it is separate |
| --- | --- | --- |
| [main.zig](../src/main.zig) | Choose `serve` or `connect`; run the optional terminal client. | Command-line and terminal behavior stay out of the browser room. |
| [server.zig](../src/server.zig) | Serve the page, manage clients, validate chat text, and broadcast it. | Room rules stay in one place. |
| [http.zig](../src/http.zig) | Read request fields and calculate the WebSocket accept value. | HTTP details can be tested without running the chat loop. |
| [websocket.zig](../src/websocket.zig) | Read and write frames. | Wire-format rules stay apart from message and UI rules. |
| [socket.zig](../src/socket.zig) | Wrap TCP, `poll`, stdin, and stdout calls. | Operating-system details stay at the bottom of the stack. |

The socket layer wraps libc calls behind functions such as `read`, `writeAll`, and `poll`. The build links libc for modules that use these C ABI functions.

## The browser interface

The page is plain HTML and JavaScript, with CSS in a separate file. That keeps the browser side small and avoids a package manager or frontend build step. Zig still serves both assets, so the app runs from one executable after compilation.

The interface uses a dark purple chat view with an editable name field, connection status, and Copy link control in the top bar. Inter is the preferred font, with system fonts as fallbacks. Enter sends a message; Shift + Enter inserts a newline.

The page stores the display name in browser `localStorage`. It reconnects after a lost WebSocket connection, but there is no server-side message history. The layout keeps the name field in the header and the composer at the bottom on smaller screens.

## The optional terminal client

`./zig-out/bin/zig-ws connect` joins the room on the default port; pass the same port used by the server if it differs. The client performs the WebSocket handshake, sends masked frames, and formats outgoing payloads as `Terminal\nmessage`. It prints incoming messages as `Name: message`. `/quit` sends a normal close frame.

The terminal client uses `websocket.readFrame`, which waits for a complete frame. The server instead uses an incremental parser so a partial frame does not block processing other sockets.

## Boundaries of this version

| Limit | What it means and why it exists |
| --- | --- |
| Local address only | The server binds `127.0.0.1`, so setup is simple and other computers cannot reach it through a normal network route. Copy link is useful for another tab on the same computer. |
| Up to 32 connections | A fixed client array keeps the room's memory use bounded. |
| 8,192-byte HTTP input buffer | Enough for ordinary local requests while keeping request memory bounded. |
| 4,096-byte chat payload | Prevents one frame or assembled message from consuming unlimited memory; the name can use up to 48 bytes and message text up to 4,000 bytes. |
| No persistence | There is no database, so the app starts with one executable but cannot show past messages after a refresh or fill gaps after a reconnect. |
| No accounts or TLS | Display names are labels, not identities. The server uses `http://` and `ws://`, not an encrypted public chat service. |
| Limited HTTP and WebSocket features | The code supports the routes and frame types this chat needs. It does not implement general HTTP serving, binary chat, compression, or subprotocols. |

The server checks browser `Origin` headers against the local page address. That reduces the chance of another website opening this local room from your browser. The terminal client sends no `Origin` header, so origin checking is not authentication. The local-only design is part of the app's current scope, not a claim that it is ready to expose on the internet.

## Where to go next

- [Usage and troubleshooting](usage.md) covers commands, the Copy link button, and common errors.
- [Architecture](architecture.md) maps the code layers and buffers.
- [Protocol details](protocol.md) show the exact upgrade headers, mask rules, frame layout, and close codes.
- [Development](development.md) lists checks and a manual two-tab test.

When changing behavior, run `zig build test` and `zig build`. If you change the page or stylesheet, rebuild and restart the server, then check the UI in a browser. The tests protect core parsing and validation rules; the two-tab check confirms the whole path works together.

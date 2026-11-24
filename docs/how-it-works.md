# How Zig WebSocket Chat works

This guide follows one message from your browser to the Zig server and back. You do not need to know WebSockets in advance. If you just want to run the app, start with the [README](../README.md).

## The idea in one minute

The app is a small local chat room. One Zig process serves the page and keeps the room running. Each open browser tab has its own connection to that process. When you send a message, Zig checks it and sends it to every connected tab, including yours.

```mermaid
flowchart LR
    A[Browser tab A] -- message --> S[Zig server]
    S -- same message --> A
    S -- same message --> B[Browser tab B]
    S -- same message --> C[Optional terminal client]
```

The server listens on `127.0.0.1`, which means **this computer only**. The Copy link button copies the page address for another tab or window on this computer. That address will not reach the server from someone else's computer.

There is no account or database. Your display name is saved in your browser; chat messages are not saved. A refresh clears that tab's visible messages, and a reconnect cannot recover messages sent while it was disconnected.

### A few words used below

| Word | Plain-language meaning |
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

`zig build` reads [build.zig](../build.zig), compiles the Zig code, embeds the HTML and CSS into the executable, and creates `zig-out/bin/zig-ws`. The `serve` command starts the server on port `9001` unless you pass another port. Open `http://127.0.0.1:9001/` in your browser.

The browser first makes ordinary HTTP requests:

1. `GET /` receives the chat page from [index.html](../src/web/index.html).
2. `GET /style.css` receives its styles from [style.css](../src/web/style.css).
3. The page's JavaScript opens a WebSocket connection at `/ws` for live messages.

The files are embedded with Zig's `@embedFile`, so the server needs no separate asset folder at runtime. After changing either web file, run `zig build` again and restart the server to see the new version.

### Why HTTP first, then WebSocket?

HTTP is well suited to delivering the page and stylesheet. Chat needs the server to send a new message as soon as someone else types it. The page therefore asks to **upgrade** its `/ws` HTTP connection to WebSocket. Once the server replies `101 Switching Protocols`, that same TCP connection carries messages in both directions. We do not repeatedly request the page or poll an HTTP endpoint for new messages.

The upgrade includes a browser-generated key. Zig validates the request and computes the required `Sec-WebSocket-Accept` response. This proves that both sides understand the WebSocket handshake; it is **not** a login or encryption. The exact headers and calculation are in [the protocol guide](protocol.md).

We built on this repository's existing HTTP and WebSocket code instead of replacing it with a web framework. That keeps the handshake, framing, and room behavior visible in a compact Zig project and avoids another runtime dependency. The tradeoff is that this code implements only the parts the local chat needs; it is not a complete HTTP or WebSocket server for public traffic.

## Follow one message

Suppose you enter **test** as your name and type **Hello**.

1. The page turns the two pieces into one small text payload: `test\nHello`. The newline separates the name from the message.
2. The browser sends that text in a WebSocket **frame**. A frame is the protocol's envelope around a piece of data. Browsers mask frames they send, as required by WebSocket.
3. Zig receives bytes on test's socket. It may receive only part of a frame at first, so it keeps those bytes in test's input buffer until the frame is complete.
4. [websocket.zig](../src/websocket.zig) checks the frame's length, mask, and other protocol fields, then unmasks the text. [server.zig](../src/server.zig) puts fragments together if the message arrived in more than one frame.
5. The server checks that the complete payload is valid UTF-8, has a nonempty name and message, and fits the room's size limits.
6. The server sends `test\nHello` to every connected WebSocket client, including test. Server frames are unmasked, as the protocol requires.
7. Each browser splits the text at the first newline and adds a message bubble. The sender sees the message only after the server has relayed it, so the displayed conversation follows what the room actually received.

The browser inserts the name and text with `textContent`. This displays them as text even if somebody sends characters that look like HTML. The timestamp beside a bubble is created by the receiving browser when the message arrives; the server does not send timestamps.

### What if a connection or message fails?

An incomplete frame stays in the connection's buffer while the server continues serving other clients. A malformed frame, unsupported binary message, invalid text, or oversized message causes the server to send an appropriate WebSocket close code when it can, then remove that client. The [protocol guide](protocol.md#closing) lists the codes. An invalid HTTP request gets an HTTP error before any upgrade; a browser upgrade from another origin gets `403 Forbidden`.

If the browser connection closes, the page shows **Reconnecting** and tries again after about 1.5 seconds. The message input is disabled until it is connected. Reconnection gets a new live connection, not a replay of messages that were missed.

### Why use `name\nmessage` instead of JSON?

This room only needs a name and a message. A newline separator keeps the Zig parser short and easy to inspect while still allowing newlines inside the message after the first separator. It also lets the existing terminal client participate with the same format. The tradeoff is that the protocol has no message IDs, server timestamps, or extra fields. Those would be good reasons to introduce a structured format later.

### Why send a message back to its sender?

One broadcast rule serves every client. The sender and the other tabs see the same server-approved text, and the page does not need a separate optimistic copy of its own message. If a send fails, it does not appear as a successful message. The page currently identifies “my” bubbles by comparing display names, so two tabs using the same name may both style those messages as their own.

## How several people fit into one Zig process

The original terminal server handled one connection at a time. A browser chat room needs several tabs to stay connected together, so [server.zig](../src/server.zig) now keeps a small record for each connection and uses `poll` to see which sockets have data ready. The listener, HTTP requests, browser sockets, and optional terminal clients all share that loop.

Each connection has a fixed input buffer and message buffer. When a request or frame arrives in pieces, the server retains the partial bytes and moves on to other clients. This matters because one slow sender should not stop everyone else from sending. The server can hold up to 32 connections; that is a deliberate small-room limit that keeps memory use predictable.

Writes are still synchronous: when broadcasting, Zig writes to each client socket in turn. This is simple for a local app, but a client that stops reading could delay the others. A public service would need per-client output queues, timeouts, and more careful connection management.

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

In source, that means `@import("websocket")` names the module, while `build.zig` decides which source file and dependencies provide it. The executable and test build receive the same imports. The boundaries also make responsibilities easier to find:

| Part | Its job | Why it is separate |
| --- | --- | --- |
| [main.zig](../src/main.zig) | Choose `serve` or `connect`; run the optional terminal client. | Command-line and terminal behavior stay out of the browser room. |
| [server.zig](../src/server.zig) | Serve the page, manage clients, validate chat text, and broadcast it. | Room rules stay in one place. |
| [http.zig](../src/http.zig) | Read request fields and calculate the WebSocket accept value. | HTTP details can be tested without running the chat loop. |
| [websocket.zig](../src/websocket.zig) | Read and write frames. | Wire-format rules stay apart from message and UI rules. |
| [socket.zig](../src/socket.zig) | Wrap TCP, `poll`, stdin, and stdout calls. | Operating-system details stay at the bottom of the stack. |

The socket layer uses the C ABI and links libc because this project already uses those low-level calls. Keeping that layer small lets the rest of the Zig code work with simple functions such as `read`, `writeAll`, and `poll`.

## The browser interface

The page is plain HTML and JavaScript, with CSS in a separate file. That keeps the browser side small and avoids a package manager or frontend build step. Zig still serves both assets, so the app runs from one executable after compilation.

The UI follows the direction we settled on while building it: a dark purple, spacious chat view without a sidebar or decorative brand block. The editable name is on the left of the top bar; connection status and Copy link are on the right. Inter is the first font choice, with system fonts as fallbacks. The input supports Enter to send and Shift + Enter for a new line.

The page saves only the display name in browser `localStorage`. It reconnects after a lost WebSocket connection, but the server does not keep a message history to replay. On smaller screens, the name field remains at the left of the header and the composer stays at the bottom of the view.

## The optional terminal client

`./zig-out/bin/zig-ws connect` joins the same room at the default port; pass the server's port if you changed it. It performs its own WebSocket handshake, sends masked frames, and labels its messages **Terminal**. Incoming messages print as `Name: message`. Type `/quit` to send a normal close frame.

We kept this client because it was part of the original Zig project and remains a useful way to see the protocol working without a browser. It uses a simpler complete-frame reader; the server uses an incremental parser so one partial frame does not hold up the whole room.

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

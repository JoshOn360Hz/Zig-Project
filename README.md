Josh Mansfield & Ethan Clay

# Zig WebSocket Chat

A local browser chat app with a Zig HTTP and WebSocket server. Open the page in two browser tabs and messages are relayed to everyone in the room. The server, HTTP parser, socket helpers, and WebSocket framing are written in Zig; the page uses plain HTML, CSS, and JavaScript.

New to the project? [How it works](docs/how-it-works.md) follows one message through the whole system and explains the main design choices.

## Run it

Use Zig `0.17.0-dev.2329+1b7a78122` (the version tested here). From this directory:

```sh
zig build
./zig-out/bin/zig-ws serve
```

Open [http://127.0.0.1:9001/](http://127.0.0.1:9001/) in two tabs. Set a display name in each tab, type a message, and press Enter. Use Shift + Enter for a new line. Copy link gives you the address for another tab on this computer. The browser reconnects if the server restarts; messages are not stored.

To use another port, pass it to `serve` and open the matching URL:

```sh
./zig-out/bin/zig-ws serve 9123
```

Then open `http://127.0.0.1:9123/`. The server binds to this computer's loopback address, so the URL will not work from another computer. Stop the server with Ctrl-C.

## Optional terminal client

A terminal can join the same room:

```sh
./zig-out/bin/zig-ws connect
```

It sends messages as **Terminal**. Type `/quit` to disconnect. If the server uses a custom port, pass that port to `connect` too.

## What it does

| Part | Behavior |
| --- | --- |
| `GET /` | Serves the chat page embedded in the Zig executable. |
| `GET /style.css` | Serves the embedded page styles. |
| `GET /ws` | Upgrades to WebSocket after validating the handshake and browser origin. |
| Room | Relays each text message to all connected clients, including the sender. |
| WebSocket frames | Handles masked browser frames, fragmentation, ping/pong, and close. |
| Tests | `zig build test` runs protocol and chat payload tests. |

The room holds up to 32 simultaneous connections. Chat messages are limited to 4,096 bytes on the wire, including the display name. There are no accounts, message history, TLS, or remote network access. This is a local app, not a hosted service.

## Project layout

```text
build.zig            named Zig modules and build steps
src/main.zig         CLI and optional terminal client
src/server.zig       HTTP serving and multi-client room
src/http.zig         request and WebSocket upgrade parsing
src/websocket.zig    frame parsing and writing
src/socket.zig       TCP and polling helpers
src/web/index.html   browser interface embedded at build time
src/web/style.css    dark purple UI styles embedded at build time
docs/                walkthrough, usage, architecture, protocol, and development notes
```

For more detail, see [how it works](docs/how-it-works.md), [usage](docs/usage.md), [architecture](docs/architecture.md), [protocol](docs/protocol.md), and [development](docs/development.md).

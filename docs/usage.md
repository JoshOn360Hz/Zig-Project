# Usage and troubleshooting

The [README](../README.md) has the quick-start instructions. This page documents the commands, routes, limits, and common errors.

## Commands

```text
zig-ws serve [port]
zig-ws connect [port]
```

The default port is `9001`; valid ports are `1` through `65535`. `serve` starts the HTTP and WebSocket server on `127.0.0.1`, and `connect` joins the room from a terminal. Use the same port for both commands.

```sh
zig build
./zig-out/bin/zig-ws serve 9001
```

Open `http://127.0.0.1:9001/` in a browser. Open the same URL in another tab on this computer to add another client. Each tab has an editable display name stored in browser `localStorage`. Enter sends a message; Shift + Enter inserts a newline. The sender sees the message after the server broadcasts it back. The page reconnects if the WebSocket closes.

The server stores no messages. Refreshing the page clears that tab's visible messages; stopping the server ends the room. Stop the server with Ctrl-C.

## Terminal client

With `serve` running, another terminal can join:

```sh
./zig-out/bin/zig-ws connect 9001
```

Each input line is sent with the name `Terminal`; received messages print as `Name: message`. Enter `/quit` on its own line to disconnect. Input lines are limited to 4,000 bytes. If stdin reaches EOF, the client stops reading input but remains connected to receive messages.

## HTTP routes

| Request | Result |
| --- | --- |
| `GET /` | `200 OK` with the HTML chat page. |
| `GET /style.css` | `200 OK` with the stylesheet. |
| `GET /ws` with a valid upgrade | `101 Switching Protocols`; the connection joins the room. |
| Plain `GET /ws` | `426 Upgrade Required`. |
| Other exact path | `404 Not Found`. |

Inspect the page response with `curl -i http://127.0.0.1:9001/`. Joining `/ws` requires a WebSocket handshake; a plain `curl` request does not upgrade the connection. Routing uses exact paths, so query strings and trailing slashes are not removed.

## Common problems

| Symptom | What to check |
| --- | --- |
| `zig: command not found` | Install/select Zig and check `zig version`. This project was tested with `0.17.0-dev.2329+1b7a78122`. |
| `BindFailed` | Another process may be using the port. Stop it or select another port. |
| Browser says “Reconnecting” | Start `serve`, check the port in the URL, and reload after a rebuild. |
| Terminal `ConnectFailed` | Start `serve` first and use the same port for both commands. |
| Terminal `UpgradeRejected` or `BadHandshake` | Confirm it is connecting to this server's `/ws` endpoint. |
| HTTP `431` | Request headers exceeded 8,192 bytes. |
| WebSocket closes on send | The message may exceed the room's 4,096-byte limit, or its text/name format is invalid. |

## Scope and limits

- The server binds IPv4 loopback (`127.0.0.1`) and serves plain HTTP and `ws://`. Other computers cannot reach it through a normal network route.
- The room accepts up to 32 simultaneous connections. It broadcasts text to all connected clients, including the sender. It has no message history, accounts, or authentication.
- A chat payload is UTF-8 text formatted as `name`, newline, then `message`. A complete payload can be at most 4,096 bytes; the name can be at most 48 bytes and the message at most 4,000 bytes.
- HTTP headers can be at most 8,192 bytes. The server supports only simple `GET` requests. It does not implement request bodies, keep-alive, or general HTTP serving.
- WebSocket binary frames are rejected. Extensions, compression, subprotocols, and TLS are not supported.
- Browser WebSocket upgrades with an `Origin` header are limited to the local page's origin (`127.0.0.1` or `localhost` on the selected port). The terminal client sends no `Origin` header.
- The server uses a poll loop for reading but writes responses directly to sockets. A client that stops reading can delay other clients. There are no per-client timeouts or graceful process shutdown.

See [protocol details](protocol.md) for the handshake and frame rules.

For the request, frame, and broadcast flow, see [How it works](how-it-works.md).

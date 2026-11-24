# Usage and troubleshooting

Start with the [README](../README.md) for the shortest browser walkthrough.

## Commands

```text
zig-ws serve [port]
zig-ws connect [port]
```

The default port is `9001`; valid ports are `1` through `65535`. `serve` starts the HTTP and WebSocket server on `127.0.0.1`. `connect` joins it as a terminal client. Both commands must use the same port.

```sh
zig build
./zig-out/bin/zig-ws serve 9001
```

Open `http://127.0.0.1:9001/` in a browser. A second tab or window on the same computer can join the room. The name field is at the left of the top bar; connection status and Copy link are at the right. Copy link copies this local page address for another tab or window on the same computer. Each tab has an editable display name; the last saved name is stored in the browser and may appear in new tabs. Type a message and press Enter; Shift + Enter inserts a new line. The sender sees their message after the server relays it back. The page reconnects after a dropped connection.

The server stores no messages. Refreshing the page clears that tab's visible messages; stopping the server ends the room. Stop the server with Ctrl-C.

## Terminal client

With `serve` running, another terminal can join:

```sh
./zig-out/bin/zig-ws connect 9001
```

Each line is sent under the name `Terminal`. Received messages print as `Name: message`. Type `/quit` alone on a line to disconnect. The terminal client accepts lines up to 4,000 bytes; it remains connected for incoming messages if stdin reaches EOF.

## HTTP routes

| Request | Result |
| --- | --- |
| `GET /` | `200 OK` with the HTML chat page. |
| `GET /style.css` | `200 OK` with the stylesheet. |
| `GET /ws` with a valid upgrade | `101 Switching Protocols`; the connection joins the room. |
| Plain `GET /ws` | `426 Upgrade Required`. |
| Other exact path | `404 Not Found`. |

You can inspect the page response with `curl -i http://127.0.0.1:9001/`. The WebSocket route needs a WebSocket client; a plain `curl` request does not join the room. The route parser does not strip query strings or trailing slashes.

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

For a friendly explanation of how the pieces work together and why they were built this way, read [How it works](how-it-works.md).

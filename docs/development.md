# Build, tests, and development

The [README](../README.md) covers setup and basic usage. [How it works](how-it-works.md) traces a message through the app, [architecture](architecture.md) describes the module and event-loop structure, and [protocol details](protocol.md) document the HTTP and WebSocket formats.


```sh
zig version
zig build
```

The executable is written to `zig-out/bin/zig-ws`. `build.zig` registers `http`, `socket`, `websocket`, and `server` as named modules. `websocket` imports `socket`; `server` imports `http`, `socket`, and `websocket`; `main.zig` imports these modules for the executable. The socket layer calls libc through the C ABI, so the relevant modules link libc. `src/web/index.html` and `src/web/style.css` are embedded with `@embedFile`; rebuild after changing either asset.

Run `./zig-out/bin/zig-ws serve` and open `http://127.0.0.1:9001/`. You can also pass arguments through the build step with `zig build run -- serve 9001`.

## Automated checks

```sh
zig fmt --check build.zig src/main.zig src/server.zig src/http.zig src/socket.zig src/websocket.zig
zig build test
zig build
```

The tests cover the RFC 6455 accept key, HTTP upgrade parsing, incremental masked-frame parsing, early rejection of oversized frames, and chat-payload validation. They do not launch a browser or start a server process, so use the manual check below to verify the end-to-end path.

## Manual end-to-end check

1. Start `./zig-out/bin/zig-ws serve 9123`.
2. Open `http://127.0.0.1:9123/` in two browser tabs. Both should show **Connected**.
3. Give the tabs different display names. Send a message in each direction; both tabs should show both messages.
4. Refresh one tab and send another message from the other. The refreshed tab should reconnect and receive the new message. Its previous visible messages will be gone.
5. Optionally run `./zig-out/bin/zig-ws connect 9123` in a terminal. Send a line and check that the browsers show it as `Terminal`; a browser reply should print in the terminal.
6. Request `http://127.0.0.1:9123/` with `curl -i` while the tabs remain connected. It should return `200 OK` and the HTML page. A plain `GET /ws` should return `426 Upgrade Required`.
7. Stop the server with Ctrl-C.

## Implementation considerations

The server uses fixed-size buffers and a `poll` loop. `readClient` appends available data to a per-client buffer; incomplete HTTP headers and WebSocket frames remain there until another read. This lets the loop continue processing other ready sockets. Writes are synchronous, however, so a client that stops reading can delay broadcasts. The server has no read or idle timeouts.

The server limits each incoming frame and reassembled chat payload to 4,096 bytes; the browser separately limits message text to 4,000 bytes. If these limits change, update both `src/server.zig` and `src/web/index.html`, and check stack use for the client array. The terminal client uses a 65,536-byte buffer for incoming frames but caps outgoing lines at 4,000 bytes.

The socket wrappers return broad errors such as `ReadFailed` and `BindFailed` rather than operating-system error numbers. Networking was exercised on macOS in this workspace; Linux should be built and exercised separately before treating it as verified.

# Build, tests, and development

The [README](../README.md) has the shortest path to the browser chat. [How it works](how-it-works.md) explains the system and its design choices, the [architecture guide](architecture.md) describes the code, and [protocol details](protocol.md) cover the wire format.

## Toolchain and build

This project was built and tested with Zig `0.17.0-dev.2329+1b7a78122`. Its build and I/O APIs may differ from other Zig releases.

```sh
zig version
zig build
```

The executable is `zig-out/bin/zig-ws`. `build.zig` registers `http`, `socket`, `websocket`, and `server` as named modules. `websocket` imports `socket`; `server` imports the three lower-level modules; `main.zig` imports the modules needed by the executable and tests. The socket code uses C ABI calls, so the build links libc. `src/web/index.html` and `src/web/style.css` are embedded by Zig's `@embedFile`, meaning page changes need a rebuild.

Run `./zig-out/bin/zig-ws serve` and open `http://127.0.0.1:9001/`. You can also pass arguments through the build step with `zig build run -- serve 9001`.

## Automated checks

```sh
zig fmt --check build.zig src/main.zig src/server.zig src/http.zig src/socket.zig src/websocket.zig
zig build test
zig build
```

The Zig tests cover the RFC 6455 accept key, upgrade parsing, incremental masked frames, early rejection of oversized frames, and chat payload validation. They do not launch a browser or a server process.

## Manual end-to-end check

1. Start `./zig-out/bin/zig-ws serve 9123`.
2. Open `http://127.0.0.1:9123/` in two browser tabs. Both should show **Connected**.
3. Give the tabs different display names. Send a message in each direction; both tabs should show both messages.
4. Refresh one tab and send another message from the other. The refreshed tab should reconnect and receive the new message. Its previous visible messages will be gone.
5. Optionally run `./zig-out/bin/zig-ws connect 9123` in a terminal. Send a line and check that the browsers show it as `Terminal`; a browser reply should print in the terminal.
6. Request `http://127.0.0.1:9123/` with `curl -i` while the tabs remain connected. It should return `200 OK` and the HTML page. A plain `GET /ws` should return `426 Upgrade Required`.
7. Stop the server with Ctrl-C.

## Implementation considerations

The server uses fixed buffers and a poll loop. Incoming data is processed incrementally so a client that sends only part of an HTTP request or WebSocket frame does not block reads from other clients. Writes are synchronous; a client that stops reading can still delay broadcasts. There are no read or idle timeouts.

The server limits each incoming frame and assembled chat payload to 4,096 bytes. The browser additionally limits message text to 4,000 bytes. If those limits change, review both `src/server.zig` and `src/web/index.html`, plus stack usage for the 32-client array. The optional terminal client keeps its larger 65,536-byte incoming frame buffer but sends lines capped at 4,000 bytes.

The socket wrappers return broad errors such as `ReadFailed` and `BindFailed` rather than operating-system error numbers. Networking was exercised on macOS in this workspace; Linux should be built and exercised separately before treating it as verified.

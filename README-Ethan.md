# Backend and room implementation

**Ethan Clay — 24050023**

My main focus was allowing connections, reading and writing WebSocket frames, validating chat messages, and broadcasting them to other users. I also implemented the terminal client.

| Area I worked on | Source |
| --- | --- |
| Listener, client slots, event loop, room, and message validation | `src/server.zig` |
| Frame parsing and writing | `src/websocket.zig` |
| TCP, polling, and terminal I/O wrappers | `src/socket.zig` |
| Command dispatch and terminal client | `src/main.zig` |

## Opening and tracking connections

`serve` listens on `127.0.0.1`, using port `9001` unless another port is specified in the command. The helpers in `src/socket.zig` wrap the libc calls for accepting connections, reading and writing bytes, polling descriptors, and closing sockets. Using localhost keeps the room local to the host computer.

The server supports up to 32 active clients, or a lower limit supplied to `serve`, and allocates one extra slot for a connection that arrives when the room is full. Each `Client` stores its connection state and the bytes needed to finish an incomplete request or message:

~~~zig
const Client = struct {
    fd: socket.fd_t = -1,
    upgraded: bool = false,
    buffer: [http.max_header_bytes]u8 = undefined,
    used: usize = 0,
    message: [max_chat_bytes]u8 = undefined,
    text: ws.TextMessage = .{},
};
~~~

An `fd` of `-1` marks an unused slot. `buffer` holds bytes read from the socket, and `used` is the number of valid bytes. After the HTTP upgrade, `message` and `text` track a text message that spans multiple WebSocket frames. When all 32 room slots are occupied, the server uses one temporary overflow slot to read the next request headers, then responds with `503 Service Unavailable` and closes that connection.

## The event loop and the HTTP handoff

Each pass through `serve` polls the listener and active client descriptors. When the listener is readable, the server accepts a connection. When a client is readable, `readClient` appends the available bytes to its buffer and processes complete requests or frames. If the peer has closed, the client slot is released.

The HTTP route and upgrade handling is covered in [Josh's README](README-Josh.md). For my part of the flow, a successful `processHttp` call sets `client.upgraded` and removes the HTTP headers from `client.buffer`. Any bytes after the headers stay buffered for `processFrames`:

~~~zig
client.used += received;
if (!client.upgraded and !(processHttp(client, port, room_full) catch false)) {
    disconnect(client);
    return;
}
if (client.upgraded) processFrames(clients, client, io);
~~~

This lets the server handle a frame that arrived in the same TCP read as the upgrade request. If a request or frame is incomplete, its bytes stay buffered while the event loop continues polling other descriptors.

## Reading WebSocket frames

The browser must mask its outgoing frames; the server's outgoing frames must be unmasked. `websocket.parseFrame` receives the client's buffered bytes with `expect_mask` set to `true`. It checks reserved bits, mask direction, payload-length encoding, and control-frame rules. It rejects non-minimal extended lengths, fragmented control frames, and control payloads over 125 bytes. If a frame is incomplete, it returns `null`; the bytes remain buffered until a later read.

When a complete frame is available, `parseFrame` unmasks the payload in place:

~~~zig
const payload = bytes[payload_start..][0..header.payload_len];
if (header.masked) applyMask(payload, bytes[header.length..payload_start], 0);
~~~

`parseFrame` also returns the number of input bytes consumed. After handling a frame, `Client.consume` shifts any remaining bytes to the front of the buffer, ready for the next parse. Because the frame payload borrows the input buffer, it must be handled or copied before that shift.

The server caps an individual incoming frame at 4,096 payload bytes. The parser can reject an advertised oversized length before the full payload arrives. That keeps an oversized frame from filling the connection buffer while the server waits for data it will never accept.

## Assembling and handling messages

A text message can fit in one final frame or span a text frame and one or more continuation frames. `processFrames` appends each fragment to the client's message buffer. It rejects a continuation without an open message and a second text frame while a fragmented message is in progress. A ping between fragments receives a pong without interrupting message assembly.

I handle the supported opcodes as follows:

| Incoming frame | What I do |
| --- | --- |
| Text and continuation | Assemble the message; validate and broadcast it after the final fragment. |
| Ping | Send a pong containing the same payload. |
| Pong | Accept it without adding a chat message. |
| Close | Reply with a close frame and release the socket. |
| Binary | Close with `1003` because the room is text-only. |
| Invalid opcode or frame sequence | Close with `1002`. |

A frame or assembled message over the limit closes with `1009`. A completed text message that is not valid UTF-8 or fails the room payload rules closes with `1007`. These errors affect the offending connection; the other clients remain in the room.

## Validating a chat payload

The application format is UTF-8 text with a display name, one newline, and message text:

~~~text
Ada
Hello, room
~~~

I split at the first newline, so later newlines remain part of the message. The implementation checks the actual byte slices:

~~~zig
fn validMessage(message: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(message)) return false;
    const separator = std.mem.indexOfScalar(u8, message, '\n') orelse return false;
    const name = message[0..separator];
    const text = message[separator + 1 ..];
    if (name.len == 0 or name.len > 48 or text.len == 0 or text.len > 4000) return false;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}
~~~

The complete payload is also limited to 4,096 bytes. The browser checks these limits before sending, but the Zig validation is authoritative for every client, including the terminal client and other WebSocket clients.

## Broadcasting without history

`broadcast` sends each accepted payload to every upgraded client, including the sender:

~~~zig
fn broadcast(clients: []Client, io: std.Io, message: []const u8) void {
    for (clients) |*client| {
        if (client.fd < 0 or !client.upgraded) continue;
        ws.sendFrame(client.fd, io, .text, message, false) catch disconnect(client);
    }
}
~~~

The final `false` tells `sendFrame` not to mask a server frame. If a write fails, `broadcast` disconnects that recipient and continues through the room. Messages are not stored after broadcast: the sender sees its message when it comes back from the server, and a refreshed tab has no history to reload.

Writes are synchronous. A peer that stops reading can delay the event loop while a broadcast is in progress. This local version has no per-client read or idle timeouts.

## Joining from a terminal

`src/main.zig` dispatches `serve` and `connect`. In `connect` mode, the client opens a loopback TCP connection, generates a random WebSocket key, requests an upgrade on `/ws`, and verifies the response status and accept value. It then polls stdin and the socket. Each input line is sent in a masked text frame:

~~~zig
const payload = try std.fmt.bufPrint(&payload_buffer, "Terminal\n{s}", .{line_text});
try ws.sendFrame(fd, io, .text, payload, true);
~~~

The `true` means the client masks the outgoing frame. Incoming messages are read with `websocket.readFrame` and displayed as `Name: message`. A line containing only `/quit` sends a normal close frame with status `1000`. Outgoing lines are limited to 4,000 bytes; incoming frame and message buffers are 65,536 bytes.

Unlike the server's incremental parser, `readFrame` waits for the rest of a frame once it starts reading one. This can block the terminal client on a slow peer, but does not block the server's event loop.

## How I verify this work

I use the Zig version listed in the [main README](README.md) and run:

~~~sh
zig fmt --check build.zig src/main.zig src/server.zig src/http.zig src/socket.zig src/websocket.zig
zig build test
zig build
./zig-out/bin/zig-ws serve
~~~

`zig build test` runs tests across the project. The WebSocket and server tests cover incremental masked-frame parsing, early rejection of oversized frames, and valid and invalid chat payloads. The HTTP parser and accept-key tests cover the handshake described in [Josh's README](README-Josh.md). These unit tests do not start a server process.

For an end-to-end check, I open `http://127.0.0.1:9001/` in two browser tabs and send a message from each. Both tabs should receive both messages. I also run `./zig-out/bin/zig-ws connect` in another terminal, send a line, and check that it appears in the browser as `Terminal`; a browser message should appear in the terminal as well. The [protocol guide](docs/protocol.md) documents the routes, frames, close codes, and size limits.

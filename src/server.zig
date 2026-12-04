const std = @import("std");
const http = @import("http");
const socket = @import("socket");
const ws = @import("websocket");

const page = @embedFile("web/index.html");
const style = @embedFile("web/style.css");
pub const max_clients = 32;
const full_room_wait_ms = 2000;
const max_chat_bytes = 4096;
const plain_text = "text/plain; charset=utf-8";

/// State owned by one TCP connection while it is in the server poll loop.
const Client = struct {
    fd: socket.fd_t = -1,
    upgraded: bool = false,
    buffer: [http.max_header_bytes]u8 = undefined,
    used: usize = 0,
    message: [max_chat_bytes]u8 = undefined,
    text: ws.TextMessage = .{},

    fn consume(self: *Client, count: usize) void {
        std.mem.copyForwards(u8, &self.buffer, self.buffer[count..self.used]);
        self.used -= count;
    }
};

/// Release a client socket and mark its slot as available.
fn disconnect(client: *Client) void {
    if (client.fd >= 0) socket.closeSocket(client.fd);
    client.fd = -1;
}

/// Send a WebSocket close status and release the client slot.
fn closeWith(client: *Client, io: std.Io, code: u16) void {
    ws.sendClose(client.fd, io, code, false);
    disconnect(client);
}

// Return false to tell the caller to close after sending the response.
fn respondAndClose(fd: socket.fd_t, status: []const u8, content_type: []const u8, body: []const u8) !bool {
    var header_buffer: [512]u8 = undefined;
    const headers = try std.fmt.bufPrint(&header_buffer, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len });
    try socket.writeAll(fd, headers);
    try socket.writeAll(fd, body);
    return false;
}

fn isPlainHttpRoute(request: http.Request, path: []const u8) bool {
    return request.websocket_key == null and std.mem.eql(u8, request.path, path);
}

/// Allow absent origins and origins from this server's local browser page.
fn allowedOrigin(headers: []const u8, port: u16) bool {
    const origin = http.headerValue(headers, "Origin") orelse return true;
    var first_buffer: [64]u8 = undefined;
    var second_buffer: [64]u8 = undefined;
    const first = std.fmt.bufPrint(&first_buffer, "http://127.0.0.1:{d}", .{port}) catch unreachable;
    const second = std.fmt.bufPrint(&second_buffer, "http://localhost:{d}", .{port}) catch unreachable;
    return std.mem.eql(u8, origin, first) or std.mem.eql(u8, origin, second);
}

/// Route a buffered HTTP request, optionally upgrading it to WebSocket.
/// Return false after a complete response; upgraded connections stay in the poll loop.
fn processHttp(client: *Client, port: u16, room_full: bool) !bool {
    const end = std.mem.indexOf(u8, client.buffer[0..client.used], "\r\n\r\n") orelse {
        if (client.used == client.buffer.len) {
            return respondAndClose(client.fd, "431 Request Header Fields Too Large", plain_text, "Headers too large\n");
        }
        return true;
    };
    if (room_full) {
        // Read the GET headers before closing so unread data cannot reset the response.
        return respondAndClose(client.fd, "503 Service Unavailable", plain_text, "Chat room is full\n");
    }
    const header_end = end + 4;
    const headers = client.buffer[0..header_end];
    const request = http.parseRequest(headers) catch {
        return respondAndClose(client.fd, "400 Bad Request", plain_text, "Invalid HTTP request\n");
    };
    if (isPlainHttpRoute(request, "/")) {
        return respondAndClose(client.fd, "200 OK", "text/html; charset=utf-8", page);
    }
    if (isPlainHttpRoute(request, "/style.css")) {
        return respondAndClose(client.fd, "200 OK", "text/css; charset=utf-8", style);
    }
    if (!std.mem.eql(u8, request.path, "/ws")) {
        return respondAndClose(client.fd, "404 Not Found", plain_text, "Not found\n");
    }
    const key = request.websocket_key orelse
        return respondAndClose(client.fd, "426 Upgrade Required", plain_text, "Use a WebSocket upgrade request\n");
    if (!allowedOrigin(headers, port)) {
        return respondAndClose(client.fd, "403 Forbidden", plain_text, "Origin not allowed\n");
    }

    const accept = http.acceptKey(key);
    var response_buffer: [256]u8 = undefined;
    const response = try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&accept});
    try socket.writeAll(client.fd, response);
    client.upgraded = true;
    client.consume(header_end);
    return true;
}

/// Validate UTF-8 and the room's `name\nmessage` payload limits.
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

/// Relay a chat payload to every upgraded client, including its sender.
/// Clients whose writes fail are disconnected.
fn broadcast(clients: []Client, io: std.Io, message: []const u8) void {
    for (clients) |*client| {
        if (client.fd < 0 or !client.upgraded) continue;
        ws.sendFrame(client.fd, io, .text, message, false) catch disconnect(client);
    }
}

/// Consume complete buffered frames, assemble text, and handle control frames.
/// Incomplete frames remain in the client's buffer for a later read.
fn processFrames(clients: []Client, client: *Client, io: std.Io) void {
    while (client.used > 0) {
        const parsed = ws.parseFrame(client.buffer[0..client.used], true, max_chat_bytes) catch |err| {
            closeWith(client, io, if (err == error.MessageTooLarge) 1009 else 1002);
            return;
        } orelse return;
        const frame = parsed.frame;
        switch (frame.opcode) {
            .continuation, .text => {
                const message = client.text.append(&client.message, frame) catch |err| {
                    closeWith(client, io, if (err == error.MessageTooLarge) 1009 else 1002);
                    return;
                };
                if (message) |text| {
                    if (!validMessage(text)) {
                        closeWith(client, io, 1007);
                        return;
                    }
                    broadcast(clients, io, text);
                    if (client.fd < 0) return;
                }
            },
            .binary => {
                closeWith(client, io, 1003);
                return;
            },
            .close => {
                if (frame.payload.len == 1) {
                    closeWith(client, io, 1002);
                    return;
                }
                ws.sendFrame(client.fd, io, .close, frame.payload, false) catch {};
                disconnect(client);
                return;
            },
            .ping => ws.sendFrame(client.fd, io, .pong, frame.payload, false) catch {
                disconnect(client);
                return;
            },
            .pong => {},
            else => {
                closeWith(client, io, 1002);
                return;
            },
        }
        client.consume(parsed.consumed);
    }
}

fn freeSlot(clients: []Client) ?*Client {
    for (clients) |*client| {
        if (client.fd < 0) return client;
    }
    return null;
}

fn readClient(clients: []Client, client: *Client, port: u16, room_full: bool, io: std.Io) void {
    const received = socket.read(client.fd, client.buffer[client.used..]) catch 0;
    if (received == 0) {
        disconnect(client);
        return;
    }

    client.used += received;
    if (!client.upgraded and !(processHttp(client, port, room_full) catch false)) {
        disconnect(client);
        return;
    }
    // A frame can arrive in the same read as the upgrade request.
    if (client.upgraded) processFrames(clients, client, io);
}

/// Run the loopback HTTP and WebSocket room with the requested connection limit.
pub fn serve(port: u16, limit: usize, io: std.Io) !void {
    if (limit == 0 or limit > max_clients) return error.InvalidConnectionLimit;
    const listener = try socket.listen(port);
    defer socket.closeSocket(listener);

    var storage: [max_clients + 1]Client = undefined;
    const slots = storage[0 .. limit + 1];
    const clients = slots[0..limit];
    const overflow = &slots[limit];
    for (slots) |*client| client.* = .{};
    defer for (slots) |*client| disconnect(client);
    var overflow_deadline: i64 = 0;

    var banner: [128]u8 = undefined;
    socket.print(try std.fmt.bufPrint(&banner, "Open http://127.0.0.1:{d}/ in two browser tabs to chat.\n", .{port}));
    while (true) {
        var timeout: c_int = -1;
        if (overflow.fd >= 0) {
            const remaining = overflow_deadline - std.Io.Clock.awake.now(io).toMilliseconds();
            if (remaining <= 0) {
                disconnect(overflow);
            } else {
                timeout = @intCast(remaining);
            }
        }

        var poll_storage: [max_clients + 2]socket.PollFd = undefined;
        const fds = poll_storage[0 .. slots.len + 1];
        // While the overflow slot reads its request, further connections wait in the backlog.
        fds[0] = .{ .fd = if (overflow.fd < 0) listener else -1, .events = socket.poll_in, .revents = 0 };
        for (slots, fds[1..]) |*client, *event| {
            event.* = .{ .fd = client.fd, .events = socket.poll_in, .revents = 0 };
        }
        try socket.poll(fds, timeout);

        if ((fds[0].revents & socket.poll_in) != 0) {
            const fd = try socket.accept(listener);
            const slot = freeSlot(clients) orelse overflow;
            slot.* = .{ .fd = fd };
            if (slot == overflow) {
                overflow_deadline = std.Io.Clock.awake.now(io).toMilliseconds() + full_room_wait_ms;
            }
        }
        for (slots, fds[1..]) |*client, event| {
            // Broadcasting may already have closed a client in this poll pass.
            if (event.revents == 0 or client.fd != event.fd) continue;
            if ((event.revents & socket.poll_in) != 0) {
                readClient(clients, client, port, client == overflow, io);
            } else {
                disconnect(client);
            }
        }
    }
}

test "chat payload requires a name and text" {
    try std.testing.expect(validMessage("Ada\nHello"));
    try std.testing.expect(!validMessage("Hello"));
    try std.testing.expect(!validMessage("\nHello"));
    try std.testing.expect(!validMessage("Ada\n"));
    try std.testing.expect(!validMessage("A\rB\nHello"));
}

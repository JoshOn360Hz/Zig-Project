const std = @import("std");
const http = @import("http");
const socket = @import("socket");
const ws = @import("websocket");

const page = @embedFile("web/index.html");
const style = @embedFile("web/style.css");
const max_clients = 32;
const max_chat_bytes = 4096;

const Client = struct {
    fd: socket.fd_t = -1,
    upgraded: bool = false,
    buffer: [http.max_header_bytes]u8 = undefined,
    used: usize = 0,
    message: [max_chat_bytes]u8 = undefined,
    message_len: usize = 0,
    fragmented: bool = false,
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

/// Send a complete HTTP response for a request that will then be closed.
fn respond(fd: socket.fd_t, status: []const u8, content_type: []const u8, body: []const u8) !void {
    var header_buffer: [512]u8 = undefined;
    const headers = try std.fmt.bufPrint(&header_buffer, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len });
    try socket.writeAll(fd, headers);
    try socket.writeAll(fd, body);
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
fn processHttp(client: *Client, port: u16) !bool {
    const end = std.mem.indexOf(u8, client.buffer[0..client.used], "\r\n\r\n") orelse {
        if (client.used == client.buffer.len) {
            try respond(client.fd, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Headers too large\n");
            return false;
        }
        return true;
    };
    const header_end = end + 4;
    const headers = client.buffer[0..header_end];
    const request = http.parseRequest(headers) catch {
        try respond(client.fd, "400 Bad Request", "text/plain; charset=utf-8", "Invalid HTTP request\n");
        return false;
    };
    if (std.mem.eql(u8, request.path, "/") and !request.upgrade) {
        try respond(client.fd, "200 OK", "text/html; charset=utf-8", page);
        return false;
    }
    if (std.mem.eql(u8, request.path, "/style.css") and !request.upgrade) {
        try respond(client.fd, "200 OK", "text/css; charset=utf-8", style);
        return false;
    }
    if (!std.mem.eql(u8, request.path, "/ws")) {
        try respond(client.fd, "404 Not Found", "text/plain; charset=utf-8", "Not found\n");
        return false;
    }
    if (!request.upgrade) {
        try respond(client.fd, "426 Upgrade Required", "text/plain; charset=utf-8", "Use a WebSocket upgrade request\n");
        return false;
    }
    if (!allowedOrigin(headers, port)) {
        try respond(client.fd, "403 Forbidden", "text/plain; charset=utf-8", "Origin not allowed\n");
        return false;
    }

    const accept = http.acceptKey(request.key.?);
    var response_buffer: [256]u8 = undefined;
    const response = try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&accept});
    try socket.writeAll(client.fd, response);
    client.upgraded = true;
    const remaining = client.used - header_end;
    std.mem.copyForwards(u8, client.buffer[0..remaining], client.buffer[header_end..client.used]);
    client.used = remaining;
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
fn broadcast(clients: *[max_clients]Client, io: std.Io, message: []const u8) void {
    for (clients) |*client| {
        if (client.fd < 0 or !client.upgraded) continue;
        ws.sendFrame(client.fd, io, 1, message, false) catch disconnect(client);
    }
}

/// Consume complete buffered frames, assemble text, and handle control frames.
/// Incomplete frames remain in the client's buffer for a later read.
fn processFrames(clients: *[max_clients]Client, index: usize, io: std.Io) void {
    const client = &clients[index];
    while (client.used > 0) {
        const parsed = ws.parseFrame(client.buffer[0..client.used], true, max_chat_bytes) catch |err| {
            closeWith(client, io, if (err == error.MessageTooLarge) 1009 else 1002);
            return;
        } orelse return;
        const frame = parsed.frame;
        switch (frame.opcode) {
            0, 1 => {
                if ((frame.opcode == 0 and !client.fragmented) or (frame.opcode == 1 and client.fragmented)) {
                    closeWith(client, io, 1002);
                    return;
                }
                if (client.message_len + frame.payload.len > client.message.len) {
                    closeWith(client, io, 1009);
                    return;
                }
                @memcpy(client.message[client.message_len..][0..frame.payload.len], frame.payload);
                client.message_len += frame.payload.len;
                client.fragmented = !frame.fin;
                if (frame.fin) {
                    const message = client.message[0..client.message_len];
                    if (!validMessage(message)) {
                        closeWith(client, io, 1007);
                        return;
                    }
                    broadcast(clients, io, message);
                    if (client.fd < 0) return;
                    client.message_len = 0;
                }
            },
            2 => {
                closeWith(client, io, 1003);
                return;
            },
            8 => {
                if (frame.payload.len == 1) {
                    closeWith(client, io, 1002);
                    return;
                }
                ws.sendFrame(client.fd, io, 8, frame.payload, false) catch {};
                disconnect(client);
                return;
            },
            9 => ws.sendFrame(client.fd, io, 10, frame.payload, false) catch {
                disconnect(client);
                return;
            },
            10 => {},
            else => {
                closeWith(client, io, 1002);
                return;
            },
        }
        const remaining = client.used - parsed.consumed;
        std.mem.copyForwards(u8, client.buffer[0..remaining], client.buffer[parsed.consumed..client.used]);
        client.used = remaining;
    }
}

/// Run the loopback HTTP and WebSocket room for up to `max_clients` peers.
pub fn serve(port: u16, io: std.Io) !void {
    const listener = try socket.listen(port);
    defer socket.closeSocket(listener);

    var clients: [max_clients]Client = undefined;
    for (&clients) |*client| client.* = .{};
    defer for (&clients) |*client| disconnect(client);

    var banner: [128]u8 = undefined;
    socket.print(try std.fmt.bufPrint(&banner, "Open http://127.0.0.1:{d}/ in two browser tabs to chat.\n", .{port}));
    while (true) {
        var fds: [max_clients + 1]socket.PollFd = undefined;
        var slots: [max_clients]usize = undefined;
        fds[0] = .{ .fd = listener, .events = socket.poll_in, .revents = 0 };
        var count: usize = 1;
        for (&clients, 0..) |*client, index| {
            if (client.fd < 0) continue;
            fds[count] = .{ .fd = client.fd, .events = socket.poll_in, .revents = 0 };
            slots[count - 1] = index;
            count += 1;
        }
        try socket.poll(fds[0..count]);
        if ((fds[0].revents & socket.poll_in) != 0) {
            const fd = try socket.accept(listener);
            var free: ?*Client = null;
            for (&clients) |*client| {
                if (client.fd < 0) {
                    free = client;
                    break;
                }
            }
            if (free) |client| {
                client.* = .{ .fd = fd };
            } else {
                respond(fd, "503 Service Unavailable", "text/plain; charset=utf-8", "Chat room is full\n") catch {};
                socket.closeSocket(fd);
            }
        }
        for (fds[1..count], 0..) |event, offset| {
            const client = &clients[slots[offset]];
            if (client.fd != event.fd) continue;
            if ((event.revents & socket.poll_in) == 0) {
                if (event.revents != 0) disconnect(client);
                continue;
            }
            if (client.used == client.buffer.len) {
                if (client.upgraded) closeWith(client, io, 1009) else {
                    respond(client.fd, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Headers too large\n") catch {};
                    disconnect(client);
                }
                continue;
            }
            const received = socket.read(client.fd, client.buffer[client.used..]) catch {
                disconnect(client);
                continue;
            };
            if (received == 0) {
                disconnect(client);
                continue;
            }
            client.used += received;
            if (!client.upgraded) {
                const keep = processHttp(client, port) catch false;
                if (!keep) {
                    disconnect(client);
                    continue;
                }
            }
            if (client.upgraded) processFrames(&clients, slots[offset], io);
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

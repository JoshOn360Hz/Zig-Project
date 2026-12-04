const std = @import("std");
const http = @import("http");
const socket = @import("socket");
const ws = @import("websocket");
const server = @import("server");

const default_port = 9001;

/// Print the supported commands and the default connection settings.
fn usage() void {
    socket.print("Usage: zig-ws serve [port] [max-connections] | connect [port]\nDefault port: 9001. Type a line and press Enter to send; /quit closes the chat.\n");
}

fn parsePort(port_text: ?[]const u8) !u16 {
    const port = if (port_text) |text| std.fmt.parseInt(u16, text, 10) catch 0 else default_port;
    if (port == 0) return error.InvalidPort;
    return port;
}

fn parseConnectionLimit(limit_text: ?[]const u8) !usize {
    const limit = if (limit_text) |text|
        std.fmt.parseInt(usize, text, 10) catch 0
    else
        server.max_clients;

    if (limit == 0 or limit > server.max_clients) {
        socket.print("Maximum connections must be an integer from 1 to 32.\n");
        return error.InvalidConnectionLimit;
    }
    return limit;
}

fn validateUpgradeResponse(response: []const u8, key: []const u8) !void {
    if (!std.mem.startsWith(u8, response, "HTTP/1.1 101 Switching Protocols\r\n")) {
        return error.UpgradeRejected;
    }

    const actual = http.headerValue(response, "Sec-WebSocket-Accept") orelse
        return error.UpgradeRejected;
    const expected = http.acceptKey(key);
    if (!std.mem.eql(u8, actual, &expected)) return error.BadHandshake;

    const upgrade = http.headerValue(response, "Upgrade") orelse
        return error.BadHandshake;
    if (!std.ascii.eqlIgnoreCase(upgrade, "websocket")) return error.BadHandshake;
}

/// Read an HTTP response header block into `buffer`, stopping at its terminator.
/// The returned slice borrows from `buffer`.
fn readHeaders(fd: socket.fd_t, buffer: []u8) ![]const u8 {
    // Read one byte at a time so the first frame stays in the socket.
    for (1..buffer.len + 1) |len| {
        try socket.readExact(fd, buffer[len - 1 .. len]);
        if (len >= 4 and std.mem.eql(u8, buffer[len - 4 .. len], "\r\n\r\n")) return buffer[0..len];
    }
    return error.HeadersTooLarge;
}

/// Upgrade a loopback TCP connection to WebSocket and start the terminal chat.
fn connect(port: u16, io: std.Io) !void {
    const fd = try socket.connect(port);
    defer socket.closeSocket(fd);
    var nonce: [16]u8 = undefined;
    try std.Io.randomSecure(io, &nonce);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &nonce);
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n\r\n", .{ port, &key });
    try socket.writeAll(fd, request);
    var header_buffer: [http.max_header_bytes]u8 = undefined;
    const response = try readHeaders(fd, &header_buffer);
    try validateUpgradeResponse(response, &key);
    socket.print("Connected. Type messages; /quit exits.\n");
    try chat(fd, io);
}

/// Exchange terminal input and WebSocket messages until either side closes.
/// Outgoing frames are masked because this process is always the client.
fn chat(fd: socket.fd_t, io: std.Io) !void {
    var line: [4000]u8 = undefined;
    var line_len: usize = 0;
    var line_too_long = false;
    var frame_buffer: [ws.max_message_bytes]u8 = undefined;
    var message: [ws.max_message_bytes]u8 = undefined;
    var incoming: ws.TextMessage = .{};
    var stdin_open = true;

    while (true) {
        var fds = [2]socket.PollFd{
            .{ .fd = fd, .events = socket.poll_in, .revents = 0 },
            .{ .fd = 0, .events = socket.poll_in, .revents = 0 },
        };
        try socket.poll(fds[0..(if (stdin_open) @as(usize, 2) else 1)], -1);

        if ((fds[0].revents & socket.poll_in) != 0) {
            const frame = ws.readFrame(fd, false, &frame_buffer) catch |err| {
                if (err == error.ProtocolError) ws.sendClose(fd, io, 1002, true);
                if (err == error.MessageTooLarge) ws.sendClose(fd, io, 1009, true);
                if (err == error.EndOfStream) socket.print("Peer disconnected.\n");
                return err;
            };
            switch (frame.opcode) {
                .continuation, .text => {
                    const message_text = incoming.append(&message, frame) catch |err| {
                        ws.sendClose(fd, io, if (err == error.MessageTooLarge) 1009 else 1002, true);
                        return err;
                    };
                    if (message_text) |received| {
                        if (!std.unicode.utf8ValidateSlice(received)) {
                            ws.sendClose(fd, io, 1007, true);
                            return error.InvalidUtf8;
                        }
                        if (std.mem.indexOfScalar(u8, received, '\n')) |split| {
                            socket.print(received[0..split]);
                            socket.print(": ");
                            socket.print(received[split + 1 ..]);
                        } else socket.print(received);
                        socket.print("\n");
                    }
                },
                .binary => {
                    ws.sendClose(fd, io, 1003, true);
                    return error.UnsupportedBinary;
                },
                .close => {
                    if (frame.payload.len == 1) {
                        ws.sendClose(fd, io, 1002, true);
                        return error.ProtocolError;
                    }
                    ws.sendFrame(fd, io, .close, frame.payload, true) catch {};
                    socket.print("Peer closed the connection.\n");
                    return;
                },
                .ping => try ws.sendFrame(fd, io, .pong, frame.payload, true),
                .pong => {},
                else => {
                    ws.sendClose(fd, io, 1002, true);
                    return error.ProtocolError;
                },
            }
        } else if (fds[0].revents != 0) {
            socket.print("Peer disconnected.\n");
            return;
        }

        if (stdin_open and (fds[1].revents & socket.poll_in) != 0) {
            var input: [1024]u8 = undefined;
            const count = try socket.readStdin(&input);
            if (count == 0) {
                stdin_open = false;
                continue;
            }
            for (input[0..count]) |byte| {
                if (byte != '\n') {
                    if (line_too_long) continue;
                    if (line_len == line.len) {
                        socket.print("Line too long (maximum 4000 bytes).\n");
                        line_too_long = true;
                        continue;
                    }
                    line[line_len] = byte;
                    line_len += 1;
                    continue;
                }

                const line_text = std.mem.trimEnd(u8, line[0..line_len], "\r");
                line_len = 0;
                if (line_too_long) {
                    line_too_long = false;
                    continue;
                }
                if (line_text.len == 0) continue;
                if (std.mem.eql(u8, line_text, "/quit")) {
                    ws.sendClose(fd, io, 1000, true);
                    return;
                }
                var payload_buffer: [4096]u8 = undefined;
                const payload = try std.fmt.bufPrint(&payload_buffer, "Terminal\n{s}", .{line_text});
                try ws.sendFrame(fd, io, .text, payload, true);
            }
        } else if (stdin_open and fds[1].revents != 0) {
            stdin_open = false;
        }
    }
}

/// Dispatch `serve` or `connect` with an optional port from CLI arguments.
pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const command = args.next() orelse {
        usage();
        return;
    };
    const port_text = args.next();
    const limit_text = args.next();
    const serving = std.mem.eql(u8, command, "serve");
    if (args.next() != null or (!serving and limit_text != null)) {
        usage();
        return error.BadArguments;
    }
    const port = try parsePort(port_text);
    if (serving) {
        const limit = try parseConnectionLimit(limit_text);
        return server.serve(port, limit, init.io);
    }
    if (std.mem.eql(u8, command, "connect")) return connect(port, init.io);
    usage();
    return error.BadArguments;
}

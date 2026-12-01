const std = @import("std");
const http = @import("http");
const socket = @import("socket");
const ws = @import("websocket");
const server = @import("server");

/// Print the supported commands and the default connection settings.
fn usage() void {
    socket.print("Usage: zig-ws serve [port] | connect [port]\nDefault port: 9001. Type a line and press Enter to send; /quit closes the chat.\n");
}

/// Read an HTTP response header block into `buffer`, stopping at its terminator.
/// The returned slice borrows from `buffer`.
fn readHeaders(fd: socket.fd_t, buffer: []u8) ![]const u8 {
    var len: usize = 0;
    while (len < buffer.len) {
        var byte: [1]u8 = undefined;
        try socket.readExact(fd, &byte);
        buffer[len] = byte[0];
        len += 1;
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
    if (!std.mem.startsWith(u8, response, "HTTP/1.1 101 Switching Protocols\r\n")) return error.UpgradeRejected;
    const actual = http.headerValue(response, "Sec-WebSocket-Accept") orelse return error.UpgradeRejected;
    const expected = http.acceptKey(&key);
    if (!std.mem.eql(u8, actual, &expected)) return error.BadHandshake;
    const upgrade = http.headerValue(response, "Upgrade") orelse return error.BadHandshake;
    if (!std.ascii.eqlIgnoreCase(upgrade, "websocket")) return error.BadHandshake;
    socket.print("Connected. Type messages; /quit exits.\n");
    try chat(fd, io);
}

/// Exchange terminal input and WebSocket messages until either side closes.
/// Outgoing frames are masked because this process is always the client.
fn chat(fd: socket.fd_t, io: std.Io) !void {
    var line: [4000]u8 = undefined;
    var line_len: usize = 0;
    var frame_buffer: [ws.max_message_bytes]u8 = undefined;
    var message: [ws.max_message_bytes]u8 = undefined;
    var message_len: usize = 0;
    var fragmented = false;
    var stdin_open = true;

    while (true) {
        var fds = [2]socket.PollFd{
            .{ .fd = fd, .events = socket.poll_in, .revents = 0 },
            .{ .fd = 0, .events = socket.poll_in, .revents = 0 },
        };
        try socket.poll(fds[0..(if (stdin_open) @as(usize, 2) else 1)]);

        if ((fds[0].revents & socket.poll_in) != 0) {
            const frame = ws.readFrame(fd, false, &frame_buffer) catch |err| {
                if (err == error.ProtocolError) ws.sendClose(fd, io, 1002, true);
                if (err == error.MessageTooLarge) ws.sendClose(fd, io, 1009, true);
                if (err == error.EndOfStream) socket.print("Peer disconnected.\n");
                return err;
            };
            switch (frame.opcode) {
                0, 1 => {
                    if ((frame.opcode == 0 and !fragmented) or (frame.opcode == 1 and fragmented)) {
                        ws.sendClose(fd, io, 1002, true);
                        return error.ProtocolError;
                    }
                    if (message_len + frame.payload.len > message.len) {
                        ws.sendClose(fd, io, 1009, true);
                        return error.MessageTooLarge;
                    }
                    @memcpy(message[message_len..][0..frame.payload.len], frame.payload);
                    message_len += frame.payload.len;
                    fragmented = !frame.fin;
                    if (frame.fin) {
                        if (!std.unicode.utf8ValidateSlice(message[0..message_len])) {
                            ws.sendClose(fd, io, 1007, true);
                            return error.InvalidUtf8;
                        }
                        const received = message[0..message_len];
                        if (std.mem.indexOfScalar(u8, received, '\n')) |split| {
                            socket.print(received[0..split]);
                            socket.print(": ");
                            socket.print(received[split + 1 ..]);
                        } else socket.print(received);
                        socket.print("\n");
                        message_len = 0;
                    }
                },
                2 => {
                    ws.sendClose(fd, io, 1003, true);
                    return error.UnsupportedBinary;
                },
                8 => {
                    if (frame.payload.len == 1) {
                        ws.sendClose(fd, io, 1002, true);
                        return error.ProtocolError;
                    }
                    ws.sendFrame(fd, io, 8, frame.payload, true) catch {};
                    socket.print("Peer closed the connection.\n");
                    return;
                },
                9 => try ws.sendFrame(fd, io, 10, frame.payload, true),
                10 => {},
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
                if (byte == '\n') {
                    const text = std.mem.trimEnd(u8, line[0..line_len], "\r");
                    if (std.mem.eql(u8, text, "/quit")) {
                        ws.sendClose(fd, io, 1000, true);
                        return;
                    }
                    var payload_buffer: [4096]u8 = undefined;
                    const payload = try std.fmt.bufPrint(&payload_buffer, "Terminal\n{s}", .{text});
                    try ws.sendFrame(fd, io, 1, payload, true);
                    line_len = 0;
                } else {
                    if (line_len == line.len) {
                        socket.print("Line too long (maximum 4000 bytes).\n");
                        line_len = 0;
                    } else {
                        line[line_len] = byte;
                        line_len += 1;
                    }
                }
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
    if (args.next() != null) {
        usage();
        return error.BadArguments;
    }
    const port: u16 = if (port_text) |value| try std.fmt.parseInt(u16, value, 10) else 9001;
    if (port == 0) return error.InvalidPort;
    if (std.mem.eql(u8, command, "serve")) return server.serve(port, init.io);
    if (std.mem.eql(u8, command, "connect")) return connect(port, init.io);
    usage();
    return error.BadArguments;
}

test {
    _ = http;
    _ = server;
}

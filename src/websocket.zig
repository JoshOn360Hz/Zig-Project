const std = @import("std");
const socket = @import("socket");

pub const max_message_bytes = 65536;

pub const Frame = struct {
    fin: bool,
    opcode: u8,
    payload: []u8,
};

pub const ParsedFrame = struct {
    frame: Frame,
    consumed: usize,
};

/// Parse one frame from buffered bytes, returning null until it is complete.
/// The payload borrows from `bytes` and is unmasked in place when needed.
pub fn parseFrame(bytes: []u8, expect_mask: bool, max_payload: usize) !?ParsedFrame {
    if (bytes.len < 2) return null;
    if ((bytes[0] & 0x70) != 0) return error.ProtocolError;
    const fin = (bytes[0] & 0x80) != 0;
    const opcode = bytes[0] & 0x0f;
    const masked = (bytes[1] & 0x80) != 0;
    if (masked != expect_mask) return error.ProtocolError;

    var header_len: usize = 2;
    var length: u64 = bytes[1] & 0x7f;
    if (length == 126) {
        if (bytes.len < 4) return null;
        length = (@as(u64, bytes[2]) << 8) | bytes[3];
        if (length < 126) return error.ProtocolError;
        header_len = 4;
    } else if (length == 127) {
        if (bytes.len < 10) return null;
        if ((bytes[2] & 0x80) != 0) return error.ProtocolError;
        length = 0;
        for (bytes[2..10]) |byte| length = (length << 8) | byte;
        if (length < 65536) return error.ProtocolError;
        header_len = 10;
    }
    if (opcode >= 8 and (!fin or length > 125)) return error.ProtocolError;
    if (length > max_payload) return error.MessageTooLarge;

    const payload_len: usize = @intCast(length);
    const mask_len: usize = if (masked) 4 else 0;
    const payload_start = header_len + mask_len;
    if (bytes.len < payload_start + payload_len) return null;
    const payload = bytes[payload_start..][0..payload_len];
    if (masked) {
        const mask = bytes[header_len..][0..4];
        for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    }
    return .{
        .frame = .{ .fin = fin, .opcode = opcode, .payload = payload },
        .consumed = payload_start + payload_len,
    };
}

/// Read one complete frame from a socket into `buffer` for the terminal client.
/// The payload borrows from `buffer`; this call can block for the rest of a frame.
pub fn readFrame(fd: socket.fd_t, expect_mask: bool, buffer: []u8) !Frame {
    var header: [2]u8 = undefined;
    try socket.readExact(fd, &header);
    if ((header[0] & 0x70) != 0) return error.ProtocolError;
    const fin = (header[0] & 0x80) != 0;
    const opcode = header[0] & 0x0f;
    const masked = (header[1] & 0x80) != 0;
    if (masked != expect_mask) return error.ProtocolError;

    var length: u64 = header[1] & 0x7f;
    if (length == 126) {
        var ext: [2]u8 = undefined;
        try socket.readExact(fd, &ext);
        length = (@as(u64, ext[0]) << 8) | ext[1];
        if (length < 126) return error.ProtocolError;
    } else if (length == 127) {
        var ext: [8]u8 = undefined;
        try socket.readExact(fd, &ext);
        if ((ext[0] & 0x80) != 0) return error.ProtocolError;
        length = 0;
        for (ext) |byte| length = (length << 8) | byte;
        if (length < 65536) return error.ProtocolError;
    }
    if (opcode >= 8 and (!fin or length > 125)) return error.ProtocolError;
    if (length > buffer.len) return error.MessageTooLarge;

    var mask: [4]u8 = undefined;
    if (masked) try socket.readExact(fd, &mask);
    const payload = buffer[0..@intCast(length)];
    try socket.readExact(fd, payload);
    if (masked) {
        for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    }
    return .{ .fin = fin, .opcode = opcode, .payload = payload };
}

/// Send a final WebSocket frame, applying a random mask for client frames.
pub fn sendFrame(fd: socket.fd_t, io: std.Io, opcode: u8, payload: []const u8, masked: bool) !void {
    var header: [14]u8 = undefined;
    header[0] = 0x80 | opcode;
    var length: usize = 2;
    if (payload.len < 126) {
        header[1] = @intCast(payload.len);
    } else if (payload.len <= 65535) {
        header[1] = 126;
        header[2] = @intCast(payload.len >> 8);
        header[3] = @intCast(payload.len & 0xff);
        length = 4;
    } else {
        header[1] = 127;
        const n: u64 = @intCast(payload.len);
        for (0..8) |i| header[2 + i] = @intCast((n >> @intCast((7 - i) * 8)) & 0xff);
        length = 10;
    }
    if (masked) {
        header[1] |= 0x80;
        std.Io.randomSecure(io, header[length..][0..4]) catch return error.RandomFailed;
        length += 4;
    }
    try socket.writeAll(fd, header[0..length]);
    if (!masked) return socket.writeAll(fd, payload);

    const mask = header[length - 4 .. length];
    var chunk: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < payload.len) {
        const count = @min(chunk.len, payload.len - offset);
        for (0..count) |i| chunk[i] = payload[offset + i] ^ mask[(offset + i) % 4];
        try socket.writeAll(fd, chunk[0..count]);
        offset += count;
    }
}

/// Best-effort send a close frame with the supplied WebSocket status code.
pub fn sendClose(fd: socket.fd_t, io: std.Io, code: u16, masked: bool) void {
    const payload = [2]u8{ @intCast(code >> 8), @intCast(code & 0xff) };
    sendFrame(fd, io, 8, &payload, masked) catch {};
}

test "incremental masked text frame" {
    var bytes = [_]u8{ 0x81, 0x82, 1, 2, 3, 4, 'H' ^ 1, 'i' ^ 2 };
    try std.testing.expect((try parseFrame(bytes[0..5], true, 100)) == null);
    const parsed = (try parseFrame(&bytes, true, 100)).?;
    try std.testing.expectEqual(@as(usize, bytes.len), parsed.consumed);
    try std.testing.expectEqualStrings("Hi", parsed.frame.payload);
    try std.testing.expectError(error.ProtocolError, parseFrame(&bytes, false, 100));
}

test "reject oversized frame before payload arrives" {
    var bytes = [_]u8{ 0x81, 0xfe, 0x10, 0x00 };
    try std.testing.expectError(error.MessageTooLarge, parseFrame(&bytes, true, 100));
}

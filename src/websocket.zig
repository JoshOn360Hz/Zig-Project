const std = @import("std");
const socket = @import("socket");

pub const max_message_bytes = 65536;

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    payload: []u8,
};

pub const ParsedFrame = struct {
    frame: Frame,
    consumed: usize,
};

/// Reassembles potentially fragmented text frames in caller-owned storage.
pub const TextMessage = struct {
    used: usize = 0,
    fragmented: bool = false,

    // Called for text and continuation frames. The caller owns the storage.
    pub fn append(self: *TextMessage, buffer: []u8, frame: Frame) !?[]const u8 {
        if ((frame.opcode == .continuation) != self.fragmented) return error.ProtocolError;
        if (frame.payload.len > buffer.len - self.used) return error.MessageTooLarge;
        @memcpy(buffer[self.used..][0..frame.payload.len], frame.payload);
        self.used += frame.payload.len;
        self.fragmented = !frame.fin;
        if (self.fragmented) return null;

        const message = buffer[0..self.used];
        self.used = 0;
        return message;
    }
};

const Header = struct {
    fin: bool,
    opcode: Opcode,
    masked: bool,
    length: usize,
    payload_len: usize,
};

fn extendedLengthBytes(marker: u8) usize {
    return switch (marker) {
        126 => 2,
        127 => 8,
        else => 0,
    };
}

/// Read only fields that describe a frame; payload bytes are parsed separately.
fn parseHeader(bytes: []const u8, expect_mask: bool, max_payload: usize) !?Header {
    if (bytes.len < 2) return null;
    if ((bytes[0] & 0x70) != 0) return error.ProtocolError;
    const fin = (bytes[0] & 0x80) != 0;
    const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(bytes[0])));
    const masked = (bytes[1] & 0x80) != 0;
    if (masked != expect_mask) return error.ProtocolError;

    const marker = bytes[1] & 0x7f;
    const header_len = 2 + extendedLengthBytes(marker);
    if (bytes.len < header_len) return null;
    var length: u64 = marker;
    if (marker == 126) {
        length = std.mem.readInt(u16, bytes[2..4], .big);
        if (length < 126) return error.ProtocolError;
    } else if (marker == 127) {
        length = std.mem.readInt(u64, bytes[2..10], .big);
        if (length < 65536 or length >> 63 != 0) return error.ProtocolError;
    }
    if (@backingInt(opcode) >= 8 and (!fin or length > 125)) return error.ProtocolError;
    if (length > max_payload) return error.MessageTooLarge;
    return .{
        .fin = fin,
        .opcode = opcode,
        .masked = masked,
        .length = header_len,
        .payload_len = @intCast(length),
    };
}

fn applyMask(payload: []u8, mask: []const u8, offset: usize) void {
    for (payload, 0..) |*byte, i| byte.* ^= mask[(offset + i) % 4];
}

/// Parse one frame from buffered bytes. The payload borrows from the input.
pub fn parseFrame(bytes: []u8, expect_mask: bool, max_payload: usize) !?ParsedFrame {
    const header = (try parseHeader(bytes, expect_mask, max_payload)) orelse return null;
    const mask_len: usize = if (header.masked) 4 else 0;
    const payload_start = header.length + mask_len;
    if (bytes.len < payload_start or bytes.len - payload_start < header.payload_len) return null;

    const payload = bytes[payload_start..][0..header.payload_len];
    if (header.masked) applyMask(payload, bytes[header.length..payload_start], 0);

    return .{
        .frame = .{ .fin = header.fin, .opcode = header.opcode, .payload = payload },
        .consumed = payload_start + payload.len,
    };
}

/// Read one frame for the terminal, waiting for any bytes still missing.
pub fn readFrame(fd: socket.fd_t, expect_mask: bool, buffer: []u8) !Frame {
    var bytes: [10]u8 = undefined;
    try socket.readExact(fd, bytes[0..2]);
    const header_len = 2 + extendedLengthBytes(bytes[1] & 0x7f);
    const header = (try parseHeader(bytes[0..2], expect_mask, buffer.len)) orelse header: {
        try socket.readExact(fd, bytes[2..header_len]);
        break :header (try parseHeader(bytes[0..header_len], expect_mask, buffer.len)).?;
    };

    var mask: [4]u8 = undefined;
    if (header.masked) try socket.readExact(fd, &mask);
    const payload = buffer[0..header.payload_len];
    try socket.readExact(fd, payload);
    if (header.masked) applyMask(payload, &mask, 0);
    return .{ .fin = header.fin, .opcode = header.opcode, .payload = payload };
}

/// Send a final WebSocket frame, applying a random mask for client frames.
pub fn sendFrame(fd: socket.fd_t, io: std.Io, opcode: Opcode, payload: []const u8, masked: bool) !void {
    var header: [14]u8 = undefined;
    header[0] = 0x80 | @as(u8, @backingInt(opcode));
    var length: usize = 2;
    if (payload.len < 126) {
        header[1] = @intCast(payload.len);
    } else if (payload.len <= 65535) {
        header[1] = 126;
        std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
        length = 4;
    } else {
        header[1] = 127;
        std.mem.writeInt(u64, header[2..10], @intCast(payload.len), .big);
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
        const part = chunk[0..count];
        @memcpy(part, payload[offset..][0..count]);
        applyMask(part, mask, offset);
        try socket.writeAll(fd, part);
        offset += count;
    }
}

/// Best-effort send a close frame with the supplied WebSocket status code.
pub fn sendClose(fd: socket.fd_t, io: std.Io, code: u16, masked: bool) void {
    var payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &payload, code, .big);
    sendFrame(fd, io, .close, &payload, masked) catch {};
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

test "64-bit frame length must be complete and use the shortest encoding" {
    var bytes = [_]u8{ 0x81, 127, 0, 0, 0, 0, 0, 1, 0, 0 };
    try std.testing.expect((try parseFrame(bytes[0..9], false, 4096)) == null);
    try std.testing.expectError(error.MessageTooLarge, parseFrame(&bytes, false, 4096));
    try std.testing.expect((try parseFrame(&bytes, false, 65536)) == null);
    bytes[7] = 0;
    try std.testing.expectError(error.ProtocolError, parseFrame(&bytes, false, 65536));
}

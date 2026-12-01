const std = @import("std");

pub const max_header_bytes = 8192;
const magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Request = struct {
    path: []const u8,
    key: ?[]const u8,
    upgrade: bool,
};

/// Find a case-insensitive HTTP header name and return its trimmed value.
/// The returned slice borrows from `headers`.
pub fn headerValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

/// Check for a case-insensitive token in a comma-separated HTTP header value.
fn hasToken(value: []const u8, token: []const u8) bool {
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

/// Parse a GET request and validate any WebSocket upgrade fields.
/// `path` and `key` in the result borrow from `headers`.
pub fn parseRequest(headers: []const u8) !Request {
    const end = std.mem.indexOf(u8, headers, "\r\n") orelse return error.BadRequest;
    const line = headers[0..end];
    var words = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, words.next() orelse return error.BadRequest, "GET")) return error.BadRequest;
    const path = words.next() orelse return error.BadRequest;
    if (!std.mem.eql(u8, words.next() orelse return error.BadRequest, "HTTP/1.1")) return error.BadRequest;
    if (words.next() != null) return error.BadRequest;
    if (path.len == 0 or path[0] != '/') return error.BadRequest;

    const upgrade = if (headerValue(headers, "Upgrade")) |v| hasToken(v, "websocket") else false;
    const connection = if (headerValue(headers, "Connection")) |v| hasToken(v, "Upgrade") else false;
    const version = headerValue(headers, "Sec-WebSocket-Version") orelse "";
    const key = headerValue(headers, "Sec-WebSocket-Key");
    if (upgrade or connection or key != null) {
        if (!upgrade or !connection or !std.mem.eql(u8, version, "13") or key == null) return error.BadUpgrade;
        var decoded: [16]u8 = undefined;
        if ((std.base64.standard.Decoder.calcSizeForSlice(key.?) catch return error.BadUpgrade) != 16) return error.BadUpgrade;
        std.base64.standard.Decoder.decode(&decoded, key.?) catch return error.BadUpgrade;
    }
    return .{ .path = path, .key = if (upgrade) key else null, .upgrade = upgrade };
}

/// Compute the base64 WebSocket accept value from a client's handshake key.
pub fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(magic);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var encoded: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, &digest);
    return encoded;
}

test "RFC 6455 handshake example" {
    const accept = acceptKey("dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
}

test "parse upgrade request with mixed-case token headers" {
    const request = try parseRequest("GET /ws HTTP/1.1\r\nConnection: keep-alive, Upgrade\r\nUpgrade: WebSocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n");
    try std.testing.expectEqualStrings("/ws", request.path);
    try std.testing.expect(request.upgrade);
    try std.testing.expectError(error.BadUpgrade, parseRequest("GET /ws HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 12\r\n\r\n"));
}

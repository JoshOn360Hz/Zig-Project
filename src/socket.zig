const std = @import("std");
const c = std.c;

/// Bind libc's socket call for opening the listener and terminal connection.
extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
/// Close a file descriptor through libc.
extern "c" fn close(fd: c_int) c_int;

pub const fd_t = c_int;
pub const PollFd = c.pollfd;
pub const poll_in = c.POLL.IN;

const loopback_ipv4 = 0x7f000001;

/// Build a loopback IPv4 address with the port in network byte order.
fn address(port: u16) c.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, loopback_ipv4),
    };
}

/// Prevent socket writes from raising SIGPIPE on platforms that support the option.
fn noSigpipe(fd: fd_t) void {
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const enabled: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &enabled, @sizeOf(c_int));
    }
}

fn openTcp() !fd_t {
    const fd = socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    return fd;
}

/// Bind a TCP listener to 127.0.0.1 and start accepting connections.
pub fn listen(port: u16) !fd_t {
    const fd = try openTcp();
    errdefer closeSocket(fd);
    const enabled: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &enabled, @sizeOf(c_int));
    noSigpipe(fd);
    var addr = address(port);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.BindFailed;
    if (c.listen(fd, 8) < 0) return error.ListenFailed;
    return fd;
}

/// Accept one peer and configure it for safe socket writes.
pub fn accept(fd: fd_t) !fd_t {
    const peer = c.accept(fd, null, null);
    if (peer < 0) return error.AcceptFailed;
    noSigpipe(peer);
    return peer;
}

/// Open a TCP connection to the loopback listener at `port`.
pub fn connect(port: u16) !fd_t {
    const fd = try openTcp();
    errdefer closeSocket(fd);
    var addr = address(port);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.ConnectFailed;
    noSigpipe(fd);
    return fd;
}

/// Close a socket descriptor, ignoring close errors during cleanup.
pub fn closeSocket(fd: fd_t) void {
    _ = close(fd);
}

/// Receive currently available bytes; zero means the peer closed the socket.
pub fn read(fd: fd_t, buffer: []u8) !usize {
    const count = c.recv(fd, buffer.ptr, buffer.len, 0);
    if (count < 0) return error.ReadFailed;
    return @intCast(count);
}

/// Fill `buffer` from the socket or fail if the peer closes early.
pub fn readExact(fd: fd_t, buffer: []u8) !void {
    var offset: usize = 0;
    while (offset < buffer.len) {
        const count = try read(fd, buffer[offset..]);
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

/// Send every byte, retrying short writes and suppressing SIGPIPE where supported.
pub fn writeAll(fd: fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const flags: c_uint = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
        const count = c.send(fd, bytes[offset..].ptr, bytes.len - offset, flags);
        if (count <= 0) return error.WriteFailed;
        offset += @intCast(count);
    }
}

/// Wait for events up to `timeout_ms`. A negative timeout waits indefinitely.
pub fn poll(fds: []PollFd, timeout_ms: c_int) !void {
    if (c.poll(fds.ptr, @intCast(fds.len), timeout_ms) < 0) return error.PollFailed;
}

/// Read available bytes from standard input for the terminal client.
pub fn readStdin(buffer: []u8) !usize {
    const count = c.read(0, buffer.ptr, buffer.len);
    if (count < 0) return error.ReadFailed;
    return @intCast(count);
}

/// Write bytes to standard output, stopping on a write failure.
pub fn print(bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = c.write(1, bytes[offset..].ptr, bytes.len - offset);
        if (count <= 0) return;
        offset += @intCast(count);
    }
}

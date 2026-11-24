const std = @import("std");
const c = std.c;

extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern "c" fn close(fd: c_int) c_int;

pub const fd_t = c_int;
pub const PollFd = c.pollfd;
pub const poll_in = c.POLL.IN;

fn address(port: u16) c.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
}

fn noSigpipe(fd: fd_t) void {
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const enabled: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &enabled, @sizeOf(c_int));
    }
}

pub fn listen(port: u16) !fd_t {
    const fd = socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer closeSocket(fd);
    const enabled: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &enabled, @sizeOf(c_int));
    noSigpipe(fd);
    var addr = address(port);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.BindFailed;
    if (c.listen(fd, 8) < 0) return error.ListenFailed;
    return fd;
}

pub fn accept(fd: fd_t) !fd_t {
    const peer = c.accept(fd, null, null);
    if (peer < 0) return error.AcceptFailed;
    noSigpipe(peer);
    return peer;
}

pub fn connect(port: u16) !fd_t {
    const fd = socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer closeSocket(fd);
    var addr = address(port);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.ConnectFailed;
    noSigpipe(fd);
    return fd;
}

pub fn closeSocket(fd: fd_t) void {
    _ = close(fd);
}

pub fn read(fd: fd_t, buffer: []u8) !usize {
    const count = c.recv(fd, buffer.ptr, buffer.len, 0);
    if (count < 0) return error.ReadFailed;
    return @intCast(count);
}

pub fn readExact(fd: fd_t, buffer: []u8) !void {
    var offset: usize = 0;
    while (offset < buffer.len) {
        const count = try read(fd, buffer[offset..]);
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

pub fn writeAll(fd: fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const flags: c_uint = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
        const count = c.send(fd, bytes[offset..].ptr, bytes.len - offset, flags);
        if (count <= 0) return error.WriteFailed;
        offset += @intCast(count);
    }
}

pub fn poll(fds: []PollFd) !void {
    if (c.poll(fds.ptr, @intCast(fds.len), -1) < 0) return error.PollFailed;
}

pub fn readStdin(buffer: []u8) !usize {
    const count = c.read(0, buffer.ptr, buffer.len);
    if (count < 0) return error.ReadFailed;
    return @intCast(count);
}

pub fn print(bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = c.write(1, bytes[offset..].ptr, bytes.len - offset);
        if (count <= 0) return;
        offset += @intCast(count);
    }
}

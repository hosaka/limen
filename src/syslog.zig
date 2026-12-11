const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");
const test_support = @import("test_support.zig");

pub const socket_path = "/dev/log";

pub const Severity = enum(u3) { err = 3, info = 6 };

const facility_user: u8 = 1;

// The receiver stamps each line when it takes it, and an RFC 3164 timestamp would have to be local time, which
// limen has no zone for.
pub fn formatMessage(w: *Io.Writer, pid: i32, severity: Severity, command: []const u8, outcome: []const u8) Io.Writer.Error!void {
    try w.print("<{d}>limen[{d}]: ", .{ facility_user * 8 + @backingInt(severity), pid });
    try writeOneLine(w, command);
    try w.writeAll(": ");
    try writeOneLine(w, outcome);
}

fn writeOneLine(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| try w.writeByte(if (c == '\n') ' ' else c);
}

const SendError = error{ FileNotFound, ConnectionRefused, WouldBlock, AccessDenied, NameTooLong, Unexpected };

const AttemptError = SendError || error{WrongType};

/// Sends without ever waiting, so that a logger that has stalled cannot hold up a kernel hook.
pub fn send(socket: []const u8, message: []const u8) SendError!void {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (socket.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..socket.len], socket);
    const addr_len: linux.socklen_t = @intCast(@sizeOf(linux.sa_family_t) + socket.len + 1);

    sendOn(linux.SOCK.DGRAM, &addr, addr_len, message, "") catch |err| switch (err) {
        // A stream socket refuses a datagram connect, and glibc then retries as a stream with a NUL after the line.
        error.WrongType => return sendOn(linux.SOCK.STREAM, &addr, addr_len, message, "\x00") catch |retry| switch (retry) {
            error.WrongType => error.Unexpected,
            else => |other| other,
        },
        else => |other| return other,
    };
}

fn sendOn(
    sock_type: u32,
    addr: *const linux.sockaddr.un,
    addr_len: linux.socklen_t,
    message: []const u8,
    terminator: []const u8,
) AttemptError!void {
    const created = linux.socket(linux.AF.UNIX, sock_type | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(created) != .SUCCESS) return failure(linux.errno(created));
    const fd: i32 = @intCast(created);
    defer _ = linux.close(fd);

    const connected = linux.connect(fd, addr, addr_len);
    if (linux.errno(connected) != .SUCCESS) return failure(linux.errno(connected));
    try sendAll(fd, message);
    try sendAll(fd, terminator);
}

fn sendAll(fd: i32, bytes: []const u8) AttemptError!void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => sent += rc,
            .INTR => {},
            else => |errno| return failure(errno),
        }
    }
}

fn failure(errno: linux.E) AttemptError {
    return switch (errno) {
        .NOENT => error.FileNotFound,
        .CONNREFUSED => error.ConnectionRefused,
        .AGAIN => error.WouldBlock,
        .ACCES => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        .PROTOTYPE => error.WrongType,
        else => error.Unexpected,
    };
}

fn expectMessage(expected: []const u8, pid: i32, severity: Severity, command: []const u8, outcome: []const u8) !void {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try formatMessage(&w, pid, severity, command, outcome);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "formatMessage" {
    try expectMessage("<14>limen[42]: sync: limine.conf unchanged", 42, .info, "sync", "limine.conf unchanged");
    try expectMessage("<11>limen[42]: capture: error: a b", 42, .err, "capture", "error: a\nb");
}

test "send delivers one datagram" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try test_support.tmpSocketPath(&tmp, &path_buf);
    const server = try test_support.bindSocket(path, linux.SOCK.DGRAM);
    defer _ = linux.close(server);

    try send(path, "<14>limen[1]: sync: ok");
    var received: [64]u8 = undefined;
    const len = linux.recvfrom(server, &received, received.len, linux.MSG.DONTWAIT, null, null);
    try testing.expectEqual(.SUCCESS, linux.errno(len));
    try testing.expectEqualStrings("<14>limen[1]: sync: ok", received[0..len]);
}

test "send retries a stream socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try test_support.tmpSocketPath(&tmp, &path_buf);
    const server = try test_support.bindSocket(path, linux.SOCK.STREAM);
    defer _ = linux.close(server);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(server, 1)));

    try send(path, "<14>limen[1]: sync: ok");
    const accepted = linux.accept(server, null, null);
    try testing.expectEqual(.SUCCESS, linux.errno(accepted));
    defer _ = linux.close(@intCast(accepted));
    var received: [64]u8 = undefined;
    const len = linux.read(@intCast(accepted), &received, received.len);
    try testing.expectEqual(.SUCCESS, linux.errno(len));
    try testing.expectEqualStrings("<14>limen[1]: sync: ok\x00", received[0..len]);
}

test "send to a socket nobody receives on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try test_support.tmpSocketPath(&tmp, &path_buf);
    const server = try test_support.bindSocket(path, linux.SOCK.DGRAM);
    _ = linux.close(server);

    try testing.expectError(error.ConnectionRefused, send(path, "x"));
}

test "send to a missing socket" {
    try testing.expectError(error.FileNotFound, send("/nonexistent/limen-test/log", "x"));
}

test "send to a path that does not fit a socket address" {
    const long_path: [120]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, send(&long_path, "x"));
}

test "send does not wait for a full receiver" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try test_support.tmpSocketPath(&tmp, &path_buf);
    const server = try test_support.bindSocket(path, linux.SOCK.DGRAM);
    defer _ = linux.close(server);

    const message: [1024]u8 = @splat('x');
    for (0..100000) |_| {
        send(path, &message) catch |err| return testing.expectEqual(error.WouldBlock, err);
    }
    return error.TestExpectedWouldBlock;
}

test "fuzz: a syslog message is one line with its priority" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzMessage, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzMessage(_: void, smith: *testing.Smith) anyerror!void {
    const severity = smith.value(Severity);
    const pid = smith.value(i32);
    var command_buf: [16]u8 = undefined;
    const command = command_buf[0..smith.slice(&command_buf)];
    var outcome_buf: [256]u8 = undefined;
    const outcome = fuzz_support.lines(smith, &outcome_buf, &.{ "error: a", "b", "limine.conf unchanged", "\n", "x\ny" });

    var message: Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try formatMessage(&message.writer, pid, severity, command, outcome);

    const text = message.written();
    try testing.expect(text[0] == '<');
    try testing.expect(std.mem.findScalar(u8, text, '\n') == null);
    const expected_outcome = try testing.allocator.dupe(u8, outcome);
    defer testing.allocator.free(expected_outcome);
    std.mem.replaceScalar(u8, expected_outcome, '\n', ' ');
    try testing.expect(std.mem.endsWith(u8, text, expected_outcome));
}

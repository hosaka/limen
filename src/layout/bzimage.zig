const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const test_support = @import("../test_support.zig");
const fuzz_support = @import("../fuzz_support.zig");

/// Covers any 16-bit version string offset plus the string itself.
pub const head_len: usize = 0x10400;

const magic_at = 0x202;
const protocol_at = 0x206;
const offset_at = 0x20E;
const min_protocol = 0x0200;
const max_version_len = 64;

fn u16At(head: []const u8, at: usize) ?u16 {
    if (head.len < at + 2) return null;
    return std.mem.readInt(u16, head[at..][0..2], .little);
}

/// The first word of the version string that the x86 boot header points at.
pub fn kernelVersion(head: []const u8) ?[]const u8 {
    if (head.len < magic_at + 4 or !std.mem.eql(u8, head[magic_at..][0..4], "HdrS")) return null;
    if ((u16At(head, protocol_at) orelse return null) < min_protocol) return null;
    const offset = u16At(head, offset_at) orelse return null;
    if (offset == 0) return null;
    const start: usize = 0x200 + @as(usize, offset);
    if (start >= head.len) return null;
    const rest = head[start..];
    const end = std.mem.findAny(u8, rest, " \x00") orelse rest.len;
    const found = rest[0..end];
    if (found.len == 0 or found.len > max_version_len) return null;
    for (found) |byte| {
        if (byte < 0x21 or byte > 0x7e or byte == '/') return null;
    }
    return found;
}

fn arena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "the version is the first word of the header's version string" {
    var state = arena();
    defer state.deinit();
    const image = try test_support.bzImage(state.allocator(), "7.3.8-arch1-1");
    try testing.expectEqualStrings("7.3.8-arch1-1", kernelVersion(image).?);
}

test "no version without the HdrS magic, before protocol 2.00, or out of range" {
    var state = arena();
    defer state.deinit();
    const image = try test_support.bzImage(state.allocator(), "7.3.8-arch1-1");

    const no_magic = try state.allocator().dupe(u8, image);
    no_magic[magic_at] = 0;
    try testing.expect(kernelVersion(no_magic) == null);

    const old = try state.allocator().dupe(u8, image);
    std.mem.writeInt(u16, old[protocol_at..][0..2], 0x01FF, .little);
    try testing.expect(kernelVersion(old) == null);

    const past_end = try state.allocator().dupe(u8, image);
    std.mem.writeInt(u16, past_end[offset_at..][0..2], 0xFFFF, .little);
    try testing.expect(kernelVersion(past_end[0..0x600]) == null);

    const zero = try state.allocator().dupe(u8, image);
    std.mem.writeInt(u16, zero[offset_at..][0..2], 0, .little);
    try testing.expect(kernelVersion(zero) == null);

    try testing.expect(kernelVersion("") == null);
}

test "a version is 1 to 64 printable bytes without a slash" {
    var state = arena();
    defer state.deinit();
    const long: [65]u8 = @splat('a');
    const cases = [_]struct { version: []const u8, expected: ?[]const u8 }{
        .{ .version = "", .expected = null },
        .{ .version = "a/b", .expected = null },
        .{ .version = &long, .expected = null },
        .{ .version = "6.18.67_1", .expected = "6.18.67_1" },
    };
    for (cases) |case| {
        const image = try test_support.bzImage(state.allocator(), case.version);
        const found = kernelVersion(image);
        if (case.expected) |expected| {
            try testing.expectEqualStrings(expected, found.?);
        } else {
            try testing.expect(found == null);
        }
    }
}

test "fuzz: kernel version from a boot header" {
    var state = arena();
    defer state.deinit();
    try testing.fuzz({}, fuzzKernelVersion, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzKernelVersion(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [0x700]u8 = undefined;
    const len = smith.slice(&buf);
    if (smith.value(bool) and len > 0x510) {
        @memcpy(buf[magic_at..][0..4], "HdrS");
        std.mem.writeInt(u16, buf[protocol_at..][0..2], 0x020F, .little);
        std.mem.writeInt(u16, buf[offset_at..][0..2], 0x0300, .little);
    }
    const head = buf[0..len];
    const found = kernelVersion(head) orelse return;
    try testing.expect(found.len > 0);
    try testing.expect(found.len <= max_version_len);
    try testing.expect(@intFromPtr(found.ptr) >= @intFromPtr(head.ptr));
    try testing.expect(@intFromPtr(found.ptr) + found.len <= @intFromPtr(head.ptr) + head.len);
    try testing.expect(std.mem.findAny(u8, found, " \x00/") == null);
}

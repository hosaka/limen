const std = @import("std");
const testing = std.testing;
const test_support = @import("test_support.zig");
const fuzz_support = @import("fuzz_support.zig");

/// Limine reserves this string in its binaries for the config checksum, so it identifies them.
pub const marker = "++CONFIG_B2SUM_SIGNATURE++";

const pe_offset_at = 0x3C;
const signature = "PE\x00\x00";

/// The COFF machine type of a Limine EFI binary, or null for any other file.
pub fn limineMachine(bytes: []const u8) ?u16 {
    if (bytes.len < pe_offset_at + 4 or !std.mem.eql(u8, bytes[0..2], "MZ")) return null;
    const pe_at: usize = std.mem.readInt(u32, bytes[pe_offset_at..][0..4], .little);
    const end = std.math.add(usize, pe_at, signature.len + 2) catch return null;
    if (end > bytes.len or !std.mem.eql(u8, bytes[pe_at..][0..signature.len], signature)) return null;
    if (std.mem.find(u8, bytes, marker) == null) return null;
    return std.mem.readInt(u16, bytes[pe_at + signature.len ..][0..2], .little);
}

fn arena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "a Limine binary gives its CPU type" {
    var state = arena();
    defer state.deinit();
    const x64 = try test_support.peImage(state.allocator(), 0x8664, true, "v1");
    try testing.expectEqual(@as(?u16, 0x8664), limineMachine(x64));
    const aa64 = try test_support.peImage(state.allocator(), 0xaa64, true, "v1");
    try testing.expectEqual(@as(?u16, 0xaa64), limineMachine(aa64));
}

test "a PE image without the marker is not Limine" {
    var state = arena();
    defer state.deinit();
    const shim = try test_support.peImage(state.allocator(), 0x8664, false, "shim");
    try testing.expect(limineMachine(shim) == null);
}

test "no CPU type without MZ or with the PE header outside the file" {
    var state = arena();
    defer state.deinit();
    const image = try test_support.peImage(state.allocator(), 0x8664, true, "v1");

    try testing.expect(limineMachine(marker) == null);

    const swapped = try state.allocator().dupe(u8, image);
    @memcpy(swapped[0..2], "ZM");
    try testing.expect(limineMachine(swapped) == null);

    const far = try state.allocator().dupe(u8, image);
    std.mem.writeInt(u32, far[pe_offset_at..][0..4], 0xFFFF_FFF0, .little);
    try testing.expect(limineMachine(far) == null);

    try testing.expect(limineMachine(image[0..0x3B]) == null);
}

test "no CPU type when the machine field runs past the end" {
    var state = arena();
    defer state.deinit();
    const image = try test_support.peImage(state.allocator(), 0x8664, true, "v1");
    for ([_][]const u8{ signature ++ "x", signature }) |tail| {
        const truncated = try std.mem.concat(state.allocator(), u8, &.{ image, tail });
        std.mem.writeInt(u32, truncated[pe_offset_at..][0..4], @intCast(image.len), .little);
        try testing.expect(limineMachine(truncated) == null);
    }
}

test "fuzz: Limine binary recognition" {
    var state = arena();
    defer state.deinit();
    try testing.fuzz({}, fuzzLimineMachine, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzLimineMachine(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [0x200]u8 = undefined;
    const len = smith.slice(&buf);
    if (len >= 0x80 and smith.value(bool)) {
        @memcpy(buf[0..2], "MZ");
        const pe_at = smith.valueRangeAtMost(u32, 0, @intCast(len));
        std.mem.writeInt(u32, buf[pe_offset_at..][0..4], pe_at, .little);
        if (pe_at + 4 <= len and smith.value(bool)) @memcpy(buf[pe_at..][0..signature.len], signature);
        if (smith.value(bool) and len >= 0x40 + marker.len) @memcpy(buf[len - marker.len ..][0..marker.len], marker);
    }
    const bytes = buf[0..len];
    const machine = limineMachine(bytes) orelse return;
    try testing.expectEqualStrings("MZ", bytes[0..2]);
    const pe_at: usize = std.mem.readInt(u32, bytes[pe_offset_at..][0..4], .little);
    try testing.expect(pe_at + 6 <= bytes.len);
    try testing.expectEqualStrings(signature, bytes[pe_at..][0..signature.len]);
    try testing.expect(std.mem.find(u8, bytes, marker) != null);
    try testing.expectEqual(std.mem.readInt(u16, bytes[pe_at + signature.len ..][0..2], .little), machine);
}

const std = @import("std");
const testing = std.testing;
const config = @import("config.zig");
const layout = @import("layout.zig");

const mib: u64 = 1024 * 1024;

// Twice the largest pair, because a new kernel must fit on the ESP next to the old one while the old one is still in place.
pub fn bytes(r: config.Reserve, largest: layout.Sizes) u64 {
    return switch (r) {
        .mib => |value| @as(u64, value) * mib,
        .auto => 2 * (largest.vmlinuz + largest.initramfs),
    };
}

test "auto reserve is twice the largest vmlinuz and the largest initramfs together" {
    const largest: layout.Sizes = .{ .vmlinuz = 16 * mib, .initramfs = 116 * mib };
    try testing.expectEqual(@as(u64, 264 * mib), bytes(.auto, largest));
    try testing.expectEqual(@as(u64, 300 * mib), bytes(.{ .mib = 300 }, largest));
}

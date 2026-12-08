const std = @import("std");
const testing = std.testing;
const config = @import("config.zig");
const layout = @import("layout.zig");

const mib: u64 = 1024 * 1024;

// Twice the largest pair, because a new kernel must fit on the ESP next to the old one while the old one is still in place.
pub fn bytes(r: config.Reserve, d: layout.Discovery) u64 {
    switch (r) {
        .mib => |value| return @as(u64, value) * mib,
        .auto => {},
    }
    var largest_vmlinuz: u64 = 0;
    var largest_initramfs: u64 = 0;
    for ([_][]const layout.Kernel{ d.kernels, d.skipped }) |group| {
        for (group) |kernel| {
            largest_vmlinuz = @max(largest_vmlinuz, kernel.vmlinuz.size);
            if (kernel.initramfs) |initramfs| largest_initramfs = @max(largest_initramfs, initramfs.size);
        }
    }
    return 2 * (largest_vmlinuz + largest_initramfs);
}

test "auto reserve is twice the largest vmlinuz plus the largest initramfs" {
    const d: layout.Discovery = .{
        .kernels = &.{
            .{ .version = "6.18.67_1", .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 15 * mib }, .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 116 * mib } },
            .{ .version = "6.18.66_1", .vmlinuz = .{ .name = "vmlinuz-6.18.66_1", .size = 14 * mib }, .initramfs = null },
        },
        .skipped = &.{
            .{ .version = "6.18.25_1", .vmlinuz = .{ .name = "vmlinuz-6.18.25_1", .size = 16 * mib }, .initramfs = null },
        },
    };
    try testing.expectEqual(@as(u64, 264 * mib), bytes(.auto, d));
    try testing.expectEqual(@as(u64, 300 * mib), bytes(.{ .mib = 300 }, d));
}

const std = @import("std");
const testing = std.testing;
const dracut = @import("initramfs/dracut.zig");

pub fn overlayParams() []const []const u8 {
    return dracut.overlay_params;
}

test "overlay parameters come from the active generator" {
    try testing.expectEqual(@as(usize, 1), overlayParams().len);
    try testing.expectEqualStrings("rd.overlay=1", overlayParams()[0]);
}

test {
    _ = dracut;
}

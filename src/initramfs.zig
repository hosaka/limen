const std = @import("std");
const testing = std.testing;
const cmdline = @import("cmdline.zig");
const dracut = @import("initramfs/dracut.zig");
const image = @import("initramfs/image.zig");
const systemd = @import("initramfs/systemd.zig");

pub const Variant = enum { dracut, systemd };

/// Relative to the root. The overlay parameters follow the root and not the initramfs generator, because systemd's
/// volatile root works under either one.
pub const volatile_root = "usr/lib/systemd/systemd-volatile-root";

pub fn variant(has_volatile_root: bool) Variant {
    return if (has_volatile_root) .systemd else .dracut;
}

pub fn overlayParams(v: Variant) []const []const u8 {
    return switch (v) {
        .dracut => dracut.overlay_params,
        .systemd => systemd.overlay_params,
    };
}

pub const Check = union(enum) { ok, missing, unsupported: []const u8, malformed };

/// `builtin` is true when the kernel has the overlay module built in, which stands in for the module file.
pub fn judge(scan: image.Scan, builtin: bool) Check {
    return switch (scan) {
        .unsupported => |compression| .{ .unsupported = compression },
        .malformed => .malformed,
        .found => |found| if (found.volatile_root_unit and (found.overlay_module or builtin)) .ok else .missing,
    };
}

pub fn isOverlayCmdline(text: []const u8) bool {
    inline for (std.meta.tags(Variant)) |v| {
        if (cmdline.hasTokens(text, overlayParams(v)[0..1])) return true;
    }
    return false;
}

test "the dracut variant renders rd.overlay" {
    try testing.expectEqual(@as(usize, 1), overlayParams(.dracut).len);
    try testing.expectEqualStrings("rd.overlay=1", overlayParams(.dracut)[0]);
}

test "the systemd variant renders the volatile root" {
    const params = overlayParams(.systemd);
    try testing.expectEqual(@as(usize, 2), params.len);
    try testing.expectEqualStrings("systemd.volatile=overlay", params[0]);
    try testing.expectEqualStrings("systemd.mask=systemd-remount-fs.service", params[1]);
}

test "a root with the volatile root binary gets the systemd variant" {
    try testing.expectEqual(Variant.systemd, variant(true));
    try testing.expectEqual(Variant.dracut, variant(false));
}

test "either variant's first parameter marks an overlay cmdline" {
    try testing.expect(isOverlayCmdline("root=x rd.overlay=1"));
    try testing.expect(isOverlayCmdline("root=x systemd.volatile=overlay"));
    try testing.expect(!isOverlayCmdline("root=x rd.overlay=10"));
    try testing.expect(!isOverlayCmdline("root=x systemd.volatile=state"));
}

test "judge needs the unit and either the module or the built-in" {
    const both: image.Scan = .{ .found = .{ .volatile_root_unit = true, .overlay_module = true } };
    const unit: image.Scan = .{ .found = .{ .volatile_root_unit = true } };
    const module: image.Scan = .{ .found = .{ .overlay_module = true } };
    try testing.expectEqual(Check.ok, judge(both, false));
    try testing.expectEqual(Check.ok, judge(unit, true));
    try testing.expectEqual(Check.missing, judge(unit, false));
    try testing.expectEqual(Check.missing, judge(module, true));
    try testing.expectEqual(Check.missing, judge(.{ .found = .{} }, true));
}

test "judge passes an unreadable image on" {
    try testing.expectEqualStrings("xz", judge(.{ .unsupported = "xz" }, true).unsupported);
    try testing.expectEqual(Check.malformed, judge(.malformed, true));
}

test {
    _ = dracut;
    _ = image;
    _ = systemd;
}

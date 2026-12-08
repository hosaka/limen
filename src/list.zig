const std = @import("std");
const testing = std.testing;
const esp = @import("esp.zig");
const layout = @import("layout.zig");

const mib: u64 = 1024 * 1024;
const gib: u64 = 1024 * mib;

pub const Input = struct {
    booted_kernel: ?[]const u8,
    esp_display: []const u8,
    space: ?esp.Space,
    reserve_bytes: u64,
    conf_display: ?[]const u8,
    discovery: layout.Discovery,
};

pub fn formatSize(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    try formatSizeRounded(w, bytes, .nearest);
}

/// For a shortfall: rounding to the nearest unit would understate it, down to 0 below half a MiB.
pub fn formatSizeRoundedUp(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    try formatSizeRounded(w, bytes, .up);
}

const Rounding = enum { nearest, up };

fn divide(dividend: u128, divisor: u128, rounding: Rounding) u128 {
    return switch (rounding) {
        .nearest => (dividend + divisor / 2) / divisor,
        .up => (dividend + divisor - 1) / divisor,
    };
}

fn formatSizeRounded(w: *std.Io.Writer, bytes: u64, rounding: Rounding) std.Io.Writer.Error!void {
    if (bytes < gib) {
        return w.print("{d} MiB", .{divide(bytes, mib, rounding)});
    }
    const hundredths = divide(@as(u128, bytes) * 100, gib, rounding);
    try w.print("{d}.{d:0>2} GiB", .{ hundredths / 100, hundredths % 100 });
}

fn versionWidth(discovery: layout.Discovery) usize {
    var width: usize = 0;
    for ([_][]const layout.Kernel{ discovery.kernels, discovery.skipped }) |group| {
        for (group) |kernel| width = @max(width, kernel.version.len);
    }
    return width;
}

fn renderKernel(w: *std.Io.Writer, version: []const u8, width: usize, note: ?[]const u8) std.Io.Writer.Error!void {
    try w.print("  {s}", .{version});
    if (note) |text| {
        try w.splatByteAll(' ', width - version.len);
        try w.print("   {s}", .{text});
    }
    try w.writeByte('\n');
}

pub fn render(w: *std.Io.Writer, input: Input) std.Io.Writer.Error!void {
    try w.print("booted   {s}{s}\n", .{
        if (input.booted_kernel != null) "kernel " else "",
        input.booted_kernel orelse "unknown",
    });
    try w.print("esp      {s}: ", .{input.esp_display});
    if (input.space) |space| {
        try formatSize(w, space.free);
        try w.writeAll(" free of ");
        try formatSize(w, space.total);
    } else {
        try w.writeAll("free space unknown");
    }
    try w.writeAll(", reserve ");
    try formatSize(w, input.reserve_bytes);
    try w.writeByte('\n');
    if (input.conf_display) |conf| {
        try w.print("config   {s}\n", .{conf});
    } else {
        try w.print("config   none found in {s}\n", .{input.esp_display});
    }

    try w.writeAll("\nkernels\n");
    const width = versionWidth(input.discovery);
    for (input.discovery.kernels, 0..) |kernel, i| {
        try renderKernel(w, kernel.version, width, if (i == 0) "default" else null);
    }
    for (input.discovery.skipped) |kernel| {
        try renderKernel(w, kernel.version, width, "skipped (no modules)");
    }
}

const full_input: Input = .{
    .booted_kernel = "6.18.67_1",
    .esp_display = "/boot",
    .space = .{ .free = 3886945403, .total = 4 << 30 },
    .reserve_bytes = 262 * mib,
    .conf_display = "/boot/EFI/limine/limine.conf",
    .discovery = .{
        .kernels = &.{
            .{ .version = "6.18.67_1", .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 1 }, .initramfs = null },
            .{ .version = "6.18.66_1", .vmlinuz = .{ .name = "vmlinuz-6.18.66_1", .size = 1 }, .initramfs = null },
        },
        .skipped = &.{
            .{ .version = "6.18.25_1", .vmlinuz = .{ .name = "vmlinuz-6.18.25_1", .size = 1 }, .initramfs = null },
        },
    },
};

fn expectSize(comptime format: fn (*std.Io.Writer, u64) std.Io.Writer.Error!void, expected: []const u8, bytes: u64) !void {
    var buffer: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try format(&w, bytes);
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectList(expected: []const u8, input: Input) !void {
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, input);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "formatSize" {
    try expectSize(formatSize, "3.62 GiB", 3886945403);
    try expectSize(formatSize, "4.00 GiB", 4 << 30);
    try expectSize(formatSize, "262 MiB", 262 << 20);
    try expectSize(formatSize, "1 MiB", (1 << 20) + (1 << 20) * 4 / 10);
    try expectSize(formatSize, "0 MiB", 0);
}

test "formatSizeRoundedUp never shows less than the size" {
    try expectSize(formatSizeRoundedUp, "1 MiB", 1000);
    try expectSize(formatSizeRoundedUp, "2 MiB", (1 << 20) + (1 << 20) * 4 / 10);
    try expectSize(formatSizeRoundedUp, "262 MiB", 262 << 20);
    try expectSize(formatSizeRoundedUp, "1.01 GiB", (1 << 30) + 1);
    try expectSize(formatSizeRoundedUp, "4.00 GiB", 4 << 30);
    try expectSize(formatSizeRoundedUp, "0 MiB", 0);
}

test "render" {
    try expectList(
        "booted   kernel 6.18.67_1\n" ++
            "esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB\n" ++
            "config   /boot/EFI/limine/limine.conf\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n",
        full_input,
    );
}

test "render without a conf, a booted kernel or free space" {
    var input = full_input;
    input.booted_kernel = null;
    input.space = null;
    input.conf_display = null;
    try expectList(
        "booted   unknown\n" ++
            "esp      /boot: free space unknown, reserve 262 MiB\n" ++
            "config   none found in /boot\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n",
        input,
    );
}

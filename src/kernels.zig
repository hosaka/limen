const std = @import("std");
const testing = std.testing;
const layout = @import("layout.zig");

const entries_directory = "older kernels";

pub fn renderEntries(
    w: *std.Io.Writer,
    title: []const u8,
    macro_name: []const u8,
    kernels: []const layout.Kernel,
) std.Io.Writer.Error!void {
    std.debug.assert(kernels.len > 0);
    const newest = kernels[0];
    try w.print("/{s}\n    comment: kernel {s}\n", .{ title, newest.version });
    try renderBody(w, "    ", macro_name, newest);
    if (kernels.len == 1) return;

    try w.print("/{s} ({s})\n", .{ title, entries_directory });
    for (kernels[1..]) |kernel| {
        try w.print("//{s}\n", .{kernel.version});
        try renderBody(w, "    ", macro_name, kernel);
    }
}

fn renderBody(w: *std.Io.Writer, indent: []const u8, macro_name: []const u8, kernel: layout.Kernel) std.Io.Writer.Error!void {
    try w.print("{s}protocol: linux\n{s}path: boot():/{s}\n", .{ indent, indent, kernel.vmlinuz.name });
    if (kernel.initramfs) |initramfs| try w.print("{s}module_path: boot():/{s}\n", .{ indent, initramfs.name });
    try w.print("{s}cmdline: ${{{s}}}\n", .{ indent, macro_name });
}

fn k(comptime version: []const u8, comptime with_initramfs: bool) layout.Kernel {
    return .{
        .version = version,
        .vmlinuz = .{ .name = "vmlinuz-" ++ version, .size = 1 },
        .initramfs = if (with_initramfs) .{ .name = "initramfs-" ++ version ++ ".img", .size = 1 } else null,
    };
}

fn expectRendered(expected: []const u8, kernel_list: []const layout.Kernel) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try renderEntries(&out.writer, "Linux", "CMDLINE", kernel_list);
    try testing.expectEqualStrings(expected, out.written());
}

test "one kernel" {
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
            "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n",
        &.{k("6.18.67_1", true)},
    );
}

test "older kernels go into a directory, no initramfs means no module_path" {
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
            "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n" ++
            "/Linux (older kernels)\n//6.18.66_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.66_1\n" ++
            "    cmdline: ${CMDLINE}\n",
        &.{ k("6.18.67_1", true), k("6.18.66_1", false) },
    );
}

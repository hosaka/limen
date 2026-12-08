const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const version = @import("version.zig");
const versioned = @import("layout/versioned.zig");

pub const modules_dir = "usr/lib/modules";

pub const EspFile = struct { name: []const u8, size: u64 };
pub const ModuleDir = struct { name: []const u8, has_modules_builtin: bool };
pub const Input = struct { esp_files: []const EspFile, module_dirs: []const ModuleDir };
pub const Kernel = struct { version: []const u8, vmlinuz: EspFile, initramfs: ?EspFile };
pub const Discovery = struct { kernels: []const Kernel, skipped: []const Kernel };

const Variant = enum { versioned };
const active: Variant = .versioned;

fn newerFirst(_: void, a: Kernel, b: Kernel) bool {
    return version.order(a.version, b.version) == .gt;
}

pub fn discover(arena: Allocator, input: Input) Allocator.Error!Discovery {
    const found = switch (active) {
        .versioned => try versioned.discover(arena, input),
    };
    const kernels = try arena.dupe(Kernel, found.kernels);
    const skipped = try arena.dupe(Kernel, found.skipped);
    std.mem.sort(Kernel, kernels, {}, newerFirst);
    std.mem.sort(Kernel, skipped, {}, newerFirst);
    return .{ .kernels = kernels, .skipped = skipped };
}

fn buildInput(arena: Allocator, names: []const []const u8, module_dirs: []const ModuleDir) !Input {
    const files = try arena.alloc(EspFile, names.len);
    for (names, files) |name, *file| file.* = .{ .name = name, .size = 1 };
    return .{ .esp_files = files, .module_dirs = module_dirs };
}

test "kernels newest first, initramfs optional" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildInput(
        arena,
        &.{ "vmlinuz-6.18.9_1", "vmlinuz-6.18.10_1", "initramfs-6.18.10_1.img", "config-6.18.10_1" },
        &.{ .{ .name = "6.18.9_1", .has_modules_builtin = true }, .{ .name = "6.18.10_1", .has_modules_builtin = true } },
    ));
    try testing.expectEqual(@as(usize, 2), d.kernels.len);
    try testing.expectEqualStrings("6.18.10_1", d.kernels[0].version);
    try testing.expectEqualStrings("initramfs-6.18.10_1.img", d.kernels[0].initramfs.?.name);
    try testing.expectEqualStrings("6.18.9_1", d.kernels[1].version);
    try testing.expect(d.kernels[1].initramfs == null);
    try testing.expectEqual(@as(usize, 0), d.skipped.len);
}

test "a vmlinuz without modules.builtin is skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildInput(
        arena,
        &.{ "vmlinuz-6.18.25_1", "vmlinuz-6.18.26_1" },
        &.{.{ .name = "6.18.25_1", .has_modules_builtin = false }},
    ));
    try testing.expectEqual(@as(usize, 0), d.kernels.len);
    try testing.expectEqualStrings("6.18.26_1", d.skipped[0].version);
    try testing.expectEqualStrings("6.18.25_1", d.skipped[1].version);
}

test "look-alikes are never kernels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildInput(
        arena,
        &.{ "vmlinuz-6.18.67_1.bak", "vmlinuz-", "initramfs-6.18.66_1.img", "vmlinuz-6.18.67_1", "initramfs-6.18.67_1.img" },
        &.{.{ .name = "6.18.67_1", .has_modules_builtin = true }},
    ));
    try testing.expectEqual(@as(usize, 1), d.kernels.len);
    try testing.expectEqualStrings("6.18.67_1", d.kernels[0].version);
    try testing.expectEqual(@as(usize, 1), d.skipped.len);
    try testing.expectEqualStrings("6.18.67_1.bak", d.skipped[0].version);
}

test {
    _ = versioned;
}

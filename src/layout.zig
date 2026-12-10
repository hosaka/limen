const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const version = @import("version.zig");
const versioned = @import("layout/versioned.zig");
const fuzz_support = @import("fuzz_support.zig");

pub const modules_dir = "usr/lib/modules";

pub const EspFile = struct { name: []const u8, size: u64 };
pub const Input = struct { esp_files: []const EspFile, versions_with_modules: []const []const u8 };
pub const Sizes = struct { vmlinuz: u64, initramfs: u64 };
pub const Kernel = struct { version: []const u8, vmlinuz: EspFile, initramfs: ?EspFile };
pub const Discovery = struct { kernels: []const Kernel, skipped: []const Kernel };
pub const KernelFiles = struct { vmlinuz: []const u8, initramfs: []const u8 };
pub const FileRole = enum { vmlinuz, initramfs };
pub const KernelFileName = struct { version: []const u8, role: FileRole };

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

pub fn modulesMarker(arena: Allocator, ver: []const u8) Allocator.Error![]const u8 {
    return switch (active) {
        .versioned => try versioned.modulesMarker(arena, ver),
    };
}

pub fn kernelFiles(arena: Allocator, ver: []const u8) Allocator.Error!KernelFiles {
    return switch (active) {
        .versioned => try versioned.kernelFiles(arena, ver),
    };
}

pub fn kernelFileName(name: []const u8) ?KernelFileName {
    return switch (active) {
        .versioned => versioned.kernelFileName(name),
    };
}

pub fn largestFiles(input: Input) Sizes {
    return switch (active) {
        .versioned => versioned.largestFiles(input),
    };
}

pub fn hasModules(versions_with_modules: []const []const u8, ver: []const u8) bool {
    return switch (active) {
        .versioned => versioned.hasModules(versions_with_modules, ver),
    };
}

pub fn newestCapturable(kernels: []const Kernel, versions_with_modules: []const []const u8) ?Kernel {
    var newest: ?Kernel = null;
    for (kernels) |kernel| {
        if (kernel.initramfs == null) continue;
        if (!hasModules(versions_with_modules, kernel.version)) continue;
        if (newest == null or version.order(kernel.version, newest.?.version) == .gt) newest = kernel;
    }
    return newest;
}

fn buildInput(arena: Allocator, names: []const []const u8, versions_with_modules: []const []const u8) !Input {
    const files = try arena.alloc(EspFile, names.len);
    for (names, files) |name, *file| file.* = .{ .name = name, .size = 1 };
    return .{ .esp_files = files, .versions_with_modules = versions_with_modules };
}

test "kernels newest first, initramfs optional" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildInput(
        arena,
        &.{ "vmlinuz-6.18.9_1", "vmlinuz-6.18.10_1", "initramfs-6.18.10_1.img", "config-6.18.10_1" },
        &.{ "6.18.9_1", "6.18.10_1" },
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
        &.{},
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
        &.{"6.18.67_1"},
    ));
    try testing.expectEqual(@as(usize, 1), d.kernels.len);
    try testing.expectEqualStrings("6.18.67_1", d.kernels[0].version);
    try testing.expectEqual(@as(usize, 1), d.skipped.len);
    try testing.expectEqualStrings("6.18.67_1.bak", d.skipped[0].version);
}

const mib: u64 = 1024 * 1024;

test "an initramfs without a vmlinuz counts for the reserve" {
    const reserve = @import("reserve.zig");
    const input: Input = .{
        .esp_files = &.{
            .{ .name = "initramfs-6.12.1_1.img", .size = 120 * mib },
            .{ .name = "vmlinuz-6.18.67_1", .size = 15 * mib },
        },
        .versions_with_modules = &.{},
    };
    try testing.expectEqual(@as(u64, 270 * mib), reserve.bytes(.auto, largestFiles(input)));
}

test "capture picks the newest kernel the snapshot has modules for" {
    const file: EspFile = .{ .name = "x", .size = 1 };
    const kernels = [_]Kernel{
        .{ .version = "6.18.67_1", .vmlinuz = file, .initramfs = file },
        .{ .version = "6.12.68_1", .vmlinuz = file, .initramfs = file },
        .{ .version = "6.6.1_1", .vmlinuz = file, .initramfs = null },
    };
    const picked = newestCapturable(&kernels, &.{"6.12.68_1"}).?;
    try testing.expectEqualStrings("6.12.68_1", picked.version);
    try testing.expect(newestCapturable(&kernels, &.{}) == null);
    try testing.expect(newestCapturable(&kernels, &.{"6.6.1_1"}) == null);
}

test "kernel file names give their version and role" {
    const vmlinuz = kernelFileName("vmlinuz-6.18.67_1").?;
    try testing.expectEqualStrings("6.18.67_1", vmlinuz.version);
    try testing.expectEqual(FileRole.vmlinuz, vmlinuz.role);
    const initramfs = kernelFileName("initramfs-6.18.67_1.img").?;
    try testing.expectEqualStrings("6.18.67_1", initramfs.version);
    try testing.expectEqual(FileRole.initramfs, initramfs.role);
    for ([_][]const u8{ "vmlinuz-", "initramfs-.img", "initramfs-6.18.67_1.img.old", "System.map-6.18.67_1" }) |name| {
        try testing.expect(kernelFileName(name) == null);
    }
}

test {
    _ = versioned;
}

test "fuzz: a recognized kernel file name is the name its version and role give back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzKernelFileName, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzKernelFileName(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prefixes = [_][]const u8{ "", "vmlinuz-", "initramfs-" };
    const suffixes = [_][]const u8{ "", ".img", ".old" };
    var random: [32]u8 = undefined;
    const middle = if (smith.value(bool)) "6.18.67_1" else random[0..smith.slice(&random)];
    const name = try std.mem.concat(arena, u8, &.{ prefixes[smith.index(prefixes.len)], middle, suffixes[smith.index(suffixes.len)] });

    const parsed = kernelFileName(name) orelse return;
    const names = try kernelFiles(arena, parsed.version);
    const rebuilt = switch (parsed.role) {
        .vmlinuz => names.vmlinuz,
        .initramfs => names.initramfs,
    };
    try testing.expectEqualStrings(name, rebuilt);
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const version = @import("version.zig");
const versioned = @import("layout/versioned.zig");
const pkgbase = @import("layout/pkgbase.zig");
const bzimage = @import("layout/bzimage.zig");
const fuzz_support = @import("fuzz_support.zig");

pub const modules_dir = "usr/lib/modules";

pub const EspFile = struct { name: []const u8, size: u64 };
pub const Pkgbase = struct { version: []const u8, name: []const u8 };
pub const VmlinuzVersion = struct { name: []const u8, version: ?[]const u8 };
pub const Input = struct {
    esp_files: []const EspFile,
    versions_with_modules: []const []const u8,
    pkgbases: []const Pkgbase = &.{},
    vmlinuz_versions: []const VmlinuzVersion = &.{},
};
pub const Sizes = struct { vmlinuz: u64, initramfs: u64 };
pub const Kernel = struct { version: []const u8, vmlinuz: EspFile, initramfs: ?EspFile, package: ?[]const u8 = null };
pub const Discovery = struct { kernels: []const Kernel, skipped: []const Kernel, unreadable: []const EspFile = &.{} };
pub const KernelFiles = struct { vmlinuz: []const u8, initramfs: []const u8 };
pub const FileRole = enum { vmlinuz, initramfs };
pub const KernelFileName = struct { version: []const u8, role: FileRole };

pub const Variant = enum { versioned, pkgbase };

pub fn variant(input: Input) Variant {
    return if (input.pkgbases.len > 0) .pkgbase else .versioned;
}

// The file name functions map a version to names, which only holds on versioned. On pkgbase the middle of the name
// is the package, so nothing outside discovery may call them for that variant.
const shared = versioned;

fn newerFirst(_: void, a: Kernel, b: Kernel) bool {
    return version.order(a.version, b.version) == .gt;
}

pub fn discover(arena: Allocator, input: Input) Allocator.Error!Discovery {
    const found = switch (variant(input)) {
        .versioned => try versioned.discover(arena, input),
        .pkgbase => try pkgbase.discover(arena, input),
    };
    const kernels = try arena.dupe(Kernel, found.kernels);
    const skipped = try arena.dupe(Kernel, found.skipped);
    std.mem.sort(Kernel, kernels, {}, newerFirst);
    std.mem.sort(Kernel, skipped, {}, newerFirst);
    return .{ .kernels = kernels, .skipped = skipped, .unreadable = found.unreadable };
}

pub fn modulesMarker(arena: Allocator, ver: []const u8) Allocator.Error![]const u8 {
    return shared.modulesMarker(arena, ver);
}

pub fn kernelFiles(arena: Allocator, ver: []const u8) Allocator.Error!KernelFiles {
    return shared.kernelFiles(arena, ver);
}

/// The files of the live kernel with the version `ver`, null when the ESP has none.
pub fn liveFiles(arena: Allocator, input: Input, ver: []const u8) Allocator.Error!?KernelFiles {
    return switch (variant(input)) {
        .versioned => try kernelFiles(arena, ver),
        .pkgbase => try pkgbase.liveFiles(arena, input, ver),
    };
}

/// The names kernel `ver` gets under the layout of `input`'s root, null when the root names no package for it.
pub fn targetFiles(arena: Allocator, input: Input, ver: []const u8) Allocator.Error!?KernelFiles {
    return switch (variant(input)) {
        .versioned => try kernelFiles(arena, ver),
        .pkgbase => try pkgbase.targetFiles(arena, input, ver),
    };
}

const fallback_suffix = "-fallback.img";

pub fn kernelFileName(name: []const u8) ?KernelFileName {
    if (std.mem.endsWith(u8, name, fallback_suffix)) return null;
    return shared.kernelFileName(name);
}

pub fn largestFiles(input: Input) Sizes {
    return shared.largestFiles(input);
}

pub fn hasModules(versions_with_modules: []const []const u8, ver: []const u8) bool {
    return shared.hasModules(versions_with_modules, ver);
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

test "fallback images are not kernel files" {
    for ([_][]const u8{ "initramfs-linux-fallback.img", "initramfs-6.18.67_1-fallback.img" }) |name| {
        try testing.expect(kernelFileName(name) == null);
    }
    try testing.expect(kernelFileName("initramfs-6.18.67_1.img") != null);
}

fn buildPkgbaseInput(
    arena: Allocator,
    names: []const []const u8,
    versions_with_modules: []const []const u8,
    pkgbases: []const Pkgbase,
    headers: []const VmlinuzVersion,
) !Input {
    var input = try buildInput(arena, names, versions_with_modules);
    input.pkgbases = pkgbases;
    input.vmlinuz_versions = headers;
    return input;
}

test "live files on pkgbase follow the header version" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try buildPkgbaseInput(
        arena,
        &.{ "vmlinuz-linux", "initramfs-linux.img", "vmlinuz-linux-lts", "initramfs-linux-lts.img" },
        &.{ "7.3.8-arch1-1", "6.18.67-1-lts" },
        &.{ .{ .version = "7.3.8-arch1-1", .name = "linux" }, .{ .version = "6.18.67-1-lts", .name = "linux-lts" } },
        &.{
            .{ .name = "vmlinuz-linux", .version = "7.3.8-arch1-1" },
            .{ .name = "vmlinuz-linux-lts", .version = "6.18.67-1-lts" },
        },
    );
    const lts = (try liveFiles(arena, input, "6.18.67-1-lts")).?;
    try testing.expectEqualStrings("vmlinuz-linux-lts", lts.vmlinuz);
    try testing.expectEqualStrings("initramfs-linux-lts.img", lts.initramfs);
    try testing.expect(try liveFiles(arena, input, "6.12.1-1-lts") == null);
}

test "targets on pkgbase take the package of the snapshot's modules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try buildPkgbaseInput(
        arena,
        &.{},
        &.{ "7.3.7-arch1-1", "6.18.67-1-lts" },
        &.{ .{ .version = "7.3.7-arch1-1", .name = "linux" }, .{ .version = "6.18.67-1-lts", .name = "linux-lts" } },
        &.{},
    );
    const lts = (try targetFiles(arena, input, "6.18.67-1-lts")).?;
    try testing.expectEqualStrings("vmlinuz-linux-lts", lts.vmlinuz);
    try testing.expectEqualStrings("initramfs-linux-lts.img", lts.initramfs);
    try testing.expect(try targetFiles(arena, input, "6.12.1-1-lts") == null);
}

test "targets on versioned take the version" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = (try targetFiles(arena, try buildInput(arena, &.{}, &.{}), "6.18.67_1")).?;
    try testing.expectEqualStrings("vmlinuz-6.18.67_1", files.vmlinuz);
    try testing.expectEqualStrings("initramfs-6.18.67_1.img", files.initramfs);
}

test "kernels named after their package take the version of their header" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try buildPkgbaseInput(
        arena,
        &.{ "vmlinuz-linux", "initramfs-linux.img", "initramfs-linux-fallback.img", "amd-ucode.img", "vmlinuz-linux-lts", "initramfs-linux-lts.img" },
        &.{ "6.18.2-arch1-1", "6.18.3-arch1-1", "6.12.60-1-lts" },
        &.{
            .{ .version = "6.18.2-arch1-1", .name = "linux" },
            .{ .version = "6.18.3-arch1-1", .name = "linux" },
            .{ .version = "6.12.60-1-lts", .name = "linux-lts" },
        },
        &.{
            .{ .name = "vmlinuz-linux", .version = "6.18.3-arch1-1" },
            .{ .name = "vmlinuz-linux-lts", .version = "6.12.60-1-lts" },
        },
    );
    try testing.expectEqual(Variant.pkgbase, variant(input));
    const d = try discover(arena, input);
    try testing.expectEqual(@as(usize, 2), d.kernels.len);
    try testing.expectEqual(@as(usize, 0), d.skipped.len);
    try testing.expectEqualStrings("6.18.3-arch1-1", d.kernels[0].version);
    try testing.expectEqualStrings("linux", d.kernels[0].package.?);
    try testing.expectEqualStrings("vmlinuz-linux", d.kernels[0].vmlinuz.name);
    try testing.expectEqualStrings("initramfs-linux.img", d.kernels[0].initramfs.?.name);
    try testing.expectEqualStrings("6.12.60-1-lts", d.kernels[1].version);
    try testing.expectEqualStrings("linux-lts", d.kernels[1].package.?);
    try testing.expectEqualStrings("initramfs-linux-lts.img", d.kernels[1].initramfs.?.name);
}

test "a vmlinuz no modules directory names is skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildPkgbaseInput(
        arena,
        &.{ "vmlinuz-linux-zen", "vmlinuz-6.18.67_1", "vmlinuz-linux" },
        &.{ "6.18.3-arch1-1", "6.18.67_1" },
        &.{.{ .version = "6.18.3-arch1-1", .name = "linux" }},
        &.{
            .{ .name = "vmlinuz-linux-zen", .version = "6.18.3-arch1-1" },
            .{ .name = "vmlinuz-6.18.67_1", .version = "6.18.67_1" },
            .{ .name = "vmlinuz-linux", .version = "6.18.3-arch1-1" },
        },
    ));
    try testing.expectEqual(@as(usize, 1), d.kernels.len);
    try testing.expectEqualStrings("linux", d.kernels[0].package.?);
    try testing.expectEqual(@as(usize, 2), d.skipped.len);
}

test "a pkgbase file without modules names nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildPkgbaseInput(
        arena,
        &.{"vmlinuz-linux"},
        &.{},
        &.{.{ .version = "6.18.2-arch1-1", .name = "linux" }},
        &.{.{ .name = "vmlinuz-linux", .version = "6.18.2-arch1-1" }},
    ));
    try testing.expectEqual(@as(usize, 0), d.kernels.len);
    try testing.expectEqual(@as(usize, 1), d.skipped.len);
    try testing.expectEqualStrings("6.18.2-arch1-1", d.skipped[0].version);
}

test "a package name that is no file name matches nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try discover(arena, try buildPkgbaseInput(
        arena,
        &.{"vmlinuz-linux"},
        &.{"6.18.3-arch1-1"},
        &.{
            .{ .version = "6.18.3-arch1-1", .name = "../linux" },
            .{ .version = "6.18.3-arch1-1", .name = "a/b" },
        },
        &.{.{ .name = "vmlinuz-linux", .version = "6.18.3-arch1-1" }},
    ));
    try testing.expectEqual(@as(usize, 0), d.kernels.len);
    try testing.expectEqual(@as(usize, 1), d.skipped.len);
}

test "without pkgbase files the versioned layout applies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try buildInput(
        arena,
        &.{ "vmlinuz-6.18.9_1", "vmlinuz-6.18.10_1", "initramfs-6.18.10_1.img" },
        &.{ "6.18.9_1", "6.18.10_1" },
    );
    try testing.expectEqual(Variant.versioned, variant(input));
    const d = try discover(arena, input);
    try testing.expectEqual(@as(usize, 2), d.kernels.len);
    for (d.kernels) |kernel| try testing.expect(kernel.package == null);
}

test {
    _ = versioned;
    _ = pkgbase;
    _ = bzimage;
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

test "fuzz: every vmlinuz is a kernel, skipped or unreadable once, and a kernel has the modules of its package" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzPkgbaseDiscovery, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzPkgbaseDiscovery(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const packages = [_][]const u8{ "linux", "linux-lts", "linux-zen", "6.18.3-arch1-1", "../linux", "a/b", "" };
    const versions = [_][]const u8{ "6.18.2-arch1-1", "6.18.3-arch1-1", "6.12.60-1-lts", "6.18.67_1", "6.19-rc1" };
    const prefixes = [_][]const u8{ "vmlinuz-", "initramfs-" };
    const suffixes = [_][]const u8{ "", ".img", "-fallback.img" };

    var files: std.ArrayList(EspFile) = .empty;
    for (0..smith.index(8)) |_| {
        const name = try std.mem.concat(arena, u8, &.{
            prefixes[smith.index(prefixes.len)],
            packages[smith.index(packages.len)],
            suffixes[smith.index(suffixes.len)],
        });
        try files.append(arena, .{ .name = name, .size = 1 });
    }
    var with_modules: std.ArrayList([]const u8) = .empty;
    for (versions) |ver| {
        if (smith.value(bool)) try with_modules.append(arena, ver);
    }
    var pkgbases: std.ArrayList(Pkgbase) = .empty;
    for (0..smith.index(6)) |_| {
        try pkgbases.append(arena, .{
            .version = versions[smith.index(versions.len)],
            .name = packages[smith.index(packages.len)],
        });
    }
    var headers: std.ArrayList(VmlinuzVersion) = .empty;
    for (files.items) |file| {
        if (!std.mem.startsWith(u8, file.name, "vmlinuz-")) continue;
        const header: ?[]const u8 = if (smith.value(bool)) versions[smith.index(versions.len)] else null;
        try headers.append(arena, .{ .name = file.name, .version = header });
    }
    const input: Input = .{
        .esp_files = files.items,
        .versions_with_modules = with_modules.items,
        .pkgbases = pkgbases.items,
        .vmlinuz_versions = headers.items,
    };
    const d = try discover(arena, input);

    var expected_total: usize = 0;
    for (files.items) |file| {
        if (std.mem.startsWith(u8, file.name, "vmlinuz-") and file.name.len > "vmlinuz-".len) expected_total += 1;
    }
    if (input.pkgbases.len == 0) return;
    try testing.expectEqual(expected_total, d.kernels.len + d.skipped.len + d.unreadable.len);

    for (d.kernels, 0..) |kernel, i| {
        const package = kernel.package.?;
        try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "vmlinuz-", package }), kernel.vmlinuz.name);
        try testing.expect(hasModules(with_modules.items, kernel.version));
        var named = false;
        for (pkgbases.items) |entry| {
            named = named or (std.mem.eql(u8, entry.version, kernel.version) and std.mem.eql(u8, entry.name, package));
        }
        try testing.expect(named);
        const initramfs_name = try std.mem.concat(arena, u8, &.{ "initramfs-", package, ".img" });
        var listed = false;
        for (files.items) |file| listed = listed or std.mem.eql(u8, file.name, initramfs_name);
        try testing.expectEqual(listed, kernel.initramfs != null);
        if (i > 0) try testing.expect(version.order(d.kernels[i - 1].version, kernel.version) != .lt);
    }
}

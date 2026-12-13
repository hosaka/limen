const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const layout = @import("../layout.zig");
const versioned = @import("versioned.zig");

const vmlinuz_prefix = "vmlinuz-";

fn headerVersion(input: layout.Input, name: []const u8) ?[]const u8 {
    for (input.vmlinuz_versions) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.version;
    }
    return null;
}

fn namesPackage(input: layout.Input, ver: []const u8, package: []const u8) bool {
    for (input.pkgbases) |entry| {
        if (std.mem.eql(u8, entry.version, ver) and std.mem.eql(u8, entry.name, package)) return true;
    }
    return false;
}

pub fn discover(arena: Allocator, input: layout.Input) Allocator.Error!layout.Discovery {
    var kernels: std.ArrayList(layout.Kernel) = .empty;
    var skipped: std.ArrayList(layout.Kernel) = .empty;
    var unreadable: std.ArrayList(layout.EspFile) = .empty;
    for (input.esp_files) |file| {
        if (!std.mem.startsWith(u8, file.name, vmlinuz_prefix)) continue;
        const package = file.name[vmlinuz_prefix.len..];
        if (package.len == 0) continue;
        const header_version = headerVersion(input, file.name) orelse {
            try unreadable.append(arena, file);
            continue;
        };
        const initramfs_name = try versioned.initramfsName(arena, package);
        const kernel: layout.Kernel = .{
            .version = header_version,
            .vmlinuz = file,
            .initramfs = versioned.findEspFile(input.esp_files, initramfs_name),
            .package = package,
        };
        const bootable = versioned.hasModules(input.versions_with_modules, header_version) and
            namesPackage(input, header_version, package);
        try (if (bootable) &kernels else &skipped).append(arena, kernel);
    }
    return .{ .kernels = kernels.items, .skipped = skipped.items, .unreadable = unreadable.items };
}

pub fn liveFiles(arena: Allocator, input: layout.Input, ver: []const u8) Allocator.Error!?layout.KernelFiles {
    for (input.vmlinuz_versions) |entry| {
        const header_version = entry.version orelse continue;
        if (!std.mem.eql(u8, header_version, ver)) continue;
        const package = entry.name[vmlinuz_prefix.len..];
        return .{ .vmlinuz = entry.name, .initramfs = try versioned.initramfsName(arena, package) };
    }
    return null;
}

pub fn targetFiles(arena: Allocator, input: layout.Input, ver: []const u8) Allocator.Error!?layout.KernelFiles {
    for (input.pkgbases) |entry| {
        if (!std.mem.eql(u8, entry.version, ver)) continue;
        return .{
            .vmlinuz = try std.fmt.allocPrint(arena, "{s}{s}", .{ vmlinuz_prefix, entry.name }),
            .initramfs = try versioned.initramfsName(arena, entry.name),
        };
    }
    return null;
}

fn fixture(files: []const layout.EspFile, versions: []const layout.VmlinuzVersion, with_modules: []const []const u8, pkgbases: []const layout.Pkgbase) layout.Input {
    return .{ .esp_files = files, .versions_with_modules = with_modules, .pkgbases = pkgbases, .vmlinuz_versions = versions };
}

test "the header version picks the modules directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = try discover(arena_state.allocator(), fixture(
        &.{.{ .name = "vmlinuz-linux", .size = 1 }},
        &.{.{ .name = "vmlinuz-linux", .version = "7.3.8-arch1-1" }},
        &.{ "7.3.7-arch1-1", "7.3.8-arch1-1" },
        &.{ .{ .version = "7.3.7-arch1-1", .name = "linux" }, .{ .version = "7.3.8-arch1-1", .name = "linux" } },
    ));
    try testing.expectEqual(1, d.kernels.len);
    try testing.expectEqualStrings("7.3.8-arch1-1", d.kernels[0].version);
    try testing.expectEqual(0, d.skipped.len);
}

test "a header version without modules is skipped with that version" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = try discover(arena_state.allocator(), fixture(
        &.{.{ .name = "vmlinuz-linux-lts", .size = 1 }},
        &.{.{ .name = "vmlinuz-linux-lts", .version = "6.18.67-1-lts" }},
        &.{"6.18.60-1-lts"},
        &.{.{ .version = "6.18.60-1-lts", .name = "linux-lts" }},
    ));
    try testing.expectEqual(0, d.kernels.len);
    try testing.expectEqual(1, d.skipped.len);
    try testing.expectEqualStrings("6.18.67-1-lts", d.skipped[0].version);
}

test "a header version whose modules name another package is skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = try discover(arena_state.allocator(), fixture(
        &.{.{ .name = "vmlinuz-linux", .size = 1 }},
        &.{.{ .name = "vmlinuz-linux", .version = "6.18.60-1-lts" }},
        &.{"6.18.60-1-lts"},
        &.{.{ .version = "6.18.60-1-lts", .name = "linux-lts" }},
    ));
    try testing.expectEqual(0, d.kernels.len);
    try testing.expectEqual(1, d.skipped.len);
}

test "an unreadable header is neither a kernel nor skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const d = try discover(arena_state.allocator(), fixture(
        &.{.{ .name = "vmlinuz-linux", .size = 1 }},
        &.{.{ .name = "vmlinuz-linux", .version = null }},
        &.{"7.3.8-arch1-1"},
        &.{.{ .version = "7.3.8-arch1-1", .name = "linux" }},
    ));
    try testing.expectEqual(0, d.kernels.len);
    try testing.expectEqual(0, d.skipped.len);
    try testing.expectEqual(1, d.unreadable.len);
    try testing.expectEqualStrings("vmlinuz-linux", d.unreadable[0].name);
}

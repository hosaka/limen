const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("../layout.zig");
const versioned = @import("versioned.zig");
const version = @import("../version.zig");

const vmlinuz_prefix = "vmlinuz-";

fn newestVersion(input: layout.Input, package: []const u8) ?[]const u8 {
    var newest: ?[]const u8 = null;
    for (input.pkgbases) |entry| {
        if (!std.mem.eql(u8, entry.name, package)) continue;
        if (!versioned.hasModules(input.versions_with_modules, entry.version)) continue;
        if (newest == null or version.order(entry.version, newest.?) == .gt) newest = entry.version;
    }
    return newest;
}

pub fn discover(arena: Allocator, input: layout.Input) Allocator.Error!layout.Discovery {
    var kernels: std.ArrayList(layout.Kernel) = .empty;
    var skipped: std.ArrayList(layout.Kernel) = .empty;
    for (input.esp_files) |file| {
        if (!std.mem.startsWith(u8, file.name, vmlinuz_prefix)) continue;
        const package = file.name[vmlinuz_prefix.len..];
        if (package.len == 0) continue;
        const initramfs_name = try versioned.initramfsName(arena, package);
        const modules_version = newestVersion(input, package);
        const kernel: layout.Kernel = .{
            .version = modules_version orelse package,
            .vmlinuz = file,
            .initramfs = versioned.findEspFile(input.esp_files, initramfs_name),
            .package = package,
        };
        try (if (modules_version == null) &skipped else &kernels).append(arena, kernel);
    }
    return .{ .kernels = kernels.items, .skipped = skipped.items };
}

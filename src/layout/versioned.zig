const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("../layout.zig");

const vmlinuz_prefix = "vmlinuz-";

fn findEspFile(files: []const layout.EspFile, name: []const u8) ?layout.EspFile {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return file;
    }
    return null;
}

const initramfs_prefix = "initramfs-";
const initramfs_suffix = ".img";

pub fn modulesMarker(arena: Allocator, ver: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/modules.builtin", .{ layout.modules_dir, ver });
}

pub fn hasModules(versions_with_modules: []const []const u8, ver: []const u8) bool {
    for (versions_with_modules) |candidate| {
        if (std.mem.eql(u8, candidate, ver)) return true;
    }
    return false;
}

pub fn largestFiles(input: layout.Input) layout.Sizes {
    var sizes: layout.Sizes = .{ .vmlinuz = 0, .initramfs = 0 };
    for (input.esp_files) |file| {
        if (std.mem.startsWith(u8, file.name, vmlinuz_prefix)) {
            sizes.vmlinuz = @max(sizes.vmlinuz, file.size);
        } else if (std.mem.startsWith(u8, file.name, initramfs_prefix) and std.mem.endsWith(u8, file.name, initramfs_suffix)) {
            sizes.initramfs = @max(sizes.initramfs, file.size);
        }
    }
    return sizes;
}

pub fn discover(arena: Allocator, input: layout.Input) Allocator.Error!layout.Discovery {
    var kernels: std.ArrayList(layout.Kernel) = .empty;
    var skipped: std.ArrayList(layout.Kernel) = .empty;
    for (input.esp_files) |file| {
        if (!std.mem.startsWith(u8, file.name, vmlinuz_prefix)) continue;
        const ver = file.name[vmlinuz_prefix.len..];
        if (ver.len == 0) continue;
        const initramfs_name = try std.fmt.allocPrint(arena, initramfs_prefix ++ "{s}" ++ initramfs_suffix, .{ver});
        const kernel: layout.Kernel = .{
            .version = ver,
            .vmlinuz = file,
            .initramfs = findEspFile(input.esp_files, initramfs_name),
        };
        const list = if (hasModules(input.versions_with_modules, ver)) &kernels else &skipped;
        try list.append(arena, kernel);
    }
    return .{ .kernels = kernels.items, .skipped = skipped.items };
}

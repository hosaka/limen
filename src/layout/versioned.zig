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

fn hasModules(module_dirs: []const layout.ModuleDir, ver: []const u8) bool {
    for (module_dirs) |dir| {
        if (dir.has_modules_builtin and std.mem.eql(u8, dir.name, ver)) return true;
    }
    return false;
}

pub fn discover(arena: Allocator, input: layout.Input) Allocator.Error!layout.Discovery {
    var kernels: std.ArrayList(layout.Kernel) = .empty;
    var skipped: std.ArrayList(layout.Kernel) = .empty;
    for (input.esp_files) |file| {
        if (!std.mem.startsWith(u8, file.name, vmlinuz_prefix)) continue;
        const ver = file.name[vmlinuz_prefix.len..];
        if (ver.len == 0) continue;
        const initramfs_name = try std.fmt.allocPrint(arena, "initramfs-{s}.img", .{ver});
        const kernel: layout.Kernel = .{
            .version = ver,
            .vmlinuz = file,
            .initramfs = findEspFile(input.esp_files, initramfs_name),
        };
        const list = if (hasModules(input.module_dirs, ver)) &kernels else &skipped;
        try list.append(arena, kernel);
    }
    return .{ .kernels = kernels.items, .skipped = skipped.items };
}

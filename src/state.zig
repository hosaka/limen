const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Config = @import("config.zig").Config;
const layout = @import("layout.zig");
const esp_files = @import("esp.zig");
const os_release = @import("os_release.zig");
const plan = @import("plan.zig");

const conf_limit: Io.Limit = .limited(1024 * 1024);
const efi_limit: Io.Limit = .limited(16 * 1024 * 1024);
const package_efi_dir = "usr/share/limine";
const os_release_paths = [_][]const u8{ "etc/os-release", "usr/lib/os-release" };
const default_title = "Linux";

pub const Conf = struct { dir: Dir, name: []const u8, display: []const u8 };
pub const Target = struct { root: Dir, root_display: []const u8, esp: Dir, esp_display: []const u8, conf: ?Conf };

pub fn displayPath(arena: Allocator, root_display: []const u8, path: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ root_display, path });
}

fn relative(path: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, path, "/");
    return if (trimmed.len == 0) "." else trimmed;
}

fn openDirIfPresent(io: Io, dir: Dir, path: []const u8) !?Dir {
    return dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => err,
    };
}

pub fn openTarget(io: Io, arena: Allocator, root: Dir, root_display: []const u8, config: Config) !?Target {
    const esp = try openDirIfPresent(io, root, relative(config.esp)) orelse return null;
    errdefer esp.close(io);
    const esp_display = try displayPath(arena, root_display, config.esp);

    const conf_path = try esp_files.findLimineConf(io, esp, config.limine_conf) orelse
        return .{ .root = root, .root_display = root_display, .esp = esp, .esp_display = esp_display, .conf = null };
    const conf_dir_path = std.fs.path.dirname(conf_path) orelse ".";
    const conf_dir = try esp.openDir(io, conf_dir_path, .{ .iterate = true });
    const esp_prefix = std.mem.trimEnd(u8, config.esp, "/");
    const display = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ root_display, esp_prefix, conf_path });
    return .{
        .root = root,
        .root_display = root_display,
        .esp = esp,
        .esp_display = esp_display,
        .conf = .{ .dir = conf_dir, .name = std.fs.path.basename(conf_path), .display = display },
    };
}

fn listModuleDirs(io: Io, arena: Allocator, root: Dir) ![]layout.ModuleDir {
    const modules = try openDirIfPresent(io, root, layout.modules_dir) orelse return &.{};
    defer modules.close(io);
    var dirs: std.ArrayList(layout.ModuleDir) = .empty;
    var it = modules.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const marker = try std.fmt.allocPrint(arena, "{s}/modules.builtin", .{entry.name});
        const has_builtin = if (modules.access(io, marker, .{})) true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        try dirs.append(arena, .{ .name = try arena.dupe(u8, entry.name), .has_modules_builtin = has_builtin });
    }
    return dirs.items;
}

pub fn readLayoutInput(io: Io, arena: Allocator, target: Target) !layout.Input {
    return .{
        .esp_files = try esp_files.listFiles(io, arena, target.esp),
        .module_dirs = try listModuleDirs(io, arena, target.root),
    };
}

fn readIfPresent(io: Io, arena: Allocator, dir: Dir, path: []const u8, limit: Io.Limit) !?[]u8 {
    return dir.readFileAlloc(io, path, arena, limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn readTitle(io: Io, arena: Allocator, root: Dir, config: Config) ![]const u8 {
    if (config.title) |title| return title;
    for (os_release_paths) |path| {
        const text = try readIfPresent(io, arena, root, path, conf_limit) orelse continue;
        if (try os_release.title(arena, text)) |title| return title;
    }
    return default_title;
}

fn isEfiBinary(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "boot") and std.ascii.endsWithIgnoreCase(name, ".efi");
}

fn readEfiBinaries(io: Io, arena: Allocator, root: Dir, conf: Conf) ![]const plan.EfiBinary {
    const package_dir = try openDirIfPresent(io, root, package_efi_dir) orelse return &.{};
    defer package_dir.close(io);
    const package_files = try esp_files.listFiles(io, arena, package_dir);
    var binaries: std.ArrayList(plan.EfiBinary) = .empty;
    for (try esp_files.listFiles(io, arena, conf.dir)) |installed| {
        if (!isEfiBinary(installed.name)) continue;
        for (package_files) |packaged| {
            if (!std.ascii.eqlIgnoreCase(installed.name, packaged.name)) continue;
            const package_bytes = try package_dir.readFileAlloc(io, packaged.name, arena, efi_limit);
            const installed_bytes = try conf.dir.readFileAlloc(io, installed.name, arena, efi_limit);
            try binaries.append(arena, .{
                .name = installed.name,
                .package_bytes = package_bytes,
                .differs = !std.mem.eql(u8, package_bytes, installed_bytes),
            });
            break;
        }
    }
    return binaries.items;
}

pub fn readSyncInput(io: Io, arena: Allocator, target: Target, conf: Conf, config: Config) !plan.SyncInput {
    return .{
        .conf_text = try conf.dir.readFileAlloc(io, conf.name, arena, conf_limit),
        .macro_name = config.cmdline_macro,
        .title = try readTitle(io, arena, target.root, config),
        .discovery = try layout.discover(arena, try readLayoutInput(io, arena, target)),
        .efi = if (config.update_efi) try readEfiBinaries(io, arena, target.root, conf) else &.{},
    };
}

fn put(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn populate(root: Dir, esp_efi_name: []const u8) !void {
    try put(root, "boot/vmlinuz-6.18.67_1", "k");
    try put(root, "boot/initramfs-6.18.67_1.img", "i");
    try put(root, "usr/lib/modules/6.18.67_1/modules.builtin", "");
    try root.createDirPath(testing.io, "usr/lib/modules/6.18.25_1/build");
    try put(root, "etc/os-release", "PRETTY_NAME=\"Test Linux\"\n");
    try put(root, "boot/EFI/limine/limine.conf", "");
    var buf: [64]u8 = undefined;
    try put(root, try std.fmt.bufPrint(&buf, "boot/EFI/limine/{s}", .{esp_efi_name}), "old");
    try put(root, "usr/share/limine/BOOTX64.EFI", "new");
}

fn openFixture(arena: Allocator, root: Dir, config: Config) !Target {
    return (try openTarget(testing.io, arena, root, "", config)).?;
}

test "displayPath" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("/boot", try displayPath(arena, "", "/boot"));
    try testing.expectEqualStrings("/mnt/boot", try displayPath(arena, "/mnt", "/boot"));
}

test "openTarget" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expect(try openTarget(io, arena, tmp.dir, "", .{}) == null);

    try tmp.dir.createDirPath(io, "boot");
    const bare = (try openTarget(io, arena, tmp.dir, "", .{})).?;
    defer bare.esp.close(io);
    try testing.expect(bare.conf == null);
    try testing.expectEqualStrings("/boot", bare.esp_display);

    try put(tmp.dir, "boot/EFI/limine/limine.conf", "");
    const full = (try openTarget(io, arena, tmp.dir, "", .{})).?;
    defer full.esp.close(io);
    defer full.conf.?.dir.close(io);
    try testing.expectEqualStrings("limine.conf", full.conf.?.name);
    try testing.expectEqualStrings("/boot/EFI/limine/limine.conf", full.conf.?.display);
}

test "readSyncInput" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, "BOOTX64.EFI");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, .{});
    try testing.expectEqual(@as(usize, 1), input.discovery.kernels.len);
    try testing.expectEqualStrings("6.18.67_1", input.discovery.kernels[0].version);
    try testing.expectEqual(@as(usize, 0), input.discovery.skipped.len);
    try testing.expectEqualStrings("Test Linux", input.title);
    try testing.expectEqualStrings("CMDLINE", input.macro_name);
    try testing.expectEqual(@as(usize, 1), input.efi.len);
    try testing.expectEqualStrings("BOOTX64.EFI", input.efi[0].name);
    try testing.expectEqualStrings("new", input.efi[0].package_bytes);
    try testing.expect(input.efi[0].differs);
}

test "EFI names match case-insensitively" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, "bootx64.efi");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, .{});
    try testing.expectEqual(@as(usize, 1), input.efi.len);
    try testing.expectEqualStrings("bootx64.efi", input.efi[0].name);
    try testing.expectEqualStrings("new", input.efi[0].package_bytes);
    try testing.expect(input.efi[0].differs);
}

test "update_efi = no reads no EFI binaries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, "BOOTX64.EFI");
    const config: Config = .{ .update_efi = false };
    const target = try openFixture(arena, tmp.dir, config);
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, config);
    try testing.expectEqual(@as(usize, 0), input.efi.len);
}

test "title falls back to usr/lib/os-release, then Linux, and config wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expectEqualStrings("Linux", try readTitle(io, arena, tmp.dir, .{}));
    try put(tmp.dir, "usr/lib/os-release", "NAME=Other\n");
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, .{}));
    try testing.expectEqualStrings("Mine", try readTitle(io, arena, tmp.dir, .{ .title = "Mine" }));
}

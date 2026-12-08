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

pub const ReadFailure = struct { path: []const u8, err: anyerror };

fn noteFailure(failure: *ReadFailure, arena: Allocator, parts: []const []const u8, err: anyerror) @TypeOf(err) {
    failure.path = std.mem.concat(arena, u8, parts) catch parts[parts.len - 1];
    failure.err = err;
    return err;
}

pub fn displayPath(arena: Allocator, root_display: []const u8, path: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ root_display, path });
}

// procfs files report a size of 0, so only a streaming read returns their content.
pub fn readProcfs(io: Io, arena: Allocator, path: []const u8, limit: usize) ?[]const u8 {
    const file = Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader: Io.File.Reader = .initStreaming(file, io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(limit)) catch null;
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

pub fn openTarget(io: Io, arena: Allocator, root: Dir, root_display: []const u8, config: Config, failure: *ReadFailure) !?Target {
    const esp_display = try displayPath(arena, root_display, config.esp);
    const maybe_esp = openDirIfPresent(io, root, relative(config.esp)) catch |err|
        return noteFailure(failure, arena, &.{esp_display}, err);
    const esp = maybe_esp orelse return null;
    errdefer esp.close(io);

    const found = esp_files.findLimineConf(io, esp, config.limine_conf) catch |err|
        return noteFailure(failure, arena, &.{esp_display}, err);
    const conf_path = found orelse
        return .{ .root = root, .root_display = root_display, .esp = esp, .esp_display = esp_display, .conf = null };
    const esp_prefix = std.mem.trimEnd(u8, config.esp, "/");
    const display = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ root_display, esp_prefix, conf_path });
    const conf_dir = esp.openDir(io, std.fs.path.dirname(conf_path) orelse ".", .{ .iterate = true }) catch |err|
        return noteFailure(failure, arena, &.{std.fs.path.dirname(display) orelse display}, err);
    return .{
        .root = root,
        .root_display = root_display,
        .esp = esp,
        .esp_display = esp_display,
        .conf = .{ .dir = conf_dir, .name = std.fs.path.basename(conf_path), .display = display },
    };
}

fn listModuleDirs(io: Io, arena: Allocator, root: Dir, root_display: []const u8, failure: *ReadFailure) ![]layout.ModuleDir {
    const modules_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_display, layout.modules_dir });
    const maybe_modules = openDirIfPresent(io, root, layout.modules_dir) catch |err|
        return noteFailure(failure, arena, &.{modules_display}, err);
    const modules = maybe_modules orelse return &.{};
    defer modules.close(io);
    var dirs: std.ArrayList(layout.ModuleDir) = .empty;
    var it = modules.iterate();
    while (it.next(io) catch |err| return noteFailure(failure, arena, &.{modules_display}, err)) |entry| {
        if (entry.kind != .directory) continue;
        const marker = try std.fmt.allocPrint(arena, "{s}/modules.builtin", .{entry.name});
        const has_builtin = if (modules.access(io, marker, .{})) true else |err| switch (err) {
            error.FileNotFound => false,
            else => return noteFailure(failure, arena, &.{ modules_display, "/", entry.name }, err),
        };
        try dirs.append(arena, .{ .name = try arena.dupe(u8, entry.name), .has_modules_builtin = has_builtin });
    }
    return dirs.items;
}

fn listFiles(io: Io, arena: Allocator, dir: Dir, display: []const u8, failure: *ReadFailure) ![]layout.EspFile {
    return esp_files.listFiles(io, arena, dir) catch |err| return noteFailure(failure, arena, &.{display}, err);
}

pub fn readLayoutInput(io: Io, arena: Allocator, target: Target, failure: *ReadFailure) !layout.Input {
    return .{
        .esp_files = try listFiles(io, arena, target.esp, target.esp_display, failure),
        .module_dirs = try listModuleDirs(io, arena, target.root, target.root_display, failure),
    };
}

fn readIfPresent(io: Io, arena: Allocator, dir: Dir, path: []const u8, display: []const u8, limit: Io.Limit, failure: *ReadFailure) !?[]u8 {
    return dir.readFileAlloc(io, path, arena, limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return noteFailure(failure, arena, &.{display}, err),
    };
}

fn readTitle(io: Io, arena: Allocator, root: Dir, root_display: []const u8, config: Config, failure: *ReadFailure) ![]const u8 {
    if (config.title) |configured| {
        if (try os_release.normalizeTitle(arena, configured)) |title| return title;
    }
    for (os_release_paths) |path| {
        const display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_display, path });
        const text = try readIfPresent(io, arena, root, path, display, conf_limit, failure) orelse continue;
        if (try os_release.title(arena, text)) |title| return title;
    }
    return default_title;
}

fn isEfiBinary(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "boot") and std.ascii.endsWithIgnoreCase(name, ".efi");
}

fn readEfiBinaries(io: Io, arena: Allocator, root: Dir, root_display: []const u8, conf: Conf, failure: *ReadFailure) ![]const plan.EfiBinary {
    const package_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_display, package_efi_dir });
    const maybe_package_dir = openDirIfPresent(io, root, package_efi_dir) catch |err|
        return noteFailure(failure, arena, &.{package_display}, err);
    const package_dir = maybe_package_dir orelse return &.{};
    defer package_dir.close(io);
    const conf_dir_display = std.fs.path.dirname(conf.display) orelse "";
    const package_files = try listFiles(io, arena, package_dir, package_display, failure);
    var binaries: std.ArrayList(plan.EfiBinary) = .empty;
    for (try listFiles(io, arena, conf.dir, conf_dir_display, failure)) |installed| {
        if (!isEfiBinary(installed.name)) continue;
        for (package_files) |packaged| {
            if (!std.ascii.eqlIgnoreCase(installed.name, packaged.name)) continue;
            const package_bytes = package_dir.readFileAlloc(io, packaged.name, arena, efi_limit) catch |err|
                return noteFailure(failure, arena, &.{ package_display, "/", packaged.name }, err);
            const installed_bytes = conf.dir.readFileAlloc(io, installed.name, arena, efi_limit) catch |err|
                return noteFailure(failure, arena, &.{ conf_dir_display, "/", installed.name }, err);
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

pub fn readConfText(io: Io, arena: Allocator, conf: Conf, failure: *ReadFailure) ![]const u8 {
    return conf.dir.readFileAlloc(io, conf.name, arena, conf_limit) catch |err|
        noteFailure(failure, arena, &.{conf.display}, err);
}

pub fn readSyncInput(io: Io, arena: Allocator, target: Target, conf: Conf, config: Config, failure: *ReadFailure) !plan.SyncInput {
    return .{
        .conf_text = try readConfText(io, arena, conf, failure),
        .macro_name = config.cmdline_macro,
        .title = try readTitle(io, arena, target.root, target.root_display, config, failure),
        .discovery = try layout.discover(arena, try readLayoutInput(io, arena, target, failure)),
        .efi = if (config.update_efi) try readEfiBinaries(io, arena, target.root, target.root_display, conf, failure) else &.{},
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
    var failure: ReadFailure = undefined;
    return (try openTarget(testing.io, arena, root, "", config, &failure)).?;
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
    var failure: ReadFailure = undefined;
    try testing.expect(try openTarget(io, arena, tmp.dir, "", .{}, &failure) == null);

    try tmp.dir.createDirPath(io, "boot");
    const bare = (try openTarget(io, arena, tmp.dir, "", .{}, &failure)).?;
    defer bare.esp.close(io);
    try testing.expect(bare.conf == null);
    try testing.expectEqualStrings("/boot", bare.esp_display);

    try put(tmp.dir, "boot/EFI/limine/limine.conf", "");
    const full = (try openTarget(io, arena, tmp.dir, "", .{}, &failure)).?;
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
    var failure: ReadFailure = undefined;
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, .{}, &failure);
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
    var failure: ReadFailure = undefined;
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, .{}, &failure);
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
    var failure: ReadFailure = undefined;
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, config, &failure);
    try testing.expectEqual(@as(usize, 0), input.efi.len);
}

test "title falls back to usr/lib/os-release, then Linux, and config wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var failure: ReadFailure = undefined;
    try testing.expectEqualStrings("Linux", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
    try put(tmp.dir, "usr/lib/os-release", "NAME=Other\n");
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
    try testing.expectEqualStrings("Mine", try readTitle(io, arena, tmp.dir, "", .{ .title = "Mine" }, &failure));
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, "", .{ .title = " \t " }, &failure));
    try put(tmp.dir, "etc/os-release", "PRETTY_NAME=\"  \"\nNAME=\"/First\"\n");
    try testing.expectEqualStrings("First", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
    try put(tmp.dir, "etc/os-release", "PRETTY_NAME=\"/\"\n");
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
}

test "read failures name the path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populate(tmp.dir, "BOOTX64.EFI");
    var failure: ReadFailure = undefined;

    try tmp.dir.deleteFile(io, "etc/os-release");
    try tmp.dir.createDirPath(io, "etc/os-release");
    try testing.expectError(error.IsDir, readTitle(io, arena, tmp.dir, "/mnt", .{}, &failure));
    try testing.expectEqualStrings("/mnt/etc/os-release", failure.path);
    try testing.expectEqual(error.IsDir, failure.err);

    try tmp.dir.deleteFile(io, "boot/EFI/limine/limine.conf");
    try tmp.dir.createDirPath(io, "boot/EFI/limine/limine.conf");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(io);
    defer target.conf.?.dir.close(io);
    try testing.expectError(error.IsDir, readSyncInput(io, arena, target, target.conf.?, .{}, &failure));
    try testing.expectEqualStrings("/boot/EFI/limine/limine.conf", failure.path);
}

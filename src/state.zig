const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const config_file = @import("config.zig");
const Config = config_file.Config;
const layout = @import("layout.zig");
const bzimage = @import("layout/bzimage.zig");
const esp_files = @import("esp.zig");
const efi_binary = @import("efi_binary.zig");
const initramfs = @import("initramfs.zig");
const initramfs_image = @import("initramfs/image.zig");
const os_release = @import("os_release.zig");
const plan = @import("plan.zig");
const record = @import("record.zig");
const reserve = @import("reserve.zig");
const restore = @import("restore.zig");
const rollback_marker = @import("rollback_marker.zig");
const snapper = @import("snapper.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");

const conf_limit: Io.Limit = .limited(1024 * 1024);
const pkgbase_limit: Io.Limit = .limited(4096);
const efi_limit_bytes = 16 * 1024 * 1024;
// readFileAlloc fails once the limit is reached, so these are one past the largest file read: an EFI binary of
// exactly efi_limit_bytes, and an info.xml of exactly 64 KiB, which is valid.
const efi_limit: Io.Limit = .limited(efi_limit_bytes + 1);
const info_limit: Io.Limit = .limited(64 * 1024 + 1);
const os_release_paths = [_][]const u8{ "etc/os-release", "usr/lib/os-release" };
const default_title = "Linux";
const vmlinuz_prefix = "vmlinuz-";

/// `esp_path` is limine.conf's path relative to the ESP.
pub const Conf = struct { dir: Dir, name: []const u8, display: []const u8, esp_path: []const u8 };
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

/// The display path of `path`, which is relative to the ESP.
pub fn espDisplayPath(arena: Allocator, target: Target, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, target.esp_display, "/"), path });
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

/// Whether `path`, relative to `root`, exists; an error other than a missing entry leaves it to the reads to report.
pub fn exists(io: Io, root: Dir, path: []const u8) bool {
    root.access(io, relative(path), .{}) catch |err| return err != error.FileNotFound;
    return true;
}

const subvolume_root_inode = 256;

/// A btrfs subvolume root has inode 256, as btrfs-progs tests it. Any other error is taken as a subvolume, so that the
/// reads report it.
pub fn snapshotsDirKind(io: Io, root: Dir, path: []const u8) snapshots.DirKind {
    const stat = root.statFile(io, relative(path), .{}) catch |err| return if (err == error.FileNotFound) .missing else .subvolume;
    return if (stat.inode == subvolume_root_inode) .subvolume else .directory;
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

    var failed_candidate: []const u8 = "";
    const found = esp_files.findLimineConf(io, esp, config.limine_conf, &failed_candidate) catch |err|
        return noteFailure(failure, arena, &.{ esp_display, "/", failed_candidate }, err);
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
        .conf = .{ .dir = conf_dir, .name = std.fs.path.basename(conf_path), .display = display, .esp_path = conf_path },
    };
}

fn readVersionsWithModules(io: Io, arena: Allocator, root: Dir, root_display: []const u8, failure: *ReadFailure) ![]const []const u8 {
    const modules_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_display, layout.modules_dir });
    const maybe_modules = openDirIfPresent(io, root, layout.modules_dir) catch |err|
        return noteFailure(failure, arena, &.{modules_display}, err);
    const modules = maybe_modules orelse return &.{};
    defer modules.close(io);
    return versionsWithMarker(io, arena, root, root_display, modules, modules_display, failure);
}

/// The versions in `modules`, the modules directory of the system in `system`, that have the modules marker.
fn versionsWithMarker(io: Io, arena: Allocator, system: Dir, system_display: []const u8, modules: Dir, modules_display: []const u8, failure: *ReadFailure) ![]const []const u8 {
    var versions: std.ArrayList([]const u8) = .empty;
    var it = modules.iterate();
    while (it.next(io) catch |err| return noteFailure(failure, arena, &.{modules_display}, err)) |entry| {
        if (entry.kind != .directory) continue;
        const marker = try layout.modulesMarker(arena, entry.name);
        const has_marker = if (system.access(io, marker, .{})) true else |err| switch (err) {
            error.FileNotFound => false,
            else => return noteFailure(failure, arena, &.{ system_display, "/", marker }, err),
        };
        if (has_marker) try versions.append(arena, try arena.dupe(u8, entry.name));
    }
    return versions.items;
}

fn listFiles(io: Io, arena: Allocator, dir: Dir, display: []const u8, failure: *ReadFailure) ![]layout.EspFile {
    return esp_files.listFiles(io, arena, dir) catch |err| return noteFailure(failure, arena, &.{display}, err);
}

fn readPkgbases(io: Io, arena: Allocator, root: Dir, root_display: []const u8, versions: []const []const u8, failure: *ReadFailure) ![]const layout.Pkgbase {
    var pkgbases: std.ArrayList(layout.Pkgbase) = .empty;
    for (versions) |ver| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}/pkgbase", .{ layout.modules_dir, ver });
        const display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_display, path });
        const text = try readIfPresent(io, arena, root, path, display, pkgbase_limit, failure) orelse continue;
        const first_line = std.mem.trim(u8, std.mem.sliceTo(text, '\n'), &std.ascii.whitespace);
        if (first_line.len > 0) try pkgbases.append(arena, .{ .version = ver, .name = first_line });
    }
    return pkgbases.items;
}

/// A header that is shorter than `bzimage.head_len` or not a boot image gives a null version.
fn readVmlinuzVersions(io: Io, arena: Allocator, target: Target, files: []const layout.EspFile, failure: *ReadFailure) ![]const layout.VmlinuzVersion {
    var versions: std.ArrayList(layout.VmlinuzVersion) = .empty;
    const head = try arena.alloc(u8, bzimage.head_len);
    for (files) |entry| {
        if (!std.mem.startsWith(u8, entry.name, vmlinuz_prefix)) continue;
        const display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ target.esp_display, entry.name });
        try versions.append(arena, .{ .name = entry.name, .version = try readHeaderVersion(io, arena, target, entry.name, display, head, failure) });
    }
    return versions.items;
}

/// The header versions that the vmlinuz files among `copies` will have once they are copied from the store into the
/// ESP root, read from their store files as `readVmlinuzVersions` reads the ESP root's.
pub fn readCopiedVmlinuzVersions(io: Io, arena: Allocator, target: Target, copies: []const restore.Copy, failure: *ReadFailure) ![]const layout.VmlinuzVersion {
    var versions: std.ArrayList(layout.VmlinuzVersion) = .empty;
    const head = try arena.alloc(u8, bzimage.head_len);
    for (copies) |copy| {
        if (!std.mem.startsWith(u8, copy.name, vmlinuz_prefix)) continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, copy.digest[0..store.name_len] });
        const display = try espDisplayPath(arena, target, path);
        try versions.append(arena, .{ .name = copy.name, .version = try readHeaderVersion(io, arena, target, path, display, head, failure) });
    }
    return versions.items;
}

fn readHeaderVersion(io: Io, arena: Allocator, target: Target, path: []const u8, display: []const u8, head: []u8, failure: *ReadFailure) !?[]const u8 {
    const read_len = readHead(io, target.esp, path, head) catch |err| return noteFailure(failure, arena, &.{display}, err);
    const found = bzimage.kernelVersion(head[0..read_len]) orelse return null;
    return try arena.dupe(u8, found);
}

fn readHead(io: Io, dir: Dir, name: []const u8, buffer: []u8) !usize {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var len: usize = 0;
    while (len < buffer.len) {
        const n = try file.readPositional(io, &.{buffer[len..]}, len);
        if (n == 0) break;
        len += n;
    }
    return len;
}

pub fn readLayoutInput(io: Io, arena: Allocator, target: Target, failure: *ReadFailure) !layout.Input {
    const versions = try readVersionsWithModules(io, arena, target.root, target.root_display, failure);
    const files = try listFiles(io, arena, target.esp, target.esp_display, failure);
    const pkgbases = try readPkgbases(io, arena, target.root, target.root_display, versions, failure);
    return .{
        .esp_files = files,
        .versions_with_modules = versions,
        .pkgbases = pkgbases,
        .vmlinuz_versions = if (pkgbases.len > 0) try readVmlinuzVersions(io, arena, target, files, failure) else &.{},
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

fn isEfiName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".efi");
}

/// With `from_device`, the installed file's cached pages are dropped first so that the read comes from the device.
fn readInstalled(io: Io, arena: Allocator, dir: Dir, name: []const u8, from_device: bool) ![]u8 {
    if (!from_device) return dir.readFileAlloc(io, name, arena, efi_limit);
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    try esp_files.dropCachedPages(file);
    var buffer: [4096]u8 = undefined;
    var reader: Io.File.Reader = .initStreaming(file, io, &buffer);
    // allocRemaining, unlike readFileAlloc, reads a stream of exactly the limit.
    return reader.interface.allocRemaining(arena, .limited(efi_limit_bytes)) catch |err| switch (err) {
        error.ReadFailed => reader.err.?,
        else => |e| e,
    };
}

pub const EfiRead = struct { binaries: []const plan.EfiBinary, dir_problem: ?plan.EfiDirProblem };

/// The display path of the directory the EFI binaries come from, `efi_dir` or the default.
fn efiDirDisplay(arena: Allocator, root_display: []const u8, efi_dir: ?[]const u8) Allocator.Error![]const u8 {
    return displayPath(arena, root_display, efi_dir orelse config_file.default_efi_dir);
}

const Packaged = struct { machine: u16, source: []const u8, bytes: []const u8 };

fn findPackaged(packaged: []const Packaged, machine: u16) ?Packaged {
    for (packaged) |binary| {
        if (binary.machine == machine) return binary;
    }
    return null;
}

fn byFileName(_: void, a: layout.EspFile, b: layout.EspFile) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The Limine binaries directly in `dir`, one for each CPU type: the first by name when several share one.
fn readPackaged(io: Io, arena: Allocator, dir: Dir, display: []const u8, failure: *ReadFailure) ![]const Packaged {
    const files = try listFiles(io, arena, dir, display, failure);
    std.mem.sort(layout.EspFile, files, {}, byFileName);
    var packaged: std.ArrayList(Packaged) = .empty;
    for (files) |file| {
        if (!isEfiName(file.name)) continue;
        const bytes = dir.readFileAlloc(io, file.name, arena, efi_limit) catch |err|
            return noteFailure(failure, arena, &.{ display, "/", file.name }, err);
        const machine = efi_binary.limineMachine(bytes) orelse continue;
        if (findPackaged(packaged.items, machine) != null) continue;
        const source = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, display, "/"), file.name });
        try packaged.append(arena, .{ .machine = machine, .source = source, .bytes = bytes });
    }
    return packaged.items;
}

const efi_tree = "EFI";

const Candidates = struct {
    /// Relative to the ESP.
    paths: std.ArrayList([]const u8) = .empty,
    unreadable: std.ArrayList(plan.Unreadable) = .empty,

    fn note(self: *Candidates, arena: Allocator, target: Target, path: []const u8, kind: @FieldType(plan.Unreadable, "kind"), err: anyerror) Allocator.Error!void {
        const display = if (path.len == 0) target.esp_display else try espDisplayPath(arena, target, path);
        try self.unreadable.append(arena, .{ .path = display, .kind = kind, .err = err });
    }
};

/// The `.efi` files in `dir`, at `path` relative to the ESP, and with `recursive` in its subdirectories too.
fn collectCandidates(io: Io, arena: Allocator, target: Target, dir: Dir, path: []const u8, recursive: bool, found: *Candidates) Allocator.Error!void {
    var it = dir.iterate();
    while (it.next(io) catch |err| return found.note(arena, target, path, .directory, err)) |entry| {
        switch (entry.kind) {
            .directory => if (recursive) {
                const entry_path = try std.fs.path.join(arena, &.{ path, entry.name });
                const subdir = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
                    try found.note(arena, target, entry_path, .directory, err);
                    continue;
                };
                defer subdir.close(io);
                try collectCandidates(io, arena, target, subdir, entry_path, true, found);
            },
            .file => if (isEfiName(entry.name)) {
                const entry_path = try std.fs.path.join(arena, &.{ path, entry.name });
                const stat = dir.statFile(io, entry.name, .{}) catch |err| {
                    try found.note(arena, target, entry_path, .file, err);
                    continue;
                };
                if (stat.size <= efi_limit_bytes) try found.paths.append(arena, entry_path);
            },
            else => {},
        }
    }
}

// The ESP is FAT, where any case of the name opens the same directory.
fn insideEfiTree(path: []const u8) bool {
    const first = path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
    return std.ascii.eqlIgnoreCase(first, efi_tree);
}

/// The `.efi` files under `EFI/` and next to limine.conf, in path order.
fn findCandidates(io: Io, arena: Allocator, target: Target, conf: Conf) Allocator.Error!Candidates {
    var found: Candidates = .{};
    var walked = false;
    if (target.esp.openDir(io, efi_tree, .{ .iterate = true })) |tree| {
        defer tree.close(io);
        try collectCandidates(io, arena, target, tree, efi_tree, true, &found);
        walked = true;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => try found.note(arena, target, efi_tree, .directory, err),
    }
    const conf_dir = std.fs.path.dirname(conf.esp_path) orelse "";
    if (!walked or !insideEfiTree(conf_dir)) try collectCandidates(io, arena, target, conf.dir, conf_dir, false, &found);
    std.mem.sort([]const u8, found.paths.items, {}, lessThan);
    return found;
}

fn byPath(_: void, a: plan.Unreadable, b: plan.Unreadable) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

pub const LimineRead = struct { binaries: []const plan.LimineBinary, unreadable: []const plan.Unreadable };

/// Reads every Limine binary under `EFI/` and next to limine.conf, with or without a packaged binary of its CPU type.
/// Files that are not Limine are left out.
pub fn readLimineBinaries(io: Io, arena: Allocator, target: Target, conf: Conf, from_device: bool, failure: *ReadFailure) !LimineRead {
    var found = try findCandidates(io, arena, target, conf);
    var binaries: std.ArrayList(plan.LimineBinary) = .empty;
    for (found.paths.items) |path| {
        const installed = readInstalled(io, arena, target.esp, path, from_device) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try found.note(arena, target, path, .file, err);
                continue;
            },
        };
        const machine = efi_binary.limineMachine(installed) orelse continue;
        const slot = efi_binary.readSlot(installed);
        // Only an enrolled binary can refuse a changed limine.conf, so only it is probed, and a failed probe must not
        // pass as "reads nothing".
        const reads = if (efi_binary.isEnrolled(slot))
            esp_files.limineReads(io, arena, target.esp, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, path)}, err),
            }
        else
            null;
        try binaries.append(arena, .{
            .path = path,
            .bytes = installed,
            .machine = machine,
            .slot = slot,
            .signed = efi_binary.isSigned(installed),
            .reads = reads,
        });
    }
    std.mem.sort(plan.Unreadable, found.unreadable.items, {}, byPath);
    return .{ .binaries = binaries.items, .unreadable = found.unreadable.items };
}

/// Pairs every Limine binary of `limine` with the packaged binary of its CPU type. One without such a packaged
/// binary is left out. A missing `efi_dir` gives no binaries, and is reported in `dir_problem` only when `efi_dir`
/// names it, so that a typo does not pass silently while a system without the default directory stays quiet. An
/// `efi_dir` that exists but holds no Limine binary is reported in both cases, because the directory is there and
/// still nothing would keep the ESP's binaries current.
pub fn readEfiBinaries(io: Io, arena: Allocator, target: Target, efi_dir: ?[]const u8, limine: LimineRead, failure: *ReadFailure) !EfiRead {
    const source_display = try efiDirDisplay(arena, target.root_display, efi_dir);
    const maybe_source_dir = openDirIfPresent(io, target.root, relative(efi_dir orelse config_file.default_efi_dir)) catch |err|
        return noteFailure(failure, arena, &.{source_display}, err);
    const source_dir = maybe_source_dir orelse
        return .{ .binaries = &.{}, .dir_problem = if (efi_dir != null) .{ .dir = source_display, .kind = .missing } else null };
    defer source_dir.close(io);
    const packaged = try readPackaged(io, arena, source_dir, source_display, failure);
    if (packaged.len == 0) return .{ .binaries = &.{}, .dir_problem = .{ .dir = source_display, .kind = .no_limine } };

    var binaries: std.ArrayList(plan.EfiBinary) = .empty;
    for (limine.binaries) |installed| {
        const pair = findPackaged(packaged, installed.machine) orelse continue;
        try binaries.append(arena, .{
            .path = installed.path,
            .source = pair.source,
            .package_bytes = pair.bytes,
            .differs = !std.mem.eql(u8, pair.bytes, installed.bytes),
            .signed = installed.signed,
            .enrolled = efi_binary.isEnrolled(installed.slot),
        });
    }
    return .{ .binaries = binaries.items, .dir_problem = null };
}

pub fn readConfText(io: Io, arena: Allocator, conf: Conf, failure: *ReadFailure) ![]const u8 {
    return conf.dir.readFileAlloc(io, conf.name, arena, conf_limit) catch |err|
        noteFailure(failure, arena, &.{conf.display}, err);
}

pub fn readSyncInput(io: Io, arena: Allocator, target: Target, conf: Conf, config: Config, failure: *ReadFailure) !plan.SyncInput {
    return readSyncInputFor(io, arena, target, conf, try readConfText(io, arena, conf, failure), config, failure);
}

/// Reads the rest of what a sync plans from, for limine.conf's text `conf_text`.
pub fn readSyncInputFor(io: Io, arena: Allocator, target: Target, conf: Conf, conf_text: []const u8, config: Config, failure: *ReadFailure) !plan.SyncInput {
    // An enrolled binary refuses a limine.conf write also with update_efi = no, so the binaries are read, and a file
    // that cannot be read is warned about, on every run.
    const limine = try readLimineBinaries(io, arena, target, conf, false, failure);
    const efi: EfiRead = if (config.update_efi)
        try readEfiBinaries(io, arena, target, config.efi_dir, limine, failure)
    else
        .{ .binaries = &.{}, .dir_problem = null };
    return .{
        .conf_text = conf_text,
        .macro_name = config.cmdline_macro,
        .title = try readTitle(io, arena, target.root, target.root_display, config, failure),
        .discovery = try layout.discover(arena, try readLayoutInput(io, arena, target, failure)),
        .efi = efi.binaries,
        .efi_dir_problem = efi.dir_problem,
        .efi_unreadable = limine.unreadable,
        .secure_boot = config.secure_boot,
        .limine = limine.binaries,
        .conf_path = conf.esp_path,
    };
}

const info_file = "info.xml";

const NumberedName = struct { num: u32, name: []const u8 };

fn byNumberedNum(_: void, a: NumberedName, b: NumberedName) bool {
    return a.num < b.num;
}

fn readVersionsInSnapshot(io: Io, arena: Allocator, snapshots_dir: Dir, num_name: []const u8) Allocator.Error![]const []const u8 {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ num_name, snapshots.snapshot_leaf, layout.modules_dir });
    const modules = snapshots_dir.openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer modules.close(io);
    const snapshot_root = snapshots_dir.openDir(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ num_name, snapshots.snapshot_leaf }), .{}) catch return &.{};
    defer snapshot_root.close(io);
    var versions: std.ArrayList([]const u8) = .empty;
    var it = modules.iterate();
    while (it.next(io) catch return &.{}) |entry| {
        if (entry.kind != .directory) continue;
        snapshot_root.access(io, try layout.modulesMarker(arena, entry.name), .{}) catch continue;
        try versions.append(arena, try arena.dupe(u8, entry.name));
    }
    return versions.items;
}

pub fn readSnapshots(io: Io, arena: Allocator, target: Target, config: Config, with_modules: bool, warn: *Io.Writer, quiet_invalid: []const u32, failure: *ReadFailure) ![]const snapshots.Snapshot {
    const display = try displayPath(arena, target.root_display, config.snapshots_dir);
    const maybe_dir = openDirIfPresent(io, target.root, relative(config.snapshots_dir)) catch |err|
        return noteFailure(failure, arena, &.{display}, err);
    const dir = maybe_dir orelse return &.{};
    defer dir.close(io);
    // Directory order depends on the file system, so the names are sorted to warn and return in snapshot order.
    var numbered: std.ArrayList(NumberedName) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| return noteFailure(failure, arena, &.{display}, err)) |entry| {
        if (entry.kind != .directory) continue;
        const num = store.canonicalNumber(entry.name) orelse continue;
        try numbered.append(arena, .{ .num = num, .name = try arena.dupe(u8, entry.name) });
    }
    std.mem.sort(NumberedName, numbered.items, {}, byNumberedNum);
    var found: std.ArrayList(snapshots.Snapshot) = .empty;
    for (numbered.items) |entry| {
        const num = entry.num;
        const info_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ entry.name, info_file });
        const info_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ display, info_path });
        // A directory or an oversized file is damaged metadata. Any other error, a permission error above all,
        // fails the read: the caller tells the user to retry with more privileges.
        const text = dir.readFileAlloc(io, info_path, arena, info_limit) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.IsDir, error.StreamTooLong => null,
            else => return noteFailure(failure, arena, &.{info_display}, err),
        };
        var info = if (text) |bytes| try snapper.parseInfo(arena, bytes) else null;
        if (info) |parsed| {
            if (parsed.num != num) {
                warn.print("limen: warning: {s} describes snapshot {d}, ignoring snapshot {d}\n", .{ info_display, parsed.num, num }) catch {};
                info = null;
            }
        } else if (std.mem.indexOfScalar(u32, quiet_invalid, num) == null) {
            warn.print("limen: warning: {s} is not valid snapshot metadata, ignoring snapshot {d}\n", .{ info_display, num }) catch {};
        }
        try found.append(arena, .{
            .num = num,
            .info = info,
            .versions_with_modules = if (with_modules and info != null) try readVersionsInSnapshot(io, arena, dir, entry.name) else &.{},
        });
    }
    return found.items;
}

pub fn readTimeZone(io: Io, arena: Allocator, root: Dir) ?std.tz.Tz {
    const file = root.openFile(io, "etc/localtime", .{}) catch return null;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return std.tz.Tz.parse(arena, &reader.interface) catch null;
}

pub const SnapshotState = struct {
    snapshots: []const snapshots.Snapshot,
    records: []const store.Stored,
    /// Records whose snapshot exists but has no modules for the record's kernel.
    missing_modules: []const u32,
    store_files: []const store.StoreFile,
    /// Relative to the ESP.
    temporary_files: []const []const u8,
    /// The files in the ESP root, which `largest` comes from.
    esp_files: []const layout.EspFile,
    largest: layout.Sizes,
    tz: ?*const std.tz.Tz,
    initramfs: initramfs.Variant,
    /// The rollback marker's entries, null when there is no marker.
    marker: ?[]const rollback_marker.Entry,
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn byName(_: void, a: store.StoreFile, b: store.StoreFile) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn readRecords(io: Io, arena: Allocator, target: Target, failure: *ReadFailure) !store.Records {
    var malformed: u32 = undefined;
    return store.readRecords(io, arena, target.esp, &malformed) catch |err| {
        const path = switch (err) {
            error.Malformed, error.UnknownFormat => try std.fmt.allocPrint(arena, "{s}/{d}", .{ store.records_dir, malformed }),
            else => store.records_dir,
        };
        return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, path)}, err);
    };
}

// One check per record, of the record's own kernel, so that a sync does not list every snapshot's modules.
fn recordsMissingModules(
    io: Io,
    arena: Allocator,
    target: Target,
    config: Config,
    found: []const snapshots.Snapshot,
    records: []const store.Stored,
    failure: *ReadFailure,
) ![]const u32 {
    var missing: std.ArrayList(u32) = .empty;
    for (records) |stored| {
        if (snapshots.findSnapshot(found, stored.num) == null) continue;
        const marker = try std.fmt.allocPrint(arena, "{s}/{d}/{s}/{s}", .{
            relative(config.snapshots_dir), stored.num, snapshots.snapshot_leaf, try layout.modulesMarker(arena, stored.record.kernel),
        });
        target.root.access(io, marker, .{}) catch |err| switch (err) {
            error.FileNotFound => try missing.append(arena, stored.num),
            else => return noteFailure(failure, arena, &.{ target.root_display, "/", marker }, err),
        };
    }
    return missing.items;
}

/// The rollback marker's entries, null when the ESP has none.
pub fn readMarker(io: Io, arena: Allocator, target: Target, failure: *ReadFailure) !?[]const rollback_marker.Entry {
    const display = try espDisplayPath(arena, target, rollback_marker.path);
    const text = try readIfPresent(io, arena, target.esp, rollback_marker.path, display, .limited(store.max_record_len), failure) orelse
        return null;
    return rollback_marker.parse(arena, text) catch |err| switch (err) {
        error.Malformed => noteFailure(failure, arena, &.{display}, err),
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn readSnapshotState(io: Io, arena: Allocator, target: Target, config: Config, with_modules: bool, warn: *Io.Writer, quiet_invalid: []const u32, failure: *ReadFailure) !SnapshotState {
    const records = try readRecords(io, arena, target, failure);
    const marker = try readMarker(io, arena, target, failure);
    const listing = store.listStore(io, arena, target.esp) catch |err|
        return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, store.store_dir)}, err);
    const store_files = try arena.dupe(store.StoreFile, listing.files);
    std.mem.sort(store.StoreFile, store_files, {}, byName);

    var temporary: std.ArrayList([]const u8) = .empty;
    for (listing.temporary) |name| try temporary.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, name }));
    for (records.temporary) |name| try temporary.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.records_dir, name }));
    std.mem.sort([]const u8, temporary.items, {}, lessThan);

    const esp_root_files = try listFiles(io, arena, target.esp, target.esp_display, failure);
    const tz: ?*const std.tz.Tz = if (readTimeZone(io, arena, target.root)) |zone| blk: {
        const stored = try arena.create(std.tz.Tz);
        stored.* = zone;
        break :blk stored;
    } else null;
    const found = try readSnapshots(io, arena, target, config, with_modules, warn, quiet_invalid, failure);
    return .{
        .snapshots = found,
        .records = records.records,
        .missing_modules = try recordsMissingModules(io, arena, target, config, found, records.records, failure),
        .store_files = store_files,
        .temporary_files = temporary.items,
        .esp_files = esp_root_files,
        .largest = layout.largestFiles(.{ .esp_files = esp_root_files, .versions_with_modules = &.{} }),
        .tz = tz,
        .initramfs = initramfs.variant(exists(io, target.root, initramfs.volatile_root)),
        .marker = marker,
    };
}

/// Reads what the store copies of the kernels in `discovery` are planned from. Only with `secure_boot` on are the files
/// hashed. A record or rollback marker that cannot be read leaves `referenced` null, so that the kernel hook still puts a
/// changed kernel in the menu, as it does when it leaves the snapshot entries as they are.
///
/// `restored` are the files that a restore or an undo copies into the ESP root, null for a sync. Each carries its own
/// digest. The reserve does not apply to a restore (check 7 of restore-kernels), so the new copies only need to fit in
/// the free space next to those files.
pub fn readKernelStore(
    io: Io,
    arena: Allocator,
    target: Target,
    discovery: layout.Discovery,
    restored: ?[]const restore.Copy,
    config: Config,
    space_override: ?esp_files.Space,
    failure: *ReadFailure,
) !plan.KernelStore {
    const copies = restored orelse &.{};
    var files: std.ArrayList(plan.NamedDigest) = .empty;
    if (config.secure_boot) for (discovery.kernels) |kernel| {
        try files.append(arena, try kernelFileDigest(io, arena, target, kernel.vmlinuz, copies, failure));
        if (kernel.initramfs) |initramfs_file| try files.append(arena, try kernelFileDigest(io, arena, target, initramfs_file, copies, failure));
    };
    const listing = store.listStore(io, arena, target.esp) catch |err|
        return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, store.store_dir)}, err);
    const space = space_override orelse esp_files.space(target.esp) catch |err|
        return noteFailure(failure, arena, &.{target.esp_display}, err);
    const must_leave = if (restored == null) must_leave: {
        const esp_root = try listFiles(io, arena, target.esp, target.esp_display, failure);
        break :must_leave reserve.bytes(config.reserve, layout.largestFiles(.{ .esp_files = esp_root, .versions_with_modules = &.{} }));
    } else must_leave: {
        var copied: u64 = 0;
        for (copies) |copy| copied += copy.size;
        break :must_leave copied;
    };
    return .{
        .files = files.items,
        .store = listing.files,
        .referenced = referencedByState(io, arena, target, failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        },
        .free = space.free,
        .reserve = must_leave,
    };
}

fn referencedByState(io: Io, arena: Allocator, target: Target, failure: *ReadFailure) ![]const []const u8 {
    var referenced: std.ArrayList([]const u8) = .empty;
    for ((try readRecords(io, arena, target, failure)).records) |*stored| {
        try referenced.append(arena, stored.record.vmlinuz[0..store.name_len]);
        try referenced.append(arena, stored.record.initramfs[0..store.name_len]);
    }
    if (try readMarker(io, arena, target, failure)) |entries| try referenced.appendSlice(arena, try rollback_marker.storeNames(arena, entries));
    return referenced.items;
}

fn kernelFileDigest(io: Io, arena: Allocator, target: Target, file: layout.EspFile, copies: []const restore.Copy, failure: *ReadFailure) !plan.NamedDigest {
    for (copies) |copy| {
        if (std.mem.eql(u8, copy.name, file.name)) return .{ .name = file.name, .digest = copy.digest, .size = copy.size };
    }
    const digest = store.hashFile(io, target.esp, file.name) catch |err|
        return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, file.name)}, err);
    return .{ .name = file.name, .digest = digest, .size = file.size };
}

/// Snapshot `num`'s versions with modules. Unlike capture, a restore cannot do without them, so a modules directory
/// that cannot be opened fails the read.
fn listVersionsInSnapshot(io: Io, arena: Allocator, target: Target, config: Config, num: u32, failure: *ReadFailure) ![]const []const u8 {
    const snapshots_dir = std.mem.trimEnd(u8, relative(config.snapshots_dir), "/");
    const snapshot_path = try std.fmt.allocPrint(arena, "{s}/{d}/{s}", .{ snapshots_dir, num, snapshots.snapshot_leaf });
    const snapshot_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ target.root_display, snapshot_path });
    const modules_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ snapshot_path, layout.modules_dir });
    const modules_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ target.root_display, modules_path });
    const modules = target.root.openDir(io, modules_path, .{ .iterate = true }) catch |err|
        return noteFailure(failure, arena, &.{modules_display}, err);
    defer modules.close(io);
    const snapshot_root = target.root.openDir(io, snapshot_path, .{}) catch |err|
        return noteFailure(failure, arena, &.{snapshot_display}, err);
    defer snapshot_root.close(io);
    return versionsWithMarker(io, arena, snapshot_root, snapshot_display, modules, modules_display, failure);
}

fn readRecord(io: Io, arena: Allocator, target: Target, num: u32, failure: *ReadFailure) !?record.Record {
    const path = try std.fmt.allocPrint(arena, "{s}/{d}", .{ store.records_dir, num });
    const display = try espDisplayPath(arena, target, path);
    const text = try readIfPresent(io, arena, target.esp, path, display, .limited(store.max_record_len), failure) orelse return null;
    return record.parse(text) catch |err| noteFailure(failure, arena, &.{display}, err);
}

/// Looks for the overlay in the initramfs `initramfs_name` on the ESP. A snapshot whose kernel has no
/// `modules.builtin` has nothing built in.
pub fn checkOverlay(io: Io, arena: Allocator, target: Target, config: Config, num: u32, initramfs_name: []const u8, ver: []const u8, failure: *ReadFailure) !initramfs.Check {
    const display = try espDisplayPath(arena, target, initramfs_name);
    const file = target.esp.openFile(io, initramfs_name, .{}) catch |err| return noteFailure(failure, arena, &.{display}, err);
    defer file.close(io);
    const buffer = try arena.alloc(u8, @max(64 * 1024, initramfs_image.min_reader_buffer_len));
    var reader = file.reader(io, buffer);
    const scanned = initramfs_image.scan(arena, &reader.interface, ver) catch |err| switch (err) {
        error.ReadFailed => return noteFailure(failure, arena, &.{display}, reader.err orelse error.ReadFailed),
        error.OutOfMemory => return error.OutOfMemory,
    };
    const snapshots_dir = std.mem.trimEnd(u8, relative(config.snapshots_dir), "/");
    const builtin_path = try std.fmt.allocPrint(arena, "{s}/{d}/{s}/{s}/{s}/modules.builtin", .{ snapshots_dir, num, snapshots.snapshot_leaf, layout.modules_dir, ver });
    const builtin_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ target.root_display, builtin_path });
    const builtin_text = try readIfPresent(io, arena, target.root, builtin_path, builtin_display, .limited(16 * 1024 * 1024), failure);
    const builtin = if (builtin_text) |text| initramfs_image.builtinHasOverlay(text) else false;
    return initramfs.judge(scanned, builtin);
}

/// The digest of the file at `name`, relative to the ESP, null when there is none.
pub fn hashIfPresent(io: Io, arena: Allocator, target: Target, name: []const u8, failure: *ReadFailure) !?record.Digest {
    return store.hashFile(io, target.esp, name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, name)}, err),
    };
}

// A kernel name that is no plain file name would point the hashing outside the ESP root. The planner refuses such a
// record, so its files are not opened.
fn readExisting(io: Io, arena: Allocator, target: Target, stored: ?record.Record, input: layout.Input, failure: *ReadFailure) !restore.Existing {
    const kernel = (stored orelse return .{}).kernel;
    if (!restore.usableKernelName(kernel)) return .{};
    const names = try layout.targetFiles(arena, input, kernel) orelse return .{};
    return .{
        .vmlinuz = try hashIfPresent(io, arena, target, names.vmlinuz, failure),
        .initramfs = try hashIfPresent(io, arena, target, names.initramfs, failure),
    };
}

fn readSnapshotPkgbases(io: Io, arena: Allocator, target: Target, config: Config, num: u32, versions: []const []const u8, failure: *ReadFailure) ![]const layout.Pkgbase {
    const snapshots_dir = std.mem.trimEnd(u8, relative(config.snapshots_dir), "/");
    const snapshot_path = try std.fmt.allocPrint(arena, "{s}/{d}/{s}", .{ snapshots_dir, num, snapshots.snapshot_leaf });
    const snapshot_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ target.root_display, snapshot_path });
    const snapshot_root = target.root.openDir(io, snapshot_path, .{}) catch |err|
        return noteFailure(failure, arena, &.{snapshot_display}, err);
    defer snapshot_root.close(io);
    return readPkgbases(io, arena, snapshot_root, snapshot_display, versions, failure);
}

/// Reads what restoring snapshot `num`'s kernel plans from, with `force` off.
pub fn readRestoreInput(
    io: Io,
    arena: Allocator,
    target: Target,
    conf: Conf,
    config: Config,
    num: u32,
    space_override: ?esp_files.Space,
    failure: *ReadFailure,
) !restore.Input {
    const conf_text = try readConfText(io, arena, conf, failure);
    const title = try readTitle(io, arena, target.root, target.root_display, config, failure);
    const stored = try readRecord(io, arena, target, num, failure);
    const listing = store.listStore(io, arena, target.esp) catch |err|
        return noteFailure(failure, arena, &.{try espDisplayPath(arena, target, store.store_dir)}, err);
    const versions = try listVersionsInSnapshot(io, arena, target, config, num, failure);
    const esp_root = try listFiles(io, arena, target.esp, target.esp_display, failure);
    const pkgbases = try readSnapshotPkgbases(io, arena, target, config, num, versions, failure);
    const headers = if (pkgbases.len > 0) try readVmlinuzVersions(io, arena, target, esp_root, failure) else &.{};
    const existing = try readExisting(io, arena, target, stored, .{
        .esp_files = esp_root,
        .versions_with_modules = versions,
        .pkgbases = pkgbases,
        .vmlinuz_versions = headers,
    }, failure);
    const space = space_override orelse esp_files.space(target.esp) catch |err|
        return noteFailure(failure, arena, &.{target.esp_display}, err);
    const limine = try readLimineBinaries(io, arena, target, conf, false, failure);
    return .{
        .num = num,
        .conf_text = conf_text,
        .macro_name = config.cmdline_macro,
        .title = title,
        .record = stored,
        .versions_with_modules = versions,
        .esp_files = esp_root,
        .store_files = listing.files,
        .existing = existing,
        .free = space.free,
        .force = false,
        .pkgbases = pkgbases,
        .vmlinuz_versions = headers,
        .secure_boot = config.secure_boot,
        .limine = limine.binaries,
        .efi_unreadable = limine.unreadable,
        .conf_path = conf.esp_path,
    };
}

/// Reads what rendering the kernels block for the modules of the system in `system` plans from, for limine.conf's
/// text `conf_text`.
pub fn readKernelsInput(
    io: Io,
    arena: Allocator,
    target: Target,
    conf: Conf,
    conf_text: []const u8,
    config: Config,
    system: Dir,
    system_display: []const u8,
    failure: *ReadFailure,
) !restore.KernelsInput {
    const title = try readTitle(io, arena, target.root, target.root_display, config, failure);
    const files = try listFiles(io, arena, target.esp, target.esp_display, failure);
    const versions = try readVersionsWithModules(io, arena, system, system_display, failure);
    const pkgbases = try readPkgbases(io, arena, system, system_display, versions, failure);
    const limine = try readLimineBinaries(io, arena, target, conf, false, failure);
    return .{
        .conf_text = conf_text,
        .macro_name = config.cmdline_macro,
        .title = title,
        .esp_files = files,
        .versions_with_modules = versions,
        .pkgbases = pkgbases,
        .vmlinuz_versions = if (pkgbases.len > 0) try readVmlinuzVersions(io, arena, target, files, failure) else &.{},
        .secure_boot = config.secure_boot,
        .limine = limine.binaries,
        .efi_unreadable = limine.unreadable,
        .conf_path = conf.esp_path,
    };
}

const x64 = 0x8664;

fn populate(arena: Allocator, root: Dir) !void {
    try test_support.writeFile(root, "boot/vmlinuz-6.18.67_1", "k");
    try test_support.writeFile(root, "boot/initramfs-6.18.67_1.img", "i");
    try test_support.writeFile(root, "usr/lib/modules/6.18.67_1/modules.builtin", "");
    try root.createDirPath(testing.io, "usr/lib/modules/6.18.25_1/build");
    try test_support.writeFile(root, "etc/os-release", "PRETTY_NAME=\"Test Linux\"\n");
    try efiFixture(arena, root, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(root, "boot/EFI/limine/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "old"));
}

/// An empty limine.conf at `conf_path` and a new x64 Limine binary in the default efi_dir.
fn efiFixture(arena: Allocator, root: Dir, conf_path: []const u8) !void {
    try test_support.writeFile(root, conf_path, "");
    try test_support.writeFile(root, "usr/share/limine/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "new"));
}

const EfiFixtureRead = struct { binaries: []const plan.EfiBinary, dir_problem: ?plan.EfiDirProblem, unreadable: []const plan.Unreadable };

fn readEfiFixture(arena: Allocator, root: Dir, root_display: []const u8) !EfiFixtureRead {
    return readEfiFixtureFrom(arena, root, root_display, false);
}

fn readEfiFixtureFrom(arena: Allocator, root: Dir, root_display: []const u8, from_device: bool) !EfiFixtureRead {
    var failure: ReadFailure = undefined;
    const target = (try openTarget(testing.io, arena, root, root_display, .{}, &failure)).?;
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    const limine = try readLimineBinaries(testing.io, arena, target, target.conf.?, from_device, &failure);
    const efi = try readEfiBinaries(testing.io, arena, target, null, limine, &failure);
    return .{ .binaries = efi.binaries, .dir_problem = efi.dir_problem, .unreadable = limine.unreadable };
}

/// An x64 Limine binary padded with zeros to `size` bytes.
fn writeLimineOfSize(arena: Allocator, root: Dir, path: []const u8, size: u64) !void {
    try root.createDirPath(testing.io, std.fs.path.dirname(path).?);
    const file = try root.createFile(testing.io, path, .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, try test_support.peImage(arena, x64, true, "old"));
    try file.setLength(testing.io, size);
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

test "a plain directory is no subvolume and a missing one is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "snap");
    try testing.expectEqual(snapshots.DirKind.directory, snapshotsDirKind(testing.io, tmp.dir, "/snap"));
    try testing.expectEqual(snapshots.DirKind.missing, snapshotsDirKind(testing.io, tmp.dir, "/absent"));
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

    try test_support.writeFile(tmp.dir, "boot/EFI/limine/limine.conf", "");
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
    try populate(arena, tmp.dir);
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
    try testing.expectEqualStrings("EFI/limine/BOOTX64.EFI", input.efi[0].path);
    try testing.expectEqualStrings("/usr/share/limine/BOOTX64.EFI", input.efi[0].source);
    try testing.expectEqualStrings(try test_support.peImage(arena, x64, true, "new"), input.efi[0].package_bytes);
    try testing.expect(input.efi[0].differs);
}

test "candidates end in .efi in any case" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    const old = try test_support.peImage(arena, x64, true, "old");
    const paths = [_][]const u8{ "EFI/a/BOOTX64.EFI", "EFI/b/limine_x64.efi", "EFI/c/x.Efi" };
    for (paths) |path| try test_support.writeFile(tmp.dir, try std.mem.concat(arena, u8, &.{ "boot/", path }), old);
    try test_support.writeFile(tmp.dir, "boot/EFI/c/x.efi.old", old);
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(paths.len, read.binaries.len);
    for (paths, read.binaries) |path, binary| {
        try testing.expectEqualStrings(path, binary.path);
        try testing.expectEqualStrings("/usr/share/limine/BOOTX64.EFI", binary.source);
        try testing.expect(binary.differs);
    }
    try testing.expectEqual(0, read.unreadable.len);
}

test "no EFI directory gives no candidates and no warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/vmlinuz-linux", "k");
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(0, read.binaries.len);
    try testing.expectEqual(0, read.unreadable.len);
    try testing.expect(read.dir_problem == null);
}

test "outside EFI/, only limine.conf's own directory is looked at" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/limine.conf");
    const old = try test_support.peImage(arena, x64, true, "old");
    try test_support.writeFile(tmp.dir, "boot/BOOTX64.EFI", old);
    try test_support.writeFile(tmp.dir, "boot/limine/BOOTX64.EFI", old);
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(1, read.binaries.len);
    try testing.expectEqualStrings("BOOTX64.EFI", read.binaries[0].path);
}

test "a Limine binary of a CPU type that is not packaged is left alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/BOOT/BOOTIA32.EFI", try test_support.peImage(arena, 0x014c, true, "old"));
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(0, read.binaries.len);
    try testing.expectEqual(0, read.unreadable.len);
}

test "an .efi file is read up to the read limit and skipped over it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try writeLimineOfSize(arena, tmp.dir, "boot/EFI/large/at-limit.efi", efi_limit_bytes);
    try writeLimineOfSize(arena, tmp.dir, "boot/EFI/large/over-limit.efi", efi_limit_bytes + 1);
    for ([_]bool{ false, true }) |from_device| {
        const read = try readEfiFixtureFrom(arena, tmp.dir, "", from_device);
        try testing.expectEqual(1, read.binaries.len);
        try testing.expectEqualStrings("EFI/large/at-limit.efi", read.binaries[0].path);
        try testing.expectEqual(0, read.unreadable.len);
    }
}

test "running out of memory while reading a candidate fails the read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try writeLimineOfSize(arena, tmp.dir, "boot/EFI/limine/BOOTX64.EFI", 1024 * 1024);
    var buffer: [64 * 1024]u8 = undefined;
    var small: std.heap.FixedBufferAllocator = .init(&buffer);
    try testing.expectError(error.OutOfMemory, readEfiFixture(small.allocator(), tmp.dir, ""));
}

test "a non-Limine binary is never a candidate for replacement" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", try test_support.peImage(arena, x64, false, "shim"));
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(0, read.binaries.len);
}

test "an unreadable candidate is reported and the read goes on" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "old"));
    try test_support.writeFile(tmp.dir, "boot/EFI/Microsoft/x.efi", "windows");
    try tmp.dir.setFilePermissions(testing.io, "boot/EFI/Microsoft/x.efi", @fromBackingInt(0), .{});
    const read = try readEfiFixture(arena, tmp.dir, "/mnt");
    try testing.expectEqual(1, read.binaries.len);
    try testing.expectEqualStrings("EFI/limine/BOOTX64.EFI", read.binaries[0].path);
    try testing.expectEqual(1, read.unreadable.len);
    try testing.expectEqualStrings("/mnt/boot/EFI/Microsoft/x.efi", read.unreadable[0].path);
    try testing.expectEqual(.file, read.unreadable[0].kind);
    try testing.expectEqual(error.AccessDenied, read.unreadable[0].err);
}

test "a directory that cannot be listed is reported and the walk goes on" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/BOOT/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "old"));
    try tmp.dir.createDirPath(testing.io, "boot/EFI/Vendor");
    try tmp.dir.setFilePermissions(testing.io, "boot/EFI/Vendor", @fromBackingInt(0), .{});
    defer tmp.dir.setFilePermissions(testing.io, "boot/EFI/Vendor", .default_dir, .{}) catch {};
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(1, read.binaries.len);
    try testing.expectEqualStrings("EFI/BOOT/BOOTX64.EFI", read.binaries[0].path);
    try testing.expectEqual(1, read.unreadable.len);
    try testing.expectEqualStrings("/boot/EFI/Vendor", read.unreadable[0].path);
    try testing.expectEqual(.directory, read.unreadable[0].kind);
    try testing.expectEqual(error.AccessDenied, read.unreadable[0].err);
}

test "limine.conf's directory is still checked when EFI/ cannot be listed" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "old"));
    // Search permission alone lets limine.conf be opened through EFI/, but not EFI/ be listed.
    try tmp.dir.setFilePermissions(testing.io, "boot/EFI", @fromBackingInt(0o100), .{});
    defer tmp.dir.setFilePermissions(testing.io, "boot/EFI", .default_dir, .{}) catch {};
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(1, read.binaries.len);
    try testing.expectEqualStrings("EFI/limine/BOOTX64.EFI", read.binaries[0].path);
    try testing.expectEqual(1, read.unreadable.len);
    try testing.expectEqualStrings("/boot/EFI", read.unreadable[0].path);
    try testing.expectEqual(.directory, read.unreadable[0].kind);
}

test "limine.conf's directory is inside the EFI tree by its first component, in any case" {
    for ([_][]const u8{ "EFI", "EFI/limine", "efi/limine", "Efi/BOOT/x" }) |path| try testing.expect(insideEfiTree(path));
    for ([_][]const u8{ "", "limine", "EFIx/limine", "boot/EFI" }) |path| try testing.expect(!insideEfiTree(path));
}

test "update_efi = no plans no EFI update, but reads the Limine binaries for what limine.conf may become" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    const config: Config = .{ .update_efi = false };
    const target = try openFixture(arena, tmp.dir, config);
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    var failure: ReadFailure = undefined;
    const input = try readSyncInput(testing.io, arena, target, target.conf.?, config, &failure);
    try testing.expectEqual(@as(usize, 0), input.efi.len);
    try testing.expectEqual(@as(usize, 0), input.efi_unreadable.len);
    try testing.expectEqual(@as(usize, 1), input.limine.len);
    try testing.expectEqualStrings("EFI/limine/limine.conf", input.conf_path);
    try testing.expect(!input.secure_boot);
}

test "a sync warns about a candidate that cannot be read also when it updates no EFI binary" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    try test_support.writeFile(tmp.dir, "boot/EFI/Microsoft/x.efi", "windows");
    try tmp.dir.setFilePermissions(testing.io, "boot/EFI/Microsoft/x.efi", @fromBackingInt(0), .{});
    for ([_]Config{ .{ .update_efi = false }, .{ .efi_dir = "/missing" } }) |config| {
        const target = try openFixture(arena, tmp.dir, config);
        defer target.esp.close(testing.io);
        defer target.conf.?.dir.close(testing.io);
        var failure: ReadFailure = undefined;
        const input = try readSyncInput(testing.io, arena, target, target.conf.?, config, &failure);
        try testing.expectEqual(@as(usize, 0), input.efi.len);
        try testing.expectEqual(@as(usize, 1), input.limine.len);
        try testing.expectEqual(1, input.efi_unreadable.len);
        try testing.expectEqualStrings("/boot/EFI/Microsoft/x.efi", input.efi_unreadable[0].path);
        try testing.expectEqual(error.AccessDenied, input.efi_unreadable[0].err);
    }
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
    try test_support.writeFile(tmp.dir, "usr/lib/os-release", "NAME=Other\n");
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
    try testing.expectEqualStrings("Mine", try readTitle(io, arena, tmp.dir, "", .{ .title = "Mine" }, &failure));
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, "", .{ .title = " \t " }, &failure));
    try test_support.writeFile(tmp.dir, "etc/os-release", "PRETTY_NAME=\"  \"\nNAME=\"/First\"\n");
    try testing.expectEqualStrings("First", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
    try test_support.writeFile(tmp.dir, "etc/os-release", "PRETTY_NAME=\"/\"\n");
    try testing.expectEqualStrings("Other", try readTitle(io, arena, tmp.dir, "", .{}, &failure));
}

test "read failures name the path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populate(arena, tmp.dir);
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

test "readSnapshots skips what is not a snapshot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const xml = "<snapshot><type>single</type><num>{d}</num><date>2026-12-08 11:37:00</date></snapshot>";
    try tmp.dir.createDirPath(testing.io, ".snapshots/lost+found");
    try test_support.writeFile(tmp.dir, ".snapshots/4.tmp/info.xml", try std.fmt.allocPrint(arena, xml, .{4}));
    try tmp.dir.createDirPath(testing.io, ".snapshots/5");
    for ([_][]const u8{ "05", "+5", "0_5" }) |lookalike| {
        try test_support.writeFile(tmp.dir, try std.fmt.allocPrint(arena, ".snapshots/{s}/info.xml", .{lookalike}), try std.fmt.allocPrint(arena, xml, .{5}));
    }
    try test_support.writeFile(tmp.dir, ".snapshots/6/info.xml", try std.fmt.allocPrint(arena, xml, .{7}));
    try test_support.writeFile(tmp.dir, ".snapshots/3/info.xml", try std.fmt.allocPrint(arena, xml, .{3}));
    try test_support.writeFile(tmp.dir, ".snapshots/3/snapshot/usr/lib/modules/6.18.67_1/modules.builtin", "");
    try tmp.dir.createDirPath(testing.io, ".snapshots/3/snapshot/usr/lib/modules/6.18.25_1/build");

    const target: Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = null };
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    const found = try readSnapshots(testing.io, arena, target, .{}, true, &warn.writer, &.{}, &failure);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqual(@as(u32, 3), found[0].num);
    try testing.expect(found[0].info != null);
    try testing.expectEqual(@as(usize, 1), found[0].versions_with_modules.len);
    try testing.expectEqualStrings("6.18.67_1", found[0].versions_with_modules[0]);
    try testing.expectEqual(@as(u32, 6), found[1].num);
    try testing.expect(found[1].info == null);
    try testing.expectEqualStrings(
        "limen: warning: /.snapshots/6/info.xml describes snapshot 7, ignoring snapshot 6\n",
        warn.written(),
    );

    const without = try readSnapshots(testing.io, arena, target, .{}, false, &warn.writer, &.{}, &failure);
    try testing.expectEqual(@as(usize, 0), without[0].versions_with_modules.len);
}

test "an info.xml that is a directory or larger than 64 KiB is ignored with a warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".snapshots/4/info.xml");
    try test_support.writeFile(tmp.dir, ".snapshots/5/info.xml", try arena.alloc(u8, 64 * 1024 + 1));
    try test_support.writeFile(tmp.dir, ".snapshots/6/info.xml", "<snapshot><type>single</type><num>6</num><date>2026-12-08 11:37:00</date></snapshot>");
    const exact = try arena.alloc(u8, 64 * 1024);
    @memset(exact, '\n');
    const head = "<snapshot><type>single</type><num>7</num><date>2026-12-08 11:37:00</date></snapshot>";
    @memcpy(exact[0..head.len], head);
    try test_support.writeFile(tmp.dir, ".snapshots/7/info.xml", exact);
    const target: Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = null };
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    const found = try readSnapshots(testing.io, arena, target, .{}, false, &warn.writer, &.{}, &failure);
    try testing.expectEqual(@as(usize, 4), found.len);
    try testing.expect(found[0].info == null and found[1].info == null);
    try testing.expect(found[2].info != null);
    try testing.expect(found[3].info != null);
    try testing.expectEqualStrings(
        "limen: warning: /.snapshots/4/info.xml is not valid snapshot metadata, ignoring snapshot 4\n" ++
            "limen: warning: /.snapshots/5/info.xml is not valid snapshot metadata, ignoring snapshot 5\n",
        warn.written(),
    );
}

test "an info.xml that cannot be read for another reason fails the read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".snapshots/7");
    try tmp.dir.symLink(testing.io, "info.xml", ".snapshots/7/info.xml", .{});
    const target: Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = null };
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    try testing.expectError(error.SymLinkLoop, readSnapshots(testing.io, arena, target, .{}, false, &warn.writer, &.{}, &failure));
    try testing.expectEqualStrings("/.snapshots/7/info.xml", failure.path);
}

test "a warning that cannot be written does not fail the read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, ".snapshots/3/info.xml", "not metadata");
    try test_support.writeFile(tmp.dir, ".snapshots/6/info.xml", "<snapshot><type>single</type><num>7</num><date>2026-12-08 11:37:00</date></snapshot>");
    const target: Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = null };
    var full: Io.Writer = .fixed(&.{});
    var failure: ReadFailure = undefined;
    const found = try readSnapshots(testing.io, arena, target, .{}, false, &full, &.{}, &failure);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expect(found[0].info == null and found[1].info == null);
}

test "readSnapshots without a snapshots directory finds none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target: Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = null };
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    try testing.expectEqual(@as(usize, 0), (try readSnapshots(testing.io, arena, target, .{}, true, &warn.writer, &.{}, &failure)).len);
}

test "readTimeZone is null without a usable etc/localtime" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try testing.expect(readTimeZone(testing.io, arena, tmp.dir) == null);
    try test_support.writeFile(tmp.dir, "etc/localtime", "not a zone");
    try testing.expect(readTimeZone(testing.io, arena, tmp.dir) == null);
}

const hex_a: [128]u8 = @splat('a');
const hex_b: [128]u8 = @splat('b');
const record_text = "limen 1\nkernel 6.18.67_1\nvmlinuz " ++ hex_a ++ "\ninitramfs " ++ hex_b ++ "\n";

test "readSnapshotState lists records, store files and leftovers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    try test_support.writeFile(tmp.dir, "boot/limen/records/4", record_text);
    try test_support.writeFile(tmp.dir, "boot/limen/records/8d2e4f6a1c3b5e7f", "partial");
    try test_support.writeFile(tmp.dir, "boot/limen/store/" ++ hex_b[0..32], "bb");
    try test_support.writeFile(tmp.dir, "boot/limen/store/" ++ hex_a[0..32], "a");
    try test_support.writeFile(tmp.dir, "boot/limen/store/5f3c9a0e1b2d4c6f", "partial");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    const read = try readSnapshotState(testing.io, arena, target, .{}, false, &warn.writer, &.{}, &failure);
    try testing.expectEqual(@as(usize, 1), read.records.len);
    try testing.expectEqual(@as(u32, 4), read.records[0].num);
    try testing.expectEqual(@as(usize, 2), read.store_files.len);
    try testing.expectEqualStrings(hex_a[0..32], read.store_files[0].name);
    try testing.expectEqual(@as(u64, 2), read.store_files[1].size);
    try testing.expectEqual(@as(usize, 2), read.temporary_files.len);
    try testing.expectEqualStrings("limen/records/8d2e4f6a1c3b5e7f", read.temporary_files[0]);
    try testing.expectEqualStrings("limen/store/5f3c9a0e1b2d4c6f", read.temporary_files[1]);
    try testing.expectEqual(@as(u64, 1), read.largest.vmlinuz);
    try testing.expect(read.tz == null);
}

test "readSnapshotState finds the records whose snapshot lacks their kernel's modules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    const xml = "<snapshot><type>single</type><num>{d}</num><date>2026-12-08 11:37:00</date></snapshot>";
    for ([_]u32{ 3, 4, 5 }) |num| {
        try test_support.writeFile(tmp.dir, try std.fmt.allocPrint(arena, "boot/limen/records/{d}", .{num}), record_text);
        try test_support.writeFile(tmp.dir, try std.fmt.allocPrint(arena, ".snapshots/{d}/info.xml", .{num}), try std.fmt.allocPrint(arena, xml, .{num}));
    }
    try test_support.writeFile(tmp.dir, "boot/limen/records/6", record_text);
    try test_support.writeFile(tmp.dir, ".snapshots/3/snapshot/usr/lib/modules/6.18.67_1/modules.builtin", "");
    try test_support.writeFile(tmp.dir, ".snapshots/4/snapshot/usr/lib/modules/6.12.68_1/modules.builtin", "");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    const read = try readSnapshotState(testing.io, arena, target, .{}, false, &warn.writer, &.{}, &failure);
    // Record 6 has no snapshot: it is dropped as deleted, so its modules are not looked for.
    try testing.expectEqualSlices(u32, &.{ 4, 5 }, read.missing_modules);
}

test "a malformed record is named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    try test_support.writeFile(tmp.dir, "boot/limen/records/3", "limen 2\n");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    var warn: Io.Writer.Allocating = .init(arena);
    var failure: ReadFailure = undefined;
    try testing.expectError(error.UnknownFormat, readSnapshotState(testing.io, arena, target, .{}, false, &warn.writer, &.{}, &failure));
    try testing.expectEqualStrings("/boot/limen/records/3", failure.path);
}

test "a restore reads only its own record and names it when it is malformed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    try test_support.writeFile(tmp.dir, "boot/limen/records/3", "limen 2\n");
    try tmp.dir.createDirPath(testing.io, ".snapshots/4/snapshot/usr/lib/modules");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    var failure: ReadFailure = undefined;
    const space: esp_files.Space = .{ .free = 1, .total = 1 };
    const other = try readRestoreInput(testing.io, arena, target, target.conf.?, .{}, 4, space, &failure);
    try testing.expect(other.record == null);
    try testing.expectError(error.UnknownFormat, readRestoreInput(testing.io, arena, target, target.conf.?, .{}, 3, space, &failure));
    try testing.expectEqualStrings("/boot/limen/records/3", failure.path);
}

test "the kernels input takes the modules from the system given" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(arena, tmp.dir);
    try test_support.writeFile(tmp.dir, "top/@.old/usr/lib/modules/6.18.60_1/modules.builtin", "");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    const system = try tmp.dir.openDir(testing.io, "top/@.old", .{});
    defer system.close(testing.io);
    var failure: ReadFailure = undefined;
    const input = try readKernelsInput(testing.io, arena, target, target.conf.?, "conf\n", .{}, system, "/@.old", &failure);
    try testing.expectEqualStrings("conf\n", input.conf_text);
    try testing.expectEqualStrings("CMDLINE", input.macro_name);
    try testing.expectEqualStrings("Test Linux", input.title);
    try testing.expectEqual(2, input.esp_files.len);
    try testing.expectEqual(1, input.versions_with_modules.len);
    try testing.expectEqualStrings("6.18.60_1", input.versions_with_modules[0]);
}

test "a limine.conf candidate that cannot be checked is named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "boot");
    var failure: ReadFailure = undefined;
    const too_long = try arena.alloc(u8, 300);
    @memset(too_long, 'x');
    const config: Config = .{ .limine_conf = too_long };
    try testing.expectError(error.NameTooLong, openTarget(testing.io, arena, tmp.dir, "", config, &failure));
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "/boot/", too_long }), failure.path);
}

test "pkgbase files name the package, trimmed, and only with modules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/limine.conf", "");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.3-arch1-1/modules.builtin", "");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.3-arch1-1/pkgbase", "linux\n");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.12.60-1-lts/modules.builtin", "");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.12.60-1-lts/pkgbase", "  linux-lts \n");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.2-arch1-1/pkgbase", "linux\n");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.4-arch1-1/modules.builtin", "");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.4-arch1-1/pkgbase", "\n");
    const target = try openFixture(arena, tmp.dir, .{});
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    var failure: ReadFailure = undefined;
    const input = try readLayoutInput(testing.io, arena, target, &failure);
    try testing.expectEqual(2, input.pkgbases.len);
    for (input.pkgbases) |entry| {
        const expected = if (std.mem.eql(u8, entry.version, "6.18.3-arch1-1")) "linux" else "linux-lts";
        try testing.expectEqualStrings(expected, entry.name);
        try testing.expect(std.mem.eql(u8, entry.version, "6.18.3-arch1-1") or std.mem.eql(u8, entry.version, "6.12.60-1-lts"));
    }
}

test "copied vmlinuz files take the header version of their store file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const target: Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = null };
    const kernel = try test_support.writeStoreFile(tmp.dir, try test_support.bzImage(arena, "7.3.8-arch1-1"));
    const not_a_kernel = try test_support.writeStoreFile(tmp.dir, "not a boot image");
    const initramfs_digest = try test_support.writeStoreFile(tmp.dir, "initramfs");
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-linux", .digest = kernel, .size = 0x600, .replaced = null },
        .{ .name = "initramfs-linux.img", .digest = initramfs_digest, .size = 9, .replaced = null },
        .{ .name = "vmlinuz-linux-zen", .digest = not_a_kernel, .size = 16, .replaced = null },
    };
    var failure: ReadFailure = undefined;
    const versions = try readCopiedVmlinuzVersions(io, arena, target, &copies, &failure);
    try testing.expectEqual(2, versions.len);
    try testing.expectEqualStrings("vmlinuz-linux", versions[0].name);
    try testing.expectEqualStrings("7.3.8-arch1-1", versions[0].version.?);
    try testing.expectEqualStrings("vmlinuz-linux-zen", versions[1].name);
    try testing.expect(versions[1].version == null);

    const missing: record.Digest = @splat('0');
    const gone = [_]restore.Copy{.{ .name = "vmlinuz-linux", .digest = missing, .size = 1, .replaced = null }};
    try testing.expectError(error.FileNotFound, readCopiedVmlinuzVersions(io, arena, target, &gone, &failure));
    try testing.expectEqualStrings("/boot/limen/store/00000000000000000000000000000000", failure.path);
}

const read_conf_text = "conf text\n";

fn readLimineFixture(arena: Allocator, root: Dir) !LimineRead {
    var failure: ReadFailure = undefined;
    const target = (try openTarget(testing.io, arena, root, "", .{}, &failure)).?;
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    return readLimineBinaries(testing.io, arena, target, target.conf.?, false, &failure);
}

test "every Limine binary is read, with or without a packaged one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "old"));
    try test_support.writeFile(tmp.dir, "boot/EFI/a64/BOOTAA64.EFI", try test_support.peImage(arena, 0xAA64, true, "arm"));
    const read = try readLimineFixture(arena, tmp.dir);
    try testing.expectEqual(2, read.binaries.len);
    try testing.expectEqualStrings("EFI/a64/BOOTAA64.EFI", read.binaries[0].path);
    try testing.expectEqual(@as(u16, 0xAA64), read.binaries[0].machine);
    try testing.expectEqualStrings("EFI/limine/BOOTX64.EFI", read.binaries[1].path);
    try testing.expectEqual(@as(?[]const u8, null), read.binaries[1].reads);
}

test "a signed enrolled binary is read as such" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    const image = try test_support.peImageWith(arena, x64, "old", .{ .limine = true, .slot = .{ .enrolled = read_conf_text }, .signed = true });
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", image);
    const read = try readLimineFixture(arena, tmp.dir);
    try testing.expectEqual(1, read.binaries.len);
    try testing.expect(read.binaries[0].signed);
    try testing.expect(read.binaries[0].slot == .enrolled);
    try testing.expectEqualStrings("EFI/limine/limine.conf", read.binaries[0].reads.?);
}

test "binaries that are not Limine are left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/other/grub.efi", try test_support.peImageWith(arena, x64, "other", .{ .limine = false, .signed = true }));
    const read = try readLimineFixture(arena, tmp.dir);
    try testing.expectEqual(0, read.binaries.len);
}

test "readEfiBinaries marks a signed or enrolled pair" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    const image = try test_support.peImageWith(arena, x64, "old", .{ .limine = true, .slot = .{ .enrolled = read_conf_text }, .signed = true });
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", image);
    try test_support.writeFile(tmp.dir, "boot/EFI/BOOT/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "plain"));
    const read = try readEfiFixture(arena, tmp.dir, "");
    try testing.expectEqual(2, read.binaries.len);
    try testing.expect(!read.binaries[0].signed and !read.binaries[0].enrolled);
    try testing.expect(read.binaries[1].signed and read.binaries[1].enrolled);
}

test "an enrolled binary whose limine.conf search fails fails the read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    const image = try test_support.peImageWith(arena, x64, "old", .{ .limine = true, .slot = .{ .enrolled = read_conf_text } });
    try test_support.writeFile(tmp.dir, "boot/EFI/other/BOOTX64.EFI", image);
    // A symlink to itself where the search expects the directory boot/limine fails with something else than not found.
    try tmp.dir.symLink(testing.io, "boot", "boot/boot", .{});
    try testing.expectError(error.SymLinkLoop, readLimineFixture(arena, tmp.dir));
}

test "a plain binary is not searched" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try efiFixture(arena, tmp.dir, "boot/EFI/limine/limine.conf");
    try test_support.writeFile(tmp.dir, "boot/EFI/other/BOOTX64.EFI", try test_support.peImage(arena, x64, true, "old"));
    try tmp.dir.symLink(testing.io, "boot", "boot/boot", .{});
    const read = try readLimineFixture(arena, tmp.dir);
    try testing.expectEqual(1, read.binaries.len);
    try testing.expectEqual(@as(?[]const u8, null), read.binaries[0].reads);
}

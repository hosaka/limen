const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const cmdline = @import("cmdline.zig");
const efi_binary = @import("efi_binary.zig");
const enroll = @import("enroll.zig");
const fuzz_support = @import("fuzz_support.zig");
const kernels_block = @import("kernels.zig");
const layout = @import("layout.zig");
const limine_conf = @import("limine_conf.zig");
const plan_mod = @import("plan.zig");
const record = @import("record.zig");
const rollback_marker = @import("rollback_marker.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");

pub const Existing = struct { vmlinuz: ?record.Digest = null, initramfs: ?record.Digest = null };

pub const Input = struct {
    num: u32,
    conf_text: []const u8,
    macro_name: []const u8,
    title: []const u8,
    /// null when `<esp>/limen/records/<num>` does not exist.
    record: ?record.Record,
    /// Kernel versions with modules in snapshot `num`.
    versions_with_modules: []const []const u8,
    /// The ESP root as it is now.
    esp_files: []const layout.EspFile,
    store_files: []const store.StoreFile,
    /// Digests of the record kernel's two files in the ESP root, when present.
    existing: Existing,
    free: u64,
    force: bool,
    /// The packages of the modules in snapshot `num`.
    pkgbases: []const layout.Pkgbase = &.{},
    /// The ESP's `vmlinuz-*` files with their boot header version, read when `pkgbases` is not empty.
    vmlinuz_versions: []const layout.VmlinuzVersion = &.{},
    keep: Keep = .none,
    /// The rollback marker's entries, empty when there is no marker.
    marker: []const rollback_marker.Entry = &.{},
    secure_boot: bool,
    limine: []const plan_mod.LimineBinary,
    /// The candidates for Limine binaries that could not be read, which the run warns about.
    efi_unreadable: []const plan_mod.Unreadable = &.{},
    /// limine.conf's path relative to the ESP.
    conf_path: []const u8,
};

/// Which of the files that the copies replace the run keeps in the store: none, every one (a rollback), or those
/// whose digest the rollback marker lists (a restore that finishes an interrupted rollback).
pub const Keep = enum { none, replaced, listed };

/// `name` is the file's name in the ESP root; the source is the store file `digest[0..store.name_len]`.
pub const Copy = struct {
    name: []const u8,
    digest: record.Digest,
    size: u64,
    /// The digest of the file of this name in the ESP root, which the copy replaces. Null when there is none.
    replaced: ?record.Digest,
};

/// A file in the ESP root that a copy replaces, kept in the store under its digest.
pub const Kept = struct {
    name: []const u8,
    digest: record.Digest,
    size: u64,
    /// The store holds the digest already, so the copy may replace the file.
    in_store: bool,
};

pub const Restore = struct {
    /// vmlinuz first, then the initramfs.
    copies: []const Copy,
    /// ESP root names that already hold the record's file.
    matching: []const []const u8,
    /// In the order of the copies.
    keeps: []const Kept,
    /// The rollback marker to write before the first kept file moves. Null when nothing is kept, or when the marker
    /// lists every kept file already.
    marker: ?[]const rollback_marker.Entry,
    sync_input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    /// The value of the conf's `${CMDLINE}`.
    macro_value: []const u8,
};

pub const Problem = union(enum) {
    conf: limine_conf.Problem,
    root_subvolume: cmdline.RootSubvolume,
    no_record,
    unusable_kernel_name: []const u8,
    no_modules: []const u8,
    /// The record's kernel, which no `pkgbase` file of the snapshot's modules names a package for.
    no_package: []const u8,
    /// The store file's name, relative to the store directory.
    store_file_missing: []const u8,
    /// The ESP root name.
    differs: []const u8,
    no_space: struct { needed: u64, free: u64 },
    no_kernels,
    binaries: enroll.Refusal,
};

pub const Result = union(enum) { ok: Restore, problem: Problem };

/// A kernel version that is a plain file name component, so that its file names stay in the ESP root.
pub fn usableKernelName(ver: []const u8) bool {
    return ver.len != 0 and std.mem.findAny(u8, ver, "/\x00") == null;
}

const KernelFile = struct { name: []const u8, digest: record.Digest, existing: ?record.Digest };

pub const RootOfConf = union(enum) { by_path: []const u8, problem: Problem };

/// The value of the conf's macro when it names the root subvolume by path, else what refuses the conf.
pub fn rootOfConf(conf_text: []const u8, macro_name: []const u8) RootOfConf {
    const parsed = switch (limine_conf.parse(conf_text, macro_name)) {
        .ok => |parsed| parsed,
        .problem => |problem| return .{ .problem = .{ .conf = problem } },
    };
    const naming = cmdline.rootSubvolume(parsed.macro_value);
    if (naming != .by_path) return .{ .problem = .{ .root_subvolume = naming } };
    return .{ .by_path = parsed.macro_value };
}

pub const KernelsInput = struct {
    conf_text: []const u8,
    macro_name: []const u8,
    title: []const u8,
    esp_files: []const layout.EspFile,
    versions_with_modules: []const []const u8,
    /// The packages of the modules of the root being planned for.
    pkgbases: []const layout.Pkgbase = &.{},
    vmlinuz_versions: []const layout.VmlinuzVersion = &.{},
    secure_boot: bool,
    limine: []const plan_mod.LimineBinary,
    /// The candidates for Limine binaries that could not be read, which the run warns about.
    efi_unreadable: []const plan_mod.Unreadable = &.{},
    /// limine.conf's path relative to the ESP.
    conf_path: []const u8,
    /// Read for the ESP root as `esp_files` lists it, when `secure_boot` is on or the current kernels block names store
    /// files.
    kernel_store: ?plan_mod.KernelStore = null,

    pub fn discoveryInput(self: KernelsInput) layout.Input {
        return .{
            .esp_files = self.esp_files,
            .versions_with_modules = self.versions_with_modules,
            .pkgbases = self.pkgbases,
            .vmlinuz_versions = self.vmlinuz_versions,
        };
    }
};

pub const Kernels = struct { sync_input: plan_mod.SyncInput, plan: plan_mod.Plan };
pub const PlannedKernels = union(enum) {
    ok: Kernels,
    no_kernels,
    binaries: enroll.Refusal,
    kernel_copies_refused: plan_mod.KernelCopiesRefused,
};

/// Only for a conf that `rootOfConf` accepted.
pub fn planKernels(arena: Allocator, input: KernelsInput) Allocator.Error!PlannedKernels {
    const sync_input: plan_mod.SyncInput = .{
        .conf_text = input.conf_text,
        .macro_name = input.macro_name,
        .title = input.title,
        .discovery = try layout.discover(arena, input.discoveryInput()),
        .efi = &.{},
        .efi_unreadable = input.efi_unreadable,
        // The restore runs in a snapshot boot too, and it leaves the snapshots block, the records and the snapshots'
        // store files as they are.
        .booted = .normal,
        .snapshots = .copy,
        .secure_boot = input.secure_boot,
        .limine = input.limine,
        .conf_path = input.conf_path,
        .kernel_store = input.kernel_store,
    };
    const planned = switch (try plan_mod.planSync(arena, sync_input)) {
        .ok => |planned| planned,
        .problem => |problem| switch (problem) {
            .no_kernels => return .no_kernels,
            .binaries => |refusal| return .{ .binaries = refusal },
            .kernel_copies_refused => |refused| return .{ .kernel_copies_refused = refused },
            .conf, .snapshot_boot, .replaced_root, .capture_refused => unreachable,
        },
    };
    return .{ .ok = .{ .sync_input = sync_input, .plan = planned } };
}

/// What a restore copies into the ESP root, settled before the kernels block is planned.
pub const Copies = struct {
    copies: []const Copy,
    matching: []const []const u8,
    macro_value: []const u8,
    /// The kernels block's input for the ESP root once the copies are in it.
    kernels: KernelsInput,
};

pub const PlannedCopies = union(enum) { ok: Copies, problem: Problem };

pub fn planCopies(arena: Allocator, input: Input) Allocator.Error!PlannedCopies {
    const macro_value = switch (rootOfConf(input.conf_text, input.macro_name)) {
        .by_path => |value| value,
        .problem => |problem| return .{ .problem = problem },
    };
    const stored = input.record orelse return .{ .problem = .no_record };
    if (!usableKernelName(stored.kernel)) return .{ .problem = .{ .unusable_kernel_name = stored.kernel } };
    if (!layout.hasModules(input.versions_with_modules, stored.kernel)) return .{ .problem = .{ .no_modules = stored.kernel } };

    const names = try layout.targetFiles(arena, layoutInput(input), stored.kernel) orelse
        return .{ .problem = .{ .no_package = stored.kernel } };
    const files = [_]KernelFile{
        .{ .name = names.vmlinuz, .digest = stored.vmlinuz, .existing = input.existing.vmlinuz },
        .{ .name = names.initramfs, .digest = stored.initramfs, .existing = input.existing.initramfs },
    };
    var sizes: [files.len]u64 = undefined;
    for (&files, &sizes) |*file, *size| {
        const store_name = file.digest[0..store.name_len];
        // The digests in `files` are copies on this stack frame, so the returned name goes into the arena.
        size.* = storeFileSize(input.store_files, store_name) orelse
            return .{ .problem = .{ .store_file_missing = try arena.dupe(u8, store_name) } };
    }

    var copies: std.ArrayList(Copy) = .empty;
    var matching: std.ArrayList([]const u8) = .empty;
    for (&files, sizes) |*file, size| {
        if (file.existing) |existing| {
            if (std.mem.eql(u8, &existing, &file.digest)) {
                try matching.append(arena, file.name);
                continue;
            }
            if (!input.force) return .{ .problem = .{ .differs = file.name } };
        }
        try copies.append(arena, .{ .name = file.name, .digest = file.digest, .size = size, .replaced = file.existing });
    }

    var needed: u64 = 0;
    for (copies.items) |copy| needed += copy.size;
    if (needed > input.free) return .{ .problem = .{ .no_space = .{ .needed = needed, .free = input.free } } };

    const after = try filesAfterCopies(arena, input, copies.items, names.vmlinuz, stored.kernel);
    return .{ .ok = .{
        .copies = copies.items,
        .matching = matching.items,
        .macro_value = macro_value,
        .kernels = .{
            .conf_text = input.conf_text,
            .macro_name = input.macro_name,
            .title = input.title,
            .esp_files = after.esp_files,
            .versions_with_modules = input.versions_with_modules,
            .pkgbases = input.pkgbases,
            .vmlinuz_versions = after.vmlinuz_versions,
            .secure_boot = input.secure_boot,
            .limine = input.limine,
            .efi_unreadable = input.efi_unreadable,
            .conf_path = input.conf_path,
        },
    } };
}

/// Plans the kernels block for `copies.kernels`, with the store copies of the installed kernels its `kernel_store`
/// was read for, and the files the copies keep.
pub fn planRestore(arena: Allocator, input: Input, copies: Copies) Allocator.Error!Result {
    const kept = try planKeeps(arena, input, copies.copies);
    var kernels_input = copies.kernels;
    if (kernels_input.kernel_store) |*kernel_store| if (kept.marker) |marker| if (kernel_store.referenced) |referenced| {
        // The marker this run writes lists the kept files, whose store copies `rollback --undo` puts back.
        kernel_store.referenced = try std.mem.concat(arena, []const u8, &.{ referenced, try rollback_marker.storeNames(arena, marker) });
    };
    const kernels = switch (try planKernels(arena, kernels_input)) {
        .ok => |kernels| kernels,
        .no_kernels => return .{ .problem = .no_kernels },
        .binaries => |refusal| return .{ .problem = .{ .binaries = refusal } },
        // The store copies take the free space after the copies into the ESP root, and the two together are what
        // check 7 counts.
        .kernel_copies_refused => |refused| {
            const free = kernels_input.kernel_store.?.free;
            return .{ .problem = .{ .no_space = .{ .needed = free + refused.missing, .free = free } } };
        },
    };
    return .{ .ok = .{
        .copies = copies.copies,
        .matching = copies.matching,
        .keeps = kept.keeps,
        .marker = kept.marker,
        .sync_input = kernels.sync_input,
        .plan = kernels.plan,
        .macro_value = copies.macro_value,
    } };
}

const Keeps = struct { keeps: []const Kept, marker: ?[]const rollback_marker.Entry };

fn planKeeps(arena: Allocator, input: Input, copies: []const Copy) Allocator.Error!Keeps {
    var keeps: std.ArrayList(Kept) = .empty;
    var unlisted: std.ArrayList(rollback_marker.Entry) = .empty;
    for (copies) |copy| {
        const replaced = copy.replaced orelse continue;
        const listed = rollback_marker.lists(input.marker, &replaced);
        switch (input.keep) {
            .none => continue,
            .replaced => {},
            .listed => if (!listed) continue,
        }
        try keeps.append(arena, .{
            .name = copy.name,
            .digest = replaced,
            .size = espFileSize(input.esp_files, copy.name),
            .in_store = storeFileSize(input.store_files, replaced[0..store.name_len]) != null or keptAlready(keeps.items, &replaced),
        });
        if (!listed) try unlisted.append(arena, .{ .name = copy.name, .digest = replaced });
    }
    if (unlisted.items.len == 0) return .{ .keeps = keeps.items, .marker = null };
    return .{ .keeps = keeps.items, .marker = try std.mem.concat(arena, rollback_marker.Entry, &.{ input.marker, unlisted.items }) };
}

fn keptAlready(keeps: []const Kept, digest: *const record.Digest) bool {
    for (keeps) |kept| {
        if (std.mem.eql(u8, &kept.digest, digest)) return true;
    }
    return false;
}

fn espFileSize(files: []const layout.EspFile, name: []const u8) u64 {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return file.size;
    }
    return 0;
}

pub fn storeFileSize(files: []const store.StoreFile, name: []const u8) ?u64 {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return file.size;
    }
    return null;
}

fn layoutInput(input: Input) layout.Input {
    return .{
        .esp_files = input.esp_files,
        .versions_with_modules = input.versions_with_modules,
        .pkgbases = input.pkgbases,
        .vmlinuz_versions = input.vmlinuz_versions,
    };
}

const AfterCopies = struct { esp_files: []const layout.EspFile, vmlinuz_versions: []const layout.VmlinuzVersion };

// A copied vmlinuz carries the record's kernel in its header.
fn filesAfterCopies(arena: Allocator, input: Input, copies: []const Copy, vmlinuz_name: []const u8, kernel: []const u8) Allocator.Error!AfterCopies {
    var headers: std.ArrayList(layout.VmlinuzVersion) = .empty;
    try headers.appendSlice(arena, input.vmlinuz_versions);
    for (copies) |copy| {
        if (input.pkgbases.len > 0 and std.mem.eql(u8, copy.name, vmlinuz_name)) try setHeaderVersion(arena, &headers, copy.name, kernel);
    }
    return .{ .esp_files = try espFilesAfter(arena, input.esp_files, copies), .vmlinuz_versions = headers.items };
}

/// The ESP root `esp_files` once the copies are in it.
pub fn espFilesAfter(arena: Allocator, esp_files: []const layout.EspFile, copies: []const Copy) Allocator.Error![]const layout.EspFile {
    var files: std.ArrayList(layout.EspFile) = .empty;
    try files.appendSlice(arena, esp_files);
    next_copy: for (copies) |copy| {
        for (files.items) |*file| {
            if (std.mem.eql(u8, file.name, copy.name)) {
                file.size = copy.size;
                continue :next_copy;
            }
        }
        try files.append(arena, .{ .name = copy.name, .size = copy.size });
    }
    return files.items;
}

fn setHeaderVersion(arena: Allocator, headers: *std.ArrayList(layout.VmlinuzVersion), name: []const u8, ver: []const u8) Allocator.Error!void {
    for (headers.items) |*header| {
        if (std.mem.eql(u8, header.name, name)) {
            header.version = ver;
            return;
        }
    }
    try headers.append(arena, .{ .name = name, .version = ver });
}

/// Plans the copies and then the restore, as a run that reads no kernel store does.
fn planWithoutStore(arena: Allocator, input: Input) Allocator.Error!Result {
    const copies = switch (try planCopies(arena, input)) {
        .ok => |copies| copies,
        .problem => |problem| return .{ .problem = problem },
    };
    return planRestore(arena, input, copies);
}

const digest_vmlinuz: record.Digest = @splat('a');
const digest_initramfs: record.Digest = @splat('b');
const digest_other: record.Digest = @splat('c');
const digest_rebuilt: record.Digest = @splat('d');
const digest_differing: record.Digest = @splat('f');

const kernels_block_67 =
    "# BEGIN limen kernels\n/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n# END limen kernels\n";
const snapshots_block_12 =
    "# BEGIN limen snapshots\n/Linux snapshots\n//12  2026-12-01 09:00 UTC  before update\n" ++
    "    comment: snapper snapshot 12 (single), kernel 6.18.60_1\n    protocol: linux\n" ++
    "    path: boot():/limen/store/" ++ digest_vmlinuz[0..store.name_len] ++ "#" ++ digest_vmlinuz ++ "\n" ++
    "    module_path: boot():/limen/store/" ++ digest_initramfs[0..store.name_len] ++ "#" ++ digest_initramfs ++ "\n" ++
    "    cmdline: root=UUID=x rootflags=subvol=/@snapshots/12/snapshot rw rd.overlay=1\n# END limen snapshots\n";

fn confWith(comptime macro_value: []const u8) []const u8 {
    return "timeout: 3\n\n${CMDLINE}=" ++ macro_value ++ "\n\n" ++ kernels_block_67 ++ "\n" ++ snapshots_block_12 ++
        "\n/Windows\n    protocol: efi\n";
}

const conf = confWith("root=UUID=x rootflags=subvol=/@ rw");

const record_60: record.Record = .{ .kernel = "6.18.60_1", .vmlinuz = digest_vmlinuz, .initramfs = digest_initramfs };
const store_60 = [_]store.StoreFile{
    .{ .name = digest_vmlinuz[0..store.name_len], .size = 15 },
    .{ .name = digest_initramfs[0..store.name_len], .size = 120 },
};
const esp_67 = [_]layout.EspFile{
    .{ .name = "vmlinuz-6.18.67_1", .size = 16 },
    .{ .name = "initramfs-6.18.67_1.img", .size = 130 },
};
const esp_67_and_60 = esp_67 ++ [_]layout.EspFile{
    .{ .name = "vmlinuz-6.18.60_1", .size = 15 },
    .{ .name = "initramfs-6.18.60_1.img", .size = 110 },
};

const test_conf_path = "EFI/limine/limine.conf";

fn testInput() Input {
    return .{
        .num = 12,
        .conf_text = conf,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .record = record_60,
        .versions_with_modules = &.{"6.18.60_1"},
        .esp_files = &esp_67,
        .store_files = &store_60,
        .existing = .{},
        .free = 1 << 30,
        .force = false,
        .secure_boot = false,
        .limine = &.{},
        .conf_path = test_conf_path,
    };
}

test "a kernel missing from the ESP root is copied from the store" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = (try planWithoutStore(arena_state.allocator(), testInput())).ok;
    try testing.expectEqual(2, planned.copies.len);
    try testing.expectEqualStrings("vmlinuz-6.18.60_1", planned.copies[0].name);
    try testing.expectEqualSlices(u8, &digest_vmlinuz, &planned.copies[0].digest);
    try testing.expectEqual(15, planned.copies[0].size);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", planned.copies[1].name);
    try testing.expectEqualSlices(u8, &digest_initramfs, &planned.copies[1].digest);
    try testing.expectEqual(120, planned.copies[1].size);
    try testing.expectEqual(0, planned.matching.len);
}

test "a file that matches the record is not copied" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    const esp_files = esp_67 ++ [_]layout.EspFile{.{ .name = "vmlinuz-6.18.60_1", .size = 15 }};
    input.esp_files = &esp_files;
    input.existing.vmlinuz = digest_vmlinuz;
    const planned = (try planWithoutStore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(1, planned.matching.len);
    try testing.expectEqualStrings("vmlinuz-6.18.60_1", planned.matching[0]);
    try testing.expectEqual(1, planned.copies.len);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", planned.copies[0].name);
}

test "a different file is refused without force" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_vmlinuz, .initramfs = digest_other };
    const result = try planWithoutStore(arena_state.allocator(), input);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", result.problem.differs);
}

test "force replaces a different file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_vmlinuz, .initramfs = digest_other };
    input.force = true;
    const planned = (try planWithoutStore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(1, planned.copies.len);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", planned.copies[0].name);
    try testing.expectEqualSlices(u8, &digest_initramfs, &planned.copies[0].digest);
}

test "the kernels block follows the snapshot's modules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = (try planWithoutStore(arena_state.allocator(), testInput())).ok;
    try testing.expectEqual(1, planned.plan.kernels.len);
    try testing.expectEqualStrings("6.18.60_1", planned.plan.kernels[0].version);
    try testing.expectEqual(1, planned.plan.skipped.len);
    try testing.expectEqualStrings("6.18.67_1", planned.plan.skipped[0].version);
}

test "a newer kernel the snapshot has modules for becomes the default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.versions_with_modules = &.{ "6.18.60_1", "6.18.67_1" };
    const planned = (try planWithoutStore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(2, planned.plan.kernels.len);
    try testing.expectEqualStrings("6.18.67_1", planned.plan.kernels[0].version);
    try testing.expectEqualStrings("6.18.60_1", planned.plan.kernels[1].version);
    try testing.expectEqual(0, planned.plan.skipped.len);
}

test "the snapshots block and the rest of limine.conf stay" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = (try planWithoutStore(arena_state.allocator(), testInput())).ok;
    const new_conf = planned.plan.new_conf.?;
    const before = limine_conf.parse(conf, "CMDLINE").ok;
    const after = limine_conf.parse(new_conf, "CMDLINE").ok;
    try testing.expectEqualStrings(conf[0..before.kernels.start], new_conf[0..after.kernels.start]);
    try testing.expectEqualStrings(conf[before.kernels.end..], new_conf[after.kernels.end..]);
    try testing.expect(std.mem.find(u8, new_conf[after.kernels.start..after.kernels.end], "vmlinuz-6.18.60_1") != null);
    try testing.expectEqualStrings(
        conf[before.snapshots.?.start..before.snapshots.?.end],
        new_conf[after.snapshots.?.start..after.snapshots.?.end],
    );
}

test "refusals come in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var input = testInput();
    input.conf_text = confWith("root=UUID=x rw");
    input.record = null;
    try testing.expectEqual(cmdline.RootSubvolume.missing, (try planWithoutStore(arena, input)).problem.root_subvolume);
    input.conf_text = confWith("root=UUID=x rootflags=subvolid=256 rw");
    try testing.expectEqual(cmdline.RootSubvolume.by_id, (try planWithoutStore(arena, input)).problem.root_subvolume);

    input = testInput();
    input.record = null;
    try testing.expectEqual(Problem.no_record, (try planWithoutStore(arena, input)).problem);

    input = testInput();
    input.store_files = &.{};
    input.record.?.kernel = "../x";
    try testing.expectEqualStrings("../x", (try planWithoutStore(arena, input)).problem.unusable_kernel_name);
    input.record.?.kernel = "6.18.67_1";
    try testing.expectEqualStrings("6.18.67_1", (try planWithoutStore(arena, input)).problem.no_modules);
    input.record.?.kernel = "6.18.60_1";
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_other, .initramfs = digest_initramfs };
    input.free = 0;
    try testing.expectEqualStrings(digest_vmlinuz[0..store.name_len], (try planWithoutStore(arena, input)).problem.store_file_missing);
    input.store_files = &store_60;
    try testing.expectEqualStrings("vmlinuz-6.18.60_1", (try planWithoutStore(arena, input)).problem.differs);
    input.force = true;
    try testing.expectEqual(15, (try planWithoutStore(arena, input)).problem.no_space.needed);
}

test "a pkgbase record without a package fails with no_package" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.pkgbases = &.{.{ .version = "6.18.67_1", .name = "linux" }};
    const result = try planWithoutStore(arena_state.allocator(), input);
    try testing.expectEqualStrings("6.18.60_1", result.problem.no_package);
}

test "copies that fill the free space exactly fit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.free = 15 + 120;
    try testing.expect((try planWithoutStore(arena, input)) == .ok);
    input.free = 15 + 120 - 1;
    const short = (try planWithoutStore(arena, input)).problem.no_space;
    try testing.expectEqual(15 + 120, short.needed);
    try testing.expectEqual(15 + 120 - 1, short.free);
}

test "fuzz: a restore copies only the record's files and boots only kernels the snapshot has modules for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzRestore, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzRestore(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var conf_buf: [2048]u8 = undefined;
    const conf_text = fuzz_support.lines(smith, &conf_buf, &.{
        limine_conf.kernels_begin,
        limine_conf.kernels_end,
        limine_conf.snapshots_begin,
        limine_conf.snapshots_end,
        "${CMDLINE}=root=UUID=x rootflags=subvol=/@ rw",
        "${CMDLINE}=root=UUID=x rw",
        "${CMDLINE}=root=UUID=x rootflags=subvolid=256 rw",
        "${CMDLINE}=root=UUID=x rootflags=subvol=/@,subvolid=256 rw",
        "/Linux",
        "    protocol: linux",
        "    path: boot():/vmlinuz-6.18.60_1",
        comptime "    path: " ++ storePath(digest_other),
        comptime "    module_path: " ++ storePath(digest_differing),
        "    cmdline: ${CMDLINE}",
        "/Linux snapshots",
        "//12  2026-12-01 09:00 UTC  before update",
        "timeout: 3",
        "/Windows",
        "# comment",
        "",
    });

    const versions = [_][]const u8{ "6.18.60_1", "6.18.67_1", "6.12.1_1" };
    var esp_files: std.ArrayList(layout.EspFile) = .empty;
    for (versions) |ver| {
        if (!smith.value(bool)) continue;
        const names = try layout.kernelFiles(arena, ver);
        try esp_files.append(arena, .{ .name = names.vmlinuz, .size = drawSize(smith) });
        if (smith.value(bool)) try esp_files.append(arena, .{ .name = names.initramfs, .size = drawSize(smith) });
    }

    const digests = [_]record.Digest{ digest_vmlinuz, digest_initramfs, digest_other };
    const kernels = versions ++ [_][]const u8{"a/b"};
    const drawn_record: ?record.Record = if (smith.boolWeighted(1, 9)) .{
        .kernel = kernels[smith.index(kernels.len)],
        .vmlinuz = digests[smith.index(digests.len)],
        .initramfs = digests[smith.index(digests.len)],
    } else null;

    // As the reader does, a digest is there exactly when the file is in the ESP root.
    var existing: Existing = .{};
    if (drawn_record) |r| if (usableKernelName(r.kernel)) {
        const names = try layout.kernelFiles(arena, r.kernel);
        existing.vmlinuz = drawExisting(smith, esp_files.items, names.vmlinuz, r.vmlinuz);
        existing.initramfs = drawExisting(smith, esp_files.items, names.initramfs, r.initramfs);
    };

    var with_modules: std.ArrayList([]const u8) = .empty;
    for (versions) |ver| {
        if (smith.value(bool)) try with_modules.append(arena, ver);
    }

    var store_files: std.ArrayList(store.StoreFile) = .empty;
    const store_digests = digests ++ [_]record.Digest{digest_differing};
    for (&store_digests) |*digest| {
        if (smith.value(bool)) try store_files.append(arena, .{ .name = digest[0..store.name_len], .size = drawSize(smith) });
    }
    var marker: std.ArrayList(rollback_marker.Entry) = .empty;
    if (smith.value(bool)) try marker.append(arena, .{ .name = "initramfs-6.18.60_1.img", .digest = digest_differing });
    if (smith.value(bool)) try marker.append(arena, .{ .name = "vmlinuz-6.18.60_1", .digest = digest_other });

    var input: Input = .{
        .num = 12,
        .conf_text = conf_text,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .record = drawn_record,
        .versions_with_modules = with_modules.items,
        .esp_files = esp_files.items,
        .store_files = store_files.items,
        .existing = existing,
        .free = std.math.maxInt(u64),
        .force = smith.value(bool),
        .keep = smith.value(Keep),
        .marker = marker.items,
        .secure_boot = false,
        .limine = &.{},
        .conf_path = test_conf_path,
    };
    const unlimited = try planWithoutStore(arena, input);
    var needed: u64 = 0;
    if (unlimited == .ok) {
        for (unlimited.ok.copies) |copy| needed += copy.size;
    }
    const Free = enum { none, short, exact, unlimited };
    input.free = switch (smith.value(Free)) {
        .none => 0,
        .short => needed -| 1,
        .exact => needed,
        .unlimited => std.math.maxInt(u64),
    };
    const without_binaries = try planWithoutStore(arena, input);

    const Binary = enum { none, plain, enrolled, enrolled_elsewhere };
    const binary = smith.value(Binary);
    input.limine = switch (binary) {
        .none => &.{},
        .plain => &.{try testLimine(arena, .plain, test_conf_path)},
        .enrolled => &.{try testLimine(arena, .{ .enrolled = conf_text }, test_conf_path)},
        .enrolled_elsewhere => &.{try testLimine(arena, .{ .enrolled = conf_text }, "EFI/other/limine.conf")},
    };
    const result = try planWithoutStore(arena, input);
    // With the switch off, an enrolled binary that reads limine.conf refuses exactly the restores that write it.
    const writes_conf = without_binaries == .ok and without_binaries.ok.plan.new_conf != null;
    try testing.expectEqual(binary == .enrolled and writes_conf, result == .problem and result.problem == .binaries);
    if (without_binaries == .problem) {
        try testing.expect(result == .problem);
        try testing.expectEqual(std.meta.activeTag(without_binaries.problem), std.meta.activeTag(result.problem));
    }

    const parsed: ?limine_conf.Parsed = switch (limine_conf.parse(conf_text, "CMDLINE")) {
        .ok => |p| p,
        .problem => null,
    };
    const unnamed_root = if (parsed) |p| cmdline.rootSubvolume(p.macro_value) != .by_path else false;
    try testing.expectEqual(unnamed_root, result == .problem and result.problem == .root_subvolume);
    try testing.expectEqual(unlimited == .ok and needed > input.free, result == .problem and result.problem == .no_space);

    const planned = switch (result) {
        .ok => |planned| planned,
        .problem => return,
    };
    const r = input.record.?;
    const names = try layout.kernelFiles(arena, r.kernel);
    for (planned.copies) |copy| {
        try testing.expect(std.mem.findScalar(u8, copy.name, '/') == null);
        const digest, const present = if (std.mem.eql(u8, copy.name, names.vmlinuz))
            .{ r.vmlinuz, existing.vmlinuz }
        else if (std.mem.eql(u8, copy.name, names.initramfs))
            .{ r.initramfs, existing.initramfs }
        else
            return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, &digest, &copy.digest);
        if (present) |present_digest| {
            try testing.expect(input.force);
            try testing.expect(!std.mem.eql(u8, &digest, &present_digest));
            try testing.expectEqualSlices(u8, &present_digest, &copy.replaced.?);
        } else try testing.expectEqual(null, copy.replaced);
    }

    var keeps: usize = 0;
    var unlisted: usize = 0;
    for (planned.copies) |copy| {
        const replaced = copy.replaced orelse continue;
        const listed = rollback_marker.lists(input.marker, &replaced);
        const keeps_it = switch (input.keep) {
            .none => false,
            .replaced => true,
            .listed => listed,
        };
        if (!keeps_it) continue;
        const kept = planned.keeps[keeps];
        keeps += 1;
        try testing.expectEqualStrings(copy.name, kept.name);
        try testing.expectEqualSlices(u8, &replaced, &kept.digest);
        if (storeFileSize(input.store_files, replaced[0..store.name_len]) != null) try testing.expect(kept.in_store);
        if (!listed) unlisted += 1;
    }
    try testing.expectEqual(keeps, planned.keeps.len);
    if (planned.marker) |written| {
        try testing.expectEqual(input.marker.len + unlisted, written.len);
    } else try testing.expectEqual(0, unlisted);

    var boots_record_kernel = false;
    for (planned.plan.kernels) |kernel| {
        try testing.expect(layout.hasModules(input.versions_with_modules, kernel.version));
        if (std.mem.eql(u8, kernel.version, r.kernel)) boots_record_kernel = true;
    }
    try testing.expect(boots_record_kernel);

    if (planned.plan.new_conf) |new_conf| {
        const before = parsed.?;
        const after = switch (limine_conf.parse(new_conf, "CMDLINE")) {
            .ok => |p| p,
            .problem => return error.TestUnexpectedResult,
        };
        try testing.expectEqualStrings(conf_text[0..before.kernels.start], new_conf[0..after.kernels.start]);
        try testing.expectEqualStrings(conf_text[before.kernels.end..], new_conf[after.kernels.end..]);
    }

    // With secure_boot, the store copies of the installed kernels are read for the ESP root after the copies, as
    // `state.readKernelStore` reads them: a copied file carries the copy's digest, any other file its own.
    input.secure_boot = true;
    var copies = (try planCopies(arena, input)).ok;
    const discovery = try layout.discover(arena, copies.kernels.discoveryInput());
    var files: std.ArrayList(plan_mod.NamedDigest) = .empty;
    for (discovery.kernels) |kernel| {
        try files.append(arena, drawKernelDigest(smith, kernel.vmlinuz, copies.copies, &store_digests));
        if (kernel.initramfs) |initramfs_file| try files.append(arena, drawKernelDigest(smith, initramfs_file, copies.copies, &store_digests));
    }
    var referenced: std.ArrayList([]const u8) = .empty;
    try referenced.appendSlice(arena, &.{ r.vmlinuz[0..store.name_len], r.initramfs[0..store.name_len] });
    try referenced.appendSlice(arena, try rollback_marker.storeNames(arena, input.marker));
    const records_read = smith.value(bool);
    var copied: u64 = 0;
    for (copies.copies) |copy| copied += copy.size;
    const free = drawSize(smith);
    copies.kernels.kernel_store = .{
        .files = files.items,
        .store = input.store_files,
        .referenced = if (records_read) referenced.items else null,
        .free = free,
        .reserve = copied,
    };
    const stored = switch (try planRestore(arena, input, copies)) {
        .ok => |stored| stored,
        .problem => |problem| {
            // Check 7 counts the new store copies with the restored files, and keeps no reserve.
            try testing.expect(problem == .no_space and problem.no_space.free == free and problem.no_space.needed > free);
            return testing.expect(problem.no_space.needed > copied);
        },
    };
    var store_bytes: u64 = 0;
    for (stored.plan.store_copies) |copy| {
        for (files.items) |file| {
            if (std.mem.eql(u8, file.name, copy.source)) {
                store_bytes += file.size;
                break;
            }
        }
    }
    try testing.expect(store_bytes == 0 or copied + store_bytes <= free);
    // The kernels block boots the restored files from the store, and no old copy goes that the final text, a record or
    // the marker the run writes names.
    const named = try kernels_block.storeNames(arena, stored.plan.new_conf orelse input.conf_text);
    for (copies.copies) |*copy| try testing.expect(containsName(named, copy.digest[0..store.name_len]));
    const written_marker = try rollback_marker.storeNames(arena, stored.marker orelse &.{});
    for (stored.plan.kernel_store_deletes) |name| {
        try testing.expect(records_read);
        try testing.expect(!containsName(named, name));
        try testing.expect(!containsName(referenced.items, name));
        try testing.expect(!containsName(written_marker, name));
    }
}

fn drawKernelDigest(smith: *testing.Smith, file: layout.EspFile, copies: []const Copy, digests: []const record.Digest) plan_mod.NamedDigest {
    for (copies) |copy| {
        if (std.mem.eql(u8, copy.name, file.name)) return .{ .name = file.name, .digest = copy.digest, .size = copy.size };
    }
    return .{ .name = file.name, .digest = digests[smith.index(digests.len)], .size = file.size };
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

fn drawSize(smith: *testing.Smith) u64 {
    return smith.valueRangeAtMost(u64, 0, 1 << 32);
}

fn drawExisting(smith: *testing.Smith, esp_files: []const layout.EspFile, name: []const u8, digest: record.Digest) ?record.Digest {
    for (esp_files) |file| {
        if (std.mem.eql(u8, file.name, name)) return if (smith.value(bool)) digest else digest_differing;
    }
    return null;
}

test "a file the restore replaces is marked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = null, .initramfs = digest_other };
    input.force = true;
    const planned = (try planWithoutStore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(2, planned.copies.len);
    try testing.expectEqual(null, planned.copies[0].replaced);
    try testing.expectEqualSlices(u8, &digest_other, &planned.copies[1].replaced.?);
    try testing.expectEqual(0, planned.keeps.len);
    try testing.expectEqual(null, planned.marker);
}

test "keep replaced lists every replaced file, in_store when the store has its digest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_other, .initramfs = digest_rebuilt };
    input.force = true;
    input.keep = .replaced;
    const store_files = store_60 ++ [_]store.StoreFile{.{ .name = digest_other[0..store.name_len], .size = 15 }};
    input.store_files = &store_files;
    const planned = (try planWithoutStore(arena, input)).ok;
    try testing.expectEqual(2, planned.keeps.len);
    try testing.expectEqualStrings("vmlinuz-6.18.60_1", planned.keeps[0].name);
    try testing.expectEqualSlices(u8, &digest_other, &planned.keeps[0].digest);
    try testing.expectEqual(15, planned.keeps[0].size);
    try testing.expect(planned.keeps[0].in_store);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", planned.keeps[1].name);
    try testing.expectEqualSlices(u8, &digest_rebuilt, &planned.keeps[1].digest);
    try testing.expectEqual(110, planned.keeps[1].size);
    try testing.expect(!planned.keeps[1].in_store);
    const marker = planned.marker.?;
    try testing.expectEqual(2, marker.len);
    try testing.expectEqualStrings("vmlinuz-6.18.60_1", marker[0].name);
    try testing.expectEqualSlices(u8, &digest_other, &marker[0].digest);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", marker[1].name);
    try testing.expectEqualSlices(u8, &digest_rebuilt, &marker[1].digest);

    input.keep = .none;
    const not_kept = (try planWithoutStore(arena, input)).ok;
    try testing.expectEqual(0, not_kept.keeps.len);
    try testing.expectEqual(null, not_kept.marker);
}

test "keep listed keeps only files whose digest the marker lists" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_other, .initramfs = digest_rebuilt };
    input.force = true;
    input.keep = .listed;
    input.marker = &.{.{ .name = "initramfs-6.18.60_1.img", .digest = digest_rebuilt }};
    const planned = (try planWithoutStore(arena, input)).ok;
    try testing.expectEqual(2, planned.copies.len);
    try testing.expectEqual(1, planned.keeps.len);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", planned.keeps[0].name);
    try testing.expectEqualSlices(u8, &digest_rebuilt, &planned.keeps[0].digest);
    try testing.expect(!planned.keeps[0].in_store);
    try testing.expectEqual(null, planned.marker);

    input.marker = &.{};
    const unlisted = (try planWithoutStore(arena, input)).ok;
    try testing.expectEqual(0, unlisted.keeps.len);
    try testing.expectEqual(null, unlisted.marker);
}

test "kernels are planned for the modules given" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input: KernelsInput = .{
        .conf_text = conf,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .esp_files = &esp_67,
        .versions_with_modules = &.{"6.18.60_1"},
        .secure_boot = false,
        .limine = &.{},
        .conf_path = test_conf_path,
    };
    try testing.expectEqual(PlannedKernels.no_kernels, try planKernels(arena, input));
    input.versions_with_modules = &.{ "6.18.60_1", "6.18.67_1" };
    const kernels = (try planKernels(arena, input)).ok;
    try testing.expectEqualStrings("6.18.67_1", kernels.plan.kernels[0].version);
}

fn testLimine(arena: Allocator, slot: test_support.TestSlot, reads: []const u8) Allocator.Error!plan_mod.LimineBinary {
    const bytes = try test_support.peImageWith(arena, 0x8664, "v1", .{ .limine = true, .slot = slot });
    return .{
        .path = "EFI/limine/BOOTX64.EFI",
        .bytes = bytes,
        .machine = 0x8664,
        .slot = efi_binary.readSlot(bytes),
        .signed = false,
        .reads = reads,
    };
}

test "an enrolled binary refuses a restore that rewrites the kernels block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.limine = &.{try testLimine(arena, .{ .enrolled = conf }, test_conf_path)};
    try testing.expectEqualStrings("EFI/limine/BOOTX64.EFI", (try planWithoutStore(arena, input)).problem.binaries.enrolled);
}

test "an enrolled binary lets a restore through that leaves limine.conf as it is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.versions_with_modules = &.{ "6.18.60_1", "6.18.67_1" };
    input.conf_text = (try planWithoutStore(arena, input)).ok.plan.new_conf.?;
    input.limine = &.{try testLimine(arena, .{ .enrolled = input.conf_text }, test_conf_path)};
    const planned = (try planWithoutStore(arena, input)).ok;
    try testing.expectEqual(null, planned.plan.new_conf);
    try testing.expectEqual(2, planned.copies.len);
}

fn storePath(comptime digest: record.Digest) []const u8 {
    return "boot():/limen/store/" ++ digest[0..store.name_len] ++ "#" ++ digest;
}

fn namedDigest(name: []const u8, digest: record.Digest, size: u64) plan_mod.NamedDigest {
    return .{ .name = name, .digest = digest, .size = size };
}

const record_60_names = [_][]const u8{ digest_vmlinuz[0..store.name_len], digest_initramfs[0..store.name_len] };

test "with secure_boot the kernels block boots the restored files' store copies and copies the others within the free space" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.secure_boot = true;
    input.versions_with_modules = &.{ "6.18.60_1", "6.18.67_1" };
    var copies = (try planCopies(arena, input)).ok;
    // As the reader gives them: the copies carry the record's digests, the files left as they are their own.
    const files = [_]plan_mod.NamedDigest{
        namedDigest("vmlinuz-6.18.67_1", digest_other, 16),
        namedDigest("initramfs-6.18.67_1.img", digest_rebuilt, 130),
        namedDigest("vmlinuz-6.18.60_1", digest_vmlinuz, 15),
        namedDigest("initramfs-6.18.60_1.img", digest_initramfs, 120),
    };
    // The reserve does not apply, the restored files take their bytes first.
    const restored = 15 + 120;
    const new_copies = 16 + 130;
    copies.kernels.kernel_store = .{ .files = &files, .store = &store_60, .referenced = &record_60_names, .free = restored + new_copies, .reserve = restored };
    const planned = (try planRestore(arena, input, copies)).ok;
    const new_conf = planned.plan.new_conf.?;
    for ([_][]const u8{ storePath(digest_vmlinuz), storePath(digest_initramfs), storePath(digest_other), storePath(digest_rebuilt) }) |path| {
        try testing.expect(std.mem.find(u8, new_conf, path) != null);
    }
    try testing.expectEqual(2, planned.plan.store_copies.len);
    try testing.expectEqualStrings("vmlinuz-6.18.67_1", planned.plan.store_copies[0].source);
    try testing.expectEqualStrings("initramfs-6.18.67_1.img", planned.plan.store_copies[1].source);

    copies.kernels.kernel_store.?.free = restored + new_copies - 1;
    const short = (try planRestore(arena, input, copies)).problem.no_space;
    try testing.expectEqual(restored + new_copies, short.needed);
    try testing.expectEqual(restored + new_copies - 1, short.free);
}

test "the store copies of the files a rollback keeps stay for rollback --undo" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.conf_text = comptime "timeout: 3\n\n${CMDLINE}=root=UUID=x rootflags=subvol=/@ rw\n\n# BEGIN limen kernels\n/Linux\n" ++
        "    comment: kernel 6.18.60_1\n    protocol: linux\n    path: " ++ storePath(digest_other) ++ "\n" ++
        "    module_path: " ++ storePath(digest_rebuilt) ++ "\n    cmdline: ${CMDLINE}\n# END limen kernels\n";
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_other, .initramfs = digest_rebuilt };
    input.force = true;
    input.keep = .replaced;
    input.secure_boot = true;
    const store_files = store_60 ++ [_]store.StoreFile{
        .{ .name = digest_other[0..store.name_len], .size = 15 },
        .{ .name = digest_rebuilt[0..store.name_len], .size = 110 },
    };
    input.store_files = &store_files;
    var copies = (try planCopies(arena, input)).ok;
    const files = [_]plan_mod.NamedDigest{
        namedDigest("vmlinuz-6.18.60_1", digest_vmlinuz, 15),
        namedDigest("initramfs-6.18.60_1.img", digest_initramfs, 120),
    };
    copies.kernels.kernel_store = .{ .files = &files, .store = &store_files, .referenced = &record_60_names, .free = 1 << 30, .reserve = 0 };
    const kept = (try planRestore(arena, input, copies)).ok;
    try testing.expectEqual(2, kept.marker.?.len);
    try testing.expectEqual(0, kept.plan.kernel_store_deletes.len);

    input.keep = .none;
    const unkept = (try planRestore(arena, input, copies)).ok;
    try testing.expectEqual(null, unkept.marker);
    try testing.expectEqual(2, unkept.plan.kernel_store_deletes.len);
}

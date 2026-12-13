const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const cmdline = @import("cmdline.zig");
const fuzz_support = @import("fuzz_support.zig");
const layout = @import("layout.zig");
const limine_conf = @import("limine_conf.zig");
const plan_mod = @import("plan.zig");
const record = @import("record.zig");
const store = @import("store.zig");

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
};

/// `name` is the file's name in the ESP root; the source is the store file `digest[0..store.name_len]`.
pub const Copy = struct {
    name: []const u8,
    digest: record.Digest,
    size: u64,
    /// The ESP root holds a file of this name whose digest differs.
    replaces: bool,
};

pub const Restore = struct {
    /// vmlinuz first, then the initramfs.
    copies: []const Copy,
    /// ESP root names that already hold the record's file.
    matching: []const []const u8,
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
};

pub const Kernels = struct { sync_input: plan_mod.SyncInput, plan: plan_mod.Plan };

/// Only for a conf that `rootOfConf` accepted. Null when no kernel has modules.
pub fn planKernels(arena: Allocator, input: KernelsInput) Allocator.Error!?Kernels {
    const sync_input: plan_mod.SyncInput = .{
        .conf_text = input.conf_text,
        .macro_name = input.macro_name,
        .title = input.title,
        .discovery = try layout.discover(arena, .{
            .esp_files = input.esp_files,
            .versions_with_modules = input.versions_with_modules,
            .pkgbases = input.pkgbases,
            .vmlinuz_versions = input.vmlinuz_versions,
        }),
        .efi = &.{},
        // The restore runs in a snapshot boot too, and it leaves the snapshots block, the records and the store as
        // they are.
        .booted = .normal,
        .snapshots = .copy,
    };
    const planned = switch (try plan_mod.planSync(arena, sync_input)) {
        .ok => |planned| planned,
        .problem => |problem| switch (problem) {
            .no_kernels => return null,
            .conf, .snapshot_boot, .replaced_root, .capture_refused => unreachable,
        },
    };
    return .{ .sync_input = sync_input, .plan = planned };
}

pub fn planRestore(arena: Allocator, input: Input) Allocator.Error!Result {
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
        try copies.append(arena, .{ .name = file.name, .digest = file.digest, .size = size, .replaces = file.existing != null });
    }

    var needed: u64 = 0;
    for (copies.items) |copy| needed += copy.size;
    if (needed > input.free) return .{ .problem = .{ .no_space = .{ .needed = needed, .free = input.free } } };

    const after = try filesAfterCopies(arena, input, copies.items, names.vmlinuz, stored.kernel);
    const kernels = try planKernels(arena, .{
        .conf_text = input.conf_text,
        .macro_name = input.macro_name,
        .title = input.title,
        .esp_files = after.esp_files,
        .versions_with_modules = input.versions_with_modules,
        .pkgbases = input.pkgbases,
        .vmlinuz_versions = after.vmlinuz_versions,
    }) orelse return .{ .problem = .no_kernels };
    return .{ .ok = .{
        .copies = copies.items,
        .matching = matching.items,
        .sync_input = kernels.sync_input,
        .plan = kernels.plan,
        .macro_value = macro_value,
    } };
}

fn storeFileSize(files: []const store.StoreFile, name: []const u8) ?u64 {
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
    var files: std.ArrayList(layout.EspFile) = .empty;
    try files.appendSlice(arena, input.esp_files);
    var headers: std.ArrayList(layout.VmlinuzVersion) = .empty;
    try headers.appendSlice(arena, input.vmlinuz_versions);
    next_copy: for (copies) |copy| {
        if (input.pkgbases.len > 0 and std.mem.eql(u8, copy.name, vmlinuz_name)) try setHeaderVersion(arena, &headers, copy.name, kernel);
        for (files.items) |*file| {
            if (std.mem.eql(u8, file.name, copy.name)) {
                file.size = copy.size;
                continue :next_copy;
            }
        }
        try files.append(arena, .{ .name = copy.name, .size = copy.size });
    }
    return .{ .esp_files = files.items, .vmlinuz_versions = headers.items };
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

const digest_vmlinuz: record.Digest = @splat('a');
const digest_initramfs: record.Digest = @splat('b');
const digest_other: record.Digest = @splat('c');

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
    };
}

test "a kernel missing from the ESP root is copied from the store" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = (try planRestore(arena_state.allocator(), testInput())).ok;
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
    const planned = (try planRestore(arena_state.allocator(), input)).ok;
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
    const result = try planRestore(arena_state.allocator(), input);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", result.problem.differs);
}

test "force replaces a different file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_vmlinuz, .initramfs = digest_other };
    input.force = true;
    const planned = (try planRestore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(1, planned.copies.len);
    try testing.expectEqualStrings("initramfs-6.18.60_1.img", planned.copies[0].name);
    try testing.expectEqualSlices(u8, &digest_initramfs, &planned.copies[0].digest);
}

test "the kernels block follows the snapshot's modules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = (try planRestore(arena_state.allocator(), testInput())).ok;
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
    const planned = (try planRestore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(2, planned.plan.kernels.len);
    try testing.expectEqualStrings("6.18.67_1", planned.plan.kernels[0].version);
    try testing.expectEqualStrings("6.18.60_1", planned.plan.kernels[1].version);
    try testing.expectEqual(0, planned.plan.skipped.len);
}

test "the snapshots block and the rest of limine.conf stay" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = (try planRestore(arena_state.allocator(), testInput())).ok;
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
    try testing.expectEqual(cmdline.RootSubvolume.missing, (try planRestore(arena, input)).problem.root_subvolume);
    input.conf_text = confWith("root=UUID=x rootflags=subvolid=256 rw");
    try testing.expectEqual(cmdline.RootSubvolume.by_id, (try planRestore(arena, input)).problem.root_subvolume);

    input = testInput();
    input.record = null;
    try testing.expectEqual(Problem.no_record, (try planRestore(arena, input)).problem);

    input = testInput();
    input.store_files = &.{};
    input.record.?.kernel = "../x";
    try testing.expectEqualStrings("../x", (try planRestore(arena, input)).problem.unusable_kernel_name);
    input.record.?.kernel = "6.18.67_1";
    try testing.expectEqualStrings("6.18.67_1", (try planRestore(arena, input)).problem.no_modules);
    input.record.?.kernel = "6.18.60_1";
    input.esp_files = &esp_67_and_60;
    input.existing = .{ .vmlinuz = digest_other, .initramfs = digest_initramfs };
    input.free = 0;
    try testing.expectEqualStrings(digest_vmlinuz[0..store.name_len], (try planRestore(arena, input)).problem.store_file_missing);
    input.store_files = &store_60;
    try testing.expectEqualStrings("vmlinuz-6.18.60_1", (try planRestore(arena, input)).problem.differs);
    input.force = true;
    try testing.expectEqual(15, (try planRestore(arena, input)).problem.no_space.needed);
}

test "a pkgbase record without a package fails with no_package" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = testInput();
    input.pkgbases = &.{.{ .version = "6.18.67_1", .name = "linux" }};
    const result = try planRestore(arena_state.allocator(), input);
    try testing.expectEqualStrings("6.18.60_1", result.problem.no_package);
}

test "copies that fill the free space exactly fit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput();
    input.free = 15 + 120;
    try testing.expect((try planRestore(arena, input)) == .ok);
    input.free = 15 + 120 - 1;
    const short = (try planRestore(arena, input)).problem.no_space;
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
    for (&digests) |*digest| {
        if (smith.value(bool)) try store_files.append(arena, .{ .name = digest[0..store.name_len], .size = drawSize(smith) });
    }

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
    };
    const unlimited = try planRestore(arena, input);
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
    const result = try planRestore(arena, input);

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
        }
    }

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
}

fn drawSize(smith: *testing.Smith) u64 {
    return smith.valueRangeAtMost(u64, 0, 1 << 32);
}

fn drawExisting(smith: *testing.Smith, esp_files: []const layout.EspFile, name: []const u8, digest: record.Digest) ?record.Digest {
    for (esp_files) |file| {
        if (std.mem.eql(u8, file.name, name)) return if (smith.value(bool)) digest else @as(record.Digest, @splat('f'));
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
    const planned = (try planRestore(arena_state.allocator(), input)).ok;
    try testing.expectEqual(2, planned.copies.len);
    try testing.expect(!planned.copies[0].replaces);
    try testing.expect(planned.copies[1].replaces);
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
    };
    try testing.expectEqual(null, try planKernels(arena, input));
    input.versions_with_modules = &.{ "6.18.60_1", "6.18.67_1" };
    const kernels = (try planKernels(arena, input)).?;
    try testing.expectEqualStrings("6.18.67_1", kernels.plan.kernels[0].version);
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const efi_binary = @import("efi_binary.zig");
const enroll = @import("enroll.zig");
const layout = @import("layout.zig");
const limine_conf = @import("limine_conf.zig");
const kernels_block = @import("kernels.zig");
const record = @import("record.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");
const fuzz_support = @import("fuzz_support.zig");

/// `path` is relative to the ESP, and `source` is the display path of the file `package_bytes` was read from.
pub const EfiBinary = struct { path: []const u8, source: []const u8, package_bytes: []const u8, differs: bool, signed: bool = false, enrolled: bool = false };

/// A Limine binary on the ESP, with the limine.conf it reads, whether or not a packaged binary exists for it.
pub const LimineBinary = struct { path: []const u8, bytes: []const u8, machine: u16, slot: efi_binary.Slot, signed: bool, reads: ?[]const u8 };

/// A file or directory that could not be read while looking for EFI binaries, by its display path.
pub const Unreadable = struct { path: []const u8, kind: enum { file, directory }, err: anyerror };

/// An `efi_dir` that no EFI binary could come from, by its display path.
pub const EfiDirProblem = struct { dir: []const u8, kind: enum { missing, no_limine } };

/// What becomes of the snapshots block: `copy` leaves it, the records and the store as they are (support inactive,
/// or no snapshots pair), `empty` renders it empty (`snapshots = off`), `active` plans it.
pub const Snapshots = union(enum) { copy, empty, active: snapshots.Input };

pub const SyncInput = struct {
    conf_text: []const u8,
    macro_name: []const u8,
    title: []const u8,
    discovery: layout.Discovery,
    efi: []const EfiBinary,
    efi_dir_problem: ?EfiDirProblem = null,
    efi_unreadable: []const Unreadable = &.{},
    booted: snapshots.Booted = .normal,
    snapshots: Snapshots = .copy,
    /// Leftovers of an interrupted run, relative to the ESP; deleted only when the snapshots block is planned.
    temporary_files: []const []const u8 = &.{},
    /// Names in the ESP root of files that no entry names, which the run deletes.
    esp_deletes: []const []const u8 = &.{},
    /// Deletes the rollback marker, for rollback --finish.
    delete_marker: bool = false,
    secure_boot: bool = false,
    limine: []const LimineBinary = &.{},
    /// limine.conf's path relative to the ESP.
    conf_path: []const u8 = "",
    /// Set when `secure_boot` is on or the current kernels block names store files.
    kernel_store: ?KernelStore = null,
    /// Keeps the current kernels block when the store copies the new one names find no room, for a change that must
    /// happen anyway, such as the removal of a stale record.
    keep_kernels_block_without_room: bool = false,
};

/// A file in the ESP root, by its name there, with its digest.
pub const NamedDigest = struct { name: []const u8, digest: record.Digest, size: u64 };

/// What the store copies of the installed kernels are planned from.
pub const KernelStore = struct {
    /// The vmlinuz and initramfs of every kernel of the discovery. Empty with `secure_boot` off.
    files: []const NamedDigest,
    store: []const store.StoreFile,
    /// The store names that a record on the ESP or the rollback marker uses, which keep the old copies when no
    /// snapshots block is planned. Null when they cannot be read, which keeps every copy.
    referenced: ?[]const []const u8,
    free: u64,
    /// What the new copies must leave of `free`: the reserve for a sync, and for a restore, to which the reserve does
    /// not apply, the bytes of the files it copies into the ESP root first.
    reserve: u64,
    /// The store files that verify found damaged, which are copied again like missing ones.
    damaged: []const []const u8 = &.{},
};

/// `source` is the file's name in the ESP root.
pub const StoreCopy = struct { source: []const u8, digest: record.Digest };

pub const SnapshotEntries = struct {
    kept: []const store.Stored,
    unrendered: []const u32,
    rendered: usize,
    freed_bytes: u64,
};

pub const Plan = struct {
    efi_updates: []const EfiBinary,
    current_conf: []const u8,
    new_conf: ?[]const u8,
    /// limine.conf without the dropped, the new and the restored snapshot entries, written before the store copies when
    /// the run adds store files while others are deleted.
    interim_conf: ?[]const u8 = null,
    kernels: []const layout.Kernel,
    skipped: []const layout.Kernel,
    /// The installed kernels' copies, the captures' and the restores, each store name once.
    store_copies: []const StoreCopy = &.{},
    restores: []const snapshots.NewFile = &.{},
    /// Damaged store files deleted in the first phase, before their restores are copied.
    store_replaces: []const []const u8 = &.{},
    record_writes: []const store.Stored = &.{},
    record_deletes: []const u32 = &.{},
    store_deletes: []const []const u8 = &.{},
    temporary_deletes: []const []const u8 = &.{},
    /// Names in the ESP root.
    esp_deletes: []const []const u8 = &.{},
    drops: []const snapshots.Drop = &.{},
    /// Set when the snapshots block was planned.
    snapshot_entries: ?SnapshotEntries = null,
    /// Deletes the rollback marker after everything else.
    delete_marker: bool = false,
    binaries: enroll.Planned = .{},
    /// The current kernels block's store copies that nothing names after the run, deleted after the final limine.conf.
    kernel_store_deletes: []const []const u8 = &.{},
};

pub const CaptureRefused = @FieldType(snapshots.Outcome, "capture_refused");
pub const KernelCopiesRefused = @FieldType(snapshots.Outcome, "kernel_copies_refused");
pub const Problem = union(enum) {
    conf: limine_conf.Problem,
    no_kernels,
    snapshot_boot: ?u32,
    replaced_root: []const u8,
    capture_refused: CaptureRefused,
    binaries: enroll.Refusal,
    kernel_copies_refused: KernelCopiesRefused,
};
pub const Result = union(enum) { ok: Plan, problem: Problem };

pub fn planSync(arena: Allocator, input: SyncInput) Allocator.Error!Result {
    switch (input.booted) {
        .normal => {},
        .snapshot => |num| return .{ .problem = .{ .snapshot_boot = num } },
        .replaced_root => |path| return .{ .problem = .{ .replaced_root = path } },
    }
    const parsed = switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => |parsed| parsed,
        .problem => |problem| return .{ .problem = .{ .conf = problem } },
    };
    if (input.discovery.kernels.len == 0) return .{ .problem = .no_kernels };

    const kernel_copies = try planKernelCopies(arena, input, input.conf_text[parsed.kernels.start..parsed.kernels.end]);
    const result = try planBlocks(arena, input, parsed, kernel_copies);
    if (input.keep_kernels_block_without_room and result == .problem and result.problem == .kernel_copies_refused) {
        return planBlocks(arena, input, parsed, .{ .keep_block = true, .current = kernel_copies.current, .rendered = kernel_copies.current });
    }
    return result;
}

fn planBlocks(arena: Allocator, input: SyncInput, parsed: limine_conf.Parsed, kernel_copies: KernelCopies) Allocator.Error!Result {
    const kernel_entries: ?[]const u8 = if (kernel_copies.keep_block) null else rendered: {
        var entries: std.Io.Writer.Allocating = .init(arena);
        const title = try limine_conf.sanitizeLine(arena, input.title);
        kernels_block.renderEntries(&entries.writer, title, input.macro_name, input.discovery.kernels, kernel_copies.digests) catch
            return error.OutOfMemory;
        break :rendered entries.written();
    };

    var plan: Plan = .{
        .efi_updates = &.{},
        .current_conf = input.conf_text,
        .new_conf = null,
        .kernels = input.discovery.kernels,
        .skipped = input.discovery.skipped,
        .esp_deletes = input.esp_deletes,
        .delete_marker = input.delete_marker,
    };

    var snapshot_entries: ?[]const u8 = null;
    // With an active snapshots block, the store names of the records the run keeps and of the rollback marker.
    var staying: ?[]const []const u8 = null;
    if (parsed.snapshots != null) switch (input.snapshots) {
        .copy => {},
        .empty => snapshot_entries = "",
        .active => |active| {
            var snapshot_input = active;
            snapshot_input.kernel_names = try std.mem.concat(arena, []const u8, &.{ kernel_copies.rendered, kernel_copies.current });
            snapshot_input.kernel_new = kernel_copies.new_files;
            // A damaged file that the kernels block gets again is copied over in place, while the records that share it
            // keep their entries. A restore would delete it first, and the kernels block would name a missing file
            // until the copy lands.
            snapshot_input.damaged = try withoutNewFiles(arena, active.damaged, kernel_copies.new_files);
            const planned = switch (try snapshots.plan(arena, snapshot_input)) {
                .ok => |planned| planned,
                .capture_refused => |refused| return .{ .problem = .{ .capture_refused = refused } },
                .kernel_copies_refused => |refused| return .{ .problem = .{ .kernel_copies_refused = refused } },
            };
            snapshot_entries = planned.entries;
            staying = try recordAndMarkerNames(arena, planned.kept, snapshot_input.marker_digests);
            if (planned.interim_entries) |interim| {
                // The new kernel copies land in the second phase, so until then limine.conf keeps naming the current
                // ones, which every phase keeps.
                plan.interim_conf = try replaceBlocks(arena, input.conf_text, parsed, if (kernel_copies.new_files.len > 0) null else kernel_entries, interim);
            }
            plan.store_copies = try storeCopies(arena, kernel_copies.new_files, snapshot_input.captures, planned.restores);
            plan.restores = planned.restores;
            plan.store_replaces = planned.replace_store;
            plan.record_writes = try recordWrites(arena, snapshot_input);
            plan.record_deletes = try recordDeletes(arena, snapshot_input, planned.drops, planned.interim_entries != null);
            plan.store_deletes = planned.delete_store;
            plan.temporary_deletes = input.temporary_files;
            plan.drops = try withEntryFlags(arena, planned.drops, input.conf_text[parsed.snapshots.?.start..parsed.snapshots.?.end]);
            plan.snapshot_entries = .{
                .kept = planned.kept,
                .unrendered = planned.unrendered,
                .rendered = planned.kept.len - planned.unrendered.len,
                .freed_bytes = planned.freed_bytes,
            };
        },
    };
    if (input.kernel_store) |kernel_store| if (staying == null) {
        const needed = kernel_store.reserve + kernel_copies.new_bytes;
        if (kernel_copies.new_bytes > 0 and kernel_store.free < needed) {
            return .{ .problem = .{ .kernel_copies_refused = .{ .missing = needed - kernel_store.free } } };
        }
        plan.store_copies = try storeCopies(arena, kernel_copies.new_files, &.{}, &.{});
    };

    const text = try replaceBlocks(arena, input.conf_text, parsed, kernel_entries, snapshot_entries);
    plan.new_conf = if (std.mem.eql(u8, text, input.conf_text)) null else text;
    if (input.kernel_store) |kernel_store| {
        // Without a planned snapshots block no record drops, so every record on the ESP stays.
        plan.kernel_store_deletes = try oldKernelCopies(arena, kernel_copies.current, kernel_store.store, text, staying orelse kernel_store.referenced);
    }

    var efi_updates: std.ArrayList(EfiBinary) = .empty;
    for (input.efi) |binary| {
        if (binary.differs) try efi_updates.append(arena, binary);
    }
    plan.binaries = switch (try enroll.plan(arena, .{
        .secure_boot = input.secure_boot,
        .limine = input.limine,
        .updates = efi_updates.items,
        .conf_path = input.conf_path,
        .current_conf = input.conf_text,
        .interim_conf = plan.interim_conf,
        .final_conf = plan.new_conf,
    })) {
        .ok => |planned| planned,
        .refused => |refusal| return .{ .problem = .{ .binaries = refusal } },
    };
    plan.efi_updates = plan.binaries.efi_updates;
    return .{ .ok = plan };
}

const KernelCopies = struct {
    /// Leaves the current kernels block as it is.
    keep_block: bool = false,
    /// Set when the kernels block boots store copies, one per kernel of the discovery.
    digests: ?[]const kernels_block.KernelDigests = null,
    /// The store names the current kernels block names.
    current: []const []const u8 = &.{},
    /// The store names the new kernels block names.
    rendered: []const []const u8 = &.{},
    /// The copies of the new kernels block that the store lacks.
    new_files: []const snapshots.NewFile = &.{},
    new_bytes: u64 = 0,
};

fn planKernelCopies(arena: Allocator, input: SyncInput, current_block: []const u8) Allocator.Error!KernelCopies {
    const kernel_store = input.kernel_store orelse return .{};
    var copies: KernelCopies = .{ .current = try kernels_block.storeNames(arena, current_block) };
    if (!input.secure_boot) return copies;

    const digests = try arena.alloc(kernels_block.KernelDigests, input.discovery.kernels.len);
    var rendered: std.ArrayList([]const u8) = .empty;
    var new_files: std.ArrayList(snapshots.NewFile) = .empty;
    for (input.discovery.kernels, digests) |installed, *kernel_digests| {
        const vmlinuz = findNamed(kernel_store.files, installed.vmlinuz.name);
        try addKernelFile(arena, kernel_store, vmlinuz, &rendered, &new_files, &copies.new_bytes);
        kernel_digests.* = .{ .vmlinuz = vmlinuz.digest, .initramfs = null };
        if (installed.initramfs) |initramfs_file| {
            const initramfs = findNamed(kernel_store.files, initramfs_file.name);
            try addKernelFile(arena, kernel_store, initramfs, &rendered, &new_files, &copies.new_bytes);
            kernel_digests.initramfs = initramfs.digest;
        }
    }
    copies.digests = digests;
    copies.rendered = rendered.items;
    copies.new_files = new_files.items;
    return copies;
}

fn findNamed(files: []const NamedDigest, name: []const u8) *const NamedDigest {
    for (files) |*file| {
        if (std.mem.eql(u8, file.name, name)) return file;
    }
    unreachable;
}

fn addKernelFile(
    arena: Allocator,
    kernel_store: KernelStore,
    file: *const NamedDigest,
    rendered: *std.ArrayList([]const u8),
    new_files: *std.ArrayList(snapshots.NewFile),
    new_bytes: *u64,
) Allocator.Error!void {
    const name = file.digest[0..store.name_len];
    if (contains(rendered.items, name)) return;
    try rendered.append(arena, name);
    if (store.hasFile(kernel_store.store, name, file.size) and !contains(kernel_store.damaged, name)) return;
    try new_files.append(arena, .{ .digest = file.digest, .size = file.size, .source = file.name });
    new_bytes.* += file.size;
}

fn withoutNewFiles(arena: Allocator, names: []const []const u8, new_files: []const snapshots.NewFile) Allocator.Error![]const []const u8 {
    var left: std.ArrayList([]const u8) = .empty;
    next_name: for (names) |name| {
        for (new_files) |file| {
            if (std.mem.eql(u8, file.digest[0..store.name_len], name)) continue :next_name;
        }
        try left.append(arena, name);
    }
    return left.items;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

/// The store files of `current`, the current kernels block's names, that go after the final limine.conf: those that
/// neither the final text nor `staying` names. Null `staying`, when the records cannot be read, keeps every one.
fn oldKernelCopies(
    arena: Allocator,
    current: []const []const u8,
    store_files: []const store.StoreFile,
    final_text: []const u8,
    staying: ?[]const []const u8,
) Allocator.Error![]const []const u8 {
    const kept = staying orelse return &.{};
    const named = try kernels_block.storeNames(arena, final_text);
    var deletes: std.ArrayList([]const u8) = .empty;
    for (current) |name| {
        if (contains(named, name) or contains(kept, name) or !inStore(store_files, name)) continue;
        try deletes.append(arena, name);
    }
    return deletes.items;
}

fn recordAndMarkerNames(arena: Allocator, records: []const store.Stored, marker_digests: []const record.Digest) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (records) |*stored| {
        try names.append(arena, stored.record.vmlinuz[0..store.name_len]);
        try names.append(arena, stored.record.initramfs[0..store.name_len]);
    }
    for (marker_digests) |*digest| try names.append(arena, digest[0..store.name_len]);
    return names.items;
}

fn inStore(files: []const store.StoreFile, name: []const u8) bool {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return true;
    }
    return false;
}

fn storeCopies(
    arena: Allocator,
    kernel_new: []const snapshots.NewFile,
    captures: []const snapshots.Capture,
    restores: []const snapshots.NewFile,
) Allocator.Error![]const StoreCopy {
    var copies: std.ArrayList(StoreCopy) = .empty;
    try appendCopies(arena, &copies, kernel_new);
    for (captures) |c| try appendCopies(arena, &copies, c.new_files);
    try appendCopies(arena, &copies, restores);
    return copies.items;
}

fn appendCopies(arena: Allocator, copies: *std.ArrayList(StoreCopy), files: []const snapshots.NewFile) Allocator.Error!void {
    next_file: for (files) |new_file| {
        for (copies.items) |*copy| {
            if (std.mem.eql(u8, copy.digest[0..store.name_len], new_file.digest[0..store.name_len])) continue :next_file;
        }
        try copies.append(arena, .{ .source = new_file.source, .digest = new_file.digest });
    }
}

fn sameRecord(a: record.Record, b: record.Record) bool {
    return std.mem.eql(u8, a.kernel, b.kernel) and std.mem.eql(u8, &a.vmlinuz, &b.vmlinuz) and std.mem.eql(u8, &a.initramfs, &b.initramfs);
}

fn recordWrites(arena: Allocator, input: snapshots.Input) Allocator.Error![]const store.Stored {
    var writes: std.ArrayList(store.Stored) = .empty;
    for (input.captures) |c| {
        if (store.findRecord(input.records, c.num)) |existing| {
            if (sameRecord(existing, c.record)) continue;
        }
        try writes.append(arena, .{ .num = c.num, .record = c.record });
    }
    return writes.items;
}

fn withEntryFlags(arena: Allocator, drops: []const snapshots.Drop, block: []const u8) Allocator.Error![]const snapshots.Drop {
    const flagged = try arena.dupe(snapshots.Drop, drops);
    for (flagged) |*drop| drop.had_entry = blockHasEntry(block, drop.num);
    return flagged;
}

fn blockHasEntry(block: []const u8, num: u32) bool {
    var prefix_buffer: [16]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buffer, snapshots.entry_title_start, .{num}) catch unreachable;
    var lines: limine_conf.LineIterator = .{ .text = block };
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line.content, prefix)) return true;
    }
    return false;
}

fn recordDeletes(arena: Allocator, input: snapshots.Input, drops: []const snapshots.Drop, two_phases: bool) Allocator.Error![]const u32 {
    var deletes: std.ArrayList(u32) = .empty;
    for (input.eliminated) |num| {
        if (store.findRecord(input.records, num) != null) try deletes.append(arena, num);
    }
    for (drops) |drop| try deletes.append(arena, drop.num);
    // The first phase deletes the store files that only a replaced record names, so the record goes with them: if
    // the second phase fails, no record is left that names a missing file. In one phase, deletions come after the
    // record writes and would remove the new record.
    if (two_phases) {
        for (input.captures) |c| {
            const existing = store.findRecord(input.records, c.num) orelse continue;
            if (!sameRecord(existing, c.record)) try deletes.append(arena, c.num);
        }
    }
    return deletes.items;
}

/// A null block is left as it is.
fn replaceBlocks(arena: Allocator, text: []const u8, parsed: limine_conf.Parsed, kernel_entries: ?[]const u8, snapshot_entries: ?[]const u8) Allocator.Error![]const u8 {
    const kernels = kernel_entries orelse {
        const entries = snapshot_entries orelse return text;
        return limine_conf.replaceSnapshotsBlock(arena, text, parsed, entries);
    };
    const entries = snapshot_entries orelse return limine_conf.replaceKernelsBlock(arena, text, parsed, kernels);
    // The later block is replaced first, so the earlier block's span still points at the same bytes.
    if (parsed.snapshots.?.start > parsed.kernels.start) {
        const with_snapshots = try limine_conf.replaceSnapshotsBlock(arena, text, parsed, entries);
        return limine_conf.replaceKernelsBlock(arena, with_snapshots, parsed, kernels);
    }
    const with_kernels = try limine_conf.replaceKernelsBlock(arena, text, parsed, kernels);
    return limine_conf.replaceSnapshotsBlock(arena, with_kernels, parsed, entries);
}

const block_head = "# BEGIN limen kernels\n";
const entry_6_18_67 =
    "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n";
const conf_prefix = "timeout: 3\n${CMDLINE}=root=UUID=x rw\n";
const conf_suffix = "# END limen kernels\n/Windows\n";

const kernel: layout.Kernel = .{
    .version = "6.18.67_1",
    .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 1 },
    .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 1 },
};

fn syncInput(conf_text: []const u8, discovery: layout.Discovery, efi: []const EfiBinary) SyncInput {
    return .{ .conf_text = conf_text, .macro_name = "CMDLINE", .title = "Linux", .discovery = discovery, .efi = efi };
}

test "unchanged text plans nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{}))).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqual(0, plan.efi_updates.len);
    try testing.expectEqualStrings(conf, plan.current_conf);
}

test "changed text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ "old\n" ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{}))).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqualStrings(conf, plan.current_conf);
    try testing.expectEqual(1, plan.kernels.len);
}

test "no kernels is a problem, also when some were skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ conf_suffix;
    const result = try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{}, .skipped = &.{kernel} }, &.{}));
    try testing.expectEqual(Problem.no_kernels, result.problem);
}

test "conf problems pass through" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = "timeout: 3\n" ++ block_head ++ conf_suffix;
    const result = try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{}));
    try testing.expectEqual(.missing_macro, result.problem.conf);
}

test "only differing EFI binaries are planned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const efi = [_]EfiBinary{
        .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .package_bytes = "x64", .differs = true },
        .{ .path = "EFI/BOOT/BOOTIA32.EFI", .source = "/usr/share/limine/BOOTIA32.EFI", .package_bytes = "ia32", .differs = false },
    };
    const conf = conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &efi))).ok;
    try testing.expectEqual(1, plan.efi_updates.len);
    try testing.expectEqualStrings("EFI/BOOT/BOOTX64.EFI", plan.efi_updates[0].path);
}

const snapshots_block = "# BEGIN limen snapshots\nstale\n# END limen snapshots\n";
const synced_kernels = block_head ++ entry_6_18_67 ++ "# END limen kernels\n";
const digest_a: record.Digest = @splat('a');
const digest_b: record.Digest = @splat('b');
const digest_c: record.Digest = @splat('c');

fn snapshot(num: u32) snapshots.Snapshot {
    return .{
        .num = num,
        .info = .{ .num = num, .kind = .single, .date = 1796697420, .description = null, .pre_num = null },
        .versions_with_modules = &.{},
    };
}

fn snapshotInput(snaps: []const snapshots.Snapshot, records: []const store.Stored, files: []const store.StoreFile) snapshots.Input {
    return .{
        .snapshots = snaps,
        .records = records,
        .store = files,
        .captures = &.{},
        .max_entries = 10,
        .reserve = 0,
        .free = 1 << 30,
        .title = "Linux",
        .macro_value = "root=UUID=x rw",
        .subvol_prefix = "/@snapshots",
        .overlay = &.{"rd.overlay=1"},
        .append = "",
        .tz = null,
    };
}

const two_records = [_]store.Stored{
    .{ .num = 1, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_a, .initramfs = digest_c } },
    .{ .num = 2, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_a, .initramfs = digest_b } },
};
const three_files = [_]store.StoreFile{
    .{ .name = digest_a[0..32], .size = 3 },
    .{ .name = digest_b[0..32], .size = 5 },
    .{ .name = digest_c[0..32], .size = 7 },
};

fn kernelsOnly(conf: []const u8) SyncInput {
    return syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{});
}

test "a snapshot boot is refused before limine.conf is looked at" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = kernelsOnly("timeout: 3\n");
    input.booted = .{ .snapshot = 4 };
    try testing.expectEqual(@as(?u32, 4), (try planSync(arena_state.allocator(), input)).problem.snapshot_boot);
    input.booted = .{ .snapshot = null };
    try testing.expectEqual(@as(?u32, null), (try planSync(arena_state.allocator(), input)).problem.snapshot_boot);
}

test "the replaced-root state renders nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = kernelsOnly("timeout: 3\n");
    input.booted = .{ .replaced_root = "/@.old" };
    try testing.expectEqualStrings("/@.old", (try planSync(arena_state.allocator(), input)).problem.replaced_root);
}

test "the snapshots block is planned with its drops and deletions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshotInput(&.{snapshot(2)}, &two_records, &three_files) };
    input.temporary_files = &.{"limen/store/0123456789abcdef"};
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualSlices(u32, &.{1}, plan.record_deletes);
    try testing.expectEqual(1, plan.drops.len);
    try testing.expectEqual(snapshots.DropReason.snapshot_deleted, plan.drops[0].reason);
    try testing.expectEqual(1, plan.store_deletes.len);
    try testing.expectEqualStrings(digest_c[0..32], plan.store_deletes[0]);
    try testing.expectEqualStrings("limen/store/0123456789abcdef", plan.temporary_deletes[0]);
    try testing.expectEqual(1, plan.snapshot_entries.?.rendered);
    try testing.expectEqual(7, plan.snapshot_entries.?.freed_bytes);
    try testing.expect(std.mem.endsWith(u8, plan.new_conf.?, "rd.overlay=1\n# END limen snapshots\n"));
    try testing.expect(std.mem.find(u8, plan.new_conf.?, "/Linux snapshots\n") != null);
    try testing.expect(std.mem.find(u8, plan.new_conf.?, "//2  ") != null);
    try testing.expect(std.mem.find(u8, plan.new_conf.?, "//1  ") == null);
}

test "copy leaves the snapshots block, empty empties it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conf = conf_prefix ++ block_head ++ "old\n# END limen kernels\n" ++ snapshots_block;
    var input = kernelsOnly(conf);
    const copied = (try planSync(arena, input)).ok;
    try testing.expectEqualStrings(conf_prefix ++ synced_kernels ++ snapshots_block, copied.new_conf.?);
    try testing.expect(copied.snapshot_entries == null);
    input.snapshots = .empty;
    const emptied = (try planSync(arena, input)).ok;
    try testing.expectEqualStrings(conf_prefix ++ synced_kernels ++ "# BEGIN limen snapshots\n# END limen snapshots\n", emptied.new_conf.?);
    try testing.expectEqual(0, emptied.record_deletes.len);
}

test "without the snapshots pair, records and store are left alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshotInput(&.{}, &two_records, &three_files) };
    input.temporary_files = &.{"limen/store/0123456789abcdef"};
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqual(0, plan.record_deletes.len);
    try testing.expectEqual(0, plan.store_deletes.len);
    try testing.expectEqual(0, plan.temporary_deletes.len);
    try testing.expect(plan.snapshot_entries == null);
}

test "a snapshots block before the kernels block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ snapshots_block ++ block_head ++ "old\n# END limen kernels\n/Windows\n";
    var input = kernelsOnly(conf);
    input.snapshots = .empty;
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualStrings(
        conf_prefix ++ "# BEGIN limen snapshots\n# END limen snapshots\n" ++ synced_kernels ++ "/Windows\n",
        plan.new_conf.?,
    );
}

const digest_d: record.Digest = @splat('d');

test "captures become record writes and store copies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const records = [_]store.Stored{.{ .num = 2, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_a, .initramfs = digest_b } }};
    const files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    const new_files = [_]snapshots.NewFile{
        .{ .digest = digest_c, .size = 7, .source = "vmlinuz-6.18.70_1" },
        .{ .digest = digest_d, .size = 9, .source = "initramfs-6.18.70_1.img" },
    };
    const new_record: record.Record = .{ .kernel = "6.18.70_1", .vmlinuz = digest_c, .initramfs = digest_d };
    const captures = [_]snapshots.Capture{
        .{ .num = 2, .record = records[0].record, .new_files = &.{} },
        .{ .num = 3, .record = new_record, .new_files = &new_files },
        .{ .num = 4, .record = new_record, .new_files = &new_files },
    };
    var snapshot_input = snapshotInput(&.{ snapshot(2), snapshot(3), snapshot(4) }, &records, &files);
    snapshot_input.captures = &captures;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    // Capturing 2 again gives the record it has, so it is not rewritten.
    try testing.expectEqual(2, plan.record_writes.len);
    try testing.expectEqual(3, plan.record_writes[0].num);
    try testing.expectEqual(4, plan.record_writes[1].num);
    try testing.expectEqual(2, plan.store_copies.len);
    try testing.expectEqualStrings("vmlinuz-6.18.70_1", plan.store_copies[0].source);
    try testing.expectEqualSlices(u8, &digest_c, &plan.store_copies[0].digest);
    try testing.expectEqualStrings("initramfs-6.18.70_1.img", plan.store_copies[1].source);
    try testing.expect(plan.interim_conf == null);
}

test "restores become store copies and a replaced file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const records = [_]store.Stored{.{ .num = 2, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_a, .initramfs = digest_b } }};
    const files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    const restorable = [_]snapshots.NewFile{.{ .digest = digest_b, .size = 5, .source = "initramfs-6.18.67_1.img" }};
    var snapshot_input = snapshotInput(&.{snapshot(2)}, &records, &files);
    snapshot_input.damaged = &.{digest_b[0..32]};
    snapshot_input.restorable = &restorable;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqual(1, plan.store_copies.len);
    try testing.expectEqualStrings("initramfs-6.18.67_1.img", plan.store_copies[0].source);
    try testing.expectEqualSlices(u8, &digest_b, &plan.store_copies[0].digest);
    try testing.expectEqual(1, plan.restores.len);
    try testing.expectEqual(1, plan.store_replaces.len);
    try testing.expectEqualStrings(digest_b[0..32], plan.store_replaces[0]);
    try testing.expectEqual(0, plan.store_deletes.len);
    try testing.expect(plan.interim_conf != null);
    try testing.expectEqual(0, plan.record_deletes.len);
}

test "a capture that frees store files first plans limine.conf without the old and the new entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const new_files = [_]snapshots.NewFile{.{ .digest = digest_d, .size = 9, .source = "vmlinuz-6.18.70_1" }};
    const captures = [_]snapshots.Capture{.{ .num = 3, .record = .{ .kernel = "6.18.70_1", .vmlinuz = digest_d, .initramfs = digest_b }, .new_files = &new_files }};
    var snapshot_input = snapshotInput(&.{ snapshot(2), snapshot(3) }, &two_records, &three_files);
    snapshot_input.captures = &captures;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualSlices(u32, &.{1}, plan.record_deletes);
    const interim = plan.interim_conf.?;
    try testing.expect(std.mem.startsWith(u8, interim, conf_prefix ++ synced_kernels ++ "# BEGIN limen snapshots\n"));
    try testing.expect(std.mem.find(u8, interim, "//2  ") != null);
    try testing.expect(std.mem.find(u8, interim, "//1  ") == null);
    try testing.expect(std.mem.find(u8, interim, "//3  ") == null);
    try testing.expect(std.mem.find(u8, plan.new_conf.?, "//3  ") != null);
}

test "a record replaced by a two-phase capture is deleted in the first phase" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const new_files = [_]snapshots.NewFile{.{ .digest = digest_d, .size = 9, .source = "vmlinuz-6.18.70_1" }};
    const captures = [_]snapshots.Capture{.{ .num = 2, .record = .{ .kernel = "6.18.70_1", .vmlinuz = digest_d, .initramfs = digest_b }, .new_files = &new_files }};

    // Snapshot 1 is gone, so its record's files go while the capture adds one: two phases.
    var two_phases = snapshotInput(&.{snapshot(2)}, &two_records, &three_files);
    two_phases.captures = &captures;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = two_phases };
    const plan = (try planSync(arena, input)).ok;
    try testing.expect(plan.interim_conf != null);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, plan.record_deletes);
    try testing.expectEqual(2, plan.record_writes[0].num);

    // In one phase the deletions come after the record writes, so the replaced record is only rewritten.
    var one_phase = snapshotInput(&.{ snapshot(1), snapshot(2) }, &two_records, &three_files);
    one_phase.captures = &captures;
    input.snapshots = .{ .active = one_phase };
    const single = (try planSync(arena, input)).ok;
    try testing.expect(single.interim_conf == null);
    try testing.expectEqual(0, single.record_deletes.len);
    try testing.expectEqual(2, single.record_writes[0].num);
}

test "eliminated records are deleted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    var snapshot_input = snapshotInput(&.{ snapshot(1), snapshot(2) }, &two_records, &three_files);
    snapshot_input.eliminated = &.{2};
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualSlices(u32, &.{2}, plan.record_deletes);
    try testing.expectEqual(0, plan.drops.len);
    try testing.expectEqual(1, plan.store_deletes.len);
    try testing.expectEqualStrings(digest_b[0..32], plan.store_deletes[0]);
    try testing.expectEqual(1, plan.snapshot_entries.?.rendered);
}

test "a refused capture is a problem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    var snapshot_input = snapshotInput(&.{ snapshot(1), snapshot(2) }, two_records[1..], &three_files);
    const captures = [_]snapshots.Capture{.{ .num = 1, .record = two_records[0].record, .new_files = &.{} }};
    snapshot_input.captures = &captures;
    snapshot_input.max_entries = 1;
    var input = kernelsOnly(conf);
    input.snapshots = .{ .active = snapshot_input };
    const refused = (try planSync(arena_state.allocator(), input)).problem.capture_refused;
    try testing.expectEqual(1, refused.num);
    try testing.expectEqual(snapshots.DropReason.max_entries, refused.reason);
}

const digest_e: record.Digest = @splat('e');
const digest_f: record.Digest = @splat('f');

fn storeLine(comptime key: []const u8, comptime digest: record.Digest) []const u8 {
    return "    " ++ key ++ ": boot():/limen/store/" ++ digest[0..32] ++ "#" ++ digest ++ "\n";
}

fn storeEntry(comptime vmlinuz: record.Digest, comptime initramfs: record.Digest) []const u8 {
    return "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n" ++ storeLine("path", vmlinuz) ++
        storeLine("module_path", initramfs) ++ "    cmdline: ${CMDLINE}\n";
}

const entry_ab = storeEntry(digest_a, digest_b);
const entry_cd = storeEntry(digest_c, digest_d);

fn kernelFiles(comptime vmlinuz: record.Digest, comptime initramfs: record.Digest) [2]NamedDigest {
    return .{
        .{ .name = "vmlinuz-6.18.67_1", .digest = vmlinuz, .size = 3 },
        .{ .name = "initramfs-6.18.67_1.img", .digest = initramfs, .size = 5 },
    };
}

const kernel_files_ab = kernelFiles(digest_a, digest_b);

fn kernelStore(files: []const NamedDigest, store_files: []const store.StoreFile) KernelStore {
    return .{ .files = files, .store = store_files, .referenced = &.{}, .free = 1 << 30, .reserve = 0 };
}

fn switchedOn(conf: []const u8, kernel_store: KernelStore) SyncInput {
    var input = kernelsOnly(conf);
    input.secure_boot = true;
    input.kernel_store = kernel_store;
    return input;
}

test "with the switch on the kernels block boots store copies, and the store gets the missing ones" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ "/Windows\n";
    const store_files = [_]store.StoreFile{.{ .name = digest_a[0..32], .size = 3 }};
    const plan = (try planSync(arena_state.allocator(), switchedOn(conf, kernelStore(&kernel_files_ab, &store_files)))).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_ab ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqual(1, plan.store_copies.len);
    try testing.expectEqualStrings("initramfs-6.18.67_1.img", plan.store_copies[0].source);
    try testing.expectEqualSlices(u8, &digest_b, &plan.store_copies[0].digest);
    try testing.expectEqual(0, plan.kernel_store_deletes.len);
}

test "a store file of another size is copied again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_ab ++ conf_suffix;
    const store_files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 4 } };
    const plan = (try planSync(arena_state.allocator(), switchedOn(conf, kernelStore(&kernel_files_ab, &store_files)))).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqual(1, plan.store_copies.len);
    try testing.expectEqualSlices(u8, &digest_b, &plan.store_copies[0].digest);
}

test "a copy that verify found damaged is copied again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_ab ++ conf_suffix;
    const store_files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    var kernel_store = kernelStore(&kernel_files_ab, &store_files);
    kernel_store.damaged = &.{digest_a[0..32]};
    const plan = (try planSync(arena_state.allocator(), switchedOn(conf, kernel_store))).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqual(1, plan.store_copies.len);
    try testing.expectEqualStrings("vmlinuz-6.18.67_1", plan.store_copies[0].source);
    try testing.expectEqualSlices(u8, &digest_a, &plan.store_copies[0].digest);
    try testing.expectEqual(0, plan.kernel_store_deletes.len);
}

test "current copies plan nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_ab ++ conf_suffix;
    const store_files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    const plan = (try planSync(arena_state.allocator(), switchedOn(conf, kernelStore(&kernel_files_ab, &store_files)))).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqual(0, plan.store_copies.len);
    try testing.expectEqual(0, plan.kernel_store_deletes.len);
}

test "the copies only the current kernels block names go after the run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_cd ++ "    path: boot():/limen/store/" ++ digest_e[0..32] ++ "\n" ++ conf_suffix;
    const store_files = [_]store.StoreFile{
        .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 },
        .{ .name = digest_c[0..32], .size = 3 }, .{ .name = digest_d[0..32], .size = 5 },
    };
    var kernel_store = kernelStore(&kernel_files_ab, &store_files);
    kernel_store.referenced = &.{digest_d[0..32]};
    const plan = (try planSync(arena_state.allocator(), switchedOn(conf, kernel_store))).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_ab ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqual(0, plan.store_copies.len);
    // d is a record's or the rollback marker's, and e is not in the store.
    try testing.expectEqual(1, plan.kernel_store_deletes.len);
    try testing.expectEqualStrings(digest_c[0..32], plan.kernel_store_deletes[0]);
}

test "unreadable records keep every old copy" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_cd ++ conf_suffix;
    const store_files = [_]store.StoreFile{
        .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 },
        .{ .name = digest_c[0..32], .size = 3 }, .{ .name = digest_d[0..32], .size = 5 },
    };
    var kernel_store = kernelStore(&kernel_files_ab, &store_files);
    kernel_store.referenced = null;
    const plan = (try planSync(arena_state.allocator(), switchedOn(conf, kernel_store))).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_ab ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqual(0, plan.kernel_store_deletes.len);
}

test "the snapshot plan keeps the copies both kernels blocks name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_cd ++ "# END limen kernels\n" ++ snapshots_block;
    // Record 1's snapshot is gone, and it shares c with the current kernels block, a with the new one.
    const records = [_]store.Stored{
        .{ .num = 1, .record = .{ .kernel = "6.18.60_1", .vmlinuz = digest_a, .initramfs = digest_c } },
        .{ .num = 2, .record = .{ .kernel = "6.18.60_1", .vmlinuz = digest_e, .initramfs = digest_f } },
    };
    const files = [_]store.StoreFile{
        .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 },
        .{ .name = digest_c[0..32], .size = 3 }, .{ .name = digest_d[0..32], .size = 5 },
        .{ .name = digest_e[0..32], .size = 1 }, .{ .name = digest_f[0..32], .size = 1 },
    };
    var input = switchedOn(conf, kernelStore(&kernel_files_ab, &files));
    input.kernel_store.?.referenced = &.{ digest_a[0..32], digest_c[0..32], digest_e[0..32], digest_f[0..32] };
    input.snapshots = .{ .active = snapshotInput(&.{snapshot(2)}, &records, &files) };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualSlices(u32, &.{1}, plan.record_deletes);
    try testing.expectEqual(0, plan.store_deletes.len);
    // c goes with record 1, which drops in this run.
    try testing.expectEqual(2, plan.kernel_store_deletes.len);
    try testing.expectEqualStrings(digest_c[0..32], plan.kernel_store_deletes[0]);
    try testing.expectEqualStrings(digest_d[0..32], plan.kernel_store_deletes[1]);
}

test "an old copy stays while a kept record, a capture, the rollback marker or the final limine.conf names it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const digest_1: record.Digest = @splat('1');
    const digest_2: record.Digest = @splat('2');
    const current = comptime block_head ++ entry_cd ++ storeLine("path", digest_e) ++ storeLine("path", digest_f) ++
        storeLine("path", digest_1) ++ storeLine("path", digest_2) ++ "# END limen kernels\n";
    const conf = comptime conf_prefix ++ current ++ snapshots_block ++ "/Rescue\n    protocol: linux\n" ++ storeLine("path", digest_2);
    // Record 1's snapshot is gone, record 2 stays and snapshot 3 is captured.
    const records = [_]store.Stored{
        .{ .num = 1, .record = .{ .kernel = "6.18.60_1", .vmlinuz = digest_c, .initramfs = digest_e } },
        .{ .num = 2, .record = .{ .kernel = "6.18.60_1", .vmlinuz = digest_d, .initramfs = digest_d } },
    };
    const captures = [_]snapshots.Capture{.{ .num = 3, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_1, .initramfs = digest_1 }, .new_files = &.{} }};
    const files = [_]store.StoreFile{
        .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 },
        .{ .name = digest_c[0..32], .size = 1 }, .{ .name = digest_d[0..32], .size = 1 },
        .{ .name = digest_e[0..32], .size = 1 }, .{ .name = digest_f[0..32], .size = 1 },
        .{ .name = digest_1[0..32], .size = 1 }, .{ .name = digest_2[0..32], .size = 1 },
    };
    var snapshot_input = snapshotInput(&.{ snapshot(2), snapshot(3) }, &records, &files);
    snapshot_input.captures = &captures;
    snapshot_input.marker_digests = &.{digest_f};
    var input = switchedOn(conf, kernelStore(&kernel_files_ab, &files));
    // The records read at the start name c and e as well, but record 1 drops in this run.
    input.kernel_store.?.referenced = &.{ digest_c[0..32], digest_d[0..32], digest_e[0..32], digest_f[0..32] };
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualSlices(u32, &.{1}, plan.record_deletes);
    try testing.expectEqual(0, plan.store_copies.len);
    try testing.expectEqual(2, plan.kernel_store_deletes.len);
    try testing.expectEqualStrings(digest_c[0..32], plan.kernel_store_deletes[0]);
    try testing.expectEqualStrings(digest_e[0..32], plan.kernel_store_deletes[1]);
}

test "a damaged copy that records share is copied again in place, and their entries stay" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_ab ++ "# END limen kernels\n" ++ snapshots_block;
    const records = [_]store.Stored{.{ .num = 2, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_a, .initramfs = digest_b } }};
    const files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    const restorable = [_]snapshots.NewFile{.{ .digest = digest_a, .size = 3, .source = "vmlinuz-6.18.67_1" }};
    var snapshot_input = snapshotInput(&.{snapshot(2)}, &records, &files);
    snapshot_input.damaged = &.{digest_a[0..32]};
    snapshot_input.restorable = &restorable;
    var kernel_store = kernelStore(&kernel_files_ab, &files);
    kernel_store.damaged = &.{digest_a[0..32]};
    kernel_store.referenced = &.{ digest_a[0..32], digest_b[0..32] };
    var input = switchedOn(conf, kernel_store);
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    // Deleting it first would leave the kernels block naming a missing file until the copy lands.
    try testing.expect(plan.interim_conf == null);
    try testing.expectEqual(0, plan.store_replaces.len);
    try testing.expectEqual(0, plan.restores.len);
    try testing.expectEqual(1, plan.store_copies.len);
    try testing.expectEqualStrings("vmlinuz-6.18.67_1", plan.store_copies[0].source);
    try testing.expectEqualSlices(u8, &digest_a, &plan.store_copies[0].digest);
    try testing.expectEqual(0, plan.drops.len);
    try testing.expectEqual(1, plan.snapshot_entries.?.kept.len);
}

test "kernel copies and a capture's copies of the same files are copied once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const new_files = [_]snapshots.NewFile{
        .{ .digest = digest_a, .size = 3, .source = "vmlinuz-6.18.67_1" },
        .{ .digest = digest_b, .size = 5, .source = "initramfs-6.18.67_1.img" },
    };
    const captures = [_]snapshots.Capture{.{ .num = 2, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest_a, .initramfs = digest_b }, .new_files = &new_files }};
    var snapshot_input = snapshotInput(&.{snapshot(2)}, &.{}, &.{});
    snapshot_input.captures = &captures;
    var input = switchedOn(conf, kernelStore(&kernel_files_ab, &.{}));
    input.snapshots = .{ .active = snapshot_input };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqual(2, plan.store_copies.len);
    try testing.expectEqualStrings("vmlinuz-6.18.67_1", plan.store_copies[0].source);
    try testing.expectEqualStrings("initramfs-6.18.67_1.img", plan.store_copies[1].source);
}

test "the interim limine.conf keeps the current kernels block while new kernel copies wait for the second phase" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const current_kernels = block_head ++ entry_cd ++ "# END limen kernels\n";
    const conf = conf_prefix ++ current_kernels ++ snapshots_block;
    const records = [_]store.Stored{.{ .num = 1, .record = .{ .kernel = "6.18.60_1", .vmlinuz = digest_e, .initramfs = digest_f } }};
    const files = [_]store.StoreFile{
        .{ .name = digest_c[0..32], .size = 3 }, .{ .name = digest_d[0..32], .size = 5 },
        .{ .name = digest_e[0..32], .size = 1 }, .{ .name = digest_f[0..32], .size = 1 },
    };
    var input = switchedOn(conf, kernelStore(&kernel_files_ab, &files));
    input.snapshots = .{ .active = snapshotInput(&.{}, &records, &files) };
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqual(2, plan.store_copies.len);
    try testing.expectEqual(2, plan.store_deletes.len);
    try testing.expect(std.mem.startsWith(u8, plan.interim_conf.?, conf_prefix ++ current_kernels ++ "# BEGIN limen snapshots\n"));
    try testing.expect(std.mem.startsWith(u8, plan.new_conf.?, conf_prefix ++ block_head ++ entry_ab));
    try testing.expectEqual(2, plan.kernel_store_deletes.len);
}

test "without an active snapshots block the kernel copies must fit above the reserve" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conf = conf_prefix ++ synced_kernels ++ "/Windows\n";
    var kernel_store = kernelStore(&kernel_files_ab, &.{});
    kernel_store.free = 20;
    kernel_store.reserve = 13;
    try testing.expectEqual(1, (try planSync(arena, switchedOn(conf, kernel_store))).problem.kernel_copies_refused.missing);
    kernel_store.reserve = 12;
    try testing.expectEqual(2, (try planSync(arena, switchedOn(conf, kernel_store))).ok.store_copies.len);

    // Nothing to copy needs no room.
    const store_files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    var current = kernelStore(&kernel_files_ab, &store_files);
    current.free = 0;
    current.reserve = 100;
    try testing.expect((try planSync(arena, switchedOn(conf, current))).ok.new_conf != null);
}

test "an active snapshots block refuses kernel copies that pruning cannot make room for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const files = [_]store.StoreFile{ three_files[0], three_files[2] };
    var snapshot_input = snapshotInput(&.{snapshot(1)}, two_records[0..1], &files);
    snapshot_input.free = 5;
    snapshot_input.reserve = 9;
    const kernel_files_ef = kernelFiles(digest_e, digest_f);
    var input = switchedOn(conf, kernelStore(&kernel_files_ef, &files));
    input.snapshots = .{ .active = snapshot_input };
    // 5 free + 10 of record 1's files - 8 of copies = 7 of 9.
    try testing.expectEqual(2, (try planSync(arena_state.allocator(), input)).problem.kernel_copies_refused.missing);
}

test "a removal that must happen keeps the kernels block when its copies find no room" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ snapshots_block;
    const files = [_]store.StoreFile{ three_files[0], three_files[2] };
    var snapshot_input = snapshotInput(&.{snapshot(1)}, two_records[0..1], &files);
    snapshot_input.free = 5;
    snapshot_input.reserve = 9;
    snapshot_input.eliminated = &.{1};
    const kernel_files_ef = kernelFiles(digest_e, digest_f);
    var input = switchedOn(conf, kernelStore(&kernel_files_ef, &files));
    input.snapshots = .{ .active = snapshot_input };
    try testing.expectEqual(2, (try planSync(arena_state.allocator(), input)).problem.kernel_copies_refused.missing);

    input.keep_kernels_block_without_room = true;
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualStrings(conf_prefix ++ synced_kernels ++ "# BEGIN limen snapshots\n# END limen snapshots\n", plan.new_conf.?);
    try testing.expectEqual(0, plan.store_copies.len);
    try testing.expectEqual(0, plan.kernel_store_deletes.len);
    try testing.expectEqual(2, plan.store_deletes.len);
}

test "with room a removal that must happen renders the kernels block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ synced_kernels ++ "/Windows\n";
    var input = switchedOn(conf, kernelStore(&kernel_files_ab, &.{}));
    input.keep_kernels_block_without_room = true;
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_ab ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqual(2, plan.store_copies.len);
}

test "switching off boots the ESP root again and deletes the copies nothing else names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_ab ++ conf_suffix;
    const store_files = [_]store.StoreFile{ .{ .name = digest_a[0..32], .size = 3 }, .{ .name = digest_b[0..32], .size = 5 } };
    var kernel_store = kernelStore(&.{}, &store_files);
    kernel_store.referenced = &.{digest_a[0..32]};
    var input = kernelsOnly(conf);
    input.kernel_store = kernel_store;
    const plan = (try planSync(arena_state.allocator(), input)).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqual(0, plan.store_copies.len);
    try testing.expectEqual(1, plan.kernel_store_deletes.len);
    try testing.expectEqualStrings(digest_b[0..32], plan.kernel_store_deletes[0]);
}

const binary_path = "EFI/limine/BOOTX64.EFI";
const conf_path = "EFI/limine/limine.conf";

fn limineBinary(arena: Allocator, slot: test_support.TestSlot, signed: bool) Allocator.Error!LimineBinary {
    const bytes = try test_support.peImageWith(arena, 0x8664, "v1", .{ .limine = true, .slot = slot, .signed = signed });
    return .{ .path = binary_path, .bytes = bytes, .machine = 0x8664, .slot = efi_binary.readSlot(bytes), .signed = signed, .reads = conf_path };
}

fn withBinaries(input: SyncInput, limine: []const LimineBinary) SyncInput {
    var with = input;
    with.limine = limine;
    with.conf_path = conf_path;
    return with;
}

test "an enrolled binary refuses a limine.conf write" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conf = conf_prefix ++ block_head ++ "old\n" ++ conf_suffix;
    const input = withBinaries(kernelsOnly(conf), &.{try limineBinary(arena, .{ .enrolled = conf }, false)});
    try testing.expectEqualStrings(binary_path, (try planSync(arena, input)).problem.binaries.enrolled);
}

test "an enrolled binary lets a run through that writes no limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conf = conf_prefix ++ synced_kernels ++ "/Windows\n";
    const input = withBinaries(kernelsOnly(conf), &.{try limineBinary(arena, .{ .enrolled = conf }, false)});
    const plan = (try planSync(arena, input)).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqualDeep(enroll.Planned{}, plan.binaries);
}

test "a signed binary is kept from its update, which is left out of the EFI updates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conf = conf_prefix ++ block_head ++ "old\n" ++ conf_suffix;
    const signed = try limineBinary(arena, .plain, true);
    const package = try test_support.peImageWith(arena, 0x8664, "v2", .{ .limine = true });
    const efi = [_]EfiBinary{.{ .path = binary_path, .source = "/usr/share/limine/BOOTX64.EFI", .package_bytes = package, .differs = true, .signed = true }};
    const input = withBinaries(syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &efi), &.{signed});
    const plan = (try planSync(arena, input)).ok;
    try testing.expect(plan.new_conf != null);
    try testing.expectEqual(0, plan.efi_updates.len);
    try testing.expectEqual(1, plan.binaries.kept.len);
    try testing.expectEqual(enroll.Kept.Reason.signed, plan.binaries.kept[0].reason);
}

test "fuzz: kernel store plan" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzKernelStorePlan, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

const fuzz_letters = "abcd";
const fuzz_digests: [fuzz_letters.len]record.Digest = blk: {
    var digests: [fuzz_letters.len]record.Digest = undefined;
    for (&digests, fuzz_letters) |*digest, letter| digest.* = @splat(letter);
    break :blk digests;
};

fn fuzzKernelStorePlan(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var current: std.Io.Writer.Allocating = .init(arena);
    try current.writer.writeAll(block_head ++ "/Linux\n");
    while (smith.valueRangeAtMost(u8, 0, 3) != 0) {
        const key = if (smith.value(bool)) "path" else "module_path";
        if (smith.value(bool)) {
            try current.writer.print("    {s}: boot():/vmlinuz-6.18.67_1\n", .{key});
        } else {
            const digest = &fuzz_digests[smith.index(fuzz_digests.len)];
            try current.writer.print("    {s}: boot():/limen/store/{s}#{s}\n", .{ key, digest[0..32], digest });
        }
    }
    try current.writer.writeAll(conf_suffix);
    const conf = try std.mem.concat(arena, u8, &.{ conf_prefix, current.written() });

    // A digest stands for one content, so it has one size.
    var sizes: [fuzz_digests.len]u64 = undefined;
    for (&sizes) |*size| size.* = smith.valueRangeAtMost(u64, 0, 9);
    const vmlinuz_at = smith.index(fuzz_digests.len);
    const initramfs_at = smith.index(fuzz_digests.len);
    const vmlinuz = &fuzz_digests[vmlinuz_at];
    const initramfs = &fuzz_digests[initramfs_at];
    const files = [_]NamedDigest{
        .{ .name = kernel.vmlinuz.name, .digest = vmlinuz.*, .size = sizes[vmlinuz_at] },
        .{ .name = kernel.initramfs.?.name, .digest = initramfs.*, .size = sizes[initramfs_at] },
    };
    var store_files: std.ArrayList(store.StoreFile) = .empty;
    var referenced: ?std.ArrayList([]const u8) = if (smith.value(bool)) .empty else null;
    var damaged: std.ArrayList([]const u8) = .empty;
    for (&fuzz_digests) |*digest| {
        if (smith.value(bool)) {
            try store_files.append(arena, .{ .name = digest[0..32], .size = smith.valueRangeAtMost(u64, 0, 9) });
            if (smith.value(bool)) try damaged.append(arena, digest[0..32]);
        }
        if (referenced) |*names| if (smith.value(bool)) try names.append(arena, digest[0..32]);
    }
    var input = kernelsOnly(conf);
    input.secure_boot = smith.value(bool);
    input.kernel_store = .{
        .files = if (input.secure_boot) &files else &.{},
        .store = store_files.items,
        .referenced = if (referenced) |names| names.items else null,
        .free = smith.valueRangeAtMost(u64, 0, 30),
        .reserve = smith.valueRangeAtMost(u64, 0, 30),
        .damaged = damaged.items,
    };

    const plan = switch (try planSync(arena, input)) {
        .ok => |plan| plan,
        .problem => |problem| {
            try testing.expect(input.secure_boot);
            try testing.expect(problem.kernel_copies_refused.missing > 0);
            // Kept, the kernels block is all limine.conf has to change, so nothing changes.
            input.keep_kernels_block_without_room = true;
            const kept = (try planSync(arena, input)).ok;
            try testing.expect(kept.new_conf == null);
            try testing.expectEqual(0, kept.store_copies.len);
            try testing.expectEqual(0, kept.kernel_store_deletes.len);
            return;
        },
    };
    const text = plan.new_conf orelse conf;
    const parsed = limine_conf.parse(text, "CMDLINE").ok;
    const named = try kernels_block.storeNames(arena, text[parsed.kernels.start..parsed.kernels.end]);
    const current_names = try kernels_block.storeNames(arena, current.written());

    if (!input.secure_boot) try testing.expectEqual(0, named.len);
    for (named) |name| {
        try testing.expect(std.mem.eql(u8, name, vmlinuz[0..32]) or std.mem.eql(u8, name, initramfs[0..32]));
        var copied = false;
        for (plan.store_copies) |copy| {
            if (std.mem.eql(u8, copy.digest[0..32], name)) copied = true;
        }
        // A damaged copy is copied again like a missing one.
        var stored = false;
        for (files) |f| {
            if (!std.mem.eql(u8, f.digest[0..32], name)) continue;
            for (store_files.items) |s| {
                if (std.mem.eql(u8, s.name, name) and s.size == f.size and !contains(damaged.items, name)) stored = true;
            }
        }
        try testing.expect(copied != stored);
    }
    if (referenced == null) try testing.expectEqual(0, plan.kernel_store_deletes.len);
    for (plan.kernel_store_deletes) |name| {
        try testing.expect(contains(current_names, name));
        try testing.expect(!contains(named, name));
        try testing.expect(!contains(referenced.?.items, name));
        var in_store = false;
        for (store_files.items) |s| {
            if (std.mem.eql(u8, s.name, name)) in_store = true;
        }
        try testing.expect(in_store);
    }
}

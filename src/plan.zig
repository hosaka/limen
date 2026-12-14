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
    /// The captures' copies followed by the restores.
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
};

pub const CaptureRefused = @FieldType(snapshots.Outcome, "capture_refused");
pub const Problem = union(enum) {
    conf: limine_conf.Problem,
    no_kernels,
    snapshot_boot: ?u32,
    replaced_root: []const u8,
    capture_refused: CaptureRefused,
    binaries: enroll.Refusal,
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

    var entries: std.Io.Writer.Allocating = .init(arena);
    const title = try limine_conf.sanitizeLine(arena, input.title);
    kernels_block.renderEntries(&entries.writer, title, input.macro_name, input.discovery.kernels) catch return error.OutOfMemory;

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
    if (parsed.snapshots != null) switch (input.snapshots) {
        .copy => {},
        .empty => snapshot_entries = "",
        .active => |snapshot_input| {
            const planned = switch (try snapshots.plan(arena, snapshot_input)) {
                .ok => |planned| planned,
                .capture_refused => |refused| return .{ .problem = .{ .capture_refused = refused } },
            };
            snapshot_entries = planned.entries;
            if (planned.interim_entries) |interim| {
                plan.interim_conf = try replaceBlocks(arena, input.conf_text, parsed, entries.written(), interim);
            }
            plan.store_copies = try storeCopies(arena, snapshot_input.captures, planned.restores);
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

    const text = try replaceBlocks(arena, input.conf_text, parsed, entries.written(), snapshot_entries);
    plan.new_conf = if (std.mem.eql(u8, text, input.conf_text)) null else text;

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

fn storeCopies(arena: Allocator, captures: []const snapshots.Capture, restores: []const snapshots.NewFile) Allocator.Error![]const StoreCopy {
    var copies: std.ArrayList(StoreCopy) = .empty;
    for (captures) |c| {
        next_file: for (c.new_files) |new_file| {
            for (copies.items) |*copy| {
                if (std.mem.eql(u8, copy.digest[0..store.name_len], new_file.digest[0..store.name_len])) continue :next_file;
            }
            try copies.append(arena, .{ .source = new_file.source, .digest = new_file.digest });
        }
    }
    for (restores) |restore| try copies.append(arena, .{ .source = restore.source, .digest = restore.digest });
    return copies.items;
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

fn replaceBlocks(arena: Allocator, text: []const u8, parsed: limine_conf.Parsed, kernel_entries: []const u8, snapshot_entries: ?[]const u8) Allocator.Error![]const u8 {
    const entries = snapshot_entries orelse return limine_conf.replaceKernelsBlock(arena, text, parsed, kernel_entries);
    // The later block is replaced first, so the earlier block's span still points at the same bytes.
    if (parsed.snapshots.?.start > parsed.kernels.start) {
        const with_snapshots = try limine_conf.replaceSnapshotsBlock(arena, text, parsed, entries);
        return limine_conf.replaceKernelsBlock(arena, with_snapshots, parsed, kernel_entries);
    }
    const with_kernels = try limine_conf.replaceKernelsBlock(arena, text, parsed, kernel_entries);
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

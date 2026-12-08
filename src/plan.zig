const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const layout = @import("layout.zig");
const limine_conf = @import("limine_conf.zig");
const kernels_block = @import("kernels.zig");
const record = @import("record.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");

pub const EfiBinary = struct { name: []const u8, package_bytes: []const u8, differs: bool };

/// What becomes of the snapshots block: `copy` leaves it, the records and the store as they are (support inactive,
/// or no snapshots pair), `empty` renders it empty (`snapshots = off`), `active` plans it.
pub const Snapshots = union(enum) { copy, empty, active: snapshots.Input };

pub const SyncInput = struct {
    conf_text: []const u8,
    macro_name: []const u8,
    title: []const u8,
    discovery: layout.Discovery,
    efi: []const EfiBinary,
    booted: snapshots.Booted = .normal,
    snapshots: Snapshots = .copy,
    /// Leftovers of an interrupted run, relative to the ESP; deleted only when the snapshots block is planned.
    temporary_files: []const []const u8 = &.{},
};

pub const StoreCopy = struct { source: Io.Dir, name: []const u8, digest: record.Digest };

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
    kernels: []const layout.Kernel,
    skipped: []const layout.Kernel,
    store_copies: []const StoreCopy = &.{},
    record_writes: []const store.Stored = &.{},
    record_deletes: []const u32 = &.{},
    store_deletes: []const []const u8 = &.{},
    temporary_deletes: []const []const u8 = &.{},
    drops: []const snapshots.Drop = &.{},
    /// Set when the snapshots block was planned.
    snapshot_entries: ?SnapshotEntries = null,
};

pub const CaptureRefused = @FieldType(snapshots.Outcome, "capture_refused");
pub const Problem = union(enum) { conf: limine_conf.Problem, no_kernels, snapshot_boot: ?u32, capture_refused: CaptureRefused };
pub const Result = union(enum) { ok: Plan, problem: Problem };

pub fn planSync(arena: Allocator, input: SyncInput) Allocator.Error!Result {
    switch (input.booted) {
        .normal => {},
        .snapshot => |num| return .{ .problem = .{ .snapshot_boot = num } },
    }
    const parsed = switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => |parsed| parsed,
        .problem => |problem| return .{ .problem = .{ .conf = problem } },
    };
    if (input.discovery.kernels.len == 0) return .{ .problem = .no_kernels };

    var entries: std.Io.Writer.Allocating = .init(arena);
    const title = try limine_conf.sanitizeLine(arena, input.title);
    kernels_block.renderEntries(&entries.writer, title, input.macro_name, input.discovery.kernels) catch return error.OutOfMemory;

    var efi_updates: std.ArrayList(EfiBinary) = .empty;
    for (input.efi) |binary| {
        if (binary.differs) try efi_updates.append(arena, binary);
    }

    var plan: Plan = .{
        .efi_updates = efi_updates.items,
        .current_conf = input.conf_text,
        .new_conf = null,
        .kernels = input.discovery.kernels,
        .skipped = input.discovery.skipped,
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
            const record_deletes = try arena.alloc(u32, planned.drops.len);
            for (planned.drops, record_deletes) |drop, *num| num.* = drop.num;
            plan.record_deletes = record_deletes;
            plan.store_deletes = planned.delete_store;
            plan.temporary_deletes = input.temporary_files;
            plan.drops = planned.drops;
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
    return .{ .ok = plan };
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
        .{ .name = "BOOTX64.EFI", .package_bytes = "x64", .differs = true },
        .{ .name = "BOOTIA32.EFI", .package_bytes = "ia32", .differs = false },
    };
    const conf = conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &efi))).ok;
    try testing.expectEqual(1, plan.efi_updates.len);
    try testing.expectEqualStrings("BOOTX64.EFI", plan.efi_updates[0].name);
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

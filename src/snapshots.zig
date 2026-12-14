const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const build_options = @import("build_options");
const cmdline = @import("cmdline.zig");
const initramfs = @import("initramfs.zig");
const Config = @import("config.zig").Config;
const SkipTypes = @import("config.zig").SkipTypes;
const layout = @import("layout.zig");
const mountinfo = @import("mountinfo.zig");
const limine_conf = @import("limine_conf.zig");
const record = @import("record.zig");
const rollback = @import("rollback.zig");
const snapper = @import("snapper.zig");
const store = @import("store.zig");
const time = @import("time.zig");
const fuzz_support = @import("fuzz_support.zig");

pub const Snapshot = struct {
    num: u32,
    info: ?snapper.Info,
    versions_with_modules: []const []const u8,
};

pub const Live = struct { mountinfo: []const u8, cmdline: []const u8 };

pub const Inactive = enum { not_live_root, no_snapshots_dir, not_btrfs, not_subvolume, other_filesystem, unusable_subvolume_path };
/// What the running system has at `Config.snapshots_dir`.
pub const DirKind = enum { missing, directory, subvolume };
pub const Support = union(enum) { active: struct { subvol_prefix: []const u8 }, off, inactive: Inactive };
/// `replaced_root` holds the path the running root still has after its subvolume was exchanged, until the reboot.
pub const Booted = union(enum) { normal, snapshot: ?u32, replaced_root: []const u8 };
pub const Environment = struct { support: Support, booted: Booted };

pub const snapshot_leaf = "snapshot";

/// The planner looks for it to tell whether limine.conf still has a snapshot's entry.
pub const entry_title_start = "//{d}  ";

fn snapshotNumber(subvol: []const u8, prefix: []const u8) ?u32 {
    const rest = std.mem.trimStart(u8, subvol, "/");
    const wanted = std.mem.trimStart(u8, prefix, "/");
    if (!std.mem.startsWith(u8, rest, wanted)) return null;
    const below = rest[wanted.len..];
    if (wanted.len > 0 and (below.len == 0 or below[0] != '/')) return null;
    var parts = std.mem.splitScalar(u8, std.mem.trimStart(u8, below, "/"), '/');
    const number = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const leaf = parts.next() orelse return null;
    if (!std.mem.eql(u8, leaf, snapshot_leaf) or parts.next() != null) return null;
    return number;
}

/// `snapshots_dir` says what the running system has at `config.snapshots_dir`.
pub fn environment(arena: Allocator, config: Config, live: ?Live, snapshots_dir: DirKind) Allocator.Error!Environment {
    const system = live orelse return .{
        .support = if (config.snapshots == .off) .off else .{ .inactive = .not_live_root },
        .booted = .normal,
    };
    const mounts = try mountinfo.parse(arena, system.mountinfo);
    const snapshots_mount = mountinfo.containing(mounts, config.snapshots_dir);
    const root_mount = mountinfo.containing(mounts, "/");
    const on_btrfs = if (snapshots_mount) |m| std.mem.eql(u8, m.fstype, "btrfs") else false;
    const prefix: ?[]const u8 = if (on_btrfs) try mountinfo.subvolumePath(arena, snapshots_mount.?, config.snapshots_dir) else null;

    const subvol = cmdline.rootflagsSubvol(system.cmdline);
    const from_cmdline = if (prefix != null and subvol != null) snapshotNumber(subvol.?, prefix.?) else null;
    // An overlay root alone is no snapshot boot: some systems run from one. A snapshot entry also adds the overlay
    // parameters.
    const overlay_root = if (root_mount) |m| std.mem.eql(u8, m.fstype, "overlay") else false;
    const overlay = overlay_root and initramfs.isOverlayCmdline(system.cmdline);
    const booted: Booted = if (from_cmdline) |n|
        .{ .snapshot = n }
    else if (overlay)
        .{ .snapshot = null }
    else if (rollback.replacedRoot(mounts, system.cmdline)) |running|
        .{ .replaced_root = running }
    else
        .normal;

    if (config.snapshots == .off) return .{ .support = .off, .booted = booted };
    // Without snapper, /.snapshots does not exist, and on a btrfs root its path would still resolve to the root's
    // file system.
    if (snapshots_dir == .missing) return .{ .support = .{ .inactive = .no_snapshots_dir }, .booted = booted };
    const active_prefix = prefix orelse return .{ .support = .{ .inactive = .not_btrfs }, .booted = booted };
    // An unmounted @snapshots leaves its mount point, a plain directory of the root subvolume.
    if (snapshots_dir == .directory) return .{ .support = .{ .inactive = .not_subvolume }, .booted = booted };
    if (!cmdline.fitsRootflags(active_prefix)) return .{ .support = .{ .inactive = .unusable_subvolume_path }, .booted = booted };
    if (booted != .snapshot) {
        const same = if (root_mount) |r| std.mem.eql(u8, r.dev, snapshots_mount.?.dev) else false;
        if (!same) return .{ .support = .{ .inactive = .other_filesystem }, .booted = booted };
    }
    return .{ .support = .{ .active = .{ .subvol_prefix = active_prefix } }, .booted = booted };
}

/// A file a capture adds to the store; `source` is its name in the ESP root.
pub const NewFile = struct { digest: record.Digest, size: u64, source: []const u8 };
pub const Capture = struct { num: u32, record: record.Record, new_files: []const NewFile };

pub const Input = struct {
    snapshots: []const Snapshot,
    records: []const store.Stored,
    store: []const store.StoreFile,
    captures: []const Capture,
    max_entries: u32,
    reserve: u64,
    free: u64,
    title: []const u8,
    macro_value: []const u8,
    subvol_prefix: []const u8,
    overlay: []const []const u8,
    initramfs: initramfs.Variant = .dracut,
    append: []const u8,
    tz: ?*const std.tz.Tz,
    /// Records removed by hand; the files only they use become unreferenced.
    eliminated: []const u32 = &.{},
    /// Records whose snapshot has no modules for the record's kernel.
    missing_modules: []const u32 = &.{},
    /// Store files whose content does not match their name.
    damaged: []const []const u8 = &.{},
    /// ESP-root files with the digest of a damaged or missing store file; `source` is the ESP-root name.
    restorable: []const NewFile = &.{},
    /// The digests of the kernel files the rollback marker lists, whose store files stay for `rollback --undo`.
    marker_digests: []const record.Digest = &.{},
    /// The store files the current and the new kernels block name, which stay through every phase of the run.
    kernel_names: []const []const u8 = &.{},
    /// The copies of the installed kernels' files that the new kernels block names and the store lacks.
    kernel_new: []const NewFile = &.{},
};

pub const DropReason = enum { snapshot_deleted, no_modules, store_file_missing, store_file_damaged, max_entries, reserve };
/// `had_entry` is false for a record that outlived its entry; only the caller that parsed limine.conf knows.
pub const Drop = struct { num: u32, reason: DropReason, had_entry: bool = true };

pub const Planned = struct {
    kept: []const store.Stored,
    drops: []const Drop,
    delete_store: []const []const u8,
    new_bytes: u64,
    freed_bytes: u64,
    /// The store files a kept record names that a copy from the ESP root restores, in record order.
    restores: []const NewFile,
    /// The damaged files among the restores, deleted in the first phase.
    replace_store: []const []const u8,
    unrendered: []const u32,
    entries: []const u8,
    /// The block without the dropped, the captured and the restored entries, set when the run adds store files while
    /// others are deleted: it is written before the copies so that the freed space is there first.
    interim_entries: ?[]const u8,
};

pub const Outcome = union(enum) {
    ok: Planned,
    capture_refused: struct { num: u32, reason: DropReason, missing: u64 },
    /// The installed kernels' copies do not fit above the reserve even with every snapshot entry pruned.
    kernel_copies_refused: struct { missing: u64 },
};

const description_limit = 60;

const Candidate = struct { stored: store.Stored, is_capture: bool };

fn byNumber(_: void, a: Candidate, b: Candidate) bool {
    return a.stored.num < b.stored.num;
}

fn nameOf(digest: *const record.Digest) []const u8 {
    return digest[0..store.name_len];
}

pub fn findSnapshot(found: []const Snapshot, num: u32) ?Snapshot {
    for (found) |snapshot| {
        if (snapshot.num == num) return snapshot;
    }
    return null;
}

fn digestStored(input: Input, capture: ?Capture, digest: *const record.Digest) bool {
    for (input.store) |f| {
        if (std.mem.eql(u8, f.name, nameOf(digest))) return true;
    }
    const c = capture orelse return false;
    for (c.new_files) |*f| {
        if (std.mem.eql(u8, nameOf(&f.digest), nameOf(digest))) return true;
    }
    return false;
}

fn findCapture(input: Input, num: u32) ?Capture {
    for (input.captures) |c| {
        if (c.num == num) return c;
    }
    return null;
}

fn isReferenced(input: Input, kept: []const Candidate, name: []const u8) bool {
    for (input.marker_digests) |*digest| {
        if (std.mem.eql(u8, nameOf(digest), name)) return true;
    }
    for (input.kernel_names) |kernel_name| {
        if (std.mem.eql(u8, kernel_name, name)) return true;
    }
    for (kept) |*c| {
        if (std.mem.eql(u8, nameOf(&c.stored.record.vmlinuz), name)) return true;
        if (std.mem.eql(u8, nameOf(&c.stored.record.initramfs), name)) return true;
    }
    return false;
}

fn isDamaged(input: Input, name: []const u8) bool {
    for (input.damaged) |damaged| {
        if (std.mem.eql(u8, damaged, name)) return true;
    }
    return false;
}

fn inStore(input: Input, name: []const u8) bool {
    for (input.store) |f| {
        if (std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

fn findRestorable(input: Input, name: []const u8) ?NewFile {
    for (input.restorable) |f| {
        if (std.mem.eql(u8, nameOf(&f.digest), name)) return f;
    }
    return null;
}

const Usability = enum {
    usable,
    restore,
    damaged,
    missing,

    fn unusable(self: Usability) bool {
        return self == .damaged or self == .missing;
    }
};

fn usability(input: Input, digest: *const record.Digest) Usability {
    const name = nameOf(digest);
    const damaged = isDamaged(input, name);
    if (!damaged and inStore(input, name)) return .usable;
    if (findRestorable(input, name) != null) return .restore;
    return if (damaged) .damaged else .missing;
}

fn restoreFiles(arena: Allocator, kept: []const Candidate, input: Input) Allocator.Error![]const NewFile {
    var restores: std.ArrayList(NewFile) = .empty;
    for (kept) |*c| {
        if (c.is_capture) continue;
        for ([_]*const record.Digest{ &c.stored.record.vmlinuz, &c.stored.record.initramfs }) |digest| {
            if (usability(input, digest) != .restore) continue;
            for (restores.items) |other| {
                if (std.mem.eql(u8, nameOf(&other.digest), nameOf(digest))) break;
            } else {
                try restores.append(arena, findRestorable(input, nameOf(digest)).?);
            }
        }
    }
    return restores.items;
}

fn replaceFiles(arena: Allocator, restores: []const NewFile, input: Input) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (restores) |*f| {
        if (isDamaged(input, nameOf(&f.digest))) try names.append(arena, nameOf(&f.digest));
    }
    return names.items;
}

/// Counts what each file of `files` adds to `total`, once per store name across the calls that share `seen`.
fn addNewBytes(arena: Allocator, seen: *std.ArrayList([]const u8), total: *u64, files: []const NewFile) Allocator.Error!void {
    for (files) |*f| {
        const name = nameOf(&f.digest);
        for (seen.items) |other| {
            if (std.mem.eql(u8, other, name)) break;
        } else {
            try seen.append(arena, name);
            total.* += f.size;
        }
    }
}

fn newBytes(arena: Allocator, kept: []const Candidate, input: Input) Allocator.Error!u64 {
    var seen: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    try addNewBytes(arena, &seen, &total, input.kernel_new);
    for (kept) |*c| {
        if (c.is_capture) try addNewBytes(arena, &seen, &total, findCapture(input, c.stored.num).?.new_files);
    }
    try addNewBytes(arena, &seen, &total, try restoreFiles(arena, kept, input));
    return total;
}

fn storeBytes(input: Input, name: []const u8) u64 {
    for (input.store) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.size;
    }
    return 0;
}

fn unreferencedBytes(kept: []const Candidate, input: Input) u64 {
    var total: u64 = 0;
    for (input.store) |f| {
        if (!isReferenced(input, kept, f.name)) total += f.size;
    }
    return total;
}

fn replacedBytes(arena: Allocator, kept: []const Candidate, input: Input) Allocator.Error!u64 {
    var total: u64 = 0;
    for (try replaceFiles(arena, try restoreFiles(arena, kept, input), input)) |name| total += storeBytes(input, name);
    return total;
}

fn addsFiles(kept: []const Candidate, input: Input) bool {
    for (kept) |c| {
        if (c.is_capture and findCapture(input, c.stored.num).?.new_files.len > 0) return true;
    }
    return false;
}

/// The interim block must not name a file that does not exist yet.
fn withoutNewFiles(arena: Allocator, kept: []const Candidate, restores: []const NewFile) Allocator.Error![]const store.Stored {
    var records: std.ArrayList(store.Stored) = .empty;
    next_record: for (kept) |c| {
        if (c.is_capture) continue;
        for (restores) |*f| {
            const name = nameOf(&f.digest);
            if (std.mem.eql(u8, nameOf(&c.stored.record.vmlinuz), name) or std.mem.eql(u8, nameOf(&c.stored.record.initramfs), name)) continue :next_record;
        }
        try records.append(arena, c.stored);
    }
    return records.items;
}

pub fn plan(arena: Allocator, input: Input) Allocator.Error!Outcome {
    var candidates: std.ArrayList(Candidate) = .empty;
    for (input.records) |stored| {
        const replaced = findCapture(input, stored.num) != null or std.mem.findScalar(u32, input.eliminated, stored.num) != null;
        if (!replaced) try candidates.append(arena, .{ .stored = stored, .is_capture = false });
    }
    for (input.captures) |c| {
        try candidates.append(arena, .{ .stored = .{ .num = c.num, .record = c.record }, .is_capture = true });
    }
    std.mem.sort(Candidate, candidates.items, {}, byNumber);

    var drops: std.ArrayList(Drop) = .empty;
    var kept: std.ArrayList(Candidate) = .empty;

    for (candidates.items) |c| {
        if (c.is_capture or findSnapshot(input.snapshots, c.stored.num) != null) {
            try kept.append(arena, c);
        } else {
            try drops.append(arena, .{ .num = c.stored.num, .reason = .snapshot_deleted });
        }
    }

    // Snapshots are read-only, so this catches a record left by an older snapshot whose number snapper reused: its
    // entry would boot the new snapshot with a kernel that has no modules there.
    const existing = kept;
    kept = .empty;
    for (existing.items) |c| {
        if (c.is_capture or std.mem.findScalar(u32, input.missing_modules, c.stored.num) == null) {
            try kept.append(arena, c);
        } else {
            try drops.append(arena, .{ .num = c.stored.num, .reason = .no_modules });
        }
    }

    const present = kept;
    kept = .empty;
    for (present.items) |*c| {
        if (c.is_capture) {
            const capture = findCapture(input, c.stored.num);
            if (!digestStored(input, capture, &c.stored.record.vmlinuz) or !digestStored(input, capture, &c.stored.record.initramfs)) {
                return .{ .capture_refused = .{ .num = c.stored.num, .reason = .store_file_missing, .missing = 0 } };
            }
            try kept.append(arena, c.*);
            continue;
        }
        const kernel_file = usability(input, &c.stored.record.vmlinuz);
        const module_file = usability(input, &c.stored.record.initramfs);
        if (kernel_file.unusable() or module_file.unusable()) {
            const reason: DropReason = if (kernel_file == .damaged or module_file == .damaged) .store_file_damaged else .store_file_missing;
            try drops.append(arena, .{ .num = c.stored.num, .reason = reason });
        } else {
            try kept.append(arena, c.*);
        }
    }

    while (input.max_entries != 0 and kept.items.len > input.max_entries) {
        const oldest = kept.orderedRemove(0);
        if (oldest.is_capture) return .{ .capture_refused = .{ .num = oldest.stored.num, .reason = .max_entries, .missing = 0 } };
        try drops.append(arena, .{ .num = oldest.stored.num, .reason = .max_entries });
    }

    // The installed kernels' copies come before every snapshot entry, so they must fit with all of them pruned.
    const kernel_bytes = try newBytes(arena, &.{}, input);
    if (kernel_bytes > 0) {
        const available = @as(i128, input.free) + unreferencedBytes(&.{}, input) - kernel_bytes;
        if (available < input.reserve) return .{ .kernel_copies_refused = .{ .missing = @intCast(@as(i128, input.reserve) - available) } };
    }

    while (kept.items.len > 0) {
        const freed = unreferencedBytes(kept.items, input) + try replacedBytes(arena, kept.items, input);
        const available = @as(i128, input.free) + freed - try newBytes(arena, kept.items, input);
        if (available >= input.reserve) break;
        const oldest = kept.orderedRemove(0);
        if (oldest.is_capture) {
            const missing: u64 = @intCast(@as(i128, input.reserve) - available);
            return .{ .capture_refused = .{ .num = oldest.stored.num, .reason = .reserve, .missing = missing } };
        }
        try drops.append(arena, .{ .num = oldest.stored.num, .reason = .reserve });
    }

    var delete_store: std.ArrayList([]const u8) = .empty;
    for (input.store) |f| {
        if (!isReferenced(input, kept.items, f.name)) try delete_store.append(arena, f.name);
    }

    const kept_records = try arena.alloc(store.Stored, kept.items.len);
    for (kept.items, kept_records) |c, *out| out.* = c.stored;

    var unrendered: std.ArrayList(u32) = .empty;
    for (kept_records) |stored| {
        const snapshot = findSnapshot(input.snapshots, stored.num);
        if (snapshot == null or snapshot.?.info == null) try unrendered.append(arena, stored.num);
    }

    const restores = try restoreFiles(arena, kept.items, input);
    const replace_store = try replaceFiles(arena, restores, input);
    const adds_files = addsFiles(kept.items, input) or restores.len > 0 or input.kernel_new.len > 0;

    return .{ .ok = .{
        .kept = kept_records,
        .drops = drops.items,
        .delete_store = delete_store.items,
        .new_bytes = try newBytes(arena, kept.items, input),
        .freed_bytes = unreferencedBytes(kept.items, input),
        .restores = restores,
        .replace_store = replace_store,
        .unrendered = unrendered.items,
        .entries = try renderEntries(arena, input, kept_records),
        .interim_entries = if (adds_files and (delete_store.items.len > 0 or replace_store.len > 0))
            try renderEntries(arena, input, try withoutNewFiles(arena, kept.items, restores))
        else
            null,
    } };
}

pub fn skips(skip: SkipTypes, kind: snapper.Kind) bool {
    return switch (kind) {
        .single => skip.single,
        .pre => skip.pre,
        .post => skip.post,
    };
}

/// Null when nothing keeps a capture from giving the snapshot an entry. The snapshot must have been read with its
/// module directories.
pub fn noEntryReason(snapshot: Snapshot, skip: SkipTypes, kernels: []const layout.Kernel) ?[]const u8 {
    const info = snapshot.info orelse return "invalid info.xml";
    if (skips(skip, info.kind)) return "skip_types";
    if (layout.newestCapturable(kernels, snapshot.versions_with_modules) == null) return "no modules for any kernel on the ESP";
    return null;
}

fn renderEntries(arena: Allocator, input: Input, kept: []const store.Stored) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var directory_written = false;
    var i = kept.len;
    while (i > 0) {
        i -= 1;
        const stored = kept[i];
        const info = (findSnapshot(input.snapshots, stored.num) orelse continue).info orelse continue;
        if (!directory_written) {
            const title = try limine_conf.sanitizeLine(arena, input.title);
            out.writer.print("/{s} snapshots\n    comment: read-only root with a RAM overlay, changes are lost at reboot\n", .{title}) catch return error.OutOfMemory;
            directory_written = true;
        }
        try renderEntry(arena, &out.writer, input, stored, info);
    }
    return out.written();
}

fn renderEntry(arena: Allocator, w: *std.Io.Writer, input: Input, stored: store.Stored, info: snapper.Info) Allocator.Error!void {
    const subvol = try std.fmt.allocPrint(arena, "{s}/{d}/snapshot", .{ input.subvol_prefix, stored.num });
    const command_line = try cmdline.snapshotCmdline(arena, input.macro_value, subvol, input.overlay, input.append);
    const label = try describe(arena, info);
    const r = stored.record;
    w.print(entry_title_start, .{stored.num}) catch return error.OutOfMemory;
    time.formatLocal(w, info.date, input.tz) catch return error.OutOfMemory;
    w.print("  {s}\n    comment: snapper snapshot {d} ({s}), kernel {s}\n    protocol: linux\n", .{
        label, stored.num, @tagName(info.kind), r.kernel,
    }) catch return error.OutOfMemory;
    w.print("    path: boot():/{s}/{s}#{s}\n", .{ store.store_dir, nameOf(&r.vmlinuz), &r.vmlinuz }) catch return error.OutOfMemory;
    w.print("    module_path: boot():/{s}/{s}#{s}\n", .{ store.store_dir, nameOf(&r.initramfs), &r.initramfs }) catch return error.OutOfMemory;
    w.print("    cmdline: {s}\n", .{command_line}) catch return error.OutOfMemory;
}

fn describe(arena: Allocator, info: snapper.Info) Allocator.Error![]const u8 {
    const clean = try limine_conf.sanitizeLine(arena, info.description orelse "");
    const cut = std.mem.trimEnd(u8, clean[0..cutAtCodePoints(clean, description_limit)], " ");
    return if (cut.len == 0) @tagName(info.kind) else cut;
}

// Invalid UTF-8 counts byte by byte, so the cut never splits a valid sequence.
fn cutAtCodePoints(text: []const u8, limit: usize) usize {
    var end: usize = 0;
    var count: usize = 0;
    while (end < text.len and count < limit) : (count += 1) {
        const length = std.unicode.utf8ByteSequenceLength(text[end]) catch 1;
        const valid = end + length <= text.len and std.unicode.utf8ValidateSlice(text[end..][0..length]);
        end += if (valid) length else 1;
    }
    return end;
}

const mib = 1024 * 1024;
const base_cmdline = "root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@ rw loglevel=4";

fn rep(comptime c: u8, comptime n: usize) [n]u8 {
    return @splat(c);
}

fn digestOf(c: u8) record.Digest {
    return @splat(c);
}

const store_names: [26][32]u8 = blk: {
    var names: [26][32]u8 = undefined;
    for (&names, 0..) |*name, i| name.* = rep('a' + i, 32);
    break :blk names;
};

fn storeName(c: u8) []const u8 {
    return &store_names[c - 'a'];
}

fn storedRecord(num: u32, vmlinuz: u8, initramfs_digest: u8) store.Stored {
    return .{ .num = num, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digestOf(vmlinuz), .initramfs = digestOf(initramfs_digest) } };
}

fn snap(num: u32, description: ?[]const u8) Snapshot {
    return .{
        .num = num,
        .info = .{ .num = num, .kind = .single, .date = 1796697420, .description = description, .pre_num = null },
        .versions_with_modules = &.{"6.18.67_1"},
    };
}

fn file(c: u8, size: u64) store.StoreFile {
    return .{ .name = storeName(c), .size = size };
}

fn newFile(c: u8, size: u64) NewFile {
    return .{ .digest = digestOf(c), .size = size, .source = "vmlinuz-6.18.67_1" };
}

fn baseInput(snaps: []const Snapshot, records: []const store.Stored, files: []const store.StoreFile) Input {
    return .{
        .snapshots = snaps,
        .records = records,
        .store = files,
        .captures = &.{},
        .max_entries = 10,
        .reserve = 0,
        .free = 1024 * mib,
        .title = "Example Linux",
        .macro_value = base_cmdline,
        .subvol_prefix = "/@snapshots",
        .overlay = &.{"rd.overlay=1"},
        .append = "",
        .tz = null,
    };
}

fn dropNums(drops: []const Drop) ![]u32 {
    const nums = try testing.allocator.alloc(u32, drops.len);
    for (drops, nums) |drop, *num| num.* = drop.num;
    return nums;
}

fn expectDrops(expected: []const u32, expected_reason: DropReason, planned: Planned) !void {
    const nums = try dropNums(planned.drops);
    defer testing.allocator.free(nums);
    try testing.expectEqualSlices(u32, expected, nums);
    for (planned.drops) |drop| try testing.expectEqual(expected_reason, drop.reason);
}

fn planOk(arena: Allocator, in: Input) !Planned {
    return (try plan(arena, in)).ok;
}

test "the spec's block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var zone = try time.loadTestZone(testing.allocator, build_options.testdata_dir ++ "/tz/Asia-Tokyo");
    defer zone.deinit();
    const snaps = [_]Snapshot{snap(4, "before nvidia update")};
    const records = [_]store.Stored{storedRecord(4, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 10), file('b', 10) };
    var in = baseInput(&snaps, &records, &files);
    in.tz = &zone;
    const planned = try planOk(arena_state.allocator(), in);
    const expected =
        "/Example Linux snapshots\n" ++
        "    comment: read-only root with a RAM overlay, changes are lost at reboot\n" ++
        "//4  2026-12-08 11:37  before nvidia update\n" ++
        "    comment: snapper snapshot 4 (single), kernel 6.18.67_1\n" ++
        "    protocol: linux\n" ++
        "    path: boot():/limen/store/" ++ rep('a', 32) ++ "#" ++ rep('a', 128) ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ rep('b', 32) ++ "#" ++ rep('b', 128) ++ "\n" ++
        "    cmdline: root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/4/snapshot rw loglevel=4 rd.overlay=1\n";
    try testing.expectEqualStrings(expected, planned.entries);
}

test "newest entries come first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'b') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const planned = try planOk(arena_state.allocator(), baseInput(&snaps, &records, &files));
    const two = std.mem.find(u8, planned.entries, "//2  ").?;
    const one = std.mem.find(u8, planned.entries, "//1  ").?;
    try testing.expect(two < one);
}

test "no records render nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const planned = try planOk(arena_state.allocator(), baseInput(&.{}, &.{}, &.{}));
    try testing.expectEqualStrings("", planned.entries);
    try testing.expectEqual(0, planned.kept.len);
}

test "deleted snapshots are dropped and their files collected" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(2, null)};
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'c') };
    const files = [_]store.StoreFile{ file('a', 5), file('b', 7), file('c', 11) };
    const planned = try planOk(arena_state.allocator(), baseInput(&snaps, &records, &files));
    try expectDrops(&.{1}, .snapshot_deleted, planned);
    try testing.expectEqual(1, planned.delete_store.len);
    try testing.expectEqualStrings(storeName('b'), planned.delete_store[0]);
    try testing.expectEqual(7, planned.freed_bytes);
    try testing.expectEqual(1, planned.kept.len);
}

test "a missing store file drops its record" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'c') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const planned = try planOk(arena_state.allocator(), baseInput(&snaps, &records, &files));
    try expectDrops(&.{2}, .store_file_missing, planned);
}

test "a record whose snapshot lacks its kernel's modules is dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null), snap(3, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'c'), storedRecord(3, 'a', 'b') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('c', 5) };
    var in = baseInput(&snaps, &records, &files);
    in.missing_modules = &.{2};
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{2}, .no_modules, planned);
    try testing.expectEqual(2, planned.kept.len);
    try testing.expectEqualStrings(storeName('c'), planned.delete_store[0]);
    try testing.expect(std.mem.find(u8, planned.entries, "//2  ") == null);
}

test "a capture replaces a record whose snapshot lacks its kernel's modules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(2, null)};
    const records = [_]store.Stored{storedRecord(2, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const captures = [_]Capture{.{ .num = 2, .record = storedRecord(2, 'a', 'b').record, .new_files = &.{} }};
    var in = baseInput(&snaps, &records, &files);
    in.captures = &captures;
    in.missing_modules = &.{2};
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(0, planned.drops.len);
    try testing.expectEqual(1, planned.kept.len);
}

test "max_entries drops the oldest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null), snap(3, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'b'), storedRecord(3, 'a', 'b') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    var in = baseInput(&snaps, &records, &files);
    in.max_entries = 2;
    try expectDrops(&.{1}, .max_entries, try planOk(arena_state.allocator(), in));
    in.max_entries = 0;
    const unlimited = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(0, unlimited.drops.len);
    try testing.expectEqual(3, unlimited.kept.len);
}

fn reserveFixture(snaps: *[4]Snapshot, records: *[4]store.Stored, files: *[8]store.StoreFile) void {
    for (0..4) |i| {
        const n: u32 = @intCast(i + 1);
        snaps[i] = snap(n, null);
        records[i] = storedRecord(n, @intCast('a' + i * 2), @intCast('b' + i * 2));
        files[i * 2] = file(@intCast('a' + i * 2), 50 * mib);
        files[i * 2 + 1] = file(@intCast('b' + i * 2), 50 * mib);
    }
}

test "the reserve drops the oldest until it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var snaps: [4]Snapshot = undefined;
    var records: [4]store.Stored = undefined;
    var files: [8]store.StoreFile = undefined;
    reserveFixture(&snaps, &records, &files);
    var in = baseInput(&snaps, &records, &files);
    in.free = 100 * mib;
    in.reserve = 262 * mib;
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{ 1, 2 }, .reserve, planned);
    try testing.expectEqual(4, planned.delete_store.len);
    try testing.expectEqual(200 * mib, planned.freed_bytes);
}

test "a capture the reserve would drop is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{storedRecord(1, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 50 * mib), file('b', 50 * mib) };
    const new_files = [_]NewFile{ newFile('c', 60 * mib), newFile('d', 60 * mib) };
    const captures = [_]Capture{.{ .num = 2, .record = storedRecord(2, 'c', 'd').record, .new_files = &new_files }};
    var in = baseInput(&snaps, &records, &files);
    in.captures = &captures;
    in.free = 100 * mib;
    in.reserve = 200 * mib;
    const outcome = try plan(arena_state.allocator(), in);
    try testing.expectEqual(2, outcome.capture_refused.num);
    try testing.expectEqual(DropReason.reserve, outcome.capture_refused.reason);
    // 100 + 100 (old record's files) - 120 (new files) = 80 of 200 MiB
    try testing.expectEqual(120 * mib, outcome.capture_refused.missing);
}

test "a capture that fits is planned with its new bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(2, null)};
    const new_files = [_]NewFile{ newFile('c', 10 * mib), newFile('d', 20 * mib) };
    const captures = [_]Capture{.{ .num = 2, .record = storedRecord(2, 'c', 'd').record, .new_files = &new_files }};
    var in = baseInput(&snaps, &.{}, &.{});
    in.captures = &captures;
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(30 * mib, planned.new_bytes);
    try testing.expectEqual(1, planned.kept.len);
    try testing.expect(std.mem.find(u8, planned.entries, "//2  ") != null);
}

test "a capture older than max_entries is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null), snap(3, null) };
    const records = [_]store.Stored{ storedRecord(2, 'a', 'b'), storedRecord(3, 'a', 'b') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const captures = [_]Capture{.{ .num = 1, .record = storedRecord(1, 'a', 'b').record, .new_files = &.{} }};
    var in = baseInput(&snaps, &records, &files);
    in.captures = &captures;
    in.max_entries = 2;
    const outcome = try plan(arena_state.allocator(), in);
    try testing.expectEqual(1, outcome.capture_refused.num);
    try testing.expectEqual(DropReason.max_entries, outcome.capture_refused.reason);
}

test "captures sharing a new file count it once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(5, null), snap(6, null) };
    const new_files = [_]NewFile{ newFile('c', 10 * mib), newFile('d', 20 * mib) };
    const captures = [_]Capture{
        .{ .num = 5, .record = storedRecord(5, 'c', 'd').record, .new_files = &new_files },
        .{ .num = 6, .record = storedRecord(6, 'c', 'd').record, .new_files = &new_files },
    };
    var in = baseInput(&snaps, &.{}, &.{});
    in.captures = &captures;
    in.free = 30 * mib;
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(30 * mib, planned.new_bytes);
    try testing.expectEqual(2, planned.kept.len);
}

test "an eliminated record goes with the files only it used" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'c') };
    const files = [_]store.StoreFile{ file('a', 5), file('b', 7), file('c', 11) };
    var in = baseInput(&snaps, &records, &files);
    in.eliminated = &.{1};
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(0, planned.drops.len);
    try testing.expectEqual(1, planned.kept.len);
    try testing.expectEqual(2, planned.kept[0].num);
    try testing.expectEqual(1, planned.delete_store.len);
    try testing.expectEqualStrings(storeName('b'), planned.delete_store[0]);
    try testing.expectEqual(7, planned.freed_bytes);
    try testing.expect(std.mem.find(u8, planned.entries, "//1  ") == null);
}

test "a capture that adds files while others are deleted renders the block without both first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(2, null), snap(3, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'e', 'f') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('e', 1), file('f', 1) };
    const new_files = [_]NewFile{ newFile('c', 1), newFile('d', 1) };
    const captures = [_]Capture{.{ .num = 3, .record = storedRecord(3, 'c', 'd').record, .new_files = &new_files }};
    var in = baseInput(&snaps, &records, &files);
    in.captures = &captures;
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{1}, .snapshot_deleted, planned);
    const interim = planned.interim_entries.?;
    try testing.expect(std.mem.find(u8, interim, "//2  ") != null);
    try testing.expect(std.mem.find(u8, interim, "//3  ") == null);
    try testing.expect(std.mem.find(u8, planned.entries, "//3  ") != null);
}

test "one phase is enough when a capture adds no files or nothing is deleted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snaps = [_]Snapshot{ snap(2, null), snap(3, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'e', 'f') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('e', 1), file('f', 1) };
    const shared = [_]Capture{.{ .num = 3, .record = storedRecord(3, 'e', 'f').record, .new_files = &.{} }};
    var in = baseInput(&snaps, &records, &files);
    in.captures = &shared;
    try testing.expect((try planOk(arena, in)).interim_entries == null);

    const new_files = [_]NewFile{ newFile('c', 1), newFile('d', 1) };
    const adding = [_]Capture{.{ .num = 3, .record = storedRecord(3, 'c', 'd').record, .new_files = &new_files }};
    var nothing_deleted = baseInput(&snaps, records[1..], files[2..]);
    nothing_deleted.captures = &adding;
    try testing.expect((try planOk(arena, nothing_deleted)).interim_entries == null);
}

test "a damaged store file that an ESP file can restore keeps its record" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'd') };
    const files = [_]store.StoreFile{ file('a', 5), file('b', 7), file('c', 1), file('d', 1) };
    const restorable = [_]NewFile{newFile('b', 7)};
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('b')};
    in.restorable = &restorable;
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(0, planned.drops.len);
    try testing.expectEqual(2, planned.kept.len);
    try testing.expectEqual(1, planned.restores.len);
    try testing.expectEqualStrings(storeName('b'), planned.restores[0].digest[0..32]);
    try testing.expectEqual(1, planned.replace_store.len);
    try testing.expectEqualStrings(storeName('b'), planned.replace_store[0]);
    try testing.expectEqual(0, planned.delete_store.len);
    const interim = planned.interim_entries.?;
    try testing.expect(std.mem.find(u8, interim, "//2  ") != null);
    try testing.expect(std.mem.find(u8, interim, "//1  ") == null);
    try testing.expect(std.mem.find(u8, planned.entries, "//1  ") != null);
}

test "a damaged store file that no ESP file can restore drops its record as damaged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'a', 'c') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('c', 1) };
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('c')};
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{2}, .store_file_damaged, planned);
    try testing.expectEqual(1, planned.delete_store.len);
    try testing.expectEqualStrings(storeName('c'), planned.delete_store[0]);
    try testing.expectEqual(0, planned.restores.len);
    try testing.expectEqual(0, planned.replace_store.len);
    try testing.expect(planned.interim_entries == null);
}

test "a missing store file that an ESP file can restore is copied in one phase" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(1, null)};
    const records = [_]store.Stored{storedRecord(1, 'a', 'b')};
    const files = [_]store.StoreFile{file('a', 1)};
    const restorable = [_]NewFile{newFile('b', 4)};
    var in = baseInput(&snaps, &records, &files);
    in.restorable = &restorable;
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(1, planned.kept.len);
    try testing.expectEqual(1, planned.restores.len);
    try testing.expectEqual(0, planned.replace_store.len);
    try testing.expect(planned.interim_entries == null);
    try testing.expectEqual(4, planned.new_bytes);
}

test "a record with a damaged file and a missing one drops as damaged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(1, null)};
    const records = [_]store.Stored{storedRecord(1, 'a', 'b')};
    const files = [_]store.StoreFile{file('a', 1)};
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('a')};
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{1}, .store_file_damaged, planned);
}

test "a damaged file two records share is restored once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'b') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('c', 1) };
    const restorable = [_]NewFile{newFile('b', 1)};
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('b')};
    in.restorable = &restorable;
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(1, planned.restores.len);
    try testing.expectEqual(1, planned.replace_store.len);
    const interim = planned.interim_entries.?;
    try testing.expect(std.mem.find(u8, interim, "//1  ") == null);
    try testing.expect(std.mem.find(u8, interim, "//2  ") == null);
}

test "a damaged file shared with a dropped record is still restored for the kept one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(2, null)};
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'b') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('c', 1) };
    const restorable = [_]NewFile{newFile('b', 1)};
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('b')};
    in.restorable = &restorable;
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{1}, .snapshot_deleted, planned);
    try testing.expectEqual(1, planned.restores.len);
    try testing.expectEqual(1, planned.delete_store.len);
    try testing.expectEqualStrings(storeName('a'), planned.delete_store[0]);
    try testing.expectEqual(1, planned.replace_store.len);
    try testing.expectEqualStrings(storeName('b'), planned.replace_store[0]);
}

test "a record dropped for another reason is not restored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(2, null)};
    const records = [_]store.Stored{storedRecord(1, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const restorable = [_]NewFile{newFile('b', 1)};
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('b')};
    in.restorable = &restorable;
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{1}, .snapshot_deleted, planned);
    try testing.expectEqual(0, planned.restores.len);
    try testing.expectEqual(2, planned.delete_store.len);
    try testing.expectEqualStrings(storeName('a'), planned.delete_store[0]);
    try testing.expectEqualStrings(storeName('b'), planned.delete_store[1]);
}

test "a restore counts as new bytes and the damaged file as freed in the reserve" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'd') };
    const files = [_]store.StoreFile{ file('a', 5), file('b', 3), file('c', 1), file('d', 1) };
    const restorable = [_]NewFile{newFile('b', 7)};
    var in = baseInput(&snaps, &records, &files);
    in.damaged = &.{storeName('b')};
    in.restorable = &restorable;
    in.free = 100;

    in.reserve = 96;
    const fits = try planOk(arena, in);
    try testing.expectEqual(0, fits.drops.len);
    try testing.expectEqual(1, fits.restores.len);

    in.reserve = 97;
    const short = try planOk(arena, in);
    try expectDrops(&.{1}, .reserve, short);
    try testing.expectEqual(0, short.restores.len);
    try testing.expectEqual(2, short.delete_store.len);
    try testing.expectEqualStrings(storeName('a'), short.delete_store[0]);
    try testing.expectEqualStrings(storeName('b'), short.delete_store[1]);
}

test "store files the kernels block names are kept and not counted as freed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(2, null)};
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'd') };
    const files = [_]store.StoreFile{ file('a', 5), file('b', 7), file('c', 1), file('d', 1), file('e', 11) };
    var in = baseInput(&snaps, &records, &files);
    in.kernel_names = &.{ storeName('b'), storeName('e') };
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{1}, .snapshot_deleted, planned);
    try testing.expectEqual(1, planned.delete_store.len);
    try testing.expectEqualStrings(storeName('a'), planned.delete_store[0]);
    try testing.expectEqual(5, planned.freed_bytes);
}

test "the kernel copies are refused when even pruning every entry leaves too little room" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{ snap(1, null), snap(2, null) };
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'd') };
    const files = [_]store.StoreFile{ file('a', 10 * mib), file('b', 10 * mib), file('c', 10 * mib), file('d', 10 * mib), file('e', 5 * mib) };
    const kernel_new = [_]NewFile{ newFile('f', 30 * mib), newFile('g', 30 * mib) };
    var in = baseInput(&snaps, &records, &files);
    in.kernel_names = &.{ storeName('e'), storeName('f'), storeName('g') };
    in.kernel_new = &kernel_new;
    in.free = 50 * mib;
    in.reserve = 70 * mib;
    // 50 free + 40 of the records' files - 60 of new copies = 30 of 70 MiB, the kernels' own file e stays.
    const outcome = try plan(arena_state.allocator(), in);
    try testing.expectEqual(40 * mib, outcome.kernel_copies_refused.missing);

    in.reserve = 30 * mib;
    const fits = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{ 1, 2 }, .reserve, fits);
    try testing.expectEqual(4, fits.delete_store.len);
    try testing.expectEqual(60 * mib, fits.new_bytes);
}

test "snapshot entries are pruned before the kernel copies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var snaps: [4]Snapshot = undefined;
    var records: [4]store.Stored = undefined;
    var files: [8]store.StoreFile = undefined;
    reserveFixture(&snaps, &records, &files);
    const kernel_new = [_]NewFile{ newFile('y', 30 * mib), newFile('z', 30 * mib) };
    var in = baseInput(&snaps, &records, &files);
    in.kernel_names = &.{ storeName('y'), storeName('z') };
    in.kernel_new = &kernel_new;
    in.free = 100 * mib;
    in.reserve = 100 * mib;
    // Each pruned entry frees its two 50 MiB files: 100 + 100 - 60 holds the reserve after the first.
    const planned = try planOk(arena_state.allocator(), in);
    try expectDrops(&.{1}, .reserve, planned);
    try testing.expectEqual(60 * mib, planned.new_bytes);
}

test "kernel copies a capture shares count once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(5, null)};
    const new_files = [_]NewFile{ newFile('c', 10 * mib), newFile('d', 20 * mib) };
    const captures = [_]Capture{.{ .num = 5, .record = storedRecord(5, 'c', 'd').record, .new_files = &new_files }};
    const kernel_new = [_]NewFile{ newFile('c', 10 * mib), newFile('d', 20 * mib), newFile('e', 4 * mib) };
    var in = baseInput(&snaps, &.{}, &.{});
    in.captures = &captures;
    in.kernel_names = &.{ storeName('c'), storeName('d'), storeName('e') };
    in.kernel_new = &kernel_new;
    in.free = 34 * mib;
    const planned = try planOk(arena_state.allocator(), in);
    try testing.expectEqual(34 * mib, planned.new_bytes);
    try testing.expectEqual(1, planned.kept.len);
    try testing.expectEqual(0, planned.drops.len);
}

test "kernel copies that land while other store files go need two phases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snaps = [_]Snapshot{snap(2, null)};
    const records = [_]store.Stored{ storedRecord(1, 'a', 'b'), storedRecord(2, 'c', 'd') };
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1), file('c', 1), file('d', 1) };
    const kernel_new = [_]NewFile{newFile('e', 1)};
    var in = baseInput(&snaps, &records, &files);
    in.kernel_names = &.{storeName('e')};
    in.kernel_new = &kernel_new;
    const planned = try planOk(arena, in);
    const interim = planned.interim_entries.?;
    try testing.expect(std.mem.find(u8, interim, "//2  ") != null);

    var nothing_deleted = baseInput(&snaps, records[1..], files[2..]);
    nothing_deleted.kernel_names = &.{storeName('e')};
    nothing_deleted.kernel_new = &kernel_new;
    try testing.expect((try planOk(arena, nothing_deleted)).interim_entries == null);
}

test "invalid metadata keeps the record without an entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{.{ .num = 5, .info = null, .versions_with_modules = &.{} }};
    const records = [_]store.Stored{storedRecord(5, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const planned = try planOk(arena_state.allocator(), baseInput(&snaps, &records, &files));
    try testing.expectEqualSlices(u32, &.{5}, planned.unrendered);
    try testing.expectEqual(0, planned.drops.len);
    try testing.expectEqual(1, planned.kept.len);
    try testing.expectEqualStrings("", planned.entries);
}

fn descriptionEntry(arena: Allocator, description: []const u8) ![]const u8 {
    const snaps = [_]Snapshot{snap(1, description)};
    const records = [_]store.Stored{storedRecord(1, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const planned = try planOk(arena, baseInput(&snaps, &records, &files));
    const start = std.mem.find(u8, planned.entries, "//1  ").?;
    const line = planned.entries[start..];
    return line[0..std.mem.findScalar(u8, line, '\n').?];
}

test "descriptions are cut at a code point" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cut = try descriptionEntry(a, rep('a', 59) ++ "é" ++ "more text");
    try testing.expectStringEndsWith(cut, rep('a', 59) ++ "é");
    const split = try descriptionEntry(a, rep('a', 60) ++ "é");
    try testing.expectStringEndsWith(split, &rep('a', 60));
    const spaced = try descriptionEntry(a, "one\ntwo\tthree");
    try testing.expectStringEndsWith(spaced, "one two three");
}

test "an invalid lead byte counts as one code point" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const lone = try descriptionEntry(a, rep('a', 59) ++ "\xc3" ++ "bcd");
    try testing.expectStringEndsWith(lone, rep('a', 59) ++ "\xc3");
    const truncated = try descriptionEntry(a, rep('a', 58) ++ "\xe2\x82" ++ "bcd");
    try testing.expectStringEndsWith(truncated, rep('a', 58) ++ "\xe2\x82");
}

test "no description shows the type" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const snaps = [_]Snapshot{snap(1, null)};
    const records = [_]store.Stored{storedRecord(1, 'a', 'b')};
    const files = [_]store.StoreFile{ file('a', 1), file('b', 1) };
    const planned = try planOk(arena_state.allocator(), baseInput(&snaps, &records, &files));
    try testing.expect(std.mem.find(u8, planned.entries, "02:37 UTC  single\n") != null);
}

test "planning twice is stable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var snaps: [4]Snapshot = undefined;
    var records: [4]store.Stored = undefined;
    var files: [8]store.StoreFile = undefined;
    reserveFixture(&snaps, &records, &files);
    var in = baseInput(snaps[1..], &records, &files);
    in.free = 100 * mib;
    in.reserve = 262 * mib;
    in.max_entries = 3;
    const first = try planOk(a, in);
    try testing.expect(first.drops.len > 0);
    var remaining: std.ArrayList(store.StoreFile) = .empty;
    for (files) |f| {
        const deleted = for (first.delete_store) |name| {
            if (std.mem.eql(u8, name, f.name)) break true;
        } else false;
        if (!deleted) try remaining.append(a, f);
    }
    in.records = first.kept;
    in.store = remaining.items;
    in.free += first.freed_bytes;
    const second = try planOk(a, in);
    try testing.expectEqual(0, second.drops.len);
    try testing.expectEqual(0, second.delete_store.len);
    try testing.expectEqualStrings(first.entries, second.entries);
}

test "why a snapshot gets no entry" {
    const esp_file: layout.EspFile = .{ .name = "x", .size = 1 };
    const kernels = [_]layout.Kernel{.{ .version = "6.18.67_1", .vmlinuz = esp_file, .initramfs = esp_file }};
    const skip_pre: SkipTypes = .{ .pre = true };
    var pre = snap(2, null);
    pre.info.?.kind = .pre;
    try testing.expectEqualStrings("skip_types", noEntryReason(pre, skip_pre, &kernels).?);
    try testing.expect(noEntryReason(pre, .{}, &kernels) == null);
    var old = snap(3, null);
    old.versions_with_modules = &.{"6.12.68_1"};
    try testing.expectEqualStrings("no modules for any kernel on the ESP", noEntryReason(old, .{}, &kernels).?);
    const invalid: Snapshot = .{ .num = 4, .info = null, .versions_with_modules = &.{} };
    try testing.expectEqualStrings("invalid info.xml", noEntryReason(invalid, .{}, &kernels).?);
}

const flat_mountinfo =
    \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
    \\33 28 259:6 / /boot rw,relatime - vfat /dev/nvme1n1p1 rw,utf8
    \\35 28 0:26 /@snapshots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=259,subvol=/@snapshots
    \\
;
const nested_mountinfo =
    \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
    \\
;
const ext4_snapshots_mountinfo =
    \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
    \\40 28 8:1 / /.snapshots rw - ext4 /dev/sda1 rw
    \\
;
const other_device_mountinfo =
    \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
    \\35 28 0:30 /@snapshots /.snapshots rw,noatime - btrfs /dev/sdb1 rw,subvolid=259,subvol=/@snapshots
    \\
;
const overlay_mountinfo =
    \\28 1 0:50 / / rw - overlay overlay rw,lowerdir=/a,upperdir=/b
    \\35 28 0:26 /@snapshots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=259,subvol=/@snapshots
    \\
;
const normal_cmdline = "root=UUID=x rw\n";

fn expectPrefix(expected: []const u8, env: Environment) !void {
    try testing.expectEqualStrings(expected, env.support.active.subvol_prefix);
}

test "environment derives the snapshot subvolume prefix from the layout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const flat = try environment(arena, .{}, .{ .mountinfo = flat_mountinfo, .cmdline = normal_cmdline }, .subvolume);
    try expectPrefix("/@snapshots", flat);
    try testing.expectEqual(Booted.normal, flat.booted);
    try expectPrefix("/@/.snapshots", try environment(arena, .{}, .{ .mountinfo = nested_mountinfo, .cmdline = normal_cmdline }, .subvolume));
}

test "environment reports why support is inactive" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ext4 = try environment(arena, .{}, .{ .mountinfo = ext4_snapshots_mountinfo, .cmdline = normal_cmdline }, .subvolume);
    try testing.expectEqual(Support{ .inactive = .not_btrfs }, ext4.support);
    const other = try environment(arena, .{}, .{ .mountinfo = other_device_mountinfo, .cmdline = normal_cmdline }, .subvolume);
    try testing.expectEqual(Support{ .inactive = .other_filesystem }, other.support);
    const off = try environment(arena, .{ .snapshots = .off }, .{ .mountinfo = flat_mountinfo, .cmdline = normal_cmdline }, .subvolume);
    try testing.expectEqual(Support.off, off.support);
    const off_without_live = try environment(arena, .{ .snapshots = .off }, null, .subvolume);
    try testing.expectEqual(Support.off, off_without_live.support);
    const not_live = try environment(arena, .{}, null, .subvolume);
    try testing.expectEqual(Support{ .inactive = .not_live_root }, not_live.support);
    try testing.expectEqual(Booted.normal, not_live.booted);
}

test "a snapshots directory that is no subvolume leaves support inactive" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try environment(arena, .{}, .{ .mountinfo = flat_mountinfo, .cmdline = normal_cmdline }, .directory);
    try testing.expectEqual(Support{ .inactive = .not_subvolume }, plain.support);
    const ext4 = try environment(arena, .{}, .{ .mountinfo = ext4_snapshots_mountinfo, .cmdline = normal_cmdline }, .directory);
    try testing.expectEqual(Support{ .inactive = .not_btrfs }, ext4.support);
    const missing = try environment(arena, .{}, .{ .mountinfo = flat_mountinfo, .cmdline = normal_cmdline }, .missing);
    try testing.expectEqual(Support{ .inactive = .no_snapshots_dir }, missing.support);
    try expectPrefix("/@snapshots", try environment(arena, .{}, .{ .mountinfo = flat_mountinfo, .cmdline = normal_cmdline }, .subvolume));
}

test "a snapshots subvolume path a boot entry can't carry leaves support inactive" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spaced_mountinfo =
        \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
        \\33 28 259:6 / /boot rw,relatime - vfat /dev/nvme1n1p1 rw,utf8
        \\35 28 0:26 /@snap\040shots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=259,subvol=/@snapshots
        \\
    ;
    const comma_mountinfo =
        \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
        \\33 28 259:6 / /boot rw,relatime - vfat /dev/nvme1n1p1 rw,utf8
        \\35 28 0:26 /@snap,shots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=259,subvol=/@snapshots
        \\
    ;
    for ([_][]const u8{ spaced_mountinfo, comma_mountinfo }) |m| {
        const env = try environment(arena, .{}, .{ .mountinfo = m, .cmdline = normal_cmdline }, .subvolume);
        try testing.expectEqual(Support{ .inactive = .unusable_subvolume_path }, env.support);
    }
}

test "environment without the snapshots directory leaves support inactive" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // On a btrfs root without snapper, /.snapshots is no mount of its own and lies on the root's file system.
    const nested = try environment(arena, .{}, .{ .mountinfo = nested_mountinfo, .cmdline = normal_cmdline }, .missing);
    try testing.expectEqual(Support{ .inactive = .no_snapshots_dir }, nested.support);
    try testing.expectEqual(Booted.normal, nested.booted);
    const off = try environment(arena, .{ .snapshots = .off }, .{ .mountinfo = nested_mountinfo, .cmdline = normal_cmdline }, .missing);
    try testing.expectEqual(Support.off, off.support);
    const cmd = "root=UUID=x rootflags=subvol=/@snapshots/4/snapshot rw rd.overlay=1\n";
    const booted = try environment(arena, .{}, .{ .mountinfo = overlay_mountinfo, .cmdline = cmd }, .missing);
    try testing.expectEqual(Booted{ .snapshot = 4 }, booted.booted);
}

test "a normal boot whose root subvolume was exchanged is the replaced-root state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts =
        \\28 1 0:26 /@.old / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@.old
        \\35 28 0:26 /@snapshots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=259,subvol=/@snapshots
        \\
    ;
    const env = try environment(arena_state.allocator(), .{}, .{ .mountinfo = mounts, .cmdline = "root=UUID=x rootflags=subvol=/@ rw\n" }, .subvolume);
    try testing.expectEqualStrings("/@.old", env.booted.replaced_root);
    try expectPrefix("/@snapshots", env);
}

test "a root named without a slash is a normal boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const env = try environment(arena_state.allocator(), .{}, .{ .mountinfo = nested_mountinfo, .cmdline = "root=UUID=x rootflags=subvol=@ rw\n" }, .missing);
    try testing.expectEqual(Booted.normal, env.booted);
}

test "environment detects a snapshot boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cmd = "root=UUID=x rootflags=subvol=/@snapshots/4/snapshot rw rd.overlay=1";
    const booted = try environment(arena, .{}, .{ .mountinfo = overlay_mountinfo, .cmdline = cmd }, .subvolume);
    try expectPrefix("/@snapshots", booted);
    try testing.expectEqual(Booted{ .snapshot = 4 }, booted.booted);
    const unknown = try environment(arena, .{}, .{ .mountinfo = overlay_mountinfo, .cmdline = "root=UUID=x rw rd.overlay=1\n" }, .subvolume);
    try testing.expectEqual(Booted{ .snapshot = null }, unknown.booted);
}

test "an overlay root with systemd.volatile is a snapshot boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cmd = "root=UUID=x rootflags=subvol=/@ rw systemd.volatile=overlay\n";
    const env = try environment(arena_state.allocator(), .{}, .{ .mountinfo = overlay_mountinfo, .cmdline = cmd }, .subvolume);
    try testing.expectEqual(Booted{ .snapshot = null }, env.booted);
}

test "an overlay root counts as a snapshot boot only with the overlay parameters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try environment(arena, .{}, .{ .mountinfo = overlay_mountinfo, .cmdline = normal_cmdline }, .subvolume);
    try testing.expectEqual(Booted.normal, plain.booted);
    const lookalike = try environment(arena, .{}, .{ .mountinfo = overlay_mountinfo, .cmdline = "root=UUID=x rw rd.overlay=10\n" }, .subvolume);
    try testing.expectEqual(Booted.normal, lookalike.booted);
    // With the nested layout, /.snapshots is inside the overlay, so only the overlay says that a snapshot is booted.
    const nested_overlay = "28 1 0:50 / / rw - overlay overlay rw,lowerdir=/a,upperdir=/b\n";
    const nested = try environment(arena, .{}, .{
        .mountinfo = nested_overlay,
        .cmdline = "root=UUID=x rootflags=subvol=/@/.snapshots/4/snapshot rw rd.overlay=1\n",
    }, .subvolume);
    try testing.expectEqual(Booted{ .snapshot = null }, nested.booted);
}

test "environment ignores the trailing newline of /proc/cmdline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cmd = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n";
    const booted = try environment(arena, .{}, .{ .mountinfo = flat_mountinfo, .cmdline = cmd }, .subvolume);
    try testing.expectEqual(Booted{ .snapshot = 4 }, booted.booted);
}

test "a subvolume that only starts with the snapshots prefix is not a snapshot" {
    try testing.expectEqual(@as(?u32, null), snapshotNumber("/@snapshots4/snapshot", "/@snapshots"));
    try testing.expectEqual(@as(?u32, 4), snapshotNumber("/@snapshots/4/snapshot", "/@snapshots"));
    try testing.expectEqual(@as(?u32, 4), snapshotNumber("/4/snapshot", "/"));
}

test "fuzz: a plan keeps the kernels' store files and only records whose files are intact or restored, with no interim entry for them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzRestorePlan, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn drawSize(smith: *testing.Smith) u64 {
    return smith.valueRangeAtMost(u64, 0, 1 << 32);
}

fn fuzzRestorePlan(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const letters = "abcde";
    var snaps: std.ArrayList(Snapshot) = .empty;
    var records: std.ArrayList(store.Stored) = .empty;
    var num: u32 = 1;
    while (num <= 6) : (num += 1) {
        if (smith.value(bool)) try snaps.append(arena, snap(num, null));
        if (smith.value(bool)) {
            try records.append(arena, storedRecord(num, letters[smith.index(letters.len)], letters[smith.index(letters.len)]));
        }
    }
    var files: std.ArrayList(store.StoreFile) = .empty;
    var damaged: std.ArrayList([]const u8) = .empty;
    var restorable: std.ArrayList(NewFile) = .empty;
    for (letters) |letter| {
        if (smith.value(bool)) try files.append(arena, file(letter, drawSize(smith)));
        if (smith.value(bool)) try damaged.append(arena, storeName(letter));
        if (smith.value(bool)) try restorable.append(arena, newFile(letter, drawSize(smith)));
    }

    var input = baseInput(snaps.items, records.items, files.items);
    input.damaged = damaged.items;
    input.restorable = restorable.items;
    input.max_entries = smith.valueRangeAtMost(u32, 0, 7);
    input.free = drawSize(smith);
    input.reserve = drawSize(smith);

    const kernel_letters = "aefg";
    var kernel_names: std.ArrayList([]const u8) = .empty;
    var kernel_new: std.ArrayList(NewFile) = .empty;
    for (kernel_letters) |letter| {
        if (!smith.value(bool)) continue;
        try kernel_names.append(arena, storeName(letter));
        if (!inStore(input, storeName(letter))) try kernel_new.append(arena, newFile(letter, drawSize(smith)));
    }
    input.kernel_names = kernel_names.items;
    input.kernel_new = kernel_new.items;

    var kernel_bytes: u64 = 0;
    for (input.kernel_new) |f| kernel_bytes += f.size;
    const room_for_kernels = @as(i128, input.free) + unreferencedBytes(&.{}, input) - kernel_bytes;
    const planned = switch (try plan(arena, input)) {
        .ok => |planned| planned,
        .kernel_copies_refused => |refused| {
            try testing.expect(kernel_bytes > 0);
            try testing.expectEqual(@as(i128, input.reserve) - room_for_kernels, refused.missing);
            return;
        },
        .capture_refused => unreachable,
    };
    if (kernel_bytes > 0) try testing.expect(room_for_kernels >= input.reserve);
    for (planned.delete_store) |deleted| {
        for (input.kernel_names) |name| try testing.expect(!std.mem.eql(u8, deleted, name));
    }

    for (planned.replace_store) |name| {
        try testing.expect(isDamaged(input, name));
        for (planned.delete_store) |deleted| try testing.expect(!std.mem.eql(u8, name, deleted));
    }
    if (planned.replace_store.len > 0) try testing.expect(planned.interim_entries != null);

    for (planned.restores) |restored| {
        const restored_name = nameOf(&restored.digest);
        var named_by_kept = false;
        for (planned.kept) |kept| {
            if (std.mem.eql(u8, nameOf(&kept.record.vmlinuz), restored_name) or std.mem.eql(u8, nameOf(&kept.record.initramfs), restored_name)) named_by_kept = true;
        }
        try testing.expect(named_by_kept);
        try testing.expect(findRestorable(input, restored_name) != null);
        try testing.expectEqual(findRestorable(input, restored_name).?.size, restored.size);
        if (planned.interim_entries) |interim| {
            try testing.expect(std.mem.find(u8, interim, restored_name) == null);
        }
    }

    for (planned.kept) |kept| {
        for ([_]*const record.Digest{ &kept.record.vmlinuz, &kept.record.initramfs }) |digest| {
            const name = nameOf(digest);
            var restored = false;
            for (planned.restores) |r| {
                if (std.mem.eql(u8, nameOf(&r.digest), name)) restored = true;
            }
            try testing.expect(restored or (inStore(input, name) and !isDamaged(input, name)));
        }
    }
}

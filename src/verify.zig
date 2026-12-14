const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const record = @import("record.zig");
const store = @import("store.zig");
const layout = @import("layout.zig");
const snapshots = @import("snapshots.zig");
const join = @import("join.zig");
const list = @import("list.zig");
const plan = @import("plan.zig");
const fuzz_support = @import("fuzz_support.zig");

pub const StoreState = enum { intact, damaged, missing };

pub const Named = struct {
    name: []const u8,
    digest: record.Digest,
    role: layout.FileRole,
    nums: []const u32,
    kernels: []const []const u8,
};

pub const Source = struct { name: []const u8, size: u64 };
pub const StoreCheck = struct { file: Named, state: StoreState, size: u64, source: ?Source = null };
pub const EmptyFile = struct { name: []const u8, role: layout.FileRole };
/// `path` is relative to the ESP, and `source` is the display path of the packaged binary it is compared with.
pub const EfiCheck = struct { path: []const u8, source: []const u8, differs: bool };
pub const Findings = struct {
    store: []const StoreCheck,
    empty: []const EmptyFile,
    kernels: usize,
    efi: []const EfiCheck,
    efi_dir_problem: ?plan.EfiDirProblem = null,
    efi_unreadable: []const plan.Unreadable = &.{},
};
pub const Paths = struct { esp: []const u8 };
pub const Repairable = struct { store: bool, efi: bool };
pub const Repair = struct { damaged: []const []const u8, restorable: []const snapshots.NewFile };

const Building = struct {
    name: []const u8,
    digest: record.Digest,
    role: layout.FileRole,
    nums: std.ArrayList(u32) = .empty,
    kernels: std.ArrayList([]const u8) = .empty,
};

fn byNumber(_: void, a: store.Stored, b: store.Stored) bool {
    return a.num < b.num;
}

fn containsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn note(arena: Allocator, building: *std.ArrayList(Building), stored: store.Stored, role: layout.FileRole, digest: record.Digest) Allocator.Error!void {
    const entry = for (building.items) |*item| {
        if (std.mem.eql(u8, &item.digest, &digest)) break item;
    } else blk: {
        try building.append(arena, .{ .name = try arena.dupe(u8, digest[0..store.name_len]), .digest = digest, .role = role });
        break :blk &building.items[building.items.len - 1];
    };
    if (std.mem.indexOfScalar(u32, entry.nums.items, stored.num) == null) try entry.nums.append(arena, stored.num);
    if (!containsString(entry.kernels.items, stored.record.kernel)) try entry.kernels.append(arena, stored.record.kernel);
}

pub fn namedFiles(arena: Allocator, records: []const store.Stored) Allocator.Error![]const Named {
    const sorted = try arena.dupe(store.Stored, records);
    std.mem.sort(store.Stored, sorted, {}, byNumber);
    var building: std.ArrayList(Building) = .empty;
    for (sorted) |stored| {
        try note(arena, &building, stored, .vmlinuz, stored.record.vmlinuz);
        try note(arena, &building, stored, .initramfs, stored.record.initramfs);
    }
    const files = try arena.alloc(Named, building.items.len);
    for (building.items, files) |item, *file| file.* = .{
        .name = item.name,
        .digest = item.digest,
        .role = item.role,
        .nums = item.nums.items,
        .kernels = item.kernels.items,
    };
    return files;
}

pub fn readErrorState(err: anyerror) ?StoreState {
    return switch (err) {
        error.InputOutput => .damaged,
        error.FileNotFound => .missing,
        else => null,
    };
}

fn isStoreProblem(check: StoreCheck) bool {
    return check.state != .intact;
}

pub fn storeProblems(findings: Findings) usize {
    var count: usize = 0;
    for (findings.store) |check| {
        if (isStoreProblem(check)) count += 1;
    }
    return count;
}

fn efiProblems(findings: Findings) usize {
    var count: usize = 0;
    for (findings.efi) |check| {
        if (check.differs) count += 1;
    }
    return count;
}

pub fn problemCount(findings: Findings) usize {
    return storeProblems(findings) + findings.empty.len + efiProblems(findings);
}

fn plural(count: usize, singular: []const u8, many: []const u8) []const u8 {
    return if (count == 1) singular else many;
}

fn writeStoreLine(w: *Io.Writer, check: StoreCheck, paths: Paths) Io.Writer.Error!void {
    const file = check.file;
    try w.print("limen: {s}/{s}/{s} is {s} ({s} of {s} ", .{
        paths.esp,
        store.store_dir,
        file.name,
        @tagName(check.state),
        @tagName(file.role),
        plural(file.nums.len, "snapshot", "snapshots"),
    });
    try join.write(w, file.nums, "{d}");
    try w.print(", {s} ", .{plural(file.kernels.len, "kernel", "kernels")});
    try join.write(w, file.kernels, "{s}");
    if (check.source) |source| {
        try w.print("), {s}/{s} can restore it\n", .{ paths.esp, source.name });
    } else {
        try w.writeAll("), no file on the ESP can restore it\n");
    }
}

fn writeStoreLines(w: *Io.Writer, findings: Findings, paths: Paths) Io.Writer.Error!void {
    for (findings.store) |check| {
        if (isStoreProblem(check)) try writeStoreLine(w, check, paths);
    }
}

fn writeEmptyLines(w: *Io.Writer, findings: Findings, paths: Paths) Io.Writer.Error!void {
    for (findings.empty) |file| {
        const advice = switch (file.role) {
            .initramfs => "regenerate it",
            .vmlinuz => "reinstall its kernel",
        };
        try w.print("limen: {s}/{s} is empty, {s}\n", .{ paths.esp, file.name, advice });
    }
}

fn writeEfiLines(w: *Io.Writer, findings: Findings, paths: Paths) Io.Writer.Error!void {
    for (findings.efi) |check| {
        if (!check.differs) continue;
        try w.print("limen: {s}/{s} differs from {s}, the next sync replaces it\n", .{ paths.esp, check.path, check.source });
    }
}

fn storeBytes(findings: Findings) u64 {
    var total: u64 = 0;
    for (findings.store) |check| total += check.size;
    return total;
}

fn writeSummary(w: *Io.Writer, findings: Findings, repairable: Repairable) Io.Writer.Error!void {
    const parts = [_]usize{ findings.store.len, findings.kernels, findings.efi.len };
    var present: usize = 0;
    for (parts) |count| {
        if (count > 0) present += 1;
    }
    if (present == 0) return w.writeAll("limen: nothing to check\n");

    try w.writeAll("limen: checked ");
    var written: usize = 0;
    for (parts, 0..) |count, which| {
        if (count == 0) continue;
        try w.writeAll(join.separator(written, present));
        written += 1;
        switch (which) {
            0 => {
                try w.print("{d} {s} (", .{ count, plural(count, "store file", "store files") });
                try list.formatSize(w, storeBytes(findings));
                try w.writeByte(')');
            },
            1 => try w.print("{d} {s}", .{ count, plural(count, "kernel", "kernels") }),
            else => try w.print("{d} {s}", .{ count, plural(count, "EFI binary", "EFI binaries") }),
        }
    }

    const problems = problemCount(findings);
    if (problems == 0) return w.writeAll(": no problems\n");
    try w.print(": {d} {s}", .{ problems, plural(problems, "problem", "problems") });
    const fixable = (repairable.store and storeProblems(findings) > 0) or (repairable.efi and efiProblems(findings) > 0);
    if (fixable) try w.writeAll(", re-run with --repair");
    try w.writeByte('\n');
}

pub fn writeReport(w: *Io.Writer, findings: Findings, paths: Paths, repairable: Repairable) Io.Writer.Error!void {
    try writeStoreLines(w, findings, paths);
    try writeEmptyLines(w, findings, paths);
    try writeEfiLines(w, findings, paths);
    try writeSummary(w, findings, repairable);
}

pub fn leftProblemCount(findings: Findings, records_planned: bool) usize {
    return findings.empty.len + if (records_planned) 0 else storeProblems(findings);
}

pub fn writeLeftProblems(w: *Io.Writer, findings: Findings, paths: Paths, records_planned: bool) Io.Writer.Error!void {
    if (!records_planned) try writeStoreLines(w, findings, paths);
    try writeEmptyLines(w, findings, paths);
}

pub fn repairInput(arena: Allocator, findings: Findings) Allocator.Error!Repair {
    var damaged: std.ArrayList([]const u8) = .empty;
    var restorable: std.ArrayList(snapshots.NewFile) = .empty;
    for (findings.store) |check| {
        if (check.state == .damaged) try damaged.append(arena, check.file.name);
        if (!isStoreProblem(check)) continue;
        const source = check.source orelse continue;
        try restorable.append(arena, .{ .digest = check.file.digest, .size = source.size, .source = source.name });
    }
    return .{ .damaged = damaged.items, .restorable = restorable.items };
}

fn digestOf(c: u8) record.Digest {
    return @splat(c);
}

fn snapshotRecord(num: u32, kernel: []const u8, vmlinuz: u8, initramfs: u8) store.Stored {
    return .{ .num = num, .record = .{ .kernel = kernel, .vmlinuz = digestOf(vmlinuz), .initramfs = digestOf(initramfs) } };
}

fn named(role: layout.FileRole, nums: []const u32, kernels: []const []const u8) Named {
    return .{ .name = "0123456789abcdef0123456789abcdef", .digest = digestOf('a'), .role = role, .nums = nums, .kernels = kernels };
}

fn render(findings: Findings, repairable: Repairable) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try writeReport(&aw.writer, findings, test_paths, repairable);
    return aw.toOwnedSlice();
}

const all_repairable: Repairable = .{ .store = true, .efi = true };
const test_paths: Paths = .{ .esp = "/boot" };
const differing_efi: EfiCheck = .{ .path = "EFI/limine/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .differs = true };
const store_name = "0123456789abcdef0123456789abcdef";

test "a store file several records share is listed once with all their snapshots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try namedFiles(arena, &.{
        snapshotRecord(3, "6.18.67_1", 'a', 'b'),
        snapshotRecord(2, "6.12.68_1", 'a', 'c'),
    });
    try testing.expectEqual(@as(usize, 3), files.len);
    try testing.expectEqualSlices(u8, &digestOf('a'), &files[0].digest);
    try testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", files[0].name);
    try testing.expectEqual(layout.FileRole.vmlinuz, files[0].role);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, files[0].nums);
    try testing.expectEqual(@as(usize, 2), files[0].kernels.len);
    try testing.expectEqualStrings("6.12.68_1", files[0].kernels[0]);
    try testing.expectEqualStrings("6.18.67_1", files[0].kernels[1]);
    try testing.expectEqualSlices(u8, &digestOf('c'), &files[1].digest);
    try testing.expectEqual(layout.FileRole.initramfs, files[1].role);
    try testing.expectEqualSlices(u8, &digestOf('b'), &files[2].digest);
}

test "an I/O error makes a store file damaged, other errors fail the run" {
    try testing.expectEqual(StoreState.damaged, readErrorState(error.InputOutput).?);
    try testing.expectEqual(StoreState.missing, readErrorState(error.FileNotFound).?);
    try testing.expect(readErrorState(error.AccessDenied) == null);
    try testing.expect(readErrorState(error.PermissionDenied) == null);
}

test "the report names each problem and what can restore it" {
    const findings: Findings = .{
        .store = &.{
            .{
                .file = named(.initramfs, &.{4}, &.{"6.18.67_1"}),
                .state = .damaged,
                .size = 0,
                .source = .{ .name = "initramfs-6.18.67_1.img", .size = 1 },
            },
            .{ .file = named(.vmlinuz, &.{ 2, 3 }, &.{"6.12.68_1"}), .state = .damaged, .size = 0 },
            .{
                .file = named(.vmlinuz, &.{5}, &.{"6.18.67_1"}),
                .state = .missing,
                .size = 0,
                .source = .{ .name = "vmlinuz-6.18.67_1", .size = 1 },
            },
        },
        .empty = &.{
            .{ .name = "initramfs-6.18.66_1.img", .role = .initramfs },
            .{ .name = "vmlinuz-6.18.66_1", .role = .vmlinuz },
        },
        .kernels = 2,
        .efi = &.{differing_efi},
    };
    const out = try render(findings, all_repairable);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "limen: /boot/limen/store/" ++ store_name ++ " is damaged (initramfs of snapshot 4, kernel 6.18.67_1), /boot/initramfs-6.18.67_1.img can restore it\n" ++
            "limen: /boot/limen/store/" ++ store_name ++ " is damaged (vmlinuz of snapshots 2 and 3, kernel 6.12.68_1), no file on the ESP can restore it\n" ++
            "limen: /boot/limen/store/" ++ store_name ++ " is missing (vmlinuz of snapshot 5, kernel 6.18.67_1), /boot/vmlinuz-6.18.67_1 can restore it\n" ++
            "limen: /boot/initramfs-6.18.66_1.img is empty, regenerate it\n" ++
            "limen: /boot/vmlinuz-6.18.66_1 is empty, reinstall its kernel\n" ++
            "limen: /boot/EFI/limine/BOOTX64.EFI differs from /usr/share/limine/BOOTX64.EFI, the next sync replaces it\n" ++
            "limen: checked 3 store files (0 MiB), 2 kernels and 1 EFI binary: 6 problems, re-run with --repair\n",
        out,
    );
}

test "the report names each differing binary by its ESP path and the packaged binary" {
    const findings: Findings = .{
        .store = &.{},
        .empty = &.{},
        .kernels = 1,
        .efi = &.{
            .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/opt/limine/bin/BOOTX64.EFI", .differs = true },
            .{ .path = "EFI/BOOT/BOOTIA32.EFI", .source = "/opt/limine/bin/BOOTIA32.EFI", .differs = false },
            .{ .path = "EFI/limine/limine_x64.efi", .source = "/opt/limine/bin/BOOTX64.EFI", .differs = true },
        },
    };
    const out = try render(findings, all_repairable);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "limen: /boot/EFI/BOOT/BOOTX64.EFI differs from /opt/limine/bin/BOOTX64.EFI, the next sync replaces it\n" ++
            "limen: /boot/EFI/limine/limine_x64.efi differs from /opt/limine/bin/BOOTX64.EFI, the next sync replaces it\n" ++
            "limen: checked 1 kernel and 3 EFI binaries: 2 problems, re-run with --repair\n",
        out,
    );
}

test "the report lists several snapshots and kernels of one store file" {
    const findings: Findings = .{
        .store = &.{.{
            .file = named(.vmlinuz, &.{ 2, 3, 5 }, &.{ "6.12.68_1", "6.18.67_1", "6.6.1_1" }),
            .state = .damaged,
            .size = 0,
        }},
        .empty = &.{},
        .kernels = 0,
        .efi = &.{},
    };
    const out = try render(findings, all_repairable);
    defer testing.allocator.free(out);
    try testing.expectStringStartsWith(out, "limen: /boot/limen/store/" ++ store_name ++ " is damaged (vmlinuz of snapshots 2, 3 and 5, kernels 6.12.68_1, 6.18.67_1 and 6.6.1_1), no file");
}

test "the summary leaves out what was not checked" {
    const kernel_only: Findings = .{ .store = &.{}, .empty = &.{}, .kernels = 1, .efi = &.{} };
    const out = try render(kernel_only, all_repairable);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("limen: checked 1 kernel: no problems\n", out);

    const nothing: Findings = .{ .store = &.{}, .empty = &.{}, .kernels = 0, .efi = &.{} };
    const none = try render(nothing, all_repairable);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("limen: nothing to check\n", none);
}

test "only problems that --repair can fix suggest it" {
    const empty_only: Findings = .{
        .store = &.{},
        .empty = &.{.{ .name = "initramfs-6.18.66_1.img", .role = .initramfs }},
        .kernels = 1,
        .efi = &.{},
    };
    const out = try render(empty_only, all_repairable);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "limen: /boot/initramfs-6.18.66_1.img is empty, regenerate it\n" ++
            "limen: checked 1 kernel: 1 problem\n",
        out,
    );

    const damaged: Findings = .{
        .store = &.{.{ .file = named(.vmlinuz, &.{1}, &.{"6.18.67_1"}), .state = .damaged, .size = 0 }},
        .empty = &.{},
        .kernels = 0,
        .efi = &.{},
    };
    const without = try render(damaged, .{ .store = false, .efi = true });
    defer testing.allocator.free(without);
    try testing.expectStringEndsWith(without, "limen: checked 1 store file (0 MiB): 1 problem\n");
}

test "an EFI difference suggests --repair where it can act, a store problem only where records can be restored" {
    const efi_only: Findings = .{ .store = &.{}, .empty = &.{}, .kernels = 0, .efi = &.{differing_efi} };
    const suggested = try render(efi_only, .{ .store = false, .efi = true });
    defer testing.allocator.free(suggested);
    try testing.expectStringEndsWith(suggested, "1 EFI binary: 1 problem, re-run with --repair\n");
    const not_suggested = try render(efi_only, .{ .store = true, .efi = false });
    defer testing.allocator.free(not_suggested);
    try testing.expectStringEndsWith(not_suggested, "1 EFI binary: 1 problem\n");

    const damaged: Findings = .{
        .store = &.{.{ .file = named(.vmlinuz, &.{1}, &.{"6.18.67_1"}), .state = .damaged, .size = 0 }},
        .empty = &.{},
        .kernels = 0,
        .efi = &.{},
    };
    const store_suggested = try render(damaged, .{ .store = true, .efi = false });
    defer testing.allocator.free(store_suggested);
    try testing.expectStringEndsWith(store_suggested, "1 store file (0 MiB): 1 problem, re-run with --repair\n");
}

test "the repair's input holds the damaged files and every file a source can restore" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const findings: Findings = .{
        .store = &.{
            .{ .file = named(.vmlinuz, &.{1}, &.{"k"}), .state = .damaged, .size = 0, .source = .{ .name = "vmlinuz-k", .size = 10 } },
            .{ .file = .{ .name = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .digest = digestOf('b'), .role = .vmlinuz, .nums = &.{2}, .kernels = &.{"k"} }, .state = .damaged, .size = 0 },
            .{ .file = .{ .name = "cccccccccccccccccccccccccccccccc", .digest = digestOf('c'), .role = .initramfs, .nums = &.{3}, .kernels = &.{"k"} }, .state = .missing, .size = 0, .source = .{ .name = "initramfs-k.img", .size = 20 } },
            .{ .file = .{ .name = "dddddddddddddddddddddddddddddddd", .digest = digestOf('d'), .role = .initramfs, .nums = &.{4}, .kernels = &.{"k"} }, .state = .intact, .size = 5, .source = .{ .name = "initramfs-k.img", .size = 20 } },
        },
        .empty = &.{},
        .kernels = 1,
        .efi = &.{},
    };
    const repair = try repairInput(arena_state.allocator(), findings);
    try testing.expectEqual(@as(usize, 2), repair.damaged.len);
    try testing.expectEqualStrings(store_name, repair.damaged[0]);
    try testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", repair.damaged[1]);
    try testing.expectEqual(@as(usize, 2), repair.restorable.len);
    try testing.expectEqualStrings("vmlinuz-k", repair.restorable[0].source);
    try testing.expectEqual(@as(u64, 10), repair.restorable[0].size);
    try testing.expectEqualSlices(u8, &digestOf('a'), &repair.restorable[0].digest);
    try testing.expectEqualStrings("initramfs-k.img", repair.restorable[1].source);
    try testing.expectEqual(@as(u64, 20), repair.restorable[1].size);
}

test "after a repair, store problems are left only when the records were not planned" {
    const findings: Findings = .{
        .store = &.{.{ .file = named(.vmlinuz, &.{1}, &.{"k"}), .state = .damaged, .size = 0 }},
        .empty = &.{.{ .name = "vmlinuz-6.18.66_1", .role = .vmlinuz }},
        .kernels = 1,
        .efi = &.{},
    };
    try testing.expectEqual(@as(usize, 1), leftProblemCount(findings, true));
    try testing.expectEqual(@as(usize, 2), leftProblemCount(findings, false));

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeLeftProblems(&aw.writer, findings, test_paths, true);
    try testing.expectEqualStrings("limen: /boot/vmlinuz-6.18.66_1 is empty, reinstall its kernel\n", aw.written());
}

test "fuzz: the report has one line per problem and the repair's input follows the checks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzReport, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzReport(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const letters = "abcd";
    const kernels = [_][]const u8{ "6.18.67_1", "6.12.68_1", "6.6.1_1" };
    var records: std.ArrayList(store.Stored) = .empty;
    while (!smith.eos()) {
        try records.append(arena, snapshotRecord(
            smith.valueRangeAtMost(u32, 1, 8),
            kernels[smith.index(kernels.len)],
            letters[smith.index(letters.len)],
            letters[smith.index(letters.len)],
        ));
        if (records.items.len == 12) break;
    }

    const files = try namedFiles(arena, records.items);
    for (files, 0..) |file, i| {
        for (files[0..i]) |other| try testing.expect(!std.mem.eql(u8, file.name, other.name));
        for (file.nums, 0..) |num, n| {
            if (n > 0) try testing.expect(file.nums[n - 1] < num);
        }
        for (file.kernels, 0..) |kernel, n| {
            for (file.kernels[0..n]) |other| try testing.expect(!std.mem.eql(u8, kernel, other));
        }
    }

    const checks = try arena.alloc(StoreCheck, files.len);
    var problems: usize = 0;
    var damaged: usize = 0;
    var restorable: usize = 0;
    for (files, checks) |file, *check| {
        check.* = .{ .file = file, .state = smith.value(StoreState), .size = smith.valueRangeAtMost(u64, 0, 1 << 32) };
        if (smith.value(bool)) check.source = .{ .name = "vmlinuz-6.18.67_1", .size = smith.valueRangeAtMost(u64, 0, 1 << 32) };
        if (check.state == .intact) continue;
        problems += 1;
        if (check.state == .damaged) damaged += 1;
        if (check.source != null) restorable += 1;
    }
    const empty = try arena.alloc(EmptyFile, smith.valueRangeAtMost(u8, 0, 3));
    for (empty) |*file| file.* = .{ .name = "vmlinuz-6.18.66_1", .role = smith.value(layout.FileRole) };
    const efi = try arena.alloc(EfiCheck, smith.valueRangeAtMost(u8, 0, 3));
    var differing: usize = 0;
    for (efi) |*check| {
        check.* = .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .differs = smith.value(bool) };
        if (check.differs) differing += 1;
    }
    const findings: Findings = .{ .store = checks, .empty = empty, .kernels = smith.valueRangeAtMost(u8, 0, 3), .efi = efi };

    var aw: Io.Writer.Allocating = .init(arena);
    try writeReport(&aw.writer, findings, test_paths, .{ .store = smith.value(bool), .efi = smith.value(bool) });
    const text = aw.written();
    try testing.expect(std.mem.endsWith(u8, text, "\n"));
    var line_count: usize = 0;
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    while (lines.next()) |line| {
        try testing.expect(std.mem.startsWith(u8, line, "limen: "));
        line_count += 1;
        last = line;
    }
    try testing.expectEqual(problems + empty.len + differing + 1, line_count);
    try testing.expect(std.mem.startsWith(u8, last, "limen: checked ") or std.mem.eql(u8, last, "limen: nothing to check"));

    const repair = try repairInput(arena, findings);
    try testing.expectEqual(damaged, repair.damaged.len);
    var next_damaged: usize = 0;
    for (checks) |check| {
        if (check.state != .damaged) continue;
        try testing.expectEqualStrings(check.file.name, repair.damaged[next_damaged]);
        next_damaged += 1;
    }
    try testing.expectEqual(restorable, repair.restorable.len);
    for (repair.restorable) |file| try testing.expect(file.source.len > 0);
}

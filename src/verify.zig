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
const enroll = @import("enroll.zig");
const kernels_block = @import("kernels.zig");
const limine_conf = @import("limine_conf.zig");
const fuzz_support = @import("fuzz_support.zig");

pub const StoreState = enum { intact, damaged, missing };

pub const Named = struct {
    name: []const u8,
    digest: record.Digest,
    role: layout.FileRole,
    /// The snapshots whose records name the file, and their kernels.
    nums: []const u32,
    kernels: []const []const u8,
    /// Whether the kernels block names the file, so that any installed kernel's file can restore it.
    installed: bool = false,
};

/// A store copy that the kernels block names.
pub const KernelCopy = kernels_block.HashedCopy;

pub const Source = struct { name: []const u8, size: u64 };
pub const StoreCheck = struct { file: Named, state: StoreState, size: u64, source: ?Source = null };
pub const EmptyFile = struct { name: []const u8, role: layout.FileRole };
/// `path` is relative to the ESP, and `source` is the display path of the packaged binary it is compared with.
pub const EfiCheck = struct { path: []const u8, source: []const u8, differs: bool };
/// A Limine binary, by its path relative to the ESP, whose enrolled hash is that of limen's limine.conf or not.
pub const EnrolledCheck = struct { path: []const u8, matches: bool };
/// A path option on line `line` of limine.conf, counted from 1, that Limine loads without a hash to check it against.
pub const Unhashed = struct { line: usize, option: []const u8 };
pub const Findings = struct {
    store: []const StoreCheck,
    empty: []const EmptyFile,
    kernels: usize,
    efi: []const EfiCheck,
    efi_dir_problem: ?plan.EfiDirProblem = null,
    efi_unreadable: []const plan.Unreadable = &.{},
    /// The signed or enrolled binaries that differ from their package and that a run keeps, with `secure_boot` off.
    efi_kept: []const enroll.Kept = &.{},
    enrolled: []const EnrolledCheck = &.{},
    unhashed: []const Unhashed = &.{},
    secure_boot: bool = false,
};
pub const Paths = struct { esp: []const u8, conf: []const u8 = "" };
pub const Repairable = struct { store: bool, efi: bool, enrolled: bool = false, kernel_copies: bool = false };
pub const Repair = struct { damaged: []const []const u8, restorable: []const snapshots.NewFile };
/// What a repair's plan does about the store: whether it acts on the records, and the store files it copies.
pub const Repaired = struct { records_planned: bool, copies: []const plan.StoreCopy = &.{} };

const Building = struct {
    name: []const u8,
    digest: record.Digest,
    role: layout.FileRole,
    nums: std.ArrayList(u32) = .empty,
    kernels: std.ArrayList([]const u8) = .empty,
    installed: bool = false,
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

fn findOrAdd(arena: Allocator, building: *std.ArrayList(Building), role: layout.FileRole, digest: record.Digest) Allocator.Error!*Building {
    for (building.items) |*item| {
        if (std.mem.eql(u8, &item.digest, &digest)) return item;
    }
    try building.append(arena, .{ .name = try arena.dupe(u8, digest[0..store.name_len]), .digest = digest, .role = role });
    return &building.items[building.items.len - 1];
}

fn note(arena: Allocator, building: *std.ArrayList(Building), stored: store.Stored, role: layout.FileRole, digest: record.Digest) Allocator.Error!void {
    const entry = try findOrAdd(arena, building, role, digest);
    if (std.mem.indexOfScalar(u32, entry.nums.items, stored.num) == null) try entry.nums.append(arena, stored.num);
    if (!containsString(entry.kernels.items, stored.record.kernel)) try entry.kernels.append(arena, stored.record.kernel);
}

/// The store files to check: the kernels block's copies in its order, then those of the records by snapshot number,
/// each once.
pub fn namedFiles(arena: Allocator, records: []const store.Stored, kernel_block: []const KernelCopy) Allocator.Error![]const Named {
    var building: std.ArrayList(Building) = .empty;
    for (kernel_block) |copy| (try findOrAdd(arena, &building, copy.role, copy.digest)).installed = true;
    const sorted = try arena.dupe(store.Stored, records);
    std.mem.sort(store.Stored, sorted, {}, byNumber);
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
        .installed = item.installed,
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

// A file that only the kernels block names is either copied again or no longer named once the run renders the block
// from the kernels' current files, so only one that records name can be left.
fn isLeftProblem(check: StoreCheck, repaired: Repaired) bool {
    if (!isStoreProblem(check) or check.file.nums.len == 0 or repaired.records_planned) return false;
    for (repaired.copies) |copy| {
        if (std.mem.eql(u8, &copy.digest, &check.file.digest)) return false;
    }
    return true;
}

/// The store problems that a repair leaves as they are.
pub fn leftStoreProblems(findings: Findings, repaired: Repaired) usize {
    var count: usize = 0;
    for (findings.store) |check| {
        if (isLeftProblem(check, repaired)) count += 1;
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

fn enrolledProblems(findings: Findings) usize {
    var count: usize = 0;
    for (findings.enrolled) |check| {
        if (!check.matches) count += 1;
    }
    return count;
}

pub fn problemCount(findings: Findings) usize {
    return storeProblems(findings) + findings.empty.len + efiProblems(findings) + enrolledProblems(findings);
}

/// Each binary once, also when it was both compared with its package and checked for its enrolled hash.
fn efiBinaryCount(findings: Findings) usize {
    var count = findings.efi.len;
    for (findings.enrolled) |check| {
        for (findings.efi) |compared| {
            if (std.mem.eql(u8, compared.path, check.path)) break;
        } else count += 1;
    }
    return count;
}

fn plural(count: usize, singular: []const u8, many: []const u8) []const u8 {
    return if (count == 1) singular else many;
}

fn writeStoreLine(w: *Io.Writer, check: StoreCheck, paths: Paths) Io.Writer.Error!void {
    const file = check.file;
    try w.print("limen: {s}/{s}/{s} is {s} ({s} of ", .{ paths.esp, store.store_dir, file.name, @tagName(check.state), @tagName(file.role) });
    if (file.installed) {
        try w.writeAll("an installed kernel");
        if (file.nums.len > 0) try w.writeAll(" and ");
    }
    if (file.nums.len > 0) {
        try w.print("{s} ", .{plural(file.nums.len, "snapshot", "snapshots")});
        try join.write(w, file.nums, "{d}");
        try w.print(", {s} ", .{plural(file.kernels.len, "kernel", "kernels")});
        try join.write(w, file.kernels, "{s}");
    }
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

fn writeEnrolledLines(w: *Io.Writer, findings: Findings, paths: Paths) Io.Writer.Error!void {
    const advice = if (findings.secure_boot)
        "the next sync enrolls it again"
    else
        "set secure_boot = yes in /etc/limen.conf or enroll it again with limine enroll-config";
    for (findings.enrolled) |check| {
        if (check.matches) continue;
        try w.print("limen: {s}/{s} has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, {s}\n", .{
            paths.esp,
            check.path,
            advice,
        });
    }
}

fn storeBytes(findings: Findings) u64 {
    var total: u64 = 0;
    for (findings.store) |check| total += check.size;
    return total;
}

fn fixable(findings: Findings, repairable: Repairable) bool {
    for (findings.store) |check| {
        if (!isStoreProblem(check)) continue;
        if (repairable.store and check.file.nums.len > 0) return true;
        if (repairable.kernel_copies and check.file.installed) return true;
    }
    return (repairable.efi and efiProblems(findings) > 0) or (repairable.enrolled and enrolledProblems(findings) > 0);
}

fn writeSummary(w: *Io.Writer, findings: Findings, repairable: Repairable) Io.Writer.Error!void {
    const parts = [_]usize{ findings.store.len, findings.kernels, efiBinaryCount(findings) };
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
    if (fixable(findings, repairable)) try w.writeAll(", re-run with --repair");
    try w.writeByte('\n');
}

pub fn writeReport(w: *Io.Writer, findings: Findings, paths: Paths, repairable: Repairable) Io.Writer.Error!void {
    try writeStoreLines(w, findings, paths);
    try writeEmptyLines(w, findings, paths);
    try writeEfiLines(w, findings, paths);
    try writeEnrolledLines(w, findings, paths);
    try writeSummary(w, findings, repairable);
}

/// The warnings about the paths in limine.conf without a hash. They are no problem of limen's files, so they count none.
pub fn writeUnhashed(w: *Io.Writer, findings: Findings, paths: Paths) Io.Writer.Error!void {
    for (findings.unhashed) |found| {
        try w.print("limen: warning: {s} line {d} has a {s} without a hash, which Limine refuses under Secure Boot\n", .{
            paths.conf,
            found.line,
            found.option,
        });
    }
}

/// With `secure_boot` on, the repair enrolls every binary again whose hash does not match.
pub fn leftProblemCount(findings: Findings, repaired: Repaired) usize {
    const enrolled = if (findings.secure_boot) 0 else enrolledProblems(findings);
    return findings.empty.len + leftStoreProblems(findings, repaired) + enrolled;
}

pub fn writeLeftProblems(w: *Io.Writer, findings: Findings, paths: Paths, repaired: Repaired) Io.Writer.Error!void {
    for (findings.store) |check| {
        if (isLeftProblem(check, repaired)) try writeStoreLine(w, check, paths);
    }
    try writeEmptyLines(w, findings, paths);
    if (!findings.secure_boot) try writeEnrolledLines(w, findings, paths);
}

const blanks = " \t\r";

const LoadedPaths = struct { protocols: []const []const u8, options: []const []const u8 };

// The path options of each protocol in Limine 12.11.3's CONFIG.md. The firmware checks what the efi protocol and its
// aliases uefi and efi_chainload chainload, and efi_boot_entry and bios load no file, so those need no hash.
const loaded_paths = [_]LoadedPaths{
    .{ .protocols = &.{ "linux", "limine" }, .options = &.{ "path", "kernel_path", "module_path", "dtb_path" } },
    .{ .protocols = &.{ "multiboot", "multiboot1", "multiboot2" }, .options = &.{ "path", "kernel_path", "module_path" } },
};
// Limine skips a wallpaper or a font without a hash instead of refusing it, so of the global paths only the DTB counts.
const global_paths = [_][]const u8{"global_dtb"};

/// The path options outside limen's blocks that Limine loads and that carry no hash. Without a usable block layout
/// every line counts.
pub fn unhashedPaths(arena: Allocator, text: []const u8) Allocator.Error![]const Unhashed {
    const blocks: limine_conf.Blocks = switch (limine_conf.findBlocks(text)) {
        .ok => |found| found,
        .problem => .{ .kernels = null, .snapshots = null },
    };
    var found: std.ArrayList(Unhashed) = .empty;
    var options: []const []const u8 = &global_paths;
    var lines: limine_conf.LineIterator = .{ .text = text };
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const trimmed = std.mem.trimStart(u8, line.content, blanks);
        if (std.mem.startsWith(u8, trimmed, "/")) {
            options = loadedBy(entryProtocol(text[line.end..]));
            continue;
        }
        if (insideAny(blocks, line.start)) continue;
        for (options) |option| {
            const value = optionValue(trimmed, option) orelse continue;
            if (value.len > 0 and std.mem.findScalar(u8, value, '#') == null) try found.append(arena, .{ .line = number, .option = option });
            break;
        }
    }
    return found.items;
}

fn insideAny(blocks: limine_conf.Blocks, offset: usize) bool {
    for ([_]?limine_conf.Span{ blocks.kernels, blocks.snapshots }) |span| {
        if (span != null and limine_conf.insideBlock(offset, span.?)) return true;
    }
    return false;
}

/// Option names are not case sensitive in Limine.
fn optionValue(trimmed: []const u8, name: []const u8) ?[]const u8 {
    if (trimmed.len <= name.len or !std.ascii.startsWithIgnoreCase(trimmed, name) or trimmed[name.len] != ':') return null;
    return std.mem.trim(u8, trimmed[name.len + 1 ..], blanks);
}

/// The first protocol option of the entry whose body starts `body` and runs to the next entry line.
fn entryProtocol(body: []const u8) []const u8 {
    var lines: limine_conf.LineIterator = .{ .text = body };
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line.content, blanks);
        if (std.mem.startsWith(u8, trimmed, "/")) break;
        if (optionValue(trimmed, "protocol")) |protocol| return protocol;
    }
    return "";
}

fn loadedBy(protocol: []const u8) []const []const u8 {
    for (loaded_paths) |loaded| {
        for (loaded.protocols) |name| {
            if (std.mem.eql(u8, name, protocol)) return loaded.options;
        }
    }
    return &.{};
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
    }, &.{});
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
    try testing.expectEqual(@as(usize, 1), leftProblemCount(findings, .{ .records_planned = true }));
    try testing.expectEqual(@as(usize, 2), leftProblemCount(findings, .{ .records_planned = false }));

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeLeftProblems(&aw.writer, findings, test_paths, .{ .records_planned = true });
    try testing.expectEqualStrings("limen: /boot/vmlinuz-6.18.66_1 is empty, reinstall its kernel\n", aw.written());
}

test "after a repair, a store file is left only when records name it and the run copies it neither for them nor for the kernels" {
    var copy = named(.vmlinuz, &.{}, &.{});
    copy.installed = true;
    var shared = named(.initramfs, &.{4}, &.{"6.18.67_1"});
    shared.installed = true;
    const copied = [_]plan.StoreCopy{.{ .source = "initramfs-6.18.67_1.img", .digest = shared.digest }};
    const findings: Findings = .{
        .store = &.{
            .{ .file = copy, .state = .damaged, .size = 0 },
            .{ .file = shared, .state = .missing, .size = 0 },
        },
        .empty = &.{},
        .kernels = 1,
        .efi = &.{},
    };
    try testing.expectEqual(@as(usize, 1), leftStoreProblems(findings, .{ .records_planned = false }));
    try testing.expectEqual(@as(usize, 0), leftStoreProblems(findings, .{ .records_planned = false, .copies = &copied }));
    try testing.expectEqual(@as(usize, 0), leftStoreProblems(findings, .{ .records_planned = true }));

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeLeftProblems(&aw.writer, findings, test_paths, .{ .records_planned = false });
    try testing.expectStringEndsWith(aw.written(), " is missing (initramfs of an installed kernel and snapshot 4, kernel 6.18.67_1), no file on the ESP can restore it\n");
}

test "after a repair, an enrolled mismatch is left only with the switch off" {
    var findings: Findings = .{
        .store = &.{},
        .empty = &.{},
        .kernels = 1,
        .efi = &.{},
        .enrolled = &.{.{ .path = enrolled_path, .matches = false }},
        .secure_boot = true,
    };
    try testing.expectEqual(@as(usize, 0), leftProblemCount(findings, .{ .records_planned = false }));
    findings.secure_boot = false;
    try testing.expectEqual(@as(usize, 1), leftProblemCount(findings, .{ .records_planned = true }));
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeLeftProblems(&aw.writer, findings, test_paths, .{ .records_planned = true });
    try testing.expectStringStartsWith(aw.written(), "limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it");
}

test "a store copy that the kernels block names is listed once, with the snapshots that share it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try namedFiles(arena, &.{snapshotRecord(4, "6.18.67_1", 'a', 'b')}, &.{
        .{ .name = "cccccccccccccccccccccccccccccccc", .digest = digestOf('c'), .role = .vmlinuz },
        .{ .name = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .digest = digestOf('b'), .role = .initramfs },
    });
    try testing.expectEqual(@as(usize, 3), files.len);
    try testing.expectEqualSlices(u8, &digestOf('c'), &files[0].digest);
    try testing.expect(files[0].installed);
    try testing.expectEqual(@as(usize, 0), files[0].nums.len);
    try testing.expectEqual(@as(usize, 0), files[0].kernels.len);
    try testing.expectEqualSlices(u8, &digestOf('b'), &files[1].digest);
    try testing.expect(files[1].installed);
    try testing.expectEqualSlices(u32, &.{4}, files[1].nums);
    try testing.expectEqualStrings("6.18.67_1", files[1].kernels[0]);
    try testing.expectEqualSlices(u8, &digestOf('a'), &files[2].digest);
    try testing.expect(!files[2].installed);
}

test "a damaged store copy of an installed kernel names it and the snapshots that share it" {
    var installed = named(.vmlinuz, &.{}, &.{});
    installed.installed = true;
    var shared = named(.initramfs, &.{4}, &.{"6.18.67_1"});
    shared.installed = true;
    const findings: Findings = .{
        .store = &.{
            .{ .file = installed, .state = .damaged, .size = 0, .source = .{ .name = "vmlinuz-6.18.67_1", .size = 1 } },
            .{ .file = shared, .state = .missing, .size = 0 },
        },
        .empty = &.{},
        .kernels = 1,
        .efi = &.{},
    };
    const out = try render(findings, .{ .store = false, .efi = true, .kernel_copies = true });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "limen: /boot/limen/store/" ++ store_name ++ " is damaged (vmlinuz of an installed kernel), /boot/vmlinuz-6.18.67_1 can restore it\n" ++
            "limen: /boot/limen/store/" ++ store_name ++ " is missing (initramfs of an installed kernel and snapshot 4, kernel 6.18.67_1), no file on the ESP can restore it\n" ++
            "limen: checked 2 store files (0 MiB) and 1 kernel: 2 problems, re-run with --repair\n",
        out,
    );
    const not_suggested = try render(findings, .{ .store = false, .efi = true });
    defer testing.allocator.free(not_suggested);
    try testing.expectStringEndsWith(not_suggested, ": 2 problems\n");
}

const enrolled_path = "EFI/limine/limine_x64.efi";

test "an enrolled hash that does not match limine.conf is a problem, its advice follows the switch" {
    var findings: Findings = .{
        .store = &.{},
        .empty = &.{},
        .kernels = 1,
        .efi = &.{},
        .enrolled = &.{
            .{ .path = "EFI/BOOT/BOOTX64.EFI", .matches = true },
            .{ .path = enrolled_path, .matches = false },
        },
        .secure_boot = true,
    };
    const on = try render(findings, .{ .store = false, .efi = true, .enrolled = true });
    defer testing.allocator.free(on);
    try testing.expectEqualStrings(
        "limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, the next sync enrolls it again\n" ++
            "limen: checked 1 kernel and 2 EFI binaries: 1 problem, re-run with --repair\n",
        on,
    );

    findings.secure_boot = false;
    const off = try render(findings, .{ .store = false, .efi = true });
    defer testing.allocator.free(off);
    try testing.expectEqualStrings(
        "limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, set secure_boot = yes in /etc/limen.conf or enroll it again with limine enroll-config\n" ++
            "limen: checked 1 kernel and 2 EFI binaries: 1 problem\n",
        off,
    );
}

test "a binary both compared with its package and checked for its enrolled hash counts once" {
    const findings: Findings = .{
        .store = &.{},
        .empty = &.{},
        .kernels = 0,
        .efi = &.{
            .{ .path = enrolled_path, .source = "/usr/share/limine/BOOTX64.EFI", .differs = true },
            .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .differs = false },
        },
        .enrolled = &.{.{ .path = enrolled_path, .matches = false }},
        .secure_boot = true,
    };
    const out = try render(findings, all_repairable);
    defer testing.allocator.free(out);
    try testing.expectStringEndsWith(out, "limen: checked 2 EFI binaries: 2 problems, re-run with --repair\n");
}

test "a path without a hash gets a warning naming its line" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const findings: Findings = .{
        .store = &.{},
        .empty = &.{},
        .kernels = 0,
        .efi = &.{},
        .unhashed = &.{ .{ .line = 12, .option = "module_path" }, .{ .line = 3, .option = "global_dtb" } },
    };
    try writeUnhashed(&aw.writer, findings, .{ .esp = "/boot", .conf = "/boot/EFI/limine/limine.conf" });
    try testing.expectEqualStrings(
        "limen: warning: /boot/EFI/limine/limine.conf line 12 has a module_path without a hash, which Limine refuses under Secure Boot\n" ++
            "limen: warning: /boot/EFI/limine/limine.conf line 3 has a global_dtb without a hash, which Limine refuses under Secure Boot\n",
        aw.written(),
    );
}

fn expectUnhashed(text: []const u8, expected: []const Unhashed) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try unhashedPaths(arena_state.allocator(), text);
    try testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| {
        try testing.expectEqual(want.line, got.line);
        try testing.expectEqualStrings(want.option, got.option);
    }
}

test "every path Limine loads needs a hash, outside limen's blocks" {
    try expectUnhashed(
        "timeout: 3\nwallpaper: boot():/bg.png\nterm_font: boot():/font.bin\nGLOBAL_DTB: boot():/board.dtb\n" ++
            "path: boot():/ignored\n" ++
            "# BEGIN limen kernels\n/Linux\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n# END limen kernels\n" ++
            "/Rescue\n    protocol: linux\n    kernel_path: boot():/vmlinuz#abc\n    Module_Path:boot():/initramfs.img\r\n" ++
            "    dtb_path: boot():/board.dtb\n    global_dtb: boot():/ignored.dtb\n    module_path:\n" ++
            "/Kernel\n    protocol: multiboot2\n    dtb_path: boot():/ignored.dtb\n    module_path: boot():/module\n" ++
            "/Limine\n    protocol: limine\n    image_path: boot():/ignored.elf\n    path: boot():/kernel.elf\n",
        &.{
            .{ .line = 4, .option = "global_dtb" },
            .{ .line = 14, .option = "module_path" },
            .{ .line = 15, .option = "dtb_path" },
            .{ .line = 21, .option = "module_path" },
            .{ .line = 25, .option = "path" },
        },
    );
}

test "only the protocols that load a path need its hash, wherever the protocol line is" {
    try expectUnhashed(
        "/Windows\n    path: uuid(x):/EFI/Microsoft/Boot/bootmgfw.efi\n    protocol: efi\n" ++
            "/Shell\n    protocol: efi_chainload\n    image_path: boot():/shell.efi\n" ++
            "/Other\n    protocol: uefi\n    path: boot():/other.efi\n" ++
            "/Firmware\n    protocol: efi_boot_entry\n    path: boot():/ignored\n" ++
            "/Old\n    protocol: bios\n    path: boot():/ignored\n" ++
            "/Unknown\n    path: boot():/ignored\n" ++
            "/Linux\n    path: boot():/vmlinuz\n    protocol: linux\n    protocol: efi\n",
        &.{.{ .line = 19, .option = "path" }},
    );
}

test "the lines after a limen block still belong to its last entry" {
    try expectUnhashed(
        "# BEGIN limen kernels\n/Linux\n    protocol: linux\n# END limen kernels\n    module_path: boot():/extra.img\n" ++
            "# BEGIN limen snapshots\n//1 snapshot\n    protocol: efi\n# END limen snapshots\n    path: boot():/x\n",
        &.{.{ .line = 5, .option = "module_path" }},
    );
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
    const copy_letters = "abe";
    const kernels = [_][]const u8{ "6.18.67_1", "6.12.68_1", "6.6.1_1" };
    const binaries = [_][]const u8{ "EFI/BOOT/BOOTX64.EFI", "EFI/limine/limine_x64.efi" };
    const secure_boot = smith.value(bool);
    const kernel_block = try arena.alloc(KernelCopy, smith.valueRangeAtMost(u8, 0, 3));
    for (kernel_block) |*copy| {
        const digest = digestOf(copy_letters[smith.index(copy_letters.len)]);
        copy.* = .{ .name = try arena.dupe(u8, digest[0..store.name_len]), .digest = digest, .role = smith.value(layout.FileRole) };
    }
    const enrolled = try arena.alloc(EnrolledCheck, smith.valueRangeAtMost(u8, 0, 2));
    var mismatches: usize = 0;
    for (enrolled) |*check| {
        check.* = .{ .path = binaries[smith.index(binaries.len)], .matches = smith.value(bool) };
        if (!check.matches) mismatches += 1;
    }
    const unhashed = try arena.alloc(Unhashed, smith.valueRangeAtMost(u8, 0, 3));
    for (unhashed) |*found| found.* = .{ .line = smith.valueRangeAtMost(u8, 1, 100), .option = "module_path" };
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

    const files = try namedFiles(arena, records.items, kernel_block);
    for (files, 0..) |file, i| {
        for (files[0..i]) |other| try testing.expect(!std.mem.eql(u8, file.name, other.name));
        for (file.nums, 0..) |num, n| {
            if (n > 0) try testing.expect(file.nums[n - 1] < num);
        }
        for (file.kernels, 0..) |kernel, n| {
            for (file.kernels[0..n]) |other| try testing.expect(!std.mem.eql(u8, kernel, other));
        }
        var in_block = false;
        for (kernel_block) |copy| {
            if (std.mem.eql(u8, &copy.digest, &file.digest)) in_block = true;
        }
        var by_record = false;
        for (records.items) |stored| {
            if (std.mem.eql(u8, &stored.record.vmlinuz, &file.digest) or std.mem.eql(u8, &stored.record.initramfs, &file.digest)) by_record = true;
        }
        try testing.expectEqual(in_block, file.installed);
        try testing.expectEqual(by_record, file.nums.len > 0);
        // The kernels block's copies come first.
        if (i > 0 and file.installed) try testing.expect(files[i - 1].installed);
    }

    const checks = try arena.alloc(StoreCheck, files.len);
    var problems: usize = 0;
    var damaged: usize = 0;
    var restorable: usize = 0;
    var copies: std.ArrayList(plan.StoreCopy) = .empty;
    var left_store: usize = 0;
    for (files, checks) |file, *check| {
        check.* = .{ .file = file, .state = smith.value(StoreState), .size = smith.valueRangeAtMost(u64, 0, 1 << 32) };
        if (smith.value(bool)) check.source = .{ .name = "vmlinuz-6.18.67_1", .size = smith.valueRangeAtMost(u64, 0, 1 << 32) };
        if (check.state == .intact) continue;
        problems += 1;
        if (check.state == .damaged) damaged += 1;
        if (check.source != null) restorable += 1;
        if (smith.value(bool)) {
            try copies.append(arena, .{ .source = "vmlinuz-6.18.67_1", .digest = file.digest });
        } else if (file.nums.len > 0) {
            left_store += 1;
        }
    }
    const empty = try arena.alloc(EmptyFile, smith.valueRangeAtMost(u8, 0, 3));
    for (empty) |*file| file.* = .{ .name = "vmlinuz-6.18.66_1", .role = smith.value(layout.FileRole) };
    const efi = try arena.alloc(EfiCheck, smith.valueRangeAtMost(u8, 0, 3));
    var differing: usize = 0;
    for (efi) |*check| {
        check.* = .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .differs = smith.value(bool) };
        if (check.differs) differing += 1;
    }
    const findings: Findings = .{
        .store = checks,
        .empty = empty,
        .kernels = smith.valueRangeAtMost(u8, 0, 3),
        .efi = efi,
        .enrolled = enrolled,
        .unhashed = unhashed,
        .secure_boot = secure_boot,
    };

    var aw: Io.Writer.Allocating = .init(arena);
    const repairable: Repairable = .{ .store = smith.value(bool), .efi = smith.value(bool), .enrolled = smith.value(bool), .kernel_copies = smith.value(bool) };
    try writeReport(&aw.writer, findings, test_paths, repairable);
    const last = try expectLines(aw.written(), problems + empty.len + differing + mismatches + 1);
    try testing.expect(std.mem.startsWith(u8, last, "limen: checked ") or std.mem.eql(u8, last, "limen: nothing to check"));

    var warnings: Io.Writer.Allocating = .init(arena);
    try writeUnhashed(&warnings.writer, findings, .{ .esp = "/boot", .conf = "/boot/limine.conf" });
    _ = try expectLines(warnings.written(), unhashed.len);

    // What a repair leaves is printed one line each.
    const repaired: Repaired = .{ .records_planned = smith.value(bool), .copies = copies.items };
    const left = leftProblemCount(findings, repaired);
    try testing.expectEqual(empty.len + (if (repaired.records_planned) 0 else left_store) + (if (secure_boot) 0 else mismatches), left);
    var left_text: Io.Writer.Allocating = .init(arena);
    try writeLeftProblems(&left_text.writer, findings, test_paths, repaired);
    _ = try expectLines(left_text.written(), left);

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

/// Checks that `text` is `count` lines that each start with limen's prefix, and returns the last.
fn expectLines(text: []const u8, count: usize) ![]const u8 {
    if (count == 0) {
        try testing.expectEqualStrings("", text);
        return "";
    }
    try testing.expect(std.mem.endsWith(u8, text, "\n"));
    var line_count: usize = 0;
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    while (lines.next()) |line| {
        try testing.expect(std.mem.startsWith(u8, line, "limen: "));
        line_count += 1;
        last = line;
    }
    try testing.expectEqual(count, line_count);
    return last;
}

test "fuzz: the paths without a hash are option lines outside limen's blocks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzUnhashed, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzUnhashed(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [4096]u8 = undefined;
    const fragments = [_][]const u8{
        "/Linux",
        "//Sub",
        "    protocol: linux",
        "    protocol: efi",
        "    protocol: multiboot2",
        "    path: boot():/vmlinuz",
        "    PATH:boot():/vmlinuz#abc",
        "    module_path: boot():/initramfs.img",
        "    dtb_path: boot():/board.dtb",
        "    image_path: boot():/x.efi",
        "global_dtb: boot():/board.dtb",
        "wallpaper: boot():/bg.png",
        limine_conf.kernels_begin,
        limine_conf.kernels_end,
        limine_conf.snapshots_begin,
        limine_conf.snapshots_end,
    };
    const text = fuzz_support.lines(smith, &buf, &fragments);
    const found = try unhashedPaths(arena, text);
    const blocks: limine_conf.Blocks = switch (limine_conf.findBlocks(text)) {
        .ok => |b| b,
        .problem => .{ .kernels = null, .snapshots = null },
    };
    var lines: limine_conf.LineIterator = .{ .text = text };
    var number: usize = 0;
    var next: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        if (next == found.len or found[next].line != number) continue;
        const option = found[next].option;
        next += 1;
        try testing.expect(!insideAny(blocks, line.start));
        try testing.expect(std.mem.findScalar(u8, line.content, '#') == null);
        const value = optionValue(std.mem.trimStart(u8, line.content, blanks), option) orelse return error.TestUnexpectedResult;
        try testing.expect(value.len > 0);
    }
    // Every finding names a line of the text, in order.
    try testing.expectEqual(found.len, next);
}

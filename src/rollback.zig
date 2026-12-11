const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const cmdline = @import("cmdline.zig");
const fuzz_support = @import("fuzz_support.zig");
const layout = @import("layout.zig");
const mountinfo = @import("mountinfo.zig");

const broken_suffix = ".broken";

/// Compares by component: the kernel shows `/a/b` in mountinfo whatever slashes the command line wrote.
pub fn samePath(a: []const u8, b: []const u8) bool {
    var left = std.mem.tokenizeScalar(u8, a, '/');
    var right = std.mem.tokenizeScalar(u8, b, '/');
    while (true) {
        const l = left.next();
        const r = right.next();
        if (l == null or r == null) return l == null and r == null;
        if (!std.mem.eql(u8, l.?, r.?)) return false;
    }
}

pub fn isInside(path: []const u8, dir: []const u8) bool {
    var inner = std.mem.tokenizeScalar(u8, path, '/');
    var outer = std.mem.tokenizeScalar(u8, dir, '/');
    while (outer.next()) |component| {
        const next = inner.next() orelse return false;
        if (!std.mem.eql(u8, component, next)) return false;
    }
    return true;
}

pub const Names = struct { root: []const u8, broken: []const u8 };

/// Whether a component of `path` is `.` or `..`, which the kernel resolves when it mounts the path.
fn hasDotComponent(path: []const u8) bool {
    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return true;
    }
    return false;
}

pub fn names(arena: Allocator, macro_value: []const u8) Allocator.Error!?Names {
    const subvol = cmdline.rootflagsSubvol(macro_value) orelse return null;
    if (hasDotComponent(subvol)) return null;
    var root: std.ArrayList(u8) = .empty;
    var components = std.mem.tokenizeScalar(u8, subvol, '/');
    while (components.next()) |component| {
        try root.append(arena, '/');
        try root.appendSlice(arena, component);
    }
    if (root.items.len == 0) return null;
    return .{
        .root = root.items,
        .broken = try std.mem.concat(arena, u8, &.{ root.items, broken_suffix }),
    };
}

pub fn snapshotPath(arena: Allocator, subvol_prefix: []const u8, num: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "/{s}/{d}/snapshot", .{ std.mem.trim(u8, subvol_prefix, "/"), num });
}

pub fn runningRoot(mounts: []const mountinfo.Mount) ?[]const u8 {
    var root: ?mountinfo.Mount = null;
    for (mounts) |mount| {
        if (std.mem.eql(u8, mount.mount_point, "/")) root = mount;
    }
    const mount = root orelse return null;
    if (!std.mem.eql(u8, mount.fstype, "btrfs")) return null;
    return mount.subvol;
}

pub fn replacedRoot(mounts: []const mountinfo.Mount, cmdline_text: []const u8) ?[]const u8 {
    const running = runningRoot(mounts) orelse return null;
    const booted = cmdline.rootflagsSubvol(cmdline_text) orelse return null;
    if (std.mem.trim(u8, booted, "/").len == 0) return null;
    // mountinfo shows the path the kernel resolved, so with a `.` or `..` every boot would read as a replaced root.
    // rollback refuses a root named so (`names`), so this misses only a rollback done by hand.
    if (hasDotComponent(booted)) return null;
    if (samePath(running, booted)) return null;
    return running;
}

pub const Boot = union(enum) {
    snapshot,
    normal: struct { running: ?[]const u8, booted: ?[]const u8 },
    replaced: []const u8,
};

pub const Subvolume = struct { path: []const u8, id: u64 };

/// What limen learned of the top level: `others` exist but are no subvolume, every path not listed is absent.
pub const Top = struct {
    subvolumes: []const Subvolume = &.{},
    others: []const []const u8 = &.{},
    default_id: u64 = 5,
};

pub const Entry = union(enum) { absent, other, subvolume: u64 };

pub fn entryAt(top: Top, path: []const u8) Entry {
    for (top.subvolumes) |subvolume| {
        if (samePath(subvolume.path, path)) return .{ .subvolume = subvolume.id };
    }
    for (top.others) |other| {
        if (samePath(other, path)) return .other;
    }
    return .absent;
}

pub fn nestedIn(arena: Allocator, top: Top, path: []const u8) Allocator.Error![]const []const u8 {
    var nested: std.ArrayList([]const u8) = .empty;
    for (top.subvolumes) |candidate| {
        if (!isBelow(candidate.path, path)) continue;
        const shadowed = for (top.subvolumes) |between| {
            if (isBelow(between.path, path) and isBelow(candidate.path, between.path)) break true;
        } else false;
        if (!shadowed) try nested.append(arena, candidate.path);
    }
    return nested.items;
}

fn isBelow(path: []const u8, dir: []const u8) bool {
    return isInside(path, dir) and !samePath(path, dir);
}

pub const Problem = union(enum) {
    snapshots_inside: []const u8,
    running_root: struct { running: []const u8, root: []const u8 },
    boot_not_root: []const u8,
    not_subvolume: []const u8,
    broken_exists: []const u8,
    no_broken: []const u8,
    nested_in_broken: struct { nested: []const []const u8, root: []const u8 },
    broken_is_default: Names,
};

fn runsFrom(running: ?[]const u8, path: []const u8) bool {
    return if (running) |r| samePath(r, path) else false;
}

/// A normal boot runs from the root, and its command line names it, so that limen recognizes the replaced root that
/// follows an exchange.
fn normalBootProblem(root_names: Names, normal: @FieldType(Boot, "normal")) ?Problem {
    if (!runsFrom(normal.running, root_names.root)) {
        return .{ .running_root = .{ .running = normal.running orelse "", .root = root_names.root } };
    }
    if (!runsFrom(normal.booted, root_names.root)) return .{ .boot_not_root = root_names.root };
    return null;
}

pub fn rollbackBootProblem(root_names: Names, subvol_prefix: []const u8, boot: Boot) ?Problem {
    if (isInside(subvol_prefix, root_names.root)) return .{ .snapshots_inside = root_names.root };
    return switch (boot) {
        .snapshot => null,
        .replaced => |running| .{ .running_root = .{ .running = running, .root = root_names.root } },
        .normal => |normal| normalBootProblem(root_names, normal),
    };
}

pub fn rollbackTopProblem(root_names: Names, snapshot: []const u8, top: Top) ?Problem {
    if (entryAt(top, root_names.root) != .subvolume) return .{ .not_subvolume = root_names.root };
    if (entryAt(top, snapshot) != .subvolume) return .{ .not_subvolume = snapshot };
    if (entryAt(top, root_names.broken) != .absent) return .{ .broken_exists = root_names.broken };
    return null;
}

pub fn finishRootProblem(root_names: Names, running: ?[]const u8) ?Problem {
    if (runsFrom(running, root_names.root)) return null;
    return .{ .running_root = .{ .running = running orelse "", .root = root_names.root } };
}

pub const FinishTop = union(enum) { delete_broken: bool, problem: Problem };

pub fn finishTop(arena: Allocator, root_names: Names, top: Top) Allocator.Error!FinishTop {
    const id = switch (entryAt(top, root_names.broken)) {
        .absent => return .{ .delete_broken = false },
        .other => return .{ .problem = .{ .not_subvolume = root_names.broken } },
        .subvolume => |id| id,
    };
    const nested = try nestedIn(arena, top, root_names.broken);
    if (nested.len > 0) {
        return .{ .problem = .{ .nested_in_broken = .{ .nested = nested, .root = root_names.root } } };
    }
    if (id == top.default_id) return .{ .problem = .{ .broken_is_default = root_names } };
    return .{ .delete_broken = true };
}

pub fn undoBootProblem(root_names: Names, subvol_prefix: []const u8, boot: Boot) ?Problem {
    if (isInside(subvol_prefix, root_names.root)) return .{ .snapshots_inside = root_names.root };
    return switch (boot) {
        .snapshot => null,
        .normal => |normal| normalBootProblem(root_names, normal),
        .replaced => |replaced| if (samePath(replaced, root_names.broken))
            null
        else
            .{ .running_root = .{ .running = replaced, .root = root_names.root } },
    };
}

pub fn undoTopProblem(root_names: Names, top: Top) ?Problem {
    if (entryAt(top, root_names.root) != .subvolume) return .{ .not_subvolume = root_names.root };
    return switch (entryAt(top, root_names.broken)) {
        .absent => .{ .no_broken = root_names.broken },
        .other => .{ .not_subvolume = root_names.broken },
        .subvolume => null,
    };
}

pub fn skippedFiles(arena: Allocator, skipped: []const layout.Kernel) Allocator.Error![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for (skipped) |kernel| {
        try files.append(arena, kernel.vmlinuz.name);
        if (kernel.initramfs) |initramfs| try files.append(arena, initramfs.name);
    }
    return files.items;
}

pub const FinishSpace = struct { freed: u64, largest: layout.Sizes };

pub fn finishSpace(
    arena: Allocator,
    esp_files: []const layout.EspFile,
    deletes: []const []const u8,
) Allocator.Error!FinishSpace {
    var freed: u64 = 0;
    var kept: std.ArrayList(layout.EspFile) = .empty;
    for (esp_files) |file| {
        if (isListed(deletes, file.name)) {
            freed += file.size;
        } else {
            try kept.append(arena, file);
        }
    }
    return .{
        .freed = freed,
        .largest = layout.largestFiles(.{ .esp_files = kept.items, .versions_with_modules = &.{} }),
    };
}

fn isListed(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn arenaFor(state: *std.heap.ArenaAllocator) Allocator {
    state.* = .init(testing.allocator);
    return state.allocator();
}

fn namesOf(arena: Allocator, macro_value: []const u8) !Names {
    return (try names(arena, macro_value)).?;
}

const fixture: Names = .{ .root = "/@", .broken = "/@.broken" };

fn btrfsRoot(subvol: []const u8) mountinfo.Mount {
    return .{ .dev = "0:30", .root = "/", .mount_point = "/", .fstype = "btrfs", .source = "/dev/sda2", .subvol = subvol };
}

test "the root names come from the last rootflags of the macro" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const plain = (try names(arena, "root=UUID=x rootflags=subvol=@,compress=zstd rw")).?;
    try testing.expectEqualStrings("/@", plain.root);
    try testing.expectEqualStrings("/@.broken", plain.broken);
    const slashes = (try names(arena, "rootflags=subvol=/a//b/")).?;
    try testing.expectEqualStrings("/a/b", slashes.root);
    try testing.expectEqualStrings("/a/b.broken", slashes.broken);
    try testing.expectEqual(null, try names(arena, "rootflags=subvol=/"));
    try testing.expectEqual(null, try names(arena, "rootflags=subvol=/@/../x"));
    try testing.expectEqual(null, try names(arena, "rootflags=subvol=/./x"));
    try testing.expectEqual(null, try names(arena, "root=UUID=x rw"));
}

test "the snapshot path joins the prefix, the number and the leaf" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    try testing.expectEqualStrings("/@snapshots/4/snapshot", try snapshotPath(arena, "/@snapshots", 4));
    try testing.expectEqualStrings("/@snapshots/4/snapshot", try snapshotPath(arena, "@snapshots/", 4));
}

test "the replaced root needs a boot subvolume that differs from the running one" {
    const command_line = "root=UUID=x rootflags=subvol=/@ rw";
    try testing.expectEqualStrings("/@.broken", replacedRoot(&.{btrfsRoot("/@.broken")}, command_line).?);
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("@")}, command_line));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@.broken")}, "root=UUID=x rw"));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@.broken")}, "rootflags=subvolid=256"));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@")}, "rootflags=subvol=/./@"));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@")}, "rootflags=subvol=/x/../@"));
    var overlay = btrfsRoot("/@.broken");
    overlay.fstype = "overlay";
    try testing.expectEqual(null, replacedRoot(&.{overlay}, command_line));
    var ext4 = btrfsRoot("/@.broken");
    ext4.fstype = "ext4";
    ext4.subvol = null;
    try testing.expectEqual(null, replacedRoot(&.{ext4}, command_line));
}

test "paths compare by component" {
    try testing.expect(samePath("/a//b", "/a/b"));
    try testing.expect(samePath("a/b/", "/a/b"));
    try testing.expect(!samePath("/@", "/@x"));
    try testing.expect(!isInside("/@x", "/@"));
    try testing.expect(isInside("/@//x", "/@"));
    try testing.expect(!isInside("/@", "/@/x"));
}

test "a doubled slash on the command line is no replaced root" {
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/a/b")}, "rootflags=subvol=/a//b"));
}

test "rollback refuses snapshots inside the root and a boot that did not start the root" {
    try testing.expectEqualStrings(
        "/@",
        rollbackBootProblem(fixture, "/@/.snapshots", .snapshot).?.snapshots_inside,
    );

    const wrong_root = rollbackBootProblem(fixture, "/@snapshots", .{ .normal = .{ .running = "/@root", .booted = "/@" } }).?;
    try testing.expectEqualStrings("/@root", wrong_root.running_root.running);
    try testing.expectEqualStrings("/@", wrong_root.running_root.root);

    const edited = rollbackBootProblem(fixture, "/@snapshots", .{ .normal = .{ .running = "/@", .booted = null } }).?;
    try testing.expectEqualStrings("/@", edited.boot_not_root);

    try testing.expectEqual(null, rollbackBootProblem(fixture, "/@snapshots", .{ .normal = .{ .running = "/@", .booted = "@" } }));
    try testing.expectEqual(null, rollbackBootProblem(fixture, "/@snapshots", .snapshot));
}

test "rollback needs the root and the snapshot as subvolumes and no old root" {
    const snapshot = "/@snapshots/4/snapshot";
    const only_root_listed = rollbackTopProblem(fixture, snapshot, .{ .others = &.{"/@"} }).?;
    try testing.expectEqualStrings("/@", only_root_listed.not_subvolume);

    const no_snapshot = rollbackTopProblem(fixture, snapshot, .{ .subvolumes = &.{.{ .path = "/@", .id = 256 }} }).?;
    try testing.expectEqualStrings(snapshot, no_snapshot.not_subvolume);

    const both: []const Subvolume = &.{ .{ .path = "/@", .id = 256 }, .{ .path = snapshot, .id = 300 } };
    const other_broken = rollbackTopProblem(fixture, snapshot, .{ .subvolumes = both, .others = &.{"/@.broken"} }).?;
    try testing.expectEqualStrings("/@.broken", other_broken.broken_exists);

    const with_broken: []const Subvolume = &.{ .{ .path = "/@", .id = 256 }, .{ .path = snapshot, .id = 300 }, .{ .path = "/@.broken", .id = 301 } };
    const subvolume_broken = rollbackTopProblem(fixture, snapshot, .{ .subvolumes = with_broken }).?;
    try testing.expectEqualStrings("/@.broken", subvolume_broken.broken_exists);

    try testing.expectEqual(null, rollbackTopProblem(fixture, snapshot, .{ .subvolumes = both }));
}

test "nested subvolumes are the direct ones inside a path" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const top: Top = .{ .subvolumes = &.{
        .{ .path = "/@/a", .id = 300 },
        .{ .path = "/@/a/b", .id = 301 },
        .{ .path = "/@b", .id = 302 },
        .{ .path = "/@.broken/x", .id = 303 },
    } };
    const in_root = try nestedIn(arena, top, "/@");
    try testing.expectEqual(1, in_root.len);
    try testing.expectEqualStrings("/@/a", in_root[0]);
    const in_broken = try nestedIn(arena, top, "/@.broken");
    try testing.expectEqual(1, in_broken.len);
    try testing.expectEqualStrings("/@.broken/x", in_broken[0]);
}

test "finish deletes a plain old root subvolume only" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    try testing.expectEqual(FinishTop{ .delete_broken = false }, try finishTop(arena, fixture, .{}));

    const other = try finishTop(arena, fixture, .{ .others = &.{"/@.broken"} });
    try testing.expectEqualStrings("/@.broken", other.problem.not_subvolume);

    const plain: Top = .{ .subvolumes = &.{.{ .path = "/@.broken", .id = 301 }} };
    try testing.expectEqual(FinishTop{ .delete_broken = true }, try finishTop(arena, fixture, plain));

    const with_nested: Top = .{ .subvolumes = &.{
        .{ .path = "/@.broken", .id = 301 },
        .{ .path = "/@.broken/var/lib/machines", .id = 302 },
    } };
    const nested = (try finishTop(arena, fixture, with_nested)).problem.nested_in_broken;
    try testing.expectEqual(1, nested.nested.len);
    try testing.expectEqualStrings("/@.broken/var/lib/machines", nested.nested[0]);
    try testing.expectEqualStrings("/@", nested.root);

    const is_default: Top = .{ .subvolumes = &.{.{ .path = "/@.broken", .id = 301 }}, .default_id = 301 };
    const default = (try finishTop(arena, fixture, is_default)).problem.broken_is_default;
    try testing.expectEqualStrings("/@.broken", default.broken);

    try testing.expectEqual(null, finishRootProblem(fixture, "/@"));
    try testing.expectEqualStrings("", finishRootProblem(fixture, null).?.running_root.running);
    try testing.expectEqualStrings("/@.broken", finishRootProblem(fixture, "/@.broken").?.running_root.running);
}

test "undo needs both roots and runs from one of them" {
    const prefix = "/@snapshots";
    try testing.expectEqual(null, undoBootProblem(fixture, prefix, .{ .normal = .{ .running = "/@", .booted = "@" } }));
    const edited = undoBootProblem(fixture, prefix, .{ .normal = .{ .running = "/@", .booted = null } }).?;
    try testing.expectEqualStrings("/@", edited.boot_not_root);
    const wrong_root = undoBootProblem(fixture, prefix, .{ .normal = .{ .running = "/@.broken", .booted = "/@" } }).?;
    try testing.expectEqualStrings("/@.broken", wrong_root.running_root.running);
    try testing.expectEqual(null, undoBootProblem(fixture, prefix, .{ .replaced = "/@.broken" }));
    try testing.expectEqual(null, undoBootProblem(fixture, prefix, .snapshot));

    const stray = undoBootProblem(fixture, prefix, .{ .replaced = "/@old" }).?;
    try testing.expectEqualStrings("/@old", stray.running_root.running);
    try testing.expectEqualStrings("/@", stray.running_root.root);
    try testing.expectEqualStrings("/@", undoBootProblem(fixture, "/@/.snapshots", .snapshot).?.snapshots_inside);

    const only_root: Top = .{ .subvolumes = &.{.{ .path = "/@", .id = 256 }} };
    try testing.expectEqualStrings("/@.broken", undoTopProblem(fixture, only_root).?.no_broken);
    const both: Top = .{ .subvolumes = &.{ .{ .path = "/@", .id = 256 }, .{ .path = "/@.broken", .id = 301 } } };
    try testing.expectEqual(null, undoTopProblem(fixture, both));
}

test "finish deletes the files of the skipped kernels" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const files = try skippedFiles(arena, &.{
        .{
            .version = "6.18.67_1",
            .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 1 },
            .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 2 },
        },
        .{ .version = "6.18.66_1", .vmlinuz = .{ .name = "vmlinuz-6.18.66_1", .size = 1 }, .initramfs = null },
    });
    try testing.expectEqual(3, files.len);
    try testing.expectEqualStrings("vmlinuz-6.18.67_1", files[0]);
    try testing.expectEqualStrings("initramfs-6.18.67_1.img", files[1]);
    try testing.expectEqualStrings("vmlinuz-6.18.66_1", files[2]);
}

test "the deleted files count as freed and leave the largest" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const space = try finishSpace(arena, &.{
        .{ .name = "vmlinuz-a", .size = 10 },
        .{ .name = "initramfs-a.img", .size = 40 },
        .{ .name = "vmlinuz-b", .size = 30 },
        .{ .name = "initramfs-b.img", .size = 20 },
    }, &.{ "vmlinuz-b", "initramfs-b.img" });
    try testing.expectEqual(50, space.freed);
    try testing.expectEqual(10, space.largest.vmlinuz);
    try testing.expectEqual(40, space.largest.initramfs);
}

const path_fragments = [_][]const u8{ "", "/", "@", "@.broken", "@snapshots", "x", ".", ".." };

fn drawPath(arena: Allocator, smith: *testing.Smith) Allocator.Error![]const u8 {
    var path: std.ArrayList(u8) = .empty;
    const parts = smith.valueRangeAtMost(u8, 0, 4);
    for (0..parts) |i| {
        if (i > 0) try path.append(arena, '/');
        try path.appendSlice(arena, path_fragments[smith.index(path_fragments.len)]);
    }
    return path.items;
}

fn drawTop(arena: Allocator, smith: *testing.Smith) Allocator.Error!Top {
    const subvolumes = try arena.alloc(Subvolume, smith.valueRangeAtMost(u8, 0, 6));
    for (subvolumes) |*subvolume| {
        subvolume.* = .{ .path = try drawPath(arena, smith), .id = smith.valueRangeAtMost(u64, 256, 262) };
    }
    const others = try arena.alloc([]const u8, smith.valueRangeAtMost(u8, 0, 2));
    for (others) |*other| other.* = try drawPath(arena, smith);
    return .{ .subvolumes = subvolumes, .others = others, .default_id = smith.valueRangeAtMost(u64, 255, 262) };
}

fn drawBoot(arena: Allocator, smith: *testing.Smith) Allocator.Error!Boot {
    return switch (smith.index(3)) {
        0 => .snapshot,
        1 => .{ .replaced = try drawPath(arena, smith) },
        else => .{ .normal = .{
            .running = if (smith.value(bool)) try drawPath(arena, smith) else null,
            .booted = if (smith.value(bool)) try drawPath(arena, smith) else null,
        } },
    };
}

fn drawMountinfo(arena: Allocator, smith: *testing.Smith) ![]const mountinfo.Mount {
    const fstypes = [_][]const u8{ "btrfs", "ext4", "overlay" };
    const mount_points = [_][]const u8{ "/", "/", "/boot" };
    var text: std.ArrayList(u8) = .empty;
    for (0..smith.valueRangeAtMost(u8, 0, 4)) |_| {
        try text.print(arena, "36 1 0:30 / {s} rw - {s} /dev/sda2 rw,subvol={s}\n", .{
            mount_points[smith.index(mount_points.len)],
            fstypes[smith.index(fstypes.len)],
            try drawPath(arena, smith),
        });
    }
    return mountinfo.parse(arena, text.items);
}

const kernel_versions = [_][]const u8{ "6.18.60_1", "6.18.67_1", "6.12.1_1" };

fn drawKernels(arena: Allocator, smith: *testing.Smith) Allocator.Error![]const layout.Kernel {
    const kernels = try arena.alloc(layout.Kernel, smith.valueRangeAtMost(u8, 0, 3));
    for (kernels) |*kernel| {
        const version = kernel_versions[smith.index(kernel_versions.len)];
        kernel.* = .{
            .version = version,
            .vmlinuz = .{ .name = try std.fmt.allocPrint(arena, "vmlinuz-{s}", .{version}), .size = smith.value(u32) },
            .initramfs = if (smith.value(bool))
                .{ .name = try std.fmt.allocPrint(arena, "initramfs-{s}.img", .{version}), .size = smith.value(u32) }
            else
                null,
        };
    }
    return kernels;
}

const esp_names = [_][]const u8{
    "vmlinuz-6.18.60_1",
    "initramfs-6.18.60_1.img",
    "vmlinuz-6.18.67_1",
    "initramfs-6.18.67_1.img",
    "vmlinuz-6.12.1_1",
    "initramfs-6.12.1_1.img",
    "initramfs-6.18.60_1.img.old",
    "limine.conf",
};

fn drawEspFiles(arena: Allocator, smith: *testing.Smith) Allocator.Error![]const layout.EspFile {
    const files = try arena.alloc(layout.EspFile, smith.valueRangeAtMost(u8, 0, 8));
    for (files) |*file| file.* = .{ .name = esp_names[smith.index(esp_names.len)], .size = smith.value(u32) };
    return files;
}

test "fuzz: rollback paths stay on the top level, a passed check means what it checks, and finish frees what it deletes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzRollback, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzRollback(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const macro_value = try std.fmt.allocPrint(arena, "root=UUID=x rootflags=subvol={s},compress=zstd rw", .{try drawPath(arena, smith)});
    var line_buf: [256]u8 = undefined;
    const command_line = fuzz_support.lines(smith, &line_buf, &.{
        "root=UUID=x",
        "rootflags=subvol=@",
        "rootflags=subvol=/@.broken",
        "rootflags=subvol=/./@",
        "rootflags=subvol=/x/../@",
        "rootflags=subvol=",
        "rootflags=subvolid=256",
        "rw",
    });
    const mounts = try drawMountinfo(arena, smith);
    const top = try drawTop(arena, smith);
    const boot = try drawBoot(arena, smith);
    const prefix = try drawPath(arena, smith);
    const snapshot = try drawPath(arena, smith);
    const kernels = try drawKernels(arena, smith);
    const esp_files = try drawEspFiles(arena, smith);

    if (replacedRoot(mounts, command_line)) |replaced| {
        try testing.expectEqualStrings(runningRoot(mounts).?, replaced);
        const booted = cmdline.rootflagsSubvol(command_line).?;
        try testing.expect(std.mem.trim(u8, booted, "/").len > 0);
        try testing.expect(!hasDotComponent(booted));
        try testing.expect(!samePath(replaced, booted));
    }

    const deleted = try skippedFiles(arena, kernels);
    var listed: usize = 0;
    for (kernels) |kernel| {
        try testing.expect(listed < deleted.len);
        try testing.expectEqualStrings(kernel.vmlinuz.name, deleted[listed]);
        listed += 1;
        const initramfs = kernel.initramfs orelse continue;
        try testing.expect(listed < deleted.len);
        try testing.expectEqualStrings(initramfs.name, deleted[listed]);
        listed += 1;
    }
    try testing.expectEqual(listed, deleted.len);

    const space = try finishSpace(arena, esp_files, deleted);
    var freed: u64 = 0;
    var largest_kept: layout.Sizes = .{ .vmlinuz = 0, .initramfs = 0 };
    for (esp_files) |file| {
        const is_deleted = for (deleted) |name| {
            if (std.mem.eql(u8, name, file.name)) break true;
        } else false;
        if (is_deleted) {
            freed += file.size;
            continue;
        }
        const own = layout.largestFiles(.{ .esp_files = &.{file}, .versions_with_modules = &.{} });
        largest_kept.vmlinuz = @max(largest_kept.vmlinuz, own.vmlinuz);
        largest_kept.initramfs = @max(largest_kept.initramfs, own.initramfs);
    }
    try testing.expectEqual(freed, space.freed);
    try testing.expectEqual(largest_kept, space.largest);

    for (top.subvolumes) |candidate| {
        for (try nestedIn(arena, top, candidate.path)) |inner| {
            try testing.expect(isInside(inner, candidate.path));
            try testing.expect(!samePath(inner, candidate.path));
        }
    }

    const found = (try names(arena, macro_value)) orelse return;
    const root = found.root;
    try testing.expect(root[0] == '/' and (root.len == 1 or root[1] != '/'));
    var components = std.mem.splitScalar(u8, root[1..], '/');
    while (components.next()) |component| {
        try testing.expect(component.len > 0);
        try testing.expect(!std.mem.eql(u8, component, "."));
        try testing.expect(!std.mem.eql(u8, component, ".."));
    }
    try testing.expect(samePath(root, cmdline.rootflagsSubvol(macro_value).?));
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ root, ".broken" }), found.broken);

    if (rollbackBootProblem(found, prefix, boot) == null) {
        try testing.expect(!isInside(prefix, root));
        switch (boot) {
            .snapshot => {},
            .normal => |normal| {
                try testing.expect(samePath(normal.running.?, root));
                try testing.expect(samePath(normal.booted.?, root));
            },
            .replaced => return error.ReplacedPassed,
        }
    }

    const running = runningRoot(mounts);
    if (finishRootProblem(found, running) == null) try testing.expect(running != null and samePath(running.?, root));

    if (undoBootProblem(found, prefix, boot) == null) {
        try testing.expect(!isInside(prefix, root));
        switch (boot) {
            .snapshot => {},
            .normal => |normal| {
                try testing.expect(samePath(normal.running.?, root));
                try testing.expect(samePath(normal.booted.?, root));
            },
            .replaced => |replaced| try testing.expect(samePath(replaced, found.broken)),
        }
    }

    if (rollbackTopProblem(found, snapshot, top) == null) {
        try testing.expect(entryAt(top, root) == .subvolume);
        try testing.expect(entryAt(top, snapshot) == .subvolume);
        try testing.expect(entryAt(top, found.broken) == .absent);
    }

    switch (try finishTop(arena, found, top)) {
        .delete_broken => |delete| switch (entryAt(top, found.broken)) {
            .absent => try testing.expect(!delete),
            .subvolume => |id| {
                try testing.expect(delete);
                try testing.expect(id != top.default_id);
                try testing.expectEqual(0, (try nestedIn(arena, top, found.broken)).len);
            },
            .other => return error.OtherDeleted,
        },
        .problem => {},
    }

    if (undoTopProblem(found, top) == null) {
        try testing.expect(entryAt(top, root) == .subvolume);
        try testing.expect(entryAt(top, found.broken) == .subvolume);
    }
}

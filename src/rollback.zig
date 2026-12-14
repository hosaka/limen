const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const cmdline = @import("cmdline.zig");
const fuzz_support = @import("fuzz_support.zig");
const layout = @import("layout.zig");
const mountinfo = @import("mountinfo.zig");
const record = @import("record.zig");
const restore = @import("restore.zig");
const rollback_marker = @import("rollback_marker.zig");
const store = @import("store.zig");

const old_suffix = ".old";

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

pub const Names = struct { root: []const u8, old: []const u8 };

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
        .old = try std.mem.concat(arena, u8, &.{ root.items, old_suffix }),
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
    old_exists: []const u8,
    no_old: []const u8,
    nested_in_old: struct { nested: []const []const u8, root: []const u8 },
    old_is_default: Names,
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
    if (entryAt(top, root_names.old) != .absent) return .{ .old_exists = root_names.old };
    return null;
}

pub fn finishRootProblem(root_names: Names, running: ?[]const u8) ?Problem {
    if (runsFrom(running, root_names.root)) return null;
    return .{ .running_root = .{ .running = running orelse "", .root = root_names.root } };
}

pub const FinishTop = union(enum) { delete_old: bool, problem: Problem };

pub fn finishTop(arena: Allocator, root_names: Names, top: Top) Allocator.Error!FinishTop {
    const id = switch (entryAt(top, root_names.old)) {
        .absent => return .{ .delete_old = false },
        .other => return .{ .problem = .{ .not_subvolume = root_names.old } },
        .subvolume => |id| id,
    };
    const nested = try nestedIn(arena, top, root_names.old);
    if (nested.len > 0) {
        return .{ .problem = .{ .nested_in_old = .{ .nested = nested, .root = root_names.root } } };
    }
    if (id == top.default_id) return .{ .problem = .{ .old_is_default = root_names } };
    return .{ .delete_old = true };
}

pub fn undoBootProblem(root_names: Names, subvol_prefix: []const u8, boot: Boot) ?Problem {
    if (isInside(subvol_prefix, root_names.root)) return .{ .snapshots_inside = root_names.root };
    return switch (boot) {
        .snapshot => null,
        .normal => |normal| normalBootProblem(root_names, normal),
        .replaced => |replaced| if (samePath(replaced, root_names.old))
            null
        else
            .{ .running_root = .{ .running = replaced, .root = root_names.root } },
    };
}

pub fn undoTopProblem(root_names: Names, top: Top) ?Problem {
    if (entryAt(top, root_names.root) != .subvolume) return .{ .not_subvolume = root_names.root };
    return switch (entryAt(top, root_names.old)) {
        .absent => .{ .no_old = root_names.old },
        .other => .{ .not_subvolume = root_names.old },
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

/// A file that the rollback marker lists and the ESP root lacks or holds with another digest, as `rollback --undo`
/// found it.
pub const Listed = struct {
    entry: rollback_marker.Entry,
    /// The digest of the ESP root's file of the entry's name, null when there is none.
    esp_digest: ?record.Digest,
    /// The digest of the store file named after the entry's digest, null when the store has none.
    store_digest: ?record.Digest,
};

/// Why an undo cannot put the listed files back. The names are ESP root names.
pub const PutBackProblem = union(enum) {
    store_copy_missing: []const u8,
    store_copy_damaged: []const u8,
    no_space: struct { name: []const u8, needed: u64, free: u64 },
};

pub const PutBackPlan = union(enum) { copies: []const restore.Copy, problem: PutBackProblem };

/// The copies from the store that put the listed files back, in the marker's order, or why the undo cannot make
/// them. Each copy is staged in full before it replaces the file of its name, so the ESP needs room for the
/// largest one.
pub fn planPutBack(arena: Allocator, listed: []const Listed, store_files: []const store.StoreFile, free: u64) Allocator.Error!PutBackPlan {
    const copies = try arena.alloc(restore.Copy, listed.len);
    for (listed, copies) |file, *copy| {
        const name = file.entry.name;
        const found = file.store_digest orelse return .{ .problem = .{ .store_copy_missing = name } };
        if (!std.mem.eql(u8, &found, &file.entry.digest)) return .{ .problem = .{ .store_copy_damaged = name } };
        const size = restore.storeFileSize(store_files, found[0..store.name_len]) orelse 0;
        copy.* = .{ .name = name, .digest = found, .size = size, .replaced = file.esp_digest };
    }
    var largest: ?restore.Copy = null;
    for (copies) |copy| {
        if (largest == null or copy.size > largest.?.size) largest = copy;
    }
    if (largest) |copy| {
        if (copy.size > free) return .{ .problem = .{ .no_space = .{ .name = copy.name, .needed = copy.size, .free = free } } };
    }
    return .{ .copies = copies };
}

/// The kernels input as the ESP root will be once `copies` are in it: each copy's name with its size and, for a
/// vmlinuz file whose header `headers` gives, that header's version.
pub fn afterPutBack(
    arena: Allocator,
    input: restore.KernelsInput,
    copies: []const restore.Copy,
    headers: []const layout.VmlinuzVersion,
) Allocator.Error!restore.KernelsInput {
    const files = try arena.alloc(layout.EspFile, copies.len);
    for (copies, files) |copy, *file| file.* = .{ .name = copy.name, .size = copy.size };
    var after = input;
    after.esp_files = try replacedByName(layout.EspFile, arena, input.esp_files, files);
    after.vmlinuz_versions = try replacedByName(layout.VmlinuzVersion, arena, input.vmlinuz_versions, headers);
    return after;
}

/// `items` with each of `replacements` in place of the item of its name, or after them when there is none.
fn replacedByName(comptime T: type, arena: Allocator, items: []const T, replacements: []const T) Allocator.Error![]const T {
    var result: std.ArrayList(T) = .empty;
    try result.appendSlice(arena, items);
    next: for (replacements) |replacement| {
        for (result.items) |*item| {
            if (std.mem.eql(u8, item.name, replacement.name)) {
                item.* = replacement;
                continue :next;
            }
        }
        try result.append(arena, replacement);
    }
    return result.items;
}

/// Whether an answer to a [y/N] question is yes: "y" or "yes" in any case, around ASCII whitespace.
pub fn isYes(answer: []const u8) bool {
    const word = std.mem.trim(u8, answer, &std.ascii.whitespace);
    return std.ascii.eqlIgnoreCase(word, "y") or std.ascii.eqlIgnoreCase(word, "yes");
}

fn arenaFor(state: *std.heap.ArenaAllocator) Allocator {
    state.* = .init(testing.allocator);
    return state.allocator();
}

fn namesOf(arena: Allocator, macro_value: []const u8) !Names {
    return (try names(arena, macro_value)).?;
}

const fixture: Names = .{ .root = "/@", .old = "/@.old" };

fn btrfsRoot(subvol: []const u8) mountinfo.Mount {
    return .{ .dev = "0:30", .root = "/", .mount_point = "/", .fstype = "btrfs", .source = "/dev/sda2", .subvol = subvol };
}

test "the root names come from the last rootflags of the macro" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const plain = (try names(arena, "root=UUID=x rootflags=subvol=@,compress=zstd rw")).?;
    try testing.expectEqualStrings("/@", plain.root);
    try testing.expectEqualStrings("/@.old", plain.old);
    const slashes = (try names(arena, "rootflags=subvol=/a//b/")).?;
    try testing.expectEqualStrings("/a/b", slashes.root);
    try testing.expectEqualStrings("/a/b.old", slashes.old);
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
    try testing.expectEqualStrings("/@.old", replacedRoot(&.{btrfsRoot("/@.old")}, command_line).?);
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("@")}, command_line));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@.old")}, "root=UUID=x rw"));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@.old")}, "rootflags=subvolid=256"));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@")}, "rootflags=subvol=/./@"));
    try testing.expectEqual(null, replacedRoot(&.{btrfsRoot("/@")}, "rootflags=subvol=/x/../@"));
    var overlay = btrfsRoot("/@.old");
    overlay.fstype = "overlay";
    try testing.expectEqual(null, replacedRoot(&.{overlay}, command_line));
    var ext4 = btrfsRoot("/@.old");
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
    const other_old = rollbackTopProblem(fixture, snapshot, .{ .subvolumes = both, .others = &.{"/@.old"} }).?;
    try testing.expectEqualStrings("/@.old", other_old.old_exists);

    const with_old: []const Subvolume = &.{ .{ .path = "/@", .id = 256 }, .{ .path = snapshot, .id = 300 }, .{ .path = "/@.old", .id = 301 } };
    const subvolume_old = rollbackTopProblem(fixture, snapshot, .{ .subvolumes = with_old }).?;
    try testing.expectEqualStrings("/@.old", subvolume_old.old_exists);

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
        .{ .path = "/@.old/x", .id = 303 },
    } };
    const in_root = try nestedIn(arena, top, "/@");
    try testing.expectEqual(1, in_root.len);
    try testing.expectEqualStrings("/@/a", in_root[0]);
    const in_old = try nestedIn(arena, top, "/@.old");
    try testing.expectEqual(1, in_old.len);
    try testing.expectEqualStrings("/@.old/x", in_old[0]);
}

test "finish deletes a plain old root subvolume only" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    try testing.expectEqual(FinishTop{ .delete_old = false }, try finishTop(arena, fixture, .{}));

    const other = try finishTop(arena, fixture, .{ .others = &.{"/@.old"} });
    try testing.expectEqualStrings("/@.old", other.problem.not_subvolume);

    const plain: Top = .{ .subvolumes = &.{.{ .path = "/@.old", .id = 301 }} };
    try testing.expectEqual(FinishTop{ .delete_old = true }, try finishTop(arena, fixture, plain));

    const with_nested: Top = .{ .subvolumes = &.{
        .{ .path = "/@.old", .id = 301 },
        .{ .path = "/@.old/var/lib/machines", .id = 302 },
    } };
    const nested = (try finishTop(arena, fixture, with_nested)).problem.nested_in_old;
    try testing.expectEqual(1, nested.nested.len);
    try testing.expectEqualStrings("/@.old/var/lib/machines", nested.nested[0]);
    try testing.expectEqualStrings("/@", nested.root);

    const is_default: Top = .{ .subvolumes = &.{.{ .path = "/@.old", .id = 301 }}, .default_id = 301 };
    const default = (try finishTop(arena, fixture, is_default)).problem.old_is_default;
    try testing.expectEqualStrings("/@.old", default.old);

    try testing.expectEqual(null, finishRootProblem(fixture, "/@"));
    try testing.expectEqualStrings("", finishRootProblem(fixture, null).?.running_root.running);
    try testing.expectEqualStrings("/@.old", finishRootProblem(fixture, "/@.old").?.running_root.running);
}

test "undo needs both roots and runs from one of them" {
    const prefix = "/@snapshots";
    try testing.expectEqual(null, undoBootProblem(fixture, prefix, .{ .normal = .{ .running = "/@", .booted = "@" } }));
    const edited = undoBootProblem(fixture, prefix, .{ .normal = .{ .running = "/@", .booted = null } }).?;
    try testing.expectEqualStrings("/@", edited.boot_not_root);
    const wrong_root = undoBootProblem(fixture, prefix, .{ .normal = .{ .running = "/@.old", .booted = "/@" } }).?;
    try testing.expectEqualStrings("/@.old", wrong_root.running_root.running);
    try testing.expectEqual(null, undoBootProblem(fixture, prefix, .{ .replaced = "/@.old" }));
    try testing.expectEqual(null, undoBootProblem(fixture, prefix, .snapshot));

    const stray = undoBootProblem(fixture, prefix, .{ .replaced = "/@old" }).?;
    try testing.expectEqualStrings("/@old", stray.running_root.running);
    try testing.expectEqualStrings("/@", stray.running_root.root);
    try testing.expectEqualStrings("/@", undoBootProblem(fixture, "/@/.snapshots", .snapshot).?.snapshots_inside);

    const only_root: Top = .{ .subvolumes = &.{.{ .path = "/@", .id = 256 }} };
    try testing.expectEqualStrings("/@.old", undoTopProblem(fixture, only_root).?.no_old);
    const both: Top = .{ .subvolumes = &.{ .{ .path = "/@", .id = 256 }, .{ .path = "/@.old", .id = 301 } } };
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

const digest_kept: record.Digest = @splat('a');
const digest_snapshot: record.Digest = @splat('b');
const digest_other: record.Digest = @splat('c');

fn listedFile(name: []const u8, esp_digest: ?record.Digest, store_digest: ?record.Digest) Listed {
    return .{ .entry = .{ .name = name, .digest = digest_kept }, .esp_digest = esp_digest, .store_digest = store_digest };
}

const kept_store = [_]store.StoreFile{.{ .name = digest_kept[0..store.name_len], .size = 40 }};

test "a listed file goes back from the store over the file in its name, or into an empty name" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const files = [_]Listed{ listedFile("initramfs-a.img", digest_snapshot, digest_kept), listedFile("vmlinuz-a", null, digest_kept) };
    const copies = (try planPutBack(arena, &files, &kept_store, 40)).copies;
    try testing.expectEqual(2, copies.len);
    try testing.expectEqualStrings("initramfs-a.img", copies[0].name);
    try testing.expectEqualSlices(u8, &digest_kept, &copies[0].digest);
    try testing.expectEqual(40, copies[0].size);
    try testing.expectEqualSlices(u8, &digest_snapshot, &copies[0].replaced.?);
    try testing.expectEqualStrings("vmlinuz-a", copies[1].name);
    try testing.expect(copies[1].replaced == null);
    try testing.expectEqual(0, (try planPutBack(arena, &.{}, &.{}, 0)).copies.len);
}

test "an undo refuses a missing or damaged store copy, then a store copy that does not fit" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const missing = [_]Listed{ listedFile("vmlinuz-a", digest_snapshot, digest_kept), listedFile("initramfs-a.img", digest_snapshot, null) };
    try testing.expectEqualStrings("initramfs-a.img", (try planPutBack(arena, &missing, &kept_store, 0)).problem.store_copy_missing);
    const damaged = [_]Listed{ listedFile("initramfs-a.img", digest_snapshot, digest_other), listedFile("vmlinuz-a", digest_snapshot, null) };
    try testing.expectEqualStrings("initramfs-a.img", (try planPutBack(arena, &damaged, &kept_store, 0)).problem.store_copy_damaged);

    const fits = [_]Listed{listedFile("initramfs-a.img", digest_snapshot, digest_kept)};
    const short = (try planPutBack(arena, &fits, &kept_store, 39)).problem.no_space;
    try testing.expectEqualStrings("initramfs-a.img", short.name);
    try testing.expectEqual(40, short.needed);
    try testing.expectEqual(39, short.free);
}

test "the kernels after a put-back see each copy's size and header version" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaFor(&state);
    defer state.deinit();

    const input: restore.KernelsInput = .{
        .conf_text = "",
        .macro_name = "CMDLINE",
        .title = "Linux",
        .esp_files = &.{ .{ .name = "vmlinuz-linux", .size = 10 }, .{ .name = "initramfs-linux.img", .size = 20 } },
        .versions_with_modules = &.{"7.3.8-arch1-1"},
        .vmlinuz_versions = &.{.{ .name = "vmlinuz-linux", .version = "7.3.7-arch1-1" }},
        .secure_boot = false,
        .limine = &.{},
        .conf_path = "limine.conf",
    };
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-linux", .digest = digest_kept, .size = 11, .replaced = digest_snapshot },
        .{ .name = "vmlinuz-linux-lts", .digest = digest_other, .size = 12, .replaced = null },
    };
    const headers = [_]layout.VmlinuzVersion{
        .{ .name = "vmlinuz-linux", .version = "7.3.8-arch1-1" },
        .{ .name = "vmlinuz-linux-lts", .version = null },
    };
    const after = try afterPutBack(arena, input, &copies, &headers);
    try testing.expectEqual(3, after.esp_files.len);
    try testing.expectEqual(11, after.esp_files[0].size);
    try testing.expectEqual(20, after.esp_files[1].size);
    try testing.expectEqualStrings("vmlinuz-linux-lts", after.esp_files[2].name);
    try testing.expectEqual(2, after.vmlinuz_versions.len);
    try testing.expectEqualStrings("7.3.8-arch1-1", after.vmlinuz_versions[0].version.?);
    try testing.expect(after.vmlinuz_versions[1].version == null);
    try testing.expectEqual(10, input.esp_files[0].size);
}

test "isYes: y or yes in any case, around ASCII whitespace" {
    for ([_][]const u8{ "y", "Y", "yes", "YES", " y ", "y\r", "Yes\n" }) |answer| try testing.expect(isYes(answer));
    for ([_][]const u8{ "", "n", "no", "ye", "yes please", "yy", "\x00y" }) |answer| try testing.expect(!isYes(answer));
}

const path_fragments = [_][]const u8{ "", "/", "@", "@.old", "@snapshots", "x", ".", ".." };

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

test "fuzz: rollback paths stay on the top level, a passed check means what it checks, finish frees what it deletes, and only a short answer is yes" {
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
        "rootflags=subvol=/@.old",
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
    var answer_buf: [32]u8 = undefined;
    const answer = fuzz_support.lines(smith, &answer_buf, &.{ "y", "Y", "yes", "YES", "n", "no", "ye", "yy" });

    if (isYes(answer)) try testing.expect(std.mem.trim(u8, answer, &std.ascii.whitespace).len <= 3);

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
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ root, ".old" }), found.old);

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
            .replaced => |replaced| try testing.expect(samePath(replaced, found.old)),
        }
    }

    if (rollbackTopProblem(found, snapshot, top) == null) {
        try testing.expect(entryAt(top, root) == .subvolume);
        try testing.expect(entryAt(top, snapshot) == .subvolume);
        try testing.expect(entryAt(top, found.old) == .absent);
    }

    switch (try finishTop(arena, found, top)) {
        .delete_old => |delete| switch (entryAt(top, found.old)) {
            .absent => try testing.expect(!delete),
            .subvolume => |id| {
                try testing.expect(delete);
                try testing.expect(id != top.default_id);
                try testing.expectEqual(0, (try nestedIn(arena, top, found.old)).len);
            },
            .other => return error.OtherDeleted,
        },
        .problem => {},
    }

    if (undoTopProblem(found, top) == null) {
        try testing.expect(entryAt(top, root) == .subvolume);
        try testing.expect(entryAt(top, found.old) == .subvolume);
    }
}

const put_back_names = [_][]const u8{
    "vmlinuz-linux",
    "initramfs-linux.img",
    "vmlinuz-6.18.60_1",
    "initramfs-6.18.60_1.img",
    "vmlinuz-6.18.67_1",
    "initramfs-6.18.67_1.img",
};
const put_back_digests = [_]record.Digest{ @splat('a'), @splat('b'), @splat('c'), @splat('d') };
const header_versions = [_][]const u8{ "7.3.8-arch1-1", "7.3.7-arch1-1", "6.18.60_1" };

fn drawHeaderVersion(smith: *testing.Smith) ?[]const u8 {
    return if (smith.value(bool)) header_versions[smith.index(header_versions.len)] else null;
}

/// The one item of `items` named `name`.
fn onlyNamed(comptime T: type, items: []const T, name: []const u8) !T {
    var found: ?T = null;
    for (items) |item| {
        if (!std.mem.eql(u8, item.name, name)) continue;
        if (found != null) return error.NameTwice;
        found = item;
    }
    return found orelse error.NameMissing;
}

fn countNamed(comptime T: type, items: []const T, name: []const u8) usize {
    var count: usize = 0;
    for (items) |item| count += @intFromBool(std.mem.eql(u8, item.name, name));
    return count;
}

fn expectVersion(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |version| {
        try testing.expectEqualStrings(version, actual orelse return error.VersionMissing);
    } else {
        try testing.expect(actual == null);
    }
}

test "fuzz: put back copies each listed file once within the free space, and the kernels see the copies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzPutBack, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzPutBack(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store_files: std.ArrayList(store.StoreFile) = .empty;
    for (&put_back_digests) |*digest| {
        if (smith.value(bool)) try store_files.append(arena, .{ .name = digest[0..store.name_len], .size = smith.value(u32) });
    }
    // The marker lists each name once, and an undo lists only the files that the ESP root lacks or holds with another
    // digest. A store copy is hashed only when the store has a file of its name.
    var listed: std.ArrayList(Listed) = .empty;
    for (put_back_names) |name| {
        if (!smith.value(bool)) continue;
        const kept = smith.index(put_back_digests.len);
        const other = (kept + 1 + smith.index(put_back_digests.len - 1)) % put_back_digests.len;
        const digest = put_back_digests[kept];
        const in_store = restore.storeFileSize(store_files.items, digest[0..store.name_len]) != null;
        try listed.append(arena, .{
            .entry = .{ .name = name, .digest = digest },
            .esp_digest = if (smith.value(bool)) put_back_digests[other] else null,
            .store_digest = if (!in_store) null else if (smith.value(bool)) digest else put_back_digests[smith.index(put_back_digests.len)],
        });
    }
    const free: u64 = if (store_files.items.len > 0 and smith.value(bool))
        store_files.items[smith.index(store_files.items.len)].size -| @as(u64, smith.index(2))
    else
        smith.value(u32);

    var largest: u64 = 0;
    for (listed.items) |file| {
        largest = @max(largest, restore.storeFileSize(store_files.items, file.entry.digest[0..store.name_len]) orelse 0);
    }
    const copies = switch (try planPutBack(arena, listed.items, store_files.items, free)) {
        .copies => |copies| copies,
        .problem => |problem| {
            const unsound = for (listed.items) |file| {
                const found = file.store_digest orelse break file;
                if (!std.mem.eql(u8, &found, &file.entry.digest)) break file;
            } else null;
            switch (problem) {
                .store_copy_missing, .store_copy_damaged => |name| {
                    const first = unsound orelse return error.SoundCopiesRefused;
                    try testing.expectEqualStrings(first.entry.name, name);
                    try testing.expectEqual(first.store_digest == null, problem == .store_copy_missing);
                },
                .no_space => |space| {
                    try testing.expect(unsound == null);
                    try testing.expectEqual(free, space.free);
                    try testing.expectEqual(largest, space.needed);
                    try testing.expect(space.needed > space.free);
                    const named = for (listed.items) |file| {
                        if (std.mem.eql(u8, file.entry.name, space.name)) break file;
                    } else return error.NameMissing;
                    try testing.expectEqual(largest, restore.storeFileSize(store_files.items, named.entry.digest[0..store.name_len]).?);
                },
            }
            return;
        },
    };
    try testing.expectEqual(listed.items.len, copies.len);
    for (listed.items, copies) |file, copy| {
        try testing.expectEqualStrings(file.entry.name, copy.name);
        try testing.expectEqualSlices(u8, &file.entry.digest, &copy.digest);
        try testing.expectEqualSlices(u8, &file.entry.digest, &file.store_digest.?);
        try testing.expectEqual(restore.storeFileSize(store_files.items, copy.digest[0..store.name_len]).?, copy.size);
        if (file.esp_digest) |esp_digest| {
            try testing.expectEqualSlices(u8, &esp_digest, &copy.replaced.?);
        } else {
            try testing.expect(copy.replaced == null);
        }
    }
    try testing.expect(largest <= free);

    // The names of the ESP root are unique, as in a directory listing.
    var esp_files: std.ArrayList(layout.EspFile) = .empty;
    for (put_back_names ++ [_][]const u8{"limine.conf"}) |name| {
        if (smith.value(bool)) try esp_files.append(arena, .{ .name = name, .size = smith.value(u32) });
    }
    var versions: std.ArrayList(layout.VmlinuzVersion) = .empty;
    for (esp_files.items) |file| {
        if (std.mem.startsWith(u8, file.name, "vmlinuz-") and smith.value(bool)) {
            try versions.append(arena, .{ .name = file.name, .version = drawHeaderVersion(smith) });
        }
    }
    var headers: std.ArrayList(layout.VmlinuzVersion) = .empty;
    for (copies) |copy| {
        if (std.mem.startsWith(u8, copy.name, "vmlinuz-") and smith.value(bool)) {
            try headers.append(arena, .{ .name = copy.name, .version = drawHeaderVersion(smith) });
        }
    }
    const esp_before = try arena.dupe(layout.EspFile, esp_files.items);
    const versions_before = try arena.dupe(layout.VmlinuzVersion, versions.items);
    const input: restore.KernelsInput = .{
        .conf_text = "",
        .macro_name = "CMDLINE",
        .title = "Linux",
        .esp_files = esp_files.items,
        .versions_with_modules = &.{},
        .vmlinuz_versions = versions.items,
        .secure_boot = false,
        .limine = &.{},
        .conf_path = "limine.conf",
    };
    const after = try afterPutBack(arena, input, copies, headers.items);
    try testing.expectEqualDeep(esp_before, esp_files.items);
    try testing.expectEqualDeep(versions_before, versions.items);

    var added_files: usize = 0;
    for (copies) |copy| {
        try testing.expectEqual(copy.size, (try onlyNamed(layout.EspFile, after.esp_files, copy.name)).size);
        added_files += @intFromBool(countNamed(layout.EspFile, esp_before, copy.name) == 0);
    }
    for (esp_before) |file| {
        if (countNamed(restore.Copy, copies, file.name) > 0) continue;
        try testing.expectEqual(file.size, (try onlyNamed(layout.EspFile, after.esp_files, file.name)).size);
    }
    try testing.expectEqual(esp_before.len + added_files, after.esp_files.len);

    var added_versions: usize = 0;
    for (headers.items) |header| {
        try expectVersion(header.version, (try onlyNamed(layout.VmlinuzVersion, after.vmlinuz_versions, header.name)).version);
        added_versions += @intFromBool(countNamed(layout.VmlinuzVersion, versions_before, header.name) == 0);
    }
    for (versions_before) |entry| {
        if (countNamed(layout.VmlinuzVersion, headers.items, entry.name) > 0) continue;
        try expectVersion(entry.version, (try onlyNamed(layout.VmlinuzVersion, after.vmlinuz_versions, entry.name)).version);
    }
    try testing.expectEqual(versions_before.len + added_versions, after.vmlinuz_versions.len);
}

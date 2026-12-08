const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const state = @import("state.zig");
const plan = @import("plan.zig");
const esp = @import("esp.zig");
const store = @import("store.zig");
const record = @import("record.zig");

pub const Failure = struct {
    path: []const u8,
    err: anyerror,
    conf_replaced: bool,
    efi_written: usize,
    /// The failure came after limine.conf, while deleting what it no longer names.
    deleting: bool,
};

pub fn execute(io: Io, arena: Allocator, target: state.Target, conf: state.Conf, p: plan.Plan, failure: *Failure) error{Failed}!void {
    failure.conf_replaced = false;
    failure.efi_written = 0;
    failure.deleting = false;
    const conf_dir_display = std.fs.path.dirname(conf.display) orelse "";

    // limine.conf may only name files that exist (invariant 12.1.3): what it will name lands first, what it
    // no longer names goes last.
    if (p.store_copies.len > 0) try copyIntoStore(io, arena, target, p.store_copies, failure);
    for (p.record_writes) |stored| {
        store.writeRecord(io, target.esp, stored.num, stored.record) catch |err|
            return failAt(failure, arena, target, try recordPath(arena, stored.num, failure), err);
    }

    // Binaries land before limine.conf so an interrupted run never leaves a new conf
    // paired with old binaries.
    for (p.efi_updates) |binary| {
        esp.writeAtomic(io, conf.dir, binary.name, binary.package_bytes) catch |err|
            return fail(failure, arena, &.{ conf_dir_display, "/", binary.name }, err);
        failure.efi_written += 1;
    }

    if (p.new_conf) |new_conf| {
        const backup_name = std.mem.concat(arena, u8, &.{ conf.name, ".old" }) catch |err|
            return fail(failure, arena, &.{conf.display}, err);
        esp.writeAtomic(io, conf.dir, backup_name, p.current_conf) catch |err|
            return fail(failure, arena, &.{ conf.display, ".old" }, err);
        esp.writeAndRename(io, conf.dir, conf.name, new_conf) catch |err|
            return fail(failure, arena, &.{conf.display}, err);
        failure.conf_replaced = true;
        esp.syncDir(io, conf.dir) catch |err|
            return fail(failure, arena, &.{conf.display}, err);
    }

    // A deletion lost in a crash is planned again by the next run, so the directories are not synced after it.
    failure.deleting = true;
    for (p.record_deletes) |num| try deleteFromEsp(io, arena, target, try recordPath(arena, num, failure), failure);
    for (p.store_deletes) |name| try deleteFromEsp(io, arena, target, try storePath(arena, name, failure), failure);
    for (p.temporary_deletes) |path| try deleteFromEsp(io, arena, target, path, failure);
}

fn recordPath(arena: Allocator, num: u32, failure: *Failure) error{Failed}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{d}", .{ store.records_dir, num }) catch |err|
        fail(failure, arena, &.{store.records_dir}, err);
}

fn storePath(arena: Allocator, name: []const u8, failure: *Failure) error{Failed}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, name }) catch |err|
        fail(failure, arena, &.{store.store_dir}, err);
}

fn copyIntoStore(io: Io, arena: Allocator, target: state.Target, copies: []const plan.StoreCopy, failure: *Failure) error{Failed}!void {
    target.esp.createDirPath(io, store.store_dir) catch |err| return failAt(failure, arena, target, store.store_dir, err);
    var store_dir = target.esp.openDir(io, store.store_dir, .{ .iterate = true }) catch |err|
        return failAt(failure, arena, target, store.store_dir, err);
    defer store_dir.close(io);
    for (copies) |copy| {
        _ = store.copyVerified(io, copy.source, copy.name, store_dir, copy.digest) catch |err|
            return failAt(failure, arena, target, try storePath(arena, copy.digest[0..store.name_len], failure), err);
    }
}

fn deleteFromEsp(io: Io, arena: Allocator, target: state.Target, path: []const u8, failure: *Failure) error{Failed}!void {
    target.esp.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return failAt(failure, arena, target, path, err),
    };
}

fn failAt(failure: *Failure, arena: Allocator, target: state.Target, esp_path: []const u8, err: anyerror) error{Failed} {
    failure.path = state.espDisplayPath(arena, target, esp_path) catch esp_path;
    failure.err = err;
    return error.Failed;
}

fn fail(failure: *Failure, arena: Allocator, path_parts: []const []const u8, err: anyerror) error{Failed} {
    failure.path = std.mem.concat(arena, u8, path_parts) catch path_parts[0];
    failure.err = err;
    return error.Failed;
}

const test_conf_display = "/boot/EFI/limine/limine.conf";

fn testTarget(tmp: *testing.TmpDir) state.Target {
    return .{
        .root = tmp.dir,
        .root_display = "",
        .esp = tmp.dir,
        .esp_display = "/boot",
        .conf = .{ .dir = tmp.dir, .name = "limine.conf", .display = test_conf_display },
    };
}

fn testPlan(efi: []const plan.EfiBinary, new_conf: ?[]const u8) plan.Plan {
    return .{ .efi_updates = efi, .current_conf = "old\n", .new_conf = new_conf, .kernels = &.{}, .skipped = &.{} };
}

test "EFI first, then the backup, then the new limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "BOOTX64.EFI", .data = "efi-old" });
    const target = testTarget(&tmp);
    const efi = [_]plan.EfiBinary{.{ .name = "BOOTX64.EFI", .package_bytes = "efi-new", .differs = true }};
    var failure: Failure = undefined;
    try execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&efi, "new\n"), &failure);

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf.old", &buf));
    try testing.expectEqualStrings("efi-new", try tmp.dir.readFile(io, "BOOTX64.EFI", &buf));
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try testing.expectEqual(3, count);
}

test "nothing to do touches nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&.{}, null), &failure);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "limine.conf.old", .{}));
}

test "a failed EFI update leaves limine.conf unchanged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    const target = testTarget(&tmp);
    const efi = [_]plan.EfiBinary{.{ .name = "missing/BOOTX64.EFI", .package_bytes = "efi-new", .differs = true }};
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&efi, "new\n"), &failure));
    try testing.expectEqualStrings("/boot/EFI/limine/missing/BOOTX64.EFI", failure.path);
    try testing.expect(!failure.conf_replaced);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "a failed backup leaves limine.conf unchanged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&.{}, "new\n"), &failure));
    try testing.expectEqualStrings(test_conf_display ++ ".old", failure.path);
    try testing.expect(!failure.conf_replaced);
    try testing.expectEqual(0, failure.efi_written);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "a failed backup after an EFI update counts the written binary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "BOOTX64.EFI", .data = "efi-old" });
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    const target = testTarget(&tmp);
    const efi = [_]plan.EfiBinary{.{ .name = "BOOTX64.EFI", .package_bytes = "efi-new", .differs = true }};
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&efi, "new\n"), &failure));
    try testing.expectEqualStrings(test_conf_display ++ ".old", failure.path);
    try testing.expect(!failure.conf_replaced);
    try testing.expectEqual(1, failure.efi_written);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("efi-new", try tmp.dir.readFile(io, "BOOTX64.EFI", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

const record_3: plan.Plan = .{ .efi_updates = &.{}, .current_conf = "old\n", .new_conf = "new\n", .kernels = &.{}, .skipped = &.{}, .record_deletes = &.{3} };
const unreferenced_name: [32]u8 = @splat('a');
const leftover = "limen/store/0123456789abcdef";

fn populateLimen(dir: Io.Dir) !void {
    const io = testing.io;
    try dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try dir.createDirPath(io, store.records_dir);
    try dir.createDirPath(io, store.store_dir);
    try dir.writeFile(io, .{ .sub_path = store.records_dir ++ "/3", .data = "record" });
    try dir.writeFile(io, .{ .sub_path = store.store_dir ++ "/" ++ &unreferenced_name, .data = "a" });
    try dir.writeFile(io, .{ .sub_path = leftover, .data = "partial" });
    try dir.writeFile(io, .{ .sub_path = "vmlinuz-6.18.67_1", .data = "kernel" });
}

fn exists(dir: Io.Dir, path: []const u8) !bool {
    dir.access(testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn snapshotPlan(digest: record.Digest, source: Io.Dir) plan.Plan {
    var p = record_3;
    p.store_copies = &.{.{ .source = source, .name = "vmlinuz-6.18.67_1", .digest = digest }};
    p.store_deletes = &.{&unreferenced_name};
    p.temporary_deletes = &.{leftover};
    return p;
}

test "store copies and records land before limine.conf, unreferenced files go after it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    const target = testTarget(&tmp);
    const digest = try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1");
    var p = snapshotPlan(digest, tmp.dir);
    const written = [_]store.Stored{.{ .num = 7, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest, .initramfs = digest } }};
    p.record_writes = &written;
    var failure: Failure = undefined;
    try execute(io, arena, target, target.conf.?, p, &failure);

    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqualStrings("kernel", try tmp.dir.readFile(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, digest[0..32] }), &buf));
    try testing.expect(std.mem.startsWith(u8, try tmp.dir.readFile(io, store.records_dir ++ "/7", &buf), "limen 1\nkernel 6.18.67_1\n"));
    try testing.expect(!try exists(tmp.dir, store.records_dir ++ "/3"));
    try testing.expect(!try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
    try testing.expect(!try exists(tmp.dir, leftover));
}

test "a failed limine.conf write deletes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    const target = testTarget(&tmp);
    const digest = try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1");
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, snapshotPlan(digest, tmp.dir), &failure));
    try testing.expect(!failure.deleting);
    try testing.expect(try exists(tmp.dir, store.store_dir ++ "/" ++ digest[0..32]));
    try testing.expect(try exists(tmp.dir, store.records_dir ++ "/3"));
    try testing.expect(try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
    try testing.expect(try exists(tmp.dir, leftover));
}

test "a failed deletion is reported after limine.conf was replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    try tmp.dir.deleteFile(io, store.records_dir ++ "/3");
    try tmp.dir.createDirPath(io, store.records_dir ++ "/3/x");
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, record_3, &failure));
    try testing.expect(failure.deleting);
    try testing.expect(failure.conf_replaced);
    try testing.expectEqualStrings("/boot/limen/records/3", failure.path);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

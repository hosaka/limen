const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const state = @import("state.zig");
const plan = @import("plan.zig");
const esp = @import("esp.zig");

pub const Failure = struct { path: []const u8, err: anyerror, conf_replaced: bool, efi_written: usize };

pub fn execute(io: Io, arena: Allocator, conf: state.Conf, p: plan.Plan, failure: *Failure) error{Failed}!void {
    failure.conf_replaced = false;
    failure.efi_written = 0;
    const conf_dir_display = std.fs.path.dirname(conf.display) orelse "";

    // Binaries land before limine.conf so an interrupted run never leaves a new conf
    // paired with old binaries.
    for (p.efi_updates) |binary| {
        esp.writeAtomic(io, conf.dir, binary.name, binary.package_bytes) catch |err|
            return fail(failure, arena, &.{ conf_dir_display, "/", binary.name }, err);
        failure.efi_written += 1;
    }

    const new_conf = p.new_conf orelse return;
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
    try execute(io, arena_state.allocator(), target.conf.?, testPlan(&efi, "new\n"), &failure);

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
    try execute(io, arena_state.allocator(), target.conf.?, testPlan(&.{}, null), &failure);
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
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target.conf.?, testPlan(&efi, "new\n"), &failure));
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
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target.conf.?, testPlan(&.{}, "new\n"), &failure));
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
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target.conf.?, testPlan(&efi, "new\n"), &failure));
    try testing.expectEqualStrings(test_conf_display ++ ".old", failure.path);
    try testing.expect(!failure.conf_replaced);
    try testing.expectEqual(1, failure.efi_written);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("efi-new", try tmp.dir.readFile(io, "BOOTX64.EFI", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

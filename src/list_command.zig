const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const state = @import("state.zig");
const limine_conf = @import("limine_conf.zig");
const esp_files = @import("esp.zig");
const layout = @import("layout.zig");
const reserve = @import("reserve.zig");
const list_mod = @import("list.zig");
const limine_menu = @import("limine_menu.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");
const commands = @import("commands.zig");
const test_support = @import("test_support.zig");
const report = @import("report.zig");
const lock = @import("lock.zig");
const reason = @import("reason.zig").reason;
const rollback_command = @import("rollback_command.zig");

const osrelease_path = "/proc/sys/kernel/osrelease";

fn readBootedKernel(ctx: *const Context) ?[]const u8 {
    const text = ctx.osrelease orelse state.readProcfs(ctx.io, ctx.arena, osrelease_path, 256) orelse return null;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

// The snapshot data and limine.conf can need more access than the kernels do, so without root a permission error there must not hide the kernels.
fn listCanSkipUnreadable(err: anyerror, privileged: bool) bool {
    return !privileged and (err == error.AccessDenied or err == error.PermissionDenied);
}

pub fn list(ctx: *const Context, all: bool) Exit {
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        report.printReadFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        report.printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(io);
    defer if (target.conf) |conf| conf.dir.close(io);

    const layout_input = state.readLayoutInput(io, ctx.arena, target, &read_failure) catch |err| {
        report.printReadFailure(ctx, err, read_failure);
        return .failure;
    };
    const discovery = layout.discover(ctx.arena, layout_input) catch {
        ctx.err.writeAll("limen: " ++ report.read_out_of_memory ++ "\n") catch {};
        return .failure;
    };
    const env = commands.snapshotEnvironment(ctx) catch {
        ctx.err.writeAll("limen: " ++ report.read_out_of_memory ++ "\n") catch {};
        return .failure;
    };
    const listed, const unreadable = if (readListedSnapshots(ctx, target, env, discovery.kernels, &read_failure)) |listed|
        .{ listed, null }
    else |err| skip: {
        if (!listCanSkipUnreadable(err, ctx.privileged)) {
            report.printReadFailure(ctx, err, read_failure);
            return .failure;
        }
        const line = std.fmt.allocPrint(ctx.arena, "could not read {s}: {s}, re-run as root to see the snapshot entries", .{ read_failure.path, reason(read_failure.err) }) catch {
            report.printReadFailure(ctx, error.OutOfMemory, read_failure);
            return .failure;
        };
        const store_listing = store.listStore(ctx.io, ctx.arena, target.esp) catch null;
        const sizes: ListedState = if (store_listing) |l| .{ .store_bytes = storeBytes(l.files), .store_files = l.files.len } else .{};
        break :skip .{ sizes, line };
    };
    const menu = readMenu(ctx, target, all, &read_failure) catch |err| {
        report.printReadFailure(ctx, err, read_failure);
        return .failure;
    };
    const rollback_line = rollbackLine(ctx, target, env) catch {
        ctx.err.writeAll("limen: " ++ report.read_out_of_memory ++ "\n") catch {};
        return .failure;
    };
    list_mod.render(ctx.out, .{
        .booted = if (ctx.root_display.len == 0) env.booted else null,
        .booted_kernel = if (ctx.root_display.len == 0) readBootedKernel(ctx) else null,
        .esp_display = target.esp_display,
        .space = ctx.space_override orelse esp_files.space(target.esp) catch null,
        .reserve_bytes = reserve.bytes(ctx.config.reserve, layout.largestFiles(layout_input)),
        .conf_display = if (target.conf) |conf| conf.display else null,
        .discovery = discovery,
        .store_bytes = listed.store_bytes,
        .store_files = listed.store_files,
        .snapshots = listed.snapshots,
        .snapshots_unreadable = unreadable,
        .tz = listed.tz,
        .rollback = rollback_line,
        .menu = menu,
    }) catch return .failure;
    return .ok;
}

/// Null without --all or without a limine.conf. An error is one list reports and fails on.
fn readMenu(ctx: *const Context, target: state.Target, all: bool, failure: *state.ReadFailure) !?list_mod.MenuSection {
    if (!all) return null;
    const conf = target.conf orelse return null;
    const text = state.readConfText(ctx.io, ctx.arena, conf, failure) catch |err| {
        if (!listCanSkipUnreadable(err, ctx.privileged)) return err;
        const line = try std.fmt.allocPrint(ctx.arena, "could not read {s}: {s}, re-run as root to see the menu", .{ failure.path, reason(failure.err) });
        return .{ .unreadable = line };
    };
    return .{ .menu = try limine_menu.read(ctx.arena, text) };
}

fn rollbackLine(ctx: *const Context, target: state.Target, env: snapshots.Environment) !?[]const u8 {
    return switch (try rollback_command.leftoverOld(ctx, target, env)) {
        .none => null,
        .exists => |old| try std.fmt.allocPrint(
            ctx.arena,
            "{s} is left from a rollback, 'limen rollback --finish' deletes it, 'limen rollback --undo' swaps it back",
            .{old},
        ),
        .unknown => |text| try std.fmt.allocPrint(ctx.arena, "unknown: {s}", .{text}),
    };
}

const ListedState = struct {
    store_bytes: u64 = 0,
    store_files: usize = 0,
    snapshots: ?[]const list_mod.ListedSnapshot = null,
    tz: ?*const std.tz.Tz = null,
};

const Managed = struct { macro_value: []const u8, subvol_prefix: []const u8 };

// Like sync, list shows snapshots only where the snapshots block is limen's to fill.
fn managedSnapshots(ctx: *const Context, target: state.Target, env: snapshots.Environment, failure: *state.ReadFailure) !?Managed {
    const prefix = switch (env.support) {
        .active => |active| active.subvol_prefix,
        else => return null,
    };
    const conf = target.conf orelse return null;
    const text = try state.readConfText(ctx.io, ctx.arena, conf, failure);
    return switch (limine_conf.parse(text, ctx.config.cmdline_macro)) {
        .ok => |parsed| if (parsed.snapshots != null) .{ .macro_value = parsed.macro_value, .subvol_prefix = prefix } else null,
        .problem => null,
    };
}

fn readListedSnapshots(
    ctx: *const Context,
    target: state.Target,
    env: snapshots.Environment,
    kernels: []const layout.Kernel,
    failure: *state.ReadFailure,
) !ListedState {
    const managed = try managedSnapshots(ctx, target, env, failure) orelse {
        const listing = store.listStore(ctx.io, ctx.arena, target.esp) catch |err| {
            failure.* = .{ .path = try state.espDisplayPath(ctx.arena, target, store.store_dir), .err = err };
            return err;
        };
        return .{ .store_bytes = storeBytes(listing.files), .store_files = listing.files.len };
    };
    var discarded: Io.Writer.Discarding = .init(&.{});
    const read = try state.readSnapshotState(ctx.io, ctx.arena, target, ctx.config, true, &discarded.writer, &.{}, failure);
    // Unknown free space cannot show a reserve drop, and the title only matters to the rendered entries.
    const free = if (ctx.space_override orelse esp_files.space(target.esp) catch null) |space| space.free else std.math.maxInt(u64);
    const input = try commands.activeSnapshotInput(ctx, read, free, "", managed.macro_value, managed.subvol_prefix);
    const planned = switch (try snapshots.plan(ctx.arena, input)) {
        .ok => |planned| planned,
        .capture_refused, .kernel_copies_refused => unreachable,
    };
    const listed = try ctx.arena.alloc(list_mod.ListedSnapshot, read.snapshots.len);
    for (read.snapshots, listed) |snapshot, *row| {
        row.* = .{ .num = snapshot.num, .info = snapshot.info, .entry_kernel = null, .no_entry_reason = null };
        if (store.findRecord(planned.kept, snapshot.num)) |kept| row.entry_kernel = kept.kernel;
        if (row.entry_kernel != null) continue;
        row.no_entry_reason = for (planned.drops) |drop| {
            if (drop.num == snapshot.num) break report.dropReasonText(drop.reason);
        } else snapshots.noEntryReason(snapshot, ctx.config.skip_types, kernels);
    }
    return .{
        .store_bytes = storeBytes(read.store_files),
        .store_files = read.store_files.len,
        .snapshots = listed,
        .tz = read.tz,
    };
}

fn storeBytes(files: []const store.StoreFile) u64 {
    var total: u64 = 0;
    for (files) |file| total += file.size;
    return total;
}

test "list on a tree" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    try testing.expectEqual(Exit.ok, list(&ctx, false));
    try testing.expect(std.mem.find(u8, out.written(), "kernels\n  6.18.67_1   default\n") != null);
    try testing.expectEqualStrings("", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, lock.path, .{}));

    var missing = testing.tmpDir(.{ .iterate = true });
    defer missing.cleanup();
    const missing_ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = missing.dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    try testing.expectEqual(Exit.failure, list(&missing_ctx, false));
    try testing.expectEqualStrings("limen: the ESP /boot does not exist\n", err.written());
}

test "list names the file it could not read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try tmp.dir.deleteTree(testing.io, "boot");
    try tmp.dir.symLink(testing.io, "boot", "boot", .{});

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    try testing.expectEqual(Exit.failure, list(&ctx, false));
    try testing.expectEqualStrings("limen: could not read /boot: too many levels of symbolic links\n", err.written());
}

test "list skips what it could not read only for permission errors without root" {
    try testing.expect(listCanSkipUnreadable(error.AccessDenied, false));
    try testing.expect(listCanSkipUnreadable(error.PermissionDenied, false));
    try testing.expect(!listCanSkipUnreadable(error.AccessDenied, true));
    try testing.expect(!listCanSkipUnreadable(error.Malformed, false));
    try testing.expect(!listCanSkipUnreadable(error.OutOfMemory, false));
}

fn menuContext(arena: std.mem.Allocator, dir: Io.Dir, out: *Io.Writer.Allocating, err: *Io.Writer.Allocating, privileged: bool) Context {
    return .{
        .io = testing.io,
        .arena = arena,
        .root = dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .privileged = privileged,
    };
}

test "list --all on a tree" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx = menuContext(arena, tmp.dir, &out, &err, true);
    try testing.expectEqual(Exit.ok, list(&ctx, true));
    try testing.expect(std.mem.endsWith(u8, out.written(), "\nmenu\n  1  Old Title   linux   limen kernels   default\n  2  Windows     efi\n"));
    try testing.expectEqualStrings("", err.written());

    var plain: Io.Writer.Allocating = .init(arena);
    const plain_ctx = menuContext(arena, tmp.dir, &plain, &err, true);
    try testing.expectEqual(Exit.ok, list(&plain_ctx, false));
    try testing.expect(std.mem.find(u8, plain.written(), "\nmenu") == null);
}

test "list --all without a limine.conf has no menu section" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try tmp.dir.deleteFile(testing.io, test_support.conf_path);

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx = menuContext(arena, tmp.dir, &out, &err, true);
    try testing.expectEqual(Exit.ok, list(&ctx, true));
    try testing.expect(std.mem.find(u8, out.written(), "config   none found in /boot") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\nmenu") == null);
}

test "list --all without root shows an unreadable limine.conf as one line" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try tmp.dir.setFilePermissions(testing.io, test_support.conf_path, @fromBackingInt(@intCast(0)), .{});

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const unprivileged = menuContext(arena, tmp.dir, &out, &err, false);
    try testing.expectEqual(Exit.ok, list(&unprivileged, true));
    try testing.expect(std.mem.endsWith(u8, out.written(), "\nmenu\n  could not read /boot/EFI/limine/limine.conf: permission denied, re-run as root to see the menu\n"));
    try testing.expectEqualStrings("", err.written());

    var privileged_out: Io.Writer.Allocating = .init(arena);
    var privileged_err: Io.Writer.Allocating = .init(arena);
    const privileged = menuContext(arena, tmp.dir, &privileged_out, &privileged_err, true);
    try testing.expectEqual(Exit.failure, list(&privileged, true));
    try testing.expectEqualStrings("limen: could not read /boot/EFI/limine/limine.conf: permission denied\n", privileged_err.written());
}

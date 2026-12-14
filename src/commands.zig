const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const Mode = context.Mode;
const Outcome = context.Outcome;
const state = @import("state.zig");
const plan_mod = @import("plan.zig");
const limine_conf = @import("limine_conf.zig");
const lock = @import("lock.zig");
const log = @import("log.zig");
const syslog = @import("syslog.zig");
const esp_files = @import("esp.zig");
const layout = @import("layout.zig");
const reserve = @import("reserve.zig");
const snapshots = @import("snapshots.zig");
const test_support = @import("test_support.zig");
const initramfs = @import("initramfs.zig");
const report = @import("report.zig");
const verify_mod = @import("verify.zig");
const restore = @import("restore.zig");
const rollback = @import("rollback.zig");
const rollback_marker = @import("rollback_marker.zig");
const reason = @import("reason.zig").reason;
const kernels_block = @import("kernels.zig");

/// The snapshot environment of the running system, whose `snapshots_dir` lies under the root.
pub fn snapshotEnvironment(ctx: *const Context) Allocator.Error!snapshots.Environment {
    const dir_kind: snapshots.DirKind = if (ctx.live == null)
        .missing
    else if (ctx.snapshots_dir_subvolume_override) |is_subvolume|
        if (!state.exists(ctx.io, ctx.root, ctx.config.snapshots_dir)) .missing else if (is_subvolume) .subvolume else .directory
    else
        state.snapshotsDirKind(ctx.io, ctx.root, ctx.config.snapshots_dir);
    return snapshots.environment(ctx.arena, ctx.config, ctx.live, dir_kind);
}

const guard_snapshot_boot = "kernel packages cannot change in a snapshot boot, they would replace the kernel the normal entry boots, boot that entry first";
const guard_replaced_root = "kernel packages cannot change before the reboot that finishes the rollback, reboot first";

/// Runs before the package manager changes kernel packages and exits 1 to abort the transaction, but only when the
/// state is positively recognized. Anything that cannot be read lets the transaction through, so a broken limen
/// never blocks package changes on a normal boot.
pub fn kernelGuard(ctx: *const Context) Exit {
    if (ctx.live == null) return .ok;
    const env = snapshotEnvironment(ctx) catch return .ok;
    const message = switch (env.booted) {
        .normal => return .ok,
        .snapshot => guard_snapshot_boot,
        .replaced_root => guard_replaced_root,
    };
    ctx.err.print("limen: {s}\n", .{message}) catch {};
    return .failure;
}

pub fn sync(ctx: *const Context, mode: Mode) Exit {
    const job: SyncJob = .{ .mode = mode };
    return runLocked(ctx, mode, if (mode == .hook) "kernel-hook" else "sync", .normal_only, job);
}

const SyncJob = struct {
    mode: Mode,

    pub fn run(self: SyncJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        return syncLocked(ctx, target, conf, env, self.mode, outcome);
    }
};

pub const Boots = enum { normal_only, not_replaced, any };

fn refuses(boots: Boots, booted: snapshots.Booted) bool {
    return switch (booted) {
        .normal => false,
        .snapshot => boots == .normal_only,
        .replaced_root => boots != .any,
    };
}

/// Opens the ESP and limine.conf and refuses the boots `boots` does not allow, then holds the lock
/// while `job.run(ctx, target, conf, env, outcome)` reads, plans and executes, and logs its outcome under the
/// command's name.
pub fn runLocked(ctx: *const Context, mode: Mode, command: []const u8, boots: Boots, job: anytype) Exit {
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        report.printOpenFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        if (mode != .interactive) return .ok;
        report.printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(io);
    const conf = target.conf orelse {
        if (mode != .interactive and ctx.config.limine_conf == null) return .ok;
        report.printConfLookupFailure(ctx, target);
        return .failure;
    };
    defer conf.dir.close(io);

    const env = snapshotEnvironment(ctx) catch {
        ctx.err.writeAll("limen: " ++ report.read_out_of_memory ++ ", nothing was changed\n") catch {};
        return .failure;
    };
    if (refuses(boots, env.booted)) return refuseInBoot(ctx, mode, command, env.booted);
    if (!ctx.dry_run and !ctx.privileged) {
        report.printNeedsRoot(ctx.err, command);
        return .failure;
    }
    const lock_file = acquireLock(ctx) catch return .failure;
    defer if (lock_file) |file| file.close(io);

    var outcome: Outcome = .{};
    const exit = job.run(ctx, target, conf, env, &outcome);
    if (!ctx.dry_run) appendLog(ctx, command, outcome.text, exit);
    return exit;
}

// A snapshot boot or a replaced root is refused before anything else is read and before the root check, so that
// neither an I/O error nor a missing root can make the kernel hook fail (spec 8.8 and 8.11). The lock only guards the
// log line, which is left out when the lock cannot be taken, without a word: the refusal is the one message.
fn refuseInBoot(ctx: *const Context, mode: Mode, command: []const u8, booted: snapshots.Booted) Exit {
    var outcome: Outcome = .{};
    const exit = report.refuseBoot(ctx, mode, &outcome, booted);
    if (ctx.dry_run or !ctx.privileged) return exit;
    const lock_file = lock.acquire(ctx.io, ctx.root, ctx.lock_timeout) catch return exit;
    defer lock_file.close(ctx.io);
    appendLog(ctx, command, outcome.text, exit);
    return exit;
}

fn acquireLock(ctx: *const Context) error{LockFailed}!?Io.File {
    if (ctx.dry_run) return null;
    return lock.acquire(ctx.io, ctx.root, ctx.lock_timeout) catch |err| {
        const lock_display = std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ ctx.root_display, lock.path }) catch lock.path;
        if (err == error.LockTimeout) {
            ctx.err.print("limen: another limen run holds {s}, nothing was changed\n", .{lock_display}) catch {};
        } else {
            ctx.err.print("limen: could not lock {s}: {s}, nothing was changed\n", .{ lock_display, reason(err) }) catch {};
        }
        return error.LockFailed;
    };
}

fn appendLog(ctx: *const Context, command: []const u8, outcome: []const u8, exit: Exit) void {
    var send_failure: ?[]const u8 = null;
    if (ctx.config.log == .syslog) {
        send_failure = sendToSyslog(ctx, command, outcome, exit) orelse return;
    }
    var line: Io.Writer.Allocating = .init(ctx.arena);
    const now = Io.Clock.real.now(ctx.io).toSeconds();
    log.formatLine(&line.writer, now, command, outcome) catch return;
    log.append(ctx.io, ctx.root, line.written()) catch |err| {
        if (send_failure) |sent| {
            ctx.err.print("limen: warning: could not send the log line to {s}: {s}, and could not write {s}/{s}: {s}\n", .{ ctx.syslog_socket, sent, ctx.root_display, log.path, reason(err) }) catch {};
        } else {
            ctx.err.print("limen: warning: could not write {s}/{s}: {s}\n", .{ ctx.root_display, log.path, reason(err) }) catch {};
        }
        return;
    };
    if (send_failure) |sent| {
        ctx.err.print("limen: warning: could not send the log line to {s}: {s}, wrote it to {s}/{s}\n", .{ ctx.syslog_socket, sent, ctx.root_display, log.path }) catch {};
    }
}

// Null when the line was sent, otherwise the reason it was not, and the line goes to the file so that a hook never
// loses the record or waits on the logger. The warning comes after the file write, so that it can say whether it worked.
fn sendToSyslog(ctx: *const Context, command: []const u8, outcome: []const u8, exit: Exit) ?[]const u8 {
    var message: Io.Writer.Allocating = .init(ctx.arena);
    const severity: syslog.Severity = if (exit == .ok) .info else .err;
    syslog.formatMessage(&message.writer, std.os.linux.getpid(), severity, command, outcome) catch return "out of memory";
    syslog.send(ctx.syslog_socket, message.written()) catch |err| return reason(err);
    return null;
}

pub const SnapshotRead = struct {
    snapshots: plan_mod.Snapshots = .copy,
    temporary_files: []const []const u8 = &.{},
    esp_files: []const layout.EspFile = &.{},
    largest: layout.Sizes = .{ .vmlinuz = 0, .initramfs = 0 },
};

// Records and the store are read only when the snapshots block is limen's to plan: in a snapshot boot, with
// support inactive or without the snapshots pair they stay untouched, malformed records included.
pub fn readSnapshotInput(
    ctx: *const Context,
    target: state.Target,
    input: plan_mod.SyncInput,
    env: snapshots.Environment,
    with_modules: bool,
    quiet_invalid: []const u32,
    failure: *state.ReadFailure,
) !SnapshotRead {
    if (env.booted != .normal) return .{};
    const subvol_prefix = switch (env.support) {
        .off => return .{ .snapshots = .empty },
        .inactive => return .{},
        .active => |active| active.subvol_prefix,
    };
    const parsed = switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => |parsed| parsed,
        .problem => return .{},
    };
    if (parsed.snapshots == null) return .{};

    const read = try state.readSnapshotState(ctx.io, ctx.arena, target, ctx.config, with_modules, ctx.err, quiet_invalid, failure);
    const space = ctx.space_override orelse esp_files.space(target.esp) catch |err| {
        failure.* = .{ .path = target.esp_display, .err = err };
        return err;
    };
    return .{
        .snapshots = .{ .active = try activeSnapshotInput(ctx, read, space.free, input.title, parsed.macro_value, subvol_prefix) },
        .temporary_files = read.temporary_files,
        .esp_files = read.esp_files,
        .largest = read.largest,
    };
}

/// Reads the store copies of the installed kernels when the kernels block boots them or did: with `secure_boot` on, or
/// when the current block names store files. Otherwise, and when planning would refuse anyway, null.
pub fn readKernelStore(ctx: *const Context, target: state.Target, input: plan_mod.SyncInput, failure: *state.ReadFailure) !?plan_mod.KernelStore {
    if (input.booted != .normal or !try bootsKernelCopies(ctx, input.conf_text, input.macro_name)) return null;
    return try state.readKernelStore(ctx.io, ctx.arena, target, input.discovery, null, ctx.config, ctx.space_override, failure);
}

/// Reads the store copies of the installed kernels as `readKernelStore` does, for the kernels block that a restore or an
/// undo renders from `kernels`, the ESP root once `copies` are in it. The copies need no reserve.
pub fn readKernelStoreAfter(
    ctx: *const Context,
    target: state.Target,
    kernels: restore.KernelsInput,
    copies: []const restore.Copy,
    failure: *state.ReadFailure,
) !?plan_mod.KernelStore {
    if (!try bootsKernelCopies(ctx, kernels.conf_text, kernels.macro_name)) return null;
    const discovery = try layout.discover(ctx.arena, kernels.discoveryInput());
    return try state.readKernelStore(ctx.io, ctx.arena, target, discovery, copies, ctx.config, ctx.space_override, failure);
}

fn bootsKernelCopies(ctx: *const Context, conf_text: []const u8, macro_name: []const u8) Allocator.Error!bool {
    const parsed = switch (limine_conf.parse(conf_text, macro_name)) {
        .ok => |parsed| parsed,
        .problem => return false,
    };
    if (ctx.config.secure_boot) return true;
    return (try kernels_block.storeNames(ctx.arena, conf_text[parsed.kernels.start..parsed.kernels.end])).len > 0;
}

pub fn activeSnapshotInput(
    ctx: *const Context,
    read: state.SnapshotState,
    free: u64,
    title: []const u8,
    macro_value: []const u8,
    subvol_prefix: []const u8,
) Allocator.Error!snapshots.Input {
    return .{
        .snapshots = read.snapshots,
        .records = read.records,
        .store = read.store_files,
        .captures = &.{},
        .max_entries = ctx.config.max_entries,
        .reserve = reserve.bytes(ctx.config.reserve, read.largest),
        .free = free,
        .title = title,
        .macro_value = macro_value,
        .subvol_prefix = subvol_prefix,
        .overlay = initramfs.overlayParams(read.initramfs),
        .initramfs = read.initramfs,
        .append = ctx.config.snapshot_cmdline_append,
        .tz = read.tz,
        .missing_modules = read.missing_modules,
        .marker_digests = if (read.marker) |marker| try rollback_marker.digests(ctx.arena, marker) else &.{},
    };
}

/// What a command that includes the sync changes in what the sync plans.
pub const Amend = struct {
    /// The damaged and restorable store files, for verify's repair.
    repair: ?verify_mod.Repair = null,
    /// Deletes the files of the kernels the sync skips and counts their space as free, for rollback --finish.
    delete_skipped: bool = false,
    /// Lets the garbage collection delete the store files that only the rollback marker names, and deletes the marker
    /// last, for rollback --finish.
    drop_marker: bool = false,
};

pub const Planned = struct {
    input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    largest: layout.Sizes,
    records_planned: bool,
    /// The skipped kernels whose files the plan deletes.
    deleted_kernels: []const layout.Kernel = &.{},
};

pub const ReadAndPlan = union(enum) { planned: Planned, exit: Exit };

/// Reads limine.conf and the snapshot state and plans the sync, which verify's repair and rollback --finish share
/// with `sync`, amended as `amend` says. A failure is reported through `outcome` and comes back as the exit.
pub fn readAndPlan(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    env: snapshots.Environment,
    mode: Mode,
    amend: Amend,
    preface: *report.Preface,
    outcome: *Outcome,
) ReadAndPlan {
    var read_failure: state.ReadFailure = undefined;
    var input = state.readSyncInput(ctx.io, ctx.arena, target, conf, ctx.config, &read_failure) catch |err| {
        return .{ .exit = report.failRead(ctx, outcome, err, read_failure) };
    };
    input.booted = env.booted;
    switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => |parsed| report.warnRootSubvolume(ctx, conf.display, parsed.macro_value),
        .problem => {},
    }
    var snapshot_read = readSnapshotInput(ctx, target, input, env, ctx.verbose, &.{}, &read_failure) catch |err| fallback: {
        // The hook runs inside a package transaction: a kernel change must still reach the menu, so only the
        // snapshots block is given up and left as it is.
        if (mode != .hook or err == error.OutOfMemory) return .{ .exit = report.failRead(ctx, outcome, err, read_failure) };
        const reason_text = reason(err);
        ctx.err.print("limen: warning: could not read {s}: {s}, snapshot entries were left as they are\n", .{ read_failure.path, reason_text }) catch {};
        preface.log_suffix = std.fmt.allocPrint(ctx.arena, ", snapshot entries left as they are (could not read {s}: {s})", .{ read_failure.path, reason_text }) catch "";
        break :fallback SnapshotRead{};
    };
    input.kernel_store = readKernelStore(ctx, target, input, &read_failure) catch |err|
        return .{ .exit = withLogSuffix(ctx, outcome, preface.*, report.failRead(ctx, outcome, err, read_failure)) };
    const records_planned = snapshot_read.snapshots == .active;
    const largest = amendInput(ctx, &input, &snapshot_read, amend) catch
        return .{ .exit = withLogSuffix(ctx, outcome, preface.*, report.failOutOfMemory(ctx, outcome)) };
    input.snapshots = snapshot_read.snapshots;
    input.temporary_files = snapshot_read.temporary_files;

    const result = plan_mod.planSync(ctx.arena, input) catch
        return .{ .exit = withLogSuffix(ctx, outcome, preface.*, outcome.fail(ctx, report.plan_out_of_memory, .{})) };
    const planned = switch (result) {
        .ok => |planned| planned,
        .problem => |problem| return .{ .exit = withLogSuffix(ctx, outcome, preface.*, report.failProblem(ctx, target, conf, mode, input, problem, outcome)) },
    };
    var deleted_kernels: []const layout.Kernel = &.{};
    if (amend.delete_skipped) {
        // No warning names a skipped kernel whose files the run deletes.
        deleted_kernels = input.discovery.skipped;
        input.discovery.skipped = &.{};
    }
    return .{ .planned = .{
        .input = input,
        .plan = planned,
        .largest = largest,
        .records_planned = records_planned,
        .deleted_kernels = deleted_kernels,
    } };
}

/// Amends the sync input and the snapshot read before planning, and returns the largest kernel files that the
/// automatic reserve is computed from.
fn amendInput(ctx: *const Context, input: *plan_mod.SyncInput, snapshot_read: *SnapshotRead, amend: Amend) Allocator.Error!layout.Sizes {
    if (amend.delete_skipped) input.esp_deletes = try rollback.skippedFiles(ctx.arena, input.discovery.skipped);
    input.delete_marker = amend.drop_marker;
    if (amend.repair) |repair| if (input.kernel_store) |*kernel_store| {
        kernel_store.damaged = repair.damaged;
    };
    switch (snapshot_read.snapshots) {
        .copy, .empty => {},
        .active => |*active| {
            if (amend.drop_marker) active.marker_digests = &.{};
            if (amend.repair) |repair| {
                active.damaged = repair.damaged;
                active.restorable = repair.restorable;
            }
            if (amend.delete_skipped) {
                const space = try rollback.finishSpace(ctx.arena, snapshot_read.esp_files, input.esp_deletes);
                active.free += space.freed;
                active.reserve = reserve.bytes(ctx.config.reserve, space.largest);
                return space.largest;
            }
        },
    }
    return snapshot_read.largest;
}

fn syncLocked(ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, mode: Mode, outcome: *Outcome) Exit {
    var preface: report.Preface = .{};
    const planned = switch (readAndPlan(ctx, target, conf, env, mode, .{}, &preface, outcome)) {
        .planned => |planned| planned,
        .exit => |exit| return exit,
    };
    return withLogSuffix(ctx, outcome, preface, report.finish(ctx, target, conf, planned.input, planned.largest, planned.plan, preface, outcome));
}

fn withLogSuffix(ctx: *const Context, outcome: *Outcome, preface: report.Preface, exit: Exit) Exit {
    if (exit == .failure) outcome.text = std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ outcome.text, preface.log_suffix }) catch outcome.text;
    return exit;
}

pub const Captured = struct { exit: Exit, out: []const u8, err: []const u8 };

pub fn runSync(arena: Allocator, root: Dir, mode: Mode, dry_run: bool, lock_timeout: Io.Duration, running_cmdline: ?[]const u8) !Captured {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = root,
        .root_display = "",
        .config = .{},
        .dry_run = dry_run,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .lock_timeout = lock_timeout,
        .running_cmdline = running_cmdline,
    };
    return .{ .exit = sync(&ctx, mode), .out = out.written(), .err = err.written() };
}

test "each boots variant refuses its own boots" {
    const replaced: snapshots.Booted = .{ .replaced_root = "/@.old" };
    const snapshot: snapshots.Booted = .{ .snapshot = 3 };
    for ([_]Boots{ .normal_only, .not_replaced, .any }) |boots| try testing.expect(!refuses(boots, .normal));
    try testing.expect(refuses(.normal_only, snapshot));
    try testing.expect(!refuses(.not_replaced, snapshot));
    try testing.expect(!refuses(.any, snapshot));
    try testing.expect(refuses(.normal_only, replaced));
    try testing.expect(refuses(.not_replaced, replaced));
    try testing.expect(!refuses(.any, replaced));
}

test "kernel-hook exits 0 silently without an ESP or limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var hook = try runSync(arena, tmp.dir, .hook, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, hook.exit);
    try testing.expectEqualStrings("", hook.out);
    try testing.expectEqualStrings("", hook.err);
    const interactive = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.failure, interactive.exit);
    try testing.expectEqualStrings("limen: the ESP /boot does not exist\n", interactive.err);

    try tmp.dir.createDirPath(testing.io, "boot");
    hook = try runSync(arena, tmp.dir, .hook, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, hook.exit);
    try testing.expectEqualStrings("", hook.out);
    try testing.expectEqualStrings("", hook.err);
    const no_conf = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.failure, no_conf.exit);
    try testing.expectEqualStrings(
        "limen: no limine.conf found in /boot (looked for EFI/limine/limine.conf, EFI/BOOT/limine.conf, limine/limine.conf, limine.conf)\n",
        no_conf.err,
    );
}

test "kernel-hook needs root only where it applies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "run");
    try tmp.dir.createDirPath(testing.io, "var/log");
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
        .privileged = false,
    };
    try testing.expectEqual(Exit.ok, sync(&ctx, .hook));
    try tmp.dir.createDirPath(testing.io, "boot");
    try testing.expectEqual(Exit.ok, sync(&ctx, .hook));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqualStrings("", err.written());

    try test_support.populate(tmp.dir, true, true);
    try testing.expectEqual(Exit.failure, sync(&ctx, .hook));
    try testing.expectEqualStrings("limen: kernel-hook changes the ESP and needs root (use --dry-run to only look), nothing was changed\n", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, lock.path, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

test "kernel-hook with a missing explicit limine_conf fails like sync" {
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
        .config = .{ .limine_conf = "EFI/limine/limne.conf" },
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    try testing.expectEqual(Exit.failure, sync(&ctx, .hook));
    try testing.expectEqualStrings("limen: no limine.conf found in /boot (looked for EFI/limine/limne.conf)\n", err.written());
}

test "an unreadable limine.conf names the file and logs the outcome" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try tmp.dir.deleteFile(testing.io, test_support.conf_path);
    try tmp.dir.createDirPath(testing.io, test_support.conf_path);

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: could not read /boot/EFI/limine/limine.conf: is a directory, nothing was changed\n", result.err);
    var buf: [1024]u8 = undefined;
    const logged = try tmp.dir.readFile(testing.io, "var/log/limen.log", &buf);
    try testing.expect(std.mem.endsWith(u8, logged, "sync: error: could not read /boot/EFI/limine/limine.conf: is a directory, nothing was changed\n"));
}

test "the missing-block hint uses the running command line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try test_support.writeFile(tmp.dir, test_support.conf_path, "timeout: 3\n/Windows\n");

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), "root=UUID=y rw");
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expect(std.mem.find(u8, result.err, "${CMDLINE}=root=UUID=y rw\n") != null);
}

test "dry-run changes nothing and prints the new limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, false, false);

    const result = try runSync(arena, tmp.dir, .interactive, true, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(
        "limen: kernel 6.18.67_1 is the default, no other kernels\nlimen: /boot/EFI/limine/limine.conf would change to:\n" ++ test_support.synced_conf,
        result.out,
    );
    try testing.expectEqualStrings("", result.err);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(test_support.stale_conf, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, test_support.conf_path ++ ".old", .{}));
}

test "a missing log directory is only a warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, false);

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("limen: warning: could not write /var/log/limen.log: no such file or directory\n", result.err);
}

test "log = syslog sends the line to the socket and leaves the file alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "var/log");
    var path_buf: [Dir.max_path_bytes]u8 = undefined;
    const socket = try test_support.tmpSocketPath(&tmp, &path_buf);
    const server = try test_support.bindSocket(socket, std.os.linux.SOCK.DGRAM);
    defer _ = std.os.linux.close(server);

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{ .log = .syslog },
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .syslog_socket = socket,
    };
    appendLog(&ctx, "sync", "limine.conf unchanged", .ok);

    var expected: Io.Writer.Allocating = .init(arena);
    try syslog.formatMessage(&expected.writer, std.os.linux.getpid(), .info, "sync", "limine.conf unchanged");
    var received: [128]u8 = undefined;
    const len = std.os.linux.recvfrom(server, &received, received.len, std.os.linux.MSG.DONTWAIT, null, null);
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(len));
    try testing.expectEqualStrings(expected.written(), received[0..len]);
    try testing.expectEqualStrings("", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

test "a held lock fails the run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    const held = try lock.acquire(testing.io, tmp.dir, .fromSeconds(1));
    defer held.close(testing.io);

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromMilliseconds(200), null);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: another limen run holds /run/limen.lock, nothing was changed\n", result.err);
}

test "a root without run/ fails clearly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, false, true);

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: could not lock /run/limen.lock: no such file or directory, nothing was changed\n", result.err);
}

test "kernel-hook in a snapshot boot only warns, also without root" {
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
        .live = .{ .mountinfo = test_support.active_live.mountinfo, .cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n" },
        .privileged = false,
    };
    try testing.expectEqual(Exit.ok, sync(&ctx, .hook));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqualStrings("limen: warning: booted into snapshot 4, the ESP was not changed\n", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, lock.path, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

test "a snapshot boot with the lock held prints only the refusal" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    const held = try lock.acquire(testing.io, tmp.dir, .fromSeconds(1));
    defer held.close(testing.io);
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
        .lock_timeout = .fromMilliseconds(200),
        .live = .{ .mountinfo = test_support.active_live.mountinfo, .cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/3/snapshot\n" },
    };
    try testing.expectEqual(Exit.ok, sync(&ctx, .hook));
    try testing.expectEqualStrings("limen: warning: booted into snapshot 3, the ESP was not changed\n", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

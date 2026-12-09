const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Config = @import("config.zig").Config;
const state = @import("state.zig");
const plan_mod = @import("plan.zig");
const limine_conf = @import("limine_conf.zig");
const init_mod = @import("init.zig");
const execute_mod = @import("execute.zig");
const lock = @import("lock.zig");
const log = @import("log.zig");
const esp_files = @import("esp.zig");
const layout = @import("layout.zig");
const reserve = @import("reserve.zig");
const list_mod = @import("list.zig");
const snapshots = @import("snapshots.zig");
const initramfs = @import("initramfs.zig");
const store = @import("store.zig");
const reason = @import("reason.zig").reason;

pub const Exit = enum(u8) { ok = 0, failure = 1, usage = 2 };
pub const Mode = enum { interactive, hook, plugin };

pub const Context = struct {
    io: Io,
    arena: Allocator,
    root: Dir,
    root_display: []const u8,
    config: Config,
    dry_run: bool,
    verbose: bool,
    out: *Io.Writer,
    err: *Io.Writer,
    lock_timeout: Io.Duration = .fromSeconds(60),
    running_cmdline: ?[]const u8 = null,
    osrelease: ?[]const u8 = null,
    live: ?snapshots.Live = null,
    space_override: ?esp_files.Space = null,
    privileged: bool = true,
};

pub const Outcome = struct {
    text: []const u8 = "",

    // The stderr message and the log outcome share this one formatting so they cannot drift.
    pub fn fail(self: *Outcome, ctx: *const Context, comptime fmt: []const u8, args: anytype) Exit {
        const message = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        ctx.err.print("limen: {s}\n", .{message}) catch {};
        self.text = std.fmt.allocPrint(ctx.arena, "error: {s}", .{message}) catch "error: out of memory";
        return .failure;
    }

    /// Ends a run that does not apply. Other commands fail; the snapper plugin exits 0 and leaves the reason to the
    /// log, because snapper shows none of its output and reports a non-zero exit as a failed snapper command.
    pub fn refuse(self: *Outcome, ctx: *const Context, mode: Mode, comptime fmt: []const u8, args: anytype) Exit {
        if (mode != .plugin) return self.fail(ctx, fmt, args);
        self.text = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        return .ok;
    }
};

fn describeProblem(ctx: *const Context, problem: limine_conf.Problem, conf_display: []const u8) []const u8 {
    var buffer: Io.Writer.Allocating = .init(ctx.arena);
    limine_conf.describe(&buffer.writer, problem, ctx.config.cmdline_macro, conf_display) catch return "out of memory";
    return buffer.written();
}

fn printConfLookupFailure(ctx: *const Context, target: state.Target) void {
    if (ctx.config.limine_conf) |override| {
        ctx.err.print("limen: no limine.conf found in {s} (looked for {s})\n", .{ target.esp_display, override }) catch {};
        return;
    }
    ctx.err.print("limen: no limine.conf found in {s} (looked for ", .{target.esp_display}) catch {};
    for (esp_files.conf_search, 0..) |candidate, i| {
        ctx.err.print("{s}{s}", .{ if (i == 0) "" else ", ", candidate }) catch {};
    }
    ctx.err.writeAll(")\n") catch {};
}

const osrelease_path = "/proc/sys/kernel/osrelease";

fn readBootedKernel(ctx: *const Context) ?[]const u8 {
    const text = ctx.osrelease orelse state.readProcfs(ctx.io, ctx.arena, osrelease_path, 256) orelse return null;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

fn printListReadFailure(ctx: *const Context, err: anyerror, failure: state.ReadFailure) void {
    if (err == error.OutOfMemory) {
        ctx.err.writeAll("limen: could not read the system state: out of memory\n") catch {};
        return;
    }
    ctx.err.print("limen: could not read {s}: {s}\n", .{ failure.path, reason(failure.err) }) catch {};
}

// The snapshot data can need more access than the kernels do, so without root a permission error there must not hide the kernels.
fn listCanSkipSnapshots(err: anyerror, privileged: bool) bool {
    return !privileged and (err == error.AccessDenied or err == error.PermissionDenied);
}

pub fn list(ctx: *const Context) Exit {
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        printListReadFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(io);
    defer if (target.conf) |conf| conf.dir.close(io);

    const layout_input = state.readLayoutInput(io, ctx.arena, target, &read_failure) catch |err| {
        printListReadFailure(ctx, err, read_failure);
        return .failure;
    };
    const discovery = layout.discover(ctx.arena, layout_input) catch {
        ctx.err.writeAll("limen: could not read the system state: out of memory\n") catch {};
        return .failure;
    };
    const env = snapshotEnvironment(ctx) catch {
        ctx.err.writeAll("limen: could not read the system state: out of memory\n") catch {};
        return .failure;
    };
    const listed, const unreadable = if (readListedSnapshots(ctx, target, env, discovery.kernels, &read_failure)) |listed|
        .{ listed, null }
    else |err| skip: {
        if (!listCanSkipSnapshots(err, ctx.privileged)) {
            printListReadFailure(ctx, err, read_failure);
            return .failure;
        }
        const line = std.fmt.allocPrint(ctx.arena, "could not read {s}: {s}, run 'sudo limen list' to see the snapshot entries", .{ read_failure.path, reason(read_failure.err) }) catch {
            printListReadFailure(ctx, error.OutOfMemory, read_failure);
            return .failure;
        };
        const store_listing = store.listStore(ctx.io, ctx.arena, target.esp) catch null;
        const sizes: ListedState = if (store_listing) |l| .{ .store_bytes = storeBytes(l.files), .store_files = l.files.len } else .{};
        break :skip .{ sizes, line };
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
    }) catch return .failure;
    return .ok;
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
    const read = try state.readSnapshotState(ctx.io, ctx.arena, target, ctx.config, true, &discarded.writer, failure);
    // Unknown free space cannot show a reserve drop, and the title only matters to the rendered entries.
    const free = if (ctx.space_override orelse esp_files.space(target.esp) catch null) |space| space.free else std.math.maxInt(u64);
    const input = activeSnapshotInput(ctx, read, free, "", managed.macro_value, managed.subvol_prefix);
    const planned = switch (try snapshots.plan(ctx.arena, input)) {
        .ok => |planned| planned,
        .capture_refused => unreachable,
    };
    const listed = try ctx.arena.alloc(list_mod.ListedSnapshot, read.snapshots.len);
    for (read.snapshots, listed) |snapshot, *row| {
        row.* = .{ .num = snapshot.num, .info = snapshot.info, .entry_kernel = null, .no_entry_reason = null };
        for (planned.kept) |kept| {
            if (kept.num == snapshot.num) row.entry_kernel = kept.record.kernel;
        }
        if (row.entry_kernel != null) continue;
        row.no_entry_reason = for (planned.drops) |drop| {
            if (drop.num == snapshot.num) break dropReasonText(drop.reason);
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

/// The snapshot environment of the running system, whose `snapshots_dir` lies under the root.
pub fn snapshotEnvironment(ctx: *const Context) Allocator.Error!snapshots.Environment {
    const snapshots_dir_exists = ctx.live != null and state.exists(ctx.io, ctx.root, ctx.config.snapshots_dir);
    return snapshots.environment(ctx.arena, ctx.config, ctx.live, snapshots_dir_exists);
}

pub fn sync(ctx: *const Context, mode: Mode) Exit {
    const job: SyncJob = .{ .mode = mode };
    return runLocked(ctx, mode, if (mode == .hook) "kernel-hook" else "sync", job);
}

const SyncJob = struct {
    mode: Mode,

    pub fn run(self: SyncJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        return syncLocked(ctx, target, conf, env, self.mode, outcome);
    }
};

/// Opens the ESP and limine.conf and refuses a snapshot boot, then holds the lock while
/// `job.run(ctx, target, conf, env, outcome)` reads, plans and executes, and logs its outcome under the command's
/// name.
pub fn runLocked(ctx: *const Context, mode: Mode, command: []const u8, job: anytype) Exit {
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        printOpenFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        if (mode != .interactive) return .ok;
        printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(io);
    const conf = target.conf orelse {
        if (mode != .interactive and ctx.config.limine_conf == null) return .ok;
        printConfLookupFailure(ctx, target);
        return .failure;
    };
    defer conf.dir.close(io);

    const env = snapshotEnvironment(ctx) catch {
        ctx.err.writeAll("limen: could not read the system state: out of memory, nothing was changed\n") catch {};
        return .failure;
    };
    switch (env.booted) {
        .normal => {},
        .snapshot => |num| return refuseInSnapshotBoot(ctx, mode, command, num),
    }
    if (!ctx.dry_run and !ctx.privileged) {
        printNeedsRoot(ctx.err, command);
        return .failure;
    }
    const lock_file = acquireLock(ctx) catch return .failure;
    defer if (lock_file) |file| file.close(io);

    var outcome: Outcome = .{};
    const exit = job.run(ctx, target, conf, env, &outcome);
    if (!ctx.dry_run) appendLog(ctx, command, outcome.text);
    return exit;
}

// A snapshot boot is refused before anything else is read and before the root check, so that neither an I/O error
// nor a missing root can make the kernel hook fail (spec 8.8). The lock only guards the log line, which is left out
// when the lock cannot be taken.
fn refuseInSnapshotBoot(ctx: *const Context, mode: Mode, command: []const u8, num: ?u32) Exit {
    var outcome: Outcome = .{};
    const exit = refuseSnapshotBoot(ctx, mode, &outcome, num);
    if (ctx.dry_run or !ctx.privileged) return exit;
    const lock_file = acquireLock(ctx) catch return exit;
    defer if (lock_file) |file| file.close(ctx.io);
    appendLog(ctx, command, outcome.text);
    return exit;
}

pub fn printNeedsRoot(w: *Io.Writer, command: []const u8) void {
    w.print("limen: {s} changes the ESP and needs root (use --dry-run to only look), nothing was changed\n", .{command}) catch {};
}

fn readFailureMessage(ctx: *const Context, err: anyerror, failure: state.ReadFailure) []const u8 {
    if (err == error.OutOfMemory) return "could not read the system state: out of memory, nothing was changed";
    return std.fmt.allocPrint(ctx.arena, "could not read {s}: {s}, nothing was changed", .{ failure.path, reason(failure.err) }) catch "out of memory";
}

fn printOpenFailure(ctx: *const Context, err: anyerror, failure: state.ReadFailure) void {
    ctx.err.print("limen: {s}\n", .{readFailureMessage(ctx, err, failure)}) catch {};
}

fn printMissingEsp(ctx: *const Context) void {
    const esp_display = state.displayPath(ctx.arena, ctx.root_display, ctx.config.esp) catch ctx.config.esp;
    ctx.err.print("limen: the ESP {s} does not exist\n", .{esp_display}) catch {};
}

pub fn failRead(ctx: *const Context, outcome: *Outcome, err: anyerror, failure: state.ReadFailure) Exit {
    return outcome.fail(ctx, "{s}", .{readFailureMessage(ctx, err, failure)});
}

fn failWrite(ctx: *const Context, outcome: *Outcome, conf: state.Conf, failure: execute_mod.Failure) Exit {
    if (failure.deleting) {
        const conf_state = if (failure.interim)
            "was updated without the new entries"
        else if (failure.conf_replaced)
            "was updated"
        else
            "is unchanged";
        return outcome.fail(ctx, "could not delete {s}: {s}, {s} {s}", .{ failure.path, reason(failure.err), conf.display, conf_state });
    }
    if (failure.interim) {
        return outcome.fail(ctx, "could not write {s}: {s}, {s} was updated without the new entries", .{ failure.path, reason(failure.err), conf.display });
    }
    if (failure.conf_replaced) {
        return outcome.fail(ctx, "could not sync {s} after replacing it: {s}", .{ conf.display, reason(failure.err) });
    }
    return outcome.fail(ctx, "could not write {s}: {s}, {s} is unchanged", .{ failure.path, reason(failure.err), conf.display });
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

fn appendLog(ctx: *const Context, command: []const u8, outcome: []const u8) void {
    var line: Io.Writer.Allocating = .init(ctx.arena);
    const now = Io.Clock.real.now(ctx.io).toSeconds();
    log.formatLine(&line.writer, now, command, outcome) catch return;
    log.append(ctx.io, ctx.root, line.written()) catch |err| {
        ctx.err.print("limen: warning: could not write {s}/{s}: {s}\n", .{ ctx.root_display, log.path, reason(err) }) catch {};
    };
}

pub fn init(ctx: *const Context, cmdline_arg: ?[]const u8) Exit {
    const job: InitJob = .{ .cmdline_arg = cmdline_arg };
    return runLocked(ctx, .interactive, "init", job);
}

const InitJob = struct {
    cmdline_arg: ?[]const u8,

    pub fn run(self: InitJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        return initLocked(ctx, target, conf, env, self.cmdline_arg, outcome);
    }
};

fn initLocked(ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, cmdline_arg: ?[]const u8, outcome: *Outcome) Exit {
    const macro_name = ctx.config.cmdline_macro;
    var read_failure: state.ReadFailure = undefined;
    const text = state.readConfText(ctx.io, ctx.arena, conf, &read_failure) catch |err| {
        return failRead(ctx, outcome, err, read_failure);
    };
    const add_snapshots = env.support == .active;
    const prepared = init_mod.prepare(ctx.arena, text, macro_name, cmdline_arg orelse ctx.running_cmdline, add_snapshots) catch
        return outcome.fail(ctx, "planning failed: out of memory, nothing was changed", .{});
    const change = switch (prepared) {
        .ready => {
            ctx.out.print("limen: {s} is already set up, nothing was changed\n", .{conf.display}) catch {};
            outcome.text = "already set up";
            return .ok;
        },
        .needs_cmdline => return outcome.fail(ctx, "the ${{{s}}}= line is missing and the kernel command line is unknown; pass it with --cmdline, nothing was changed", .{macro_name}),
        .problem => |problem| return outcome.fail(ctx, "{s}, nothing was changed", .{describeProblem(ctx, problem, conf.display)}),
        .change => |change| change,
    };

    if (change.added_block) {
        if (init_mod.globalOption(text, "default_entry") != null) {
            ctx.err.print("limen: warning: {s} sets default_entry; the new first entry can change which entry it selects\n", .{conf.display}) catch {};
        }
        if (init_mod.setsRememberLastEntry(text)) {
            ctx.err.print("limen: warning: {s} sets remember_last_entry, so Limine boots the last chosen entry until limen's is picked once\n", .{conf.display}) catch {};
        }
    }
    if (ctx.dry_run) {
        ctx.out.print("limen: {s} would change to:\n{s}", .{ conf.display, change.new_text }) catch {};
        return .ok;
    }

    const written: plan_mod.Plan = .{ .efi_updates = &.{}, .current_conf = text, .new_conf = change.new_text, .kernels = &.{}, .skipped = &.{} };
    var failure: execute_mod.Failure = undefined;
    execute_mod.execute(ctx.io, ctx.arena, target, conf, written, &failure) catch {
        return failWrite(ctx, outcome, conf, failure);
    };

    const added = describeAdded(ctx.arena, macro_name, change) catch "the missing lines";
    ctx.out.print("limen: added {s} to {s}, previous version in {s}.old\n", .{ added, conf.display, conf.name }) catch {};
    ctx.out.writeAll("limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n") catch {};
    outcome.text = std.fmt.allocPrint(ctx.arena, "added {s}", .{added}) catch "";
    return .ok;
}

fn describeAdded(arena: Allocator, macro_name: []const u8, change: init_mod.Change) Allocator.Error![]const u8 {
    if (!change.added_block) return std.fmt.allocPrint(arena, "the ${{{s}}}= line", .{macro_name});
    const blocks: []const u8 = if (change.added_snapshots) "the limen kernels and snapshots blocks" else "the limen kernels block";
    if (!change.added_macro) return blocks;
    return std.fmt.allocPrint(arena, "the ${{{s}}}= line and {s}", .{ macro_name, blocks });
}

fn printInitHint(ctx: *const Context, conf_text: []const u8) void {
    const macro_name = ctx.config.cmdline_macro;
    const has_macro = limine_conf.countMacroLines(conf_text, macro_name) > 0;
    const value: ?[]const u8 = if (has_macro) null else ctx.running_cmdline orelse "<kernel command line>";
    const lines = init_mod.setupLines(ctx.arena, macro_name, value, true, false) catch return;
    ctx.err.print("Run 'limen init' to add it, or add these lines before the first entry:\n{s}", .{lines}) catch {};
}

pub const SnapshotRead = struct {
    snapshots: plan_mod.Snapshots = .copy,
    temporary_files: []const []const u8 = &.{},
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

    const read = try state.readSnapshotState(ctx.io, ctx.arena, target, ctx.config, with_modules, ctx.err, failure);
    const space = ctx.space_override orelse esp_files.space(target.esp) catch |err| {
        failure.* = .{ .path = target.esp_display, .err = err };
        return err;
    };
    return .{
        .snapshots = .{ .active = activeSnapshotInput(ctx, read, space.free, input.title, parsed.macro_value, subvol_prefix) },
        .temporary_files = read.temporary_files,
        .largest = read.largest,
    };
}

fn activeSnapshotInput(
    ctx: *const Context,
    read: state.SnapshotState,
    free: u64,
    title: []const u8,
    macro_value: []const u8,
    subvol_prefix: []const u8,
) snapshots.Input {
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
        .overlay = initramfs.overlayParams(),
        .append = ctx.config.snapshot_cmdline_append,
        .tz = read.tz,
        .missing_modules = read.missing_modules,
    };
}

fn syncLocked(ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, mode: Mode, outcome: *Outcome) Exit {
    var read_failure: state.ReadFailure = undefined;
    var input = state.readSyncInput(ctx.io, ctx.arena, target, conf, ctx.config, &read_failure) catch |err| {
        return failRead(ctx, outcome, err, read_failure);
    };
    input.booted = env.booted;
    var preface: Preface = .{};
    const snapshot_read = readSnapshotInput(ctx, target, input, env, ctx.verbose, &read_failure) catch |err| fallback: {
        // The hook runs inside a package transaction: a kernel change must still reach the menu, so only the
        // snapshots block is given up and left as it is.
        if (mode != .hook or err == error.OutOfMemory) return failRead(ctx, outcome, err, read_failure);
        const reason_text = reason(err);
        ctx.err.print("limen: warning: could not read {s}: {s}, snapshot entries were left as they are\n", .{ read_failure.path, reason_text }) catch {};
        preface.log_suffix = std.fmt.allocPrint(ctx.arena, ", snapshot entries left as they are (could not read {s}: {s})", .{ read_failure.path, reason_text }) catch "";
        break :fallback SnapshotRead{};
    };
    input.snapshots = snapshot_read.snapshots;
    input.temporary_files = snapshot_read.temporary_files;

    const result = plan_mod.planSync(ctx.arena, input) catch
        return outcome.fail(ctx, "planning failed: out of memory, nothing was changed", .{});
    const plan = switch (result) {
        .ok => |plan| plan,
        .problem => |problem| return failProblem(ctx, target, conf, mode, input, problem, outcome),
    };
    return finish(ctx, target, conf, input, snapshot_read.largest, plan, preface, outcome);
}

pub fn failProblem(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    mode: Mode,
    input: plan_mod.SyncInput,
    problem: plan_mod.Problem,
    outcome: *Outcome,
) Exit {
    switch (problem) {
        .snapshot_boot => |num| return refuseSnapshotBoot(ctx, mode, outcome, num),
        .conf => |conf_problem| {
            printKernelWarnings(ctx, target, input.discovery);
            const exit = outcome.fail(ctx, "{s}, nothing was changed", .{describeProblem(ctx, conf_problem, conf.display)});
            if (conf_problem == .no_kernels_block) printInitHint(ctx, input.conf_text);
            return exit;
        },
        .no_kernels => {
            printKernelWarnings(ctx, target, input.discovery);
            return outcome.fail(ctx, "no kernels with modules in {s}, nothing was changed", .{target.esp_display});
        },
        .capture_refused => |refused| {
            const text = describeRefusal(ctx, target, input, refused) catch
                return outcome.fail(ctx, "planning failed: out of memory, nothing was changed", .{});
            return outcome.fail(ctx, "{s}, nothing was changed", .{text});
        },
    }
}

/// Why planning refused a capture, without saying what changed.
pub fn describeRefusal(ctx: *const Context, target: state.Target, input: plan_mod.SyncInput, refused: plan_mod.CaptureRefused) Allocator.Error![]const u8 {
    const reserve_bytes = switch (input.snapshots) {
        .active => |snapshot_input| snapshot_input.reserve,
        .copy, .empty => 0,
    };
    var text: Io.Writer.Allocating = .init(ctx.arena);
    writeRefusal(&text.writer, ctx.config, target, refused, reserve_bytes) catch return error.OutOfMemory;
    return text.written();
}

fn writeRefusal(w: *Io.Writer, config: Config, target: state.Target, refused: plan_mod.CaptureRefused, reserve_bytes: u64) Io.Writer.Error!void {
    switch (refused.reason) {
        .reserve => {
            try w.print("not enough space on {s} for snapshot {d}: ", .{ target.esp_display, refused.num });
            try list_mod.formatSizeRoundedUp(w, refused.missing);
            try w.writeAll(" short of the reserve of ");
            try list_mod.formatSize(w, reserve_bytes);
        },
        .max_entries => try w.print("snapshot {d} is older than the newest {d}", .{ refused.num, config.max_entries }),
        .snapshot_deleted, .no_modules, .store_file_missing => try w.print("snapshot {d} cannot be captured: {s}", .{ refused.num, dropReasonText(refused.reason) }),
    }
}

/// What a command adds to the lines of the sync it includes.
pub const Preface = struct {
    /// Printed before the lines of a dry run.
    planned: []const u8 = "",
    /// Printed before the lines of a run that carried out the plan.
    done: []const u8 = "",
    /// Put before the sync's outcome in the log line.
    log: []const u8 = "",
    /// Put after the sync's outcome in the log line.
    log_suffix: []const u8 = "",
};

/// Explains, prints (dry run) or executes a plan and reports it, with the command's preface first.
pub fn finish(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    input: plan_mod.SyncInput,
    largest: layout.Sizes,
    plan: plan_mod.Plan,
    preface: Preface,
    outcome: *Outcome,
) Exit {
    printKernelWarnings(ctx, target, input.discovery);

    if (ctx.verbose) {
        ctx.out.print("limen: using {s}\n", .{conf.display}) catch {};
        for (plan.kernels) |kernel| {
            ctx.out.print("limen: kernel {s}: {s}, {s}\n", .{
                kernel.version,
                kernel.vmlinuz.name,
                if (kernel.initramfs) |initramfs_file| initramfs_file.name else "no initramfs",
            }) catch {};
        }
        switch (input.snapshots) {
            .active => |snapshot_input| if (plan.snapshot_entries) |entries| {
                printSnapshotDecisions(ctx, target, snapshot_input, largest, entries, plan.drops, plan.kernels) catch {};
            },
            .copy, .empty => {},
        }
    }

    const conf_dir_display = std.fs.path.dirname(conf.display) orelse "";
    if (ctx.dry_run) {
        ctx.out.writeAll(preface.planned) catch {};
        for (plan.efi_updates) |binary| {
            ctx.out.print("limen: would update {s}/{s} from the limine package\n", .{ conf_dir_display, binary.name }) catch {};
        }
        printDefaultKernel(ctx, plan);
        printPlannedRemovals(ctx.out, target, plan) catch {};
        if (plan.new_conf) |new_conf| {
            ctx.out.print("limen: {s} would change to:\n{s}", .{ conf.display, new_conf }) catch {};
        } else {
            ctx.out.print("limen: {s} unchanged\n", .{conf.display}) catch {};
        }
        return .ok;
    }

    var failure: execute_mod.Failure = undefined;
    execute_mod.execute(ctx.io, ctx.arena, target, conf, plan, &failure) catch {
        printUpdatedEfi(ctx, conf_dir_display, plan.efi_updates[0..failure.efi_written]);
        if (failure.deleting or failure.interim) printDrops(ctx.out, plan.drops) catch {};
        return failWrite(ctx, outcome, conf, failure);
    };

    ctx.out.writeAll(preface.done) catch {};
    printUpdatedEfi(ctx, conf_dir_display, plan.efi_updates);
    printDefaultKernel(ctx, plan);
    printDrops(ctx.out, plan.drops) catch {};
    printSnapshotSummary(ctx.out, plan) catch {};
    const conf_state: []const u8 = if (plan.new_conf != null) "updated" else "unchanged";
    if (plan.new_conf != null) {
        ctx.out.print("limen: {s} updated, previous version in {s}.old\n", .{ conf.display, conf.name }) catch {};
    } else {
        ctx.out.print("limen: {s} unchanged\n", .{conf.display}) catch {};
    }
    outcome.text = logOutcome(ctx.arena, preface.log, plan, conf_state, preface.log_suffix) catch "";
    return .ok;
}

fn refuseSnapshotBoot(ctx: *const Context, mode: Mode, outcome: *Outcome, num: ?u32) Exit {
    const message = if (num) |n|
        std.fmt.allocPrint(ctx.arena, "booted into snapshot {d}, the ESP was not changed", .{n}) catch "out of memory"
    else
        "booted into a snapshot, the ESP was not changed";
    // A package installed inside a snapshot boot must not fail because of its kernel hook.
    if (mode == .hook) {
        ctx.err.print("limen: warning: {s}\n", .{message}) catch {};
        outcome.text = message;
        return .ok;
    }
    return outcome.refuse(ctx, mode, "{s}", .{message});
}

fn printKernelWarnings(ctx: *const Context, target: state.Target, discovery: layout.Discovery) void {
    for (discovery.skipped) |kernel| {
        ctx.err.print("limen: warning: skipped {s}/{s}: no modules for {s}\n", .{ target.esp_display, kernel.vmlinuz.name, kernel.version }) catch {};
    }
    for (discovery.kernels) |kernel| {
        if (kernel.initramfs == null) {
            ctx.err.print("limen: warning: kernel {s} has no initramfs, its entry boots without one\n", .{kernel.version}) catch {};
        }
    }
}

fn dropReasonText(drop_reason: snapshots.DropReason) []const u8 {
    return switch (drop_reason) {
        .snapshot_deleted => "snapshot deleted",
        .no_modules => "no modules for its kernel",
        .store_file_missing => "store file missing",
        .max_entries => "more than max_entries",
        .reserve => "below the space reserve",
    };
}

fn plural(count: usize, one: []const u8, many: []const u8) []const u8 {
    return if (count == 1) one else many;
}

fn printDrops(w: *Io.Writer, drops: []const snapshots.Drop) Io.Writer.Error!void {
    for (drops) |drop| try w.print("limen: dropped the entry of snapshot {d}: {s}\n", .{ drop.num, dropReasonText(drop.reason) });
}

fn startPart(w: *Io.Writer, first: *bool) Io.Writer.Error!void {
    try w.writeAll(if (first.*) "limen: " else ", ");
    first.* = false;
}

fn printSnapshotSummary(w: *Io.Writer, plan: plan_mod.Plan) Io.Writer.Error!void {
    const entries = plan.snapshot_entries orelse return;
    var first = true;
    if (entries.rendered > 0) {
        try startPart(w, &first);
        try w.print("{d} snapshot {s}", .{ entries.rendered, plural(entries.rendered, "entry", "entries") });
    }
    if (plan.drops.len > 0) {
        var reasons: std.EnumSet(snapshots.DropReason) = .empty;
        for (plan.drops) |drop| reasons.insert(drop.reason);
        try startPart(w, &first);
        try w.print("dropped {d} (", .{plan.drops.len});
        var it = reasons.iterator();
        var first_reason = true;
        while (it.next()) |drop_reason| : (first_reason = false) {
            try w.print("{s}{s}", .{ if (first_reason) "" else ", ", dropReasonText(drop_reason) });
        }
        try w.writeAll(")");
    }
    if (plan.store_deletes.len > 0) {
        try startPart(w, &first);
        try w.print("removed {d} unreferenced store {s} (", .{ plan.store_deletes.len, plural(plan.store_deletes.len, "file", "files") });
        try list_mod.formatSize(w, entries.freed_bytes);
        try w.writeAll(")");
    }
    if (!first) try w.writeAll("\n");
}

fn printPlannedRemovals(w: *Io.Writer, target: state.Target, plan: plan_mod.Plan) Io.Writer.Error!void {
    const esp_display = std.mem.trimEnd(u8, target.esp_display, "/");
    for (plan.drops) |drop| try w.print("limen: would drop the entry of snapshot {d}: {s}\n", .{ drop.num, dropReasonText(drop.reason) });
    for (plan.record_deletes) |num| try w.print("limen: would delete {s}/{s}/{d}\n", .{ esp_display, store.records_dir, num });
    for (plan.store_deletes) |name| try w.print("limen: would delete {s}/{s}/{s}\n", .{ esp_display, store.store_dir, name });
    for (plan.temporary_deletes) |path| try w.print("limen: would delete {s}/{s}\n", .{ esp_display, path });
}

fn printSnapshotDecisions(
    ctx: *const Context,
    target: state.Target,
    input: snapshots.Input,
    largest: layout.Sizes,
    entries: plan_mod.SnapshotEntries,
    drops: []const snapshots.Drop,
    kernels: []const layout.Kernel,
) Io.Writer.Error!void {
    const w = ctx.out;
    try w.writeAll("limen: reserve ");
    try list_mod.formatSize(w, input.reserve);
    switch (ctx.config.reserve) {
        .auto => {
            try w.writeAll(" (twice (largest vmlinuz ");
            try list_mod.formatSize(w, largest.vmlinuz);
            try w.writeAll(" + largest initramfs ");
            try list_mod.formatSize(w, largest.initramfs);
            try w.writeAll("))");
        },
        .mib => try w.writeAll(" (configured)"),
    }
    try w.writeAll(", ");
    try list_mod.formatSize(w, input.free);
    try w.print(" free on {s}\n", .{target.esp_display});

    for (input.snapshots) |snapshot| {
        if (hasEntry(entries, snapshot.num) or isDropped(drops, snapshot.num)) continue;
        if (std.mem.findScalar(u32, input.eliminated, snapshot.num) != null) continue;
        const why = snapshots.noEntryReason(snapshot, ctx.config.skip_types, kernels) orelse "not captured";
        try w.print("limen: snapshot {d} has no entry ({s})\n", .{ snapshot.num, why });
    }
}

fn hasEntry(entries: plan_mod.SnapshotEntries, num: u32) bool {
    if (std.mem.findScalar(u32, entries.unrendered, num) != null) return false;
    for (entries.kept) |stored| {
        if (stored.num == num) return true;
    }
    return false;
}

fn isDropped(drops: []const snapshots.Drop, num: u32) bool {
    for (drops) |drop| {
        if (drop.num == num) return true;
    }
    return false;
}

fn logOutcome(arena: Allocator, prefix: []const u8, plan: plan_mod.Plan, conf_state: []const u8, suffix: []const u8) Allocator.Error![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    if (prefix.len > 0) w.print("{s}, ", .{prefix}) catch return error.OutOfMemory;
    w.print("default {s}, {d} older, {d} EFI updated, limine.conf {s}", .{
        plan.kernels[0].version,
        plan.kernels.len - 1,
        plan.efi_updates.len,
        conf_state,
    }) catch return error.OutOfMemory;
    if (plan.snapshot_entries) |entries| {
        w.print(", {d} snapshot {s}", .{ entries.rendered, plural(entries.rendered, "entry", "entries") }) catch return error.OutOfMemory;
    }
    for (plan.drops, 0..) |drop, i| {
        w.print("{s}{d}", .{ if (i == 0) ", dropped " else ", ", drop.num }) catch return error.OutOfMemory;
    }
    w.writeAll(suffix) catch return error.OutOfMemory;
    return text.written();
}

fn printUpdatedEfi(ctx: *const Context, conf_dir_display: []const u8, binaries: []const plan_mod.EfiBinary) void {
    for (binaries) |binary| {
        ctx.out.print("limen: updated {s}/{s} from the limine package\n", .{ conf_dir_display, binary.name }) catch {};
    }
}

fn printDefaultKernel(ctx: *const Context, plan: plan_mod.Plan) void {
    ctx.out.print("limen: kernel {s} is the default, ", .{plan.kernels[0].version}) catch {};
    if (plan.kernels.len == 1) {
        ctx.out.writeAll("no older kernels\n") catch {};
        return;
    }
    ctx.out.writeAll("older: ") catch {};
    for (plan.kernels[1..], 0..) |kernel, i| {
        ctx.out.print("{s}{s}", .{ if (i == 0) "" else ", ", kernel.version }) catch {};
    }
    ctx.out.writeAll("\n") catch {};
}

const stale_conf =
    "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n" ++
    "/Old Title\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n# END limen kernels\n\n/Windows\n    protocol: efi\n";
const synced_conf =
    "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n" ++
    "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n# END limen kernels\n\n/Windows\n    protocol: efi\n";
const conf_path = "boot/EFI/limine/limine.conf";

fn writeFile(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn populate(dir: Dir, with_run: bool, with_log: bool) !void {
    try writeFile(dir, "boot/vmlinuz-6.18.67_1", "k");
    try writeFile(dir, "boot/initramfs-6.18.67_1.img", "i");
    try writeFile(dir, "usr/lib/modules/6.18.67_1/modules.builtin", "");
    try writeFile(dir, conf_path, stale_conf);
    if (with_run) try dir.createDirPath(testing.io, "run");
    if (with_log) try dir.createDirPath(testing.io, "var/log");
}

const Captured = struct { exit: Exit, out: []const u8, err: []const u8 };

fn runSync(arena: Allocator, root: Dir, mode: Mode, dry_run: bool, lock_timeout: Io.Duration, running_cmdline: ?[]const u8) !Captured {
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

test "list on a tree" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);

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
    try testing.expectEqual(Exit.ok, list(&ctx));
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
    try testing.expectEqual(Exit.failure, list(&missing_ctx));
    try testing.expectEqualStrings("limen: the ESP /boot does not exist\n", err.written());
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

    try populate(tmp.dir, true, true);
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
    try populate(tmp.dir, true, true);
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
    try populate(tmp.dir, true, true);
    try tmp.dir.deleteFile(testing.io, conf_path);
    try tmp.dir.createDirPath(testing.io, conf_path);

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
    try populate(tmp.dir, true, true);
    try writeFile(tmp.dir, conf_path, "timeout: 3\n/Windows\n");

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), "root=UUID=y rw");
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expect(std.mem.find(u8, result.err, "${CMDLINE}=root=UUID=y rw\n") != null);
}

test "list names the file it could not read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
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
    try testing.expectEqual(Exit.failure, list(&ctx));
    try testing.expectEqualStrings("limen: could not read /boot: too many levels of symbolic links\n", err.written());
}

test "dry-run changes nothing and prints the new limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, false, false);

    const result = try runSync(arena, tmp.dir, .interactive, true, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(
        "limen: kernel 6.18.67_1 is the default, no older kernels\nlimen: /boot/EFI/limine/limine.conf would change to:\n" ++ synced_conf,
        result.out,
    );
    try testing.expectEqualStrings("", result.err);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(stale_conf, try tmp.dir.readFile(testing.io, conf_path, &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, conf_path ++ ".old", .{}));
}

test "a missing log directory is only a warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, false);

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("limen: warning: could not write /var/log/limen.log: no such file or directory\n", result.err);
}

test "a held lock fails the run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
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
    try populate(tmp.dir, false, true);

    const result = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: could not lock /run/limen.lock: no such file or directory, nothing was changed\n", result.err);
}

fn runInit(arena: Allocator, root: Dir, dry_run: bool, cmdline_arg: ?[]const u8, running_cmdline: ?[]const u8) !Captured {
    return runInitLive(arena, root, dry_run, cmdline_arg, running_cmdline, null);
}

fn runInitLive(arena: Allocator, root: Dir, dry_run: bool, cmdline_arg: ?[]const u8, running_cmdline: ?[]const u8, live: ?snapshots.Live) !Captured {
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
        .lock_timeout = .fromSeconds(1),
        .running_cmdline = running_cmdline,
        .live = live,
    };
    return .{ .exit = init(&ctx, cmdline_arg), .out = out.written(), .err = err.written() };
}

const bare_conf = "timeout: 3\n\n/Windows\n    protocol: efi\n";

fn populateBare(dir: Dir) !void {
    try populate(dir, true, true);
    try writeFile(dir, conf_path, bare_conf);
}

test "init adds the macro and the block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n",
        try tmp.dir.readFile(testing.io, conf_path, &buf),
    );
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, conf_path ++ ".old", &buf));
    try testing.expectEqualStrings(
        "limen: added the ${CMDLINE}= line and the limen kernels block to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\n" ++
            "limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n",
        result.out,
    );
    const logged = try tmp.dir.readFile(testing.io, "var/log/limen.log", &buf);
    try testing.expect(std.mem.endsWith(u8, logged, "init: added the ${CMDLINE}= line and the limen kernels block\n"));
}

const active_live: snapshots.Live = .{
    .mountinfo = "28 1 0:26 /@ / rw - btrfs /dev/sda3 rw,subvol=/@\n35 28 0:26 /@snapshots /.snapshots rw - btrfs /dev/sda3 rw,subvol=/@snapshots\n",
    .cmdline = "root=UUID=x rw\n",
};

test "init adds the snapshots pair when snapshot support is active" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);
    try tmp.dir.createDirPath(testing.io, ".snapshots");

    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Windows\n    protocol: efi\n",
        try tmp.dir.readFile(testing.io, conf_path, &buf),
    );
    try testing.expectEqualStrings(
        "limen: added the ${CMDLINE}= line and the limen kernels and snapshots blocks to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\n" ++
            "limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n",
        result.out,
    );
}

test "init leaves out the snapshots pair without the snapshots directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n",
        try tmp.dir.readFile(testing.io, conf_path, &buf),
    );
}

test "init leaves a file with the kernels pair unchanged when snapshot support is active" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);

    const result = try runInitLive(arena, tmp.dir, false, null, null, active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("limen: /boot/EFI/limine/limine.conf is already set up, nothing was changed\n", result.out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, conf_path ++ ".old", .{}));
}

test "init refuses in a snapshot boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    var live = active_live;
    live.cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n";
    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", live);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: booted into snapshot 4, the ESP was not changed\n", result.err);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, conf_path, &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, conf_path ++ ".old", .{}));
}

test "init refuses in a snapshot boot before it reads limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);
    try tmp.dir.deleteFile(testing.io, conf_path);
    try tmp.dir.createDirPath(testing.io, conf_path);

    var live = active_live;
    live.cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n";
    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", live);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: booted into snapshot 4, the ESP was not changed\n", result.err);
}

test "kernel-hook in a snapshot boot only warns, also without root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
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
        .live = .{ .mountinfo = active_live.mountinfo, .cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n" },
        .privileged = false,
    };
    try testing.expectEqual(Exit.ok, sync(&ctx, .hook));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqualStrings("limen: warning: booted into snapshot 4, the ESP was not changed\n", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, lock.path, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

test "--cmdline wins over the running command line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, false, "root=UUID=y ro", "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expect(std.mem.find(u8, try tmp.dir.readFile(testing.io, conf_path, &buf), "\n${CMDLINE}=root=UUID=y ro\n") != null);
}

test "init, then sync fills the block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    try testing.expectEqual(Exit.ok, (try runInit(arena, tmp.dir, false, null, "root=UUID=x rw")).exit);
    const synced = try runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, synced.exit);
    var buf: [2048]u8 = undefined;
    try testing.expect(std.mem.find(u8, try tmp.dir.readFile(testing.io, conf_path, &buf), "    path: boot():/vmlinuz-6.18.67_1\n") != null);
}

test "init on a set-up file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);

    const result = try runInit(arena, tmp.dir, false, null, null);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("limen: /boot/EFI/limine/limine.conf is already set up, nothing was changed\n", result.out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, conf_path ++ ".old", .{}));
}

test "init dry run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, true, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expect(std.mem.startsWith(u8, result.out, "limen: /boot/EFI/limine/limine.conf would change to:\n"));
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, conf_path, &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, conf_path ++ ".old", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, lock.path, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

test "init without a command line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, false, null, null);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings(
        "limen: the ${CMDLINE}= line is missing and the kernel command line is unknown; pass it with --cmdline, nothing was changed\n",
        result.err,
    );
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, conf_path, &buf));
}

test "init warns about default_entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
    try writeFile(tmp.dir, conf_path, "timeout: 3\ndefault_entry: 2\n\n/Windows\n");

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(
        "limen: warning: /boot/EFI/limine/limine.conf sets default_entry; the new first entry can change which entry it selects\n",
        result.err,
    );
}

test "init without limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
    try tmp.dir.deleteFile(testing.io, conf_path);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expect(std.mem.startsWith(u8, result.err, "limen: no limine.conf found in /boot"));
}

fn expectInitWarnings(conf_text: []const u8, expected_err: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
    try writeFile(tmp.dir, conf_path, conf_text);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(expected_err, result.err);
}

test "init warns about remember_last_entry" {
    try expectInitWarnings(
        "remember_last_entry: yes\n\n/Windows\n",
        "limen: warning: /boot/EFI/limine/limine.conf sets remember_last_entry, so Limine boots the last chosen entry until limen's is picked once\n",
    );
    try expectInitWarnings("remember_last_entry: no\n\n/Windows\n", "");
}

test "init warns about both default_entry and remember_last_entry" {
    try expectInitWarnings(
        "default_entry: 2\nremember_last_entry: yes\n\n/Windows\n",
        "limen: warning: /boot/EFI/limine/limine.conf sets default_entry; the new first entry can change which entry it selects\n" ++
            "limen: warning: /boot/EFI/limine/limine.conf sets remember_last_entry, so Limine boots the last chosen entry until limen's is picked once\n",
    );
}

test "init that only adds the macro does not warn about default_entry" {
    try expectInitWarnings("default_entry: 2\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", "");
}

fn expectInitAdded(conf_text: []const u8, added: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
    try writeFile(tmp.dir, conf_path, conf_text);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    const expected_out = try std.fmt.allocPrint(arena, "limen: added {s} to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\n", .{added});
    try testing.expect(std.mem.startsWith(u8, result.out, expected_out));
    var buf: [1024]u8 = undefined;
    const logged = try tmp.dir.readFile(testing.io, "var/log/limen.log", &buf);
    try testing.expect(std.mem.endsWith(u8, logged, try std.fmt.allocPrint(arena, "init: added {s}\n", .{added})));
}

test "init reports a macro-only addition" {
    try expectInitAdded(
        "# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n",
        "the ${CMDLINE}= line",
    );
}

test "init reports a block-only addition" {
    try expectInitAdded(
        "${CMDLINE}=root=x\n\n/Windows\n",
        "the limen kernels block",
    );
}

test "a copy that fails after space was freed says limine.conf lacks the new entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
    var read_failure: state.ReadFailure = undefined;
    const target = (try state.openTarget(testing.io, arena, tmp.dir, "", .{}, &read_failure)).?;
    defer target.esp.close(testing.io);
    const conf = target.conf.?;
    defer conf.dir.close(testing.io);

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
    const input: plan_mod.SyncInput = .{
        .conf_text = stale_conf,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .discovery = .{ .kernels = &.{}, .skipped = &.{} },
        .efi = &.{},
    };
    // The source's digest is not this one, so the copy fails after the interim limine.conf was written.
    const plan: plan_mod.Plan = .{
        .efi_updates = &.{},
        .current_conf = stale_conf,
        .new_conf = synced_conf,
        .interim_conf = "interim\n",
        .kernels = &.{},
        .skipped = &.{},
        .store_copies = &.{.{ .source = "vmlinuz-6.18.67_1", .digest = @splat('0') }},
        .drops = &.{.{ .num = 3, .reason = .reserve }},
    };
    var outcome: Outcome = .{};
    const preface: Preface = .{ .done = "limen: captured\n" };
    try testing.expectEqual(Exit.failure, finish(&ctx, target, conf, input, .{ .vmlinuz = 0, .initramfs = 0 }, plan, preface, &outcome));
    try testing.expectEqualStrings(
        "limen: could not write /boot/limen/store/00000000000000000000000000000000: the source changed while it was copied, " ++
            "/boot/EFI/limine/limine.conf was updated without the new entries\n",
        err.written(),
    );
    try testing.expectEqualStrings("limen: dropped the entry of snapshot 3: below the space reserve\n", out.written());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("interim\n", try tmp.dir.readFile(testing.io, conf_path, &buf));
}

test "a deletion that fails before the copies says limine.conf lacks the new entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populate(tmp.dir, true, true);
    try tmp.dir.createDirPath(testing.io, "boot/limen/records/3/x");
    var read_failure: state.ReadFailure = undefined;
    const target = (try state.openTarget(testing.io, arena, tmp.dir, "", .{}, &read_failure)).?;
    defer target.esp.close(testing.io);
    const conf = target.conf.?;
    defer conf.dir.close(testing.io);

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
    const input: plan_mod.SyncInput = .{
        .conf_text = stale_conf,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .discovery = .{ .kernels = &.{}, .skipped = &.{} },
        .efi = &.{},
    };
    // records/3 is a directory with an entry, so deleting it fails in the first phase, after the interim text.
    const plan: plan_mod.Plan = .{
        .efi_updates = &.{},
        .current_conf = stale_conf,
        .new_conf = synced_conf,
        .interim_conf = "interim\n",
        .kernels = &.{},
        .skipped = &.{},
        .store_copies = &.{.{ .source = "vmlinuz-6.18.67_1", .digest = @splat('0') }},
        .record_deletes = &.{3},
        .drops = &.{.{ .num = 3, .reason = .reserve }},
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(Exit.failure, finish(&ctx, target, conf, input, .{ .vmlinuz = 0, .initramfs = 0 }, plan, .{}, &outcome));
    try testing.expectEqualStrings(
        "limen: could not delete /boot/limen/records/3: is a directory, /boot/EFI/limine/limine.conf was updated without the new entries\n",
        err.written(),
    );
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("interim\n", try tmp.dir.readFile(testing.io, conf_path, &buf));
}

test "list skips the snapshots only for permission errors without root" {
    try testing.expect(listCanSkipSnapshots(error.AccessDenied, false));
    try testing.expect(listCanSkipSnapshots(error.PermissionDenied, false));
    try testing.expect(!listCanSkipSnapshots(error.AccessDenied, true));
    try testing.expect(!listCanSkipSnapshots(error.Malformed, false));
    try testing.expect(!listCanSkipSnapshots(error.OutOfMemory, false));
}

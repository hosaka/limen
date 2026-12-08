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
const reason = @import("reason.zig").reason;

pub const Exit = enum(u8) { ok = 0, failure = 1, usage = 2 };
pub const Mode = enum { interactive, hook };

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
    live: ?snapshots.Live = null,
    space_override: ?esp_files.Space = null,
};

const Outcome = struct {
    text: []const u8 = "",

    // The stderr message and the log outcome share this one formatting so they cannot drift.
    fn fail(self: *Outcome, ctx: *const Context, comptime fmt: []const u8, args: anytype) Exit {
        const message = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        ctx.err.print("limen: {s}\n", .{message}) catch {};
        self.text = std.fmt.allocPrint(ctx.arena, "error: {s}", .{message}) catch "error: out of memory";
        return .failure;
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
    const text = state.readProcfs(ctx.io, ctx.arena, osrelease_path, 256) orelse return null;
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
    list_mod.render(ctx.out, .{
        .booted_kernel = readBootedKernel(ctx),
        .esp_display = target.esp_display,
        .space = ctx.space_override orelse esp_files.space(target.esp) catch null,
        .reserve_bytes = reserve.bytes(ctx.config.reserve, layout.largestFiles(layout_input)),
        .conf_display = if (target.conf) |conf| conf.display else null,
        .discovery = discovery,
    }) catch return .failure;
    return .ok;
}

pub fn sync(ctx: *const Context, mode: Mode) Exit {
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        printOpenFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        if (mode == .hook) return .ok;
        printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(io);
    const conf = target.conf orelse {
        if (mode == .hook and ctx.config.limine_conf == null) return .ok;
        printConfLookupFailure(ctx, target);
        return .failure;
    };
    defer conf.dir.close(io);

    const lock_file = acquireLock(ctx) catch return .failure;
    defer if (lock_file) |file| file.close(io);

    var outcome: Outcome = .{};
    const exit = syncLocked(ctx, target, conf, &outcome);
    if (!ctx.dry_run) appendLog(ctx, if (mode == .hook) "kernel-hook" else "sync", outcome.text);
    return exit;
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

fn failRead(ctx: *const Context, outcome: *Outcome, err: anyerror, failure: state.ReadFailure) Exit {
    return outcome.fail(ctx, "{s}", .{readFailureMessage(ctx, err, failure)});
}

fn failWrite(ctx: *const Context, outcome: *Outcome, conf: state.Conf, failure: execute_mod.Failure) Exit {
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
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        printOpenFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(io);
    const conf = target.conf orelse {
        printConfLookupFailure(ctx, target);
        return .failure;
    };
    defer conf.dir.close(io);

    const lock_file = acquireLock(ctx) catch return .failure;
    defer if (lock_file) |file| file.close(io);

    var outcome: Outcome = .{};
    const exit = initLocked(ctx, conf, cmdline_arg, &outcome);
    if (!ctx.dry_run) appendLog(ctx, "init", outcome.text);
    return exit;
}

fn initLocked(ctx: *const Context, conf: state.Conf, cmdline_arg: ?[]const u8, outcome: *Outcome) Exit {
    const macro_name = ctx.config.cmdline_macro;
    var read_failure: state.ReadFailure = undefined;
    const text = state.readConfText(ctx.io, ctx.arena, conf, &read_failure) catch |err| {
        return failRead(ctx, outcome, err, read_failure);
    };
    const prepared = init_mod.prepare(ctx.arena, text, macro_name, cmdline_arg orelse ctx.running_cmdline) catch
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
    execute_mod.execute(ctx.io, ctx.arena, conf, written, &failure) catch {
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
    if (!change.added_macro) return "the limen kernels block";
    return std.fmt.allocPrint(arena, "the ${{{s}}}= line and the limen kernels block", .{macro_name});
}

fn printInitHint(ctx: *const Context, conf_text: []const u8) void {
    const macro_name = ctx.config.cmdline_macro;
    const has_macro = limine_conf.countMacroLines(conf_text, macro_name) > 0;
    const value: ?[]const u8 = if (has_macro) null else ctx.running_cmdline orelse "<kernel command line>";
    const lines = init_mod.setupLines(ctx.arena, macro_name, value, true) catch return;
    ctx.err.print("Run 'limen init' to add it, or add these lines before the first entry:\n{s}", .{lines}) catch {};
}

fn syncLocked(ctx: *const Context, target: state.Target, conf: state.Conf, outcome: *Outcome) Exit {
    const io = ctx.io;
    var read_failure: state.ReadFailure = undefined;
    const input = state.readSyncInput(io, ctx.arena, target, conf, ctx.config, &read_failure) catch |err| {
        return failRead(ctx, outcome, err, read_failure);
    };

    for (input.discovery.skipped) |kernel| {
        ctx.err.print("limen: warning: skipped {s}/{s}: no modules for {s}\n", .{ target.esp_display, kernel.vmlinuz.name, kernel.version }) catch {};
    }
    for (input.discovery.kernels) |kernel| {
        if (kernel.initramfs == null) {
            ctx.err.print("limen: warning: kernel {s} has no initramfs, its entry boots without one\n", .{kernel.version}) catch {};
        }
    }

    const result = plan_mod.planSync(ctx.arena, input) catch
        return outcome.fail(ctx, "planning failed: out of memory, nothing was changed", .{});
    const plan = switch (result) {
        .ok => |plan| plan,
        .problem => |problem| return switch (problem) {
            .conf => |conf_problem| {
                const exit = outcome.fail(ctx, "{s}, nothing was changed", .{describeProblem(ctx, conf_problem, conf.display)});
                if (conf_problem == .no_kernels_block) printInitHint(ctx, input.conf_text);
                return exit;
            },
            .no_kernels => outcome.fail(ctx, "no kernels with modules in {s}, nothing was changed", .{target.esp_display}),
        },
    };

    if (ctx.verbose) {
        ctx.out.print("limen: using {s}\n", .{conf.display}) catch {};
        for (plan.kernels) |kernel| {
            ctx.out.print("limen: kernel {s}: {s}, {s}\n", .{
                kernel.version,
                kernel.vmlinuz.name,
                if (kernel.initramfs) |initramfs| initramfs.name else "no initramfs",
            }) catch {};
        }
    }

    const conf_dir_display = std.fs.path.dirname(conf.display) orelse "";
    if (ctx.dry_run) {
        for (plan.efi_updates) |binary| {
            ctx.out.print("limen: would update {s}/{s} from the limine package\n", .{ conf_dir_display, binary.name }) catch {};
        }
        printDefaultKernel(ctx, plan);
        if (plan.new_conf) |new_conf| {
            ctx.out.print("limen: {s} would change to:\n{s}", .{ conf.display, new_conf }) catch {};
        } else {
            ctx.out.print("limen: {s} unchanged\n", .{conf.display}) catch {};
        }
        return .ok;
    }

    var failure: execute_mod.Failure = undefined;
    execute_mod.execute(io, ctx.arena, conf, plan, &failure) catch {
        printUpdatedEfi(ctx, conf_dir_display, plan.efi_updates[0..failure.efi_written]);
        return failWrite(ctx, outcome, conf, failure);
    };

    printUpdatedEfi(ctx, conf_dir_display, plan.efi_updates);
    printDefaultKernel(ctx, plan);
    const conf_state: []const u8 = if (plan.new_conf != null) "updated" else "unchanged";
    if (plan.new_conf != null) {
        ctx.out.print("limen: {s} updated, previous version in {s}.old\n", .{ conf.display, conf.name }) catch {};
    } else {
        ctx.out.print("limen: {s} unchanged\n", .{conf.display}) catch {};
    }
    outcome.text = std.fmt.allocPrint(ctx.arena, "default {s}, {d} older, {d} EFI updated, limine.conf {s}", .{
        plan.kernels[0].version,
        plan.kernels.len - 1,
        plan.efi_updates.len,
        conf_state,
    }) catch "";
    return .ok;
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

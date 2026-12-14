const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Config = @import("config.zig").Config;
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const Mode = context.Mode;
const Outcome = context.Outcome;
const state = @import("state.zig");
const plan_mod = @import("plan.zig");
const enroll = @import("enroll.zig");
const limine_conf = @import("limine_conf.zig");
const init_mod = @import("init.zig");
const execute_mod = @import("execute.zig");
const esp_files = @import("esp.zig");
const layout = @import("layout.zig");
const list_mod = @import("list.zig");
const snapshots = @import("snapshots.zig");
const mountinfo = @import("mountinfo.zig");
const cmdline = @import("cmdline.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");
const reason = @import("reason.zig").reason;

pub const read_out_of_memory = "could not read the system state: out of memory";
pub const plan_out_of_memory = "planning failed: out of memory, nothing was changed";

pub fn failOutOfMemory(ctx: *const Context, outcome: *Outcome) Exit {
    return outcome.fail(ctx, plan_out_of_memory, .{});
}

pub fn describeProblem(ctx: *const Context, problem: limine_conf.Problem, conf_display: []const u8) []const u8 {
    var buffer: Io.Writer.Allocating = .init(ctx.arena);
    limine_conf.describe(&buffer.writer, problem, ctx.config.cmdline_macro, conf_display) catch return "out of memory";
    return buffer.written();
}

pub fn printConfLookupFailure(ctx: *const Context, target: state.Target) void {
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

pub fn inactiveReason(ctx: *const Context, why: snapshots.Inactive) []const u8 {
    const snapshots_dir = ctx.config.snapshots_dir;
    return switch (why) {
        .not_live_root => "the root is not the running system",
        .no_snapshots_dir => std.fmt.allocPrint(ctx.arena, "{s} does not exist", .{snapshots_dir}) catch "out of memory",
        .not_btrfs => std.fmt.allocPrint(ctx.arena, "{s} is not on btrfs", .{snapshots_dir}) catch "out of memory",
        .not_subvolume => std.fmt.allocPrint(ctx.arena, "{s} is not a btrfs subvolume", .{snapshots_dir}) catch "out of memory",
        .other_filesystem => std.fmt.allocPrint(ctx.arena, "{s} is not on the same btrfs file system as /", .{snapshots_dir}) catch "out of memory",
        .unusable_subvolume_path => std.fmt.allocPrint(
            ctx.arena,
            "the subvolume path of {s} has whitespace, a comma, a quote or a control character, which a boot entry cannot carry",
            .{snapshots_dir},
        ) catch "out of memory",
    };
}

pub fn printNeedsRoot(w: *Io.Writer, command: []const u8) void {
    // Only the repair of verify writes, so a plain verify never gets here.
    const shown = if (std.mem.eql(u8, command, "verify")) "verify --repair" else command;
    w.print("limen: {s} changes the ESP and needs root (use --dry-run to only look), nothing was changed\n", .{shown}) catch {};
}

pub fn printRollbackNeedsRoot(w: *Io.Writer, command: []const u8) void {
    w.print("limen: {s} needs root, also with --dry-run, because it mounts the top level of the btrfs file system, nothing was changed\n", .{command}) catch {};
}

test "the refusals name the boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("booted into snapshot 4, the ESP was not changed", bootRefusal(arena, .{ .snapshot = 4 }));
    try testing.expectEqualStrings("booted into a snapshot, the ESP was not changed", bootRefusal(arena, .{ .snapshot = null }));
    try testing.expectEqualStrings(
        "the running root is /@.old now, reboot first, the ESP was not changed",
        bootRefusal(arena, .{ .replaced_root = "/@.old" }),
    );
}

test "the root message names verify --repair, as plain verify needs no root" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    printNeedsRoot(&aw.writer, "verify");
    try testing.expectEqualStrings("limen: verify --repair changes the ESP and needs root (use --dry-run to only look), nothing was changed\n", aw.written());
}

test "rollback asks for root also for a dry run" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    printRollbackNeedsRoot(&aw.writer, "rollback --finish");
    try testing.expectEqualStrings(
        "limen: rollback --finish needs root, also with --dry-run, because it mounts the top level of the btrfs file system, nothing was changed\n",
        aw.written(),
    );
}

fn readFailureMessage(ctx: *const Context, err: anyerror, failure: state.ReadFailure) []const u8 {
    if (err == error.OutOfMemory) return read_out_of_memory ++ ", nothing was changed";
    return std.fmt.allocPrint(ctx.arena, "could not read {s}: {s}, nothing was changed", .{ failure.path, reason(failure.err) }) catch "out of memory";
}

pub fn printOpenFailure(ctx: *const Context, err: anyerror, failure: state.ReadFailure) void {
    ctx.err.print("limen: {s}\n", .{readFailureMessage(ctx, err, failure)}) catch {};
}

pub fn printReadFailure(ctx: *const Context, err: anyerror, failure: state.ReadFailure) void {
    if (err == error.OutOfMemory) {
        ctx.err.writeAll("limen: " ++ read_out_of_memory ++ "\n") catch {};
        return;
    }
    ctx.err.print("limen: could not read {s}: {s}\n", .{ failure.path, reason(failure.err) }) catch {};
}

pub fn printMissingEsp(ctx: *const Context) void {
    const esp_display = state.displayPath(ctx.arena, ctx.root_display, ctx.config.esp) catch ctx.config.esp;
    ctx.err.print("limen: the ESP {s} does not exist\n", .{esp_display}) catch {};
}

pub fn failRead(ctx: *const Context, outcome: *Outcome, err: anyerror, failure: state.ReadFailure) Exit {
    return outcome.fail(ctx, "{s}", .{readFailureMessage(ctx, err, failure)});
}

pub fn failWrite(ctx: *const Context, outcome: *Outcome, conf: state.Conf, failure: execute_mod.Failure, preface: Preface) Exit {
    const suffix = preface.failure_suffix;
    if (failure.deleting) {
        const conf_state = if (failure.interim)
            std.fmt.allocPrint(ctx.arena, "was updated without {s}", .{preface.withheld}) catch "was updated"
        else if (failure.conf_replaced)
            "was updated"
        else
            "is unchanged";
        const action = if (failure.syncing) "sync" else "delete";
        return outcome.fail(ctx, "could not {s} {s}: {s}, {s} {s}{s}", .{ action, failure.path, reason(failure.err), conf.display, conf_state, suffix });
    }
    if (failure.interim) {
        return outcome.fail(ctx, "could not {f}: {s}, {s} was updated without {s}{s}", .{ writeFailure(failure), reason(failure.err), conf.display, preface.withheld, suffix });
    }
    if (failure.conf_replaced) {
        return outcome.fail(ctx, "could not sync {s} after replacing it: {s}{s}", .{ conf.display, reason(failure.err), suffix });
    }
    return outcome.fail(ctx, "could not {f}: {s}, {s} is unchanged{s}", .{ writeFailure(failure), reason(failure.err), conf.display, suffix });
}

/// What a failed file operation reads as: a sync that failed after the rename landed, or the operation itself.
/// Print it with `{f}`, after "could not ".
pub fn writeFailure(failure: execute_mod.Failure) FileFailure {
    return .{ .path = failure.path, .verb = .write, .renamed = failure.renamed };
}

pub const FileFailure = struct {
    path: []const u8,
    verb: enum { write, restore, keep, put_back },
    renamed: bool,

    pub fn format(self: FileFailure, w: *Io.Writer) Io.Writer.Error!void {
        const base, const done_by = switch (self.verb) {
            .write => .{ "write", "writing it" },
            .restore => .{ "restore", "restoring it" },
            .keep => .{ "keep", "keeping it" },
            .put_back => .{ "put back", "putting it back" },
        };
        if (self.renamed) return w.print("sync {s} after {s}", .{ self.path, done_by });
        return w.print("{s} {s}", .{ base, self.path });
    }
};

test "a file failure reads as a sync only once the rename landed" {
    var buf: [128]u8 = undefined;
    const cases = [_]struct { FileFailure, []const u8 }{
        .{ .{ .path = "/boot/a", .verb = .write, .renamed = false }, "write /boot/a" },
        .{ .{ .path = "/boot/a", .verb = .write, .renamed = true }, "sync /boot/a after writing it" },
        .{ .{ .path = "/boot/b", .verb = .restore, .renamed = false }, "restore /boot/b" },
        .{ .{ .path = "/boot/b", .verb = .restore, .renamed = true }, "sync /boot/b after restoring it" },
        .{ .{ .path = "/boot/c", .verb = .keep, .renamed = false }, "keep /boot/c" },
        .{ .{ .path = "/boot/c", .verb = .keep, .renamed = true }, "sync /boot/c after keeping it" },
        .{ .{ .path = "/boot/d", .verb = .put_back, .renamed = false }, "put back /boot/d" },
        .{ .{ .path = "/boot/d", .verb = .put_back, .renamed = true }, "sync /boot/d after putting it back" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buf, "{f}", .{case[0]}));
    }
}

pub const root_subvolume_placeholder = "<root subvolume>";

/// The subvolume the live root is mounted from, when the root is btrfs.
pub fn liveBtrfsRoot(arena: Allocator, live: ?snapshots.Live) Allocator.Error!?[]const u8 {
    const system = live orelse return null;
    const mounts = try mountinfo.parse(arena, system.mountinfo);
    const root = mountinfo.containing(mounts, "/") orelse return null;
    if (!std.mem.eql(u8, root.fstype, "btrfs")) return null;
    return if (cmdline.fitsRootflags(root.root)) root.root else root_subvolume_placeholder;
}

pub fn describeRootSubvolume(arena: Allocator, macro_name: []const u8, conf_display: []const u8, naming: cmdline.RootSubvolume, subvol_path: []const u8) Allocator.Error![]const u8 {
    return switch (naming) {
        .by_id => std.fmt.allocPrint(arena, "${{{s}}} in {s} names the root subvolume by its id, which a rollback changes, use rootflags=subvol={s} instead of subvolid=", .{ macro_name, conf_display, subvol_path }),
        else => std.fmt.allocPrint(arena, "${{{s}}} in {s} does not name the root subvolume, add rootflags=subvol={s} so that a rollback boots the restored root", .{ macro_name, conf_display, subvol_path }),
    };
}

pub fn warnRootSubvolume(ctx: *const Context, conf_display: []const u8, macro_value: []const u8) void {
    const naming = cmdline.rootSubvolume(macro_value);
    if (naming == .by_path) return;
    const subvol_path = liveBtrfsRoot(ctx.arena, ctx.live) catch return orelse return;
    const sentence = describeRootSubvolume(ctx.arena, ctx.config.cmdline_macro, conf_display, naming, subvol_path) catch return;
    ctx.err.print("limen: warning: {s}\n", .{sentence}) catch {};
}

fn printInitHint(ctx: *const Context, conf_text: []const u8) void {
    const macro_name = ctx.config.cmdline_macro;
    const has_macro = limine_conf.hasMacroOutsideBlocks(conf_text, macro_name);
    const value: ?[]const u8 = if (has_macro) null else ctx.running_cmdline orelse "<kernel command line>";
    const lines = init_mod.setupLines(ctx.arena, macro_name, value, true, false) catch return;
    ctx.err.print("Run 'limen init' to add it, or add these lines before the first entry:\n{s}", .{lines}) catch {};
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
        .snapshot_boot => |num| return refuseBoot(ctx, mode, outcome, .{ .snapshot = num }),
        .replaced_root => |path| return refuseBoot(ctx, mode, outcome, .{ .replaced_root = path }),
        .conf => |conf_problem| {
            printInputWarnings(ctx, target, input, &.{});
            const exit = outcome.fail(ctx, "{s}, nothing was changed", .{describeProblem(ctx, conf_problem, conf.display)});
            if (conf_problem == .no_kernels_block) printInitHint(ctx, input.conf_text);
            return exit;
        },
        .no_kernels => {
            printInputWarnings(ctx, target, input, &.{});
            return outcome.fail(ctx, "no kernels with modules in {s}, nothing was changed", .{target.esp_display});
        },
        .capture_refused => |refused| {
            const text = describeRefusal(ctx, target, input, refused) catch
                return outcome.fail(ctx, plan_out_of_memory, .{});
            return outcome.fail(ctx, "{s}, nothing was changed", .{text});
        },
        .binaries => |refusal| {
            const text = describeBinariesRefusal(ctx.arena, target, refusal) catch
                return outcome.fail(ctx, plan_out_of_memory, .{});
            return outcome.refuse(ctx, mode, "{s}, nothing was changed", .{text});
        },
    }
}

/// Why the Limine binaries refuse a limine.conf write, without saying what changed.
pub fn describeBinariesRefusal(arena: Allocator, target: state.Target, refusal: enroll.Refusal) Allocator.Error![]const u8 {
    return switch (refusal) {
        .enrolled => |path| std.fmt.allocPrint(
            arena,
            "{s} has a hash of limine.conf enrolled, which this change would break, set secure_boot = yes in /etc/limen.conf",
            .{try state.espDisplayPath(arena, target, path)},
        ),
        .wider_slot => |path| std.fmt.allocPrint(
            arena,
            "{s} has a limine.conf hash slot this limen does not support yet",
            .{try state.espDisplayPath(arena, target, path)},
        ),
    };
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
        .snapshot_deleted, .no_modules, .store_file_missing, .store_file_damaged => try w.print("snapshot {d} cannot be captured: {s}", .{ refused.num, dropReasonText(refused.reason) }),
    }
}

/// What a command adds to the lines of the sync it includes.
pub const Preface = struct {
    /// Printed before the lines of a dry run.
    planned: []const u8 = "",
    /// Printed before the lines of a run that carried out the plan.
    done: []const u8 = "",
    /// Printed after `done`, for lines that read the same in the plan and after the run.
    repeated: []const u8 = "",
    /// The plan was shown before a question, so the lines after the run leave out what would only repeat it:
    /// `repeated`, the input warnings and the default kernel.
    shown: bool = false,
    /// Put before the sync's outcome in the log line.
    log: []const u8 = "",
    /// Put after the sync's outcome in the log line.
    log_suffix: []const u8 = "",
    /// Put after the message when carrying out the plan fails, for what the command changed before it.
    failure_suffix: []const u8 = "",
    /// What a conf updated between the two phases lacks.
    withheld: []const u8 = "the new entries",
};

/// The verbose lines, before anything is printed or changed.
pub fn explain(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    input: plan_mod.SyncInput,
    largest: layout.Sizes,
    plan: plan_mod.Plan,
) void {
    if (!ctx.verbose) return;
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

pub fn printPlanned(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    preface: Preface,
) void {
    printPlannedActions(ctx, target, input, plan, preface);
    if (plan.new_conf) |new_conf| {
        ctx.out.print("limen: {s} would change to:\n{s}", .{ conf.display, new_conf }) catch {};
    } else {
        ctx.out.print("limen: {s} unchanged\n", .{conf.display}) catch {};
    }
}

/// The lines of a dry run without the new limine.conf.
pub fn printPlannedActions(
    ctx: *const Context,
    target: state.Target,
    input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    preface: Preface,
) void {
    ctx.out.writeAll(preface.planned) catch {};
    printInputWarnings(ctx, target, input, plan.binaries.kept);
    printEfiUpdates(ctx, target, "would update", plan.efi_updates);
    printDefaultKernel(ctx, plan);
    printPlannedRemovals(ctx.arena, ctx.out, target, plan) catch {};
}

pub fn failExecution(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    failure: execute_mod.Failure,
    preface: Preface,
    outcome: *Outcome,
) Exit {
    if (!preface.shown) printInputWarnings(ctx, target, input, plan.binaries.kept);
    printEfiUpdates(ctx, target, "updated", plan.efi_updates[0..failure.efi_written]);
    if (failure.deleting or failure.interim) printDrops(ctx.out, plan.drops) catch {};
    return failWrite(ctx, outcome, conf, failure, preface);
}

pub fn printDone(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    preface: Preface,
    outcome: *Outcome,
) Exit {
    ctx.out.writeAll(preface.done) catch {};
    if (!preface.shown) {
        ctx.out.writeAll(preface.repeated) catch {};
        printInputWarnings(ctx, target, input, plan.binaries.kept);
    }
    printEfiUpdates(ctx, target, "updated", plan.efi_updates);
    if (!preface.shown) printDefaultKernel(ctx, plan);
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
    explain(ctx, target, conf, input, largest, plan);
    if (ctx.dry_run) {
        printPlanned(ctx, target, conf, input, plan, preface);
        return .ok;
    }
    var failure: execute_mod.Failure = undefined;
    execute_mod.execute(ctx.io, ctx.arena, target, conf, plan, &failure) catch
        return failExecution(ctx, target, conf, input, plan, failure, preface, outcome);
    return printDone(ctx, target, conf, input, plan, preface, outcome);
}

/// Why a snapshot command cannot run, null when snapshot support is active.
pub fn inactiveSupport(ctx: *const Context, support: snapshots.Support) ?[]const u8 {
    return switch (support) {
        .active => null,
        .off => "snapshot support is not active (snapshots = off)",
        .inactive => |why| std.fmt.allocPrint(ctx.arena, "snapshot support is not active ({s})", .{inactiveReason(ctx, why)}) catch "snapshot support is not active",
    };
}

pub fn bootRefusal(arena: Allocator, booted: snapshots.Booted) []const u8 {
    return switch (booted) {
        .normal => unreachable,
        .snapshot => |maybe_num| if (maybe_num) |num|
            std.fmt.allocPrint(arena, "booted into snapshot {d}, the ESP was not changed", .{num}) catch "out of memory"
        else
            "booted into a snapshot, the ESP was not changed",
        .replaced_root => |path| std.fmt.allocPrint(arena, "the running root is {s} now, reboot first, the ESP was not changed", .{path}) catch "out of memory",
    };
}

pub fn refuseBoot(ctx: *const Context, mode: Mode, outcome: *Outcome, booted: snapshots.Booted) Exit {
    const message = bootRefusal(ctx.arena, booted);
    // A package installed inside a snapshot boot must not fail because of its kernel hook.
    if (mode == .hook) {
        ctx.err.print("limen: warning: {s}\n", .{message}) catch {};
        outcome.text = message;
        return .ok;
    }
    return outcome.refuse(ctx, mode, "{s}", .{message});
}

fn printInputWarnings(ctx: *const Context, target: state.Target, input: plan_mod.SyncInput, kept: []const enroll.Kept) void {
    const discovery = input.discovery;
    for (discovery.skipped) |kernel| {
        ctx.err.print("limen: warning: skipped {s}/{s}: no modules for {s}", .{ target.esp_display, kernel.vmlinuz.name, kernel.version }) catch {};
        if (target.root_display.len != 0) {
            ctx.err.print(" in {s}/{s}", .{ target.root_display, layout.modules_dir }) catch {};
        }
        ctx.err.writeByte('\n') catch {};
    }
    for (discovery.unreadable) |file| {
        ctx.err.print("limen: warning: skipped {s}/{s}: cannot read its kernel version\n", .{ target.esp_display, file.name }) catch {};
    }
    for (discovery.kernels) |kernel| {
        if (kernel.initramfs == null) {
            ctx.err.print("limen: warning: kernel {s} has no initramfs, its entry boots without one\n", .{kernel.version}) catch {};
        }
    }
    warnEfiDir(ctx.err, input.efi_dir_problem, "updated");
    warnKept(ctx.err, target, kept);
    warnEfiUnreadable(ctx.err, input.efi_unreadable);
}

/// `not_done` names what was not done to the EFI binaries, `updated` or `checked`.
pub fn warnEfiDir(w: *Io.Writer, problem: ?plan_mod.EfiDirProblem, not_done: []const u8) void {
    const found = problem orelse return;
    const what = switch (found.kind) {
        .missing => "does not exist",
        .no_limine => "holds no Limine binary",
    };
    w.print("limen: warning: efi_dir {s} {s}, the EFI binaries were not {s}\n", .{ found.dir, what, not_done }) catch {};
}

pub fn warnKept(w: *Io.Writer, target: state.Target, kept: []const enroll.Kept) void {
    const esp = std.mem.trimEnd(u8, target.esp_display, "/");
    for (kept) |binary| {
        const state_text, const action = switch (binary.reason) {
            .signed => .{ "is signed", "sign it" },
            .enrolled => .{ "has a hash of limine.conf enrolled", "enroll it again" },
        };
        w.print("limen: warning: {s}/{s} {s}, so it was not updated from {s}, set secure_boot = yes in /etc/limen.conf to have limen {s}\n", .{
            esp,
            binary.path,
            state_text,
            binary.source,
            action,
        }) catch {};
    }
}

pub fn warnEfiUnreadable(w: *Io.Writer, unreadable: []const plan_mod.Unreadable) void {
    for (unreadable) |entry| switch (entry.kind) {
        .file => w.print("limen: warning: could not read {s} ({s}), it was not checked for Limine\n", .{ entry.path, reason(entry.err) }) catch {},
        .directory => w.print("limen: warning: could not list {s} ({s}), its files were not checked for Limine\n", .{ entry.path, reason(entry.err) }) catch {},
    };
}

pub fn dropReasonText(drop_reason: snapshots.DropReason) []const u8 {
    return switch (drop_reason) {
        .snapshot_deleted => "snapshot deleted",
        .no_modules => "no modules for its kernel",
        .store_file_missing => "store file missing",
        .store_file_damaged => "store file damaged",
        .max_entries => "more than max_entries",
        .reserve => "below the space reserve",
    };
}

fn plural(count: usize, one: []const u8, many: []const u8) []const u8 {
    return if (count == 1) one else many;
}

fn printDrops(w: *Io.Writer, drops: []const snapshots.Drop) Io.Writer.Error!void {
    for (drops) |drop| {
        const what = if (drop.had_entry) "dropped the entry of" else "removed the leftover record of";
        try w.print("limen: {s} snapshot {d}: {s}\n", .{ what, drop.num, dropReasonText(drop.reason) });
    }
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

fn printPlannedRemovals(arena: Allocator, w: *Io.Writer, target: state.Target, plan: plan_mod.Plan) (Io.Writer.Error || Allocator.Error)!void {
    for (plan.drops) |drop| {
        const what = if (drop.had_entry) "drop the entry of" else "remove the leftover record of";
        try w.print("limen: would {s} snapshot {d}: {s}\n", .{ what, drop.num, dropReasonText(drop.reason) });
    }
    for (plan.record_deletes) |num| {
        const path = try std.fmt.allocPrint(arena, "{s}/{d}", .{ store.records_dir, num });
        try w.print("limen: would delete {s}\n", .{try state.espDisplayPath(arena, target, path)});
    }
    for (plan.store_deletes) |name| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, name });
        try w.print("limen: would delete {s}\n", .{try state.espDisplayPath(arena, target, path)});
    }
    for (plan.temporary_deletes) |path| try w.print("limen: would delete {s}\n", .{try state.espDisplayPath(arena, target, path)});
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
    return store.findRecord(entries.kept, num) != null;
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
    w.print("default {s}, {d} other, {d} EFI updated, limine.conf {s}", .{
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

fn printEfiUpdates(ctx: *const Context, target: state.Target, verb: []const u8, binaries: []const plan_mod.EfiBinary) void {
    for (binaries) |binary| {
        const path = state.espDisplayPath(ctx.arena, target, binary.path) catch binary.path;
        ctx.out.print("limen: {s} {s} from {s}\n", .{ verb, path, binary.source }) catch {};
    }
}

fn printDefaultKernel(ctx: *const Context, plan: plan_mod.Plan) void {
    ctx.out.print("limen: kernel {s} is the default, ", .{plan.kernels[0].version}) catch {};
    if (plan.kernels.len == 1) {
        ctx.out.writeAll("no other kernels\n") catch {};
        return;
    }
    ctx.out.writeAll("other: ") catch {};
    for (plan.kernels[1..], 0..) |kernel, i| {
        ctx.out.print("{s}{s}", .{ if (i == 0) "" else ", ", kernel.version }) catch {};
    }
    ctx.out.writeAll("\n") catch {};
}

test "an unreadable file or directory met while looking for Limine gets a warning of its own" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    warnEfiUnreadable(&aw.writer, &.{
        .{ .path = "/boot/EFI/Microsoft/Boot/bootmgfw.efi", .kind = .file, .err = error.InputOutput },
        .{ .path = "/boot/EFI/Vendor", .kind = .directory, .err = error.AccessDenied },
    });
    try testing.expectEqualStrings(
        "limen: warning: could not read /boot/EFI/Microsoft/Boot/bootmgfw.efi (input/output error), it was not checked for Limine\n" ++
            "limen: warning: could not list /boot/EFI/Vendor (permission denied), its files were not checked for Limine\n",
        aw.written(),
    );
}

test "a kept binary's warning says why it was kept and how to have limen take care of it" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const target: state.Target = .{ .root = undefined, .root_display = "/mnt", .esp = undefined, .esp_display = "/mnt/boot/", .conf = null };
    warnKept(&aw.writer, target, &.{
        .{ .path = "EFI/limine/limine_x64.efi", .source = "/mnt/usr/share/limine/BOOTX64.EFI", .reason = .signed },
        .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/mnt/usr/share/limine/BOOTX64.EFI", .reason = .enrolled },
    });
    try testing.expectEqualStrings(
        "limen: warning: /mnt/boot/EFI/limine/limine_x64.efi is signed, so it was not updated from /mnt/usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen sign it\n" ++
            "limen: warning: /mnt/boot/EFI/BOOT/BOOTX64.EFI has a hash of limine.conf enrolled, so it was not updated from /mnt/usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen enroll it again\n",
        aw.written(),
    );
}

test "a refusal by the Limine binaries names the binary under --root and the setting outside it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target: state.Target = .{ .root = undefined, .root_display = "/mnt", .esp = undefined, .esp_display = "/mnt/boot", .conf = null };
    try testing.expectEqualStrings(
        "/mnt/boot/EFI/BOOT/BOOTX64.EFI has a hash of limine.conf enrolled, which this change would break, set secure_boot = yes in /etc/limen.conf",
        try describeBinariesRefusal(arena, target, .{ .enrolled = "EFI/BOOT/BOOTX64.EFI" }),
    );
    try testing.expectEqualStrings(
        "/mnt/boot/EFI/BOOT/BOOTX64.EFI has a limine.conf hash slot this limen does not support yet",
        try describeBinariesRefusal(arena, target, .{ .wider_slot = "EFI/BOOT/BOOTX64.EFI" }),
    );
}

test "a btrfs root whose subvolume path cannot go into rootflags gets the placeholder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "/@root,x", "/@my\\040root" }) |subvol| {
        const text = try std.fmt.allocPrint(arena, "28 1 0:26 {s} / rw,noatime - btrfs /dev/vda3 rw\n", .{subvol});
        try testing.expectEqualStrings(root_subvolume_placeholder, (try liveBtrfsRoot(arena, .{ .mountinfo = text, .cmdline = "" })).?);
    }
    const plain = "28 1 0:26 /@ / rw,noatime - btrfs /dev/vda3 rw\n";
    try testing.expectEqualStrings("/@", (try liveBtrfsRoot(arena, .{ .mountinfo = plain, .cmdline = "" })).?);
}

test "printDrops names a record without an entry as a leftover" {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try printDrops(&w, &.{
        .{ .num = 2, .reason = .snapshot_deleted },
        .{ .num = 3, .reason = .snapshot_deleted, .had_entry = false },
    });
    try testing.expectEqualStrings(
        "limen: dropped the entry of snapshot 2: snapshot deleted\n" ++
            "limen: removed the leftover record of snapshot 3: snapshot deleted\n",
        w.buffered(),
    );
}

test "a copy that fails after space was freed says limine.conf lacks the new entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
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
        .conf_text = test_support.stale_conf,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .discovery = .{ .kernels = &.{}, .skipped = &.{} },
        .efi = &.{},
    };
    // The source's digest is not this one, so the copy fails after the interim limine.conf was written.
    const plan: plan_mod.Plan = .{
        .efi_updates = &.{},
        .current_conf = test_support.stale_conf,
        .new_conf = test_support.synced_conf,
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
    try testing.expectEqualStrings("interim\n", try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
}

test "a deletion that fails before the copies says limine.conf lacks the new entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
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
        .conf_text = test_support.stale_conf,
        .macro_name = "CMDLINE",
        .title = "Linux",
        .discovery = .{ .kernels = &.{}, .skipped = &.{} },
        .efi = &.{},
    };
    // records/3 is a directory with an entry, so deleting it fails in the first phase, after the interim text.
    const plan: plan_mod.Plan = .{
        .efi_updates = &.{},
        .current_conf = test_support.stale_conf,
        .new_conf = test_support.synced_conf,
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
    try testing.expectEqualStrings("interim\n", try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
}

test "a failed directory sync is worded as a sync, not a deletion" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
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
    const conf: state.Conf = .{ .dir = tmp.dir, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf", .esp_path = "EFI/limine/limine.conf" };
    const failure: execute_mod.Failure = .{
        .path = "/boot/limen/store",
        .err = error.ReadOnlyFileSystem,
        .conf_replaced = true,
        .efi_written = 0,
        .deleting = true,
        .syncing = true,
        .interim = true,
        .restored = 0,
        .kept = 0,
        .keeping = false,
        .renamed = false,
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(Exit.failure, failWrite(&ctx, &outcome, conf, failure, .{ .withheld = "the new entries", .failure_suffix = ", run limen sync again" }));
    try testing.expectEqualStrings(
        "limen: could not sync /boot/limen/store: read-only file system, /boot/EFI/limine/limine.conf was updated without the new entries, run limen sync again\n",
        err.written(),
    );
}

fn expectRenamedFailure(path: []const u8, interim: bool, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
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
    const conf: state.Conf = .{ .dir = tmp.dir, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf", .esp_path = "EFI/limine/limine.conf" };
    const failure: execute_mod.Failure = .{
        .path = path,
        .err = error.InputOutput,
        .conf_replaced = false,
        .efi_written = 0,
        .deleting = false,
        .syncing = false,
        .interim = interim,
        .restored = 0,
        .kept = 0,
        .keeping = false,
        .renamed = true,
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(Exit.failure, failWrite(&ctx, &outcome, conf, failure, .{ .withheld = "the new entries", .failure_suffix = ", run limen sync again" }));
    try testing.expectEqualStrings(expected, err.written());
}

test "a sync after a rename is worded as a sync of a written file" {
    try expectRenamedFailure(
        "/boot/EFI/limine/BOOTX64.EFI",
        false,
        "limen: could not sync /boot/EFI/limine/BOOTX64.EFI after writing it: input/output error, /boot/EFI/limine/limine.conf is unchanged, run limen sync again\n",
    );
    try expectRenamedFailure(
        "/boot/limen/records/4",
        true,
        "limen: could not sync /boot/limen/records/4 after writing it: input/output error, /boot/EFI/limine/limine.conf was updated without the new entries, run limen sync again\n",
    );
}

test "an unreadable vmlinuz header is a warning without the modules directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const input: plan_mod.SyncInput = .{
        .conf_text = "",
        .macro_name = "CMDLINE",
        .title = "Linux",
        .discovery = .{ .kernels = &.{}, .skipped = &.{}, .unreadable = &.{.{ .name = "vmlinuz-linux", .size = 1 }} },
        .efi = &.{},
    };
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "/mnt",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    const target: state.Target = .{ .root = tmp.dir, .root_display = "/mnt", .esp = tmp.dir, .esp_display = "/mnt/boot", .conf = null };
    printInputWarnings(&ctx, target, input, &.{});
    try testing.expectEqualStrings("limen: warning: skipped /mnt/boot/vmlinuz-linux: cannot read its kernel version\n", err.written());
}

test "the skipped warning names the modules directory under --root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const input: plan_mod.SyncInput = .{
        .conf_text = "",
        .macro_name = "CMDLINE",
        .title = "Linux",
        .discovery = .{
            .kernels = &.{},
            .skipped = &.{.{ .version = "6.1.0", .vmlinuz = .{ .name = "vmlinuz-6.1.0", .size = 1 }, .initramfs = null }},
        },
        .efi = &.{},
    };
    const cases = [_]struct { root_display: []const u8, esp_display: []const u8, expected: []const u8 }{
        .{
            .root_display = "/mnt",
            .esp_display = "/mnt/boot",
            .expected = "limen: warning: skipped /mnt/boot/vmlinuz-6.1.0: no modules for 6.1.0 in /mnt/usr/lib/modules\n",
        },
        .{
            .root_display = "",
            .esp_display = "/boot",
            .expected = "limen: warning: skipped /boot/vmlinuz-6.1.0: no modules for 6.1.0\n",
        },
    };
    for (cases) |case| {
        var out: Io.Writer.Allocating = .init(arena);
        var err: Io.Writer.Allocating = .init(arena);
        const ctx: Context = .{
            .io = testing.io,
            .arena = arena,
            .root = tmp.dir,
            .root_display = case.root_display,
            .config = .{},
            .dry_run = false,
            .verbose = false,
            .out = &out.writer,
            .err = &err.writer,
        };
        const target: state.Target = .{
            .root = tmp.dir,
            .root_display = case.root_display,
            .esp = tmp.dir,
            .esp_display = case.esp_display,
            .conf = null,
        };
        printInputWarnings(&ctx, target, input, &.{});
        try testing.expectEqualStrings(case.expected, err.written());
    }
}

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const btrfs = @import("btrfs.zig");
const cli = @import("cli.zig");
const cmdline = @import("cmdline.zig");
const commands = @import("commands.zig");
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const Outcome = context.Outcome;
const esp_files = @import("esp.zig");
const execute = @import("execute.zig");
const join = @import("join.zig");
const layout = @import("layout.zig");
const limine_conf = @import("limine_conf.zig");
const list_mod = @import("list.zig");
const mountinfo = @import("mountinfo.zig");
const plan_mod = @import("plan.zig");
const report = @import("report.zig");
const restore = @import("restore.zig");
const restore_command = @import("restore_command.zig");
const rollback_mod = @import("rollback.zig");
const rollback_marker = @import("rollback_marker.zig");
const snapshots = @import("snapshots.zig");
const state = @import("state.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");
const reason = @import("reason.zig").reason;

pub fn dispatch(ctx: *const Context, options: cli.Options) Exit {
    if (options.finish) return finish(ctx);
    if (options.undo) return undo(ctx);
    return rollback(ctx, if (options.numbers.len > 0) options.numbers[0] else null);
}

pub fn rollback(ctx: *const Context, num: ?u32) Exit {
    const job: RollbackJob = .{
        .num = num orelse switch (bootedSnapshot(ctx)) {
            .num => |booted| booted,
            // runLocked refuses the replaced root before the job runs, so the number is never read.
            .replaced_root => 0,
            .exit => |exit| return exit,
        },
    };
    return commands.runLocked(ctx, .interactive, "rollback", .not_replaced, job);
}

const BootedSnapshot = union(enum) { num: u32, replaced_root, exit: Exit };

fn bootedSnapshot(ctx: *const Context) BootedSnapshot {
    const env = commands.snapshotEnvironment(ctx) catch {
        ctx.err.writeAll("limen: " ++ report.read_out_of_memory ++ ", nothing was changed\n") catch {};
        return .{ .exit = .failure };
    };
    const message = switch (env.booted) {
        .snapshot => |booted| if (booted) |n|
            return .{ .num = n }
        else
            "booted into a snapshot whose number limen cannot tell, name it: limen rollback <N>",
        .normal => "not booted into a snapshot, name one: limen rollback <N>",
        .replaced_root => return .replaced_root,
    };
    ctx.err.print("limen: {s}\n", .{message}) catch {};
    return .{ .exit = .usage };
}

/// What the checks settled, for the dry run to print and the run to carry out.
const Checked = struct {
    num: u32,
    boot: rollback_mod.Boot,
    names: rollback_mod.Names,
    snapshot_path: []const u8,
    planned: restore.Restore,
    preface: report.Preface,
};

const RollbackJob = struct {
    num: u32,

    pub fn run(self: RollbackJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        const subvol_prefix = supportPrefix(ctx, env, outcome) orelse return .failure;

        // Rolling back is the deliberate act, so it replaces a kernel file that differs from the snapshot's, as --force does.
        const planned = restore_command.readAndPlanRestore(ctx, target, conf, env, self.num, true, .replaced, outcome) orelse return .failure;

        const root_names = rootNames(ctx, conf, planned.macro_value, outcome) orelse return .failure;
        const boot = bootOf(ctx, env) catch return report.failOutOfMemory(ctx, outcome);
        if (rollback_mod.rollbackBootProblem(root_names, subvol_prefix, boot)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});

        const snapshot_path = rollback_mod.snapshotPath(ctx.arena, subvol_prefix, self.num) catch return report.failOutOfMemory(ctx, outcome);
        const top_level = TopLevel.open(ctx, &.{ root_names.root, root_names.old, snapshot_path }, &.{root_names.root}, outcome) orelse
            return .failure;
        defer top_level.close();
        if (rollback_mod.rollbackTopProblem(root_names, snapshot_path, top_level.top)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});
        const nested = rollback_mod.nestedIn(ctx.arena, top_level.top, root_names.root) catch return report.failOutOfMemory(ctx, outcome);
        for (nested) |path| {
            ctx.err.print("limen: warning: {s} is a subvolume, which snapshot {d} does not contain, it stays in {s}\n", .{
                path,
                self.num,
                root_names.old,
            }) catch {};
        }

        var checked: Checked = .{
            .num = self.num,
            .boot = boot,
            .names = root_names,
            .snapshot_path = snapshot_path,
            .planned = planned,
            .preface = rollbackPreface(ctx.arena, target, self.num, root_names, snapshot_path, planned) catch
                return report.failOutOfMemory(ctx, outcome),
        };
        report.explain(ctx, target, conf, planned.sync_input, .{ .vmlinuz = 0, .initramfs = 0 }, planned.plan);
        if (ctx.dry_run) {
            report.printPlanned(ctx, target, conf, planned.sync_input, planned.plan, checked.preface);
            return .ok;
        }
        const question: Question = .{
            .text = std.fmt.allocPrint(ctx.arena, "roll back to snapshot {d}?", .{self.num}) catch return report.failOutOfMemory(ctx, outcome),
            .action = "roll back",
        };
        if (ask(ctx, target, planned.sync_input, planned.plan, &checked.preface, question, outcome)) |exit| return exit;
        return carryOut(ctx, target, conf, top_level, checked, outcome);
    }
};

const Question = struct { text: []const u8, action: []const u8 };

/// Asks before a run changes anything. Null means go on, otherwise the exit to end the run with. Once the question
/// has shown the plan, `preface` says so, so that the lines after the run do not repeat it.
fn ask(
    ctx: *const Context,
    target: state.Target,
    input: plan_mod.SyncInput,
    plan: plan_mod.Plan,
    preface: *report.Preface,
    question: Question,
    outcome: *Outcome,
) ?Exit {
    const terminal = switch (ctx.confirm) {
        .yes => return null,
        .no_terminal => {
            _ = outcome.fail(ctx, "stdin is not a terminal, add --yes to {s} without asking, nothing was changed", .{question.action});
            return .usage;
        },
        .ask => |reader| reader,
    };
    report.printPlannedActions(ctx, target, input, plan, preface.*);
    preface.shown = true;
    ctx.err.print("limen: {s} [y/N] ", .{question.text}) catch {};
    // stdout and stderr are buffered, and the question must be on the screen while limen waits for the answer.
    ctx.out.flush() catch {};
    ctx.err.flush() catch {};
    if (terminal.takeDelimiterInclusive('\n')) |answer| {
        if (rollback_mod.isYes(answer)) return null;
    } else |err| switch (err) {
        // The terminal echoes the newline of an answer, but not the end of input.
        error.EndOfStream => ctx.err.writeByte('\n') catch {},
        // Canonical mode has queued the whole line, so this cannot block. Left unread, the rest of it would run in the shell.
        error.StreamTooLong => _ = terminal.discardDelimiterInclusive('\n') catch {},
        error.ReadFailed => {},
    }
    return outcome.fail(ctx, "not confirmed, nothing was changed", .{});
}

/// `top_level` is a `TopLevel`, or a test's stand-in whose steps fail as it scripts them.
fn carryOut(ctx: *const Context, target: state.Target, conf: state.Conf, top_level: anytype, checked: Checked, outcome: *Outcome) Exit {
    const io = ctx.io;
    const names = checked.names;
    const planned = checked.planned;

    var prepared = report.prepareBinaries(ctx, target, conf, planned.plan, outcome) orelse return .failure;
    defer prepared.discard(io);
    var store_dir = target.esp.openDir(io, store.store_dir, .{}) catch |err| {
        const path = state.espDisplayPath(ctx.arena, target, store.store_dir) catch store.store_dir;
        return report.failRead(ctx, outcome, err, .{ .path = path, .err = err });
    };
    defer store_dir.close(io);
    var failure: execute.Failure = undefined;
    const staged = execute.stageRestores(io, ctx.arena, target, store_dir, planned.copies, &failure) catch
        return outcome.fail(ctx, "could not restore {s}: {s}, nothing was changed", .{ failure.path, reason(failure.err) });
    defer for (staged) |*file| file.discard(io);

    // The copy is made under the old root's new name and then exchanged, so the root's name always holds a subvolume.
    top_level.snapshot(io, checked.snapshot_path, names.old) catch |err|
        return outcome.fail(ctx, "could not copy {s} to {s}: {s}, nothing was changed", .{ checked.snapshot_path, names.old, reason(err) });
    top_level.exchange(io, names) catch |err| return failExchange(ctx, top_level, names, err, outcome);

    var swapped: Swapped(@TypeOf(top_level)) = .{ .ctx = ctx, .target = target, .conf = conf, .top_level = top_level, .checked = checked, .outcome = outcome };
    syncConfirmed(top_level) catch |err| return swapped.failUnsynced(err);
    // The marker is the one record of the files the run moves, so it is on the device before the first of them moves.
    if (planned.marker) |marker| execute.writeMarker(io, ctx.arena, target, store_dir, marker, &failure) catch {
        const what = report.writeFailure(failure);
        if (!failure.renamed) return swapped.fail(&.{}, "could not {f}: {s}", .{ what, reason(failure.err) });
        return swapped.stand(&.{}, &.{}, "could not {f}: {s}", .{ what, reason(failure.err) });
    } else {
        // Check 5 refuses while a rollback is in progress, so a marker found now is left over and lists files that
        // no rollback can put back. A run that keeps files replaces it, and this one has nothing to replace it with.
        execute.deleteMarker(io, ctx.arena, target, &failure) catch {
            const action = if (failure.syncing) "sync" else "delete";
            return swapped.fail(&.{}, "could not {s} {s}: {s}", .{ action, failure.path, reason(failure.err) });
        };
    }
    execute.keepReplaced(io, ctx.arena, target, store_dir, planned.keeps, &failure) catch {
        const what: report.FileFailure = .{ .path = failure.path, .verb = .keep, .renamed = failure.renamed };
        return swapped.stand(planned.keeps[0..failure.kept], &.{}, "could not {f} in the store: {s}", .{ what, reason(failure.err) });
    };
    execute.publishRestores(io, ctx.arena, target, planned.copies, staged, &failure) catch {
        const what: report.FileFailure = .{ .path = failure.path, .verb = .restore, .renamed = failure.renamed };
        const restored = planned.copies[0..failure.restoredBefore()];
        if (planned.keeps.len > 0) return swapped.stand(planned.keeps, restored, "could not {f}: {s}", .{ what, reason(failure.err) });
        return swapped.fail(restored, "could not {f}: {s}", .{ what, reason(failure.err) });
    };
    execute.execute(io, ctx.arena, target, conf, planned.plan, &prepared, &failure) catch {
        if (!failure.conf_replaced) {
            swapped.binaries_published = failure.binaries_published;
            swapped.binaries_ahead = failure.binaries_ahead;
            const what = report.writeFailure(failure);
            if (planned.keeps.len > 0) return swapped.stand(planned.keeps, planned.copies, "could not {f}: {s}", .{ what, reason(failure.err) });
            return swapped.fail(planned.copies, "could not {f}: {s}", .{ what, reason(failure.err) });
        }
        // The new limine.conf boots the kernels for the snapshot's modules, which the old root may lack, so once it is
        // in place the swap stands, and so do the next steps.
        _ = report.printDone(ctx, target, conf, planned.sync_input, planned.plan, checked.preface, outcome);
        printRollbackSteps(ctx, checked);
        return failDone(ctx, outcome, "snapshot {d} is the root now, but could not sync {s} after replacing it: {s}", .{
            checked.num,
            conf.display,
            reason(failure.err),
        });
    };

    const exit = report.printDone(ctx, target, conf, planned.sync_input, planned.plan, checked.preface, outcome);
    printRollbackSteps(ctx, checked);
    return exit;
}

/// The title of the entries limen rendered, as Limine shows it.
fn entryTitle(ctx: *const Context, sync_input: plan_mod.SyncInput) []const u8 {
    return limine_conf.sanitizeLine(ctx.arena, sync_input.title) catch sync_input.title;
}

/// The lines after a rollback that say what to do next.
fn printRollbackSteps(ctx: *const Context, checked: Checked) void {
    const title = entryTitle(ctx, checked.planned.sync_input);
    switch (checked.boot) {
        .snapshot => ctx.out.print("limen: reboot into the {s} entry now\n", .{title}) catch {},
        .normal, .replaced => ctx.out.print("limen: reboot into the {s} entry now, changes made before the reboot stay in {s}\n", .{
            title,
            checked.names.old,
        }) catch {},
    }
    ctx.out.print("limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete {s}, or 'limen rollback --undo' to put it back\n", .{
        checked.names.old,
    }) catch {};
}

/// Fails a run whose changes stand, after `report.printDone` reported them, so that the log names them after the
/// failure.
fn failDone(ctx: *const Context, outcome: *Outcome, comptime fmt: []const u8, args: anytype) Exit {
    const done = outcome.text;
    _ = outcome.fail(ctx, fmt, args);
    outcome.text = std.fmt.allocPrint(ctx.arena, "{s} ({s})", .{ outcome.text, done }) catch outcome.text;
    return .failure;
}

const copy_kept_fmt = "could not delete the copy {s}: {s}";
const delete_copy_text = ", run 'limen rollback --finish' to delete it";

fn failExchange(ctx: *const Context, top_level: anytype, names: rollback_mod.Names, err: anyerror, outcome: *Outcome) Exit {
    top_level.destroy(ctx.io, names.old) catch |destroy_err| return outcome.fail(
        ctx,
        "could not exchange {s} and {s}: {s}, and " ++ copy_kept_fmt ++ delete_copy_text,
        .{ names.root, names.old, reason(err), names.old, reason(destroy_err) },
    );
    return outcome.fail(ctx, "could not exchange {s} and {s}: {s}, nothing was changed", .{ names.root, names.old, reason(err) });
}

const PutBack = union(enum) { done, copy_kept: anyerror, failed: anyerror };

/// Exchanges the names back, so that the root's name holds the old root again, and deletes the copy. `top_level` is a
/// `TopLevel`, or a test's stand-in whose steps fail as it scripts them.
fn putBack(io: Io, top_level: anytype, names: rollback_mod.Names) PutBack {
    exchangeBack(io, top_level, names) catch |err| return .{ .failed = err };
    top_level.destroy(io, names.old) catch |err| return .{ .copy_kept = err };
    return .done;
}

/// Exchanges the names back and syncs the file system.
fn exchangeBack(io: Io, top_level: anytype, names: rollback_mod.Names) !void {
    try top_level.exchange(io, names);
    try syncConfirmed(top_level);
}

/// Syncs the file system, and once more after a failure. syncfs also reports a writeback error of any file on the file
/// system, once per open file, while an aborted transaction refuses every commit. So a second sync that succeeds means
/// the file system holds what came before it.
fn syncConfirmed(top_level: anytype) !void {
    top_level.syncFileSystem() catch {
        try top_level.syncFileSystem();
    };
}

/// Whether a sync confirmed the exchange before the run failed.
const Exchange = enum { synced, unsynced };

/// A run between the exchange and the rename of the new limine.conf.
fn Swapped(comptime TopLevelType: type) type {
    return struct {
        ctx: *const Context,
        target: state.Target,
        conf: state.Conf,
        top_level: TopLevelType,
        checked: Checked,
        outcome: *Outcome,
        /// How many of the plan's Limine binaries the run renamed into place.
        binaries_published: usize = 0,
        /// A Limine binary enrolled for the new limine.conf landed before the run failed, which stops Limine at the next
        /// boot, so the next step runs before the reboot.
        binaries_ahead: bool = false,

        /// Puts the old root back and fails the run with the cause and where everything is. `restored` are the copies
        /// already in the ESP root.
        fn fail(self: @This(), restored: []const restore.Copy, comptime cause_fmt: []const u8, cause_args: anytype) Exit {
            return self.failAfter(.synced, restored, cause_fmt, cause_args);
        }

        /// Puts the old root back after the sync of the exchange failed, and fails the run.
        fn failUnsynced(self: @This(), err: anyerror) Exit {
            return self.failAfter(.unsynced, &.{}, "could not sync the btrfs file system: {s}", .{reason(err)});
        }

        /// Fails the run while keeping the exchange, once the marker names the files it keeps: a file moved into the
        /// store is found again only through the marker, which `rollback --undo` reads and `restore-kernels` keeps
        /// to. Prints what the run did, which `kept` and `restored` say.
        fn stand(self: @This(), kept: []const restore.Kept, restored: []const restore.Copy, comptime cause_fmt: []const u8, cause_args: anytype) Exit {
            const ctx = self.ctx;
            const num = self.checked.num;
            const done = rollbackDone(ctx.arena, self.target, num, self.checked.names, kept, restored) catch
                return report.failOutOfMemory(ctx, self.outcome);
            ctx.out.writeAll(done.text) catch {};
            report.printPublishedBinaries(ctx, self.target, self.checked.planned.plan, self.binaries_published);
            self.outcome.text = done.log;
            const message = standing(ctx.arena, num, self.conf.display, self.binaries_ahead, cause_fmt, cause_args) catch "out of memory";
            return failDone(ctx, self.outcome, "{s}", .{message});
        }

        fn failAfter(
            self: @This(),
            exchange: Exchange,
            restored: []const restore.Copy,
            comptime cause_fmt: []const u8,
            cause_args: anytype,
        ) Exit {
            report.printPublishedBinaries(self.ctx, self.target, self.checked.planned.plan, self.binaries_published);
            const names = self.checked.names;
            const put_back = putBack(self.ctx.io, self.top_level, names);
            const arena = self.ctx.arena;
            const message = message: {
                const cause = std.fmt.allocPrint(arena, cause_fmt, cause_args) catch break :message "out of memory";
                const files = restore_command.joinCopies(arena, self.target, restored) catch break :message "out of memory";
                const after: AfterExchange = .{ .exchange = exchange, .put_back = put_back, .binaries_ahead = self.binaries_ahead };
                break :message afterExchangeFailure(arena, cause, files, self.conf.display, names, self.checked.num, after) catch
                    "out of memory";
            };
            return self.outcome.fail(self.ctx, "{s}", .{message});
        }
    };
}

/// Why a run that keeps the exchange failed, and the two ways on from there.
fn standing(arena: Allocator, num: u32, conf_display: []const u8, binaries_ahead: bool, comptime cause_fmt: []const u8, cause_args: anytype) Io.Writer.Error![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.print("snapshot {d} is the root now, but ", .{num});
    try w.print(cause_fmt, cause_args);
    try w.print(", {s} is unchanged", .{conf_display});
    try writeNextStep(w, num, binaries_ahead, "limen restore-kernels --force {d}", .{num});
    try w.writeAll(" to finish the rollback, or 'limen rollback --undo' to take it back");
    return text.written();
}

/// The step a failed rollback leaves to a command, in snapshot `num`'s boot, or any snapshot's when null, or before the
/// reboot when Limine would stop at it.
fn writeNextStep(w: *Io.Writer, num: ?u32, binaries_ahead: bool, comptime command_fmt: []const u8, command_args: anytype) Io.Writer.Error!void {
    if (binaries_ahead) return writeBeforeReboot(w, "'" ++ command_fmt ++ "'", command_args);
    if (num) |snapshot_num| try w.print(", boot snapshot {d}'s entry", .{snapshot_num}) else try w.writeAll(", boot a snapshot entry");
    try w.print(" and run '" ++ command_fmt ++ "'", command_args);
}

/// The end of a message after an exchange that no sync confirmed and that could not be taken back. An undo exchanges
/// the names and renders the kernels for the root that ends up as P, or refuses when the ESP root has no kernel for it,
/// so it is right whichever way the file system went.
fn writeEitherWay(
    w: *Io.Writer,
    comptime roots_fmt: []const u8,
    roots_args: anytype,
    root: []const u8,
    num: ?u32,
    binaries_ahead: bool,
) Io.Writer.Error!void {
    try w.print(", the file system may not have kept the exchange, so " ++ roots_fmt ++ " after the reboot", roots_args);
    try writeNextStep(w, num, binaries_ahead, "limen rollback --undo", .{});
    try w.print(", which renders the kernels for whichever root is {s} then", .{root});
}

fn writeBeforeReboot(w: *Io.Writer, comptime command_fmt: []const u8, command_args: anytype) Io.Writer.Error!void {
    try w.print(", and " ++ report.binaries_ahead_text ++ ", run " ++ command_fmt ++ " before rebooting", command_args);
}

/// How a failed run left the roots and the Limine binaries after the exchange.
const AfterExchange = struct { exchange: Exchange, put_back: PutBack, binaries_ahead: bool = false };

fn afterExchangeFailure(
    arena: Allocator,
    cause: []const u8,
    restored: []const u8,
    conf_display: []const u8,
    names: rollback_mod.Names,
    num: u32,
    after: AfterExchange,
) Allocator.Error![]const u8 {
    const already = try restore_command.restoredAlready(arena, restored);
    var text: Io.Writer.Allocating = .init(arena);
    writeAfterExchangeFailure(&text.writer, cause, already, conf_display, names, num, after) catch return error.OutOfMemory;
    return text.written();
}

fn writeAfterExchangeFailure(
    w: *Io.Writer,
    cause: []const u8,
    restored_already: []const u8,
    conf_display: []const u8,
    names: rollback_mod.Names,
    num: u32,
    after: AfterExchange,
) Io.Writer.Error!void {
    try w.writeAll(cause);
    try w.writeAll(restored_already);
    const kept_copy: ?anyerror = switch (after.put_back) {
        .done => null,
        .copy_kept => |err| err,
        .failed => |err| switch (after.exchange) {
            .synced => {
                try w.print(", and could not put the old root back: {s}, {s} is a copy of snapshot {d} and {s} is the old root", .{
                    reason(err),
                    names.root,
                    num,
                    names.old,
                });
                return writeNextStep(w, num, after.binaries_ahead, "limen restore-kernels --force {d}", .{num});
            },
            .unsynced => {
                try w.print(", and could not put the old root back: {s}", .{reason(err)});
                return writeEitherWay(w, "{s} is the old root or the copy of snapshot {d}", .{ names.root, num }, names.root, num, after.binaries_ahead);
            },
        },
    };
    try w.print(", {s} is unchanged and {s} is the old root again", .{ conf_display, names.root });
    if (kept_copy) |err| {
        try w.print(", but " ++ copy_kept_fmt, .{ names.old, reason(err) });
        if (!after.binaries_ahead) return w.writeAll(delete_copy_text);
        // A rollback refuses while the copy exists and a finish runs in a normal boot only, while an undo runs in
        // every boot. With no file kept, exchanging the names leaves a whole rollback.
        try writeBeforeReboot(w, "'limen rollback --undo'", .{});
        return w.print(", which makes the copy of snapshot {d} the root and so finishes the rollback", .{num});
    }
    if (after.binaries_ahead) try writeBeforeReboot(w, "'limen rollback {d}' again", .{num});
}

fn rollbackPreface(
    arena: Allocator,
    target: state.Target,
    num: u32,
    root_names: rollback_mod.Names,
    snapshot_path: []const u8,
    planned: restore.Restore,
) Allocator.Error!report.Preface {
    const already = try restore_command.alreadyMatching(arena, target, num, planned.matching);
    const copy = try std.fmt.allocPrint(arena, "limen: would replace {s} with a writable copy of {s} and keep the old root as {s}\n", .{ root_names.root, snapshot_path, root_names.old });
    const done = try rollbackDone(arena, target, num, root_names, planned.keeps, planned.copies);
    const copies = planned.copies;
    if (copies.len == 0) return .{
        .planned = try std.mem.concat(arena, u8, &.{ copy, already }),
        .done = done.text,
        .repeated = already,
        .log = done.log,
    };

    var absent: std.ArrayList(restore.Copy) = .empty;
    var differing: std.ArrayList(restore.Copy) = .empty;
    for (copies) |file| try (if (file.replaced != null) &differing else &absent).append(arena, file);
    const restore_line = if (absent.items.len == 0) "" else try std.fmt.allocPrint(arena, "limen: would restore {s} from snapshot {d}\n", .{
        try restore_command.joinCopies(arena, target, absent.items),
        num,
    });
    const replace_line = if (differing.items.len == 0) "" else try std.fmt.allocPrint(arena, "limen: would replace {s} with snapshot {d}'s copy\n", .{
        try restore_command.joinCopies(arena, target, differing.items),
        num,
    });

    const keep_line = try restore_command.keptLine(arena, target, "would keep", planned.keeps);
    return .{
        .planned = try std.mem.concat(arena, u8, &.{ copy, keep_line, restore_line, replace_line, already }),
        .done = done.text,
        .repeated = already,
        .log = done.log,
    };
}

/// The lines and the log text of a rollback that exchanged the names, then kept `kept` and restored `restored`.
const Done = struct { text: []const u8, log: []const u8 };

fn rollbackDone(
    arena: Allocator,
    target: state.Target,
    num: u32,
    root_names: rollback_mod.Names,
    kept: []const restore.Kept,
    restored: []const restore.Copy,
) Allocator.Error!Done {
    const swapped = try std.fmt.allocPrint(arena, "limen: snapshot {d} is the root now, the old root is {s}\n", .{ num, root_names.old });
    const kept_line = try restore_command.keptLine(arena, target, "kept", kept);
    var restored_line: []const u8 = "";
    var restored_log: []const u8 = "";
    if (restored.len > 0) {
        restored_line = try std.fmt.allocPrint(arena, "limen: restored {s} from snapshot {d}\n", .{ try restore_command.joinCopies(arena, target, restored), num });
        const names = try arena.alloc([]const u8, restored.len);
        for (restored, names) |file, *name| name.* = file.name;
        restored_log = try std.fmt.allocPrint(arena, ", restored {s}", .{try std.mem.join(arena, " and ", names)});
    }
    return .{
        .text = try std.mem.concat(arena, u8, &.{ swapped, kept_line, restored_line }),
        .log = try std.fmt.allocPrint(arena, "rolled back to {d}, the old root is {s}{s}{s}", .{
            num,
            root_names.old,
            restored_log,
            try restore_command.keptLog(arena, kept.len),
        }),
    };
}

pub fn finish(ctx: *const Context) Exit {
    return commands.runLocked(ctx, .interactive, "rollback --finish", .normal_only, FinishJob{});
}

const FinishJob = struct {
    pub fn run(_: FinishJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        if (supportPrefix(ctx, env, outcome) == null) return .failure;
        const root_names = (readConfRoot(ctx, target, conf, env, outcome) orelse return .failure).names;
        // A boot of the old root by hand, to recover a file from it, must never delete the root it runs from.
        const running = runningRoot(ctx) catch return report.failOutOfMemory(ctx, outcome);
        if (rollback_mod.finishRootProblem(root_names, running)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});

        const top_level = TopLevel.open(ctx, &.{root_names.old}, &.{root_names.old}, outcome) orelse return .failure;
        defer top_level.close();
        const finish_top = rollback_mod.finishTop(ctx.arena, root_names, top_level.top) catch return report.failOutOfMemory(ctx, outcome);
        const delete_old = switch (finish_top) {
            .delete_old => |delete| delete,
            .problem => |problem| return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)}),
        };

        var sync_preface: report.Preface = .{};
        const planned = switch (commands.readAndPlan(ctx, target, conf, env, .interactive, .{ .delete_skipped = true, .drop_marker = true }, &sync_preface, outcome)) {
            .planned => |planned| planned,
            .exit => |exit| return exit,
        };
        var checked: FinishChecked = .{
            .names = root_names,
            .delete_old = delete_old,
            .planned = planned,
            .prefaces = finishPrefaces(ctx.arena, target, root_names, planned.deleted_kernels, delete_old) catch
                return report.failOutOfMemory(ctx, outcome),
        };
        report.explain(ctx, target, conf, planned.input, planned.largest, planned.plan);
        if (ctx.dry_run) {
            report.printPlanned(ctx, target, conf, planned.input, planned.plan, checked.prefaces.preface);
            return .ok;
        }
        if (delete_old or planned.deleted_kernels.len > 0) {
            const question: Question = .{ .text = "finish the rollback?", .action = "finish" };
            if (ask(ctx, target, planned.input, planned.plan, &checked.prefaces.preface, question, outcome)) |exit| return exit;
            checked.prefaces.old_root_kept.shown = checked.prefaces.preface.shown;
        }
        return carryOutFinish(ctx, target, conf, top_level, checked, outcome);
    }
};

/// What the checks and the plan of a finish settled, for the run to carry out.
const FinishChecked = struct {
    names: rollback_mod.Names,
    delete_old: bool,
    planned: commands.Planned,
    prefaces: FinishPrefaces,
};

/// `top_level` is a `TopLevel`, or a test's stand-in whose deletion fails as it scripts.
fn carryOutFinish(ctx: *const Context, target: state.Target, conf: state.Conf, top_level: anytype, checked: FinishChecked, outcome: *Outcome) Exit {
    const planned = checked.planned;
    const prefaces = checked.prefaces;
    var prepared = report.prepareBinaries(ctx, target, conf, planned.plan, outcome) orelse return .failure;
    defer prepared.discard(ctx.io);
    // The old root goes last, so that a failure on the ESP leaves it in place for the next run to delete.
    var failure: execute.Failure = undefined;
    execute.execute(ctx.io, ctx.arena, target, conf, planned.plan, &prepared, &failure) catch
        return report.failExecution(ctx, target, conf, planned.input, planned.plan, failure, prefaces.preface, outcome);
    if (checked.delete_old) top_level.destroy(ctx.io, checked.names.old) catch |err| {
        _ = report.printDone(ctx, target, conf, planned.input, planned.plan, prefaces.old_root_kept, outcome);
        return failDone(ctx, outcome, "could not delete the old root {s}: {s}, run 'limen rollback --finish' again to delete it", .{
            checked.names.old,
            reason(err),
        });
    };
    return report.printDone(ctx, target, conf, planned.input, planned.plan, prefaces.preface, outcome);
}

/// The preface of a finish, and the one of a run that changed the ESP but could not delete the old root.
const FinishPrefaces = struct { preface: report.Preface, old_root_kept: report.Preface };

fn finishPrefaces(
    arena: Allocator,
    target: state.Target,
    root_names: rollback_mod.Names,
    deleted_kernels: []const layout.Kernel,
    delete_old: bool,
) Allocator.Error!FinishPrefaces {
    var planned: std.ArrayList(u8) = .empty;
    var done: std.ArrayList(u8) = .empty;
    var deleted: std.ArrayList([]const u8) = .empty;
    for (deleted_kernels) |kernel| {
        const names = try rollback_mod.skippedFiles(arena, &.{kernel});
        const files = try restore_command.joinFiles(arena, target, names);
        try planned.print(arena, "limen: would delete {s} (no modules for {s})\n", .{ files, kernel.version });
        try done.print(arena, "limen: deleted {s} (no modules for {s})\n", .{ files, kernel.version });
        try deleted.appendSlice(arena, names);
    }
    const old_root_kept: report.Preface = .{ .done = try arena.dupe(u8, done.items), .log = try deletedLog(arena, deleted.items) };
    if (delete_old) {
        try planned.print(arena, "limen: would delete the old root {s}\n", .{root_names.old});
        try done.print(arena, "limen: deleted the old root {s}\n", .{root_names.old});
        try deleted.append(arena, try std.fmt.allocPrint(arena, "the old root {s}", .{root_names.old}));
    }
    const again = "'limen rollback --finish'";
    if (deleted.items.len == 0) {
        const nothing = "limen: nothing to finish\n";
        return .{ .preface = .{ .planned = nothing, .done = nothing, .log = "nothing to finish", .again = again }, .old_root_kept = old_root_kept };
    }
    return .{
        .preface = .{ .planned = planned.items, .done = done.items, .log = try deletedLog(arena, deleted.items), .again = again },
        .old_root_kept = old_root_kept,
    };
}

fn deletedLog(arena: Allocator, deleted: []const []const u8) Allocator.Error![]const u8 {
    if (deleted.len == 0) return "";
    var log: Io.Writer.Allocating = .init(arena);
    log.writer.writeAll("deleted ") catch return error.OutOfMemory;
    join.write(&log.writer, deleted, "{s}") catch return error.OutOfMemory;
    return log.written();
}

pub fn undo(ctx: *const Context) Exit {
    return commands.runLocked(ctx, .interactive, "rollback --undo", .any, UndoJob{});
}

const UndoJob = struct {
    pub fn run(_: UndoJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        const subvol_prefix = supportPrefix(ctx, env, outcome) orelse return .failure;
        const conf_root = readConfRoot(ctx, target, conf, env, outcome) orelse return .failure;
        const root_names = conf_root.names;
        const boot = bootOf(ctx, env) catch return report.failOutOfMemory(ctx, outcome);
        if (rollback_mod.undoBootProblem(root_names, subvol_prefix, boot)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});

        const top_level = TopLevel.open(ctx, &.{ root_names.root, root_names.old }, &.{}, outcome) orelse return .failure;
        defer top_level.close();
        if (rollback_mod.undoTopProblem(root_names, top_level.top)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});
        const put_back = readPutBack(ctx, target, outcome) orelse return .failure;
        const kernels = planKernelsOf(ctx, target, conf, conf_root.text, top_level, root_names.old, put_back.copies, outcome) orelse
            return .failure;

        const checked: UndoChecked = .{
            .boot = boot,
            .names = root_names,
            .put_back = put_back.copies,
            .marker = put_back.marker,
            .kernels = kernels,
            .preface = undoPreface(ctx.arena, target, root_names, put_back.copies) catch return report.failOutOfMemory(ctx, outcome),
        };
        report.explain(ctx, target, conf, kernels.sync_input, .{ .vmlinuz = 0, .initramfs = 0 }, kernels.plan);
        if (ctx.dry_run) {
            report.printPlanned(ctx, target, conf, kernels.sync_input, kernels.plan, checked.preface);
            return .ok;
        }
        return carryOutUndo(ctx, target, conf, top_level, checked, outcome);
    }
};

/// What the checks of an undo settled, for the dry run to print and the run to carry out.
const UndoChecked = struct {
    boot: rollback_mod.Boot,
    names: rollback_mod.Names,
    /// The files of the rollback marker that go back into the ESP root before the exchange.
    put_back: []const restore.Copy = &.{},
    /// There is a rollback marker, which the run deletes last.
    marker: bool = false,
    kernels: restore.Kernels,
    preface: report.Preface,
};

/// What an undo puts back from the store.
const UndoFiles = struct { marker: bool, copies: []const restore.Copy };

/// The files of the rollback marker to put back, after failing the run when one of them cannot go back.
fn readPutBack(ctx: *const Context, target: state.Target, outcome: *Outcome) ?UndoFiles {
    var read_failure: state.ReadFailure = undefined;
    const read = readListed(ctx, target, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    const planned = rollback_mod.planPutBack(ctx.arena, read.listed, read.store_files, read.free) catch {
        _ = report.failOutOfMemory(ctx, outcome);
        return null;
    };
    switch (planned) {
        .copies => |copies| return .{ .marker = read.marker, .copies = copies },
        .problem => |problem| {
            const why = describePutBack(ctx.arena, target, problem) catch "out of memory";
            _ = outcome.fail(ctx, "{s}, nothing was changed", .{why});
            return null;
        },
    }
}

const ListedRead = struct {
    marker: bool,
    listed: []const rollback_mod.Listed = &.{},
    store_files: []const store.StoreFile = &.{},
    free: u64 = 0,
};

/// Reads the rollback marker and what the ESP holds of each file it lists that is not back in the ESP root yet.
fn readListed(ctx: *const Context, target: state.Target, failure: *state.ReadFailure) !ListedRead {
    const io = ctx.io;
    const arena = ctx.arena;
    const entries = try state.readMarker(io, arena, target, failure) orelse return .{ .marker = false };
    var listed: std.ArrayList(rollback_mod.Listed) = .empty;
    for (entries) |entry| {
        const esp_digest = try state.hashIfPresent(io, arena, target, entry.name, failure);
        // A file back in its place, from an undo that stopped before the exchange, needs nothing from the store.
        if (esp_digest) |found| {
            if (std.mem.eql(u8, &found, &entry.digest)) continue;
        }
        const store_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, entry.digest[0..store.name_len] });
        const store_digest = try state.hashIfPresent(io, arena, target, store_path, failure);
        try listed.append(arena, .{ .entry = entry, .esp_digest = esp_digest, .store_digest = store_digest });
    }
    if (listed.items.len == 0) return .{ .marker = true };
    const listing = store.listStore(io, arena, target.esp) catch |err| {
        failure.* = .{ .path = try state.espDisplayPath(arena, target, store.store_dir), .err = err };
        return err;
    };
    const space = ctx.space_override orelse esp_files.space(target.esp) catch |err| {
        failure.* = .{ .path = target.esp_display, .err = err };
        return err;
    };
    return .{ .marker = true, .listed = listed.items, .store_files = listing.files, .free = space.free };
}

fn describePutBack(arena: Allocator, target: state.Target, problem: rollback_mod.PutBackProblem) Allocator.Error![]const u8 {
    switch (problem) {
        .store_copy_missing => |name| return std.fmt.allocPrint(arena, "cannot undo, the store copy of {s} is missing", .{
            try state.espDisplayPath(arena, target, name),
        }),
        .store_copy_damaged => |name| return std.fmt.allocPrint(arena, "cannot undo, the store copy of {s} is damaged", .{
            try state.espDisplayPath(arena, target, name),
        }),
        .no_space => |space| {
            var text: Io.Writer.Allocating = .init(arena);
            const w = &text.writer;
            w.print("not enough space on {s} to put back {s}: ", .{ target.esp_display, try state.espDisplayPath(arena, target, space.name) }) catch
                return error.OutOfMemory;
            list_mod.formatSizeRoundedUp(w, space.needed - space.free) catch return error.OutOfMemory;
            w.writeAll(" short") catch return error.OutOfMemory;
            return text.written();
        },
    }
}

/// The kernels block rendered for the modules in `subvolume` on the top level, against the ESP root as it is once
/// `put_back` is in it, after failing the run when no kernel there has modules in `subvolume`, the Limine binaries
/// refuse the new limine.conf, or the store copies of the installed kernels find no room next to `put_back`.
fn planKernelsOf(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    conf_text: []const u8,
    top_level: TopLevel,
    subvolume: []const u8,
    put_back: []const restore.Copy,
    outcome: *Outcome,
) ?restore.Kernels {
    const io = ctx.io;
    const system = top_level.dir.openDir(io, relative(subvolume), .{}) catch |err| {
        _ = report.failRead(ctx, outcome, err, .{ .path = subvolume, .err = err });
        return null;
    };
    defer system.close(io);
    var read_failure: state.ReadFailure = undefined;
    var input = state.readKernelsInput(io, ctx.arena, target, conf, conf_text, ctx.config, system, subvolume, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    if (put_back.len > 0) {
        const headers = if (input.pkgbases.len > 0) state.readCopiedVmlinuzVersions(io, ctx.arena, target, put_back, &read_failure) catch |err| {
            _ = report.failRead(ctx, outcome, err, read_failure);
            return null;
        } else &.{};
        input = rollback_mod.afterPutBack(ctx.arena, input, put_back, headers) catch {
            _ = report.failOutOfMemory(ctx, outcome);
            return null;
        };
    }
    input.kernel_store = commands.readKernelStoreAfter(ctx, target, input, put_back, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    const planned = restore.planKernels(ctx.arena, input) catch {
        _ = report.failOutOfMemory(ctx, outcome);
        return null;
    };
    const why = switch (planned) {
        .ok => |kernels| return kernels,
        .no_kernels => {
            _ = outcome.fail(ctx, "no kernel in {s} has modules in {s}, nothing was changed", .{ target.esp_display, subvolume });
            return null;
        },
        .binaries => |refusal| report.describeBinariesRefusal(ctx.arena, target, refusal),
        .kernel_copies_refused => |refused| describeUndoShortfall(ctx.arena, target, refused.missing),
    } catch "out of memory";
    _ = outcome.fail(ctx, "{s}, nothing was changed", .{why});
    return null;
}

/// The files put back and the store copies of the kernels block take the free space together, and an undo, like a
/// restore, keeps no reserve: it gets the old root back.
fn describeUndoShortfall(arena: Allocator, target: state.Target, missing: u64) Allocator.Error![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    w.print("not enough space on {s} to undo the rollback: ", .{target.esp_display}) catch return error.OutOfMemory;
    list_mod.formatSizeRoundedUp(w, missing) catch return error.OutOfMemory;
    w.writeAll(" short") catch return error.OutOfMemory;
    return text.written();
}

fn undoPreface(arena: Allocator, target: state.Target, root_names: rollback_mod.Names, put_back: []const restore.Copy) Allocator.Error!report.Preface {
    const root = root_names.root;
    const old = root_names.old;
    const files = try restore_command.joinCopies(arena, target, put_back);
    return .{
        .planned = try std.fmt.allocPrint(arena, "limen: would put {s} back as {s} and keep the current {s} as {s}\n{s}", .{
            old,
            root,
            root,
            old,
            try putBackLine(arena, "would put back", files),
        }),
        .done = try std.fmt.allocPrint(arena, "limen: {s} is the root that was {s}, and {s} is the root it replaced\n{s}", .{
            root,
            old,
            old,
            try putBackLine(arena, "put back", files),
        }),
        .log = try std.fmt.allocPrint(arena, "exchanged {s} and {s}{s}", .{ root, old, try putBackLog(arena, put_back.len) }),
    };
}

/// The line naming the files, joined as by `restore_command.joinFiles`, that an undo puts back from the store, empty
/// when it puts back none. `verb` is "put back" or "would put back".
fn putBackLine(arena: Allocator, verb: []const u8, files: []const u8) Allocator.Error![]const u8 {
    if (files.len == 0) return "";
    return std.fmt.allocPrint(arena, "limen: {s} {s} from the store\n", .{ verb, files });
}

fn putBackLog(arena: Allocator, count: usize) Allocator.Error![]const u8 {
    if (count == 0) return "";
    return std.fmt.allocPrint(arena, ", put back {d} {s}", .{ count, if (count == 1) "file" else "files" });
}

/// The part of a failure message that names the files an undo put back before it failed, empty when there are none.
fn putBackAlready(arena: Allocator, target: state.Target, put_back: []const restore.Copy) Allocator.Error![]const u8 {
    if (put_back.len == 0) return "";
    return std.fmt.allocPrint(arena, ", put back {s} already", .{try restore_command.joinCopies(arena, target, put_back)});
}

/// `top_level` is a `TopLevel`, or a test's stand-in whose steps fail as it scripts them.
fn carryOutUndo(ctx: *const Context, target: state.Target, conf: state.Conf, top_level: anytype, checked: UndoChecked, outcome: *Outcome) Exit {
    const names = checked.names;
    const kernels = checked.kernels;
    var prepared = report.prepareBinaries(ctx, target, conf, kernels.plan, outcome) orelse return .failure;
    defer prepared.discard(ctx.io);
    var failure: execute.Failure = undefined;
    // The files go back before the exchange, so that a run that stops on the way leaves the roots as they were, and
    // the next run finds the files back already and goes on from there.
    if (checked.put_back.len > 0) execute.restoreFiles(ctx.io, ctx.arena, target, checked.put_back, &.{}, &failure) catch
        return failPutBack(ctx, target, conf, names, checked.put_back, failure, outcome);
    const already = putBackAlready(ctx.arena, target, checked.put_back) catch "";
    top_level.exchange(ctx.io, names) catch |err| {
        const cause = std.fmt.allocPrint(ctx.arena, "could not exchange {s} and {s}: {s}", .{ names.root, names.old, reason(err) }) catch "out of memory";
        if (checked.put_back.len == 0) return outcome.fail(ctx, "{s}, nothing was changed", .{cause});
        return outcome.fail(ctx, "{s}", .{afterUndoFailure(ctx.arena, cause, already, conf.display, names, .{ .exchange = .synced }) catch "out of memory"});
    };
    syncConfirmed(top_level) catch |err|
        return failUndo(ctx, conf, top_level, names, already, .unsynced, false, outcome, "could not sync the btrfs file system: {s}", .{reason(err)});
    execute.execute(ctx.io, ctx.arena, target, conf, kernels.plan, &prepared, &failure) catch {
        if (!failure.conf_replaced) {
            report.printPublishedBinaries(ctx, target, kernels.plan, failure.binaries_published);
            return failUndo(ctx, conf, top_level, names, already, .synced, failure.binaries_ahead, outcome, "could not {f}: {s}", .{
                report.writeFailure(failure),
                reason(failure.err),
            });
        }
        // The new limine.conf boots the kernels for the new root's modules, so once it is in place the exchange stands,
        // and so does the next step.
        _ = report.printDone(ctx, target, conf, kernels.sync_input, kernels.plan, checked.preface, outcome);
        printUndoStep(ctx, checked);
        return failDone(ctx, outcome, "{s} and {s} are exchanged, but could not sync {s} after replacing it: {s}", .{
            names.root,
            names.old,
            conf.display,
            reason(failure.err),
        });
    };
    // The marker goes last, so that every run that stops before this point finds it and puts back what it lists.
    if (checked.marker) execute.deleteMarker(ctx.io, ctx.arena, target, &failure) catch {
        _ = report.printDone(ctx, target, conf, kernels.sync_input, kernels.plan, checked.preface, outcome);
        printUndoStep(ctx, checked);
        return failDone(ctx, outcome, "{s} and {s} are exchanged, but could not {s} {s}: {s}", .{
            names.root,
            names.old,
            if (failure.syncing) "sync" else "delete",
            failure.path,
            reason(failure.err),
        });
    };

    const exit = report.printDone(ctx, target, conf, kernels.sync_input, kernels.plan, checked.preface, outcome);
    printUndoStep(ctx, checked);
    return exit;
}

/// Fails an undo whose copy from the store failed, before the exchange.
fn failPutBack(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    names: rollback_mod.Names,
    put_back: []const restore.Copy,
    failure: execute.Failure,
    outcome: *Outcome,
) Exit {
    const what: report.FileFailure = .{ .path = failure.path, .verb = .put_back, .renamed = failure.renamed };
    const cause = std.fmt.allocPrint(ctx.arena, "could not {f} from the store: {s}", .{ what, reason(failure.err) }) catch "out of memory";
    if (failure.restored == 0) return outcome.fail(ctx, "{s}, nothing was changed", .{cause});
    const already = putBackAlready(ctx.arena, target, put_back[0..failure.restoredBefore()]) catch "";
    return outcome.fail(ctx, "{s}", .{afterUndoFailure(ctx.arena, cause, already, conf.display, names, .{ .exchange = .synced }) catch "out of memory"});
}

/// The line after an undo that says what to do next.
fn printUndoStep(ctx: *const Context, checked: UndoChecked) void {
    switch (checked.boot) {
        // The running system is the old root, which the exchange made the root again.
        .replaced => ctx.out.print("limen: run 'limen rollback --finish' to delete {s}\n", .{checked.names.old}) catch {},
        .snapshot, .normal => ctx.out.print("limen: reboot into the {s} entry, then run 'limen rollback --finish' to delete {s}\n", .{
            entryTitle(ctx, checked.kernels.sync_input),
            checked.names.old,
        }) catch {},
    }
}

/// Exchanges the names back and fails the run with the cause, the files it put back, `already` as `putBackAlready`
/// words them, and whether the roots are back. `exchange` says whether a sync confirmed the exchange, and
/// `binaries_ahead` that a Limine binary enrolled for the new limine.conf landed.
fn failUndo(
    ctx: *const Context,
    conf: state.Conf,
    top_level: anytype,
    names: rollback_mod.Names,
    already: []const u8,
    exchange: Exchange,
    binaries_ahead: bool,
    outcome: *Outcome,
    comptime cause_fmt: []const u8,
    cause_args: anytype,
) Exit {
    const back: ?anyerror = if (exchangeBack(ctx.io, top_level, names)) null else |err| err;
    const message = message: {
        const cause = std.fmt.allocPrint(ctx.arena, cause_fmt, cause_args) catch break :message "out of memory";
        const after: AfterUndo = .{ .exchange = exchange, .back = back, .binaries_ahead = binaries_ahead };
        break :message afterUndoFailure(ctx.arena, cause, already, conf.display, names, after) catch "out of memory";
    };
    return outcome.fail(ctx, "{s}", .{message});
}

/// How a failed undo left the roots and the Limine binaries. `back` is why the names could not be exchanged back, null
/// when they were or were never exchanged. A run that never exchanged them gives `.synced`, as no exchange is in doubt.
const AfterUndo = struct { exchange: Exchange, back: ?anyerror = null, binaries_ahead: bool = false };

fn afterUndoFailure(
    arena: Allocator,
    cause: []const u8,
    already: []const u8,
    conf_display: []const u8,
    names: rollback_mod.Names,
    after: AfterUndo,
) Allocator.Error![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    writeAfterUndoFailure(&text.writer, cause, already, conf_display, names, after) catch return error.OutOfMemory;
    return text.written();
}

fn writeAfterUndoFailure(
    w: *Io.Writer,
    cause: []const u8,
    already: []const u8,
    conf_display: []const u8,
    names: rollback_mod.Names,
    after: AfterUndo,
) Io.Writer.Error!void {
    try w.print("{s}{s}", .{ cause, already });
    const err = after.back orelse {
        try w.print(", {s} is unchanged and {s} and {s} are as they were", .{ conf_display, names.root, names.old });
        if (after.binaries_ahead) return writeBeforeReboot(w, "'limen rollback --undo' again", .{});
        if (already.len > 0) try w.writeAll(", run 'limen rollback --undo' again");
        return;
    };
    try w.print(", and could not exchange them back: {s}", .{reason(err)});
    switch (after.exchange) {
        // Each run exchanges the names and renders for the root that ends up as P: the first run gets back to the
        // state this one started from, and the second does what this one meant to.
        .synced => {
            try w.print(", {s} and {s} stay exchanged while {s} is not updated", .{ names.root, names.old, conf_display });
            if (after.binaries_ahead) return writeBeforeReboot(w, "'limen rollback --undo' twice", .{});
            try w.writeAll(", run 'limen rollback --undo' twice");
        },
        .unsynced => try writeEitherWay(w, "{s} and {s} are exchanged or as they were", .{ names.root, names.old }, names.root, null, after.binaries_ahead),
    }
}

/// limine.conf's text and the root names its macro boots.
const ConfRoot = struct { text: []const u8, names: rollback_mod.Names };

/// Reads limine.conf and finds the root names, after failing the run when the conf does not name a root that can be
/// exchanged.
fn readConfRoot(ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) ?ConfRoot {
    var read_failure: state.ReadFailure = undefined;
    const conf_text = state.readConfText(ctx.io, ctx.arena, conf, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    const macro_value = switch (restore.rootOfConf(conf_text, ctx.config.cmdline_macro)) {
        .by_path => |value| value,
        .problem => |problem| {
            // The snapshot number only appears in problems of a record, which rootOfConf never reports.
            const why = restore_command.describeProblem(ctx, target, conf, env, 0, problem) catch {
                _ = report.failOutOfMemory(ctx, outcome);
                return null;
            };
            _ = outcome.fail(ctx, "{s}, nothing was changed", .{why});
            return null;
        },
    };
    return .{ .text = conf_text, .names = rootNames(ctx, conf, macro_value, outcome) orelse return null };
}

/// The subvolume prefix of the snapshots, after failing the run when snapshot support is not active.
fn supportPrefix(ctx: *const Context, env: snapshots.Environment, outcome: *Outcome) ?[]const u8 {
    if (report.inactiveSupport(ctx, env.support)) |inactive| {
        _ = outcome.fail(ctx, "{s}, nothing was changed", .{inactive});
        return null;
    }
    return env.support.active.subvol_prefix;
}

/// The root subvolume that the conf's macro boots and its old root's name, after failing the run when the macro names
/// one that cannot be exchanged.
fn rootNames(ctx: *const Context, conf: state.Conf, macro_value: []const u8, outcome: *Outcome) ?rollback_mod.Names {
    const found = rollback_mod.names(ctx.arena, macro_value) catch {
        _ = report.failOutOfMemory(ctx, outcome);
        return null;
    };
    if (found == null) {
        _ = outcome.fail(ctx, "${{{s}}} in {s} names the root subvolume '{s}', which rollback cannot replace, nothing was changed", .{
            ctx.config.cmdline_macro,
            conf.display,
            cmdline.rootflagsSubvol(macro_value) orelse "",
        });
    }
    return found;
}

fn bootOf(ctx: *const Context, env: snapshots.Environment) Allocator.Error!rollback_mod.Boot {
    return switch (env.booted) {
        .snapshot => .snapshot,
        .replaced_root => |running| .{ .replaced = running },
        .normal => .{ .normal = .{
            .running = try runningRoot(ctx),
            .booted = if (ctx.live) |live| cmdline.rootflagsSubvol(live.cmdline) else null,
        } },
    };
}

/// The subvolume the running system's `/` is mounted from, null when that is not a btrfs subvolume.
fn runningRoot(ctx: *const Context) Allocator.Error!?[]const u8 {
    const live = ctx.live orelse return null;
    return rollback_mod.runningRoot(try mountinfo.parse(ctx.arena, live.mountinfo));
}

fn describe(ctx: *const Context, problem: rollback_mod.Problem) []const u8 {
    var text: Io.Writer.Allocating = .init(ctx.arena);
    writeProblem(&text.writer, ctx.config.cmdline_macro, problem) catch return "out of memory";
    return text.written();
}

fn writeProblem(w: *Io.Writer, macro_name: []const u8, problem: rollback_mod.Problem) Io.Writer.Error!void {
    switch (problem) {
        .snapshots_inside => |root| try w.print("rollback needs the snapshots in a subvolume of their own, outside {s}, see limen's docs/rollback.md", .{root}),
        .running_root => |running| try w.print("the running root is {s}, but ${{{s}}} boots {s}", .{ running.running, macro_name, running.root }),
        .boot_not_root => |root| try w.print(
            "this boot was not started with rootflags=subvol={s}, roll back from an unedited entry or a snapshot entry",
            .{root},
        ),
        .not_subvolume => |path| try w.print("{s} is not a subvolume of the btrfs file system", .{path}),
        .old_exists => |old| try w.print("{s} exists from an earlier rollback, run 'limen rollback --finish' to delete it, or 'limen rollback --undo' to swap it back", .{old}),
        .no_old => |old| try w.print("no rollback to undo, {s} does not exist", .{old}),
        .nested_in_old => |nested| {
            try join.write(w, nested.nested, "{s}");
            if (nested.nested.len == 1) {
                try w.print(" is a subvolume, move it into {s} or delete it", .{nested.root});
            } else {
                try w.print(" are subvolumes, move them into {s} or delete them", .{nested.root});
            }
        },
        .old_is_default => |default| try w.print(
            "{s} is the default subvolume of the file system, make {s} the default first with 'btrfs subvolume set-default /'",
            .{ default.old, default.root },
        ),
    }
}

/// The top level of the btrfs file system that holds `snapshots_dir`.
const TopLevel = struct {
    dir: Io.Dir,
    top: rollback_mod.Top,
    /// Null for the golden fixture, whose copy and deletion are plain directory operations.
    mounted: ?btrfs.TopLevel,

    /// Mounts the top level and learns what it holds at `paths` and below `nested_in`, after failing the run when it
    /// cannot.
    fn open(ctx: *const Context, paths: []const []const u8, nested_in: []const []const u8, outcome: *Outcome) ?TopLevel {
        const opened = tryOpen(ctx, paths, nested_in) catch {
            _ = report.failOutOfMemory(ctx, outcome);
            return null;
        };
        switch (opened) {
            .top_level => |top_level| return top_level,
            .failed => |text| {
                _ = outcome.fail(ctx, "{s}, nothing was changed", .{text});
                return null;
            },
        }
    }

    fn snapshot(self: TopLevel, io: Io, source_path: []const u8, dest_path: []const u8) !void {
        const dest = relative(dest_path);
        if (self.mounted == null) return self.dir.createDir(io, dest, .default_dir);
        // The kernel refuses an O_PATH descriptor as the source, and an ioctl needs a real one on the parent too.
        var source = try self.dir.openDir(io, relative(source_path), .{ .iterate = true });
        defer source.close(io);
        var parent = try self.dir.openDir(io, parentOf(dest), .{ .iterate = true });
        defer parent.close(io);
        try btrfs.snapshot(source, parent, std.fs.path.basename(dest));
    }

    fn exchange(self: TopLevel, io: Io, root_names: rollback_mod.Names) !void {
        const root = relative(root_names.root);
        var parent = try self.dir.openDir(io, parentOf(root), .{});
        defer parent.close(io);
        try btrfs.exchange(parent, std.fs.path.basename(root), std.fs.path.basename(root_names.old));
    }

    fn syncFileSystem(self: TopLevel) !void {
        try btrfs.syncFileSystem(self.dir);
    }

    fn destroy(self: TopLevel, io: Io, path: []const u8) !void {
        const sub_path = relative(path);
        if (self.mounted == null) return self.dir.deleteTree(io, sub_path);
        var parent = try self.dir.openDir(io, parentOf(sub_path), .{ .iterate = true });
        defer parent.close(io);
        try btrfs.destroy(parent, std.fs.path.basename(sub_path));
    }

    fn close(self: TopLevel) void {
        if (self.mounted) |mounted| mounted.close();
    }
};

const Opened = union(enum) { top_level: TopLevel, failed: []const u8 };

/// Mounts the top level and learns what it holds, or says why it could not, without failing a run.
fn tryOpen(ctx: *const Context, paths: []const []const u8, nested_in: []const []const u8) Allocator.Error!Opened {
    if (ctx.top_level_override) |fixture| return .{ .top_level = .{ .dir = fixture.dir, .top = fixture.top, .mounted = null } };
    const mounts = try mountinfo.parse(ctx.arena, ctx.live.?.mountinfo);
    // Active snapshot support found this mount, on btrfs.
    const source = mountinfo.containing(mounts, ctx.config.snapshots_dir).?.source;
    const source_z = try ctx.arena.dupeSentinel(u8, source, 0);
    const mounted = btrfs.mountTopLevel(source_z) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(ctx.arena, "could not mount the top level of {s}: {s}", .{ source, reason(err) }) };
    };
    const top = gather(ctx.io, ctx.arena, mounted.dir, paths, nested_in) catch |err| {
        mounted.close();
        return .{ .failed = try std.fmt.allocPrint(ctx.arena, "could not read the subvolumes on {s}: {s}", .{ source, reason(err) }) };
    };
    return .{ .top_level = .{ .dir = mounted.dir, .top = top, .mounted = mounted } };
}

/// What `list` shows about a rollback that --finish has not ended.
pub const Leftover = union(enum) { none, exists: []const u8, unknown: []const u8 };

/// Looks for the old root of a rollback at the top level. Only root can mount it, and `list` must neither fail nor
/// print anything for a system that cannot have such a rollback, so every other case is `.none`.
pub fn leftoverOld(ctx: *const Context, target: state.Target, env: snapshots.Environment) Allocator.Error!Leftover {
    if (!ctx.privileged or ctx.root_display.len != 0 or ctx.live == null) return .none;
    if (env.booted != .normal or env.support != .active) return .none;
    const conf = target.conf orelse return .none;
    var read_failure: state.ReadFailure = undefined;
    const conf_text = state.readConfText(ctx.io, ctx.arena, conf, &read_failure) catch return .none;
    const macro_value = switch (restore.rootOfConf(conf_text, ctx.config.cmdline_macro)) {
        .by_path => |value| value,
        .problem => return .none,
    };
    const root_names = try rollback_mod.names(ctx.arena, macro_value) orelse return .none;
    switch (try tryOpen(ctx, &.{root_names.old}, &.{})) {
        .failed => |text| return .{ .unknown = text },
        .top_level => |top_level| {
            defer top_level.close();
            return switch (rollback_mod.entryAt(top_level.top, root_names.old)) {
                .absent => .none,
                .other, .subvolume => .{ .exists = root_names.old },
            };
        },
    }
}

fn gather(io: Io, arena: Allocator, dir: Io.Dir, paths: []const []const u8, nested_in: []const []const u8) !rollback_mod.Top {
    var subvolumes: std.ArrayList(rollback_mod.Subvolume) = .empty;
    var others: std.ArrayList([]const u8) = .empty;
    for (paths) |path| switch (try entryOnDisk(io, arena, dir, path)) {
        .absent => {},
        .other => try others.append(arena, path),
        .subvolume => |id| try subvolumes.append(arena, .{ .path = path, .id = id }),
    };
    for (nested_in) |path| {
        if (rollback_mod.entryAt(.{ .subvolumes = subvolumes.items }, path) != .subvolume) continue;
        var inner = try dir.openDir(io, relative(path), .{ .iterate = true });
        defer inner.close(io);
        for (try btrfs.childSubvolumes(arena, inner)) |child| {
            try subvolumes.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, child.path }), .id = child.id });
        }
    }
    return .{ .subvolumes = subvolumes.items, .others = others.items, .default_id = try btrfs.defaultSubvolume(dir) };
}

fn entryOnDisk(io: Io, arena: Allocator, dir: Io.Dir, path: []const u8) !rollback_mod.Entry {
    const sub_path = relative(path);
    var parent = dir.openDir(io, parentOf(sub_path), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .absent,
        else => return err,
    };
    defer parent.close(io);
    const name = std.fs.path.basename(sub_path);
    for (try btrfs.childSubvolumes(arena, parent)) |child| {
        if (std.mem.eql(u8, child.path, name)) return .{ .subvolume = child.id };
    }
    _ = dir.statFile(io, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return err,
    };
    return .other;
}

fn relative(path: []const u8) []const u8 {
    return std.mem.trimStart(u8, path, "/");
}

fn parentOf(sub_path: []const u8) []const u8 {
    return std.fs.path.dirname(sub_path) orelse ".";
}

test "rollback without a number needs a snapshot boot whose number is known" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "run");
    try tmp.dir.createDirPath(testing.io, "var/log");
    const unknown_snapshot: snapshots.Live = .{
        .mountinfo = "28 1 0:50 / / rw - overlay overlay rw,lowerdir=/run/rootfsbase\n" ++
            "35 28 0:26 /@snapshots /.snapshots rw - btrfs /dev/sda3 rw,subvol=/@snapshots\n",
        .cmdline = "root=UUID=x rw rd.overlay=1\n",
    };
    const cases = [_]struct { live: snapshots.Live, message: []const u8 }{
        .{ .live = test_support.active_live, .message = "limen: not booted into a snapshot, name one: limen rollback <N>\n" },
        .{ .live = unknown_snapshot, .message = "limen: booted into a snapshot whose number limen cannot tell, name it: limen rollback <N>\n" },
    };
    for (cases) |c| {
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
            .live = c.live,
        };
        try testing.expectEqual(Exit.usage, rollback(&ctx, null));
        try testing.expectEqualStrings(c.message, err.written());
        try testing.expectEqualStrings("", out.written());
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "var/log/limen.log", .{}));
}

test "a failure after the exchange says where the roots are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const conf = "/boot/EFI/limine/limine.conf";
    const cause = "could not write /boot/EFI/limine/limine.conf.old: is a directory";
    const restored = "/boot/vmlinuz-6.18.60_1 and /boot/initramfs-6.18.60_1.img";

    try testing.expectEqualStrings(
        "could not write /boot/EFI/limine/limine.conf.old: is a directory, restored /boot/vmlinuz-6.18.60_1 and " ++
            "/boot/initramfs-6.18.60_1.img already, /boot/EFI/limine/limine.conf is unchanged and /@ is the old root again",
        try afterExchangeFailure(arena, cause, restored, conf, names, 4, .{ .exchange = .synced, .put_back = .done }),
    );
    try testing.expectEqualStrings(
        "could not sync the btrfs file system: file system error, /boot/EFI/limine/limine.conf is unchanged and /@ is " ++
            "the old root again, but could not delete the copy /@.old: in use, run 'limen rollback --finish' to delete it",
        try afterExchangeFailure(arena, "could not sync the btrfs file system: file system error", "", conf, names, 4, .{
            .exchange = .unsynced,
            .put_back = .{ .copy_kept = error.DeviceBusy },
        }),
    );

    const spec_message = "could not restore /boot/vmlinuz-6.18.60_1: <reason>, and could not put the old root back: <reason>, " ++
        "/@ is a copy of snapshot 4 and /@.old is the old root, boot snapshot 4's entry and run 'limen restore-kernels --force 4'";
    try testing.expectEqualStrings(
        try std.mem.replaceOwned(u8, arena, spec_message, "<reason>", "read-only file system"),
        try afterExchangeFailure(arena, "could not restore /boot/vmlinuz-6.18.60_1: read-only file system", "", conf, names, 4, .{
            .exchange = .synced,
            .put_back = .{ .failed = error.ReadOnlyFileSystem },
        }),
    );
}

test "a failure after a binary enrolled for the new limine.conf landed says what to run before rebooting" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const conf = "/boot/EFI/limine/limine.conf";
    const cause = "could not sync /boot/EFI/limine/limine_x64.efi after writing it: input/output error";
    const ahead = ", and a Limine binary is enrolled for the limine.conf that was not written, which stops Limine at the next boot";

    try testing.expectEqualStrings(
        cause ++ ", /boot/EFI/limine/limine.conf is unchanged and /@ is the old root again" ++ ahead ++
            ", run 'limen rollback 4' again before rebooting",
        try afterExchangeFailure(arena, cause, "", conf, names, 4, .{ .exchange = .synced, .put_back = .done, .binaries_ahead = true }),
    );
    try testing.expectEqualStrings(
        cause ++ ", /boot/EFI/limine/limine.conf is unchanged and /@ is the old root again, but could not delete the copy " ++
            "/@.old: in use" ++ ahead ++ ", run 'limen rollback --undo' before rebooting, which makes the copy of snapshot 4 " ++
            "the root and so finishes the rollback",
        try afterExchangeFailure(arena, cause, "", conf, names, 4, .{
            .exchange = .synced,
            .put_back = .{ .copy_kept = error.DeviceBusy },
            .binaries_ahead = true,
        }),
    );
    try testing.expectEqualStrings(
        cause ++ ", and could not put the old root back: read-only file system, /@ is a copy of snapshot 4 and /@.old is " ++
            "the old root" ++ ahead ++ ", run 'limen restore-kernels --force 4' before rebooting",
        try afterExchangeFailure(arena, cause, "", conf, names, 4, .{
            .exchange = .synced,
            .put_back = .{ .failed = error.ReadOnlyFileSystem },
            .binaries_ahead = true,
        }),
    );
    try testing.expectEqualStrings(
        "snapshot 4 is the root now, but " ++ cause ++ ", /boot/EFI/limine/limine.conf is unchanged" ++ ahead ++
            ", run 'limen restore-kernels --force 4' before rebooting to finish the rollback, or 'limen rollback --undo' to take it back",
        try standing(arena, 4, conf, true, "{s}", .{cause}),
    );
    try testing.expectEqualStrings(
        "snapshot 4 is the root now, but " ++ cause ++ ", /boot/EFI/limine/limine.conf is unchanged, boot snapshot 4's entry " ++
            "and run 'limen restore-kernels --force 4' to finish the rollback, or 'limen rollback --undo' to take it back",
        try standing(arena, 4, conf, false, "{s}", .{cause}),
    );
}

/// A top level whose steps fail as a test scripts them.
const ScriptedTopLevel = struct {
    exchange_error: ?anyerror = null,
    /// The outcomes of the first syncs, in order, null for one that succeeds. Later syncs succeed.
    sync_errors: []const ?anyerror = &.{},
    destroy_error: ?anyerror = null,
    exchanges: usize = 0,
    syncs: usize = 0,
    destroyed: bool = false,

    fn snapshot(_: *ScriptedTopLevel, _: Io, _: []const u8, _: []const u8) !void {}

    fn exchange(self: *ScriptedTopLevel, _: Io, _: rollback_mod.Names) !void {
        if (self.exchange_error) |err| return err;
        self.exchanges += 1;
    }

    fn syncFileSystem(self: *ScriptedTopLevel) !void {
        defer self.syncs += 1;
        if (self.syncs < self.sync_errors.len) if (self.sync_errors[self.syncs]) |err| return err;
    }

    fn destroy(self: *ScriptedTopLevel, _: Io, _: []const u8) !void {
        if (self.destroy_error) |err| return err;
        self.destroyed = true;
    }
};

test "putting the old root back syncs once more after a failed sync" {
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };

    var lost_write: ScriptedTopLevel = .{ .sync_errors = &.{error.FileSystem} };
    try testing.expectEqual(PutBack.done, putBack(testing.io, &lost_write, names));
    try testing.expectEqual(2, lost_write.syncs);
    try testing.expect(lost_write.destroyed);

    var lost_write_kept: ScriptedTopLevel = .{ .sync_errors = &.{error.FileSystem}, .destroy_error = error.DeviceBusy };
    try testing.expectEqual(PutBack{ .copy_kept = error.DeviceBusy }, putBack(testing.io, &lost_write_kept, names));

    var aborted: ScriptedTopLevel = .{ .sync_errors = &.{ error.FileSystem, error.ReadOnlyFileSystem } };
    try testing.expectEqual(PutBack{ .failed = error.ReadOnlyFileSystem }, putBack(testing.io, &aborted, names));
    try testing.expectEqual(2, aborted.syncs);
    try testing.expect(!aborted.destroyed);

    var not_exchanged: ScriptedTopLevel = .{ .exchange_error = error.DeviceBusy };
    try testing.expectEqual(PutBack{ .failed = error.DeviceBusy }, putBack(testing.io, &not_exchanged, names));
    try testing.expectEqual(0, not_exchanged.syncs);
    try testing.expect(!not_exchanged.destroyed);
}

/// What a scripted rollback printed and logged.
const ScriptedRun = struct { exit: Exit, out: []const u8, err: []const u8, log: []const u8 };

/// An ESP root with the store and a limine.conf that reads "old".
fn makeScriptedEsp(dir: Io.Dir) !void {
    try dir.createDirPath(testing.io, store.store_dir);
    try dir.writeFile(testing.io, .{ .sub_path = "limine.conf", .data = "old\n" });
}

/// Carries out a rollback to snapshot 4 from a normal boot of /@ against `top_level`, on the ESP root `esp` that
/// `makeScriptedEsp` made. `copies` are in the store, the run keeps `keeps` and lists them in the marker, and the plan
/// deletes `esp_deletes` after it writes limine.conf.
fn carryOutScripted(
    arena: Allocator,
    esp: Io.Dir,
    top_level: *ScriptedTopLevel,
    copies: []const restore.Copy,
    keeps: []const restore.Kept,
    esp_deletes: []const []const u8,
) !ScriptedRun {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = esp,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    const conf: state.Conf = .{ .dir = esp, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf", .esp_path = "EFI/limine/limine.conf" };
    const target: state.Target = .{ .root = esp, .root_display = "", .esp = esp, .esp_display = "/boot", .conf = conf };
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const kernels = [_]layout.Kernel{.{
        .version = "6.18.60_1",
        .vmlinuz = .{ .name = "vmlinuz-6.18.60_1", .size = 6 },
        .initramfs = .{ .name = "initramfs-6.18.60_1.img", .size = 9 },
    }};
    const planned: restore.Restore = .{
        .copies = copies,
        .matching = &.{},
        .keeps = keeps,
        .marker = if (keeps.len == 0) null else marker: {
            const entries = try arena.alloc(rollback_marker.Entry, keeps.len);
            for (keeps, entries) |kept, *entry| entry.* = .{ .name = kept.name, .digest = kept.digest };
            break :marker entries;
        },
        .sync_input = .{ .conf_text = "old\n", .macro_name = "CMDLINE", .title = "Linux", .discovery = .{ .kernels = &kernels, .skipped = &.{} }, .efi = &.{} },
        .plan = .{ .efi_updates = &.{}, .current_conf = "old\n", .new_conf = "new\n", .kernels = &kernels, .skipped = &.{}, .esp_deletes = esp_deletes },
        .macro_value = "root=UUID=abc rootflags=subvol=/@ rw",
    };
    const snapshot_path = "/@snapshots/4/snapshot";
    const checked: Checked = .{
        .num = 4,
        .boot = .{ .normal = .{ .running = "/@", .booted = "/@" } },
        .names = names,
        .snapshot_path = snapshot_path,
        .planned = planned,
        .preface = try rollbackPreface(arena, target, 4, names, snapshot_path, planned),
    };
    var outcome: Outcome = .{};
    const exit = carryOut(&ctx, target, conf, top_level, checked, &outcome);
    return .{ .exit = exit, .out = out.written(), .err = err.written(), .log = outcome.text };
}

test "a rollback whose exchange fails deletes the copy or says it is kept" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeScriptedEsp(tmp.dir);

    var top_level: ScriptedTopLevel = .{ .exchange_error = error.NoSpaceLeft, .destroy_error = error.DeviceBusy };
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &.{}, &.{}, &.{});
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: could not exchange /@ and /@.old: no space left on the device, and could not delete the copy /@.old: " ++
            "in use, run 'limen rollback --finish' to delete it\n",
        run.err,
    );
    try testing.expectEqualStrings("", run.out);
    try testing.expectEqual(0, top_level.syncs);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(testing.io, "limine.conf", &buf));
}

test "a rollback that cannot put the old root back after a failed restore says where the roots are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try makeScriptedEsp(tmp.dir);
    const kernel = try test_support.writeStoreFile(tmp.dir, "kernel");
    try tmp.dir.createDirPath(io, "vmlinuz-6.18.60_1/in-the-way");
    const copies = [_]restore.Copy{.{ .name = "vmlinuz-6.18.60_1", .digest = kernel, .size = 6, .replaced = null }};

    var top_level: ScriptedTopLevel = .{ .sync_errors = &.{ null, error.ReadOnlyFileSystem, error.ReadOnlyFileSystem } };
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &copies, &.{}, &.{});
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: could not restore /boot/vmlinuz-6.18.60_1: is a directory, and could not put the old root back: " ++
            "read-only file system, /@ is a copy of snapshot 4 and /@.old is the old root, boot snapshot 4's entry " ++
            "and run 'limen restore-kernels --force 4'\n",
        run.err,
    );
    try testing.expectEqualStrings("", run.out);
    try testing.expectEqual(2, top_level.exchanges);
    try testing.expectEqual(3, top_level.syncs);
    try testing.expect(!top_level.destroyed);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqual(0, (try store.listStore(io, arena, tmp.dir)).temporary.len);
}

/// An ESP root that `makeScriptedEsp` made, with snapshot 4's kernel in the store and a rebuilt one at its name in the
/// ESP root, which a rollback replaces and keeps.
const ReplacingEsp = struct { copies: [1]restore.Copy, keeps: [1]restore.Kept };

fn makeReplacingEsp(dir: Io.Dir) !ReplacingEsp {
    try makeScriptedEsp(dir);
    const kernel = try test_support.writeStoreFile(dir, "kernel");
    try dir.writeFile(testing.io, .{ .sub_path = "vmlinuz-6.18.60_1", .data = "rebuilt" });
    const rebuilt = try store.hashFile(testing.io, dir, "vmlinuz-6.18.60_1");
    return .{
        .copies = .{.{ .name = "vmlinuz-6.18.60_1", .digest = kernel, .size = 6, .replaced = rebuilt }},
        .keeps = .{.{ .name = "vmlinuz-6.18.60_1", .digest = rebuilt, .size = 7, .in_store = false }},
    };
}

test "a rollback whose marker cannot be written puts the old root back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const replacing = try makeReplacingEsp(tmp.dir);
    try tmp.dir.createDirPath(io, rollback_marker.path ++ "/in-the-way");

    var top_level: ScriptedTopLevel = .{};
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &replacing.copies, &replacing.keeps, &.{});
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: could not write /boot/limen/rollback: is a directory, /boot/EFI/limine/limine.conf is unchanged and /@ " ++
            "is the old root again\n",
        run.err,
    );
    try testing.expectEqualStrings("", run.out);
    try testing.expectEqual(2, top_level.exchanges);
    try testing.expect(top_level.destroyed);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("rebuilt", try tmp.dir.readFile(io, "vmlinuz-6.18.60_1", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqual(0, (try store.listStore(io, arena, tmp.dir)).temporary.len);
}

test "a rollback that keeps nothing and cannot delete a leftover marker puts the old root back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try makeScriptedEsp(tmp.dir);
    try tmp.dir.createDirPath(io, rollback_marker.path ++ "/in-the-way");

    var top_level: ScriptedTopLevel = .{};
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &.{}, &.{}, &.{});
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: could not delete /boot/limen/rollback: is a directory, /boot/EFI/limine/limine.conf is unchanged and " ++
            "/@ is the old root again\n",
        run.err,
    );
    try testing.expectEqualStrings("", run.out);
    try testing.expectEqual(2, top_level.exchanges);
    try testing.expect(top_level.destroyed);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "a rollback that cannot keep a replaced file keeps the exchange and names both ways on" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const replacing = try makeReplacingEsp(tmp.dir);
    const kept = replacing.keeps[0];
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/{s}/in-the-way", .{ store.store_dir, kept.digest[0..store.name_len] }));

    var top_level: ScriptedTopLevel = .{};
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &replacing.copies, &replacing.keeps, &.{});
    try testing.expectEqual(Exit.failure, run.exit);
    const message = "snapshot 4 is the root now, but could not keep /boot/vmlinuz-6.18.60_1 in the store: is a directory, " ++
        "/boot/EFI/limine/limine.conf is unchanged, boot snapshot 4's entry and run 'limen restore-kernels --force 4' to " ++
        "finish the rollback, or 'limen rollback --undo' to take it back";
    try testing.expectEqualStrings("limen: " ++ message ++ "\n", run.err);
    try testing.expectEqualStrings("limen: snapshot 4 is the root now, the old root is /@.old\n", run.out);
    try testing.expectEqualStrings("error: " ++ message ++ " (rolled back to 4, the old root is /@.old)", run.log);
    try testing.expectEqual(1, top_level.exchanges);
    try testing.expect(!top_level.destroyed);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "limen rollback 1\nreplaced vmlinuz-6.18.60_1 " ++ kept.digest ++ "\n",
        try tmp.dir.readFile(io, rollback_marker.path, &buf),
    );
    try testing.expectEqualStrings("rebuilt", try tmp.dir.readFile(io, "vmlinuz-6.18.60_1", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqual(0, (try store.listStore(io, arena, tmp.dir)).temporary.len);
}

test "a rollback syncs once more after a failed sync of the exchange" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeScriptedEsp(tmp.dir);

    var top_level: ScriptedTopLevel = .{ .sync_errors = &.{error.FileSystem} };
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &.{}, &.{}, &.{});
    try testing.expectEqual(Exit.ok, run.exit);
    try testing.expectEqualStrings("", run.err);
    try testing.expectEqualStrings(
        "limen: snapshot 4 is the root now, the old root is /@.old\n" ++
            "limen: kernel 6.18.60_1 is the default, no other kernels\n" ++
            "limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old\n" ++
            "limen: reboot into the Linux entry now, changes made before the reboot stay in /@.old\n" ++
            "limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back\n",
        run.out,
    );
    try testing.expectEqual(1, top_level.exchanges);
    try testing.expectEqual(2, top_level.syncs);
    try testing.expect(!top_level.destroyed);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(testing.io, "limine.conf", &buf));
}

test "a rollback whose exchange two syncs refuse puts the old root back or says either root may be /@" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { sync_errors: []const ?anyerror, message: []const u8, syncs: usize, destroyed: bool }{
        .{
            .sync_errors = &.{ error.FileSystem, error.FileSystem },
            .message = "limen: could not sync the btrfs file system: file system error, /boot/EFI/limine/limine.conf is " ++
                "unchanged and /@ is the old root again\n",
            .syncs = 3,
            .destroyed = true,
        },
        .{
            .sync_errors = &.{ error.FileSystem, error.FileSystem, error.ReadOnlyFileSystem, error.ReadOnlyFileSystem },
            .message = "limen: could not sync the btrfs file system: file system error, and could not put the old root back: " ++
                "read-only file system, the file system may not have kept the exchange, so /@ is the old root or the copy " ++
                "of snapshot 4 after the reboot, boot snapshot 4's entry and run 'limen rollback --undo', which renders " ++
                "the kernels for whichever root is /@ then\n",
            .syncs = 4,
            .destroyed = false,
        },
    };
    for (cases) |c| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try makeScriptedEsp(tmp.dir);
        var top_level: ScriptedTopLevel = .{ .sync_errors = c.sync_errors };
        const run = try carryOutScripted(arena, tmp.dir, &top_level, &.{}, &.{}, &.{});
        try testing.expectEqual(Exit.failure, run.exit);
        try testing.expectEqualStrings(c.message, run.err);
        try testing.expectEqualStrings("", run.out);
        try testing.expectEqual(2, top_level.exchanges);
        try testing.expectEqual(c.syncs, top_level.syncs);
        try testing.expectEqual(c.destroyed, top_level.destroyed);
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("old\n", try tmp.dir.readFile(testing.io, "limine.conf", &buf));
    }
}

test "a rollback that fails after limine.conf is in place reports the swap and the next steps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeScriptedEsp(tmp.dir);
    // Rollback's plans delete nothing, so a deletion that fails stands in for the sync after the rename, the one
    // failure after it that a test can cause.
    try tmp.dir.createDirPath(testing.io, "in-the-way/file");

    var top_level: ScriptedTopLevel = .{};
    const run = try carryOutScripted(arena, tmp.dir, &top_level, &.{}, &.{}, &.{"in-the-way"});
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: snapshot 4 is the root now, the old root is /@.old\n" ++
            "limen: kernel 6.18.60_1 is the default, no other kernels\n" ++
            "limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old\n" ++
            "limen: reboot into the Linux entry now, changes made before the reboot stay in /@.old\n" ++
            "limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back\n",
        run.out,
    );
    try testing.expectEqualStrings(
        "limen: snapshot 4 is the root now, but could not sync /boot/EFI/limine/limine.conf after replacing it: is a directory\n",
        run.err,
    );
    try testing.expectEqualStrings(
        "error: snapshot 4 is the root now, but could not sync /boot/EFI/limine/limine.conf after replacing it: is a directory " ++
            "(rolled back to 4, the old root is /@.old, default 6.18.60_1, 0 other, 0 EFI updated, limine.conf updated)",
        run.log,
    );
    try testing.expectEqual(1, top_level.exchanges);
    try testing.expect(!top_level.destroyed);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(testing.io, "limine.conf", &buf));
}

test "an undo that fails after limine.conf is in place reports the exchange and the next step" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    // An undo's plan deletes nothing, so a deletion that fails stands in for the sync after the rename.
    try tmp.dir.createDirPath(io, "in-the-way/file");
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = io,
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
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = conf };
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const kernels = [_]layout.Kernel{.{
        .version = "6.18.67_1",
        .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 6 },
        .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 9 },
    }};
    const checked: UndoChecked = .{
        .boot = .snapshot,
        .names = names,
        .kernels = .{
            .sync_input = .{ .conf_text = "old\n", .macro_name = "CMDLINE", .title = "Linux", .discovery = .{ .kernels = &kernels, .skipped = &.{} }, .efi = &.{} },
            .plan = .{
                .efi_updates = &.{},
                .current_conf = "old\n",
                .new_conf = "new\n",
                .kernels = &kernels,
                .skipped = &.{},
                .esp_deletes = &.{"in-the-way"},
            },
        },
        .preface = try undoPreface(arena, target, names, &.{}),
    };
    var top_level: ScriptedTopLevel = .{};
    var outcome: Outcome = .{};

    try testing.expectEqual(Exit.failure, carryOutUndo(&ctx, target, conf, &top_level, checked, &outcome));
    try testing.expectEqualStrings(
        "limen: /@ is the root that was /@.old, and /@.old is the root it replaced\n" ++
            "limen: kernel 6.18.67_1 is the default, no other kernels\n" ++
            "limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old\n" ++
            "limen: reboot into the Linux entry, then run 'limen rollback --finish' " ++
            "to delete /@.old\n",
        out.written(),
    );
    try testing.expectEqualStrings(
        "limen: /@ and /@.old are exchanged, but could not sync /boot/EFI/limine/limine.conf after replacing it: is a directory\n",
        err.written(),
    );
    try testing.expectEqualStrings(
        "error: /@ and /@.old are exchanged, but could not sync /boot/EFI/limine/limine.conf after replacing it: is a directory " ++
            "(exchanged /@ and /@.old, default 6.18.67_1, 0 other, 0 EFI updated, limine.conf updated)",
        outcome.text,
    );
    try testing.expectEqual(1, top_level.exchanges);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "a failed undo says whether the roots are back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const conf = "/boot/EFI/limine/limine.conf";
    const cause = "could not write /boot/EFI/limine/limine.conf.old: is a directory";

    try testing.expectEqualStrings(
        "could not write /boot/EFI/limine/limine.conf.old: is a directory, /boot/EFI/limine/limine.conf is unchanged and " ++
            "/@ and /@.old are as they were",
        try afterUndoFailure(arena, cause, "", conf, names, .{ .exchange = .synced }),
    );
    try testing.expectEqualStrings(
        "could not write /boot/EFI/limine/limine.conf.old: is a directory, and could not exchange them back: " ++
            "read-only file system, /@ and /@.old stay exchanged while /boot/EFI/limine/limine.conf is not updated, " ++
            "run 'limen rollback --undo' twice",
        try afterUndoFailure(arena, cause, "", conf, names, .{ .exchange = .synced, .back = error.ReadOnlyFileSystem }),
    );
}

test "a failed undo after a binary enrolled for the new limine.conf landed says to run it before rebooting" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const conf = "/boot/EFI/limine/limine.conf";
    const cause = "could not sync /boot/EFI/limine/limine_x64.efi after writing it: input/output error";
    const ahead = ", and a Limine binary is enrolled for the limine.conf that was not written, which stops Limine at the next boot";

    try testing.expectEqualStrings(
        cause ++ ", /boot/EFI/limine/limine.conf is unchanged and /@ and /@.old are as they were" ++ ahead ++
            ", run 'limen rollback --undo' again before rebooting",
        try afterUndoFailure(arena, cause, "", conf, names, .{ .exchange = .synced, .binaries_ahead = true }),
    );
    try testing.expectEqualStrings(
        cause ++ ", and could not exchange them back: read-only file system, /@ and /@.old stay exchanged while " ++
            "/boot/EFI/limine/limine.conf is not updated" ++ ahead ++ ", run 'limen rollback --undo' twice before rebooting",
        try afterUndoFailure(arena, cause, "", conf, names, .{ .exchange = .synced, .back = error.ReadOnlyFileSystem, .binaries_ahead = true }),
    );
}

/// An ESP root that `makeScriptedEsp` made, with a rollback marker, snapshot 4's kernel files in the ESP root and the
/// old root's in the store, which the returned copies put back.
fn makeUndoEsp(dir: Io.Dir) ![2]restore.Copy {
    const io = testing.io;
    try makeScriptedEsp(dir);
    const kernel = try test_support.writeStoreFile(dir, "old kernel");
    const initramfs = try test_support.writeStoreFile(dir, "old initramfs");
    try dir.writeFile(io, .{ .sub_path = "vmlinuz-6.18.67_1", .data = "kernel of 4" });
    try dir.writeFile(io, .{ .sub_path = "initramfs-6.18.67_1.img", .data = "initramfs of 4" });
    try dir.writeFile(io, .{ .sub_path = rollback_marker.path, .data = "limen rollback 1\n" });
    return .{
        .{ .name = "vmlinuz-6.18.67_1", .digest = kernel, .size = 10, .replaced = try store.hashFile(io, dir, "vmlinuz-6.18.67_1") },
        .{ .name = "initramfs-6.18.67_1.img", .digest = initramfs, .size = 13, .replaced = try store.hashFile(io, dir, "initramfs-6.18.67_1.img") },
    };
}

/// Carries out an undo in a snapshot boot against `top_level`, on the ESP root `esp` that `makeUndoEsp` made, putting
/// back `put_back` and rendering limine.conf as "new".
fn carryOutUndoScripted(arena: Allocator, esp: Io.Dir, top_level: *ScriptedTopLevel, put_back: []const restore.Copy) !ScriptedRun {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = esp,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    const conf: state.Conf = .{ .dir = esp, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf", .esp_path = "EFI/limine/limine.conf" };
    const target: state.Target = .{ .root = esp, .root_display = "", .esp = esp, .esp_display = "/boot", .conf = conf };
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const kernels = [_]layout.Kernel{.{
        .version = "6.18.67_1",
        .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 10 },
        .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 13 },
    }};
    const checked: UndoChecked = .{
        .boot = .snapshot,
        .names = names,
        .put_back = put_back,
        .marker = true,
        .kernels = .{
            .sync_input = .{ .conf_text = "old\n", .macro_name = "CMDLINE", .title = "Linux", .discovery = .{ .kernels = &kernels, .skipped = &.{} }, .efi = &.{} },
            .plan = .{ .efi_updates = &.{}, .current_conf = "old\n", .new_conf = "new\n", .kernels = &kernels, .skipped = &.{} },
        },
        .preface = try undoPreface(arena, target, names, put_back),
    };
    var outcome: Outcome = .{};
    const exit = carryOutUndo(&ctx, target, conf, top_level, checked, &outcome);
    return .{ .exit = exit, .out = out.written(), .err = err.written(), .log = outcome.text };
}

test "an undo that cannot put a file back stops before the exchange and names the files it put back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const put_back = try makeUndoEsp(tmp.dir);
    try tmp.dir.deleteFile(io, "initramfs-6.18.67_1.img");
    try tmp.dir.createDirPath(io, "initramfs-6.18.67_1.img/in-the-way");

    var top_level: ScriptedTopLevel = .{};
    const second_fails = try carryOutUndoScripted(arena, tmp.dir, &top_level, &put_back);
    try testing.expectEqual(Exit.failure, second_fails.exit);
    try testing.expectEqualStrings(
        "limen: could not put back /boot/initramfs-6.18.67_1.img from the store: is a directory, put back " ++
            "/boot/vmlinuz-6.18.67_1 already, /boot/EFI/limine/limine.conf is unchanged and /@ and /@.old are as they were, " ++
            "run 'limen rollback --undo' again\n",
        second_fails.err,
    );
    try testing.expectEqualStrings("", second_fails.out);
    try testing.expectEqual(0, top_level.exchanges);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old kernel", try tmp.dir.readFile(io, "vmlinuz-6.18.67_1", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try tmp.dir.access(io, rollback_marker.path, .{});
    try testing.expectEqual(0, (try store.listStore(io, arena, tmp.dir)).temporary.len);

    const first_fails = try carryOutUndoScripted(arena, tmp.dir, &top_level, put_back[1..]);
    try testing.expectEqualStrings(
        "limen: could not put back /boot/initramfs-6.18.67_1.img from the store: is a directory, nothing was changed\n",
        first_fails.err,
    );
    try testing.expectEqual(0, top_level.exchanges);
}

test "an undo whose exchange fails after putting files back says so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const put_back = try makeUndoEsp(tmp.dir);

    var top_level: ScriptedTopLevel = .{ .exchange_error = error.DeviceBusy };
    const run = try carryOutUndoScripted(arena, tmp.dir, &top_level, &put_back);
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: could not exchange /@ and /@.old: in use, put back /boot/vmlinuz-6.18.67_1 and " ++
            "/boot/initramfs-6.18.67_1.img already, /boot/EFI/limine/limine.conf is unchanged and /@ and /@.old are as they were, " ++
            "run 'limen rollback --undo' again\n",
        run.err,
    );
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old initramfs", try tmp.dir.readFile(io, "initramfs-6.18.67_1.img", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try tmp.dir.access(io, rollback_marker.path, .{});
}

test "an undo that cannot delete the rollback marker keeps the exchange and reports the run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const put_back = try makeUndoEsp(tmp.dir);
    try tmp.dir.deleteFile(io, rollback_marker.path);
    try tmp.dir.createDirPath(io, rollback_marker.path ++ "/in-the-way");

    var top_level: ScriptedTopLevel = .{};
    const run = try carryOutUndoScripted(arena, tmp.dir, &top_level, put_back[0..1]);
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: /@ is the root that was /@.old, and /@.old is the root it replaced\n" ++
            "limen: put back /boot/vmlinuz-6.18.67_1 from the store\n" ++
            "limen: kernel 6.18.67_1 is the default, no other kernels\n" ++
            "limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old\n" ++
            "limen: reboot into the Linux entry, then run 'limen rollback --finish' to delete /@.old\n",
        run.out,
    );
    try testing.expectEqualStrings("limen: /@ and /@.old are exchanged, but could not delete /boot/limen/rollback: is a directory\n", run.err);
    try testing.expectEqualStrings(
        "error: /@ and /@.old are exchanged, but could not delete /boot/limen/rollback: is a directory " ++
            "(exchanged /@ and /@.old, put back 1 file, default 6.18.67_1, 0 other, 0 EFI updated, limine.conf updated)",
        run.log,
    );
    try testing.expectEqual(1, top_level.exchanges);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "an undo syncs once more after a failed sync of the exchange" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const put_back = try makeUndoEsp(tmp.dir);

    var top_level: ScriptedTopLevel = .{ .sync_errors = &.{error.FileSystem} };
    const run = try carryOutUndoScripted(arena, tmp.dir, &top_level, &put_back);
    try testing.expectEqual(Exit.ok, run.exit);
    try testing.expectEqualStrings("", run.err);
    try testing.expectEqualStrings(
        "limen: /@ is the root that was /@.old, and /@.old is the root it replaced\n" ++
            "limen: put back /boot/vmlinuz-6.18.67_1 and /boot/initramfs-6.18.67_1.img from the store\n" ++
            "limen: kernel 6.18.67_1 is the default, no other kernels\n" ++
            "limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old\n" ++
            "limen: reboot into the Linux entry, then run 'limen rollback --finish' to delete /@.old\n",
        run.out,
    );
    try testing.expectEqual(1, top_level.exchanges);
    try testing.expectEqual(2, top_level.syncs);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, rollback_marker.path, .{}));
}

test "an undo whose exchange two syncs refuse exchanges the names back or says they may be either way" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const cause = "limen: could not sync the btrfs file system: file system error, put back /boot/vmlinuz-6.18.67_1 and " ++
        "/boot/initramfs-6.18.67_1.img already";
    const cases = [_]struct { sync_errors: []const ?anyerror, message: []const u8, syncs: usize }{
        .{
            .sync_errors = &.{ error.FileSystem, error.FileSystem },
            .message = cause ++ ", /boot/EFI/limine/limine.conf is unchanged and /@ and /@.old are as they were, run " ++
                "'limen rollback --undo' again\n",
            .syncs = 3,
        },
        .{
            .sync_errors = &.{ error.FileSystem, error.FileSystem, error.FileSystem },
            .message = cause ++ ", /boot/EFI/limine/limine.conf is unchanged and /@ and /@.old are as they were, run " ++
                "'limen rollback --undo' again\n",
            .syncs = 4,
        },
        .{
            .sync_errors = &.{ error.FileSystem, error.FileSystem, error.ReadOnlyFileSystem, error.ReadOnlyFileSystem },
            .message = cause ++ ", and could not exchange them back: read-only file system, the file system may not have " ++
                "kept the exchange, so /@ and /@.old are exchanged or as they were after the reboot, boot a snapshot entry " ++
                "and run 'limen rollback --undo', which renders the kernels for whichever root is /@ then\n",
            .syncs = 4,
        },
    };
    for (cases) |c| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const put_back = try makeUndoEsp(tmp.dir);
        var top_level: ScriptedTopLevel = .{ .sync_errors = c.sync_errors };
        const run = try carryOutUndoScripted(arena, tmp.dir, &top_level, &put_back);
        try testing.expectEqual(Exit.failure, run.exit);
        try testing.expectEqualStrings(c.message, run.err);
        try testing.expectEqualStrings("", run.out);
        try testing.expectEqual(2, top_level.exchanges);
        try testing.expectEqual(c.syncs, top_level.syncs);
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
        try tmp.dir.access(io, rollback_marker.path, .{});
    }
}

test "an undo whose exchange a second sync confirmed says to run it twice when the names cannot go back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const put_back = try makeUndoEsp(tmp.dir);
    try tmp.dir.createDirPath(io, "limine.conf.old/in-the-way");

    var top_level: ScriptedTopLevel = .{
        .sync_errors = &.{ error.FileSystem, null, error.ReadOnlyFileSystem, error.ReadOnlyFileSystem },
    };
    const run = try carryOutUndoScripted(arena, tmp.dir, &top_level, &put_back);
    try testing.expectEqual(Exit.failure, run.exit);
    try testing.expectEqualStrings(
        "limen: could not write /boot/EFI/limine/limine.conf.old: is a directory, put back /boot/vmlinuz-6.18.67_1 and " ++
            "/boot/initramfs-6.18.67_1.img already, and could not exchange them back: read-only file system, /@ and " ++
            "/@.old stay exchanged while /boot/EFI/limine/limine.conf is not updated, run 'limen rollback --undo' twice\n",
        run.err,
    );
    try testing.expectEqualStrings("", run.out);
    try testing.expectEqual(2, top_level.exchanges);
    try testing.expectEqual(4, top_level.syncs);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try tmp.dir.access(io, rollback_marker.path, .{});
}

test "finishing names every deleted file and the old root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target: state.Target = .{ .root = undefined, .root_display = "", .esp = undefined, .esp_display = "/boot", .conf = null };
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const kernels = [_]layout.Kernel{
        .{
            .version = "6.18.67_1",
            .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 1 },
            .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 1 },
        },
        .{ .version = "6.18.66_1", .vmlinuz = .{ .name = "vmlinuz-6.18.66_1", .size = 1 }, .initramfs = null },
    };

    const kernel_lines = "limen: deleted /boot/vmlinuz-6.18.67_1 and /boot/initramfs-6.18.67_1.img (no modules for 6.18.67_1)\n" ++
        "limen: deleted /boot/vmlinuz-6.18.66_1 (no modules for 6.18.66_1)\n";
    const all = try finishPrefaces(arena, target, names, &kernels, true);
    try testing.expectEqualStrings(
        "limen: would delete /boot/vmlinuz-6.18.67_1 and /boot/initramfs-6.18.67_1.img (no modules for 6.18.67_1)\n" ++
            "limen: would delete /boot/vmlinuz-6.18.66_1 (no modules for 6.18.66_1)\n" ++
            "limen: would delete the old root /@.old\n",
        all.preface.planned,
    );
    try testing.expectEqualStrings(kernel_lines ++ "limen: deleted the old root /@.old\n", all.preface.done);
    try testing.expectEqualStrings("deleted vmlinuz-6.18.67_1, initramfs-6.18.67_1.img, vmlinuz-6.18.66_1 and the old root /@.old", all.preface.log);
    try testing.expectEqualStrings("'limen rollback --finish'", all.preface.again);
    try testing.expectEqualStrings(kernel_lines, all.old_root_kept.done);
    try testing.expectEqualStrings("deleted vmlinuz-6.18.67_1, initramfs-6.18.67_1.img and vmlinuz-6.18.66_1", all.old_root_kept.log);
    try testing.expectEqualStrings("deleted vmlinuz-6.18.66_1", (try finishPrefaces(arena, target, names, kernels[1..], false)).preface.log);

    const root_only = try finishPrefaces(arena, target, names, &.{}, true);
    try testing.expectEqualStrings("deleted the old root /@.old", root_only.preface.log);
    try testing.expectEqualStrings("", root_only.old_root_kept.done);
    try testing.expectEqualStrings("", root_only.old_root_kept.log);

    const nothing = (try finishPrefaces(arena, target, names, &.{}, false)).preface;
    try testing.expectEqualStrings("limen: nothing to finish\n", nothing.planned);
    try testing.expectEqualStrings("limen: nothing to finish\n", nothing.done);
    try testing.expectEqualStrings("nothing to finish", nothing.log);
    try testing.expectEqualStrings("'limen rollback --finish'", nothing.again);
}

test "an old root that cannot be deleted leaves the changes on the ESP reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz-6.18.67_1", .data = "kernel" });
    try tmp.dir.writeFile(io, .{ .sub_path = "initramfs-6.18.67_1.img", .data = "initramfs" });
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = io,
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
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = conf };
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    const kernels = [_]layout.Kernel{.{
        .version = "6.18.60_1",
        .vmlinuz = .{ .name = "vmlinuz-6.18.60_1", .size = 1 },
        .initramfs = .{ .name = "initramfs-6.18.60_1.img", .size = 1 },
    }};
    const skipped = [_]layout.Kernel{.{
        .version = "6.18.67_1",
        .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 6 },
        .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 9 },
    }};
    const drops = [_]snapshots.Drop{.{ .num = 3, .reason = .reserve }};
    const checked: FinishChecked = .{
        .names = names,
        .delete_old = true,
        .planned = .{
            .input = .{ .conf_text = "old\n", .macro_name = "CMDLINE", .title = "", .discovery = .{ .kernels = &kernels, .skipped = &.{} }, .efi = &.{} },
            .plan = .{
                .efi_updates = &.{},
                .current_conf = "old\n",
                .new_conf = "new\n",
                .kernels = &kernels,
                .skipped = &.{},
                .esp_deletes = &.{ "vmlinuz-6.18.67_1", "initramfs-6.18.67_1.img" },
                .record_deletes = &.{3},
                .drops = &drops,
                .snapshot_entries = .{ .kept = &.{}, .unrendered = &.{}, .rendered = 0, .freed_bytes = 0 },
            },
            .largest = .{ .vmlinuz = 1, .initramfs = 1 },
            .records_planned = true,
            .deleted_kernels = &skipped,
        },
        .prefaces = try finishPrefaces(arena, target, names, &skipped, true),
    };
    var top_level: ScriptedTopLevel = .{ .destroy_error = error.DeviceBusy };
    var outcome: Outcome = .{};

    try testing.expectEqual(Exit.failure, carryOutFinish(&ctx, target, conf, &top_level, checked, &outcome));
    try testing.expectEqualStrings(
        "limen: deleted /boot/vmlinuz-6.18.67_1 and /boot/initramfs-6.18.67_1.img (no modules for 6.18.67_1)\n" ++
            "limen: kernel 6.18.60_1 is the default, no other kernels\n" ++
            "limen: dropped the entry of snapshot 3: below the space reserve\n" ++
            "limen: dropped 1 (below the space reserve)\n" ++
            "limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old\n",
        out.written(),
    );
    try testing.expectEqualStrings(
        "limen: could not delete the old root /@.old: in use, run 'limen rollback --finish' again to delete it\n",
        err.written(),
    );
    try testing.expectEqualStrings(
        "error: could not delete the old root /@.old: in use, run 'limen rollback --finish' again to delete it " ++
            "(deleted vmlinuz-6.18.67_1 and initramfs-6.18.67_1.img, default 6.18.60_1, 0 other, 0 EFI updated, " ++
            "limine.conf updated, 0 snapshot entries, dropped 3)",
        outcome.text,
    );
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "vmlinuz-6.18.67_1", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "initramfs-6.18.67_1.img", .{}));
}

test "the problems no golden case reaches read as the spec words them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = undefined,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &out.writer,
    };
    const names: rollback_mod.Names = .{ .root = "/@", .old = "/@.old" };
    try testing.expectEqualStrings("/@ is not a subvolume of the btrfs file system", describe(&ctx, .{ .not_subvolume = "/@" }));
    try testing.expectEqualStrings("no rollback to undo, /@.old does not exist", describe(&ctx, .{ .no_old = "/@.old" }));
    try testing.expectEqualStrings(
        "/@.old/var/lib/machines is a subvolume, move it into /@ or delete it",
        describe(&ctx, .{ .nested_in_old = .{ .nested = &.{"/@.old/var/lib/machines"}, .root = "/@" } }),
    );
    try testing.expectEqualStrings(
        "/@.old/a and /@.old/b are subvolumes, move them into /@ or delete them",
        describe(&ctx, .{ .nested_in_old = .{ .nested = &.{ "/@.old/a", "/@.old/b" }, .root = "/@" } }),
    );
    try testing.expectEqualStrings(
        "/@.old/a, /@.old/b and /@.old/c are subvolumes, move them into /@ or delete them",
        describe(&ctx, .{ .nested_in_old = .{ .nested = &.{ "/@.old/a", "/@.old/b", "/@.old/c" }, .root = "/@" } }),
    );
    try testing.expectEqualStrings(
        "/@.old is the default subvolume of the file system, make /@ the default first with 'btrfs subvolume set-default /'",
        describe(&ctx, .{ .old_is_default = names }),
    );
}

test "leftoverOld: only as root, on the running system, in a normal boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "limine.conf",
        .data = "${CMDLINE}=root=UUID=abc rootflags=subvol=/@ rw quiet\n\n# BEGIN limen kernels\n# END limen kernels\n",
    });
    const conf: state.Conf = .{ .dir = tmp.dir, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf", .esp_path = "EFI/limine/limine.conf" };
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = conf };
    const live: snapshots.Live = .{
        .mountinfo = "28 1 0:26 /@ / rw - btrfs /dev/vda3 rw,subvol=/@\n",
        .cmdline = "root=UUID=abc rootflags=subvol=/@ rw quiet\n",
    };
    const normal: snapshots.Environment = .{ .support = .{ .active = .{ .subvol_prefix = "/@snapshots" } }, .booted = .normal };
    const replaced: snapshots.Environment = .{ .support = normal.support, .booted = .{ .replaced_root = "/@.old" } };
    const both: rollback_mod.Top = .{ .subvolumes = &.{ .{ .path = "/@", .id = 262 }, .{ .path = "/@.old", .id = 256 } } };
    const only_root: rollback_mod.Top = .{ .subvolumes = &.{.{ .path = "/@", .id = 262 }} };

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    var ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .live = live,
        .top_level_override = .{ .top = both, .dir = tmp.dir },
    };
    try testing.expectEqualDeep(Leftover{ .exists = "/@.old" }, try leftoverOld(&ctx, target, normal));
    try testing.expectEqualDeep(Leftover.none, try leftoverOld(&ctx, target, replaced));
    const in_snapshot: snapshots.Environment = .{ .support = normal.support, .booted = .{ .snapshot = 12 } };
    try testing.expectEqualDeep(Leftover.none, try leftoverOld(&ctx, target, in_snapshot));

    ctx.privileged = false;
    try testing.expectEqualDeep(Leftover.none, try leftoverOld(&ctx, target, normal));
    ctx.privileged = true;

    ctx.root_display = "/mnt";
    try testing.expectEqualDeep(Leftover.none, try leftoverOld(&ctx, target, normal));
    ctx.root_display = "";

    ctx.top_level_override = .{ .top = only_root, .dir = tmp.dir };
    try testing.expectEqualDeep(Leftover.none, try leftoverOld(&ctx, target, normal));
}

/// Asks the question of a rollback to snapshot 12 whose plan renders one kernel.
fn askRollbackTo12(ctx: *const Context, outcome: *Outcome) ?Exit {
    const conf: state.Conf = .{ .dir = undefined, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf", .esp_path = "EFI/limine/limine.conf" };
    const target: state.Target = .{ .root = undefined, .root_display = "", .esp = undefined, .esp_display = "/boot", .conf = conf };
    const kernels = [_]layout.Kernel{.{
        .version = "6.18.60_1",
        .vmlinuz = .{ .name = "vmlinuz-6.18.60_1", .size = 6 },
        .initramfs = .{ .name = "initramfs-6.18.60_1.img", .size = 9 },
    }};
    const input: plan_mod.SyncInput = .{ .conf_text = "old\n", .macro_name = "CMDLINE", .title = "Linux", .discovery = .{ .kernels = &kernels, .skipped = &.{} }, .efi = &.{} };
    const plan: plan_mod.Plan = .{ .efi_updates = &.{}, .current_conf = "old\n", .new_conf = "new\n", .kernels = &kernels, .skipped = &.{} };
    var preface: report.Preface = .{};
    return ask(ctx, target, input, plan, &preface, .{ .text = "roll back to snapshot 12?", .action = "roll back" }, outcome);
}

/// A buffered writer, as stderr is, that passes on to `sink` only what it drains.
const DrainingWriter = struct {
    sink: *Io.Writer,
    writer: Io.Writer,

    fn init(sink: *Io.Writer, buffer: []u8) DrainingWriter {
        return .{ .sink = sink, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *DrainingWriter = @alignCast(@fieldParentPtr("writer", w));
        return w.consume(try self.sink.writeSplatHeader(w.buffered(), data, splat));
    }
};

/// A terminal that answers y once `shown` ends with the question and `shown_out` holds the plan, and fails the read
/// before that.
const AnsweringTerminal = struct {
    shown: *Io.Writer.Allocating,
    shown_out: *Io.Writer.Allocating,
    reader: Io.Reader,

    fn init(shown: *Io.Writer.Allocating, shown_out: *Io.Writer.Allocating, buffer: []u8) AnsweringTerminal {
        return .{ .shown = shown, .shown_out = shown_out, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *AnsweringTerminal = @alignCast(@fieldParentPtr("reader", r));
        if (!std.mem.endsWith(u8, self.shown.written(), "limen: roll back to snapshot 12? [y/N] ")) return error.ReadFailed;
        if (std.mem.indexOf(u8, self.shown_out.written(), "6.18.60_1") == null) return error.ReadFailed;
        const answer = limit.sliceConst("y\n");
        try w.writeAll(answer);
        return answer.len;
    }
};

test "ask shows the question before it waits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var shown: Io.Writer.Allocating = .init(arena);
    var err_buffer: [1024]u8 = undefined;
    var err: DrainingWriter = .init(&shown.writer, &err_buffer);
    var shown_out: Io.Writer.Allocating = .init(arena);
    var out_buffer: [1024]u8 = undefined;
    var out: DrainingWriter = .init(&shown_out.writer, &out_buffer);
    var answer_buffer: [16]u8 = undefined;
    var terminal: AnsweringTerminal = .init(&shown, &shown_out, &answer_buffer);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = undefined,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .confirm = .{ .ask = &terminal.reader },
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(@as(?Exit, null), askRollbackTo12(&ctx, &outcome));
}

test "ask refuses without a terminal with exit 2" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = undefined,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .confirm = .no_terminal,
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(@as(?Exit, .usage), askRollbackTo12(&ctx, &outcome));
    try testing.expectEqualStrings("limen: stdin is not a terminal, add --yes to roll back without asking, nothing was changed\n", err.written());
    try testing.expectEqualStrings("", out.written());
}

test "ask discards the rest of a too long answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    var input_buffer: [16]u8 = undefined;
    const long_answer: [300]u8 = @splat('y');
    var typed: TypedLine = .init(try std.mem.concat(arena, u8, &.{ &long_answer, "\nrest" }), &input_buffer);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = undefined,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .confirm = .{ .ask = &typed.reader },
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(@as(?Exit, .failure), askRollbackTo12(&ctx, &outcome));
    try testing.expect(std.mem.endsWith(u8, err.written(), "limen: not confirmed, nothing was changed\n"));
    try testing.expectEqualStrings("rest", try typed.reader.allocRemaining(arena, .unlimited));
}

/// A reader that hands out `text` in chunks of at most its buffer size.
const TypedLine = struct {
    text: []const u8,
    reader: Io.Reader,

    fn init(text: []const u8, buffer: []u8) TypedLine {
        return .{ .text = text, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *TypedLine = @alignCast(@fieldParentPtr("reader", r));
        if (self.text.len == 0) return error.EndOfStream;
        const chunk = limit.sliceConst(self.text[0..@min(self.text.len, 16)]);
        try w.writeAll(chunk);
        self.text = self.text[chunk.len..];
        return chunk.len;
    }
};

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const commands = @import("commands.zig");
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const Outcome = context.Outcome;
const execute = @import("execute.zig");
const layout = @import("layout.zig");
const list_mod = @import("list.zig");
const report = @import("report.zig");
const restore = @import("restore.zig");
const snapshots = @import("snapshots.zig");
const state = @import("state.zig");
const store = @import("store.zig");
const reason = @import("reason.zig").reason;

pub fn restoreKernels(ctx: *const Context, num: u32, force: bool) Exit {
    const job: RestoreJob = .{ .num = num, .force = force };
    return commands.runLocked(ctx, .interactive, "restore-kernels", .any, job);
}

const RestoreJob = struct {
    num: u32,
    force: bool,

    pub fn run(self: RestoreJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        if (env.booted == .normal and ctx.live != null) {
            return outcome.refuse(ctx, .interactive, "restore-kernels runs in a snapshot boot, to roll back from this boot run 'limen rollback {d}', nothing was changed", .{self.num});
        }
        // A rollback that failed after its marker leaves this run to finish it, which keeps what the marker lists.
        const planned = readAndPlanRestore(ctx, target, conf, env, self.num, self.force, .listed, outcome) orelse return .failure;
        const preface = restorePreface(ctx.arena, target, self.num, planned) catch return report.failOutOfMemory(ctx, outcome);

        if (ctx.dry_run) return report.finish(ctx, target, conf, planned.sync_input, .{ .vmlinuz = 0, .initramfs = 0 }, planned.plan, preface, outcome);
        var prepared = report.prepareBinaries(ctx, target, planned.plan, outcome) orelse return .failure;
        defer prepared.discard(ctx.io);
        // limine.conf may only name files that exist (invariant 12.1.3), so the copies land before it is written.
        var failure: execute.Failure = undefined;
        execute.restoreFiles(ctx.io, ctx.arena, target, planned.copies, planned.keeps, &failure) catch
            return failCopy(ctx, target, conf, planned.copies, failure, outcome);
        report.explain(ctx, target, conf, planned.sync_input, .{ .vmlinuz = 0, .initramfs = 0 }, planned.plan);
        return report.finishPrepared(ctx, target, conf, planned.sync_input, planned.plan, &prepared, preface, outcome);
    }
};

/// Reads what restoring snapshot `num` needs and plans it, after failing the run when it cannot. The rollback marker
/// is read only for `keep = .listed`.
pub fn readAndPlanRestore(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    env: snapshots.Environment,
    num: u32,
    force: bool,
    keep: restore.Keep,
    outcome: *Outcome,
) ?restore.Restore {
    var read_failure: state.ReadFailure = undefined;
    var input = state.readRestoreInput(ctx.io, ctx.arena, target, conf, ctx.config, num, ctx.space_override, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    input.force = force;
    input.keep = keep;
    if (keep == .listed) {
        const marker = state.readMarker(ctx.io, ctx.arena, target, &read_failure) catch |err| {
            _ = report.failRead(ctx, outcome, err, read_failure);
            return null;
        };
        input.marker = marker orelse &.{};
    }
    var copies = switch (restore.planCopies(ctx.arena, input) catch return failOutOfMemory(ctx, outcome)) {
        .ok => |copies| copies,
        .problem => |problem| return failProblem(ctx, target, conf, env, num, problem, outcome),
    };
    copies.kernels.kernel_store = commands.readKernelStoreAfter(ctx, target, copies.kernels, copies.copies, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    return switch (restore.planRestore(ctx.arena, input, copies) catch return failOutOfMemory(ctx, outcome)) {
        .ok => |planned| planned,
        .problem => |problem| failProblem(ctx, target, conf, env, num, problem, outcome),
    };
}

fn failOutOfMemory(ctx: *const Context, outcome: *Outcome) ?restore.Restore {
    _ = report.failOutOfMemory(ctx, outcome);
    return null;
}

fn failProblem(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    env: snapshots.Environment,
    num: u32,
    problem: restore.Problem,
    outcome: *Outcome,
) ?restore.Restore {
    const why = describeProblem(ctx, target, conf, env, num, problem) catch return failOutOfMemory(ctx, outcome);
    _ = outcome.fail(ctx, "{s}, nothing was changed", .{why});
    return null;
}

/// The display paths of files in the ESP root, joined as "A and B".
pub fn joinFiles(arena: Allocator, target: state.Target, names: []const []const u8) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, i| {
        if (i > 0) try text.appendSlice(arena, " and ");
        try text.appendSlice(arena, try state.espDisplayPath(arena, target, name));
    }
    return text.items;
}

pub fn joinCopies(arena: Allocator, target: state.Target, copies: []const restore.Copy) Allocator.Error![]const u8 {
    const names = try arena.alloc([]const u8, copies.len);
    for (copies, names) |copy, *name| name.* = copy.name;
    return joinFiles(arena, target, names);
}

/// The part of a failure message that names the files, joined as by `joinFiles`, which the run restored before it
/// failed. Empty when it restored none.
pub fn restoredAlready(arena: Allocator, restored: []const u8) Allocator.Error![]const u8 {
    if (restored.len == 0) return "";
    return std.fmt.allocPrint(arena, ", restored {s} already", .{restored});
}

/// The line naming the files that a run keeps in the store, empty when it keeps none. `verb` is "kept" or
/// "would keep".
pub fn keptLine(arena: Allocator, target: state.Target, verb: []const u8, keeps: []const restore.Kept) Allocator.Error![]const u8 {
    if (keeps.len == 0) return "";
    const names = try arena.alloc([]const u8, keeps.len);
    for (keeps, names) |kept, *name| name.* = kept.name;
    return std.fmt.allocPrint(arena, "limen: {s} {s} in the store for rollback --undo\n", .{ verb, try joinFiles(arena, target, names) });
}

/// The part of a log line that counts the kept files, empty when there are none.
pub fn keptLog(arena: Allocator, count: usize) Allocator.Error![]const u8 {
    if (count == 0) return "";
    return std.fmt.allocPrint(arena, ", kept {d} {s}", .{ count, if (count == 1) "file" else "files" });
}

/// The line naming the ESP files that already hold snapshot `num`'s copy, empty when there are none.
pub fn alreadyMatching(arena: Allocator, target: state.Target, num: u32, matching: []const []const u8) Allocator.Error![]const u8 {
    if (matching.len == 0) return "";
    return std.fmt.allocPrint(arena, "limen: {s} {s} snapshot {d}\n", .{
        try joinFiles(arena, target, matching),
        if (matching.len == 1) "already matches" else "already match",
        num,
    });
}

fn restorePreface(arena: Allocator, target: state.Target, num: u32, planned: restore.Restore) Allocator.Error!report.Preface {
    const already = try alreadyMatching(arena, target, num, planned.matching);
    const copies = planned.copies;
    const log = try std.fmt.allocPrint(arena, "restored {d} ({d} {s}){s}", .{
        num,
        copies.len,
        if (copies.len == 1) "file" else "files",
        try keptLog(arena, planned.keeps.len),
    });
    if (copies.len == 0) return .{ .planned = already, .done = already, .log = log };

    const restored = try joinCopies(arena, target, copies);
    return .{
        .planned = try std.fmt.allocPrint(arena, "{s}limen: would restore {s} from snapshot {d}\n{s}", .{
            try keptLine(arena, target, "would keep", planned.keeps),
            restored,
            num,
            already,
        }),
        .done = try std.fmt.allocPrint(arena, "{s}limen: restored {s} from snapshot {d}\n{s}", .{
            try keptLine(arena, target, "kept", planned.keeps),
            restored,
            num,
            already,
        }),
        .log = log,
        .failure_suffix = try restoredAlready(arena, restored),
        .again = try std.fmt.allocPrint(arena, ", run limen restore-kernels {d} again", .{num}),
    };
}

pub fn describeProblem(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    env: snapshots.Environment,
    num: u32,
    problem: restore.Problem,
) Allocator.Error![]const u8 {
    const arena = ctx.arena;
    return switch (problem) {
        .conf => |conf_problem| report.describeProblem(ctx, conf_problem, conf.display),
        .root_subvolume => |naming| report.describeRootSubvolume(arena, ctx.config.cmdline_macro, conf.display, naming, try rootSubvolumePath(ctx, env)),
        .no_record => std.fmt.allocPrint(arena, "snapshot {d} has no stored kernel, {s} does not exist", .{ num, try recordDisplay(arena, target, num) }),
        .unusable_kernel_name => |kernel| std.fmt.allocPrint(arena, "{s} names the kernel '{s}', which is no file name in {s}", .{
            try recordDisplay(arena, target, num),
            kernel,
            target.esp_display,
        }),
        .no_modules => |kernel| std.fmt.allocPrint(
            arena,
            "snapshot {d} has no modules for its stored kernel {s}, the record belongs to an older snapshot with the same number",
            .{ num, kernel },
        ),
        .no_package => |kernel| std.fmt.allocPrint(
            arena,
            "snapshot {d} names no package for its stored kernel {s} in {s}/{d}/{s}/{s}/{s}/pkgbase",
            .{ num, kernel, std.mem.trimEnd(u8, ctx.config.snapshots_dir, "/"), num, snapshots.snapshot_leaf, layout.modules_dir, kernel },
        ),
        .store_file_missing => |name| std.fmt.allocPrint(arena, "the store file {s} of snapshot {d} is missing", .{
            try state.espDisplayPath(arena, target, try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, name })),
            num,
        }),
        .differs => |name| std.fmt.allocPrint(arena, "{s} differs from snapshot {d}'s, re-run with --force to replace it", .{
            try state.espDisplayPath(arena, target, name),
            num,
        }),
        .no_space => |space| describeShortfall(arena, target, num, space.needed - space.free),
        .no_kernels => std.fmt.allocPrint(arena, "no kernels with modules in {s}", .{target.esp_display}),
        .binaries => |refusal| report.describeBinariesRefusal(arena, target, refusal),
        .kernel_copies_refused => |refused| report.describeKernelCopiesRefusal(ctx, target, refused),
    };
}

// Only a normal boot mounts the root subvolume as `/`. A snapshot boot mounts the overlay or the snapshot itself,
// which is the wrong path to suggest.
fn rootSubvolumePath(ctx: *const Context, env: snapshots.Environment) Allocator.Error![]const u8 {
    if (env.booted != .normal) return report.root_subvolume_placeholder;
    return (try report.liveBtrfsRoot(ctx.arena, ctx.live)) orelse report.root_subvolume_placeholder;
}

fn recordDisplay(arena: Allocator, target: state.Target, num: u32) Allocator.Error![]const u8 {
    return state.espDisplayPath(arena, target, try std.fmt.allocPrint(arena, "{s}/{d}", .{ store.records_dir, num }));
}

fn describeShortfall(arena: Allocator, target: state.Target, num: u32, missing: u64) Allocator.Error![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    w.print("not enough space on {s} to restore snapshot {d}'s kernel: ", .{ target.esp_display, num }) catch return error.OutOfMemory;
    list_mod.formatSizeRoundedUp(w, missing) catch return error.OutOfMemory;
    w.writeAll(" short") catch return error.OutOfMemory;
    return text.written();
}

fn failCopy(ctx: *const Context, target: state.Target, conf: state.Conf, copies: []const restore.Copy, failure: execute.Failure, outcome: *Outcome) Exit {
    const why = reason(failure.err);
    const what: report.FileFailure = .{ .path = failure.path, .verb = if (failure.keeping) .keep else .restore, .renamed = failure.renamed };
    const where = if (failure.keeping) " in the store" else "";
    if (failure.restored == 0 and failure.kept == 0) return outcome.fail(ctx, "could not {f}{s}: {s}, nothing was changed", .{ what, where, why });
    const restored = joinCopies(ctx.arena, target, copies[0..failure.restoredBefore()]) catch "";
    const already = restoredAlready(ctx.arena, restored) catch "";
    return outcome.fail(ctx, "could not {f}{s}: {s}{s}, {s} is unchanged", .{ what, where, why, already, conf.display });
}

const testing = std.testing;

fn expectFailCopy(failure_path: []const u8, restored: usize, renamed: bool, expected: []const u8) !void {
    try expectFailure(.{ .path = failure_path, .restored = restored, .renamed = renamed }, expected);
}

fn expectFailKeep(failure_path: []const u8, restored: usize, kept: usize, renamed: bool, expected: []const u8) !void {
    try expectFailure(.{ .path = failure_path, .restored = restored, .kept = kept, .keeping = true, .renamed = renamed }, expected);
}

/// What a failed restore of the two files of kernel 6.18.67_1 did before it failed.
const Steps = struct { path: []const u8, restored: usize, kept: usize = 0, keeping: bool = false, renamed: bool };

fn expectFailure(steps: Steps, expected: []const u8) !void {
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
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = conf };
    const digest: @FieldType(restore.Copy, "digest") = @splat('0');
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-6.18.67_1", .digest = digest, .size = 1, .replaced = null },
        .{ .name = "initramfs-6.18.67_1.img", .digest = digest, .size = 1, .replaced = null },
    };
    const failure: execute.Failure = .{
        .path = steps.path,
        .err = error.InputOutput,
        .conf_replaced = false,
        .efi_written = 0,
        .deleting = false,
        .syncing = false,
        .interim = false,
        .restored = steps.restored,
        .kept = steps.kept,
        .keeping = steps.keeping,
        .renamed = steps.renamed,
    };
    var outcome: Outcome = .{};
    try testing.expectEqual(Exit.failure, failCopy(&ctx, target, conf, &copies, failure, &outcome));
    try testing.expectEqualStrings(expected, err.written());
}

test "a sync after a restored copy was renamed is not reported as an unchanged run" {
    try expectFailCopy(
        "/boot/vmlinuz-6.18.67_1",
        1,
        true,
        "limen: could not sync /boot/vmlinuz-6.18.67_1 after restoring it: input/output error, /boot/EFI/limine/limine.conf is unchanged\n",
    );
    try expectFailCopy(
        "/boot/initramfs-6.18.67_1.img",
        2,
        true,
        "limen: could not sync /boot/initramfs-6.18.67_1.img after restoring it: input/output error, restored /boot/vmlinuz-6.18.67_1 already, /boot/EFI/limine/limine.conf is unchanged\n",
    );
}

test "a keep that fails says whether it changed anything" {
    try expectFailKeep("/boot/vmlinuz-6.18.67_1", 0, 0, false, "limen: could not keep /boot/vmlinuz-6.18.67_1 in the store: input/output error, nothing was changed\n");
    try expectFailKeep(
        "/boot/vmlinuz-6.18.67_1",
        0,
        1,
        true,
        "limen: could not sync /boot/vmlinuz-6.18.67_1 after keeping it in the store: input/output error, " ++
            "/boot/EFI/limine/limine.conf is unchanged\n",
    );
    try expectFailKeep(
        "/boot/initramfs-6.18.67_1.img",
        1,
        1,
        false,
        "limen: could not keep /boot/initramfs-6.18.67_1.img in the store: input/output error, restored " ++
            "/boot/vmlinuz-6.18.67_1 already, /boot/EFI/limine/limine.conf is unchanged\n",
    );
}

test "a copy that was not renamed names the ones restored before it" {
    try expectFailCopy(
        "/boot/initramfs-6.18.67_1.img",
        1,
        false,
        "limen: could not restore /boot/initramfs-6.18.67_1.img: input/output error, restored /boot/vmlinuz-6.18.67_1 already, /boot/EFI/limine/limine.conf is unchanged\n",
    );
    try expectFailCopy(
        "/boot/vmlinuz-6.18.67_1",
        0,
        false,
        "limen: could not restore /boot/vmlinuz-6.18.67_1: input/output error, nothing was changed\n",
    );
}

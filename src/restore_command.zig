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
        const planned = readAndPlanRestore(ctx, target, conf, env, self.num, self.force, outcome) orelse return .failure;
        const preface = restorePreface(ctx.arena, target, self.num, planned) catch return report.failOutOfMemory(ctx, outcome);

        // limine.conf may only name files that exist (invariant 12.1.3), so the copies land before report.finish
        // writes it.
        if (!ctx.dry_run) {
            var failure: execute.Failure = undefined;
            execute.restoreFiles(ctx.io, ctx.arena, target, planned.copies, &failure) catch
                return failCopy(ctx, target, conf, planned.copies, failure, outcome);
        }
        return report.finish(ctx, target, conf, planned.sync_input, .{ .vmlinuz = 0, .initramfs = 0 }, planned.plan, preface, outcome);
    }
};

/// Whether the kernels are named after their package, which `command` cannot restore yet, after failing the run when
/// they are or when the layout cannot be read.
pub fn refusesPackageNamedKernels(ctx: *const Context, target: state.Target, command: []const u8, outcome: *Outcome) bool {
    var read_failure: state.ReadFailure = undefined;
    const input = state.readLayoutInput(ctx.io, ctx.arena, target, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return true;
    };
    if (layout.variant(input) != .pkgbase) return false;
    _ = outcome.refuse(ctx, .interactive, "{s} does not support kernels named after their package yet, nothing was changed", .{command});
    return true;
}

/// Reads what restoring snapshot `num` needs and plans it, after failing the run when it cannot.
pub fn readAndPlanRestore(
    ctx: *const Context,
    target: state.Target,
    conf: state.Conf,
    env: snapshots.Environment,
    num: u32,
    force: bool,
    outcome: *Outcome,
) ?restore.Restore {
    var read_failure: state.ReadFailure = undefined;
    var input = state.readRestoreInput(ctx.io, ctx.arena, target, conf, ctx.config, num, ctx.space_override, &read_failure) catch |err| {
        _ = report.failRead(ctx, outcome, err, read_failure);
        return null;
    };
    input.force = force;
    const result = restore.planRestore(ctx.arena, input) catch {
        _ = report.failOutOfMemory(ctx, outcome);
        return null;
    };
    switch (result) {
        .ok => |planned| return planned,
        .problem => |problem| {
            const why = describeProblem(ctx, target, conf, env, num, problem) catch {
                _ = report.failOutOfMemory(ctx, outcome);
                return null;
            };
            _ = outcome.fail(ctx, "{s}, nothing was changed", .{why});
            return null;
        },
    }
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
    const log = try std.fmt.allocPrint(arena, "restored {d} ({d} {s})", .{ num, copies.len, if (copies.len == 1) "file" else "files" });
    if (copies.len == 0) return .{ .planned = already, .done = already, .log = log };

    const restored = try joinCopies(arena, target, copies);
    return .{
        .planned = try std.fmt.allocPrint(arena, "limen: would restore {s} from snapshot {d}\n{s}", .{ restored, num, already }),
        .done = try std.fmt.allocPrint(arena, "limen: restored {s} from snapshot {d}\n{s}", .{ restored, num, already }),
        .log = log,
        .failure_suffix = try restoredAlready(arena, restored),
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
    if (failure.restored == 0) return outcome.fail(ctx, "could not restore {s}: {s}, nothing was changed", .{ failure.path, why });
    const restored = joinCopies(ctx.arena, target, copies[0..failure.restoredBefore()]) catch "";
    const already = restoredAlready(ctx.arena, restored) catch "";
    const what: report.FileFailure = .{ .path = failure.path, .verb = .restore, .renamed = failure.renamed };
    return outcome.fail(ctx, "could not {f}: {s}{s}, {s} is unchanged", .{ what, why, already, conf.display });
}

const testing = std.testing;

fn expectFailCopy(failure_path: []const u8, restored: usize, renamed: bool, expected: []const u8) !void {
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
    const conf: state.Conf = .{ .dir = tmp.dir, .name = "limine.conf", .display = "/boot/EFI/limine/limine.conf" };
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/boot", .conf = conf };
    const digest: @FieldType(restore.Copy, "digest") = @splat('0');
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-6.18.67_1", .digest = digest, .size = 1, .replaces = false },
        .{ .name = "initramfs-6.18.67_1.img", .digest = digest, .size = 1, .replaces = false },
    };
    const failure: execute.Failure = .{
        .path = failure_path,
        .err = error.InputOutput,
        .conf_replaced = false,
        .efi_written = 0,
        .deleting = false,
        .syncing = false,
        .interim = false,
        .restored = restored,
        .renamed = renamed,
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

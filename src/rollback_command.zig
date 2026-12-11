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
const execute = @import("execute.zig");
const mountinfo = @import("mountinfo.zig");
const report = @import("report.zig");
const restore = @import("restore.zig");
const restore_command = @import("restore_command.zig");
const rollback_mod = @import("rollback.zig");
const snapshots = @import("snapshots.zig");
const state = @import("state.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");
const reason = @import("reason.zig").reason;

pub fn dispatch(ctx: *const Context, options: cli.Options) Exit {
    if (options.finish or options.undo) {
        const command = if (options.finish) "rollback --finish" else "rollback --undo";
        ctx.err.print("limen: '{s}' is not implemented yet\n", .{command}) catch {};
        return .failure;
    }
    return rollback(ctx, if (options.numbers.len > 0) options.numbers[0] else null);
}

pub fn rollback(ctx: *const Context, num: ?u32) Exit {
    const job: RollbackJob = .{ .num = num orelse switch (bootedSnapshot(ctx)) {
        .num => |booted| booted,
        .exit => |exit| return exit,
    } };
    return commands.runLocked(ctx, .interactive, "rollback", .not_replaced, job);
}

const BootedSnapshot = union(enum) { num: u32, exit: Exit };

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
        .normal, .replaced_root => "not booted into a snapshot, name one: limen rollback <N>",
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

        var read_failure: state.ReadFailure = undefined;
        var input = state.readRestoreInput(ctx.io, ctx.arena, target, conf, ctx.config, self.num, ctx.space_override, &read_failure) catch |err|
            return report.failRead(ctx, outcome, err, read_failure);
        // Rolling back is the deliberate act, so a kernel file that differs from the snapshot's is replaced.
        input.force = true;
        const result = restore.planRestore(ctx.arena, input) catch return report.failOutOfMemory(ctx, outcome);
        const planned = switch (result) {
            .ok => |planned| planned,
            .problem => |problem| {
                const why = restore_command.describeProblem(ctx, target, conf, env, self.num, problem) catch return report.failOutOfMemory(ctx, outcome);
                return outcome.fail(ctx, "{s}, nothing was changed", .{why});
            },
        };

        const root_names = rootNames(ctx, conf, planned.macro_value, outcome) orelse return .failure;
        const boot = bootOf(ctx, env) catch return report.failOutOfMemory(ctx, outcome);
        if (rollback_mod.rollbackBootProblem(root_names, subvol_prefix, boot)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});

        const snapshot_path = rollback_mod.snapshotPath(ctx.arena, subvol_prefix, self.num) catch return report.failOutOfMemory(ctx, outcome);
        const top_level = TopLevel.open(ctx, &.{ root_names.root, root_names.broken, snapshot_path }, &.{root_names.root}, outcome) orelse
            return .failure;
        defer top_level.close();
        if (rollback_mod.rollbackTopProblem(root_names, snapshot_path, top_level.top)) |problem|
            return outcome.fail(ctx, "{s}, nothing was changed", .{describe(ctx, problem)});
        const nested = rollback_mod.nestedIn(ctx.arena, top_level.top, root_names.root) catch return report.failOutOfMemory(ctx, outcome);
        for (nested) |path| {
            ctx.err.print("limen: warning: {s} is a subvolume, which snapshot {d} does not contain, it stays in {s}\n", .{
                path,
                self.num,
                root_names.broken,
            }) catch {};
        }

        const checked: Checked = .{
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
        return carryOut(ctx, target, conf, top_level, checked, outcome);
    }
};

fn carryOut(ctx: *const Context, target: state.Target, conf: state.Conf, top_level: TopLevel, checked: Checked, outcome: *Outcome) Exit {
    const io = ctx.io;
    const names = checked.names;
    const planned = checked.planned;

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
    top_level.snapshot(io, checked.snapshot_path, names.broken) catch |err|
        return outcome.fail(ctx, "could not copy {s} to {s}: {s}, nothing was changed", .{ checked.snapshot_path, names.broken, reason(err) });
    top_level.exchange(io, names) catch |err| return failExchange(ctx, top_level, names, err, outcome);

    top_level.syncFileSystem() catch |err|
        return outcome.fail(ctx, "could not sync the btrfs file system after exchanging {s} and {s}: {s}", .{ names.root, names.broken, reason(err) });
    execute.publishRestores(io, ctx.arena, target, planned.copies, staged, &failure) catch
        return failPublish(ctx, target, planned.copies, failure, outcome);
    execute.execute(io, ctx.arena, target, conf, planned.plan, &failure) catch
        return report.failExecution(ctx, target, conf, planned.sync_input, planned.plan, failure, checked.preface, outcome);

    const exit = report.printDone(ctx, target, conf, planned.sync_input, planned.plan, checked.preface, outcome);
    switch (checked.boot) {
        .snapshot => ctx.out.writeAll("limen: reboot into the first entry now\n") catch {},
        .normal, .replaced => ctx.out.print("limen: reboot into the first entry now, changes made before the reboot stay in {s}\n", .{names.broken}) catch {},
    }
    ctx.out.print("limen: once the system works, regenerate the initramfs of kernel {s} and run 'limen rollback --finish'\n", .{
        planned.plan.kernels[0].version,
    }) catch {};
    return exit;
}

fn failExchange(ctx: *const Context, top_level: TopLevel, names: rollback_mod.Names, err: anyerror, outcome: *Outcome) Exit {
    top_level.destroy(ctx.io, names.broken) catch |destroy_err| return outcome.fail(
        ctx,
        "could not exchange {s} and {s}: {s}, and could not delete the copy {s}: {s}, run 'limen rollback --finish' to delete it",
        .{ names.root, names.broken, reason(err), names.broken, reason(destroy_err) },
    );
    return outcome.fail(ctx, "could not exchange {s} and {s}: {s}, nothing was changed", .{ names.root, names.broken, reason(err) });
}

fn failPublish(ctx: *const Context, target: state.Target, copies: []const restore.Copy, failure: execute.Failure, outcome: *Outcome) Exit {
    const why = reason(failure.err);
    if (failure.restored == 0) return outcome.fail(ctx, "could not restore {s}: {s}", .{ failure.path, why });
    const restored = restore_command.joinCopies(ctx.arena, target, copies[0..failure.restored]) catch
        return outcome.fail(ctx, "could not restore {s}: {s}", .{ failure.path, why });
    return outcome.fail(ctx, "could not restore {s}: {s}, restored {s} already", .{ failure.path, why, restored });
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
    const copy = try std.fmt.allocPrint(arena, "limen: would copy {s} to {s} and exchange it with {s}\n", .{ snapshot_path, root_names.broken, root_names.root });
    const swapped = try std.fmt.allocPrint(arena, "limen: snapshot {d} is the root now, the old root is {s}\n", .{ num, root_names.broken });
    const log = try std.fmt.allocPrint(arena, "rolled back to {d}, the old root is {s}", .{ num, root_names.broken });
    const copies = planned.copies;
    if (copies.len == 0) return .{
        .planned = try std.mem.concat(arena, u8, &.{ copy, already }),
        .done = try std.mem.concat(arena, u8, &.{ swapped, already }),
        .log = log,
    };

    var absent: std.ArrayList(restore.Copy) = .empty;
    var differing: std.ArrayList(restore.Copy) = .empty;
    for (copies) |file| try (if (file.replaces) &differing else &absent).append(arena, file);
    const restore_line = if (absent.items.len == 0) "" else try std.fmt.allocPrint(arena, "limen: would restore {s} from snapshot {d}\n", .{
        try restore_command.joinCopies(arena, target, absent.items),
        num,
    });
    const replace_line = if (differing.items.len == 0) "" else try std.fmt.allocPrint(arena, "limen: would replace {s} with snapshot {d}'s copy\n", .{
        try restore_command.joinCopies(arena, target, differing.items),
        num,
    });

    const copied_names = try arena.alloc([]const u8, copies.len);
    for (copies, copied_names) |file, *name| name.* = file.name;
    const restored = try restore_command.joinFiles(arena, target, copied_names);
    return .{
        .planned = try std.mem.concat(arena, u8, &.{ copy, restore_line, replace_line, already }),
        .done = try std.fmt.allocPrint(arena, "{s}limen: restored {s} from snapshot {d}\n{s}", .{ swapped, restored, num, already }),
        .log = try std.fmt.allocPrint(arena, "{s}, restored {s}", .{ log, try std.mem.join(arena, " and ", copied_names) }),
        .failure_suffix = try std.fmt.allocPrint(arena, ", restored {s} already", .{restored}),
    };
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
        .normal => {
            const live = ctx.live orelse return .{ .normal = .{ .running = null, .booted = null } };
            return .{ .normal = .{
                .running = rollback_mod.runningRoot(try mountinfo.parse(ctx.arena, live.mountinfo)),
                .booted = cmdline.rootflagsSubvol(live.cmdline),
            } };
        },
    };
}

fn describe(ctx: *const Context, problem: rollback_mod.Problem) []const u8 {
    var text: Io.Writer.Allocating = .init(ctx.arena);
    writeProblem(&text.writer, ctx.config.cmdline_macro, problem) catch return "out of memory";
    return text.written();
}

fn writeProblem(w: *Io.Writer, macro_name: []const u8, problem: rollback_mod.Problem) Io.Writer.Error!void {
    switch (problem) {
        .snapshots_inside => |root| try w.print("rollback needs the snapshots in a subvolume of their own, outside {s} (appendix 17.6)", .{root}),
        .running_root => |running| try w.print("the running root is {s}, but ${{{s}}} boots {s}", .{ running.running, macro_name, running.root }),
        .boot_not_root => |root| try w.print(
            "this boot was not started with rootflags=subvol={s}, roll back from an unedited entry or a snapshot entry",
            .{root},
        ),
        .not_subvolume => |path| try w.print("{s} is not a subvolume of the btrfs file system", .{path}),
        .broken_exists => |broken| try w.print("{s} exists from an earlier rollback, run 'limen rollback --finish' to delete it", .{broken}),
        .no_broken => |broken| try w.print("no rollback to undo, {s} does not exist", .{broken}),
        .nested_in_broken => |nested| {
            for (nested.nested, 0..) |path, i| try w.print("{s}{s}", .{ if (i == 0) "" else " and ", path });
            if (nested.nested.len == 1) {
                try w.print(" is a subvolume, move it into {s} or delete it", .{nested.root});
            } else {
                try w.print(" are subvolumes, move them into {s} or delete them", .{nested.root});
            }
        },
        .broken_is_default => |default| try w.print(
            "{s} is the default subvolume of the file system, make {s} the default first with 'btrfs subvolume set-default /'",
            .{ default.broken, default.root },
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
        if (ctx.top_level_override) |fixture| return .{ .dir = fixture.dir, .top = fixture.top, .mounted = null };
        const mounts = mountinfo.parse(ctx.arena, ctx.live.?.mountinfo) catch {
            _ = report.failOutOfMemory(ctx, outcome);
            return null;
        };
        // Active snapshot support found this mount, on btrfs.
        const source = mountinfo.containing(mounts, ctx.config.snapshots_dir).?.source;
        const source_z = ctx.arena.dupeSentinel(u8, source, 0) catch {
            _ = report.failOutOfMemory(ctx, outcome);
            return null;
        };
        const mounted = btrfs.mountTopLevel(source_z) catch |err| {
            _ = outcome.fail(ctx, "could not mount the top level of {s}: {s}, nothing was changed", .{ source, reason(err) });
            return null;
        };
        const top = gather(ctx.io, ctx.arena, mounted.dir, paths, nested_in) catch |err| {
            mounted.close();
            _ = outcome.fail(ctx, "could not read the subvolumes on {s}: {s}, nothing was changed", .{ source, reason(err) });
            return null;
        };
        return .{ .dir = mounted.dir, .top = top, .mounted = mounted };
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
        try btrfs.exchange(parent, std.fs.path.basename(root), std.fs.path.basename(root_names.broken));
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
    const names: rollback_mod.Names = .{ .root = "/@", .broken = "/@.broken" };
    try testing.expectEqualStrings("/@ is not a subvolume of the btrfs file system", describe(&ctx, .{ .not_subvolume = "/@" }));
    try testing.expectEqualStrings("no rollback to undo, /@.broken does not exist", describe(&ctx, .{ .no_broken = "/@.broken" }));
    try testing.expectEqualStrings(
        "/@.broken/var/lib/machines is a subvolume, move it into /@ or delete it",
        describe(&ctx, .{ .nested_in_broken = .{ .nested = &.{"/@.broken/var/lib/machines"}, .root = "/@" } }),
    );
    try testing.expectEqualStrings(
        "/@.broken/a and /@.broken/b are subvolumes, move them into /@ or delete them",
        describe(&ctx, .{ .nested_in_broken = .{ .nested = &.{ "/@.broken/a", "/@.broken/b" }, .root = "/@" } }),
    );
    try testing.expectEqualStrings(
        "/@.broken is the default subvolume of the file system, make /@ the default first with 'btrfs subvolume set-default /'",
        describe(&ctx, .{ .broken_is_default = names }),
    );
}

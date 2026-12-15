const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const commands = @import("commands.zig");
const report = @import("report.zig");
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const Outcome = context.Outcome;
const state = @import("state.zig");
const plan_mod = @import("plan.zig");
const limine_conf = @import("limine_conf.zig");
const layout = @import("layout.zig");
const record = @import("record.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");
const cli = @import("cli.zig");
const test_support = @import("test_support.zig");
const Mode = context.Mode;

pub fn capture(ctx: *const Context, numbers: []const u32, force: bool) Exit {
    const job: CaptureJob = .{ .numbers = numbers, .force = force, .mode = .interactive };
    return commands.runLocked(ctx, .interactive, "capture", .normal_only, job);
}

pub fn eliminate(ctx: *const Context, numbers: []const u32) Exit {
    const job: EliminateJob = .{ .numbers = numbers };
    return commands.runLocked(ctx, .interactive, "eliminate", .normal_only, job);
}

/// Called by snapper with `<action> <subvolume> <fstype> <number>`, three times per snapshot it creates, modifies or
/// deletes; limen acts on the last of the three.
pub fn snapperPlugin(ctx: *const Context, args: []const []const u8) Exit {
    const job = pluginJob(ctx.config.snapper_subvolume, args) orelse return .ok;
    // snapper runs its plugins as root, also for the snapshots of other users, so a run without root is not snapper's.
    if (!ctx.dry_run and !ctx.privileged) return .ok;
    return commands.runLocked(ctx, .plugin, "snapper-plugin", .normal_only, job);
}

const Action = enum { create, delete, modify };

const actions: std.StaticStringMap(Action) = .initComptime(.{
    .{ "create-snapshot-post", .create },
    .{ "delete-snapshot-post", .delete },
    .{ "modify-snapshot-post", .modify },
});

/// Null when the call does not apply: another action, subvolume or file system, or not one snapshot number.
fn pluginJob(snapper_subvolume: []const u8, args: []const []const u8) ?PluginJob {
    if (args.len != 4) return null;
    const action = actions.get(args[0]) orelse return null;
    if (!std.mem.eql(u8, args[1], snapper_subvolume) or !std.mem.eql(u8, args[2], "btrfs")) return null;
    return .{ .action = action, .num = cli.snapshotNumber(args[3]) orelse return null };
}

const PluginJob = struct {
    action: Action,
    num: u32,

    pub fn run(self: PluginJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        var ready = switch (prepare(ctx, .plugin, target, conf, env, self.action == .create or ctx.verbose, &.{}, outcome)) {
            .ready => |ready| ready,
            .exit => |exit| return exit,
        };
        switch (self.action) {
            .create => {
                // snapper has just created snapshot N, so a record N belongs to an older snapshot whose number snapper
                // reused after it was deleted: it is replaced, or removed when the new snapshot gets no entry.
                const numbers = [_]u32{self.num};
                const stale = store.findRecord(ready.snapshots.records, self.num) != null;
                if (stale and skipsType(ctx, ready, self.num)) {
                    ready.snapshots.eliminated = &numbers;
                    return planAndFinish(ctx, .plugin, target, conf, &ready, .{ .eliminated = &numbers }, outcome);
                }
                const job: CaptureJob = .{ .numbers = &numbers, .force = true, .mode = .plugin, .stale_record = if (stale) self.num else null };
                return job.captureFrom(ctx, target, conf, &ready, outcome);
            },
            // snapper has deleted the snapshot by now, so its record goes even if some of the snapshot is left.
            .delete => ready.snapshots.snapshots = without(ctx.arena, ready.snapshots.snapshots, self.num) catch
                return report.failOutOfMemory(ctx, outcome),
            .modify => {},
        }
        return planAndFinish(ctx, .plugin, target, conf, &ready, null, outcome);
    }
};

fn skipsType(ctx: *const Context, ready: Ready, num: u32) bool {
    const snapshot = snapshots.findSnapshot(ready.snapshots.snapshots, num) orelse return false;
    const info = snapshot.info orelse return false;
    return snapshots.skips(ctx.config.skip_types, info.kind);
}

fn without(arena: Allocator, found: []const snapshots.Snapshot, num: u32) Allocator.Error![]const snapshots.Snapshot {
    var kept: std.ArrayList(snapshots.Snapshot) = .empty;
    for (found) |snapshot| {
        if (snapshot.num != num) try kept.append(arena, snapshot);
    }
    return kept.items;
}

const Ready = struct {
    input: plan_mod.SyncInput,
    snapshots: snapshots.Input,
    largest: layout.Sizes,
};

const Prepared = union(enum) { ready: Ready, exit: Exit };

const no_block = "{s} has no snapshots block: add the lines '" ++ limine_conf.snapshots_begin ++ "' and '" ++
    limine_conf.snapshots_end ++ "', nothing was changed";

/// Refuses what no snapshot command can do, then reads what they plan from.
fn prepare(ctx: *const Context, mode: Mode, target: state.Target, conf: state.Conf, env: snapshots.Environment, with_modules: bool, quiet_invalid: []const u32, outcome: *Outcome) Prepared {
    if (report.inactiveSupport(ctx, env.support)) |inactive|
        return .{ .exit = outcome.refuse(ctx, mode, "{s}, nothing was changed", .{inactive}) };

    var read_failure: state.ReadFailure = undefined;
    const conf_text = state.readConfText(ctx.io, ctx.arena, conf, &read_failure) catch |err|
        return .{ .exit = report.failRead(ctx, outcome, err, read_failure) };
    // The pair is the opt-in, so the plugin must not fail snapper for a user who never opted in: it is checked
    // before anything else is read.
    if (mode == .plugin and !hasSnapshotsMarker(conf_text)) return .{ .exit = outcome.refuse(ctx, mode, no_block, .{conf.display}) };
    var input = state.readSyncInputFor(ctx.io, ctx.arena, target, conf, conf_text, ctx.config, &read_failure) catch |err|
        return .{ .exit = report.failRead(ctx, outcome, err, read_failure) };
    input.booted = env.booted;
    switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => {},
        .problem => |problem| return .{ .exit = report.failProblem(ctx, target, conf, mode, input, .{ .conf = problem }, outcome) },
    }
    const snapshot_read = commands.readSnapshotInput(ctx, target, input, env, with_modules, quiet_invalid, &read_failure) catch |err|
        return .{ .exit = report.failRead(ctx, outcome, err, read_failure) };
    input.temporary_files = snapshot_read.temporary_files;
    // With a normal boot, support active and limine.conf valid, only a missing pair leaves the block unplanned.
    const snapshot_input = switch (snapshot_read.snapshots) {
        .active => |active| active,
        .copy, .empty => return .{ .exit = outcome.refuse(ctx, mode, no_block, .{conf.display}) },
    };
    input.kernel_store = commands.readKernelStore(ctx, target, input, &read_failure) catch |err|
        return .{ .exit = report.failRead(ctx, outcome, err, read_failure) };
    return .{ .ready = .{ .input = input, .snapshots = snapshot_input, .largest = snapshot_read.largest } };
}

fn hasSnapshotsMarker(conf_text: []const u8) bool {
    var lines: limine_conf.LineIterator = .{ .text = conf_text };
    while (lines.next()) |line| {
        if (limine_conf.isMarkerLine(line, limine_conf.snapshots_begin) or limine_conf.isMarkerLine(line, limine_conf.snapshots_end)) return true;
    }
    return false;
}

fn uniqueSorted(arena: Allocator, numbers: []const u32) Allocator.Error![]const u32 {
    const sorted = try arena.dupe(u32, numbers);
    std.mem.sort(u32, sorted, {}, std.sort.asc(u32));
    var len: usize = 0;
    for (sorted) |num| {
        if (len > 0 and sorted[len - 1] == num) continue;
        sorted[len] = num;
        len += 1;
    }
    return sorted[0..len];
}

fn inListing(store_files: []const store.StoreFile, digest: *const record.Digest) bool {
    for (store_files) |f| {
        if (std.mem.eql(u8, f.name, digest[0..store.name_len])) return true;
    }
    return false;
}

/// Whether snapshot `num` has a record that planning keeps: one that names a missing store file or a kernel the
/// snapshot has no modules for gets no entry.
fn hasEntry(input: snapshots.Input, num: u32) bool {
    if (std.mem.findScalar(u32, input.missing_modules, num) != null) return false;
    const stored = store.findRecord(input.records, num) orelse return false;
    return inListing(input.store, &stored.vmlinuz) and inListing(input.store, &stored.initramfs);
}

/// Plans the sync that carries the change in `ready.snapshots`, then reports or executes it.
fn planAndFinish(ctx: *const Context, mode: Mode, target: state.Target, conf: state.Conf, ready: *Ready, change: ?Change, outcome: *Outcome) Exit {
    ready.input.snapshots = .{ .active = ready.snapshots };
    const result = plan_mod.planSync(ctx.arena, ready.input) catch return report.failOutOfMemory(ctx, outcome);
    const plan = switch (result) {
        .ok => |plan| plan,
        .problem => |problem| return report.failProblem(ctx, target, conf, mode, ready.input, problem, outcome),
    };
    const preface: report.Preface = if (change) |c| c.preface(ctx.arena, target, plan) catch return report.failOutOfMemory(ctx, outcome) else .{};
    return report.finish(ctx, target, conf, ready.input, ready.largest, plan, preface, outcome);
}

const Captured = struct { num: u32, kernel: []const u8, new_bytes: u64 };

const Change = union(enum) {
    captured: []const Captured,
    eliminated: []const u32,

    fn preface(self: Change, arena: Allocator, target: state.Target, plan: plan_mod.Plan) Allocator.Error!report.Preface {
        var planned: Io.Writer.Allocating = .init(arena);
        var done: Io.Writer.Allocating = .init(arena);
        var log: Io.Writer.Allocating = .init(arena);
        self.write(arena, target, plan, &planned.writer, &done.writer, &log.writer) catch return error.OutOfMemory;
        return .{ .planned = planned.written(), .done = done.written(), .log = log.written() };
    }

    fn write(self: Change, arena: Allocator, target: state.Target, plan: plan_mod.Plan, planned: *Io.Writer, done: *Io.Writer, log: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
        switch (self) {
            .captured => |captured| {
                for (captured, 0..) |c, i| {
                    const what = "snapshot {d} (kernel {s}, {d} new bytes)";
                    try planned.print("limen: would capture " ++ what ++ "\n", .{ c.num, c.kernel, c.new_bytes });
                    try done.print("limen: captured " ++ what ++ "\n", .{ c.num, c.kernel, c.new_bytes });
                    try log.print("{s}captured {d} (kernel {s}, {d} new bytes)", .{ if (i == 0) "" else ", ", c.num, c.kernel, c.new_bytes });
                }
                const store_path = try state.espDisplayPath(arena, target, store.store_dir);
                const records_path = try state.espDisplayPath(arena, target, store.records_dir);
                for (plan.store_copies) |copy| {
                    const source = try state.espDisplayPath(arena, target, copy.source);
                    try planned.print("limen: would copy {s} to {s}/{s}\n", .{ source, store_path, copy.digest[0..store.name_len] });
                }
                for (plan.record_writes) |stored| {
                    try planned.print("limen: would write {s}/{d}\n", .{ records_path, stored.num });
                }
            },
            .eliminated => |eliminated| {
                for (eliminated, 0..) |num, i| {
                    try planned.print("limen: would remove the entry of snapshot {d}\n", .{num});
                    try done.print("limen: removed the entry of snapshot {d} (the snapshot itself is kept)\n", .{num});
                    try log.print("{s}{d}", .{ if (i == 0) "eliminated " else ", ", num });
                }
            },
        }
    }
};

const CaptureJob = struct {
    numbers: []const u32,
    force: bool,
    mode: Mode,
    /// The plugin's record of an older snapshot with the captured number. It goes also when the capture is refused,
    /// so that the menu never keeps an entry that boots the new snapshot with the old one's kernel.
    stale_record: ?u32 = null,

    pub fn run(self: CaptureJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        // The refusal for a captured snapshot's invalid info.xml says it already, so the read stays quiet about it.
        var ready = switch (prepare(ctx, self.mode, target, conf, env, true, self.numbers, outcome)) {
            .ready => |ready| ready,
            .exit => |exit| return exit,
        };
        return self.captureFrom(ctx, target, conf, &ready, outcome);
    }

    /// Captures from state that `prepare` read with the modules of every snapshot.
    fn captureFrom(self: CaptureJob, ctx: *const Context, target: state.Target, conf: state.Conf, ready: *Ready, outcome: *Outcome) Exit {
        return switch (self.planCapture(ctx, target, conf, ready, outcome)) {
            .planned => |planned| report.finish(ctx, target, conf, ready.input, ready.largest, planned.plan, planned.preface, outcome),
            .refused => |why| if (self.stale_record) |num|
                removeStaleRecord(ctx, target, conf, ready, num, why, outcome)
            else
                outcome.fail(ctx, "{s}, nothing was changed", .{why}),
            .exit => |exit| exit,
        };
    }

    const Planned = struct { plan: plan_mod.Plan, preface: report.Preface };
    /// `refused` says why a snapshot cannot be captured; `exit` ends a run that has been reported.
    const CapturePlan = union(enum) { planned: Planned, refused: []const u8, exit: Exit };

    fn planCapture(self: CaptureJob, ctx: *const Context, target: state.Target, conf: state.Conf, ready: *Ready, outcome: *Outcome) CapturePlan {
        const numbers = uniqueSorted(ctx.arena, self.numbers) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) };

        var picked: std.ArrayList(Picked) = .empty;
        var already: std.ArrayList(u32) = .empty;
        for (numbers) |num| {
            switch (self.pick(ctx, ready.*, num, outcome)) {
                .picked => |chosen| picked.append(ctx.arena, chosen) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) },
                .already => already.append(ctx.arena, num) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) },
                .refused => |why| return .{ .refused = why },
                .exit => |exit| return .{ .exit = exit },
            }
        }
        if (picked.items.len == 0) return .{ .exit = reportAlready(ctx, already.items, outcome) };

        const hashed_kernels: []const plan_mod.NamedDigest = if (ready.input.kernel_store) |kernel_store| kernel_store.files else &.{};
        const hashing = hashSources(ctx, target, ready.snapshots, hashed_kernels, picked.items, outcome) catch |err| switch (err) {
            error.Reported => return .{ .exit = .failure },
            error.OutOfMemory => return .{ .exit = report.failOutOfMemory(ctx, outcome) },
        };
        const hashed = switch (hashing) {
            .hashed => |hashed| hashed,
            .refused => |why| return .{ .refused = why },
        };
        ready.snapshots.captures = hashed.captures;
        ready.input.snapshots = .{ .active = ready.snapshots };
        const result = plan_mod.planSync(ctx.arena, ready.input) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) };
        const plan = switch (result) {
            .ok => |plan| plan,
            .problem => |problem| switch (problem) {
                .capture_refused => |refused| return .{
                    .refused = report.describeRefusal(ctx, target, ready.input, refused) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) },
                },
                .kernel_copies_refused => |refused| return .{
                    .refused = report.describeKernelCopiesRefusal(ctx, target, refused) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) },
                },
                else => return .{ .exit = report.failProblem(ctx, target, conf, self.mode, ready.input, problem, outcome) },
            },
        };
        printAlready(ctx, already.items);
        const change: Change = .{ .captured = hashed.captured };
        const preface = change.preface(ctx.arena, target, plan) catch return .{ .exit = report.failOutOfMemory(ctx, outcome) };
        return .{ .planned = .{ .plan = plan, .preface = preface } };
    }

    const Picked = struct { num: u32, kernel: layout.Kernel };
    const Pick = union(enum) { picked: Picked, already, refused: []const u8, exit: Exit };

    /// Checks that snapshot `num` can be captured and picks its kernel.
    fn pick(self: CaptureJob, ctx: *const Context, ready: Ready, num: u32, outcome: *Outcome) Pick {
        const snapshot = snapshots.findSnapshot(ready.snapshots.snapshots, num) orelse
            return refusal(ctx, "snapshot {d} does not exist in {s}", .{ num, snapshotsDisplay(ctx) });
        const info = snapshot.info orelse
            return refusal(ctx, "{s}/{d}/info.xml is not valid", .{ snapshotsDisplay(ctx), num });
        if (!self.force and hasEntry(ready.snapshots, num)) return .already;
        if (snapshots.skips(ctx.config.skip_types, info.kind)) {
            const message = "snapshot {d} is a {s} snapshot, which skip_types leaves out, nothing was changed";
            return .{ .exit = outcome.refuse(ctx, self.mode, message, .{ num, @tagName(info.kind) }) };
        }
        const kernel = layout.newestCapturable(ready.input.discovery.kernels, snapshot.versions_with_modules) orelse
            return refusal(ctx, "snapshot {d} has no modules for a kernel on the ESP that has an initramfs", .{num});
        return .{ .picked = .{ .num = num, .kernel = kernel } };
    }

    fn refusal(ctx: *const Context, comptime fmt: []const u8, args: anytype) Pick {
        return .{ .refused = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory" };
    }

    fn snapshotsDisplay(ctx: *const Context) []const u8 {
        const dir = std.mem.trimEnd(u8, ctx.config.snapshots_dir, "/");
        return state.displayPath(ctx.arena, ctx.root_display, dir) catch dir;
    }

    const already_message = "snapshot {d} already has an entry (--force captures it again)";

    fn printAlready(ctx: *const Context, already: []const u32) void {
        for (already) |num| ctx.out.print("limen: " ++ already_message ++ "\n", .{num}) catch {};
    }

    /// Ends a run in which every snapshot already has an entry.
    fn reportAlready(ctx: *const Context, already: []const u32, outcome: *Outcome) Exit {
        const message = already_message ++ ", nothing was changed";
        var log: Io.Writer.Allocating = .init(ctx.arena);
        for (already, 0..) |num, i| {
            ctx.out.print("limen: " ++ message ++ "\n", .{num}) catch {};
            log.writer.print("{s}" ++ message, .{ if (i == 0) "" else "; ", num }) catch {};
        }
        outcome.text = log.written();
        return .ok;
    }

    const Hashed = struct { captures: []const snapshots.Capture, captured: []const Captured };
    const Hashing = union(enum) { hashed: Hashed, refused: []const u8 };

    // The sources are hashed here, reading only, so that the plan knows what the store lacks; the copy hashes them
    // again and fails if they changed in between (spec 8.4). The files of the kernels block's copies are hashed
    // already, in `hashed_kernels`.
    fn hashSources(
        ctx: *const Context,
        target: state.Target,
        input: snapshots.Input,
        hashed_kernels: []const plan_mod.NamedDigest,
        picked: []const Picked,
        outcome: *Outcome,
    ) error{ Reported, OutOfMemory }!Hashing {
        const store_files = input.store;
        const captures = try ctx.arena.alloc(snapshots.Capture, picked.len);
        const captured = try ctx.arena.alloc(Captured, picked.len);
        var counted: std.ArrayList([]const u8) = .empty;
        for (picked, captures, captured) |p, *c, *summary| {
            // newestCapturable only picks kernels with an initramfs.
            const sources = [_]layout.EspFile{ p.kernel.vmlinuz, p.kernel.initramfs.? };
            var digests: [sources.len]record.Digest = undefined;
            var new_files: std.ArrayList(snapshots.NewFile) = .empty;
            var new_bytes: u64 = 0;
            for (sources, &digests, 0..) |source, *digest, i| {
                digest.* = hashedDigest(hashed_kernels, source.name) orelse store.hashFile(ctx.io, target.esp, source.name) catch |err| {
                    const path = state.espDisplayPath(ctx.arena, target, source.name) catch source.name;
                    _ = report.failRead(ctx, outcome, err, .{ .path = path, .err = err });
                    return error.Reported;
                };
                const name = digest[0..store.name_len];
                if (store.hasFile(store_files, name, source.size)) continue;
                if (i == initramfs_source and input.initramfs == .systemd) {
                    if (try overlayRefusal(ctx, target, p, source.name, outcome)) |why| return .{ .refused = why };
                }
                // Each capture lists every file it needs from the store, so planning finds them all; a file two
                // captures share is copied once, and its bytes count for the first of them.
                try new_files.append(ctx.arena, .{ .digest = digest.*, .size = source.size, .source = source.name });
                if (!contains(counted.items, name)) {
                    try counted.append(ctx.arena, name);
                    new_bytes += source.size;
                }
            }
            c.* = .{
                .num = p.num,
                .record = .{ .kernel = p.kernel.version, .vmlinuz = digests[0], .initramfs = digests[1] },
                .new_files = new_files.items,
            };
            summary.* = .{ .num = p.num, .kernel = p.kernel.version, .new_bytes = new_bytes };
        }
        return .{ .hashed = .{ .captures = captures, .captured = captured } };
    }

    const initramfs_source = 1;

    fn hashedDigest(hashed: []const plan_mod.NamedDigest, name: []const u8) ?record.Digest {
        for (hashed) |file| {
            if (std.mem.eql(u8, file.name, name)) return file.digest;
        }
        return null;
    }

    /// Why the initramfs of a new capture cannot boot a snapshot entry, when it cannot.
    fn overlayRefusal(ctx: *const Context, target: state.Target, p: Picked, name: []const u8, outcome: *Outcome) error{ Reported, OutOfMemory }!?[]const u8 {
        var failure: state.ReadFailure = undefined;
        const check = state.checkOverlay(ctx.io, ctx.arena, target, ctx.config, p.num, name, p.kernel.version, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = report.failRead(ctx, outcome, err, failure);
                return error.Reported;
            },
        };
        const path = try state.espDisplayPath(ctx.arena, target, name);
        return switch (check) {
            .ok => null,
            .missing => try std.fmt.allocPrint(ctx.arena, "{s} has no overlay for snapshot entries (systemd-volatile-root and the overlay module), see limen's docs/snapshots.md", .{path}),
            .unsupported => |compression| try std.fmt.allocPrint(ctx.arena, "{s} uses {s}, which limen cannot read", .{ path, compression }),
            .malformed => try std.fmt.allocPrint(ctx.arena, "{s} is not an initramfs limen can read", .{path}),
        };
    }
};

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

/// Removes the stale record `num`, then fails with `why`, the reason its snapshot could not be captured.
fn removeStaleRecord(ctx: *const Context, target: state.Target, conf: state.Conf, ready: *Ready, num: u32, why: []const u8, outcome: *Outcome) Exit {
    const numbers = [_]u32{num};
    ready.snapshots.captures = &.{};
    ready.snapshots.eliminated = &numbers;
    // Its entry boots the new snapshot with the old kernel, so it goes even when the kernels block cannot change.
    ready.input.keep_kernels_block_without_room = true;
    // The refused capture fails the run either way. Planned as the plugin, a refusal of the removal would not fail,
    // and the run would report a removal that did not happen.
    const exit = planAndFinish(ctx, .interactive, target, conf, ready, .{ .eliminated = &numbers }, outcome);
    if (exit != .ok) {
        return outcome.failWithCause(ctx, "{s}, the old entry of snapshot {d} could not be removed", .{ why, num });
    }
    const removed = if (ctx.dry_run) "would remove" else "removed";
    return outcome.fail(ctx, "{s}, {s} the old entry of snapshot {d}", .{ why, removed, num });
}

const EliminateJob = struct {
    numbers: []const u32,

    pub fn run(self: EliminateJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        var ready = switch (prepare(ctx, .interactive, target, conf, env, ctx.verbose, &.{}, outcome)) {
            .ready => |ready| ready,
            .exit => |exit| return exit,
        };
        const numbers = uniqueSorted(ctx.arena, self.numbers) catch return report.failOutOfMemory(ctx, outcome);
        for (numbers) |num| {
            if (store.findRecord(ready.snapshots.records, num) == null) return outcome.fail(ctx, "snapshot {d} has no entry, nothing was changed", .{num});
        }
        ready.snapshots.eliminated = numbers;
        return planAndFinish(ctx, .interactive, target, conf, &ready, .{ .eliminated = numbers }, outcome);
    }
};

fn expectRefusal(config: @import("config.zig").Config, expected_err: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/limine.conf", "${CMDLINE}=root=x\n# BEGIN limen kernels\n# END limen kernels\n");
    try tmp.dir.createDirPath(testing.io, "run");
    try tmp.dir.createDirPath(testing.io, "var/log");
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "/mnt",
        .config = config,
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    try testing.expectEqual(Exit.failure, capture(&ctx, &.{4}, false));
    try testing.expectEqualStrings(expected_err, err.written());
    try testing.expectEqual(Exit.failure, eliminate(&ctx, &.{4}));
}

test "capture and eliminate need snapshot support" {
    try expectRefusal(.{}, "limen: snapshot support is not active (the root is not the running system), nothing was changed\n");
    try expectRefusal(.{ .snapshots = .off }, "limen: snapshot support is not active (snapshots = off), nothing was changed\n");
}

test "repeated numbers count once, in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualSlices(u32, &.{ 2, 4, 9 }, try uniqueSorted(arena_state.allocator(), &.{ 9, 4, 2, 4, 9 }));
}

test "the plugin acts on the post actions of its subvolume" {
    const acted = [_]struct { subvolume: []const u8, args: []const []const u8, job: PluginJob }{
        .{ .subvolume = "/", .args = &.{ "create-snapshot-post", "/", "btrfs", "5" }, .job = .{ .action = .create, .num = 5 } },
        .{ .subvolume = "/", .args = &.{ "delete-snapshot-post", "/", "btrfs", "5" }, .job = .{ .action = .delete, .num = 5 } },
        .{ .subvolume = "/", .args = &.{ "modify-snapshot-post", "/", "btrfs", "4294967295" }, .job = .{ .action = .modify, .num = 4294967295 } },
        .{ .subvolume = "/home", .args = &.{ "create-snapshot-post", "/home", "btrfs", "5" }, .job = .{ .action = .create, .num = 5 } },
    };
    for (acted) |c| try testing.expectEqual(c.job, pluginJob(c.subvolume, c.args).?);
}

test "the plugin ignores what does not apply" {
    const ignored = [_][]const []const u8{
        &.{ "create-snapshot-pre", "/", "btrfs", "5" },
        &.{ "create-snapshot", "/", "btrfs", "5" },
        &.{ "delete-snapshot-pre", "/", "btrfs", "5" },
        &.{ "delete-snapshot", "/", "btrfs", "5" },
        &.{ "modify-snapshot-pre", "/", "btrfs", "5" },
        &.{ "modify-snapshot", "/", "btrfs", "5" },
        &.{ "set-default-snapshot", "/", "btrfs", "5" },
        &.{ "create-snapshot-post", "/home", "btrfs", "5" },
        &.{ "create-snapshot-post", "/", "ext4", "5" },
        &.{ "create-snapshot-post", "/", "btrfs", "x" },
        &.{ "create-snapshot-post", "/", "btrfs", "5", "6" },
        &.{ "create-snapshot-post", "/", "btrfs", "-5" },
        &.{ "create-snapshot-post", "/", "btrfs", "4294967296" },
        &.{ "create-snapshot-post", "/", "btrfs" },
        &.{"create-snapshot-post"},
        &.{},
    };
    for (ignored) |args| try testing.expectEqual(null, pluginJob("/", args));
}

test "the plugin does nothing without root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const conf_text = "${CMDLINE}=root=x\n# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n# END limen snapshots\n";
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/limine.conf", conf_text);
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
    try testing.expectEqual(Exit.ok, snapperPlugin(&ctx, &.{ "create-snapshot-post", "/", "btrfs", "4" }));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqualStrings("", err.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "run/limen.lock", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "var/log/limen.log", .{}));
}

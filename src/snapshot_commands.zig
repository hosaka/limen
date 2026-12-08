const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const commands = @import("commands.zig");
const Context = commands.Context;
const Exit = commands.Exit;
const Outcome = commands.Outcome;
const state = @import("state.zig");
const plan_mod = @import("plan.zig");
const limine_conf = @import("limine_conf.zig");
const layout = @import("layout.zig");
const record = @import("record.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");

pub fn capture(ctx: *const Context, numbers: []const u32, force: bool) Exit {
    const job: CaptureJob = .{ .numbers = numbers, .force = force };
    return commands.runLocked(ctx, .interactive, "capture", job);
}

pub fn eliminate(ctx: *const Context, numbers: []const u32) Exit {
    const job: EliminateJob = .{ .numbers = numbers };
    return commands.runLocked(ctx, .interactive, "eliminate", job);
}

fn outOfMemory(ctx: *const Context, outcome: *Outcome) Exit {
    return outcome.fail(ctx, "planning failed: out of memory, nothing was changed", .{});
}

const Ready = struct {
    input: plan_mod.SyncInput,
    snapshots: snapshots.Input,
    largest: layout.Sizes,
};

const Prepared = union(enum) { ready: Ready, exit: Exit };

const no_block = "{s} has no snapshots block: add the lines '" ++ limine_conf.snapshots_begin ++ "' and '" ++
    limine_conf.snapshots_end ++ "', nothing was changed";

/// Refuses what neither capture nor eliminate can do, then reads what they plan from.
fn prepare(ctx: *const Context, target: state.Target, conf: state.Conf, with_modules: bool, outcome: *Outcome) Prepared {
    const env = snapshots.environment(ctx.arena, ctx.config, ctx.live) catch
        return .{ .exit = outcome.fail(ctx, "could not read the system state: out of memory, nothing was changed", .{}) };
    switch (env.booted) {
        .normal => {},
        .snapshot => |num| return .{ .exit = commands.refuseSnapshotBoot(ctx, .interactive, outcome, num) },
    }
    switch (env.support) {
        .active => {},
        .off => return .{ .exit = outcome.fail(ctx, "snapshot support is not active (snapshots = off), nothing was changed", .{}) },
        .inactive => |why| return .{ .exit = outcome.fail(ctx, "snapshot support is not active ({s}), nothing was changed", .{inactiveReason(ctx, why)}) },
    }

    var read_failure: state.ReadFailure = undefined;
    var input = state.readSyncInput(ctx.io, ctx.arena, target, conf, ctx.config, &read_failure) catch |err|
        return .{ .exit = commands.failRead(ctx, outcome, err, read_failure) };
    input.booted = env.booted;
    switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => {},
        .problem => |problem| return .{ .exit = commands.failProblem(ctx, target, conf, .interactive, input, .{ .conf = problem }, outcome) },
    }
    const snapshot_read = commands.readSnapshotInput(ctx, target, input, env, with_modules, &read_failure) catch |err|
        return .{ .exit = commands.failRead(ctx, outcome, err, read_failure) };
    input.temporary_files = snapshot_read.temporary_files;
    // With a normal boot, support active and limine.conf valid, only a missing pair leaves the block unplanned.
    const snapshot_input = switch (snapshot_read.snapshots) {
        .active => |active| active,
        .copy, .empty => return .{ .exit = outcome.fail(ctx, no_block, .{conf.display}) },
    };
    return .{ .ready = .{ .input = input, .snapshots = snapshot_input, .largest = snapshot_read.largest } };
}

fn inactiveReason(ctx: *const Context, why: snapshots.Inactive) []const u8 {
    const snapshots_dir = ctx.config.snapshots_dir;
    return switch (why) {
        .not_live_root => "the root is not the running system",
        .not_btrfs => std.fmt.allocPrint(ctx.arena, "{s} is not on btrfs", .{snapshots_dir}) catch "out of memory",
        .other_filesystem => std.fmt.allocPrint(ctx.arena, "{s} is not on the same btrfs file system as /", .{snapshots_dir}) catch "out of memory",
    };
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

fn findSnapshot(found: []const snapshots.Snapshot, num: u32) ?snapshots.Snapshot {
    for (found) |snapshot| {
        if (snapshot.num == num) return snapshot;
    }
    return null;
}

fn hasRecord(records: []const store.Stored, num: u32) bool {
    for (records) |stored| {
        if (stored.num == num) return true;
    }
    return false;
}

/// Plans the sync that carries the change in `ready.snapshots`, then reports or executes it.
fn planAndFinish(ctx: *const Context, target: state.Target, conf: state.Conf, ready: *Ready, change: Change, outcome: *Outcome) Exit {
    ready.input.snapshots = .{ .active = ready.snapshots };
    const result = plan_mod.planSync(ctx.arena, ready.input) catch return outOfMemory(ctx, outcome);
    const plan = switch (result) {
        .ok => |plan| plan,
        .problem => |problem| return commands.failProblem(ctx, target, conf, .interactive, ready.input, problem, outcome),
    };
    const preface = change.preface(ctx.arena, target, plan) catch return outOfMemory(ctx, outcome);
    return commands.finish(ctx, target, conf, ready.input, ready.largest, plan, preface, outcome);
}

const Captured = struct { num: u32, kernel: []const u8, new_bytes: u64 };

const Change = union(enum) {
    captured: []const Captured,
    eliminated: []const u32,

    fn preface(self: Change, arena: Allocator, target: state.Target, plan: plan_mod.Plan) Allocator.Error!commands.Preface {
        var planned: Io.Writer.Allocating = .init(arena);
        var done: Io.Writer.Allocating = .init(arena);
        var log: Io.Writer.Allocating = .init(arena);
        self.write(target, plan, &planned.writer, &done.writer, &log.writer) catch return error.OutOfMemory;
        return .{ .planned = planned.written(), .done = done.written(), .log = log.written() };
    }

    fn write(self: Change, target: state.Target, plan: plan_mod.Plan, planned: *Io.Writer, done: *Io.Writer, log: *Io.Writer) Io.Writer.Error!void {
        const esp_display = std.mem.trimEnd(u8, target.esp_display, "/");
        switch (self) {
            .captured => |captured| {
                for (captured, 0..) |c, i| {
                    const what = "snapshot {d} (kernel {s}, {d} new bytes)";
                    try planned.print("limen: would capture " ++ what ++ "\n", .{ c.num, c.kernel, c.new_bytes });
                    try done.print("limen: captured " ++ what ++ "\n", .{ c.num, c.kernel, c.new_bytes });
                    try log.print("{s}captured {d} (kernel {s}, {d} new bytes)", .{ if (i == 0) "" else ", ", c.num, c.kernel, c.new_bytes });
                }
                for (plan.store_copies) |copy| {
                    try planned.print("limen: would copy {s}/{s} to {s}/{s}/{s}\n", .{
                        esp_display, copy.source, esp_display, store.store_dir, copy.digest[0..store.name_len],
                    });
                }
                for (plan.record_writes) |stored| {
                    try planned.print("limen: would write {s}/{s}/{d}\n", .{ esp_display, store.records_dir, stored.num });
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

    pub fn run(self: CaptureJob, ctx: *const Context, target: state.Target, conf: state.Conf, outcome: *Outcome) Exit {
        var ready = switch (prepare(ctx, target, conf, true, outcome)) {
            .ready => |ready| ready,
            .exit => |exit| return exit,
        };
        const numbers = uniqueSorted(ctx.arena, self.numbers) catch return outOfMemory(ctx, outcome);

        var picked: std.ArrayList(Picked) = .empty;
        var already: std.ArrayList(u32) = .empty;
        for (numbers) |num| {
            const chosen = self.pick(ctx, ready, num, outcome) catch |err| switch (err) {
                error.Refused => return .failure,
                error.Already => {
                    already.append(ctx.arena, num) catch return outOfMemory(ctx, outcome);
                    continue;
                },
            };
            picked.append(ctx.arena, chosen) catch return outOfMemory(ctx, outcome);
        }
        if (reportAlready(ctx, already.items, picked.items.len == 0, outcome)) |exit| return exit;

        const hashed = hashSources(ctx, target, ready.snapshots.store, picked.items, outcome) catch |err| switch (err) {
            error.Reported => return .failure,
            error.OutOfMemory => return outOfMemory(ctx, outcome),
        };
        ready.snapshots.captures = hashed.captures;
        return planAndFinish(ctx, target, conf, &ready, .{ .captured = hashed.captured }, outcome);
    }

    const Picked = struct { num: u32, kernel: layout.Kernel };

    /// Checks that snapshot `num` can be captured and picks its kernel; error.Refused has been reported.
    fn pick(self: CaptureJob, ctx: *const Context, ready: Ready, num: u32, outcome: *Outcome) error{ Refused, Already }!Picked {
        const snapshot = findSnapshot(ready.snapshots.snapshots, num) orelse {
            _ = outcome.fail(ctx, "snapshot {d} does not exist in {s}, nothing was changed", .{ num, snapshotsDisplay(ctx) });
            return error.Refused;
        };
        const info = snapshot.info orelse {
            _ = outcome.fail(ctx, "{s}/{d}/info.xml is not valid, nothing was changed", .{ snapshotsDisplay(ctx), num });
            return error.Refused;
        };
        if (!self.force and hasRecord(ready.snapshots.records, num)) return error.Already;
        if (snapshots.skips(ctx.config.skip_types, info.kind)) {
            _ = outcome.fail(ctx, "snapshot {d} is a {s} snapshot, which skip_types leaves out, nothing was changed", .{ num, @tagName(info.kind) });
            return error.Refused;
        }
        const kernel = layout.newestCapturable(ready.input.discovery.kernels, snapshot.versions_with_modules) orelse {
            _ = outcome.fail(ctx, "snapshot {d} has no modules for a kernel on the ESP that has an initramfs, nothing was changed", .{num});
            return error.Refused;
        };
        return .{ .num = num, .kernel = kernel };
    }

    fn snapshotsDisplay(ctx: *const Context) []const u8 {
        const dir = std.mem.trimEnd(u8, ctx.config.snapshots_dir, "/");
        return state.displayPath(ctx.arena, ctx.root_display, dir) catch dir;
    }

    /// Reports the snapshots that already have an entry; returns the exit when that is all there is to do.
    fn reportAlready(ctx: *const Context, already: []const u32, nothing_else: bool, outcome: *Outcome) ?Exit {
        const suffix = if (nothing_else) ", nothing was changed" else "";
        var log: Io.Writer.Allocating = .init(ctx.arena);
        for (already, 0..) |num, i| {
            const message = "snapshot {d} already has an entry (--force captures it again){s}";
            ctx.out.print("limen: " ++ message ++ "\n", .{ num, suffix }) catch {};
            log.writer.print("{s}" ++ message, .{ if (i == 0) "" else "; ", num, suffix }) catch {};
        }
        if (!nothing_else) return null;
        outcome.text = log.written();
        return .ok;
    }

    const Hashed = struct { captures: []const snapshots.Capture, captured: []const Captured };

    // The sources are hashed here, reading only, so that the plan knows what the store lacks; the copy hashes them
    // again and fails if they changed in between (spec 8.4).
    fn hashSources(
        ctx: *const Context,
        target: state.Target,
        store_files: []const store.StoreFile,
        picked: []const Picked,
        outcome: *Outcome,
    ) error{ Reported, OutOfMemory }!Hashed {
        const captures = try ctx.arena.alloc(snapshots.Capture, picked.len);
        const captured = try ctx.arena.alloc(Captured, picked.len);
        var counted: std.ArrayList([]const u8) = .empty;
        for (picked, captures, captured) |p, *c, *summary| {
            // newestCapturable only picks kernels with an initramfs.
            const sources = [_]layout.EspFile{ p.kernel.vmlinuz, p.kernel.initramfs.? };
            var digests: [sources.len]record.Digest = undefined;
            var new_files: std.ArrayList(snapshots.NewFile) = .empty;
            var new_bytes: u64 = 0;
            for (sources, &digests) |source, *digest| {
                digest.* = store.hashFile(ctx.io, target.esp, source.name) catch |err| {
                    const path = state.espDisplayPath(ctx.arena, target, source.name) catch source.name;
                    _ = commands.failRead(ctx, outcome, err, .{ .path = path, .err = err });
                    return error.Reported;
                };
                const name = digest[0..store.name_len];
                if (inStore(store_files, name, source.size)) continue;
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
        return .{ .captures = captures, .captured = captured };
    }
};

// A store file of the same size is taken to be the same file, so the common capture writes nothing (spec 8.4).
fn inStore(store_files: []const store.StoreFile, name: []const u8, size: u64) bool {
    for (store_files) |f| {
        if (std.mem.eql(u8, f.name, name) and f.size == size) return true;
    }
    return false;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

const EliminateJob = struct {
    numbers: []const u32,

    pub fn run(self: EliminateJob, ctx: *const Context, target: state.Target, conf: state.Conf, outcome: *Outcome) Exit {
        var ready = switch (prepare(ctx, target, conf, ctx.verbose, outcome)) {
            .ready => |ready| ready,
            .exit => |exit| return exit,
        };
        const numbers = uniqueSorted(ctx.arena, self.numbers) catch return outOfMemory(ctx, outcome);
        for (numbers) |num| {
            if (!hasRecord(ready.snapshots.records, num)) return outcome.fail(ctx, "snapshot {d} has no entry, nothing was changed", .{num});
        }
        ready.snapshots.eliminated = numbers;
        return planAndFinish(ctx, target, conf, &ready, .{ .eliminated = numbers }, outcome);
    }
};

fn writeFile(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn expectRefusal(config: @import("config.zig").Config, expected_err: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, "boot/EFI/limine/limine.conf", "${CMDLINE}=root=x\n# BEGIN limen kernels\n# END limen kernels\n");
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

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const Outcome = context.Outcome;
const state = @import("state.zig");
const store = @import("store.zig");
const record = @import("record.zig");
const layout = @import("layout.zig");
const esp_files = @import("esp.zig");
const restore = @import("restore.zig");
const snapshots = @import("snapshots.zig");
const commands = @import("commands.zig");
const limine_conf = @import("limine_conf.zig");
const report = @import("report.zig");
const verify_mod = @import("verify.zig");
const test_support = @import("test_support.zig");

const SourceDigests = std.StringHashMapUnmanaged(?record.Digest);

// The layout input is read on the first store file that needs a source, so a run where every store file is intact reads
// nothing beyond the ESP listing.
const Sources = struct {
    input: ?layout.Input = null,
    digests: SourceDigests = .empty,

    fn layoutInput(self: *Sources, ctx: *const Context, target: state.Target, failure: *state.ReadFailure) !layout.Input {
        if (self.input) |known| return known;
        const read = try state.readLayoutInput(ctx.io, ctx.arena, target, failure);
        self.input = read;
        return read;
    }
};

fn fail(failure: *state.ReadFailure, path: []const u8, err: anyerror) anyerror {
    failure.* = .{ .path = path, .err = err };
    return err;
}

fn byName(_: void, a: verify_mod.EmptyFile, b: verify_mod.EmptyFile) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn findListed(files: []const layout.EspFile, name: []const u8) ?layout.EspFile {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return file;
    }
    return null;
}

fn findStored(files: []const store.StoreFile, name: []const u8) ?store.StoreFile {
    for (files) |file| {
        if (std.mem.eql(u8, file.name, name)) return file;
    }
    return null;
}

fn hashSource(ctx: *const Context, target: state.Target, name: []const u8, cache: *SourceDigests, failure: *state.ReadFailure) !?record.Digest {
    if (cache.get(name)) |known| return known;
    const digest: ?record.Digest = store.hashFromDevice(ctx.io, target.esp, name) catch |err| blk: {
        if (verify_mod.readErrorState(err) == null) return fail(failure, try state.espDisplayPath(ctx.arena, target, name), err);
        break :blk null;
    };
    try cache.put(ctx.arena, name, digest);
    return digest;
}

fn findSource(
    ctx: *const Context,
    target: state.Target,
    file: verify_mod.Named,
    sources: *Sources,
    failure: *state.ReadFailure,
) !?verify_mod.Source {
    const input = try sources.layoutInput(ctx, target, failure);
    for (file.kernels) |kernel| {
        if (!restore.usableKernelName(kernel)) continue;
        const names = try layout.liveFiles(ctx.arena, input, kernel) orelse continue;
        const name = switch (file.role) {
            .vmlinuz => names.vmlinuz,
            .initramfs => names.initramfs,
        };
        const listed = findListed(input.esp_files, name) orelse continue;
        const digest = try hashSource(ctx, target, name, &sources.digests, failure) orelse continue;
        if (std.mem.eql(u8, &digest, &file.digest)) return .{ .name = name, .size = listed.size };
    }
    return null;
}

fn checkStore(
    ctx: *const Context,
    target: state.Target,
    named: []const verify_mod.Named,
    listing: store.Listing,
    failure: *state.ReadFailure,
) ![]const verify_mod.StoreCheck {
    var store_dir: ?Dir = null;
    defer if (store_dir) |dir| dir.close(ctx.io);
    var sources: Sources = .{};
    const checks = try ctx.arena.alloc(verify_mod.StoreCheck, named.len);
    for (named, checks) |file, *check| {
        const listed = findStored(listing.files, file.name) orelse {
            check.* = .{ .file = file, .state = .missing, .size = 0 };
            check.source = try findSource(ctx, target, file, &sources, failure);
            continue;
        };
        const path = try state.espDisplayPath(ctx.arena, target, try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ store.store_dir, file.name }));
        if (store_dir == null) store_dir = target.esp.openDir(ctx.io, store.store_dir, .{}) catch |err| return fail(failure, path, err);
        const found: verify_mod.StoreState = if (store.hashFromDevice(ctx.io, store_dir.?, file.name)) |digest|
            if (std.mem.eql(u8, &digest, &file.digest)) .intact else .damaged
        else |err|
            verify_mod.readErrorState(err) orelse return fail(failure, path, err);
        check.* = .{ .file = file, .state = found, .size = listed.size };
        if (found != .intact) check.source = try findSource(ctx, target, file, &sources, failure);
    }
    return checks;
}

const KernelFiles = struct { empty: []const verify_mod.EmptyFile, kernels: usize };

fn checkKernelFiles(ctx: *const Context, esp_root: []const layout.EspFile) Allocator.Error!KernelFiles {
    var empty: std.ArrayList(verify_mod.EmptyFile) = .empty;
    var versions: std.ArrayList([]const u8) = .empty;
    for (esp_root) |file| {
        const parsed = layout.kernelFileName(file.name) orelse continue;
        if (file.size == 0) try empty.append(ctx.arena, .{ .name = file.name, .role = parsed.role });
        const seen = for (versions.items) |version| {
            if (std.mem.eql(u8, version, parsed.version)) break true;
        } else false;
        if (!seen) try versions.append(ctx.arena, parsed.version);
    }
    std.mem.sort(verify_mod.EmptyFile, empty.items, {}, byName);
    return .{ .empty = empty.items, .kernels = versions.items.len };
}

const EfiFindings = struct { checks: []const verify_mod.EfiCheck, missing_dir: ?[]const u8 };
const no_efi: EfiFindings = .{ .checks = &.{}, .missing_dir = null };

fn checkEfi(ctx: *const Context, target: state.Target, conf: state.Conf, failure: *state.ReadFailure) !EfiFindings {
    const read = try state.readEfiBinaries(ctx.io, ctx.arena, target.root, target.root_display, conf, ctx.config.efi_dir, true, failure);
    const checks = try ctx.arena.alloc(verify_mod.EfiCheck, read.binaries.len);
    for (read.binaries, checks) |binary, *check| check.* = .{ .name = binary.name, .differs = binary.differs };
    return .{ .checks = checks, .missing_dir = read.missing_dir };
}

pub fn readFindings(ctx: *const Context, target: state.Target, conf: ?state.Conf, env: snapshots.Environment, failure: *state.ReadFailure) !verify_mod.Findings {
    const records = try state.readRecords(ctx.io, ctx.arena, target, failure);
    const listing = store.listStore(ctx.io, ctx.arena, target.esp) catch |err|
        return fail(failure, try state.espDisplayPath(ctx.arena, target, store.store_dir), err);
    const esp_root = esp_files.listFiles(ctx.io, ctx.arena, target.esp) catch |err|
        return fail(failure, target.esp_display, err);
    const named = try verify_mod.namedFiles(ctx.arena, records.records);
    const checks = try checkStore(ctx, target, named, listing, failure);
    const kernel_files = try checkKernelFiles(ctx, esp_root);
    const check_efi = env.booted == .normal and ctx.config.update_efi;
    const efi: EfiFindings = if (check_efi) if (conf) |c| try checkEfi(ctx, target, c, failure) else no_efi else no_efi;
    return .{ .store = checks, .empty = kernel_files.empty, .kernels = kernel_files.kernels, .efi = efi.checks, .efi_dir_missing = efi.missing_dir };
}

fn reportPaths(ctx: *const Context, target: state.Target) Allocator.Error!verify_mod.Paths {
    return .{
        .esp = std.mem.trimEnd(u8, target.esp_display, "/"),
        .conf_dir = if (target.conf) |conf| std.fs.path.dirname(conf.display) orelse "" else "",
        .efi_dir = std.mem.trimEnd(u8, try state.efiDirDisplay(ctx.arena, ctx.root_display, ctx.config.efi_dir), "/"),
    };
}

fn storeRepairable(ctx: *const Context, target: state.Target, env: snapshots.Environment) bool {
    if (env.booted != .normal or env.support != .active) return false;
    const conf = target.conf orelse return false;
    var failure: state.ReadFailure = undefined;
    const text = state.readConfText(ctx.io, ctx.arena, conf, &failure) catch return false;
    return switch (limine_conf.parse(text, ctx.config.cmdline_macro)) {
        .ok => |parsed| parsed.snapshots != null,
        .problem => false,
    };
}

pub fn verify(ctx: *const Context, repair: bool) Exit {
    if (repair) return commands.runLocked(ctx, .interactive, "verify", .normal_only, RepairJob{});
    var read_failure: state.ReadFailure = undefined;
    const target = state.openTarget(ctx.io, ctx.arena, ctx.root, ctx.root_display, ctx.config, &read_failure) catch |err| {
        report.printReadFailure(ctx, err, read_failure);
        return .failure;
    } orelse {
        report.printMissingEsp(ctx);
        return .failure;
    };
    defer target.esp.close(ctx.io);
    defer if (target.conf) |conf| conf.dir.close(ctx.io);

    const env = commands.snapshotEnvironment(ctx) catch {
        report.printReadFailure(ctx, error.OutOfMemory, read_failure);
        return .failure;
    };
    const findings = readFindings(ctx, target, target.conf, env, &read_failure) catch |err| {
        report.printReadFailure(ctx, err, read_failure);
        return .failure;
    };
    const paths = reportPaths(ctx, target) catch {
        report.printReadFailure(ctx, error.OutOfMemory, read_failure);
        return .failure;
    };
    const repairable: verify_mod.Repairable = .{ .store = storeRepairable(ctx, target, env), .efi = env.booted == .normal };
    if (findings.efi_dir_missing) |dir| {
        ctx.err.print("limen: warning: efi_dir {s} does not exist, the EFI binary was not checked\n", .{dir}) catch {};
    }
    verify_mod.writeReport(ctx.out, findings, paths, repairable) catch return .failure;
    return if (verify_mod.problemCount(findings) > 0) .failure else .ok;
}

fn restorePreface(arena: Allocator, target: state.Target, restores: []const snapshots.NewFile, left: usize) Allocator.Error!report.Preface {
    var planned: Io.Writer.Allocating = .init(arena);
    var done: Io.Writer.Allocating = .init(arena);
    var log: Io.Writer.Allocating = .init(arena);
    for (restores, 0..) |restored, i| {
        const name = restored.digest[0..store.name_len];
        const store_path = try state.espDisplayPath(arena, target, try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, name }));
        const source = try state.espDisplayPath(arena, target, restored.source);
        planned.writer.print("limen: would restore {s} from {s}\n", .{ store_path, source }) catch return error.OutOfMemory;
        done.writer.print("limen: restored {s} from {s}\n", .{ store_path, source }) catch return error.OutOfMemory;
        log.writer.print("{s}restored {s} from {s}", .{ if (i == 0) "" else ", ", name, restored.source }) catch return error.OutOfMemory;
    }
    return .{
        .planned = planned.written(),
        .done = done.written(),
        .log = log.written(),
        .withheld = "the entries it was repairing",
        .failure_suffix = ", run limen verify --repair again",
        .log_suffix = if (left == 0) "" else try std.fmt.allocPrint(arena, ", {d} {s} left", .{ left, if (left == 1) "problem" else "problems" }),
    };
}

fn storeLeftReason(ctx: *const Context, env: snapshots.Environment, conf: state.Conf) []const u8 {
    return switch (env.support) {
        .inactive => |why| std.fmt.allocPrint(ctx.arena, "snapshot support is inactive ({s})", .{report.inactiveReason(ctx, why)}) catch "snapshot support is inactive",
        .off => "snapshots = off",
        .active => std.fmt.allocPrint(ctx.arena, "{s} has no snapshots block", .{conf.display}) catch "limine.conf has no snapshots block",
    };
}

const RepairJob = struct {
    pub fn run(_: RepairJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        var read_failure: state.ReadFailure = undefined;
        const findings = readFindings(ctx, target, conf, env, &read_failure) catch |err| return report.failRead(ctx, outcome, err, read_failure);
        const repair = verify_mod.repairInput(ctx.arena, findings) catch return report.failOutOfMemory(ctx, outcome);
        var preface: report.Preface = .{};
        const planned = switch (commands.readAndPlan(ctx, target, conf, env, .interactive, .{ .repair = repair }, &preface, outcome)) {
            .planned => |planned| planned,
            .exit => |exit| return exit,
        };
        const plan = planned.plan;
        const input = planned.input;
        const records_planned = planned.records_planned;
        const left = verify_mod.leftProblemCount(findings, records_planned);
        const restore_preface = restorePreface(ctx.arena, target, plan.restores, left) catch return report.failOutOfMemory(ctx, outcome);
        const exit = report.finish(ctx, target, conf, input, planned.largest, plan, restore_preface, outcome);
        if (exit == .failure or left == 0) return exit;
        const paths = reportPaths(ctx, target) catch return report.failOutOfMemory(ctx, outcome);
        if (!records_planned and verify_mod.storeProblems(findings) > 0) {
            ctx.out.print("limen: {s}, so the store was left as it is\n", .{storeLeftReason(ctx, env, conf)}) catch {};
        }
        verify_mod.writeLeftProblems(ctx.out, findings, paths, records_planned) catch {};
        return .failure;
    }
};

test "a record whose kernel is no plain file name gets no source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try test_support.writeFile(tmp.dir, "x", "payload\n");
    const wanted = try store.hashFile(testing.io, tmp.dir, "x");
    const other: record.Digest = @splat('e');
    try test_support.writeFile(tmp.dir, try std.fmt.allocPrint(arena, "boot/limen/store/{s}", .{wanted[0..store.name_len]}), "damaged\n");
    try tmp.dir.createDirPath(testing.io, "boot/vmlinuz-");
    try test_support.writeFile(tmp.dir, "boot/limen/records/1", try std.fmt.allocPrint(
        arena,
        "limen 1\nkernel /../../x\nvmlinuz {s}\ninitramfs {s}\n",
        .{ wanted, other },
    ));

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
    var failure: state.ReadFailure = undefined;
    const target = (try state.openTarget(testing.io, arena, tmp.dir, "", ctx.config, &failure)).?;
    defer target.esp.close(testing.io);
    const findings = try readFindings(&ctx, target, target.conf, try commands.snapshotEnvironment(&ctx), &failure);
    try testing.expectEqual(@as(usize, 2), findings.store.len);
    try testing.expectEqual(verify_mod.StoreState.damaged, findings.store[0].state);
    try testing.expect(findings.store[0].source == null);
    try testing.expectEqual(verify_mod.StoreState.missing, findings.store[1].state);
    try testing.expect(findings.store[1].source == null);
}

test "an intact store reads no layout input" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.3-arch1-1/modules.builtin", "");
    try test_support.writeFile(tmp.dir, "usr/lib/modules/6.18.3-arch1-1/pkgbase", "linux\n");
    try tmp.dir.createDirPath(testing.io, "boot");
    try test_support.writeFile(tmp.dir, "boot/vmlinuz-linux", "kernel\n");
    try tmp.dir.setFilePermissions(testing.io, "boot/vmlinuz-linux", @fromBackingInt(@intCast(0)), .{});
    if (tmp.dir.openFile(testing.io, "boot/vmlinuz-linux", .{})) |readable| {
        readable.close(testing.io);
        return error.SkipZigTest;
    } else |_| {}
    const kept = try test_support.writeStoreFile(try tmp.dir.openDir(testing.io, "boot", .{}), "payload\n");
    try test_support.writeFile(tmp.dir, "boot/limen/records/1", try std.fmt.allocPrint(
        arena,
        "limen 1\nkernel 6.18.3-arch1-1\nvmlinuz {s}\ninitramfs {s}\n",
        .{ kept, kept },
    ));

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
    var failure: state.ReadFailure = undefined;
    const target = (try state.openTarget(testing.io, arena, tmp.dir, "", ctx.config, &failure)).?;
    defer target.esp.close(testing.io);
    const findings = try readFindings(&ctx, target, target.conf, try commands.snapshotEnvironment(&ctx), &failure);
    try testing.expectEqual(verify_mod.StoreState.intact, findings.store[0].state);
}

test "the report prints store paths like the repair does when the ESP is the root" {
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
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/", .conf = null };
    const paths = try reportPaths(&ctx, target);
    const repair_path = try state.espDisplayPath(arena, target, "limen/store/x");
    const report_path = try std.fmt.allocPrint(arena, "{s}/limen/store/x", .{paths.esp});
    try testing.expectEqualStrings("/limen/store/x", repair_path);
    try testing.expectEqualStrings(repair_path, report_path);
}

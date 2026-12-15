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
const plan_mod = @import("plan.zig");
const verify_mod = @import("verify.zig");
const enroll = @import("enroll.zig");
const efi_binary = @import("efi_binary.zig");
const kernels_block = @import("kernels.zig");
const test_support = @import("test_support.zig");

const SourceDigests = std.StringHashMapUnmanaged(?record.Digest);

// The layout input is read on the first store file that needs a source, so a run where every store file is intact reads
// nothing beyond the ESP listing.
const Sources = struct {
    input: ?layout.Input = null,
    digests: SourceDigests = .empty,
    installed: ?[]const []const u8 = null,

    fn layoutInput(self: *Sources, ctx: *const Context, target: state.Target, failure: *state.ReadFailure) !layout.Input {
        if (self.input) |known| return known;
        const read = try state.readLayoutInput(ctx.io, ctx.arena, target, failure);
        self.input = read;
        return read;
    }

    /// The versions of the kernels in the ESP root, with or without modules, whose files can restore a copy that the
    /// kernels block names.
    fn installedKernels(self: *Sources, ctx: *const Context, target: state.Target, failure: *state.ReadFailure) ![]const []const u8 {
        if (self.installed) |known| return known;
        const discovery = try layout.discover(ctx.arena, try self.layoutInput(ctx, target, failure));
        var versions: std.ArrayList([]const u8) = .empty;
        for ([_][]const layout.Kernel{ discovery.kernels, discovery.skipped }) |kernels| {
            for (kernels) |kernel| try versions.append(ctx.arena, kernel.version);
        }
        self.installed = versions.items;
        return versions.items;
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
    const installed: []const []const u8 = if (file.installed) try sources.installedKernels(ctx, target, failure) else &.{};
    for ([_][]const []const u8{ file.kernels, installed }) |kernels| for (kernels) |kernel| {
        if (!restore.usableKernelName(kernel)) continue;
        const names = try layout.liveFiles(ctx.arena, input, kernel) orelse continue;
        const name = switch (file.role) {
            .vmlinuz => names.vmlinuz,
            .initramfs => names.initramfs,
        };
        const listed = findListed(input.esp_files, name) orelse continue;
        const digest = try hashSource(ctx, target, name, &sources.digests, failure) orelse continue;
        if (std.mem.eql(u8, &digest, &file.digest)) return .{ .name = name, .size = listed.size };
    };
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

const EfiFindings = struct {
    checks: []const verify_mod.EfiCheck = &.{},
    kept: []const enroll.Kept = &.{},
    dir_problem: ?plan_mod.EfiDirProblem = null,
};

/// Compares each binary with its package as a run does, so that a pair the run keeps or leaves as it is is no problem.
fn checkEfi(ctx: *const Context, target: state.Target, limine: state.LimineRead, failure: *state.ReadFailure) !EfiFindings {
    const read = try state.readEfiBinaries(ctx.io, ctx.arena, target, ctx.config.efi_dir, limine, failure);
    const checks = try ctx.arena.alloc(verify_mod.EfiCheck, read.binaries.len);
    var kept: std.ArrayList(enroll.Kept) = .empty;
    for (read.binaries, checks) |binary, *check| {
        const pairing = try enroll.pairing(ctx.arena, ctx.config.secure_boot, limine.binaries, binary);
        check.* = .{ .path = binary.path, .source = binary.source, .differs = pairing == .update };
        if (pairing == .kept) try kept.append(ctx.arena, .{ .path = binary.path, .source = binary.source, .reason = pairing.kept });
    }
    return .{ .checks = checks, .kept = kept.items, .dir_problem = read.dir_problem };
}

/// What limine.conf and the Limine binaries that read it give: the binaries, the checks of their enrolled hashes and,
/// with `secure_boot` on, the store copies the kernels block names and the paths without a hash.
const ConfFindings = struct {
    limine: ?state.LimineRead = null,
    enrolled: []const verify_mod.EnrolledCheck = &.{},
    kernel_copies: []const verify_mod.KernelCopy = &.{},
    unhashed: []const verify_mod.Unhashed = &.{},
};

fn checkConf(ctx: *const Context, target: state.Target, conf: state.Conf, failure: *state.ReadFailure) !ConfFindings {
    const limine = try state.readLimineBinaries(ctx.io, ctx.arena, target, conf, true, failure);
    var found: ConfFindings = .{ .limine = limine, .enrolled = try checkEnrolled(ctx, conf, limine.binaries, failure) };
    if (!ctx.config.secure_boot) return found;
    const text = try state.readConfText(ctx.io, ctx.arena, conf, failure);
    found.kernel_copies = try kernelCopies(ctx.arena, text);
    if (checksHashes(limine.binaries, conf.esp_path)) found.unhashed = try verify_mod.unhashedPaths(ctx.arena, text);
    return found;
}

/// Compares the hash enrolled in each binary that reads limine.conf with the digest of what the device holds of it,
/// which is what Limine hashes at boot.
fn checkEnrolled(ctx: *const Context, conf: state.Conf, binaries: []const plan_mod.LimineBinary, failure: *state.ReadFailure) ![]const verify_mod.EnrolledCheck {
    var checks: std.ArrayList(verify_mod.EnrolledCheck) = .empty;
    var conf_digest: ?record.Digest = null;
    for (binaries) |binary| {
        // A wider slot than this Limine's holds a hash limen cannot compare.
        const at = switch (binary.slot) {
            .enrolled => |at| at,
            .none, .plain, .wider => continue,
        };
        if (!enroll.readsLimenConf(binary, conf.esp_path)) continue;
        if (conf_digest == null) conf_digest = store.hashFromDevice(ctx.io, conf.dir, conf.name) catch |err|
            return fail(failure, conf.display, err);
        try checks.append(ctx.arena, .{ .path = binary.path, .matches = std.mem.eql(u8, efi_binary.slotText(binary.bytes, at), &conf_digest.?) });
    }
    return checks.items;
}

/// Under Secure Boot, Limine started from a signed binary with limine.conf's hash enrolled refuses every path that
/// carries no hash.
fn checksHashes(binaries: []const plan_mod.LimineBinary, conf_path: []const u8) bool {
    for (binaries) |binary| {
        if (binary.signed and efi_binary.isEnrolled(binary.slot) and enroll.readsLimenConf(binary, conf_path)) return true;
    }
    return false;
}

fn kernelCopies(arena: Allocator, text: []const u8) Allocator.Error![]const verify_mod.KernelCopy {
    const blocks = switch (limine_conf.findBlocks(text)) {
        .ok => |blocks| blocks,
        .problem => return &.{},
    };
    const span = blocks.kernels orelse return &.{};
    return kernels_block.hashedCopies(arena, text[span.start..span.end]);
}

pub fn readFindings(ctx: *const Context, target: state.Target, conf: ?state.Conf, env: snapshots.Environment, failure: *state.ReadFailure) !verify_mod.Findings {
    const records = try state.readRecords(ctx.io, ctx.arena, target, failure);
    const listing = store.listStore(ctx.io, ctx.arena, target.esp) catch |err|
        return fail(failure, try state.espDisplayPath(ctx.arena, target, store.store_dir), err);
    const esp_root = esp_files.listFiles(ctx.io, ctx.arena, target.esp) catch |err|
        return fail(failure, target.esp_display, err);
    const conf_found: ConfFindings = if (conf) |c| try checkConf(ctx, target, c, failure) else .{};
    const named = try verify_mod.namedFiles(ctx.arena, records.records, conf_found.kernel_copies);
    const checks = try checkStore(ctx, target, named, listing, failure);
    const kernel_files = try checkKernelFiles(ctx, esp_root);
    // In a snapshot boot efi_dir is the snapshot's.
    const check_efi = env.booted == .normal and ctx.config.update_efi;
    const efi: EfiFindings = if (check_efi) if (conf_found.limine) |limine| try checkEfi(ctx, target, limine, failure) else .{} else .{};
    return .{
        .store = checks,
        .empty = kernel_files.empty,
        .kernels = kernel_files.kernels,
        .efi = efi.checks,
        .efi_dir_problem = efi.dir_problem,
        .efi_unreadable = if (conf_found.limine) |limine| limine.unreadable else &.{},
        .efi_kept = efi.kept,
        .enrolled = conf_found.enrolled,
        .unhashed = conf_found.unhashed,
        .secure_boot = ctx.config.secure_boot,
    };
}

fn reportPaths(target: state.Target) verify_mod.Paths {
    return .{ .esp = std.mem.trimEnd(u8, target.esp_display, "/"), .conf = if (target.conf) |conf| conf.display else "" };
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
    const paths = reportPaths(target);
    const normal_boot = env.booted == .normal;
    const repairable: verify_mod.Repairable = .{
        .store = storeRepairable(ctx, target, env),
        .efi = normal_boot,
        .enrolled = normal_boot and ctx.config.secure_boot,
        .kernel_copies = normal_boot and ctx.config.secure_boot,
    };
    report.warnEfiDir(ctx.err, findings.efi_dir_problem, "checked");
    report.warnKept(ctx.err, target, findings.efi_kept);
    report.warnEfiUnreadable(ctx.err, findings.efi_unreadable);
    verify_mod.writeUnhashed(ctx.err, findings, paths) catch {};
    verify_mod.writeReport(ctx.out, findings, paths, repairable) catch return .failure;
    return if (verify_mod.problemCount(findings) > 0) .failure else .ok;
}

/// The plan's store copies that restore a damaged or missing store file, a record's or one the kernels block names.
fn restoredCopies(arena: Allocator, plan: plan_mod.Plan, findings: verify_mod.Findings) Allocator.Error![]const plan_mod.StoreCopy {
    var restored: std.ArrayList(plan_mod.StoreCopy) = .empty;
    for (plan.store_copies) |copy| {
        for (findings.store) |check| {
            if (check.state == .intact or !std.mem.eql(u8, &check.file.digest, &copy.digest)) continue;
            try restored.append(arena, copy);
            break;
        }
    }
    return restored.items;
}

fn restorePreface(arena: Allocator, target: state.Target, restores: []const plan_mod.StoreCopy, left: usize) Allocator.Error!report.Preface {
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
        .again = "limen verify --repair",
        .always_again = true,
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
        const repaired: verify_mod.Repaired = .{ .records_planned = planned.records_planned, .copies = plan.store_copies };
        const left = verify_mod.leftProblemCount(findings, repaired);
        const restored = restoredCopies(ctx.arena, plan, findings) catch return report.failOutOfMemory(ctx, outcome);
        const restore_preface = restorePreface(ctx.arena, target, restored, left) catch return report.failOutOfMemory(ctx, outcome);
        const exit = report.finish(ctx, target, conf, input, planned.largest, plan, restore_preface, outcome);
        if (exit == .failure or left == 0) return exit;
        const paths = reportPaths(target);
        if (verify_mod.leftStoreProblems(findings, repaired) > 0) {
            ctx.out.print("limen: {s}, so the store was left as it is\n", .{storeLeftReason(ctx, env, conf)}) catch {};
        }
        verify_mod.writeLeftProblems(ctx.out, findings, paths, repaired) catch {};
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

test "verify warns about a candidate that cannot be read also when it checks no EFI binary" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try test_support.writeFile(tmp.dir, "boot/EFI/Microsoft/x.efi", "windows");
    try tmp.dir.setFilePermissions(testing.io, "boot/EFI/Microsoft/x.efi", @fromBackingInt(0), .{});

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{ .update_efi = false },
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    var failure: state.ReadFailure = undefined;
    const target = (try state.openTarget(testing.io, arena, tmp.dir, "", ctx.config, &failure)).?;
    defer target.esp.close(testing.io);
    defer target.conf.?.dir.close(testing.io);
    const findings = try readFindings(&ctx, target, target.conf, try commands.snapshotEnvironment(&ctx), &failure);
    try testing.expectEqual(1, findings.efi_unreadable.len);
    try testing.expectEqualStrings("/boot/EFI/Microsoft/x.efi", findings.efi_unreadable[0].path);
}

test "the report prints store paths like the repair does when the ESP is the root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const target: state.Target = .{ .root = tmp.dir, .root_display = "", .esp = tmp.dir, .esp_display = "/", .conf = null };
    const paths = reportPaths(target);
    const repair_path = try state.espDisplayPath(arena, target, "limen/store/x");
    const report_path = try std.fmt.allocPrint(arena, "{s}/limen/store/x", .{paths.esp});
    try testing.expectEqualStrings("/limen/store/x", repair_path);
    try testing.expectEqualStrings(repair_path, report_path);
}

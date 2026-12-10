const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const state = @import("state.zig");
const store = @import("store.zig");
const record = @import("record.zig");
const layout = @import("layout.zig");
const restore = @import("restore.zig");
const snapshots = @import("snapshots.zig");
const commands = @import("commands.zig");
const esp_files = @import("esp.zig");
const report = @import("report.zig");
const verify_mod = @import("verify.zig");
const test_support = @import("test_support.zig");

const SourceDigests = std.StringHashMapUnmanaged(?record.Digest);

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
    esp_root: []const layout.EspFile,
    file: verify_mod.Named,
    cache: *SourceDigests,
    failure: *state.ReadFailure,
) !?verify_mod.Source {
    for (file.kernels) |kernel| {
        if (!restore.usableKernelName(kernel)) continue;
        const names = try layout.kernelFiles(ctx.arena, kernel);
        const name = switch (file.role) {
            .vmlinuz => names.vmlinuz,
            .initramfs => names.initramfs,
        };
        const listed = findListed(esp_root, name) orelse continue;
        const digest = try hashSource(ctx, target, name, cache, failure) orelse continue;
        if (std.mem.eql(u8, &digest, &file.digest)) return .{ .name = name, .size = listed.size };
    }
    return null;
}

fn checkStore(
    ctx: *const Context,
    target: state.Target,
    named: []const verify_mod.Named,
    listing: store.Listing,
    esp_root: []const layout.EspFile,
    failure: *state.ReadFailure,
) ![]const verify_mod.StoreCheck {
    var store_dir: ?Dir = null;
    defer if (store_dir) |dir| dir.close(ctx.io);
    var cache: SourceDigests = .empty;
    const checks = try ctx.arena.alloc(verify_mod.StoreCheck, named.len);
    for (named, checks) |file, *check| {
        const listed = findStored(listing.files, file.name) orelse {
            check.* = .{ .file = file, .state = .missing, .size = 0 };
            check.source = try findSource(ctx, target, esp_root, file, &cache, failure);
            continue;
        };
        const path = try state.espDisplayPath(ctx.arena, target, try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ store.store_dir, file.name }));
        if (store_dir == null) store_dir = target.esp.openDir(ctx.io, store.store_dir, .{}) catch |err| return fail(failure, path, err);
        const found: verify_mod.StoreState = if (store.hashFromDevice(ctx.io, store_dir.?, file.name)) |digest|
            if (std.mem.eql(u8, &digest, &file.digest)) .intact else .damaged
        else |err|
            verify_mod.readErrorState(err) orelse return fail(failure, path, err);
        check.* = .{ .file = file, .state = found, .size = listed.size };
        if (found != .intact) check.source = try findSource(ctx, target, esp_root, file, &cache, failure);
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

fn checkEfi(ctx: *const Context, target: state.Target, conf: state.Conf, failure: *state.ReadFailure) ![]const verify_mod.EfiCheck {
    const binaries = try state.readEfiBinaries(ctx.io, ctx.arena, target.root, target.root_display, conf, true, failure);
    const checks = try ctx.arena.alloc(verify_mod.EfiCheck, binaries.len);
    for (binaries, checks) |binary, *check| check.* = .{ .name = binary.name, .differs = binary.differs };
    return checks;
}

pub fn readFindings(ctx: *const Context, target: state.Target, conf: ?state.Conf, env: snapshots.Environment, failure: *state.ReadFailure) !verify_mod.Findings {
    const records = try state.readRecords(ctx.io, ctx.arena, target, failure);
    const listing = store.listStore(ctx.io, ctx.arena, target.esp) catch |err|
        return fail(failure, try state.espDisplayPath(ctx.arena, target, store.store_dir), err);
    const esp_root = esp_files.listFiles(ctx.io, ctx.arena, target.esp) catch |err|
        return fail(failure, target.esp_display, err);
    const named = try verify_mod.namedFiles(ctx.arena, records.records);
    const checks = try checkStore(ctx, target, named, listing, esp_root, failure);
    const kernel_files = try checkKernelFiles(ctx, esp_root);
    const check_efi = env.booted == .normal and ctx.config.update_efi;
    const efi: []const verify_mod.EfiCheck = if (check_efi) if (conf) |c| try checkEfi(ctx, target, c, failure) else &.{} else &.{};
    return .{ .store = checks, .empty = kernel_files.empty, .kernels = kernel_files.kernels, .efi = efi };
}

pub fn verify(ctx: *const Context) Exit {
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
    const package = std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ ctx.root_display, state.package_efi_dir }) catch {
        report.printReadFailure(ctx, error.OutOfMemory, read_failure);
        return .failure;
    };
    const paths: verify_mod.Paths = .{
        .esp = target.esp_display,
        .conf_dir = if (target.conf) |conf| std.fs.path.dirname(conf.display) orelse "" else "",
        .package = package,
    };
    verify_mod.writeReport(ctx.out, findings, paths, env.booted == .normal) catch return .failure;
    return if (verify_mod.problemCount(findings) > 0) .failure else .ok;
}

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

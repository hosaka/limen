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
const plan_mod = @import("plan.zig");
const enroll = @import("enroll.zig");
const init_mod = @import("init.zig");
const limine_conf = @import("limine_conf.zig");
const limine_menu = @import("limine_menu.zig");
const execute_mod = @import("execute.zig");
const snapshots = @import("snapshots.zig");
const commands = @import("commands.zig");
const test_support = @import("test_support.zig");
const report = @import("report.zig");
const lock = @import("lock.zig");
const log = @import("log.zig");

pub fn init(ctx: *const Context, cmdline_arg: ?[]const u8) Exit {
    const job: InitJob = .{ .cmdline_arg = cmdline_arg };
    return commands.runLocked(ctx, .interactive, "init", .normal_only, job);
}

const InitJob = struct {
    cmdline_arg: ?[]const u8,

    pub fn run(self: InitJob, ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, outcome: *Outcome) Exit {
        return initLocked(ctx, target, conf, env, self.cmdline_arg, outcome);
    }
};

fn initLocked(ctx: *const Context, target: state.Target, conf: state.Conf, env: snapshots.Environment, cmdline_arg: ?[]const u8, outcome: *Outcome) Exit {
    const macro_name = ctx.config.cmdline_macro;
    var read_failure: state.ReadFailure = undefined;
    const text = state.readConfText(ctx.io, ctx.arena, conf, &read_failure) catch |err| {
        return report.failRead(ctx, outcome, err, read_failure);
    };
    const add_snapshots = env.support == .active;
    const prepared = init_mod.prepare(ctx.arena, text, macro_name, cmdline_arg orelse ctx.running_cmdline, add_snapshots) catch
        return outcome.fail(ctx, report.plan_out_of_memory, .{});
    const change = switch (prepared) {
        .ready => {
            ctx.out.print("limen: {s} is already set up, nothing was changed\n", .{conf.display}) catch {};
            outcome.text = "already set up";
            return .ok;
        },
        .needs_cmdline => return outcome.fail(ctx, "the ${{{s}}}= line is missing and the kernel command line is unknown; pass it with --cmdline, nothing was changed", .{macro_name}),
        .problem => |problem| return outcome.fail(ctx, "{s}, nothing was changed", .{report.describeProblem(ctx, problem, conf.display)}),
        .change => |change| change,
    };
    const limine = state.readLimineBinaries(ctx.io, ctx.arena, target, conf, false, &read_failure) catch |err|
        return report.failRead(ctx, outcome, err, read_failure);
    const binaries = switch (enroll.plan(ctx.arena, .{
        .secure_boot = ctx.config.secure_boot,
        .limine = limine.binaries,
        .updates = &.{},
        .conf_path = conf.esp_path,
        .current_conf = text,
        .interim_conf = null,
        .final_conf = change.new_text,
    }) catch return outcome.fail(ctx, report.plan_out_of_memory, .{})) {
        .ok => |planned| planned,
        .refused => |refusal| {
            const why = report.describeBinariesRefusal(ctx.arena, target, refusal) catch
                return outcome.fail(ctx, report.plan_out_of_memory, .{});
            return outcome.fail(ctx, "{s}, nothing was changed", .{why});
        },
    };

    if (change.added_block) {
        if (limine_menu.globalOption(text, "default_entry") != null) {
            ctx.err.print("limen: warning: {s} sets default_entry, the new first entry can change which entry it selects\n", .{conf.display}) catch {};
        }
        if (limine_menu.setsRememberLastEntry(text)) {
            ctx.err.print("limen: warning: {s} sets remember_last_entry, so Limine boots the last chosen entry until limen's is picked once\n", .{conf.display}) catch {};
        }
    }
    if (change.added_macro) {
        switch (limine_conf.parse(change.new_text, macro_name)) {
            .ok => |parsed| report.warnRootSubvolume(ctx, conf.display, parsed.macro_value),
            .problem => {},
        }
    }
    report.warnForeign(ctx.arena, ctx.err, target, binaries.foreign);
    report.warnEfiUnreadable(ctx.err, limine.unreadable);
    if (ctx.dry_run) {
        report.printBinaryWrites(ctx, target, .planned, binaries.final);
        ctx.out.print("limen: {s} would change to:\n{s}", .{ conf.display, change.new_text }) catch {};
        return .ok;
    }

    const written: plan_mod.Plan = .{
        .efi_updates = &.{},
        .current_conf = text,
        .new_conf = change.new_text,
        .kernels = &.{},
        .skipped = &.{},
        .binaries = binaries,
    };
    var staged = report.prepareBinaries(ctx, target, conf, written, outcome) orelse return .failure;
    defer staged.discard(ctx.io);
    var failure: execute_mod.Failure = undefined;
    execute_mod.execute(ctx.io, ctx.arena, target, conf, written, &staged, &failure) catch {
        report.printBinaryWrites(ctx, target, .done, binaries.final[0..failure.binaries_published]);
        // A sync refuses a limine.conf without the kernels block, so only init enrolls the binaries again.
        return report.failWrite(ctx, outcome, conf, failure, .{ .again = "limen init" });
    };
    report.printBinaryWrites(ctx, target, .done, binaries.final);

    const added = describeAdded(ctx.arena, macro_name, change) catch "the missing lines";
    ctx.out.print("limen: added {s} to {s}, previous version in {s}.old\n", .{ added, conf.display, conf.name }) catch {};
    ctx.out.writeAll("limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n") catch {};
    outcome.text = std.fmt.allocPrint(ctx.arena, "added {s}", .{added}) catch "";
    return .ok;
}

fn describeAdded(arena: Allocator, macro_name: []const u8, change: init_mod.Change) Allocator.Error![]const u8 {
    if (!change.added_block) return std.fmt.allocPrint(arena, "the ${{{s}}}= line", .{macro_name});
    const blocks: []const u8 = if (change.added_snapshots) "the limen kernels and snapshots blocks" else "the limen kernels block";
    if (!change.added_macro) return blocks;
    return std.fmt.allocPrint(arena, "the ${{{s}}}= line and {s}", .{ macro_name, blocks });
}

fn runInit(arena: Allocator, root: Dir, dry_run: bool, cmdline_arg: ?[]const u8, running_cmdline: ?[]const u8) !commands.Captured {
    return runInitLive(arena, root, dry_run, cmdline_arg, running_cmdline, null);
}

fn runInitLive(arena: Allocator, root: Dir, dry_run: bool, cmdline_arg: ?[]const u8, running_cmdline: ?[]const u8, live: ?snapshots.Live) !commands.Captured {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = root,
        .root_display = "",
        .config = .{},
        .dry_run = dry_run,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
        .lock_timeout = .fromSeconds(1),
        .running_cmdline = running_cmdline,
        .live = live,
        .snapshots_dir_subvolume_override = true,
    };
    return .{ .exit = init(&ctx, cmdline_arg), .out = out.written(), .err = err.written() };
}

const bare_conf = "timeout: 3\n\n/Windows\n    protocol: efi\n";

fn populateBare(dir: Dir) !void {
    try test_support.populate(dir, true, true);
    try test_support.writeFile(dir, test_support.conf_path, bare_conf);
}

test "init adds the macro and the block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n",
        try tmp.dir.readFile(testing.io, test_support.conf_path, &buf),
    );
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, test_support.conf_path ++ ".old", &buf));
    try testing.expectEqualStrings(
        "limen: added the ${CMDLINE}= line and the limen kernels block to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\n" ++
            "limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n",
        result.out,
    );
    const logged = try tmp.dir.readFile(testing.io, "var/log/limen.log", &buf);
    try testing.expect(std.mem.endsWith(u8, logged, "init: added the ${CMDLINE}= line and the limen kernels block\n"));
}

test "init adds the snapshots pair when snapshot support is active" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);
    try tmp.dir.createDirPath(testing.io, ".snapshots");

    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", test_support.active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Windows\n    protocol: efi\n",
        try tmp.dir.readFile(testing.io, test_support.conf_path, &buf),
    );
    try testing.expectEqualStrings(
        "limen: added the ${CMDLINE}= line and the limen kernels and snapshots blocks to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\n" ++
            "limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n",
        result.out,
    );
}

test "init leaves out the snapshots pair without the snapshots directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", test_support.active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n",
        try tmp.dir.readFile(testing.io, test_support.conf_path, &buf),
    );
}

test "init warns when the command line it writes does not name the root subvolume" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", test_support.active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(
        "limen: warning: ${CMDLINE} in /boot/EFI/limine/limine.conf does not name the root subvolume, add rootflags=subvol=/@ so that a rollback boots the restored root\n",
        result.err,
    );
}

test "init leaves a file with the kernels pair unchanged when snapshot support is active" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);

    const result = try runInitLive(arena, tmp.dir, false, null, null, test_support.active_live);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("limen: /boot/EFI/limine/limine.conf is already set up, nothing was changed\n", result.out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, test_support.conf_path ++ ".old", .{}));
}

test "init refuses in a snapshot boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    var live = test_support.active_live;
    live.cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n";
    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", live);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: booted into snapshot 4, the ESP was not changed\n", result.err);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, test_support.conf_path ++ ".old", .{}));
}

test "init refuses in a snapshot boot before it reads limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);
    try tmp.dir.deleteFile(testing.io, test_support.conf_path);
    try tmp.dir.createDirPath(testing.io, test_support.conf_path);

    var live = test_support.active_live;
    live.cmdline = "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot\n";
    const result = try runInitLive(arena, tmp.dir, false, null, "root=UUID=x rw", live);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("limen: booted into snapshot 4, the ESP was not changed\n", result.err);
}

test "--cmdline wins over the running command line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, false, "root=UUID=y ro", "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    var buf: [1024]u8 = undefined;
    try testing.expect(std.mem.find(u8, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf), "\n${CMDLINE}=root=UUID=y ro\n") != null);
}

test "init, then sync fills the block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    try testing.expectEqual(Exit.ok, (try runInit(arena, tmp.dir, false, null, "root=UUID=x rw")).exit);
    const synced = try commands.runSync(arena, tmp.dir, .interactive, false, .fromSeconds(1), null);
    try testing.expectEqual(Exit.ok, synced.exit);
    var buf: [2048]u8 = undefined;
    try testing.expect(std.mem.find(u8, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf), "    path: boot():/vmlinuz-6.18.67_1\n") != null);
}

test "init on a set-up file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);

    const result = try runInit(arena, tmp.dir, false, null, null);
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("limen: /boot/EFI/limine/limine.conf is already set up, nothing was changed\n", result.out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, test_support.conf_path ++ ".old", .{}));
}

test "init dry run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, true, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expect(std.mem.startsWith(u8, result.out, "limen: /boot/EFI/limine/limine.conf would change to:\n"));
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, test_support.conf_path ++ ".old", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, lock.path, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, log.path, .{}));
}

test "init dry run with an enrolled binary reports the refusal and nothing it would change" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);
    const enrolled = try test_support.peImageWith(arena, 0x8664, "v1", .{ .limine = true, .slot = .{ .enrolled = bare_conf } });
    try test_support.writeFile(tmp.dir, "boot/EFI/limine/BOOTX64.EFI", enrolled);

    const result = try runInit(arena, tmp.dir, true, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings("", result.out);
    try testing.expectEqualStrings(
        "limen: /boot/EFI/limine/BOOTX64.EFI has a hash of limine.conf enrolled, which this change would break, set secure_boot = yes in /etc/limen.conf, nothing was changed\n",
        result.err,
    );
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
}

test "init without a command line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try populateBare(tmp.dir);

    const result = try runInit(arena, tmp.dir, false, null, null);
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expectEqualStrings(
        "limen: the ${CMDLINE}= line is missing and the kernel command line is unknown; pass it with --cmdline, nothing was changed\n",
        result.err,
    );
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(bare_conf, try tmp.dir.readFile(testing.io, test_support.conf_path, &buf));
}

test "init warns about default_entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try test_support.writeFile(tmp.dir, test_support.conf_path, "timeout: 3\ndefault_entry: 2\n\n/Windows\n");

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(
        "limen: warning: /boot/EFI/limine/limine.conf sets default_entry, the new first entry can change which entry it selects\n",
        result.err,
    );
}

test "init warns about a candidate that cannot be read and goes on" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try test_support.writeFile(tmp.dir, test_support.conf_path, "timeout: 3\n\n/Windows\n");
    try test_support.writeFile(tmp.dir, "boot/EFI/Microsoft/x.efi", "windows");
    try tmp.dir.setFilePermissions(testing.io, "boot/EFI/Microsoft/x.efi", @fromBackingInt(0), .{});

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(
        "limen: warning: could not read /boot/EFI/Microsoft/x.efi (permission denied), it was not checked for Limine\n",
        result.err,
    );
}

test "init without limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try tmp.dir.deleteFile(testing.io, test_support.conf_path);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.failure, result.exit);
    try testing.expect(std.mem.startsWith(u8, result.err, "limen: no limine.conf found in /boot"));
}

fn expectInitWarnings(conf_text: []const u8, expected_err: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try test_support.writeFile(tmp.dir, test_support.conf_path, conf_text);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(expected_err, result.err);
}

test "init warns about remember_last_entry" {
    try expectInitWarnings(
        "remember_last_entry: yes\n\n/Windows\n",
        "limen: warning: /boot/EFI/limine/limine.conf sets remember_last_entry, so Limine boots the last chosen entry until limen's is picked once\n",
    );
    try expectInitWarnings("remember_last_entry: no\n\n/Windows\n", "");
}

test "init warns about both default_entry and remember_last_entry" {
    try expectInitWarnings(
        "default_entry: 2\nremember_last_entry: yes\n\n/Windows\n",
        "limen: warning: /boot/EFI/limine/limine.conf sets default_entry, the new first entry can change which entry it selects\n" ++
            "limen: warning: /boot/EFI/limine/limine.conf sets remember_last_entry, so Limine boots the last chosen entry until limen's is picked once\n",
    );
}

test "init that only adds the macro does not warn about default_entry" {
    try expectInitWarnings("default_entry: 2\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", "");
}

fn expectInitAdded(conf_text: []const u8, added: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.populate(tmp.dir, true, true);
    try test_support.writeFile(tmp.dir, test_support.conf_path, conf_text);

    const result = try runInit(arena, tmp.dir, false, null, "root=UUID=x rw");
    try testing.expectEqual(Exit.ok, result.exit);
    const expected_out = try std.fmt.allocPrint(arena, "limen: added {s} to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\n", .{added});
    try testing.expect(std.mem.startsWith(u8, result.out, expected_out));
    var buf: [1024]u8 = undefined;
    const logged = try tmp.dir.readFile(testing.io, "var/log/limen.log", &buf);
    try testing.expect(std.mem.endsWith(u8, logged, try std.fmt.allocPrint(arena, "init: added {s}\n", .{added})));
}

test "init reports a macro-only addition" {
    try expectInitAdded(
        "# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n",
        "the ${CMDLINE}= line",
    );
}

test "init reports a block-only addition" {
    try expectInitAdded(
        "${CMDLINE}=root=x\n\n/Windows\n",
        "the limen kernels block",
    );
}

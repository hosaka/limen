const std = @import("std");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const commands = @import("commands.zig");
const list_command = @import("list_command.zig");
const scan_command = @import("scan_command.zig");
const verify_command = @import("verify_command.zig");
const init_command = @import("init_command.zig");
const report = @import("report.zig");
const context = @import("context.zig");
const snapshot_commands = @import("snapshot_commands.zig");
const restore_command = @import("restore_command.zig");
const rollback_command = @import("rollback_command.zig");
const config = @import("config.zig");
const init_mod = @import("init.zig");
const snapshots = @import("snapshots.zig");
const state = @import("state.zig");
const icon = @import("icon.zig");
const reason = @import("reason.zig").reason;

const config_limit = 64 * 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const exit_code: u8 = switch (try cli.parse(arena, args[1..])) {
        .help => blk: {
            try stdout.writeAll(cli.help_text);
            break :blk 0;
        },
        .version => blk: {
            showIcon(init, stderr);
            try stdout.print("limen {s}\n", .{build_options.version});
            break :blk 0;
        },
        .usage_error => |message| blk: {
            try stderr.print("limen: {s}\nRun 'limen --help' for usage.\n", .{message});
            break :blk 2;
        },
        .run => |invocation| blk: {
            const options = invocation.options;
            const cwd = std.Io.Dir.cwd();

            const resolved_root = cwd.realPathFileAlloc(io, options.root, arena) catch |err| {
                try stderr.print("limen: cannot use root {s}: {s}\n", .{ options.root, reason(err) });
                break :blk 2;
            };
            var root_dir = cwd.openDir(io, resolved_root, .{}) catch |err| {
                try stderr.print("limen: cannot use root {s}: {s}\n", .{ options.root, reason(err) });
                break :blk 2;
            };
            defer root_dir.close(io);
            const root_display: []const u8 = if (std.mem.eql(u8, resolved_root, "/")) "" else resolved_root;

            const config_path = options.config_path orelse "etc/limen.conf";
            const config_display = options.config_path orelse
                try std.fmt.allocPrint(arena, "{s}/etc/limen.conf", .{root_display});
            const config_dir = if (options.config_path == null) root_dir else cwd;
            const config_text = config_dir.readFileAlloc(io, config_path, arena, .limited(config_limit)) catch |err| if (err == error.FileNotFound and options.config_path == null) "" else {
                if (invocation.command == .kernel_guard) break :blk 0;
                try stderr.print("limen: cannot read {s}: {s}\n", .{ config_display, reason(err) });
                break :blk 2;
            };
            const loaded = switch (try config.parse(arena, config_text)) {
                .ok => |c| c,
                .invalid => |invalid| {
                    if (invocation.command == .kernel_guard) break :blk 0;
                    try stderr.print("limen: {s}:{d}: {s}\n", .{ config_display, invalid.line, invalid.message });
                    break :blk 2;
                },
            };
            const command = invocation.command;
            const command_name = switch (command) {
                .sync => "sync",
                .init => "init",
                .list => "list",
                .capture => "capture",
                .eliminate => "eliminate",
                .restore_kernels => "restore-kernels",
                .verify => "verify",
                .rollback => if (options.finish) "rollback --finish" else if (options.undo) "rollback --undo" else "rollback",
                .scan => "scan",
                .kernel_hook => "kernel-hook",
                .kernel_guard => "kernel-guard",
                .snapper_plugin => "snapper-plugin",
            };
            const privileged = std.os.linux.geteuid() == 0;
            // The integration entry points first find out whether they apply, then check for root themselves.
            const entry_point = command == .kernel_hook or command == .kernel_guard or command == .snapper_plugin;
            const reads_only = command == .list or command == .scan or (command == .verify and !options.repair);
            if (command == .rollback and !privileged) {
                report.printRollbackNeedsRoot(stderr, command_name);
                break :blk 1;
            }
            if (!reads_only and !entry_point and !options.dry_run and !privileged) {
                report.printNeedsRoot(stderr, command_name);
                break :blk 1;
            }
            var stdin_buffer: [256]u8 = undefined;
            var stdin_reader: std.Io.File.Reader = .initStreaming(.stdin(), io, &stdin_buffer);
            const confirm: context.Confirm = if (options.yes)
                .yes
            else if (command == .rollback and (std.Io.File.stdin().isTty(io) catch false))
                .{ .ask = &stdin_reader.interface }
            else
                .no_terminal;
            const ctx: context.Context = .{
                .io = io,
                .arena = arena,
                .root = root_dir,
                .root_display = root_display,
                .config = loaded,
                .dry_run = options.dry_run,
                .verbose = options.verbose,
                .out = stdout,
                .err = stderr,
                .running_cmdline = if (root_display.len == 0) readRunningCmdline(io, arena) else null,
                .live = if (root_display.len == 0) readLive(io, arena) else null,
                .privileged = privileged,
                .confirm = confirm,
                .path_env = init.environ_map.get("PATH"),
            };
            break :blk @backingInt(switch (command) {
                .list => list_command.list(&ctx, options.all),
                .init => init_command.init(&ctx, options.cmdline),
                .sync => commands.sync(&ctx, .interactive),
                .capture => snapshot_commands.capture(&ctx, options.numbers, options.force),
                .eliminate => snapshot_commands.eliminate(&ctx, options.numbers),
                .restore_kernels => restore_command.restoreKernels(&ctx, options.numbers[0], options.force),
                .verify => verify_command.verify(&ctx, options.repair),
                .rollback => rollback_command.dispatch(&ctx, options),
                .scan => scan_command.scan(&ctx, options.protocol),
                .kernel_hook => commands.sync(&ctx, .hook),
                .kernel_guard => commands.kernelGuard(&ctx),
                .snapper_plugin => snapshot_commands.snapperPlugin(&ctx, options.plugin_args),
            });
        },
    };

    const stdout_flushed = if (stdout.flush()) true else |_| false;
    stderr.flush() catch {};
    std.process.exit(if (stdout_flushed) exit_code else 1);
}

fn readRunningCmdline(io: std.Io, arena: std.mem.Allocator) ?[]const u8 {
    const text = state.readProcfs(io, arena, "/proc/cmdline", 65536) orelse return null;
    return init_mod.kernelCmdline(arena, text) catch null;
}

fn showIcon(init: std.process.Init, stderr: *std.Io.Writer) void {
    const io = init.io;
    const stdout_tty = std.Io.File.stdout().isTty(io) catch return;
    const stderr_tty = std.Io.File.stderr().isTty(io) catch return;
    const env = init.environ_map;
    if (!icon.shouldShow(stdout_tty, stderr_tty, env.get("NO_COLOR"), env.get("TERM"))) return;
    var winsize: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const result = io.operate(.{ .device_io_control = .{
        .file = std.Io.File.stderr(),
        .code = std.posix.T.IOCGWINSZ,
        .arg = &winsize,
    } }) catch return;
    if (result.device_io_control < 0 or !icon.fits(winsize.col, winsize.row)) return;
    icon.play(stderr, io, icon.depth(env.get("COLORTERM")), .fromMilliseconds(40)) catch {};
}

fn readLive(io: std.Io, arena: std.mem.Allocator) ?snapshots.Live {
    const mounts = state.readProcfs(io, arena, "/proc/self/mountinfo", 4 * 1024 * 1024) orelse return null;
    const cmdline = state.readProcfs(io, arena, "/proc/cmdline", 65536) orelse return null;
    return .{ .mountinfo = mounts, .cmdline = cmdline };
}

test "build options carry the version" {
    _ = try std.SemanticVersion.parse(build_options.version);
}

test {
    _ = @import("cli.zig");
    _ = @import("icon.zig");
    _ = @import("config.zig");
    _ = @import("reason.zig");
    _ = @import("version.zig");
    _ = @import("layout.zig");
    _ = @import("limine_conf.zig");
    _ = @import("limine_menu.zig");
    _ = @import("init.zig");
    _ = @import("os_release.zig");
    _ = @import("kernels.zig");
    _ = @import("plan.zig");
    _ = @import("esp.zig");
    _ = @import("state.zig");
    _ = @import("execute.zig");
    _ = @import("reserve.zig");
    _ = @import("list.zig");
    _ = @import("cmdline.zig");
    _ = @import("initramfs.zig");
    _ = @import("lock.zig");
    _ = @import("mountinfo.zig");
    _ = @import("time.zig");
    _ = @import("snapper.zig");
    _ = @import("record.zig");
    _ = @import("store.zig");
    _ = @import("snapshots.zig");
    _ = @import("log.zig");
    _ = @import("syslog.zig");
    _ = @import("context.zig");
    _ = @import("report.zig");
    _ = @import("commands.zig");
    _ = @import("list_command.zig");
    _ = @import("init_command.zig");
    _ = @import("snapshot_commands.zig");
    _ = @import("sync_cases_test.zig");
    _ = @import("fuzz_support.zig");
    _ = @import("restore.zig");
    _ = @import("restore_command.zig");
    _ = @import("verify.zig");
    _ = @import("verify_command.zig");
    _ = @import("rollback.zig");
    _ = @import("rollback_command.zig");
    _ = @import("rollback_marker.zig");
    _ = @import("btrfs.zig");
    _ = @import("join.zig");
    _ = @import("scan.zig");
    _ = @import("scan_command.zig");
    _ = @import("efi_binary.zig");
    _ = @import("enroll.zig");
    _ = @import("sign.zig");
}

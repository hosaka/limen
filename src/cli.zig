const std = @import("std");
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");
const scan = @import("scan.zig");

pub const Command = enum { sync, list, init, capture, eliminate, restore_kernels, verify, rollback, scan, kernel_hook, kernel_guard, snapper_plugin };

pub const Options = struct {
    dry_run: bool = false,
    verbose: bool = false,
    config_path: ?[]const u8 = null,
    root: []const u8 = "/",
    cmdline: ?[]const u8 = null,
    force: bool = false,
    all: bool = false,
    repair: bool = false,
    finish: bool = false,
    undo: bool = false,
    yes: bool = false,
    protocol: ?scan.Protocol = null,
    numbers: []const u32 = &.{},
    plugin_args: []const []const u8 = &.{},
};

pub const Invocation = struct { command: Command, options: Options };

pub const Parsed = union(enum) {
    help,
    version,
    run: Invocation,
    usage_error: []const u8,
};

pub const help_text =
    \\Usage: limen [options] <command> [arguments]
    \\
    \\Keeps the Limine boot menu in sync with the installed kernels.
    \\
    \\Commands:
    \\  sync                 Rebuild limine.conf from the current state: update the EFI
    \\                       binaries and render the kernels and snapshots blocks.
    \\  list                 Show the ESP, limine.conf, the installed kernels, the
    \\                       snapshots with and without entries and the store's size.
    \\                       --all also shows every entry of limine.conf in
    \\                       Limine's menu order.
    \\  init                 Add the kernels block and the command line macro to
    \\                       limine.conf. --cmdline <value> sets the macro's value
    \\                       (default: the running kernel's command line).
    \\  capture <N>...       Store the kernel and initramfs for snapper snapshot N and
    \\                       add its entry. --force captures a snapshot again that
    \\                       already has an entry.
    \\  eliminate <N>...     Remove the entry of snapshot N. The snapshot itself is
    \\                       kept.
    \\  restore-kernels <N>  Copy snapshot N's kernel and initramfs back to the ESP
    \\                       root and make the kernel entries match N's modules, for a
    \\                       rollback. --force replaces a different file with the same
    \\                       name.
    \\  verify               Re-hash the store files of the snapshot entries and check
    \\                       the kernel files and the EFI binaries. --repair restores
    \\                       damaged store files from matching ESP files, drops the
    \\                       entries it cannot repair and does what sync does.
    \\  rollback [<N>]       Make a writable copy of snapshot N the root subvolume,
    \\                       keep the old root as <root>.old and restore N's
    \\                       kernels (without N: the booted snapshot). --finish,
    \\                       after the reboot, deletes the old root and the kernel
    \\                       files the rolled-back root has no modules for. --undo
    \\                       puts the old root back. --yes answers its question
    \\                       without asking.
    \\  scan                 Print a Limine entry for each firmware boot entry of
    \\                       another system, to paste into limine.conf.
    \\                       --protocol efi|efi_boot_entry writes every entry in
    \\                       that form (default: efi_boot_entry for Windows, efi
    \\                       for the rest).
    \\
    \\Integration entry points (run by hooks and plugins, not meant to be typed):
    \\  kernel-hook [<argument>...]
    \\  kernel-guard [<argument>...]
    \\  snapper-plugin <action> <subvolume> <fstype> <number>
    \\
    \\Options:
    \\  -n, --dry-run        Print the planned file actions and the new limine.conf,
    \\                       change nothing.
    \\  -c, --config <file>  Config file (/etc/limen.conf if not given or built-in
    \\                       defaults).
    \\  -r, --root <dir>     Operate on the system mounted at <dir> (default /).
    \\  -v, --verbose        Explain decisions.
    \\  -h, --help           Show this help.
    \\  -V, --version        Show the version.
    \\
;

const ValueOption = enum { config, root, cmdline, protocol };

const value_options = [_]struct { short: ?[]const u8, long: []const u8, option: ValueOption }{
    .{ .short = "-c", .long = "--config", .option = .config },
    .{ .short = "-r", .long = "--root", .option = .root },
    .{ .short = null, .long = "--cmdline", .option = .cmdline },
    .{ .short = null, .long = "--protocol", .option = .protocol },
};

fn takesNumbers(command: Command) bool {
    return command == .capture or command == .eliminate or command == .restore_kernels or command == .rollback;
}

pub fn snapshotNumber(arg: []const u8) ?u32 {
    for (arg) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, arg, 10) catch null;
}

pub fn parse(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Parsed {
    if (args.len == 0) return .help;
    var options: Options = .{};
    var command: ?Command = null;
    var numbers: std.ArrayList(u32) = .empty;
    var root_given = false;

    var i: usize = 0;
    next_arg: while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) return .version;
        if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--dry-run")) {
            options.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            options.force = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "--all")) {
            options.all = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "--repair")) {
            options.repair = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--finish")) {
            options.finish = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--undo")) {
            options.undo = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-y") or std.mem.eql(u8, arg, "--yes")) {
            options.yes = true;
            continue;
        }

        for (value_options) |spec| {
            var value: []const u8 = undefined;
            if ((spec.short != null and std.mem.eql(u8, arg, spec.short.?)) or std.mem.eql(u8, arg, spec.long)) {
                if (i + 1 >= args.len) return usageError(arena, "option '{s}' needs a value", .{arg});
                i += 1;
                value = args[i];
            } else if (std.mem.startsWith(u8, arg, spec.long) and arg.len > spec.long.len and arg[spec.long.len] == '=') {
                value = arg[spec.long.len + 1 ..];
            } else continue;

            if (spec.option == .cmdline) {
                if (std.mem.trim(u8, value, " \t").len == 0) return usageError(arena, "option '{s}' needs a value", .{spec.long});
                if (std.mem.findAny(u8, value, "\r\n") != null) return usageError(arena, "option '{s}' must be a single line", .{spec.long});
            }
            switch (spec.option) {
                .config => options.config_path = value,
                .root => {
                    options.root = value;
                    root_given = true;
                },
                .cmdline => options.cmdline = value,
                .protocol => options.protocol = std.meta.stringToEnum(scan.Protocol, value) orelse
                    return usageError(arena, "option '--protocol' takes efi or efi_boot_entry", .{}),
            }
            continue :next_arg;
        }

        if (std.mem.startsWith(u8, arg, "-")) return usageError(arena, "unknown option '{s}'", .{arg});

        if (command) |chosen| {
            if (!takesNumbers(chosen)) return usageError(arena, "'{s}' takes no arguments", .{@tagName(chosen)});
            try numbers.append(arena, snapshotNumber(arg) orelse return usageError(arena, "'{s}' is not a snapshot number", .{arg}));
            continue;
        }
        command = if (std.mem.eql(u8, arg, "sync"))
            .sync
        else if (std.mem.eql(u8, arg, "list"))
            .list
        else if (std.mem.eql(u8, arg, "init"))
            .init
        else if (std.mem.eql(u8, arg, "capture"))
            .capture
        else if (std.mem.eql(u8, arg, "eliminate"))
            .eliminate
        else if (std.mem.eql(u8, arg, "restore-kernels"))
            .restore_kernels
        else if (std.mem.eql(u8, arg, "verify"))
            .verify
        else if (std.mem.eql(u8, arg, "rollback"))
            .rollback
        else if (std.mem.eql(u8, arg, "scan"))
            .scan
        else if (std.mem.eql(u8, arg, "kernel-hook"))
            .kernel_hook
        else if (std.mem.eql(u8, arg, "kernel-guard"))
            .kernel_guard
        else if (std.mem.eql(u8, arg, "snapper-plugin"))
            .snapper_plugin
        else
            return usageError(arena, "unknown command '{s}'", .{arg});
        if (command == .kernel_hook or command == .kernel_guard) break;
        if (command == .snapper_plugin) {
            options.plugin_args = args[i + 1 ..];
            break;
        }
    }

    const chosen = command orelse return .{ .usage_error = "missing command" };
    if (options.cmdline != null and chosen != .init) return .{ .usage_error = "'--cmdline' only applies to init" };
    if (options.force and chosen != .capture and chosen != .restore_kernels) {
        return .{ .usage_error = "'--force' only applies to capture and restore-kernels" };
    }
    if (options.all and chosen != .list) return .{ .usage_error = "'--all' only applies to list" };
    if (options.protocol != null and chosen != .scan) return .{ .usage_error = "'--protocol' only applies to scan" };
    if (root_given and chosen == .scan) return .{ .usage_error = "'--root' does not apply to scan" };
    if (options.repair and chosen != .verify) return .{ .usage_error = "'--repair' only applies to verify" };
    if (options.finish and chosen != .rollback) return .{ .usage_error = "'--finish' only applies to rollback" };
    if (options.undo and chosen != .rollback) return .{ .usage_error = "'--undo' only applies to rollback" };
    if (options.yes and chosen != .rollback) return .{ .usage_error = "'--yes' only applies to rollback" };
    if (options.finish and options.undo) return .{ .usage_error = "'--finish' and '--undo' cannot be combined" };
    if (chosen == .restore_kernels) {
        if (numbers.items.len == 0) return .{ .usage_error = "'restore-kernels' needs a snapshot number" };
        if (numbers.items.len > 1) return .{ .usage_error = "'restore-kernels' takes one snapshot number" };
    } else if (chosen == .rollback) {
        if (options.finish and numbers.items.len > 0) return .{ .usage_error = "'rollback --finish' takes no snapshot number" };
        if (options.undo and numbers.items.len > 0) return .{ .usage_error = "'rollback --undo' takes no snapshot number" };
        if (numbers.items.len > 1) return .{ .usage_error = "'rollback' takes at most one snapshot number" };
    } else if (takesNumbers(chosen) and numbers.items.len == 0) {
        return usageError(arena, "'{s}' needs at least one snapshot number", .{@tagName(chosen)});
    }
    options.numbers = numbers.items;
    return .{ .run = .{ .command = chosen, .options = options } };
}

fn usageError(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!Parsed {
    return .{ .usage_error = try std.fmt.allocPrint(arena, fmt, args) };
}

test "options before and after the command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, &.{ "-n", "sync", "--root", "/mnt", "-v" });
    try testing.expectEqual(Command.sync, p.run.command);
    try testing.expect(p.run.options.dry_run and p.run.options.verbose);
    try testing.expectEqualStrings("/mnt", p.run.options.root);
}

test "value options inline or as the next argument" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("/x", (try parse(arena, &.{ "--config=/x", "list" })).run.options.config_path.?);
    try testing.expectEqualStrings("/y", (try parse(arena, &.{ "list", "-c", "/y" })).run.options.config_path.?);
}

test "kernel-hook ignores everything after it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, &.{ "--root", ".", "kernel-hook", "linux6.18", "6.18.67_1", "--bogus" });
    try testing.expectEqual(Command.kernel_hook, p.run.command);
    try testing.expectEqualStrings(".", p.run.options.root);
}

test "kernel-guard ignores everything after it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, &.{ "--root", ".", "kernel-guard", "linux6.18", "--bogus" });
    try testing.expectEqual(Command.kernel_guard, p.run.command);
    try testing.expectEqualStrings(".", p.run.options.root);
}

test "help and version win where they appear" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(Parsed.help, try parse(arena, &.{ "sync", "--help" }));
    try testing.expectEqual(Parsed.version, try parse(arena, &.{"-V"}));
}

test "no arguments at all give the help" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(Parsed.help, try parse(arena_state.allocator(), &.{}));
}

test "usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{"-n"}, .message = "missing command" },
        .{ .args = &.{"frobnicate"}, .message = "unknown command 'frobnicate'" },
        .{ .args = &.{ "sync", "--bogus" }, .message = "unknown option '--bogus'" },
        .{ .args = &.{ "sync", "-c" }, .message = "option '-c' needs a value" },
        .{ .args = &.{ "sync", "extra" }, .message = "'sync' takes no arguments" },
        .{ .args = &.{ "verify", "4" }, .message = "'verify' takes no arguments" },
        .{ .args = &.{ "sync", "--cmdline", "x" }, .message = "'--cmdline' only applies to init" },
        .{ .args = &.{ "init", "--cmdline=" }, .message = "option '--cmdline' needs a value" },
        .{ .args = &.{ "init", "--cmdline", " \t" }, .message = "option '--cmdline' needs a value" },
        .{ .args = &.{ "init", "--cmdline=a\nb" }, .message = "option '--cmdline' must be a single line" },
        .{ .args = &.{ "init", "--cmdline", "a\rb" }, .message = "option '--cmdline' must be a single line" },
        .{ .args = &.{ "init", "extra" }, .message = "'init' takes no arguments" },
        .{ .args = &.{"capture"}, .message = "'capture' needs at least one snapshot number" },
        .{ .args = &.{ "-n", "eliminate" }, .message = "'eliminate' needs at least one snapshot number" },
        .{ .args = &.{ "capture", "4", "x" }, .message = "'x' is not a snapshot number" },
        .{ .args = &.{ "eliminate", "+4" }, .message = "'+4' is not a snapshot number" },
        .{ .args = &.{ "capture", "1_0" }, .message = "'1_0' is not a snapshot number" },
        .{ .args = &.{ "capture", "4294967296" }, .message = "'4294967296' is not a snapshot number" },
        .{ .args = &.{"restore-kernels"}, .message = "'restore-kernels' needs a snapshot number" },
        .{ .args = &.{ "restore-kernels", "1", "2" }, .message = "'restore-kernels' takes one snapshot number" },
        .{ .args = &.{ "sync", "--force" }, .message = "'--force' only applies to capture and restore-kernels" },
        .{ .args = &.{ "sync", "--all" }, .message = "'--all' only applies to list" },
        .{ .args = &.{ "sync", "--repair" }, .message = "'--repair' only applies to verify" },
        .{ .args = &.{ "eliminate", "4", "--force" }, .message = "'--force' only applies to capture and restore-kernels" },
        .{ .args = &.{ "sync", "--protocol", "efi" }, .message = "'--protocol' only applies to scan" },
        .{ .args = &.{ "scan", "--protocol", "uefi" }, .message = "option '--protocol' takes efi or efi_boot_entry" },
        .{ .args = &.{ "scan", "--root", "/mnt" }, .message = "'--root' does not apply to scan" },
        .{ .args = &.{ "--root=/", "scan" }, .message = "'--root' does not apply to scan" },
        .{ .args = &.{ "scan", "extra" }, .message = "'scan' takes no arguments" },
    };
    for (cases) |c| try testing.expectEqualStrings(c.message, (try parse(arena, c.args)).usage_error);
}

test "init takes --cmdline anywhere on the line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spaced = try parse(arena, &.{ "init", "--cmdline", "root=x rw" });
    try testing.expectEqual(Command.init, spaced.run.command);
    try testing.expectEqualStrings("root=x rw", spaced.run.options.cmdline.?);
    const inline_value = try parse(arena, &.{ "--cmdline=y", "init" });
    try testing.expectEqualStrings("y", inline_value.run.options.cmdline.?);
}

test "capture and eliminate take snapshot numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const captured = try parse(arena, &.{ "capture", "4", "12" });
    try testing.expectEqual(Command.capture, captured.run.command);
    try testing.expectEqualSlices(u32, &.{ 4, 12 }, captured.run.options.numbers);
    try testing.expect(!captured.run.options.force);
    const forced = try parse(arena, &.{ "--force", "capture", "4", "-n", "4294967295" });
    try testing.expect(forced.run.options.force and forced.run.options.dry_run);
    try testing.expectEqualSlices(u32, &.{ 4, 4294967295 }, forced.run.options.numbers);
    const eliminated = try parse(arena, &.{ "eliminate", "7" });
    try testing.expectEqual(Command.eliminate, eliminated.run.command);
    try testing.expectEqualSlices(u32, &.{7}, eliminated.run.options.numbers);
}

test "verify takes --repair" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const repaired = try parse(arena, &.{ "verify", "--repair" });
    try testing.expectEqual(Command.verify, repaired.run.command);
    try testing.expect(repaired.run.options.repair);
    try testing.expect(!(try parse(arena, &.{"verify"})).run.options.repair);
}

test "scan takes --protocol" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try parse(arena, &.{"scan"});
    try testing.expectEqual(Command.scan, plain.run.command);
    try testing.expectEqual(@as(?scan.Protocol, null), plain.run.options.protocol);
    const efi = try parse(arena, &.{ "--protocol", "efi", "scan" });
    try testing.expectEqual(@as(?scan.Protocol, .efi), efi.run.options.protocol);
    const entry = try parse(arena, &.{ "scan", "--protocol=efi_boot_entry", "-n", "-v" });
    try testing.expectEqual(@as(?scan.Protocol, .efi_boot_entry), entry.run.options.protocol);
    try testing.expect(entry.run.options.dry_run and entry.run.options.verbose);
}

test "list takes --all before or after the command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(!(try parse(arena, &.{"list"})).run.options.all);
    try testing.expect((try parse(arena, &.{ "list", "--all" })).run.options.all);
    try testing.expect((try parse(arena, &.{ "--all", "list" })).run.options.all);
}

test "restore-kernels takes one snapshot number and --force" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const restored = try parse(arena, &.{ "restore-kernels", "12" });
    try testing.expectEqual(Command.restore_kernels, restored.run.command);
    try testing.expectEqualSlices(u32, &.{12}, restored.run.options.numbers);
    try testing.expect(!restored.run.options.force);
    const forced = try parse(arena, &.{ "--force", "restore-kernels", "12" });
    try testing.expectEqual(Command.restore_kernels, forced.run.command);
    try testing.expectEqualSlices(u32, &.{12}, forced.run.options.numbers);
    try testing.expect(forced.run.options.force);
}

test "rollback takes at most one number and --finish or --undo" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const booted = try parse(arena, &.{"rollback"});
    try testing.expectEqual(Command.rollback, booted.run.command);
    try testing.expectEqual(0, booted.run.options.numbers.len);
    const named = try parse(arena, &.{ "rollback", "4" });
    try testing.expectEqual(Command.rollback, named.run.command);
    try testing.expectEqualSlices(u32, &.{4}, named.run.options.numbers);
    const finished = try parse(arena, &.{ "rollback", "--finish" });
    try testing.expect(finished.run.options.finish and !finished.run.options.undo);
    const undone = try parse(arena, &.{ "--undo", "rollback" });
    try testing.expect(undone.run.options.undo and !undone.run.options.finish);

    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{ "rollback", "4", "5" }, .message = "'rollback' takes at most one snapshot number" },
        .{ .args = &.{ "rollback", "--finish", "4" }, .message = "'rollback --finish' takes no snapshot number" },
        .{ .args = &.{ "rollback", "--undo", "4" }, .message = "'rollback --undo' takes no snapshot number" },
        .{ .args = &.{ "rollback", "--finish", "--undo" }, .message = "'--finish' and '--undo' cannot be combined" },
        .{ .args = &.{ "sync", "--finish" }, .message = "'--finish' only applies to rollback" },
        .{ .args = &.{ "sync", "--undo" }, .message = "'--undo' only applies to rollback" },
        .{ .args = &.{ "rollback", "--force", "4" }, .message = "'--force' only applies to capture and restore-kernels" },
    };
    for (cases) |c| try testing.expectEqualStrings(c.message, (try parse(arena, c.args)).usage_error);
}

test "rollback takes -y and --yes in every form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const named = try parse(arena, &.{ "rollback", "--yes", "12" });
    try testing.expect(named.run.options.yes);
    try testing.expectEqualSlices(u32, &.{12}, named.run.options.numbers);
    try testing.expect((try parse(arena, &.{ "rollback", "-y" })).run.options.yes);
    try testing.expect((try parse(arena, &.{ "rollback", "--undo", "--yes" })).run.options.yes);
    try testing.expect(!(try parse(arena, &.{"rollback"})).run.options.yes);
    try testing.expectEqualStrings("'--yes' only applies to rollback", (try parse(arena, &.{ "sync", "--yes" })).usage_error);
}

test "snapper-plugin passes everything after it through" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, &.{ "-n", "snapper-plugin", "create-snapshot-post", "/", "btrfs", "5", "--root", "x" });
    try testing.expectEqual(Command.snapper_plugin, p.run.command);
    try testing.expect(p.run.options.dry_run);
    try testing.expectEqualStrings("/", p.run.options.root);
    const expected = [_][]const u8{ "create-snapshot-post", "/", "btrfs", "5", "--root", "x" };
    try testing.expectEqual(expected.len, p.run.options.plugin_args.len);
    for (expected, p.run.options.plugin_args) |want, got| try testing.expectEqualStrings(want, got);
}

test "fuzz: any arguments give help, the version, a command or a usage error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzArguments, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzArguments(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixed = [_][]const u8{
        "-h",             "--help",          "-V",             "--version",        "-n",
        "-v",             "--force",         "-c",             "--config",         "--config=/x",
        "-r",             "--root=/mnt",     "--cmdline",      "--cmdline=root=x", "--cmdline= ",
        "--cmdline=a\nb", "sync",            "list",           "init",             "capture",
        "eliminate",      "restore-kernels", "kernel-hook",    "kernel-guard",     "snapper-plugin",
        "verify",         "4",               "007",            "4294967296",       "-x",
        "",               "--repair",        "rollback",       "--finish",         "--undo",
        "scan",           "--protocol",      "--protocol=efi", "--protocol=x",     "-y",
        "--yes",          "--all",
    };
    var random_bufs: [8][32]u8 = undefined;
    var args: [8][]const u8 = undefined;
    var count: usize = 0;
    while (count < args.len and !smith.eos()) : (count += 1) {
        args[count] = if (smith.value(bool))
            fixed[smith.index(fixed.len)]
        else
            random_bufs[count][0..smith.slice(&random_bufs[count])];
    }

    switch (try parse(arena, args[0..count])) {
        .help, .version => {},
        .usage_error => |message| try testing.expect(message.len > 0),
        .run => |invocation| {
            const command = invocation.command;
            const options = invocation.options;
            if (command != .rollback) {
                try testing.expectEqual(command == .capture or command == .eliminate or command == .restore_kernels, options.numbers.len > 0);
            }
            if (command == .restore_kernels) try testing.expectEqual(1, options.numbers.len);
            if (options.finish or options.undo or options.yes) try testing.expectEqual(Command.rollback, command);
            try testing.expect(!(options.finish and options.undo));
            if (command == .rollback) {
                try testing.expect(options.numbers.len <= 1);
                if (options.finish or options.undo) try testing.expectEqual(0, options.numbers.len);
            }
            if (options.cmdline) |value| {
                try testing.expectEqual(Command.init, command);
                try testing.expect(std.mem.findAny(u8, value, "\r\n") == null);
                try testing.expect(std.mem.trim(u8, value, " \t").len > 0);
            }
            if (options.force) try testing.expect(command == .capture or command == .restore_kernels);
            if (options.all) try testing.expectEqual(Command.list, command);
            if (options.repair) try testing.expectEqual(Command.verify, command);
            if (options.protocol != null) try testing.expectEqual(Command.scan, command);
            if (command == .scan) try testing.expectEqualStrings("/", options.root);
            if (options.plugin_args.len > 0) try testing.expectEqual(Command.snapper_plugin, command);
        },
    }
}

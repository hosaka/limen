const std = @import("std");
const testing = std.testing;

pub const Command = enum { sync, list, kernel_hook };

pub const Options = struct {
    dry_run: bool = false,
    verbose: bool = false,
    config_path: ?[]const u8 = null,
    root: []const u8 = "/",
};

pub const Invocation = struct { command: Command, options: Options };

pub const Parsed = union(enum) {
    help,
    version,
    run: Invocation,
    usage_error: []const u8,
};

pub const help_text =
    \\Usage: limen [options] <command>
    \\
    \\Keeps the Limine boot menu in sync with the installed kernels.
    \\
    \\Commands:
    \\  sync                 Rebuild limine.conf from the current state: update the EFI
    \\                       binary and render the kernels block.
    \\  list                 Show the ESP, limine.conf and the installed kernels.
    \\
    \\Integration entry points (called by hook scripts, not meant to be typed):
    \\  kernel-hook [<argument>...]
    \\
    \\Options:
    \\  -n, --dry-run        Print the planned file actions and the new limine.conf;
    \\                       change nothing.
    \\  -c, --config <file>  Config file (default /etc/limen.conf; a missing default
    \\                       file means defaults).
    \\  -r, --root <dir>     Operate on the system mounted at <dir> (default /).
    \\  -v, --verbose        Explain decisions.
    \\  -h, --help           Show this help.
    \\  -V, --version        Show the version.
    \\
;

const ValueOption = enum { config, root };

const value_options = [_]struct { short: []const u8, long: []const u8, option: ValueOption }{
    .{ .short = "-c", .long = "--config", .option = .config },
    .{ .short = "-r", .long = "--root", .option = .root },
};

pub fn parse(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Parsed {
    var options: Options = .{};
    var command: ?Command = null;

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

        for (value_options) |spec| {
            var value: []const u8 = undefined;
            if (std.mem.eql(u8, arg, spec.short) or std.mem.eql(u8, arg, spec.long)) {
                if (i + 1 >= args.len) return usageError(arena, "option '{s}' needs a value", .{arg});
                i += 1;
                value = args[i];
            } else if (std.mem.startsWith(u8, arg, spec.long) and arg.len > spec.long.len and arg[spec.long.len] == '=') {
                value = arg[spec.long.len + 1 ..];
            } else continue;

            switch (spec.option) {
                .config => options.config_path = value,
                .root => options.root = value,
            }
            continue :next_arg;
        }

        if (std.mem.startsWith(u8, arg, "-")) return usageError(arena, "unknown option '{s}'", .{arg});

        if (command) |chosen| return usageError(arena, "'{s}' takes no arguments", .{@tagName(chosen)});
        command = if (std.mem.eql(u8, arg, "sync"))
            .sync
        else if (std.mem.eql(u8, arg, "list"))
            .list
        else if (std.mem.eql(u8, arg, "kernel-hook"))
            .kernel_hook
        else
            return usageError(arena, "unknown command '{s}'", .{arg});
        if (command == .kernel_hook) break;
    }

    return .{ .run = .{
        .command = command orelse return .{ .usage_error = "missing command" },
        .options = options,
    } };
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

test "help and version win where they appear" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(Parsed.help, try parse(arena, &.{ "sync", "--help" }));
    try testing.expectEqual(Parsed.version, try parse(arena, &.{"-V"}));
}

test "usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{}, .message = "missing command" },
        .{ .args = &.{"frobnicate"}, .message = "unknown command 'frobnicate'" },
        .{ .args = &.{ "sync", "--bogus" }, .message = "unknown option '--bogus'" },
        .{ .args = &.{ "sync", "-c" }, .message = "option '-c' needs a value" },
        .{ .args = &.{ "sync", "extra" }, .message = "'sync' takes no arguments" },
    };
    for (cases) |c| try testing.expectEqualStrings(c.message, (try parse(arena, c.args)).usage_error);
}

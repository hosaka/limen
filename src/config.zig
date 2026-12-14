const std = @import("std");
const build_options = @import("build_options");
const cmdline = @import("cmdline.zig");
const fuzz_support = @import("fuzz_support.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const LogTarget = enum { file, syslog };
pub const SnapshotsMode = enum { auto, off };
pub const SkipTypes = struct { single: bool = false, pre: bool = false, post: bool = false };
pub const Reserve = union(enum) { auto, mib: u32 };

pub const default_efi_dir = "/usr/share/limine";

pub const Config = struct {
    esp: []const u8 = "/boot",
    limine_conf: ?[]const u8 = null,
    title: ?[]const u8 = null,
    cmdline_macro: []const u8 = "CMDLINE",
    update_efi: bool = true,
    efi_dir: ?[]const u8 = null,
    secure_boot: bool = false,
    log: LogTarget = .file,
    snapshots: SnapshotsMode = .auto,
    snapshots_dir: []const u8 = "/.snapshots",
    snapper_subvolume: []const u8 = "/",
    skip_types: SkipTypes = .{},
    max_entries: u32 = 10,
    reserve: Reserve = .auto,
    snapshot_cmdline_append: []const u8 = "",
};

pub const Invalid = struct { line: usize, message: []const u8 };
pub const Result = union(enum) { ok: Config, invalid: Invalid };

const Key = std.meta.FieldEnum(Config);

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Result {
    var config: Config = .{};
    var seen: std.EnumSet(Key) = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: usize = 0;
    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        const failure = try applyLine(arena, &config, &seen, line);
        if (failure) |message| return .{ .invalid = .{ .line = line_number, .message = message } };
    }
    return .{ .ok = config };
}

fn applyLine(arena: Allocator, config: *Config, seen: *std.EnumSet(Key), line: []const u8) Allocator.Error!?[]const u8 {
    const eq = std.mem.findScalar(u8, line, '=') orelse return "expected 'key = value'";
    const key_text = std.mem.trim(u8, line[0..eq], " \t");
    const value = std.mem.trim(u8, line[eq + 1 ..], " \t");

    const key = std.meta.stringToEnum(Key, key_text) orelse
        return try std.fmt.allocPrint(arena, "unknown key '{s}'", .{key_text});
    if (seen.contains(key)) return try std.fmt.allocPrint(arena, "'{s}' is set twice", .{key_text});
    seen.insert(key);

    const expected: ?[]const u8 = switch (key) {
        .esp, .efi_dir, .snapshots_dir, .snapper_subvolume => blk: {
            if (!std.mem.startsWith(u8, value, "/")) break :blk "an absolute path";
            const trimmed = if (std.mem.trimEnd(u8, value, "/").len == 0) "/" else std.mem.trimEnd(u8, value, "/");
            switch (key) {
                .esp => config.esp = trimmed,
                .efi_dir => config.efi_dir = trimmed,
                .snapshots_dir => config.snapshots_dir = value,
                else => config.snapper_subvolume = value,
            }
            break :blk null;
        },
        .limine_conf => blk: {
            if (std.mem.startsWith(u8, value, "/")) break :blk "a path relative to esp";
            config.limine_conf = if (value.len == 0) null else value;
            break :blk null;
        },
        .title => blk: {
            if (std.mem.startsWith(u8, value, "/")) break :blk "a name that does not start with '/'";
            config.title = if (value.len == 0) null else value;
            break :blk null;
        },
        .cmdline_macro => blk: {
            if (value.len == 0) break :blk "letters, digits and _";
            for (value) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '_') break :blk "letters, digits and _";
            }
            config.cmdline_macro = value;
            break :blk null;
        },
        .update_efi => blk: {
            config.update_efi = if (std.mem.eql(u8, value, "yes"))
                true
            else if (std.mem.eql(u8, value, "no"))
                false
            else
                break :blk "yes or no";
            break :blk null;
        },
        .secure_boot => blk: {
            config.secure_boot = if (std.mem.eql(u8, value, "yes"))
                true
            else if (std.mem.eql(u8, value, "no"))
                false
            else
                break :blk "yes or no";
            break :blk null;
        },
        .log => blk: {
            config.log = std.meta.stringToEnum(LogTarget, value) orelse break :blk "file or syslog";
            break :blk null;
        },
        .snapshots => blk: {
            config.snapshots = std.meta.stringToEnum(SnapshotsMode, value) orelse break :blk "auto or off";
            break :blk null;
        },
        .skip_types => blk: {
            var skip: SkipTypes = .{};
            var words = std.mem.tokenizeAny(u8, value, ", \t");
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, "single")) {
                    skip.single = true;
                } else if (std.mem.eql(u8, word, "pre")) {
                    skip.pre = true;
                } else if (std.mem.eql(u8, word, "post")) {
                    skip.post = true;
                } else break :blk "single, pre or post";
            }
            config.skip_types = skip;
            break :blk null;
        },
        .max_entries => blk: {
            config.max_entries = parseNumber(value) orelse break :blk "a number";
            break :blk null;
        },
        .reserve => blk: {
            config.reserve = if (std.mem.eql(u8, value, "auto"))
                .auto
            else
                .{ .mib = parseNumber(value) orelse break :blk "auto or a number of MiB" };
            break :blk null;
        },
        .snapshot_cmdline_append => blk: {
            if (cmdline.hasRootflags(value)) break :blk "parameters other than rootflags, which limen sets";
            config.snapshot_cmdline_append = value;
            break :blk null;
        },
    };
    const wording = expected orelse return null;
    return try std.fmt.allocPrint(arena, "invalid value '{s}' for '{s}', expected {s}", .{ value, key_text, wording });
}

fn parseNumber(value: []const u8) ?u32 {
    if (value.len == 0) return null;
    for (value) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u32, value, 10) catch null;
}

test "empty text gives the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualDeep(Config{}, (try parse(arena, "")).ok);
}

test "values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = (try parse(arena,
        \\esp = /efi
        \\max_entries = 0
        \\reserve = 512
        \\skip_types = pre, post
        \\update_efi = no
        \\secure_boot = yes
        \\cmdline_macro = MY_CMDLINE
        \\
    )).ok;
    try testing.expectEqualStrings("/efi", c.esp);
    try testing.expectEqual(@as(u32, 0), c.max_entries);
    try testing.expectEqual(Reserve{ .mib = 512 }, c.reserve);
    try testing.expectEqual(SkipTypes{ .pre = true, .post = true }, c.skip_types);
    try testing.expect(!c.update_efi);
    try testing.expect(c.secure_boot);
    try testing.expectEqualStrings("MY_CMDLINE", c.cmdline_macro);
}

test "comments, blank lines and surrounding whitespace" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("My Linux", (try parse(arena, "  # c\n\n  title =   My Linux  \n")).ok.title.?);
}

test "esp loses trailing slashes but keeps the root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("/boot", (try parse(arena, "esp = /boot/")).ok.esp);
    try testing.expectEqualStrings("/boot", (try parse(arena, "esp = /boot//")).ok.esp);
    try testing.expectEqualStrings("/", (try parse(arena, "esp = /")).ok.esp);
}

test "efi_dir is absent by default and loses trailing slashes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect((try parse(arena, "")).ok.efi_dir == null);
    try testing.expectEqualStrings("/opt/limine/bin", (try parse(arena, "efi_dir = /opt/limine/bin/")).ok.efi_dir.?);
    try testing.expectEqualStrings("/", (try parse(arena, "efi_dir = /")).ok.efi_dir.?);
}

test "secure_boot is off by default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(!(try parse(arena_state.allocator(), "")).ok.secure_boot);
}

test "log is file by default and syslog on request" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(LogTarget.file, (try parse(arena, "")).ok.log);
    try testing.expectEqual(LogTarget.syslog, (try parse(arena, "log = syslog")).ok.log);
}

test "empty optional values mean unset" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = (try parse(arena, "limine_conf =\ntitle =\n")).ok;
    try testing.expect(c.limine_conf == null and c.title == null);
}

test "invalid lines name the line and the problem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { text: []const u8, line: usize, message: []const u8 }{
        .{ .text = "colour = blue", .line = 1, .message = "unknown key 'colour'" },
        .{ .text = "esp = /a\nesp = /b", .line = 2, .message = "'esp' is set twice" },
        .{ .text = "max_entries", .line = 1, .message = "expected 'key = value'" },
        .{ .text = "update_efi = maybe", .line = 1, .message = "invalid value 'maybe' for 'update_efi', expected yes or no" },
        .{ .text = "secure_boot = maybe", .line = 1, .message = "invalid value 'maybe' for 'secure_boot', expected yes or no" },
        .{ .text = "esp = boot", .line = 1, .message = "invalid value 'boot' for 'esp', expected an absolute path" },
        .{ .text = "efi_dir = opt", .line = 1, .message = "invalid value 'opt' for 'efi_dir', expected an absolute path" },
        .{ .text = "log = both", .line = 1, .message = "invalid value 'both' for 'log', expected file or syslog" },
        .{ .text = "skip_types = snapshot", .line = 1, .message = "invalid value 'snapshot' for 'skip_types', expected single, pre or post" },
        .{ .text = "max_entries = -1", .line = 1, .message = "invalid value '-1' for 'max_entries', expected a number" },
        .{ .text = "reserve = lots", .line = 1, .message = "invalid value 'lots' for 'reserve', expected auto or a number of MiB" },
        .{ .text = "cmdline_macro =", .line = 1, .message = "invalid value '' for 'cmdline_macro', expected letters, digits and _" },
        .{ .text = "title = /My Linux", .line = 1, .message = "invalid value '/My Linux' for 'title', expected a name that does not start with '/'" },
        .{ .text = "limine_conf = /x", .line = 1, .message = "invalid value '/x' for 'limine_conf', expected a path relative to esp" },
    };
    for (cases) |c| {
        const invalid = (try parse(arena, c.text)).invalid;
        try testing.expectEqual(c.line, invalid.line);
        try testing.expectEqualStrings(c.message, invalid.message);
    }
}

test "snapshot_cmdline_append may not set rootflags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "quiet rootflags=compress=zstd", "quiet\trootflags=x" }) |value| {
        const text = try std.fmt.allocPrint(arena, "snapshot_cmdline_append = {s}\n", .{value});
        const invalid = (try parse(arena, text)).invalid;
        try testing.expectEqual(@as(usize, 1), invalid.line);
        try testing.expectEqualStrings(
            try std.fmt.allocPrint(arena, "invalid value '{s}' for 'snapshot_cmdline_append', expected parameters other than rootflags, which limen sets", .{value}),
            invalid.message,
        );
    }
}

test "dist/limen.conf with every key line uncommented parses to the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dist = try std.Io.Dir.cwd().openDir(testing.io, build_options.dist_dir, .{});
    defer dist.close(testing.io);
    const text = try dist.readFileAlloc(testing.io, "limen.conf", arena, .limited(64 * 1024));

    var uncommented: std.ArrayList(u8) = .empty;
    var key_lines = std.EnumArray(Key, usize).initFill(0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "# ")) continue;
        const rest = line[2..];
        inline for (comptime std.meta.fieldNames(Config)) |name| {
            const after = rest[@min(name.len, rest.len)..];
            if (std.mem.startsWith(u8, rest, name) and std.mem.startsWith(u8, after, " =")) {
                key_lines.getPtr(@field(Key, name)).* += 1;
                try uncommented.appendSlice(arena, rest);
                try uncommented.append(arena, '\n');
            }
        }
    }
    var counts = key_lines.iterator();
    while (counts.next()) |entry| try testing.expectEqual(@as(usize, 1), entry.value.*);

    try testing.expectEqualDeep(Config{ .efi_dir = default_efi_dir }, (try parse(arena, uncommented.items)).ok);
}

test "fuzz: the config file is accepted valid or rejected at a setting" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzConfig, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzConfig(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        "esp = /boot",
        "limine_conf = limine.conf",
        "title = Example Linux",
        "cmdline_macro = CMDLINE",
        "update_efi = no",
        "efi_dir = /opt/limine/bin",
        "log = syslog",
        "snapshots = off",
        "snapshots_dir = /.snapshots",
        "snapper_subvolume = /",
        "skip_types = pre, post",
        "max_entries = 12",
        "reserve = auto",
        "reserve = 64",
        "snapshot_cmdline_append = quiet",
        "esp = boot",
        "esp = ///",
        "title = /x",
        "cmdline_macro = a-b",
        "cmdline_macro =",
        "update_efi = maybe",
        "secure_boot = yes",
        "secure_boot = maybe",
        "efi_dir = opt",
        "log = both",
        "max_entries = 4294967296",
        "reserve = -1",
        "skip_types = pre,,x",
        "snapshot_cmdline_append = quiet \"rootflags=x\"",
        "key",
        "= value",
        "unknown = 1",
        "# comment",
        "\"\"",
    });

    switch (try parse(arena, text)) {
        .invalid => |invalid| {
            const line_count = std.mem.count(u8, text, "\n") + 1;
            try testing.expect(invalid.line >= 1 and invalid.line <= line_count);
            var it = std.mem.splitScalar(u8, text, '\n');
            var rejected: []const u8 = "";
            for (0..invalid.line) |_| rejected = it.next().?;
            const trimmed = std.mem.trim(u8, rejected, " \t\r");
            try testing.expect(trimmed.len > 0 and trimmed[0] != '#');
            try testing.expect(invalid.message.len > 0);
        },
        .ok => |config| {
            for ([_][]const u8{ config.esp, config.snapshots_dir, config.snapper_subvolume }) |path| {
                try testing.expect(std.mem.startsWith(u8, path, "/"));
            }
            try testing.expect(std.mem.eql(u8, config.esp, "/") or !std.mem.endsWith(u8, config.esp, "/"));
            try testing.expect(config.cmdline_macro.len > 0);
            for (config.cmdline_macro) |c| try testing.expect(std.ascii.isAlphanumeric(c) or c == '_');
            if (config.efi_dir) |dir| try testing.expect(std.mem.startsWith(u8, dir, "/"));
            for ([_]?[]const u8{ config.title, config.limine_conf }) |optional| {
                const value = optional orelse continue;
                try testing.expect(value.len > 0 and value[0] != '/');
            }
            try testing.expect(!cmdline.hasRootflags(config.snapshot_cmdline_append));
        },
    }
}

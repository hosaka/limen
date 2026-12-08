const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const build_options = @import("build_options");
const commands = @import("commands.zig");
const config_file = @import("config.zig");

const cases_dir = build_options.testdata_dir ++ "/sync";
const conf_path = "boot/EFI/limine/limine.conf";
const section_prefix = "--- ";

// A case file is a list of sections, each started by a "--- name" line: tree (files, one per line, "path <<< content"
// or a trailing "/" for a directory), config, limine.conf (input), expected (final limine.conf) or error (stderr of a
// failing run), stdout and stderr of the first run, and log (the first run's log line without its timestamp).
const Case = struct {
    tree: []const u8 = "",
    config: ?[]const u8 = null,
    limine_conf: ?[]const u8 = null,
    expected: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    log: ?[]const u8 = null,
};

fn parseCase(text: []const u8) !Case {
    var result: Case = .{};
    var section: ?[]const u8 = null;
    var start: usize = 0;
    var offset: usize = 0;
    while (offset <= text.len) {
        const end = std.mem.findScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = text[offset..end];
        const next = @min(end + 1, text.len + 1);
        if (std.mem.startsWith(u8, line, section_prefix)) {
            if (section) |name| try setSection(&result, name, text[start..offset]);
            section = line[section_prefix.len..];
            start = @min(next, text.len);
        }
        offset = next;
    }
    if (section) |name| try setSection(&result, name, text[start..]);
    return result;
}

fn setSection(result: *Case, name: []const u8, content: []const u8) !void {
    if (std.mem.eql(u8, name, "tree")) {
        result.tree = content;
    } else if (std.mem.eql(u8, name, "config")) {
        result.config = content;
    } else if (std.mem.eql(u8, name, "limine.conf")) {
        result.limine_conf = content;
    } else if (std.mem.eql(u8, name, "expected")) {
        result.expected = content;
    } else if (std.mem.eql(u8, name, "error")) {
        result.@"error" = content;
    } else if (std.mem.eql(u8, name, "stdout")) {
        result.stdout = content;
    } else if (std.mem.eql(u8, name, "stderr")) {
        result.stderr = content;
    } else if (std.mem.eql(u8, name, "log")) {
        result.log = content;
    } else {
        return error.UnknownSection;
    }
}

fn buildTree(dir: Dir, tree: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, tree, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, " <<< ")) |marker| {
            const path = line[0..marker];
            const content = try std.fmt.allocPrint(testing.allocator, "{s}\n", .{line[marker + " <<< ".len ..]});
            defer testing.allocator.free(content);
            try writeFile(dir, path, content);
        } else if (std.mem.endsWith(u8, line, "/")) {
            try dir.createDirPath(testing.io, line);
        } else {
            try writeFile(dir, line, "");
        }
    }
}

fn writeFile(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn readAll(arena: Allocator, dir: Dir, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(testing.io, path, arena, .limited(1024 * 1024));
}

fn exists(dir: Dir, path: []const u8) !bool {
    dir.access(testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

const Run = struct { exit: commands.Exit, out: []const u8, err: []const u8 };

fn run(arena: Allocator, root: Dir, config: config_file.Config) !Run {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: commands.Context = .{
        .io = testing.io,
        .arena = arena,
        .root = root,
        .root_display = "",
        .config = config,
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };
    return .{ .exit = commands.sync(&ctx, .interactive), .out = out.written(), .err = err.written() };
}

fn lastLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    return trimmed[(std.mem.findScalarLast(u8, trimmed, '\n') orelse return trimmed) + 1 ..];
}

fn runCase(arena: Allocator, case: Case) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = tmp.dir;
    try buildTree(root, case.tree);
    const input = case.limine_conf orelse return error.MissingLimineConf;
    try writeFile(root, conf_path, input);

    const config = if (case.config) |text| switch (try config_file.parse(arena, text)) {
        .ok => |parsed| parsed,
        .invalid => return error.InvalidCaseConfig,
    } else config_file.Config{};

    if (case.expected != null and case.@"error" != null) return error.ExpectedAndError;

    const first = try run(arena, root, config);
    const final_conf = try readAll(arena, root, conf_path);

    if (case.@"error") |expected_error| {
        try testing.expectEqual(commands.Exit.failure, first.exit);
        try testing.expectEqualStrings(expected_error, first.err);
        try testing.expectEqualStrings(input, final_conf);
        try testing.expect(!try exists(root, conf_path ++ ".old"));
        return;
    }

    const expected = case.expected orelse return error.MissingExpected;
    try testing.expectEqual(commands.Exit.ok, first.exit);
    try testing.expectEqualStrings(expected, final_conf);
    if (!std.mem.eql(u8, expected, input)) {
        try testing.expectEqualStrings(input, try readAll(arena, root, conf_path ++ ".old"));
    }
    if (case.stdout) |stdout| try testing.expectEqualStrings(stdout, first.out);
    try testing.expectEqualStrings(case.stderr orelse "", first.err);
    if (case.log) |expected_log| {
        const log_text = try readAll(arena, root, "var/log/limen.log");
        const first_line = log_text[0 .. std.mem.findScalar(u8, log_text, '\n') orelse log_text.len];
        const after_timestamp = std.mem.findScalar(u8, first_line, ' ') orelse return error.MalformedLogLine;
        try testing.expectEqualStrings(std.mem.trimEnd(u8, expected_log, "\n"), first_line[after_timestamp + 1 ..]);
    }

    const second = try run(arena, root, config);
    try testing.expectEqual(commands.Exit.ok, second.exit);
    try testing.expectEqualStrings(expected, try readAll(arena, root, conf_path));
    try testing.expect(std.mem.endsWith(u8, lastLine(second.out), "unchanged"));
    try testing.expect(std.mem.find(u8, second.out, "from the limine package") == null);
    if (try exists(root, "var/log")) {
        const log_text = try readAll(arena, root, "var/log/limen.log");
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, log_text, "\n"));
    }
}

test "every sync case file" {
    var dir = try Dir.cwd().openDir(testing.io, cases_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    var failed = false;
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".case")) continue;
        count += 1;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = try dir.readFileAlloc(testing.io, entry.name, arena, .limited(1024 * 1024));
        const case = try parseCase(text);
        runCase(arena, case) catch |err| {
            std.debug.print("sync case {s} failed: {s}\n", .{ entry.name, @errorName(err) });
            failed = true;
        };
    }
    try testing.expect(count > 0);
    try testing.expect(!failed);
}

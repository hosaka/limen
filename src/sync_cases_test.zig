const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const build_options = @import("build_options");
const cli = @import("cli.zig");
const commands = @import("commands.zig");
const list_command = @import("list_command.zig");
const init_command = @import("init_command.zig");
const context = @import("context.zig");
const snapshot_commands = @import("snapshot_commands.zig");
const restore_command = @import("restore_command.zig");
const rollback = @import("rollback.zig");
const rollback_command = @import("rollback_command.zig");
const verify_command = @import("verify_command.zig");
const config_file = @import("config.zig");
const esp_files = @import("esp.zig");
const lock = @import("lock.zig");
const log = @import("log.zig");
const snapshots = @import("snapshots.zig");
const sign = @import("sign.zig");
const test_support = @import("test_support.zig");

const cases_dir = build_options.testdata_dir ++ "/sync";
const limen_path = "boot/limen";
const store_path = "boot/limen/store";
const unreachable_syslog_socket = "/nonexistent/limen-test/log";
const section_prefix = "--- ";
const file_section_prefix = "file ";
const bzimage_section_prefix = "bzimage ";
const initramfs_section_prefix = "initramfs ";
const efi_section_prefix = "efi ";
const expected_file_prefix = "expected ";

// A case file is a list of sections, each started by a "--- name" line: tree (files, one per line, "path <<< content"
// or a trailing "/" for a directory), "file <path>" (a file whose content is the whole section), "bzimage <path>" (a
// boot image of the kernel version in the section's first line), "initramfs <path>" (an initramfs image built from
// "archive" and member lines), "efi <path>" (a PE image from the line "<x64|ia32|aa64> <limine|other> <tag>", which
// limine makes a Limine binary, followed by any of "enrolled input", "enrolled expected" and "enrolled stale", which
// enroll the digest of the limine.conf section, of the expected section or of the text "stale\n", "wider", a slot
// longer than Limine's, and "signed", a certificate table, and the same line gives the same bytes), config, limine.conf
// (input), "conf path" (where limine.conf goes and is read back from, relative to the root, by default
// boot/EFI/limine/limine.conf), mountinfo and cmdline (the running system; without both the root is not the running
// system), space ("<free> <total>" of the ESP in bytes), command (the command line after "limen", default sync), stdin
// (makes stdin a terminal that holds the section's text, without it stdin is not a terminal), expected (final
// limine.conf), error (stderr of a failing run, which changes nothing unless expected is given too), exit (the first
// run's exit code, by default 1 with error and 0 without), "expected <path>" (a file's content after the first run),
// "expected efi <path>" (a file that holds the PE image of the section's line after the first run), stdout and stderr
// of the first run, log (the first run's log line without its timestamp; empty when the run logs nothing), remaining
// (every file under boot/limen after the first run, sorted), absent (paths, one per line, that no longer exist after
// the first run) and "top level" (the btrfs top level a rollback finds in top/, one fact per line: "subvolume <path>
// <id>", "directory <path>" or "default <id>", of which each run sees those whose path exists under top/),
// "snapshots dir" (the line "directory" makes the snapshots directory a plain directory, otherwise it is a btrfs
// subvolume) and signer (one line per signing call of both runs, in order: "ok" signs as test_support.fakeSign does,
// "fail <text>" fails with the text, and a call with no line left fails, so a case without the section fails on any
// signing). A section that ends with the line "\ No newline at end of file", as diff prints it, loses that line and
// the line break before it.
const File = struct { path: []const u8, content: []const u8 };

/// An efi section's line, built once every section is read, as it may enroll the text of a later one.
const EfiLine = struct { path: []const u8, line: []const u8, expected: bool };

const Case = struct {
    tree: []const u8 = "",
    files: []const File = &.{},
    expected_files: []const File = &.{},
    config: ?[]const u8 = null,
    limine_conf: ?[]const u8 = null,
    conf_path: []const u8 = test_support.conf_path,
    mountinfo: ?[]const u8 = null,
    cmdline: ?[]const u8 = null,
    space: ?[]const u8 = null,
    command: []const u8 = "sync",
    stdin: ?[]const u8 = null,
    expected: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    exit: ?[]const u8 = null,
    /// The error of the sync after a failed run, for a failure that a sync meets as well. It must change nothing.
    second_error: ?[]const u8 = null,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    log: ?[]const u8 = null,
    remaining: ?[]const u8 = null,
    absent: []const u8 = "",
    top_level: ?[]const u8 = null,
    snapshots_dir: ?[]const u8 = null,
    signer: []const []const u8 = &.{},
};

const CaseFiles = struct {
    input: std.ArrayList(File) = .empty,
    expected: std.ArrayList(File) = .empty,
    efi: std.ArrayList(EfiLine) = .empty,
};

fn parseCase(arena: Allocator, text: []const u8) !Case {
    var result: Case = .{};
    var files: CaseFiles = .{};
    var section: ?[]const u8 = null;
    var start: usize = 0;
    var offset: usize = 0;
    while (offset <= text.len) {
        const end = std.mem.findScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = text[offset..end];
        const next = @min(end + 1, text.len + 1);
        if (std.mem.startsWith(u8, line, section_prefix)) {
            if (section) |name| try setSection(arena, &result, &files, name, text[start..offset]);
            section = line[section_prefix.len..];
            start = @min(next, text.len);
        }
        offset = next;
    }
    if (section) |name| try setSection(arena, &result, &files, name, text[start..]);
    for (files.efi.items) |efi| {
        const list = if (efi.expected) &files.expected else &files.input;
        try list.append(arena, .{ .path = efi.path, .content = try efiFromLine(arena, efi.line, result) });
    }
    result.files = files.input.items;
    result.expected_files = files.expected.items;
    return result;
}

// "archive none|gzip|zstd|lz4" lines start a part, the other lines are its member names.
fn initramfsFromSection(arena: Allocator, content: []const u8) !([]u8) {
    const archive_prefix = "archive ";
    var parts: std.ArrayList(test_support.ArchivePart) = .empty;
    var members: std.ArrayList([]const u8) = .empty;
    var compression: ?test_support.Compression = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, archive_prefix)) {
            if (compression) |c| try parts.append(arena, .{ .compression = c, .members = members.items });
            members = .empty;
            compression = std.meta.stringToEnum(test_support.Compression, line[archive_prefix.len..]) orelse return error.UnknownCompression;
        } else {
            try members.append(arena, line);
        }
    }
    if (compression) |c| try parts.append(arena, .{ .compression = c, .members = members.items });
    return test_support.initramfsImage(arena, parts.items);
}

const Machine = enum(u16) { x64 = 0x8664, ia32 = 0x014c, aa64 = 0xaa64 };
const EfiKind = enum { limine, other };
const EfiFlag = enum { enrolled, wider, signed };
const EnrolledText = enum { input, expected, stale };

fn efiFromLine(arena: Allocator, line: []const u8, case: Case) ![]u8 {
    var words = std.mem.tokenizeAny(u8, line, " \t\n");
    const machine = std.meta.stringToEnum(Machine, words.next() orelse "") orelse return error.InvalidCaseEfi;
    const kind = std.meta.stringToEnum(EfiKind, words.next() orelse "") orelse return error.InvalidCaseEfi;
    const tag = words.next() orelse return error.InvalidCaseEfi;
    var enrolled: ?[]const u8 = null;
    var wider = false;
    var signed = false;
    while (words.next()) |word| switch (std.meta.stringToEnum(EfiFlag, word) orelse return error.InvalidCaseEfi) {
        .enrolled => enrolled = switch (std.meta.stringToEnum(EnrolledText, words.next() orelse "") orelse return error.InvalidCaseEfi) {
            .input => case.limine_conf orelse return error.MissingLimineConf,
            .expected => case.expected orelse return error.MissingExpected,
            .stale => "stale\n",
        },
        .wider => wider = true,
        .signed => signed = true,
    };
    if (kind == .other and (enrolled != null or wider)) return error.InvalidCaseEfi;
    const slot: test_support.TestSlot = if (enrolled) |text|
        if (wider) .{ .wider_enrolled = text } else .{ .enrolled = text }
    else if (wider) .wider_plain else .plain;
    return test_support.peImageWith(arena, @backingInt(machine), tag, .{ .limine = kind == .limine, .slot = slot, .signed = signed });
}

const no_final_newline = "\n\\ No newline at end of file\n";

fn setSection(arena: Allocator, result: *Case, files: *CaseFiles, name: []const u8, section: []const u8) !void {
    const content = if (std.mem.endsWith(u8, section, no_final_newline))
        section[0 .. section.len - no_final_newline.len]
    else
        std.mem.cutSuffix(u8, section, no_final_newline[0 .. no_final_newline.len - 1]) orelse section;
    if (std.mem.startsWith(u8, name, file_section_prefix)) {
        try files.input.append(arena, .{ .path = name[file_section_prefix.len..], .content = content });
    } else if (std.mem.startsWith(u8, name, bzimage_section_prefix)) {
        const version_line = std.mem.sliceTo(content, '\n');
        const image = try test_support.bzImage(arena, version_line);
        try files.input.append(arena, .{ .path = name[bzimage_section_prefix.len..], .content = image });
    } else if (std.mem.startsWith(u8, name, initramfs_section_prefix)) {
        const image = try initramfsFromSection(arena, content);
        try files.input.append(arena, .{ .path = name[initramfs_section_prefix.len..], .content = image });
    } else if (std.mem.startsWith(u8, name, efi_section_prefix)) {
        try files.efi.append(arena, .{ .path = name[efi_section_prefix.len..], .line = content, .expected = false });
    } else if (std.mem.startsWith(u8, name, expected_file_prefix ++ efi_section_prefix)) {
        const path = name[expected_file_prefix.len + efi_section_prefix.len ..];
        try files.efi.append(arena, .{ .path = path, .line = content, .expected = true });
    } else if (std.mem.startsWith(u8, name, expected_file_prefix)) {
        try files.expected.append(arena, .{ .path = name[expected_file_prefix.len..], .content = content });
    } else if (std.mem.eql(u8, name, "tree")) {
        result.tree = content;
    } else if (std.mem.eql(u8, name, "config")) {
        result.config = content;
    } else if (std.mem.eql(u8, name, "limine.conf")) {
        result.limine_conf = content;
    } else if (std.mem.eql(u8, name, "conf path")) {
        result.conf_path = std.mem.trimEnd(u8, content, "\n");
    } else if (std.mem.eql(u8, name, "mountinfo")) {
        result.mountinfo = content;
    } else if (std.mem.eql(u8, name, "cmdline")) {
        result.cmdline = content;
    } else if (std.mem.eql(u8, name, "space")) {
        result.space = content;
    } else if (std.mem.eql(u8, name, "command")) {
        result.command = content;
    } else if (std.mem.eql(u8, name, "stdin")) {
        result.stdin = content;
    } else if (std.mem.eql(u8, name, "expected")) {
        result.expected = content;
    } else if (std.mem.eql(u8, name, "error")) {
        result.@"error" = content;
    } else if (std.mem.eql(u8, name, "exit")) {
        result.exit = content;
    } else if (std.mem.eql(u8, name, "second error")) {
        result.second_error = content;
    } else if (std.mem.eql(u8, name, "stdout")) {
        result.stdout = content;
    } else if (std.mem.eql(u8, name, "stderr")) {
        result.stderr = content;
    } else if (std.mem.eql(u8, name, "log")) {
        result.log = content;
    } else if (std.mem.eql(u8, name, "remaining")) {
        result.remaining = content;
    } else if (std.mem.eql(u8, name, "absent")) {
        result.absent = content;
    } else if (std.mem.eql(u8, name, "top level")) {
        result.top_level = content;
    } else if (std.mem.eql(u8, name, "snapshots dir")) {
        result.snapshots_dir = content;
    } else if (std.mem.eql(u8, name, "signer")) {
        result.signer = try parseSigner(arena, content);
    } else {
        return error.UnknownSection;
    }
}

fn parseSigner(arena: Allocator, text: []const u8) ![]const []const u8 {
    var answers: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.eql(u8, line, "ok") and !std.mem.startsWith(u8, line, FakeSigner.fail_prefix)) return error.InvalidCaseSigner;
        try answers.append(arena, line);
    }
    return answers.items;
}

/// Answers each signing call with the case's next signer line.
const FakeSigner = struct {
    answers: []const []const u8,
    next: usize = 0,

    const fail_prefix = "fail ";

    fn signer(self: *FakeSigner) sign.Signer {
        return .{ .context = self, .signFn = signFn };
    }

    fn signFn(self_opaque: ?*anyopaque, request: sign.Request) Allocator.Error!sign.Signed {
        const self: *FakeSigner = @ptrCast(@alignCast(self_opaque.?));
        if (self.next == self.answers.len) return .{ .failed = "unexpected signing" };
        const answer = self.answers[self.next];
        self.next += 1;
        if (std.mem.cutPrefix(u8, answer, fail_prefix)) |text| return .{ .failed = text };
        return .{ .ok = try test_support.fakeSign(request.arena, request.bytes) };
    }
};

fn parseCommand(arena: Allocator, text: []const u8) !cli.Invocation {
    var args: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \t\n");
    while (words.next()) |word| try args.append(arena, word);
    return switch (try cli.parse(arena, args.items)) {
        .run => |invocation| invocation,
        else => error.InvalidCaseCommand,
    };
}

fn parseExit(text: []const u8) !context.Exit {
    const code = try std.fmt.parseInt(u8, std.mem.trim(u8, text, " \t\n"), 10);
    return std.enums.fromInt(context.Exit, code) orelse error.InvalidCaseExit;
}

fn parseSpace(text: []const u8) !esp_files.Space {
    var words = std.mem.tokenizeAny(u8, text, " \t\n");
    const free = try std.fmt.parseInt(u64, words.next() orelse return error.InvalidCaseSpace, 10);
    const total = try std.fmt.parseInt(u64, words.next() orelse return error.InvalidCaseSpace, 10);
    if (words.next() != null) return error.InvalidCaseSpace;
    return .{ .free = free, .total = total };
}

fn parseTopLevel(arena: Allocator, text: []const u8) !rollback.Top {
    var subvolumes: std.ArrayList(rollback.Subvolume) = .empty;
    var others: std.ArrayList([]const u8) = .empty;
    var top: rollback.Top = .{};
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = words.next() orelse continue;
        const first = words.next() orelse return error.InvalidCaseTopLevel;
        if (std.mem.eql(u8, kind, "subvolume")) {
            const id = try std.fmt.parseInt(u64, words.next() orelse return error.InvalidCaseTopLevel, 10);
            try subvolumes.append(arena, .{ .path = first, .id = id });
        } else if (std.mem.eql(u8, kind, "directory")) {
            try others.append(arena, first);
        } else if (std.mem.eql(u8, kind, "default")) {
            top.default_id = try std.fmt.parseInt(u64, first, 10);
        } else {
            return error.InvalidCaseTopLevel;
        }
        if (words.next() != null) return error.InvalidCaseTopLevel;
    }
    top.subvolumes = subvolumes.items;
    top.others = others.items;
    return top;
}

// A subvolume or directory the first run deleted or moved away is gone for the second.
fn presentTopLevel(arena: Allocator, top_dir: Dir, declared: rollback.Top) !rollback.Top {
    var subvolumes: std.ArrayList(rollback.Subvolume) = .empty;
    var others: std.ArrayList([]const u8) = .empty;
    for (declared.subvolumes) |subvolume| {
        if (try exists(top_dir, std.mem.trimStart(u8, subvolume.path, "/"))) try subvolumes.append(arena, subvolume);
    }
    for (declared.others) |other| {
        if (try exists(top_dir, std.mem.trimStart(u8, other, "/"))) try others.append(arena, other);
    }
    return .{ .subvolumes = subvolumes.items, .others = others.items, .default_id = declared.default_id };
}

fn buildTree(dir: Dir, tree: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, tree, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, " <<< ")) |marker| {
            const path = line[0..marker];
            const content = try std.fmt.allocPrint(testing.allocator, "{s}\n", .{line[marker + " <<< ".len ..]});
            defer testing.allocator.free(content);
            try test_support.writeFile(dir, path, content);
        } else if (std.mem.endsWith(u8, line, "/")) {
            try dir.createDirPath(testing.io, line);
        } else {
            try test_support.writeFile(dir, line, "");
        }
    }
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

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const Listing = struct { text: []const u8, file_bytes: u64 };

// Lists the entries under sub_path, sorted, one per line; with contents, files carry what they hold.
fn listTree(arena: Allocator, root: Dir, sub_path: []const u8, with_contents: bool) !Listing {
    var dir = root.openDir(testing.io, sub_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .text = "", .file_bytes = 0 },
        else => return err,
    };
    defer dir.close(testing.io);
    var lines: std.ArrayList([]const u8) = .empty;
    var file_bytes: u64 = 0;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(testing.io)) |entry| {
        const path = if (std.mem.eql(u8, sub_path, "."))
            try arena.dupe(u8, entry.path)
        else
            try std.fs.path.join(arena, &.{ sub_path, entry.path });
        // The log grows and the lock file appears with every run that is not a dry run.
        if (std.mem.eql(u8, path, log.path) or std.mem.eql(u8, path, lock.path)) continue;
        if (entry.kind == .directory) {
            if (with_contents) try lines.append(arena, try std.fmt.allocPrint(arena, "{s}/\n", .{path}));
            continue;
        }
        file_bytes += (try entry.dir.statFile(testing.io, entry.basename, .{})).size;
        if (!with_contents) {
            try lines.append(arena, try std.fmt.allocPrint(arena, "{s}\n", .{path}));
            continue;
        }
        const content = try entry.dir.readFileAlloc(testing.io, entry.basename, arena, .limited(16 * 1024 * 1024));
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s} <<< {s}\n", .{ path, content }));
    }
    std.mem.sort([]const u8, lines.items, {}, lessThan);
    return .{ .text = try std.mem.concat(arena, u8, lines.items), .file_bytes = file_bytes };
}

fn snapshotTree(arena: Allocator, root: Dir) ![]const u8 {
    return (try listTree(arena, root, ".", true)).text;
}

const Setup = struct {
    config: config_file.Config,
    invocation: cli.Invocation,
    live: ?snapshots.Live,
    space: ?esp_files.Space,
    top_level: ?rollback.Top,
    snapshots_dir_subvolume: bool,
    stdin: ?[]const u8,
    signer: sign.Signer,
};

const Run = struct { exit: context.Exit, out: []const u8, err: []const u8 };

fn run(arena: Allocator, root: Dir, setup: Setup) !Run {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    // syncfs needs a real file descriptor, which only an iterable directory has.
    var top_dir = try root.openDir(testing.io, "top", .{ .iterate = true });
    defer top_dir.close(testing.io);
    // A case without a top level gets an empty one, so that no command tries to mount a real file system.
    const top_level_override: context.TopLevelOverride = .{
        .top = if (setup.top_level) |declared| try presentTopLevel(arena, top_dir, declared) else .{},
        .dir = top_dir,
    };
    // Each run reads its answer from the start, as each real run gets its own.
    var terminal: Io.Reader = .fixed(setup.stdin orelse "");
    const confirm: context.Confirm = if (setup.invocation.options.yes)
        .yes
    else if (setup.stdin != null)
        .{ .ask = &terminal }
    else
        .no_terminal;
    const ctx: context.Context = .{
        .io = testing.io,
        .arena = arena,
        .root = root,
        .root_display = if (std.mem.eql(u8, setup.invocation.options.root, "/")) "" else setup.invocation.options.root,
        .config = setup.config,
        .dry_run = setup.invocation.options.dry_run,
        .verbose = setup.invocation.options.verbose,
        .out = &out.writer,
        .err = &err.writer,
        .live = setup.live,
        .space_override = setup.space,
        .top_level_override = top_level_override,
        .snapshots_dir_subvolume_override = setup.snapshots_dir_subvolume,
        .confirm = confirm,
        .osrelease = "6.18.67_1",
        .syslog_socket = unreachable_syslog_socket,
        .signer = setup.signer,
    };
    const options = setup.invocation.options;
    const exit = switch (setup.invocation.command) {
        .sync => commands.sync(&ctx, .interactive),
        .list => list_command.list(&ctx, options.all),
        .init => init_command.init(&ctx, options.cmdline),
        .kernel_hook => commands.sync(&ctx, .hook),
        .kernel_guard => commands.kernelGuard(&ctx),
        .capture => snapshot_commands.capture(&ctx, options.numbers, options.force),
        .eliminate => snapshot_commands.eliminate(&ctx, options.numbers),
        .snapper_plugin => snapshot_commands.snapperPlugin(&ctx, options.plugin_args),
        .restore_kernels => restore_command.restoreKernels(&ctx, options.numbers[0], options.force),
        .verify => verify_command.verify(&ctx, options.repair),
        .rollback => rollback_command.dispatch(&ctx, options),
        else => return error.UnsupportedCaseCommand,
    };
    return .{ .exit = exit, .out = out.written(), .err = err.written() };
}

fn expectLogLine(arena: Allocator, root: Dir, expected_log: []const u8) !void {
    const log_text = readAll(arena, root, log.path) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const expected_line = std.mem.trimEnd(u8, expected_log, "\n");
    if (expected_line.len == 0) return testing.expectEqualStrings("", log_text);
    const first_line = log_text[0 .. std.mem.findScalar(u8, log_text, '\n') orelse log_text.len];
    const after_timestamp = std.mem.findScalar(u8, first_line, ' ') orelse return error.MalformedLogLine;
    try testing.expectEqualStrings(expected_line, first_line[after_timestamp + 1 ..]);
}

fn expectNoLogOrLock(root: Dir) !void {
    try testing.expect(!try exists(root, log.path));
    try testing.expect(!try exists(root, lock.path));
}

fn expectRemainingAndAbsent(arena: Allocator, root: Dir, case: Case) !void {
    var absent = std.mem.tokenizeScalar(u8, case.absent, '\n');
    while (absent.next()) |path| try testing.expect(!try exists(root, path));
    if (case.remaining) |remaining| {
        try testing.expectEqualStrings(remaining, (try listTree(arena, root, limen_path, false)).text);
    }
}

fn lastLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    return trimmed[(std.mem.findScalarLast(u8, trimmed, '\n') orelse return trimmed) + 1 ..];
}

/// Builds the case's tree in `root` and returns the setup of its runs, which sign through `fake_signer`.
fn setUp(arena: Allocator, root: Dir, case: Case, fake_signer: *FakeSigner) !Setup {
    try buildTree(root, case.tree);
    try root.createDirPath(testing.io, "top");
    for (case.files) |file| try test_support.writeFile(root, file.path, file.content);
    try test_support.writeFile(root, case.conf_path, case.limine_conf orelse return error.MissingLimineConf);

    if ((case.mountinfo == null) != (case.cmdline == null)) return error.MountinfoWithoutCmdline;
    return .{
        .config = if (case.config) |text| switch (try config_file.parse(arena, text)) {
            .ok => |parsed| parsed,
            .invalid => return error.InvalidCaseConfig,
        } else .{},
        .invocation = try parseCommand(arena, case.command),
        .live = if (case.mountinfo) |mountinfo| .{ .mountinfo = mountinfo, .cmdline = case.cmdline.? } else null,
        .space = if (case.space) |text| try parseSpace(text) else null,
        .top_level = if (case.top_level) |text| try parseTopLevel(arena, text) else null,
        .snapshots_dir_subvolume = !std.mem.eql(u8, std.mem.trimEnd(u8, case.snapshots_dir orelse "", "\n"), "directory"),
        .stdin = case.stdin,
        .signer = fake_signer.signer(),
    };
}

fn runCase(arena: Allocator, case: Case) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = tmp.dir;
    // Both runs share it, so a second run that signs again fails the case unless a line is left for it.
    var fake_signer: FakeSigner = .{ .answers = case.signer };
    var setup = try setUp(arena, root, case, &fake_signer);
    const input = case.limine_conf.?;
    const expected_exit: ?context.Exit = if (case.exit) |text| try parseExit(text) else null;
    const dry_run = setup.invocation.options.dry_run;

    const initial_tree = try snapshotTree(arena, root);
    const initial_store_bytes = (try listTree(arena, root, store_path, false)).file_bytes;
    const first = try run(arena, root, setup);
    const final_conf = try readAll(arena, root, case.conf_path);

    if (case.@"error") |expected_error| {
        try testing.expectEqual(expected_exit orelse .failure, first.exit);
        try testing.expectEqualStrings(expected_error, first.err);
        if (case.stdout) |stdout| try testing.expectEqualStrings(stdout, first.out);
        if (case.log) |expected_log| try expectLogLine(arena, root, expected_log);
        if (case.expected == null) {
            try testing.expectEqualStrings(input, final_conf);
            try testing.expectEqualStrings(initial_tree, try snapshotTree(arena, root));
            try expectRemainingAndAbsent(arena, root, case);
            if ((setup.invocation.command == .verify or setup.invocation.command == .kernel_guard) and !setup.invocation.options.repair) try expectNoLogOrLock(root);
            return;
        }
    }

    const command = setup.invocation.command;
    if (command == .list or command == .kernel_guard or (command == .verify and !setup.invocation.options.repair)) {
        try testing.expectEqual(expected_exit orelse .ok, first.exit);
        try testing.expectEqualStrings(case.stdout orelse return error.MissingStdout, first.out);
        try testing.expectEqualStrings(case.stderr orelse "", first.err);
        try testing.expectEqualStrings(initial_tree, try snapshotTree(arena, root));
        try expectNoLogOrLock(root);
        return;
    }
    const expected = case.expected orelse return error.MissingExpected;
    const failed = case.@"error" != null;
    if (!failed) {
        try testing.expectEqual(expected_exit orelse .ok, first.exit);
        try testing.expectEqualStrings(case.stderr orelse "", first.err);
    }
    try testing.expectEqualStrings(expected, final_conf);
    if (dry_run) try testing.expectEqualStrings(initial_tree, try snapshotTree(arena, root));
    if (!std.mem.eql(u8, expected, input)) {
        try testing.expectEqualStrings(input, try readAll(arena, root, try std.mem.concat(arena, u8, &.{ case.conf_path, ".old" })));
    }
    if (case.stdout) |stdout| try testing.expectEqualStrings(stdout, first.out);
    for (case.expected_files) |file| try testing.expectEqualStrings(file.content, try readAll(arena, root, file.path));
    try expectRemainingAndAbsent(arena, root, case);
    if (case.log) |expected_log| try expectLogLine(arena, root, expected_log);
    const store_listing = try listTree(arena, root, store_path, false);
    // Repeating a rollback or an undo is not a no-op by design, and a sync after one would render the kernels for the
    // fixture's live root, whose mountinfo does not show the exchange.
    if (command == .rollback and !setup.invocation.options.finish and !dry_run and !failed) return;

    // The ESP's free space follows the store, so the second run sees what the first one removed or added.
    if (setup.space) |*space| space.free = space.free + initial_store_bytes - store_listing.file_bytes;
    // Repeating a capture or an eliminate is not a no-op by design, but the sync they include must leave nothing
    // for a sync to do, and so must a failed run that changed something. The plugin is repeated as it is, since
    // where it does not apply, such as in a snapshot boot, a sync would act or fail.
    switch (setup.invocation.command) {
        .capture, .eliminate => setup.invocation.command = .sync,
        else => if (failed) {
            setup.invocation.command = .sync;
        },
    }
    const settled_tree = try snapshotTree(arena, root);
    const second = try run(arena, root, setup);
    if (case.second_error) |expected_error| {
        try testing.expect(failed);
        try testing.expectEqual(context.Exit.failure, second.exit);
        try testing.expectEqualStrings(expected_error, second.err);
    } else try testing.expectEqual(context.Exit.ok, second.exit);
    try testing.expectEqualStrings(settled_tree, try snapshotTree(arena, root));
    if (!dry_run) {
        // A second init finds limine.conf set up already and says so.
        const settled = if (command == .init) "nothing was changed" else "unchanged";
        if (second.out.len > 0) try testing.expect(std.mem.endsWith(u8, lastLine(second.out), settled));
        for ([_][]const u8{ "limen: updated ", "limen: enrolled ", "dropped", "removed" }) |change| {
            try testing.expect(std.mem.find(u8, second.out, change) == null);
        }
    }
    if (try exists(root, "var/log")) {
        const log_text = readAll(arena, root, log.path) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        const silent = if (case.log) |expected_log| std.mem.trimEnd(u8, expected_log, "\n").len == 0 else false;
        const lines_per_run: usize = if (dry_run or silent) 0 else 1;
        try testing.expectEqual(2 * lines_per_run, std.mem.count(u8, log_text, "\n"));
    }
}

// A case's tree cannot hold a file that cannot be read, so these cases run again with one added.
test "restore-kernels and rollback warn about a candidate that cannot be read as sync does, and go on" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const warning = "limen: warning: could not read /boot/EFI/Microsoft/x.efi (permission denied), it was not checked for Limine\n";
    const names = [_][]const u8{
        "restore-force.case",
        "rollback.case",
        "rollback-confirm-yes.case",
        "rollback-dry-run.case",
        "rollback-snapshot-boot.case",
        "rollback-undo.case",
        "rollback-finish.case",
        "rollback-finish-dry-run.case",
    };
    var dir = try Dir.cwd().openDir(testing.io, cases_dir, .{});
    defer dir.close(testing.io);
    for (names) |name| {
        errdefer std.debug.print("with an unreadable candidate, sync case {s} failed\n", .{name});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const case = try parseCase(arena, try dir.readFileAlloc(testing.io, name, arena, .limited(1024 * 1024)));
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fake_signer: FakeSigner = .{ .answers = case.signer };
        const setup = try setUp(arena, tmp.dir, case, &fake_signer);
        try test_support.writeFile(tmp.dir, "boot/EFI/Microsoft/x.efi", "windows");
        try tmp.dir.setFilePermissions(testing.io, "boot/EFI/Microsoft/x.efi", @fromBackingInt(0), .{});

        const result = try run(arena, tmp.dir, setup);
        try testing.expectEqual(if (case.exit) |text| try parseExit(text) else .ok, result.exit);
        if (case.stdout) |stdout| try testing.expectEqualStrings(stdout, result.out);
        const at = std.mem.find(u8, result.err, warning) orelse return error.MissingWarning;
        const rest = try std.mem.concat(arena, u8, &.{ result.err[0..at], result.err[at + warning.len ..] });
        try testing.expectEqualStrings(case.stderr orelse "", rest);
        if (std.mem.find(u8, result.err, "[y/N]")) |question| try testing.expect(at < question);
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
        const case = try parseCase(arena, text);
        runCase(arena, case) catch |err| {
            std.debug.print("sync case {s} failed: {s}\n", .{ entry.name, @errorName(err) });
            failed = true;
        };
    }
    try testing.expect(count > 0);
    try testing.expect(!failed);
}

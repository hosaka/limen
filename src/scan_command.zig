const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const testing = std.testing;
const context = @import("context.zig");
const Context = context.Context;
const Exit = context.Exit;
const scan_mod = @import("scan.zig");
const mountinfo = @import("mountinfo.zig");
const state = @import("state.zig");
const reason = @import("reason.zig").reason;

const variable_limit = 64 * 1024;
const uevent_limit = 4096;
const mountinfo_limit = 4 * 1024 * 1024;

pub const Sources = struct {
    efivars: []const u8 = "/sys/firmware/efi/efivars",
    sys_block: []const u8 = "/sys/class/block",
    mountinfo: []const u8 = "/proc/self/mountinfo",
};

pub fn scan(ctx: *const Context, protocol: ?scan_mod.Protocol) Exit {
    return scanFrom(ctx, protocol, .{});
}

const no_entries = "limen: no firmware boot entries to add, -v shows the skipped ones\n";

fn variablePath(ctx: *const Context, sources: Sources, name: []const u8) []const u8 {
    return std.fmt.allocPrint(ctx.arena, "{s}/{s}-{s}", .{ sources.efivars, name, scan_mod.global_namespace }) catch sources.efivars;
}

fn readVariable(ctx: *const Context, efivars: Dir, name: []const u8) ![]const u8 {
    const file_name = try std.fmt.allocPrint(ctx.arena, "{s}-{s}", .{ name, scan_mod.global_namespace });
    return efivars.readFileAlloc(ctx.io, file_name, ctx.arena, .limited(variable_limit));
}

pub fn scanFrom(ctx: *const Context, protocol: ?scan_mod.Protocol, sources: Sources) Exit {
    const io = ctx.io;
    var efivars = Dir.openDirAbsolute(io, sources.efivars, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) {
            ctx.err.print("limen: {s} does not exist, scan needs a UEFI boot with efivarfs mounted\n", .{sources.efivars}) catch {};
        } else {
            ctx.err.print("limen: could not read {s}: {s}\n", .{ sources.efivars, reason(err) }) catch {};
        }
        return .failure;
    };
    defer efivars.close(io);

    var it = efivars.iterate();
    const first = it.next(io) catch |err| {
        ctx.err.print("limen: could not read {s}: {s}\n", .{ sources.efivars, reason(err) }) catch {};
        return .failure;
    };
    if (first == null) {
        ctx.err.print("limen: {s} is empty, efivarfs is not mounted there\n", .{sources.efivars}) catch {};
        return .failure;
    }

    const order_bytes = readVariable(ctx, efivars, "BootOrder") catch |err| {
        if (err == error.FileNotFound) {
            ctx.err.writeAll(no_entries) catch {};
            return .ok;
        }
        ctx.err.print("limen: could not read {s}: {s}\n", .{ variablePath(ctx, sources, "BootOrder"), reason(err) }) catch {};
        return .failure;
    };
    const order = (scan_mod.decodeBootOrder(ctx.arena, order_bytes) catch return outOfMemory(ctx)) orelse {
        ctx.err.print("limen: {s} is malformed\n", .{variablePath(ctx, sources, "BootOrder")}) catch {};
        return .failure;
    };
    const boot_current = if (readVariable(ctx, efivars, "BootCurrent")) |bytes| scan_mod.decodeBootCurrent(bytes) else |_| null;

    var printed: usize = 0;
    for (order) |number| {
        const name = std.fmt.allocPrint(ctx.arena, "Boot{X:0>4}", .{number}) catch return outOfMemory(ctx);
        const bytes = readVariable(ctx, efivars, name) catch |err| {
            if (err == error.FileNotFound) {
                if (ctx.verbose) ctx.err.print("limen: skipped {s}: there is no {s} variable\n", .{ name, name }) catch {};
            } else {
                ctx.err.print("limen: warning: could not read {s}: {s}, {s} is left out\n", .{ variablePath(ctx, sources, name), reason(err), name }) catch {};
            }
            continue;
        };
        const entry = (scan_mod.decodeVariable(ctx.arena, number, bytes) catch return outOfMemory(ctx)) orelse {
            ctx.err.print("limen: warning: {s} is malformed, {s} is left out\n", .{ variablePath(ctx, sources, name), name }) catch {};
            continue;
        };
        const entry_title = scan_mod.title(ctx.arena, entry) catch return outOfMemory(ctx);

        if (scan_mod.skipReason(entry, boot_current)) |skip| {
            if (ctx.verbose) ctx.err.print("limen: skipped {s} \"{s}\": {s}\n", .{ name, entry_title, scan_mod.skipText(skip) }) catch {};
            continue;
        }

        const decision = scan_mod.choose(entry, protocol);
        if (decision.note) |note| printNote(ctx, note, name, entry_title, decision.protocol);
        const chosen = decision.protocol orelse continue;

        if (printed > 0) ctx.out.writeAll("\n") catch return .failure;
        const path = switch (chosen) {
            .efi => casedPath(ctx, sources, entry, name) catch return outOfMemory(ctx),
            .efi_boot_entry => entry.file.?,
        };
        scan_mod.render(ctx.out, ctx.arena, entry, chosen, path) catch return .failure;
        printed += 1;
    }

    if (printed == 0) ctx.err.writeAll(no_entries) catch {};
    return .ok;
}

fn mountPointOfPartition(ctx: *const Context, sources: Sources, partition: [16]u8) !?[]const u8 {
    var guid_buf: [36]u8 = undefined;
    const guid = scan_mod.formatGuid(&guid_buf, partition);
    var block = Dir.openDirAbsolute(ctx.io, sources.sys_block, .{ .iterate = true }) catch return null;
    defer block.close(ctx.io);

    var dev: ?[]const u8 = null;
    var it = block.iterate();
    while (it.next(ctx.io) catch null) |item| {
        const uevent_path = try std.fmt.allocPrint(ctx.arena, "{s}/{s}/uevent", .{ sources.sys_block, item.name });
        const text = state.readProcfs(ctx.io, ctx.arena, uevent_path, uevent_limit) orelse continue;
        const uevent = (try scan_mod.parseUevent(ctx.arena, text)) orelse continue;
        if (std.ascii.eqlIgnoreCase(uevent.partuuid, guid)) {
            dev = uevent.dev;
            break;
        }
    }

    const mounts_text = state.readProcfs(ctx.io, ctx.arena, sources.mountinfo, mountinfo_limit) orelse return null;
    return scan_mod.mountPointOf(try mountinfo.parse(ctx.arena, mounts_text), dev orelse return null);
}

fn listNames(ctx: *const Context, dir_path: []const u8, with_directories: bool) ![]const []const u8 {
    var dir = try Dir.openDirAbsolute(ctx.io, dir_path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |item| {
        if (!with_directories and item.kind == .directory) continue;
        try names.append(ctx.arena, try ctx.arena.dupe(u8, item.name));
    }
    return names.items;
}

fn warnMissing(ctx: *const Context, file: []const u8, name: []const u8, mount_point: []const u8) []const u8 {
    ctx.err.print("limen: warning: {s} ({s}) is not on its partition, which is mounted at {s}\n", .{ file, name, mount_point }) catch {};
    return file;
}

// Limine matches long names by case, so the path is printed as it is on the partition.
fn casedPath(ctx: *const Context, sources: Sources, entry: scan_mod.BootEntry, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const file = entry.file.?;
    const checked = scan_mod.needsCaseCheck(file);
    const mount_point = (try mountPointOfPartition(ctx, sources, entry.partition.?)) orelse {
        if (checked) ctx.err.print("limen: warning: the case of {s} ({s}) was not checked, its partition is not mounted. Limine matches long names by case: mount the partition and scan again, or check the path by hand\n", .{ file, name }) catch {};
        return file;
    };

    var dir_path = mount_point;
    var result: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, file, '/');
    while (parts.next()) |part| {
        const is_file = parts.peek() == null;
        const names = listNames(ctx, dir_path, !is_file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotDir => return warnMissing(ctx, file, name, mount_point),
            else => {
                if (checked) ctx.err.print("limen: warning: the case of {s} ({s}) was not checked, could not read {s}: {s}. Limine matches long names by case: check the path by hand\n", .{ file, name, dir_path, reason(err) }) catch {};
                return file;
            },
        };
        const picked = scan_mod.pickName(names, part) orelse return warnMissing(ctx, file, name, mount_point);
        try result.append(ctx.arena, '/');
        try result.appendSlice(ctx.arena, picked);
        dir_path = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir_path, "/"), picked });
    }
    return result.items;
}

fn printNote(ctx: *const Context, note: scan_mod.Note, name: []const u8, entry_title: []const u8, written_with: ?scan_mod.Protocol) void {
    switch (note) {
        .not_on_gpt => ctx.err.print("limen: warning: {s} \"{s}\" is not on a GPT partition, so it is written with {s}\n", .{ name, entry_title, @tagName(written_with.?) }) catch {},
        .unreadable_path => ctx.err.print("limen: warning: Limine cannot read the path of {s} \"{s}\", so it is written with {s}\n", .{ name, entry_title, @tagName(written_with.?) }) catch {},
        .not_nameable => ctx.err.print("limen: warning: Limine cannot find {s} \"{s}\" by its description, so it is written with {s}\n", .{ name, entry_title, @tagName(written_with.?) }) catch {},
        .neither => ctx.err.print("limen: warning: left out {s} \"{s}\": Limine can neither load it from a GPT partition nor find it by its description\n", .{ name, entry_title }) catch {},
    }
}

fn outOfMemory(ctx: *const Context) Exit {
    ctx.err.writeAll("limen: out of memory\n") catch {};
    return .failure;
}

const fixtures_dir = @import("build_options").testdata_dir ++ "/efivars";

const Staged = struct { name: []const u8, bytes: []const u8 };

fn fixture(arena: std.mem.Allocator, name: []const u8) !Staged {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}-{s}", .{ fixtures_dir, name, scan_mod.global_namespace });
    return .{ .name = name, .bytes = try Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(4096)) };
}

fn allFixtures(arena: std.mem.Allocator) ![]const Staged {
    const names = [_][]const u8{ "Boot0000", "Boot0001", "Boot0002", "Boot0003", "Boot0004", "BootCurrent", "BootOrder" };
    const staged = try arena.alloc(Staged, names.len);
    for (names, staged) |name, *slot| slot.* = try fixture(arena, name);
    return staged;
}

fn withVariable(arena: std.mem.Allocator, files: []const Staged, replacement: Staged) ![]const Staged {
    var out: std.ArrayList(Staged) = .empty;
    var replaced = false;
    for (files) |file| {
        if (std.mem.eql(u8, file.name, replacement.name)) {
            try out.append(arena, replacement);
            replaced = true;
        } else try out.append(arena, file);
    }
    if (!replaced) try out.append(arena, replacement);
    return out.items;
}

fn bootOrder(arena: std.mem.Allocator, numbers: []const u16) !Staged {
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(arena, &.{ 7, 0, 0, 0 });
    for (numbers) |number| {
        var unit: [2]u8 = undefined;
        std.mem.writeInt(u16, &unit, number, .little);
        try bytes.appendSlice(arena, &unit);
    }
    return .{ .name = "BootOrder", .bytes = bytes.items };
}

const Result = struct { exit: Exit, out: []const u8, err: []const u8, efivars: []const u8, tmp_path: []const u8 };

const Setup = struct {
    files: []const Staged,
    create_efivars: bool = true,
    verbose: bool = false,
    protocol: ?scan_mod.Protocol = null,
    uevent: ?[]const u8 = null,
    mountinfo: []const u8 = "",
    tree_files: []const []const u8 = &.{},
};

fn runScan(arena: std.mem.Allocator, setup: Setup) !Result {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Dir.max_path_bytes]u8 = undefined;
    const tmp_path = try arena.dupe(u8, path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)]);
    if (setup.create_efivars) try tmp.dir.createDirPath(testing.io, "efivars");
    try tmp.dir.createDirPath(testing.io, "block");
    const mountinfo_text = try std.mem.replaceOwned(u8, arena, setup.mountinfo, "<tmp>", tmp_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mountinfo", .data = mountinfo_text });
    if (setup.uevent) |uevent| {
        try tmp.dir.createDirPath(testing.io, "block/vdb3");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "block/vdb3/uevent", .data = uevent });
    }
    for (setup.tree_files) |file| {
        const sub_path = try std.fmt.allocPrint(arena, "standin/{s}", .{file});
        if (std.fs.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = "" });
    }
    for (setup.files) |file| {
        const sub_path = try std.fmt.allocPrint(arena, "efivars/{s}-{s}", .{ file.name, scan_mod.global_namespace });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = file.bytes });
    }

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = setup.verbose,
        .out = &out.writer,
        .err = &err.writer,
    };
    const efivars = try std.fmt.allocPrint(arena, "{s}/efivars", .{tmp_path});
    const exit = scanFrom(&ctx, setup.protocol, .{
        .efivars = efivars,
        .sys_block = try std.fmt.allocPrint(arena, "{s}/block", .{tmp_path}),
        .mountinfo = try std.fmt.allocPrint(arena, "{s}/mountinfo", .{tmp_path}),
    });
    return .{ .exit = exit, .out = out.written(), .err = err.written(), .efivars = efivars, .tmp_path = tmp_path };
}

const windows_entry = "/Windows Boot Manager\n    comment: firmware entry Boot0000\n    protocol: efi_boot_entry\n    entry: Windows Boot Manager\n";
const skipped = "limen: skipped ";

test "scan prints the target machine's Windows entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{ .files = try allFixtures(arena) });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("", result.err);
    try testing.expectEqualStrings(windows_entry, result.out);
}

test "-v names each skipped entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try allFixtures(arena);
    const booted = (try scan_mod.decodeVariable(arena, 1, (try fixture(arena, "Boot0001")).bytes)).?;
    const expected = try std.fmt.allocPrint(
        arena,
        skipped ++ "Boot0001 \"{s}\": this system booted through it\n" ++
            skipped ++ "Boot0002 \"UEFI:CD/DVD Drive\": it names no file\n" ++
            skipped ++ "Boot0003 \"UEFI:Removable Device\": it names no file\n" ++
            skipped ++ "Boot0004 \"UEFI:Network Device\": it names no file\n",
        .{try scan_mod.title(arena, booted)},
    );
    const result = try runScan(arena, .{ .files = files, .verbose = true });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(expected, result.err);
    try testing.expectEqualStrings(windows_entry, result.out);
}

test "entries with the same description are all printed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const copy: Staged = .{ .name = "Boot0005", .bytes = (try fixture(arena, "Boot0000")).bytes };
    var files = try withVariable(arena, try allFixtures(arena), copy);
    files = try withVariable(arena, files, try bootOrder(arena, &.{ 1, 0, 5 }));
    const result = try runScan(arena, .{ .files = files });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("", result.err);
    try testing.expectEqualStrings(
        windows_entry ++ "\n" ++
            "/Windows Boot Manager\n    comment: firmware entry Boot0005\n    protocol: efi_boot_entry\n    entry: Windows Boot Manager\n",
        result.out,
    );
}

test "a number without its variable is skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try withVariable(arena, try allFixtures(arena), try bootOrder(arena, &.{ 7, 0 }));
    const result = try runScan(arena, .{ .files = files, .verbose = true });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_entry, result.out);
    try testing.expect(std.mem.startsWith(u8, result.err, skipped ++ "Boot0007: there is no Boot0007 variable\n"));
}

test "a variable that does not decode is left out with a warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cut: Staged = .{ .name = "Boot0000", .bytes = (try fixture(arena, "Boot0000")).bytes[0..9] };
    var files = try withVariable(arena, try allFixtures(arena), cut);
    files = try withVariable(arena, files, try bootOrder(arena, &.{0}));
    const result = try runScan(arena, .{ .files = files });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("", result.out);
    const expected = try std.fmt.allocPrint(
        arena,
        "limen: warning: {s}/Boot0000-8be4df61-93ca-11d2-aa0d-00e098032b8c is malformed, Boot0000 is left out\n" ++ no_entries,
        .{result.efivars},
    );
    try testing.expectEqualStrings(expected, result.err);
}

test "without BootOrder there is nothing to add" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{ .files = &.{try fixture(arena, "BootCurrent")} });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("", result.out);
    try testing.expectEqualStrings(no_entries, result.err);
}

test "scan fails without efivarfs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const missing = try runScan(arena, .{ .files = &.{}, .create_efivars = false });
    try testing.expectEqual(Exit.failure, missing.exit);
    try testing.expectEqualStrings("", missing.out);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: {s} does not exist, scan needs a UEFI boot with efivarfs mounted\n", .{missing.efivars}),
        missing.err,
    );

    const empty = try runScan(arena, .{ .files = &.{} });
    try testing.expectEqual(Exit.failure, empty.exit);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: {s} is empty, efivarfs is not mounted there\n", .{empty.efivars}),
        empty.err,
    );

    const short: Staged = .{ .name = "BootOrder", .bytes = &.{ 7, 0, 0 } };
    const malformed = try runScan(arena, .{ .files = &.{short} });
    try testing.expectEqual(Exit.failure, malformed.exit);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: {s}/BootOrder-8be4df61-93ca-11d2-aa0d-00e098032b8c is malformed\n", .{malformed.efivars}),
        malformed.err,
    );
}

const mbr_node_signature: [16]u8 = .{ 1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

fn firmwareEntry(arena: std.mem.Allocator, number: u16, description: []const u8, signature_type: u8, file: []const u8) !Staged {
    const units = try std.unicode.utf8ToUtf16LeAlloc(arena, description);
    const hd = scan_mod.hdNode(signature_type, mbr_node_signature);
    const bytes = try scan_mod.testVariable(arena, scan_mod.load_option_active, units, &.{ &hd, try scan_mod.fileNode(arena, file) });
    return .{ .name = try std.fmt.allocPrint(arena, "Boot{X:0>4}", .{number}), .bytes = bytes };
}

test "an entry Limine can neither load nor find is left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]Staged{ try bootOrder(arena, &.{9}), try firmwareEntry(arena, 9, "a${b}", 1, "/EFI/x/x.efi") };
    const result = try runScan(arena, .{ .files = &files });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings("", result.out);
    try testing.expectEqualStrings(
        "limen: warning: left out Boot0009 \"a {b}\": Limine can neither load it from a GPT partition nor find it by its description\n" ++ no_entries,
        result.err,
    );
}

test "the notes of choose as warnings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const mbr = [_]Staged{ try bootOrder(arena, &.{9}), try firmwareEntry(arena, 9, "Disk", 1, "/EFI/x/x.efi") };
    const forced = try runScan(arena, .{ .files = &mbr, .protocol = .efi });
    try testing.expectEqual(Exit.ok, forced.exit);
    try testing.expectEqualStrings("/Disk\n    comment: firmware entry Boot0009\n    protocol: efi_boot_entry\n    entry: Disk\n", forced.out);
    try testing.expectEqualStrings("limen: warning: Boot0009 \"Disk\" is not on a GPT partition, so it is written with efi_boot_entry\n", forced.err);

    var guid_buf: [36]u8 = undefined;
    const guid = scan_mod.formatGuid(&guid_buf, mbr_node_signature);
    const windows = [_]Staged{
        try bootOrder(arena, &.{8}),
        try firmwareEntry(arena, 8, "Windows${x}", 2, "/EFI/Microsoft/Boot/bootmgfw.efi"),
    };
    const unnameable = try runScan(arena, .{ .files = &windows });
    try testing.expectEqual(Exit.ok, unnameable.exit);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "/Windows {{x}}\n    comment: firmware entry Boot0008\n    protocol: efi\n    path: guid({s}):/EFI/Microsoft/Boot/bootmgfw.efi\n", .{guid}),
        unnameable.out,
    );
    try testing.expectEqualStrings(
        "limen: warning: Limine cannot find Boot0008 \"Windows {x}\" by its description, so it is written with efi\n" ++
            "limen: warning: the case of /EFI/Microsoft/Boot/bootmgfw.efi (Boot0008) was not checked, its partition is not mounted. Limine matches long names by case: mount the partition and scan again, or check the path by hand\n",
        unnameable.err,
    );
}

test "a path that Limine cannot read is written with efi_boot_entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]Staged{ try bootOrder(arena, &.{9}), try gptEntry(arena, 9, "Disk", "/EFI/a#b/x.efi") };
    const expected = "/Disk\n    comment: firmware entry Boot0009\n    protocol: efi_boot_entry\n    entry: Disk\n";

    const default = try runScan(arena, .{ .files = &files });
    try testing.expectEqual(Exit.ok, default.exit);
    try testing.expectEqualStrings(expected, default.out);
    try testing.expectEqualStrings("", default.err);

    const forced = try runScan(arena, .{ .files = &files, .protocol = .efi });
    try testing.expectEqual(Exit.ok, forced.exit);
    try testing.expectEqualStrings(expected, forced.out);
    try testing.expectEqualStrings("limen: warning: Limine cannot read the path of Boot0009 \"Disk\", so it is written with efi_boot_entry\n", forced.err);
}

const windows_guid = "d0727da1-f3df-460e-9088-1b7c5703aa49";
const windows_uevent = "MAJOR=254\nMINOR=3\nPARTUUID=D0727DA1-F3DF-460E-9088-1B7C5703AA49\n";
const windows_efi_entry = "/Windows\n    comment: firmware entry Boot0000\n    protocol: efi\n    path: guid(" ++ windows_guid ++ "):";

fn windowsFiles(arena: std.mem.Allocator, file: []const u8) ![]const Staged {
    const files = [_]Staged{ try bootOrder(arena, &.{0}), try gptEntry(arena, 0, "Windows", file) };
    return arena.dupe(Staged, &files);
}

fn gptEntry(arena: std.mem.Allocator, number: u16, description: []const u8, file: []const u8) !Staged {
    const units = try std.unicode.utf8ToUtf16LeAlloc(arena, description);
    const hd = scan_mod.hdNode(2, .{ 0xa1, 0x7d, 0x72, 0xd0, 0xdf, 0xf3, 0x0e, 0x46, 0x90, 0x88, 0x1b, 0x7c, 0x57, 0x03, 0xaa, 0x49 });
    const bytes = try scan_mod.testVariable(arena, scan_mod.load_option_active, units, &.{ &hd, try scan_mod.fileNode(arena, file) });
    return .{ .name = try std.fmt.allocPrint(arena, "Boot{X:0>4}", .{number}), .bytes = bytes };
}

test "the case walk starts at the mount of the whole partition" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI"),
        .protocol = .efi,
        .uevent = windows_uevent,
        .mountinfo = "41 28 254:3 /EFI <tmp>/bind rw - vfat /dev/vdb3 rw\n40 28 254:3 / <tmp>/standin rw - vfat /dev/vdb3 rw\n",
        .tree_files = &.{"EFI/Microsoft/Boot/bootmgfw.efi"},
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/Microsoft/Boot/bootmgfw.efi\n", result.out);
    try testing.expectEqualStrings("", result.err);
}

test "an unmounted partition keeps the firmware's path and warns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI"),
        .protocol = .efi,
        .uevent = windows_uevent,
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI\n", result.out);
    try testing.expectEqualStrings(
        "limen: warning: the case of /EFI/MICROSOFT/BOOT/BOOTMGFW.EFI (Boot0000) was not checked, its partition is not mounted. Limine matches long names by case: mount the partition and scan again, or check the path by hand\n",
        result.err,
    );
}

test "a file missing from its mounted partition is printed and warned about" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI"),
        .protocol = .efi,
        .uevent = windows_uevent,
        .mountinfo = "40 28 254:3 / <tmp>/standin rw - vfat /dev/vdb3 rw\n",
        .tree_files = &.{"EFI/Microsoft/Boot/other.efi"},
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI\n", result.out);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: warning: /EFI/MICROSOFT/BOOT/BOOTMGFW.EFI (Boot0000) is not on its partition, which is mounted at {s}/standin\n", .{result.tmp_path}),
        result.err,
    );
}

test "short names need no check" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/BOOT/BOOTX64.EFI"),
        .protocol = .efi,
        .uevent = windows_uevent,
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/BOOT/BOOTX64.EFI\n", result.out);
    try testing.expectEqualStrings("", result.err);
}

test "a file under a regular file is missing from its partition" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/BOOT/BOOTX64.EFI"),
        .protocol = .efi,
        .uevent = windows_uevent,
        .mountinfo = "40 28 254:3 / <tmp>/standin rw - vfat /dev/vdb3 rw\n",
        .tree_files = &.{"EFI/BOOT"},
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/BOOT/BOOTX64.EFI\n", result.out);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: warning: /EFI/BOOT/BOOTX64.EFI (Boot0000) is not on its partition, which is mounted at {s}/standin\n", .{result.tmp_path}),
        result.err,
    );
}

test "a directory in the file's place is missing from its partition" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/BOOT"),
        .protocol = .efi,
        .uevent = windows_uevent,
        .mountinfo = "40 28 254:3 / <tmp>/standin rw - vfat /dev/vdb3 rw\n",
        .tree_files = &.{"EFI/BOOT/BOOTX64.EFI"},
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/BOOT\n", result.out);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: warning: /EFI/BOOT (Boot0000) is not on its partition, which is mounted at {s}/standin\n", .{result.tmp_path}),
        result.err,
    );
}

test "a directory that cannot be read leaves the case unchecked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runScan(arena, .{
        .files = try windowsFiles(arena, "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI"),
        .protocol = .efi,
        .uevent = windows_uevent,
        .mountinfo = "40 28 254:3 / <tmp>/absent rw - vfat /dev/vdb3 rw\n",
    });
    try testing.expectEqual(Exit.ok, result.exit);
    try testing.expectEqualStrings(windows_efi_entry ++ "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI\n", result.out);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "limen: warning: the case of /EFI/MICROSOFT/BOOT/BOOTMGFW.EFI (Boot0000) was not checked, could not read {s}/absent: no such file or directory. Limine matches long names by case: check the path by hand\n", .{result.tmp_path}),
        result.err,
    );
}

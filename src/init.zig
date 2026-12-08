const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const limine_conf = @import("limine_conf.zig");

pub const Change = struct { new_text: []const u8, added_macro: bool, added_block: bool, added_snapshots: bool };
pub const Prepared = union(enum) {
    ready,
    change: Change,
    needs_cmdline,
    problem: limine_conf.Problem,
};

pub fn prepare(arena: Allocator, text: []const u8, macro_name: []const u8, cmdline: ?[]const u8, add_snapshots: bool) Allocator.Error!Prepared {
    switch (limine_conf.parse(text, macro_name)) {
        .ok => return .ready,
        .problem => |problem| switch (problem) {
            .missing_macro => {
                const value = cmdline orelse return .needs_cmdline;
                const at = kernelsBeginStart(text).?;
                const macro_line = try setupLines(arena, macro_name, value, false, false);
                return .{ .change = .{
                    .new_text = try std.mem.concat(arena, u8, &.{ text[0..at], macro_line, text[at..] }),
                    .added_macro = true,
                    .added_block = false,
                    .added_snapshots = false,
                } };
            },
            .no_kernels_block => {
                const has_macro = limine_conf.countMacroLines(text, macro_name) > 0;
                const value: ?[]const u8 = if (has_macro) null else cmdline orelse return .needs_cmdline;
                // An existing snapshots pair is the user's; adding a second one would duplicate it.
                const with_snapshots = add_snapshots and !hasSnapshotsPair(text);
                return .{ .change = .{
                    .new_text = try insertBlock(arena, text, try setupLines(arena, macro_name, value, true, with_snapshots)),
                    .added_macro = value != null,
                    .added_block = true,
                    .added_snapshots = with_snapshots,
                } };
            },
            else => return .{ .problem = problem },
        },
    }
}

fn kernelsBeginStart(text: []const u8) ?usize {
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        if (limine_conf.isMarkerLine(line, limine_conf.kernels_begin)) return line.start;
    }
    return null;
}

fn hasSnapshotsPair(text: []const u8) bool {
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        if (limine_conf.isMarkerLine(line, limine_conf.snapshots_begin)) return true;
    }
    return false;
}

fn firstNonBlank(line: limine_conf.Line) ?u8 {
    const trimmed = std.mem.trimStart(u8, line.content, " \t");
    return if (trimmed.len == 0) null else trimmed[0];
}

fn insertBlock(arena: Allocator, text: []const u8, setup: []const u8) Allocator.Error![]const u8 {
    var comment_run_start: ?usize = null;
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        const first = firstNonBlank(line);
        if (first == '/' or limine_conf.isMarkerLine(line, limine_conf.snapshots_begin)) {
            const at = comment_run_start orelse line.start;
            return std.mem.concat(arena, u8, &.{ text[0..at], setup, "\n", text[at..] });
        }
        if (first == '#') {
            comment_run_start = comment_run_start orelse line.start;
        } else {
            comment_run_start = null;
        }
    }
    const separator = if (text.len != 0 and text[text.len - 1] != '\n') "\n" else "";
    return std.mem.concat(arena, u8, &.{ text, separator, setup });
}

pub fn setupLines(arena: Allocator, macro_name: []const u8, macro_value: ?[]const u8, add_block: bool, add_snapshots: bool) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (macro_value) |value| w.print("${{{s}}}={s}\n", .{ macro_name, value }) catch return error.OutOfMemory;
    if (add_block) w.print("{s}\n{s}\n", .{ limine_conf.kernels_begin, limine_conf.kernels_end }) catch return error.OutOfMemory;
    if (add_snapshots) w.print("{s}\n{s}\n", .{ limine_conf.snapshots_begin, limine_conf.snapshots_end }) catch return error.OutOfMemory;
    return out.written();
}

pub fn globalOption(text: []const u8, key: []const u8) ?[]const u8 {
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        if (firstNonBlank(line) == '/') return null;
        const trimmed = std.mem.trimStart(u8, line.content, " \t");
        if (!std.ascii.startsWithIgnoreCase(trimmed, key)) continue;
        const rest = trimmed[key.len..];
        if (rest.len == 0 or rest[0] != ':') continue;
        return std.mem.trim(u8, rest[1..], " \t\r");
    }
    return null;
}

pub fn setsRememberLastEntry(text: []const u8) bool {
    const value = globalOption(text, "remember_last_entry") orelse return false;
    return std.ascii.eqlIgnoreCase(value, "yes");
}

pub fn kernelCmdline(arena: Allocator, proc_text_raw: []const u8) Allocator.Error!?[]const u8 {
    const proc_text = proc_text_raw[0 .. std.mem.findScalar(u8, proc_text_raw, '\n') orelse proc_text_raw.len];
    var out: std.Io.Writer.Allocating = .init(arena);
    var i: usize = 0;
    while (i < proc_text.len) {
        while (i < proc_text.len and isSeparator(proc_text[i])) i += 1;
        const start = i;
        var quoted = false;
        while (i < proc_text.len and (quoted or !isSeparator(proc_text[i]))) : (i += 1) {
            if (proc_text[i] == '"') quoted = !quoted;
        }
        const token = proc_text[start..i];
        if (token.len == 0) continue;
        if (std.mem.startsWith(u8, token, "BOOT_IMAGE=") or std.mem.startsWith(u8, token, "initrd=")) continue;
        if (out.written().len != 0) out.writer.writeByte(' ') catch return error.OutOfMemory;
        out.writer.writeAll(token) catch return error.OutOfMemory;
    }
    const joined = out.written();
    return if (joined.len == 0) null else joined;
}

fn isSeparator(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn expectChange(text: []const u8, cmdline: ?[]const u8, expected_text: []const u8, added_macro: bool, added_block: bool, added_snapshots: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const change = (try prepare(arena_state.allocator(), text, "CMDLINE", cmdline, added_snapshots)).change;
    try testing.expectEqualStrings(expected_text, change.new_text);
    try testing.expectEqual(added_macro, change.added_macro);
    try testing.expectEqual(added_block, change.added_block);
    try testing.expectEqual(added_snapshots, change.added_snapshots);
}

fn expectPrepared(tag: std.meta.Tag(Prepared), text: []const u8, cmdline: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(tag, std.meta.activeTag(try prepare(arena_state.allocator(), text, "CMDLINE", cmdline, true)));
}

test "adds the macro and the block before the first entry" {
    try expectChange("timeout: 3\n\n/Windows\n    protocol: efi\n", "root=UUID=x rw", "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n", true, true, false);
}

test "comments above the first entry stay with it" {
    try expectChange("timeout: 3\n\n# my windows\n/Windows\n", "v", "timeout: 3\n\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n\n# my windows\n/Windows\n", true, true, false);
}

test "an indented entry counts as an entry" {
    try expectChange("timeout: 3\n  /Windows\n", "v", "timeout: 3\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n\n  /Windows\n", true, true, false);
}

test "no entry and no final newline" {
    try expectChange("timeout: 3", "v", "timeout: 3\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n", true, true, false);
}

test "an existing macro is kept and needs no command line" {
    try expectChange("timeout: 3\n${CMDLINE}=root=x\n\n/Windows\n", null, "timeout: 3\n${CMDLINE}=root=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", false, true, false);
}

test "macro only goes above the block" {
    try expectChange("timeout: 3\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n", "v", "timeout: 3\n${CMDLINE}=v\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n", true, false, false);
}

test "the block goes above a snapshots block" {
    try expectChange("timeout: 3\n${CMDLINE}=x\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", null, "timeout: 3\n${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", false, true, false);
}

test "a fresh setup adds the snapshots pair below the kernels pair" {
    try expectChange("timeout: 3\n\n/Windows\n", "v", "timeout: 3\n\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Windows\n", true, true, true);
}

test "an existing snapshots pair is not duplicated" {
    try expectChange("${CMDLINE}=x\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", null, "${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", false, true, false);
}

test "a file with the kernels pair stays as it is" {
    try expectPrepared(.ready, "${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n", null);
    try expectChange("# BEGIN limen kernels\n# END limen kernels\n", "v", "${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n", true, false, false);
}

test "set up files are ready" {
    try expectPrepared(.ready, "${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n", null);
}

test "a missing macro without a command line" {
    try expectPrepared(.needs_cmdline, "timeout: 3\n/Windows\n", null);
}

test "half-set-up files are problems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualDeep(limine_conf.Problem{ .missing_line = limine_conf.kernels_begin }, (try prepare(arena, "${CMDLINE}=x\n# END limen kernels\n", "CMDLINE", "v", true)).problem);
    try testing.expectEqualDeep(limine_conf.Problem.duplicate_macro, (try prepare(arena, "${CMDLINE}=a\n${CMDLINE}=b\n/Windows\n", "CMDLINE", "v", true)).problem);
    try testing.expectEqualDeep(limine_conf.Problem{ .missing_line = limine_conf.snapshots_end }, (try prepare(arena, "${CMDLINE}=x\n# BEGIN limen snapshots\n/Windows\n", "CMDLINE", "v", true)).problem);
}

test "an empty macro is a problem with or without the block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualDeep(limine_conf.Problem.empty_macro, (try prepare(arena, "${CMDLINE}=\n# BEGIN limen kernels\n# END limen kernels\n", "CMDLINE", "v", true)).problem);
    try testing.expectEqualDeep(limine_conf.Problem.empty_macro, (try prepare(arena, "timeout: 3\n${CMDLINE}= \n/Windows\n", "CMDLINE", "v", true)).problem);
}

test "setupLines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n", try setupLines(arena, "CMDLINE", "v", true, false));
    try testing.expectEqualStrings("# BEGIN limen kernels\n# END limen kernels\n", try setupLines(arena, "CMDLINE", null, true, false));
    try testing.expectEqualStrings("${X}=v\n", try setupLines(arena, "X", "v", false, false));
}

test "globalOption" {
    try testing.expectEqualStrings("2", globalOption("timeout: 3\n  DEFAULT_ENTRY: 2 \n/Linux\n", "default_entry").?);
    try testing.expect(globalOption("timeout: 3\n/Linux\n    default_entry: 2\n", "default_entry") == null);
    try testing.expect(globalOption("timeout: 3\n", "default_entry") == null);
    try testing.expect(globalOption("default_entry_x: 1\n", "default_entry") == null);
}

test "setsRememberLastEntry" {
    try testing.expect(setsRememberLastEntry("remember_last_entry: YES\n/Linux\n"));
    try testing.expect(!setsRememberLastEntry("remember_last_entry: no\n/Linux\n"));
    try testing.expect(!setsRememberLastEntry("/Linux\n"));
}

test "kernelCmdline drops loader parameters and normalizes spaces" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("root=UUID=x rw quiet", (try kernelCmdline(arena_state.allocator(), "BOOT_IMAGE=/vmlinuz-6.18 root=UUID=x  rw\tinitrd=\\initramfs.img quiet\n")).?);
}

test "kernelCmdline keeps quoted values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("root=UUID=x foo=\"a  b\" rw", (try kernelCmdline(arena_state.allocator(), "root=UUID=x foo=\"a  b\" rw\n")).?);
}

test "kernelCmdline stops at the first newline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("root=x foo=\"a", (try kernelCmdline(arena_state.allocator(), "root=x foo=\"a\nb\" rw\n")).?);
}

test "kernelCmdline with nothing left" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try kernelCmdline(arena, "\n"));
    try testing.expectEqual(null, try kernelCmdline(arena, "BOOT_IMAGE=/x\n"));
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const cli = @import("cli.zig");
const limine_conf = @import("limine_conf.zig");
const fuzz_support = @import("fuzz_support.zig");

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
                const macro_line = try setupLines(arena, macro_name, value, false, false);
                return .{ .change = .{
                    .new_text = try splice(arena, text, kernelsBeginStart(text).?, &.{macro_line}),
                    .added_macro = true,
                    .added_block = false,
                    .added_snapshots = false,
                } };
            },
            .no_kernels_block => {
                const has_macro = limine_conf.hasMacroOutsideBlocks(text, macro_name);
                const value: ?[]const u8 = if (has_macro) null else cmdline orelse return .needs_cmdline;
                // An existing snapshots pair is the user's; adding a second one would duplicate it.
                const with_snapshots = add_snapshots and !hasSnapshotsPair(text);
                var parts: std.ArrayList([]const u8) = .empty;
                if (value != null) try parts.append(arena, try setupLines(arena, macro_name, value, false, false));
                try parts.append(arena, try setupLines(arena, macro_name, null, true, false));
                if (with_snapshots) try parts.append(arena, try setupLines(arena, macro_name, null, false, true));
                return .{ .change = .{
                    .new_text = try splice(arena, text, blockInsertionPoint(text), parts.items),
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

fn blockInsertionPoint(text: []const u8) usize {
    var comment_run_start: ?usize = null;
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        const first = firstNonBlank(line);
        if (first == '/' or limine_conf.isMarkerLine(line, limine_conf.snapshots_begin)) return comment_run_start orelse line.start;
        if (first == '#') {
            comment_run_start = comment_run_start orelse line.start;
        } else {
            comment_run_start = null;
        }
    }
    return text.len;
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r").len == 0;
}

fn endsWithBlankLine(text: []const u8) bool {
    var last: ?limine_conf.Line = null;
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| last = line;
    return if (last) |line| isBlank(line.content) else false;
}

fn splice(arena: Allocator, text: []const u8, at: usize, parts: []const []const u8) Allocator.Error![]const u8 {
    const before = text[0..at];
    const after = text[at..];
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll(before) catch return error.OutOfMemory;
    if (before.len != 0 and before[before.len - 1] != '\n') w.writeByte('\n') catch return error.OutOfMemory;
    if (before.len != 0 and !endsWithBlankLine(before)) w.writeByte('\n') catch return error.OutOfMemory;
    for (parts, 0..) |part, i| {
        if (i != 0) w.writeByte('\n') catch return error.OutOfMemory;
        w.writeAll(part) catch return error.OutOfMemory;
    }
    if (after.len != 0) w.writeByte('\n') catch return error.OutOfMemory;
    w.writeAll(after) catch return error.OutOfMemory;
    return out.written();
}

pub fn setupLines(arena: Allocator, macro_name: []const u8, macro_value: ?[]const u8, add_block: bool, add_snapshots: bool) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (macro_value) |value| w.print("${{{s}}}={s}\n", .{ macro_name, value }) catch return error.OutOfMemory;
    if (add_block) w.print("{s}\n{s}\n", .{ limine_conf.kernels_begin, limine_conf.kernels_end }) catch return error.OutOfMemory;
    if (add_snapshots) w.print("{s}\n{s}\n", .{ limine_conf.snapshots_begin, limine_conf.snapshots_end }) catch return error.OutOfMemory;
    return out.written();
}

pub fn kernelCmdline(arena: Allocator, proc_text_raw: []const u8) Allocator.Error!?[]const u8 {
    const proc_text = proc_text_raw[0 .. std.mem.findAny(u8, proc_text_raw, "\r\n") orelse proc_text_raw.len];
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
    try expectChange("timeout: 3\n\n/Windows\n    protocol: efi\n", "root=UUID=x rw", "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n", true, true, false);
}

test "comments above the first entry stay with it" {
    try expectChange("timeout: 3\n\n# my windows\n/Windows\n", "v", "timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n# my windows\n/Windows\n", true, true, false);
}

test "an indented entry counts as an entry" {
    try expectChange("timeout: 3\n  /Windows\n", "v", "timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n  /Windows\n", true, true, false);
}

test "no entry and no final newline" {
    try expectChange("timeout: 3", "v", "timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n", true, true, false);
}

test "init adds the macro when the only one is inside the snapshots block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "/Windows\n\n# BEGIN limen snapshots\n${CMDLINE}=old\n# END limen snapshots\n";
    const change = (try prepare(arena, text, "CMDLINE", "root=UUID=x rw", false)).change;
    try testing.expect(change.added_macro);
    try testing.expectEqualStrings("root=UUID=x rw", limine_conf.parse(change.new_text, "CMDLINE").ok.macro_value);
}

test "an existing macro is kept and needs no command line" {
    try expectChange("timeout: 3\n${CMDLINE}=root=x\n\n/Windows\n", null, "timeout: 3\n${CMDLINE}=root=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", false, true, false);
}

test "macro only goes above the block" {
    try expectChange("timeout: 3\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n", "v", "timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n", true, false, false);
}

test "the block goes above a snapshots block" {
    try expectChange("timeout: 3\n${CMDLINE}=x\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", null, "timeout: 3\n${CMDLINE}=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", false, true, false);
}

test "a fresh setup adds the snapshots pair below the kernels pair" {
    try expectChange("timeout: 3\n\n/Windows\n", "v", "timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Windows\n", true, true, true);
}

test "an existing snapshots pair is not duplicated" {
    try expectChange("${CMDLINE}=x\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", null, "${CMDLINE}=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", false, true, false);
}

test "a file with the kernels pair stays as it is" {
    try expectPrepared(.ready, "${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n", null);
    try expectChange("# BEGIN limen kernels\n# END limen kernels\n", "v", "${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n", true, false, false);
}

test "a blank line already before the additions is not doubled" {
    try expectChange("timeout: 3\n \n/Windows\n", "v", "timeout: 3\n \n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", true, true, false);
    try expectChange("timeout: 3\r\n\r\n/Windows\r\n", "v", "timeout: 3\r\n\r\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\r\n", true, true, false);
}

test "no blank line at the start of the file" {
    try expectChange("/Windows\n", "v", "${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", true, true, false);
    try expectChange("", "v", "${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n", true, true, false);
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

test "kernelCmdline stops at the first carriage return" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("root=x rw", (try kernelCmdline(arena, "root=x rw\r\n")).?);
    try testing.expectEqualStrings("root=x", (try kernelCmdline(arena, "root=x\rquiet\n")).?);
    try testing.expectEqual(null, try kernelCmdline(arena, "BOOT_IMAGE=/x\r\n"));
}

test "kernelCmdline with nothing left" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try kernelCmdline(arena, "\n"));
    try testing.expectEqual(null, try kernelCmdline(arena, "BOOT_IMAGE=/x\n"));
}

test "fuzz: the running command line becomes one line without loader parameters, and init adds its lines with blank lines around them and keeps the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzPrepare, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn countBlankPairs(text: []const u8) usize {
    var count: usize = 0;
    var previous_blank = false;
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        const blank = isBlank(line.content);
        if (blank and previous_blank) count += 1;
        previous_blank = blank;
    }
    return count;
}

fn fuzzPrepare(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        limine_conf.kernels_begin,
        limine_conf.kernels_end,
        limine_conf.snapshots_begin,
        limine_conf.snapshots_end,
        "${CMDLINE}=root=x",
        "timeout: 3",
        "/Windows",
        "  /Indented",
        "    protocol: efi",
        "# comment",
        "",
        " ",
        "\r",
    });
    const words = [_][]const u8{
        "BOOT_IMAGE=/vmlinuz-linux", "initrd=\\initramfs-linux.img", "BOOT_IMAGE",         "initrd", "root=UUID=x", "rw", "quiet",
        "foo=\"a  b\"",              "\"BOOT_IMAGE=x\"",             "rootflags=subvol=@", "-x",     "${CMDLINE}",  "#",
    };
    const separators = [_][]const u8{ " ", "  ", "\t", " \t", "\r", "\n", "\r\n" };
    const endings = [_][]const u8{ "\n", "\r\n", "", " \n" };
    var proc_buf: [512]u8 = undefined;
    var proc_len: usize = 0;
    var expected_buf: [512]u8 = undefined;
    var expected_len: usize = 0;
    const built = smith.value(bool);
    if (built) {
        var cut = false;
        for (0..smith.valueRangeAtMost(u8, 0, 8)) |i| {
            var random_word: [16]u8 = undefined;
            const word = if (smith.value(bool)) words[smith.index(words.len)] else blk: {
                const len = smith.valueRangeAtMost(u8, 1, random_word.len);
                smith.bytes(random_word[0..len]);
                for (random_word[0..len]) |*c| {
                    if (std.mem.findScalar(u8, " \t\"\r\n", c.*) != null) c.* = 'x';
                }
                break :blk random_word[0..len];
            };
            if (i != 0) {
                const separator = separators[smith.index(separators.len)];
                @memcpy(proc_buf[proc_len..][0..separator.len], separator);
                proc_len += separator.len;
                if (std.mem.findAny(u8, separator, "\r\n") != null) cut = true;
            }
            @memcpy(proc_buf[proc_len..][0..word.len], word);
            proc_len += word.len;
            const loader_parameter = std.mem.startsWith(u8, word, "BOOT_IMAGE=") or std.mem.startsWith(u8, word, "initrd=");
            if (!cut and !loader_parameter) {
                if (expected_len != 0) {
                    expected_buf[expected_len] = ' ';
                    expected_len += 1;
                }
                @memcpy(expected_buf[expected_len..][0..word.len], word);
                expected_len += word.len;
            }
        }
        const ending = endings[smith.index(endings.len)];
        @memcpy(proc_buf[proc_len..][0..ending.len], ending);
        proc_len += ending.len;
    } else {
        proc_len = smith.slice(&proc_buf);
    }
    const proc_text = proc_buf[0..proc_len];
    const expected_cmdline = expected_buf[0..expected_len];

    const cmdline = try kernelCmdline(arena, proc_text);
    if (built) {
        if (expected_cmdline.len == 0) try testing.expectEqual(null, cmdline) else try testing.expectEqualStrings(expected_cmdline, cmdline.?);
    }
    if (cmdline) |value| {
        const option = try std.mem.concat(arena, u8, &.{ "--cmdline=", value });
        const parsed = try cli.parse(arena, &.{ "init", option });
        try testing.expect(parsed == .run);
        try testing.expectEqualStrings(value, parsed.run.options.cmdline.?);
    }
    const add_snapshots = smith.value(bool);

    const change = switch (try prepare(arena, text, "CMDLINE", cmdline, add_snapshots)) {
        .change => |change| change,
        else => return,
    };
    const new_text = change.new_text;

    // The final newline that init adds before an addition at the end of the file belongs to the old text.
    const with_final_newline = try std.mem.concat(arena, u8, &.{ text, "\n" });
    const old_text, const split = if (findSplit(new_text, text)) |at|
        .{ text, at }
    else
        .{ with_final_newline, findSplit(new_text, with_final_newline).? };
    if (old_text.ptr == with_final_newline.ptr) try testing.expectEqual(with_final_newline.len, split);
    const run = new_text[split .. new_text.len - (old_text.len - split)];

    var expected: std.ArrayList(u8) = .empty;
    var part_count: usize = 0;
    if (change.added_macro) {
        try expected.appendSlice(arena, try setupLines(arena, "CMDLINE", cmdline.?, false, false));
        part_count += 1;
    }
    if (change.added_block) {
        try expected.appendSlice(arena, try setupLines(arena, "CMDLINE", null, true, false));
        part_count += 1;
    }
    if (change.added_snapshots) {
        try expected.appendSlice(arena, try setupLines(arena, "CMDLINE", null, false, true));
        part_count += 1;
    }

    // Every line of the run is empty or one of the added lines, and the added lines come in order.
    var added: std.ArrayList(u8) = .empty;
    var run_lines: limine_conf.LineIterator = .{ .text = run };
    while (run_lines.next()) |line| {
        try testing.expect(line.end - line.start == line.content.len + 1);
        if (line.content.len != 0) {
            try added.appendSlice(arena, line.content);
            try added.append(arena, '\n');
        }
    }
    try testing.expectEqualStrings(expected.items, added.items);

    var first_run_line: limine_conf.LineIterator = .{ .text = run };
    try testing.expectEqual(split != 0 and !endsWithBlankLine(new_text[0..split]), isBlank(first_run_line.next().?.content));
    try testing.expectEqual(split != old_text.len, endsWithBlankLine(run));

    try testing.expectEqual(countBlankPairs(text), countBlankPairs(new_text));

    var new_lines: std.ArrayList([]const u8) = .empty;
    var new_iter: limine_conf.LineIterator = .{ .text = new_text };
    while (new_iter.next()) |line| try new_lines.append(arena, line.content);
    var at = std.mem.count(u8, new_text[0..split], "\n");
    for (0..part_count) |_| {
        while (isBlank(new_lines.items[at])) at += 1;
        const first = at;
        // A pair is two lines and the macro is one.
        at += if (std.mem.startsWith(u8, new_lines.items[first], "#")) 2 else 1;
        if (first != 0) try testing.expect(isBlank(new_lines.items[first - 1]));
        if (at < new_lines.items.len) try testing.expect(isBlank(new_lines.items[at]));
    }

    try testing.expectEqual(.ready, std.meta.activeTag(try prepare(arena, new_text, "CMDLINE", cmdline, add_snapshots)));
}

fn findSplit(new_text: []const u8, old_text: []const u8) ?usize {
    if (new_text.len < old_text.len) return null;
    var at = old_text.len + 1;
    while (at > 0) {
        at -= 1;
        if (at != 0 and old_text[at - 1] != '\n') continue;
        if (std.mem.startsWith(u8, new_text, old_text[0..at]) and std.mem.endsWith(u8, new_text, old_text[at..])) return at;
    }
    return null;
}

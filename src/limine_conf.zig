const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");

pub const kernels_begin = "# BEGIN limen kernels";
pub const kernels_end = "# END limen kernels";
pub const snapshots_begin = "# BEGIN limen snapshots";
pub const snapshots_end = "# END limen snapshots";

const line_trailer = " \t\r";

pub const Span = struct { start: usize, end: usize };
pub const Parsed = struct { kernels: Span, snapshots: ?Span, macro_value: []const u8 };
pub const Problem = union(enum) {
    missing_line: []const u8,
    duplicate_line: []const u8,
    end_before_begin: []const u8,
    blocks_overlap,
    no_kernels_block,
    missing_macro,
    empty_macro,
    duplicate_macro,
};
pub const ParseResult = union(enum) { ok: Parsed, problem: Problem };

const Marker = struct {
    text: []const u8,
    count: usize = 0,
    start: usize = 0,
    end: usize = 0,
};

pub const Line = struct { start: usize, end: usize, content: []const u8 };

pub const LineIterator = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn next(self: *LineIterator) ?Line {
        if (self.pos >= self.text.len) return null;
        const start = self.pos;
        const newline = std.mem.findScalarPos(u8, self.text, start, '\n');
        const end = if (newline) |i| i + 1 else self.text.len;
        self.pos = end;
        return .{ .start = start, .end = end, .content = self.text[start .. newline orelse end] };
    }
};

pub fn isMarkerLine(line: Line, marker: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, line.content, line_trailer), marker);
}

fn macroValue(line: Line, macro_name: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line.content, " \t");
    inline for (.{ "${", macro_name, "}=" }) |part| {
        if (!std.mem.startsWith(u8, rest, part)) return null;
        rest = rest[part.len..];
    }
    return std.mem.trimEnd(u8, rest, line_trailer);
}

fn firstMarkerProblem(begin: Marker, end: Marker) ?Problem {
    for ([_]Marker{ begin, end }) |marker| {
        if (marker.count > 1) return .{ .duplicate_line = marker.text };
    }
    for ([_]Marker{ begin, end }) |marker| {
        if (marker.count == 0) return .{ .missing_line = marker.text };
    }
    if (end.start < begin.start) return .{ .end_before_begin = end.text };
    return null;
}

fn spanOf(begin: Marker, end: Marker) Span {
    return .{ .start = begin.start, .end = end.end };
}

pub const Blocks = struct { kernels: ?Span, snapshots: ?Span };
pub const BlocksResult = union(enum) { ok: Blocks, problem: Problem };

/// The marker rules alone: each pair optional, each pair well formed, the two apart.
pub fn findBlocks(text: []const u8) BlocksResult {
    var k_begin: Marker = .{ .text = kernels_begin };
    var k_end: Marker = .{ .text = kernels_end };
    var s_begin: Marker = .{ .text = snapshots_begin };
    var s_end: Marker = .{ .text = snapshots_end };

    var lines: LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        for ([_]*Marker{ &k_begin, &k_end, &s_begin, &s_end }) |marker| {
            if (!isMarkerLine(line, marker.text)) continue;
            if (marker.count == 0) {
                marker.start = line.start;
                marker.end = line.end;
            }
            marker.count += 1;
        }
    }

    const has_kernels = k_begin.count != 0 or k_end.count != 0;
    if (has_kernels) {
        if (firstMarkerProblem(k_begin, k_end)) |problem| return .{ .problem = problem };
    }
    const kernels: ?Span = if (has_kernels) spanOf(k_begin, k_end) else null;

    var snapshots: ?Span = null;
    if (s_begin.count != 0 or s_end.count != 0) {
        if (firstMarkerProblem(s_begin, s_end)) |problem| return .{ .problem = problem };
        snapshots = spanOf(s_begin, s_end);
        if (kernels) |k| {
            if (k.start < snapshots.?.end and snapshots.?.start < k.end) return .{ .problem = .blocks_overlap };
        }
    }
    return .{ .ok = .{ .kernels = kernels, .snapshots = snapshots } };
}

pub fn parse(text: []const u8, macro_name: []const u8) ParseResult {
    const blocks = switch (findBlocks(text)) {
        .ok => |b| b,
        .problem => |problem| return .{ .problem = problem },
    };
    const kernels = blocks.kernels;
    const snapshots = blocks.snapshots;

    var found: ?[]const u8 = null;
    var lines: LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        if (kernels != null and insideBlock(line.start, kernels.?)) continue;
        if (snapshots != null and insideBlock(line.start, snapshots.?)) continue;
        const value = macroValue(line, macro_name) orelse continue;
        if (found != null) return .{ .problem = .duplicate_macro };
        if (value.len == 0) return .{ .problem = .empty_macro };
        found = value;
    }
    return .{ .ok = .{
        .kernels = kernels orelse return .{ .problem = .no_kernels_block },
        .snapshots = snapshots,
        .macro_value = found orelse return .{ .problem = .missing_macro },
    } };
}

/// Lines inside limen's blocks are ignored, as in `parse`. Without a usable block layout every line counts.
pub fn hasMacroOutsideBlocks(text: []const u8, macro_name: []const u8) bool {
    const blocks: Blocks = switch (findBlocks(text)) {
        .ok => |b| b,
        .problem => .{ .kernels = null, .snapshots = null },
    };
    var lines: LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        if (blocks.kernels) |span| {
            if (insideBlock(line.start, span)) continue;
        }
        if (blocks.snapshots) |span| {
            if (insideBlock(line.start, span)) continue;
        }
        if (macroValue(line, macro_name) != null) return true;
    }
    return false;
}

pub fn insideBlock(offset: usize, span: Span) bool {
    return offset >= span.start and offset < span.end;
}

pub fn describe(w: *std.Io.Writer, problem: Problem, macro_name: []const u8, conf_display: []const u8) std.Io.Writer.Error!void {
    switch (problem) {
        .missing_line => |marker| try w.print("the '{s}' line is missing from {s}", .{ marker, conf_display }),
        .duplicate_line => |marker| try w.print("the '{s}' line appears more than once in {s}", .{ marker, conf_display }),
        .end_before_begin => |marker| try w.print("the '{s}' line comes before its BEGIN line in {s}", .{ marker, conf_display }),
        .blocks_overlap => try w.print("the limen kernels and limen snapshots blocks overlap in {s}", .{conf_display}),
        .no_kernels_block => try w.print("{s} has no limen kernels block", .{conf_display}),
        .missing_macro => try w.print(
            "the ${{{s}}}= line is missing from {s}; limine expands an undefined macro to nothing, so the entries would boot without root=",
            .{ macro_name, conf_display },
        ),
        .empty_macro => try w.print(
            "the ${{{s}}}= line in {s} is empty; limine expands it to nothing, so the entries would boot without root=",
            .{ macro_name, conf_display },
        ),
        .duplicate_macro => try w.print("the ${{{s}}}= line appears more than once in {s}", .{ macro_name, conf_display }),
    }
}

fn replaceBlock(gpa: Allocator, text: []const u8, span: Span, begin: []const u8, end: []const u8, entries: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(text[0..span.start]) catch return error.OutOfMemory;
    w.print("{s}\n{s}{s}\n", .{ begin, entries, end }) catch return error.OutOfMemory;
    w.writeAll(text[span.end..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn replaceKernelsBlock(gpa: Allocator, text: []const u8, parsed: Parsed, entries: []const u8) Allocator.Error![]u8 {
    return replaceBlock(gpa, text, parsed.kernels, kernels_begin, kernels_end, entries);
}

/// `parsed` must have a snapshots block.
pub fn replaceSnapshotsBlock(gpa: Allocator, text: []const u8, parsed: Parsed, entries: []const u8) Allocator.Error![]u8 {
    return replaceBlock(gpa, text, parsed.snapshots.?, snapshots_begin, snapshots_end, entries);
}

pub fn sanitizeLine(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const cleaned = try arena.dupe(u8, s);
    for (cleaned) |*c| {
        if (std.ascii.isControl(c.*)) c.* = ' ';
    }
    return std.mem.trim(u8, cleaned, " ");
}

const base =
    "timeout: 3\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\nold\n# END limen kernels\n/Windows\n";

fn expectProblem(expected: Problem, text: []const u8) !void {
    try testing.expectEqualDeep(expected, parse(text, "CMDLINE").problem);
}

fn expectDescribed(expected: []const u8, problem: Problem, conf_display: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try describe(&out.writer, problem, "CMDLINE", conf_display);
    try testing.expectEqualStrings(expected, out.written());
}

test "parse finds the kernels block and the macro" {
    const p = parse(base, "CMDLINE").ok;
    try testing.expectEqualStrings("# BEGIN limen kernels\nold\n# END limen kernels\n", base[p.kernels.start..p.kernels.end]);
    try testing.expect(p.snapshots == null);
    try testing.expectEqualStrings("root=UUID=x rw", p.macro_value);
}

test "replace keeps everything outside the block byte for byte" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try replaceKernelsBlock(arena, base, parse(base, "CMDLINE").ok, "/Linux\n");
    try testing.expectEqualStrings(
        "timeout: 3\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n/Windows\n",
        out,
    );
}

test "CRLF, trailing whitespace and no final newline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "a\r\n${CMDLINE}=x\r\n# BEGIN limen kernels \r\nold\r\n# END limen kernels\t";
    const p = parse(text, "CMDLINE").ok;
    try testing.expectEqualStrings("x", p.macro_value);
    try testing.expectEqualStrings(
        "a\r\n${CMDLINE}=x\r\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n",
        try replaceKernelsBlock(arena, text, p, "/Linux\n"),
    );
}

test "the snapshots block is found and left alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = base ++ "# BEGIN limen snapshots\nkeep me\n# END limen snapshots\n";
    const p = parse(text, "CMDLINE").ok;
    try testing.expect(p.snapshots != null);
    try testing.expect(std.mem.endsWith(u8, try replaceKernelsBlock(arena, text, p, "/Linux\n"), "# BEGIN limen snapshots\nkeep me\n# END limen snapshots\n"));
}

test "the snapshots block is replaced and the rest kept byte for byte" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = base ++ "# BEGIN limen snapshots \r\nold\n# END limen snapshots\t\n/Other\n";
    const p = parse(text, "CMDLINE").ok;
    try testing.expectEqualStrings(
        base ++ "# BEGIN limen snapshots\n/Linux snapshots\n# END limen snapshots\n/Other\n",
        try replaceSnapshotsBlock(arena, text, p, "/Linux snapshots\n"),
    );
    try testing.expectEqualStrings(
        base ++ "# BEGIN limen snapshots\n# END limen snapshots\n/Other\n",
        try replaceSnapshotsBlock(arena, text, p, ""),
    );
}

fn expectKernelsRewrite(expected: []const u8, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try replaceKernelsBlock(arena, text, parse(text, "CMDLINE").ok, "/Example Linux\n");
    try testing.expectEqualStrings(expected, out);
}

test "a CRLF limine.conf keeps its CRLF lines outside the block" {
    try expectKernelsRewrite(
        "timeout: 3\r\n${CMDLINE}=root=x\r\n# BEGIN limen kernels\n/Example Linux\n# END limen kernels\n//tail\r\n",
        "timeout: 3\r\n${CMDLINE}=root=x\r\n# BEGIN limen kernels\r\n# END limen kernels\r\n//tail\r\n",
    );
}

test "an END line at the end of the file gets its newline" {
    try expectKernelsRewrite(
        "${CMDLINE}=root=x\n# BEGIN limen kernels\n/Example Linux\n# END limen kernels\n",
        "${CMDLINE}=root=x\n# BEGIN limen kernels\n# END limen kernels",
    );
}

test "marker lines with trailing spaces are found and rewritten" {
    try expectKernelsRewrite(
        "${CMDLINE}=root=x\n# BEGIN limen kernels\n/Example Linux\n# END limen kernels\n",
        "${CMDLINE}=root=x\n# BEGIN limen kernels  \nold\n# END limen kernels\t\n",
    );
}

test "problems" {
    const m = "${CMDLINE}=x\n";
    try expectProblem(.{ .missing_line = kernels_end }, m ++ "# BEGIN limen kernels\n");
    try expectProblem(.{ .missing_line = kernels_begin }, m ++ "  # BEGIN limen kernels\n# BEGIN limen kernels!\n# END limen kernels\n");
    try expectProblem(.{ .duplicate_line = kernels_begin }, m ++ "# BEGIN limen kernels\n# BEGIN limen kernels\n# END limen kernels\n");
    try expectProblem(.{ .end_before_begin = kernels_end }, m ++ "# END limen kernels\n# BEGIN limen kernels\n");
    try expectProblem(.blocks_overlap, m ++ "# BEGIN limen kernels\n# BEGIN limen snapshots\n# END limen kernels\n# END limen snapshots\n");
    try expectProblem(.{ .missing_line = snapshots_end }, m ++ "# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n");
    try expectProblem(.no_kernels_block, "timeout: 3\n${CMDLINE}=x\n/Windows\n");
    try expectProblem(.{ .missing_line = snapshots_end }, "timeout: 3\n# BEGIN limen snapshots\n/Windows\n");
    try expectProblem(.{ .missing_line = snapshots_begin }, "timeout: 3\n# END limen snapshots\n/Windows\n");
    try expectProblem(.duplicate_macro, m ++ m ++ "/Windows\n");
    try expectProblem(.no_kernels_block, "timeout: 3\n/Windows\n");
    try expectProblem(.missing_macro, "# BEGIN limen kernels\n${CMDLINE}=x\n# END limen kernels\n");
    try expectProblem(.duplicate_macro, m ++ m ++ "# BEGIN limen kernels\n# END limen kernels\n");
}

test "findBlocks needs neither the kernels block nor the macro" {
    const text = "# BEGIN limen snapshots\n/x\n# END limen snapshots\n";
    const blocks = findBlocks(text).ok;
    try testing.expect(blocks.kernels == null);
    try testing.expectEqualStrings(text, text[blocks.snapshots.?.start..blocks.snapshots.?.end]);
    try testing.expectEqualDeep(
        BlocksResult{ .problem = .{ .duplicate_line = kernels_begin } },
        findBlocks("# BEGIN limen kernels\n# BEGIN limen kernels\n# END limen kernels\n"),
    );
}

test "an empty macro value is a problem" {
    try expectProblem(.empty_macro, "${CMDLINE}=\n# BEGIN limen kernels\n# END limen kernels\n");
    try expectProblem(.empty_macro, "${CMDLINE}=  \t\n# BEGIN limen kernels\n# END limen kernels\n");
    try expectProblem(.empty_macro, "${CMDLINE}=\r\n# BEGIN limen kernels\n# END limen kernels\n");
    try expectProblem(.empty_macro, "${CMDLINE}=");
    try expectProblem(.empty_macro, "timeout: 3\n${CMDLINE}=\n/Windows\n");
    const spaced = parse("${CMDLINE}=  root=x  \n# BEGIN limen kernels\n# END limen kernels\n", "CMDLINE").ok;
    try testing.expectEqualStrings("  root=x", spaced.macro_value);
}

test "describe" {
    const path = "/boot/EFI/limine/limine.conf";
    try expectDescribed("the '# END limen kernels' line is missing from /boot/EFI/limine/limine.conf", .{ .missing_line = kernels_end }, path);
    try expectDescribed("the '# BEGIN limen kernels' line appears more than once in /boot/EFI/limine/limine.conf", .{ .duplicate_line = kernels_begin }, path);
    try expectDescribed("the '# END limen kernels' line comes before its BEGIN line in /boot/EFI/limine/limine.conf", .{ .end_before_begin = kernels_end }, path);
    try expectDescribed("the limen kernels and limen snapshots blocks overlap in /boot/EFI/limine/limine.conf", .blocks_overlap, path);
    try expectDescribed("the ${CMDLINE}= line is missing from /boot/EFI/limine/limine.conf; limine expands an undefined macro to nothing, so the entries would boot without root=", .missing_macro, path);
    try expectDescribed("/boot/EFI/limine/limine.conf has no limen kernels block", .no_kernels_block, path);
    try expectDescribed("the ${CMDLINE}= line in /boot/EFI/limine/limine.conf is empty; limine expands it to nothing, so the entries would boot without root=", .empty_macro, path);
    try expectDescribed("the ${CMDLINE}= line appears more than once in /boot/EFI/limine/limine.conf", .duplicate_macro, path);
}

test "a macro inside a limen block does not count" {
    const k = "# BEGIN limen kernels\n${CMDLINE}=a\n# END limen kernels\n";
    const sn = "# BEGIN limen snapshots\n${CMDLINE}=a\n# END limen snapshots\n";
    try testing.expect(!hasMacroOutsideBlocks(sn, "CMDLINE"));
    try testing.expect(!hasMacroOutsideBlocks(k, "CMDLINE"));
    try testing.expect(hasMacroOutsideBlocks("${CMDLINE}=b\n" ++ sn, "CMDLINE"));
    try testing.expect(hasMacroOutsideBlocks("${CMDLINE}=b\n", "CMDLINE"));
    try testing.expect(hasMacroOutsideBlocks("# BEGIN limen kernels\n${CMDLINE}=a\n", "CMDLINE"));
    try testing.expect(!hasMacroOutsideBlocks("cmdline: ${CMDLINE}\n", "CMDLINE"));
}

test "sanitizeLine" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("My Linux", try sanitizeLine(arena_state.allocator(), " My\tLinux\x07\n"));
}

const Block = enum { kernels, snapshots };

fn spanIn(parsed: Parsed, block: Block) Span {
    return switch (block) {
        .kernels => parsed.kernels,
        .snapshots => parsed.snapshots.?,
    };
}

fn parseOk(text: []const u8, macro: []const u8) !Parsed {
    return switch (parse(text, macro)) {
        .ok => |p| p,
        .problem => error.TestUnexpectedResult,
    };
}

fn expectReplaced(arena: Allocator, macro: []const u8, text: []const u8, parsed: Parsed, block: Block, entries: []const u8) ![]const u8 {
    const span = spanIn(parsed, block);
    const other: Block = if (block == .kernels) .snapshots else .kernels;
    const begin = if (block == .kernels) kernels_begin else snapshots_begin;
    const end = if (block == .kernels) kernels_end else snapshots_end;

    const out = switch (block) {
        .kernels => try replaceKernelsBlock(arena, text, parsed, entries),
        .snapshots => try replaceSnapshotsBlock(arena, text, parsed, entries),
    };
    const block_text = try std.fmt.allocPrint(arena, "{s}\n{s}{s}\n", .{ begin, entries, end });
    try testing.expectEqualStrings(text[0..span.start], out[0..span.start]);
    try testing.expectEqualStrings(text[span.end..], out[span.start + block_text.len ..]);

    const again = try parseOk(out, macro);
    try testing.expectEqualStrings(parsed.macro_value, again.macro_value);
    const new_span = spanIn(again, block);
    try testing.expectEqual(span.start, new_span.start);
    try testing.expectEqualStrings(block_text, out[new_span.start..new_span.end]);

    if (block == .kernels and parsed.snapshots != null or block == .snapshots) {
        const old = spanIn(parsed, other);
        const new = spanIn(again, other);
        try testing.expectEqualStrings(text[old.start..old.end], out[new.start..new.end]);
    }

    const twice = switch (block) {
        .kernels => try replaceKernelsBlock(arena, out, again, entries),
        .snapshots => try replaceSnapshotsBlock(arena, out, again, entries),
    };
    try testing.expectEqualStrings(out, twice);
    return out;
}

fn expectSpanOnLines(text: []const u8, span: Span) !void {
    try testing.expect(span.start <= span.end and span.end <= text.len);
    try testing.expect(span.start == 0 or text[span.start - 1] == '\n');
    try testing.expect(span.end == text.len or text[span.end - 1] == '\n');
}

fn hasMarkerLine(entries: []const u8) bool {
    var it: LineIterator = .{ .text = entries };
    while (it.next()) |line| {
        for ([_][]const u8{ kernels_begin, kernels_end, snapshots_begin, snapshots_end }) |marker| {
            if (isMarkerLine(line, marker)) return true;
        }
    }
    return false;
}

test "fuzz: rewriting a block leaves the rest of limine.conf alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzReplaceBlock, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzReplaceBlock(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const macros = [_][]const u8{ "CMDLINE", "C", "KERNEL_CMDLINE" };
    const macro = macros[smith.index(macros.len)];

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        kernels_begin,
        kernels_end,
        snapshots_begin,
        snapshots_end,
        "# begin limen kernels",
        " # BEGIN limen kernels",
        "${CMDLINE}=root=UUID=x rw",
        "${CMDLINE}=",
        "  ${C}=quiet",
        "${KERNEL_CMDLINE}=ro",
        "${OTHER}=x",
        "timeout: 3",
        "/Example Linux",
        "    protocol: linux",
        "    kernel_path: boot():/vmlinuz-6.1",
        "//6.1",
        "# comment",
        "",
    });

    const entry_fragments = [_][]const u8{
        "/Example Linux",
        "    protocol: linux",
        "    kernel_path: boot():/vmlinuz-6.1",
        "    cmdline: ${CMDLINE}",
        "${CMDLINE}=inner",
        "//6.1",
        "# comment",
        "",
    };
    var entries_bufs: [2][1024]u8 = undefined;
    var drawn: [2][]const u8 = undefined;
    for (&drawn, &entries_bufs) |*entries, *buf| {
        const raw = fuzz_support.lines(smith, buf, &entry_fragments);
        entries.* = if (raw.len == 0 or raw[raw.len - 1] == '\n') raw else try std.mem.concat(arena, u8, &.{ raw, "\n" });
        if (hasMarkerLine(entries.*)) return;
    }

    const parsed = switch (parse(text, macro)) {
        .ok => |p| p,
        .problem => |problem| {
            var discarded: std.Io.Writer.Discarding = .init(&.{});
            try describe(&discarded.writer, problem, macro, "limine.conf");
            return;
        },
    };
    try expectSpanOnLines(text, parsed.kernels);
    if (parsed.snapshots) |snapshots| {
        try expectSpanOnLines(text, snapshots);
        try testing.expect(parsed.kernels.end <= snapshots.start or snapshots.end <= parsed.kernels.start);
    }

    const replaced = try expectReplaced(arena, macro, text, parsed, .kernels, drawn[0]);
    if (parsed.snapshots != null) {
        _ = try expectReplaced(arena, macro, replaced, try parseOk(replaced, macro), .snapshots, drawn[1]);
    }
}

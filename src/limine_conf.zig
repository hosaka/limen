const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const kernels_begin = "# BEGIN limen kernels";
pub const kernels_end = "# END limen kernels";
pub const snapshots_begin = "# BEGIN limen snapshots";
pub const snapshots_end = "# END limen snapshots";
pub const block_header = "# written by limen, edits are overwritten";

const old_begin = "# BEGIN 60-limine";
const line_trailer = " \t\r";

pub const Span = struct { start: usize, end: usize };
pub const Parsed = struct { kernels: Span, snapshots: ?Span, macro_value: []const u8 };
pub const Problem = union(enum) {
    missing_line: []const u8,
    duplicate_line: []const u8,
    end_before_begin: []const u8,
    blocks_overlap,
    old_markers,
    missing_macro,
    duplicate_macro,
};
pub const ParseResult = union(enum) { ok: Parsed, problem: Problem };

const Marker = struct {
    text: []const u8,
    count: usize = 0,
    start: usize = 0,
    end: usize = 0,
};

const Line = struct { start: usize, end: usize, content: []const u8 };

const LineIterator = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *LineIterator) ?Line {
        if (self.pos >= self.text.len) return null;
        const start = self.pos;
        const newline = std.mem.indexOfScalarPos(u8, self.text, start, '\n');
        const end = if (newline) |i| i + 1 else self.text.len;
        self.pos = end;
        return .{ .start = start, .end = end, .content = self.text[start .. newline orelse end] };
    }
};

fn isMarkerLine(line: Line, marker: []const u8) bool {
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

pub fn parse(text: []const u8, macro_name: []const u8) ParseResult {
    var k_begin: Marker = .{ .text = kernels_begin };
    var k_end: Marker = .{ .text = kernels_end };
    var s_begin: Marker = .{ .text = snapshots_begin };
    var s_end: Marker = .{ .text = snapshots_end };
    var has_old_markers = false;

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
        if (isMarkerLine(line, old_begin)) has_old_markers = true;
    }

    if (k_begin.count == 0 and k_end.count == 0 and has_old_markers) return .{ .problem = .old_markers };
    if (firstMarkerProblem(k_begin, k_end)) |problem| return .{ .problem = problem };

    const kernels = spanOf(k_begin, k_end);
    var snapshots: ?Span = null;
    if (s_begin.count != 0 or s_end.count != 0) {
        if (firstMarkerProblem(s_begin, s_end)) |problem| return .{ .problem = problem };
        snapshots = spanOf(s_begin, s_end);
        if (kernels.start < snapshots.?.end and snapshots.?.start < kernels.end) return .{ .problem = .blocks_overlap };
    }

    var found: ?[]const u8 = null;
    lines = .{ .text = text };
    while (lines.next()) |line| {
        if (insideBlock(line.start, kernels) or (snapshots != null and insideBlock(line.start, snapshots.?))) continue;
        const value = macroValue(line, macro_name) orelse continue;
        if (found != null) return .{ .problem = .duplicate_macro };
        found = value;
    }
    return .{ .ok = .{
        .kernels = kernels,
        .snapshots = snapshots,
        .macro_value = found orelse return .{ .problem = .missing_macro },
    } };
}

fn insideBlock(offset: usize, span: Span) bool {
    return offset >= span.start and offset < span.end;
}

pub fn describe(w: *std.Io.Writer, problem: Problem, macro_name: []const u8, conf_display: []const u8) std.Io.Writer.Error!void {
    switch (problem) {
        .missing_line => |marker| try w.print("the '{s}' line is missing from {s}", .{ marker, conf_display }),
        .duplicate_line => |marker| try w.print("the '{s}' line appears more than once in {s}", .{ marker, conf_display }),
        .end_before_begin => |marker| try w.print("the '{s}' line comes before its BEGIN line in {s}", .{ marker, conf_display }),
        .blocks_overlap => try w.print("the limen kernels and limen snapshots blocks overlap in {s}", .{conf_display}),
        .old_markers => try w.print(
            "{s} still has the 60-limine markers: rename '# BEGIN 60-limine' to '{s}' and '# END 60-limine' to '{s}'",
            .{ conf_display, kernels_begin, kernels_end },
        ),
        .missing_macro => try w.print(
            "the ${{{s}}}= line is missing from {s}; limine expands an undefined macro to nothing, so the entries would boot without root=",
            .{ macro_name, conf_display },
        ),
        .duplicate_macro => try w.print("the ${{{s}}}= line appears more than once in {s}", .{ macro_name, conf_display }),
    }
}

pub fn replaceKernelsBlock(gpa: Allocator, text: []const u8, parsed: Parsed, entries: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(text[0..parsed.kernels.start]) catch return error.OutOfMemory;
    w.print("{s}\n{s}\n{s}{s}\n", .{ kernels_begin, block_header, entries, kernels_end }) catch return error.OutOfMemory;
    w.writeAll(text[parsed.kernels.end..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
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
        "timeout: 3\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# written by limen, edits are overwritten\n/Linux\n# END limen kernels\n/Windows\n",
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
        "a\r\n${CMDLINE}=x\r\n# BEGIN limen kernels\n# written by limen, edits are overwritten\n/Linux\n# END limen kernels\n",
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

test "problems" {
    const m = "${CMDLINE}=x\n";
    try expectProblem(.{ .missing_line = kernels_end }, m ++ "# BEGIN limen kernels\n");
    try expectProblem(.{ .missing_line = kernels_begin }, m ++ "  # BEGIN limen kernels\n# BEGIN limen kernels!\n# END limen kernels\n");
    try expectProblem(.{ .duplicate_line = kernels_begin }, m ++ "# BEGIN limen kernels\n# BEGIN limen kernels\n# END limen kernels\n");
    try expectProblem(.{ .end_before_begin = kernels_end }, m ++ "# END limen kernels\n# BEGIN limen kernels\n");
    try expectProblem(.blocks_overlap, m ++ "# BEGIN limen kernels\n# BEGIN limen snapshots\n# END limen kernels\n# END limen snapshots\n");
    try expectProblem(.{ .missing_line = snapshots_end }, m ++ "# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n");
    try expectProblem(.old_markers, m ++ "# BEGIN 60-limine\n# END 60-limine\n");
    try expectProblem(.missing_macro, "# BEGIN limen kernels\n${CMDLINE}=x\n# END limen kernels\n");
    try expectProblem(.duplicate_macro, m ++ m ++ "# BEGIN limen kernels\n# END limen kernels\n");
}

test "old markers win over the missing macro" {
    try expectProblem(.old_markers, "# BEGIN 60-limine\n# END 60-limine\n");
}

test "describe" {
    const path = "/boot/EFI/limine/limine.conf";
    try expectDescribed("the '# END limen kernels' line is missing from /boot/EFI/limine/limine.conf", .{ .missing_line = kernels_end }, path);
    try expectDescribed("the '# BEGIN limen kernels' line appears more than once in /boot/EFI/limine/limine.conf", .{ .duplicate_line = kernels_begin }, path);
    try expectDescribed("the '# END limen kernels' line comes before its BEGIN line in /boot/EFI/limine/limine.conf", .{ .end_before_begin = kernels_end }, path);
    try expectDescribed("the limen kernels and limen snapshots blocks overlap in /boot/EFI/limine/limine.conf", .blocks_overlap, path);
    try expectDescribed("/boot/EFI/limine/limine.conf still has the 60-limine markers: rename '# BEGIN 60-limine' to '# BEGIN limen kernels' and '# END 60-limine' to '# END limen kernels'", .old_markers, path);
    try expectDescribed("the ${CMDLINE}= line is missing from /boot/EFI/limine/limine.conf; limine expands an undefined macro to nothing, so the entries would boot without root=", .missing_macro, path);
    try expectDescribed("the ${CMDLINE}= line appears more than once in /boot/EFI/limine/limine.conf", .duplicate_macro, path);
}

test "sanitizeLine" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("My Linux", try sanitizeLine(arena_state.allocator(), " My\tLinux\x07\n"));
}

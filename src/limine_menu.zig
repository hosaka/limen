const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const limine_conf = @import("limine_conf.zig");
const fuzz_support = @import("fuzz_support.zig");

const blanks = " \t\r";

pub const Block = enum { kernels, snapshots };
pub const Kind = union(enum) {
    /// The value of the entry's protocol option, null when it has none or an empty one.
    entry: ?[]const u8,
    /// The number of direct sub-entries Limine shows.
    directory: usize,
    /// A limen block with no top-level entry line in it.
    empty_block,
};
pub const Row = struct {
    /// Offset of the entry line in the text, or of the BEGIN line for an empty block.
    start: usize,
    /// Limine's index of the entry, null for a hidden entry and for an empty block.
    number: ?usize,
    /// As in the file, blanks and `\r` trimmed, not flattened. Empty for an empty block.
    title: []const u8,
    kind: Kind,
    block: ?Block,
    hidden: bool,
    default: bool,
};
pub const Menu = struct {
    rows: []const Row,
    /// The value of a global default_entry, trimmed, even when empty.
    default_entry: ?[]const u8,
    /// Whether a global remember_last_entry is yes, in any case.
    remember_last_entry: bool,
};

const Entry = struct {
    start: usize,
    depth: usize,
    expanded: bool,
    title: []const u8,
    body_start: usize,
    body_end: usize,
    parent: ?usize = null,
    children: usize = 0,
    visible_children: usize = 0,
    visible_weight: usize = 0,

    fn isDirectory(self: Entry) bool {
        return self.children != 0;
    }
};

fn entryLine(line: limine_conf.Line) ?Entry {
    const trimmed = std.mem.trim(u8, line.content, blanks);
    if (trimmed.len == 0 or trimmed[0] != '/') return null;
    const rest = std.mem.trimStart(u8, trimmed, "/");
    const expanded = rest.len != 0 and rest[0] == '+';
    return .{
        .start = line.start,
        .depth = trimmed.len - rest.len,
        .expanded = expanded,
        .title = std.mem.trimStart(u8, if (expanded) rest[1..] else rest, " \t"),
        .body_start = line.end,
        .body_end = line.end,
    };
}

fn bodyOption(body: []const u8, key: []const u8) ?[]const u8 {
    var lines: limine_conf.LineIterator = .{ .text = body };
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line.content, blanks);
        if (!std.ascii.startsWithIgnoreCase(trimmed, key)) continue;
        const rest = trimmed[key.len..];
        if (rest.len == 0 or rest[0] != ':') continue;
        return std.mem.trim(u8, rest[1..], blanks);
    }
    return null;
}

fn hiddenOnUefi(body: []const u8) bool {
    if (bodyOption(body, "protocol")) |protocol| {
        if (std.mem.eql(u8, protocol, "bios") or std.mem.eql(u8, protocol, "bios_chainload")) return true;
    }
    const fw_type = bodyOption(body, "if_fw_type") orelse return false;
    return !std.ascii.eqlIgnoreCase(fw_type, "UEFI");
}

/// The entries Limine could place, in file order. An entry deeper than the path of placed entries plus one has no
/// parent, so it is left out together with everything nested under it.
fn placedEntries(arena: Allocator, text: []const u8) Allocator.Error![]Entry {
    var placed: std.ArrayList(Entry) = .empty;
    var path: std.ArrayList(usize) = .empty;
    var open_body: ?usize = null;
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        var entry = entryLine(line) orelse continue;
        if (open_body) |i| placed.items[i].body_end = line.start;
        if (entry.depth > path.items.len + 1) {
            open_body = null;
            continue;
        }
        path.shrinkRetainingCapacity(entry.depth - 1);
        if (path.items.len != 0) {
            const parent = path.items[path.items.len - 1];
            entry.parent = parent;
            placed.items[parent].children += 1;
        }
        entry.body_end = text.len;
        try placed.append(arena, entry);
        try path.append(arena, placed.items.len - 1);
        open_body = placed.items.len - 1;
    }
    return placed.items;
}

pub fn read(arena: Allocator, text: []const u8) Allocator.Error!Menu {
    const placed = try placedEntries(arena, text);
    const hidden = try arena.alloc(bool, placed.len);

    var i = placed.len;
    while (i > 0) {
        i -= 1;
        const entry = &placed[i];
        hidden[i] = !entry.isDirectory() and hiddenOnUefi(text[entry.body_start..entry.body_end]);
        const parent = entry.parent orelse continue;
        if (hidden[i]) continue;
        placed[parent].visible_children += 1;
        placed[parent].visible_weight += 1 + if (entry.expanded) entry.visible_weight else 0;
    }

    const globals = text[0..firstEntryStart(text)];
    const default_entry = globalOption(globals, "default_entry");
    const remember_last_entry = setsRememberLastEntry(globals);

    var rows: std.ArrayList(Row) = .empty;
    var counter: usize = 1;
    for (placed, hidden) |entry, is_hidden| {
        if (entry.parent != null) continue;
        var number: ?usize = null;
        if (!is_hidden) {
            number = counter;
            counter += 1 + if (entry.expanded) entry.visible_weight else 0;
        }
        const protocol = bodyOption(text[entry.body_start..entry.body_end], "protocol");
        try rows.append(arena, .{
            .start = entry.start,
            .number = number,
            .title = entry.title,
            .kind = if (entry.isDirectory())
                .{ .directory = entry.visible_children }
            else
                .{ .entry = if (protocol != null and protocol.?.len != 0) protocol else null },
            .block = null,
            .hidden = is_hidden,
            .default = number == 1 and default_entry == null and !remember_last_entry,
        });
    }

    switch (limine_conf.findBlocks(text)) {
        .problem => {},
        .ok => |blocks| {
            try tagRows(arena, &rows, .kernels, blocks.kernels);
            try tagRows(arena, &rows, .snapshots, blocks.snapshots);
            std.mem.sort(Row, rows.items, {}, rowBefore);
        },
    }
    return .{ .rows = rows.items, .default_entry = default_entry, .remember_last_entry = remember_last_entry };
}

fn firstEntryStart(text: []const u8) usize {
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        if (entryLine(line) != null) return line.start;
    }
    return text.len;
}

fn rowBefore(_: void, a: Row, b: Row) bool {
    return a.start < b.start;
}

fn tagRows(arena: Allocator, rows: *std.ArrayList(Row), block: Block, span: ?limine_conf.Span) Allocator.Error!void {
    const found = span orelse return;
    var holds_entry = false;
    for (rows.items) |*row| {
        if (!limine_conf.insideBlock(row.start, found)) continue;
        row.block = block;
        holds_entry = true;
    }
    if (holds_entry) return;
    try rows.append(arena, .{
        .start = found.start,
        .number = null,
        .title = "",
        .kind = .empty_block,
        .block = block,
        .hidden = false,
        .default = false,
    });
}

pub fn globalOption(text: []const u8, key: []const u8) ?[]const u8 {
    var lines: limine_conf.LineIterator = .{ .text = text };
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line.content, " \t");
        if (trimmed.len != 0 and trimmed[0] == '/') return null;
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

pub const dual_boot_conf =
    \\timeout: 3
    \\${CMDLINE}=root=UUID=x rw
    \\# BEGIN limen kernels
    \\/Linux
    \\    protocol: linux
    \\# END limen kernels
    \\# BEGIN limen snapshots
    \\/Linux snapshots
    \\//2026-01-01
    \\    protocol: linux
    \\//2026-01-02
    \\    protocol: linux
    \\# END limen snapshots
    \\/Windows
    \\    protocol: efi
    \\/Windows Boot Manager
    \\    protocol: efi_boot_entry
    \\
;

pub const nested_conf =
    \\default_entry: 3
    \\/+Other distros
    \\//Other
    \\    protocol: linux
    \\//Debian
    \\    protocol: linux
    \\# BEGIN limen kernels
    \\/Linux
    \\    protocol: linux
    \\/Linux (older kernels)
    \\//6.18.66_1
    \\    protocol: linux
    \\# END limen kernels
    \\# BEGIN limen snapshots
    \\# END limen snapshots
    \\/Old BIOS
    \\    protocol: bios
    \\/Windows
    \\    protocol: efi
    \\
;

const Want = struct {
    number: ?usize,
    title: []const u8,
    kind: Kind,
    block: ?Block = null,
    hidden: bool = false,
    default: bool = false,
};

fn expectRows(text: []const u8, want: []const Want) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const menu = try read(arena_state.allocator(), text);
    try testing.expectEqual(want.len, menu.rows.len);
    for (want, menu.rows, 0..) |expected, row, i| {
        errdefer std.debug.print("row {d}\n", .{i});
        try testing.expectEqual(expected.number, row.number);
        try testing.expectEqualStrings(expected.title, row.title);
        try testing.expectEqualDeep(expected.kind, row.kind);
        try testing.expectEqual(expected.block, row.block);
        try testing.expectEqual(expected.hidden, row.hidden);
        try testing.expectEqual(expected.default, row.default);
    }
}

test "the menu of a dual-boot limine.conf" {
    try expectRows(dual_boot_conf, &.{
        .{ .number = 1, .title = "Linux", .kind = .{ .entry = "linux" }, .block = .kernels, .default = true },
        .{ .number = 2, .title = "Linux snapshots", .kind = .{ .directory = 2 }, .block = .snapshots },
        .{ .number = 3, .title = "Windows", .kind = .{ .entry = "efi" } },
        .{ .number = 4, .title = "Windows Boot Manager", .kind = .{ .entry = "efi_boot_entry" } },
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const menu = try read(arena_state.allocator(), dual_boot_conf);
    try testing.expect(menu.default_entry == null);
    try testing.expect(!menu.remember_last_entry);
}

test "expanded directories, empty blocks and hidden entries" {
    try expectRows(nested_conf, &.{
        .{ .number = 1, .title = "Other distros", .kind = .{ .directory = 2 } },
        .{ .number = 4, .title = "Linux", .kind = .{ .entry = "linux" }, .block = .kernels },
        .{ .number = 5, .title = "Linux (older kernels)", .kind = .{ .directory = 1 }, .block = .kernels },
        .{ .number = null, .title = "", .kind = .empty_block, .block = .snapshots },
        .{ .number = null, .title = "Old BIOS", .kind = .{ .entry = "bios" }, .hidden = true },
        .{ .number = 6, .title = "Windows", .kind = .{ .entry = "efi" } },
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const menu = try read(arena_state.allocator(), nested_conf);
    try testing.expectEqualStrings("3", menu.default_entry.?);
}

test "leading blanks, tabs, CRLF and capitals read as Limine reads them" {
    try expectRows("  /+  Other \r\n\t//sub\r\n\t\tPROTOCOL:   linux  \r\n /Win\r\n\tProtocol: efi\r\n", &.{
        .{ .number = 1, .title = "Other", .kind = .{ .directory = 1 }, .default = true },
        .{ .number = 3, .title = "Win", .kind = .{ .entry = "efi" } },
    });
}

test "entries Limine hides on UEFI" {
    try expectRows(
        "/A\nprotocol: bios\n/B\nprotocol: bios_chainload\n/C\nprotocol: BIOS\n" ++
            "/D\nif_fw_type: BIOS\n/E\nif_fw_type:\n/F\nif_fw_type: uefi\n" ++
            "/G\nprotocol: bios\n//g\n/H\n",
        &.{
            .{ .number = null, .title = "A", .kind = .{ .entry = "bios" }, .hidden = true },
            .{ .number = null, .title = "B", .kind = .{ .entry = "bios_chainload" }, .hidden = true },
            .{ .number = 1, .title = "C", .kind = .{ .entry = "BIOS" }, .default = true },
            .{ .number = null, .title = "D", .kind = .{ .entry = null }, .hidden = true },
            .{ .number = null, .title = "E", .kind = .{ .entry = null }, .hidden = true },
            .{ .number = 2, .title = "F", .kind = .{ .entry = null } },
            .{ .number = 3, .title = "G", .kind = .{ .directory = 1 } },
            .{ .number = 4, .title = "H", .kind = .{ .entry = null } },
        },
    );
}

test "numbering counts the visible sub-entries of expanded directories" {
    try expectRows(
        "/+A\n//a1\n//+a2\n///x\n///y\nprotocol: bios\n//a3\n/B\n/C\n//c1\n/D\n",
        &.{
            .{ .number = 1, .title = "A", .kind = .{ .directory = 3 }, .default = true },
            .{ .number = 6, .title = "B", .kind = .{ .entry = null } },
            .{ .number = 7, .title = "C", .kind = .{ .directory = 1 } },
            .{ .number = 8, .title = "D", .kind = .{ .entry = null } },
        },
    );
}

fn expectGlobals(text: []const u8, default_entry: ?[]const u8, remember: bool, first_is_default: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const menu = try read(arena_state.allocator(), text);
    try testing.expectEqualDeep(default_entry, menu.default_entry);
    try testing.expectEqual(remember, menu.remember_last_entry);
    try testing.expectEqual(first_is_default, menu.rows.len != 0 and menu.rows[0].default);
}

test "globals end at the first entry" {
    try expectGlobals("/Linux\n    protocol: linux\ndefault_entry: 2\nremember_last_entry: yes\n", null, false, true);
    try expectGlobals("default_entry:\n/A\n", "", false, false);
    try expectGlobals("remember_last_entry: no\n/A\n", null, false, true);
    try expectGlobals("REMEMBER_LAST_ENTRY: Yes\n/A\n", null, true, false);
    try expectGlobals("//x\ndefault_entry: 2\n/A\n", null, false, true);
}

test "a sub-entry without a parent is skipped with what is nested under it" {
    try expectRows("//orphan\n/A\n///deep\n////deeper\n//b\n/C\n", &.{
        .{ .number = 1, .title = "A", .kind = .{ .directory = 1 }, .default = true },
        .{ .number = 2, .title = "C", .kind = .{ .entry = null } },
    });
}

test "a first entry that is a directory is the default" {
    try expectRows("/Dir\n//a\n", &.{
        .{ .number = 1, .title = "Dir", .kind = .{ .directory = 1 }, .default = true },
    });
}

test "limen's blocks tag their rows" {
    try expectRows("# BEGIN limen snapshots\n/S\n# END limen snapshots\n", &.{
        .{ .number = 1, .title = "S", .kind = .{ .entry = null }, .block = .snapshots, .default = true },
    });
    try expectRows("/A\n# BEGIN limen kernels\n//x\n# END limen kernels\n", &.{
        .{ .number = 1, .title = "A", .kind = .{ .directory = 1 }, .default = true },
        .{ .number = null, .title = "", .kind = .empty_block, .block = .kernels },
    });
    try expectRows("# BEGIN limen kernels\n# BEGIN limen kernels\n/A\n# END limen kernels\n", &.{
        .{ .number = 1, .title = "A", .kind = .{ .entry = null }, .default = true },
    });
}

test "a file without entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "", "timeout: 3\n" }) |text| {
        const menu = try read(arena_state.allocator(), text);
        try testing.expectEqual(0, menu.rows.len);
        try testing.expect(menu.default_entry == null);
    }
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

fn countEntryLines(text: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, blanks);
        if (trimmed.len != 0 and trimmed[0] == '/' and (trimmed.len == 1 or trimmed[1] != '/')) count += 1;
    }
    return count;
}

fn isExpandedLineAt(text: []const u8, start: usize) bool {
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    const trimmed = std.mem.trim(u8, text[start..end], blanks);
    const rest = std.mem.trimStart(u8, trimmed, "/");
    return rest.len != 0 and rest[0] == '+';
}

/// The numbers a top-level entry's visible sub-entries take, counted on the text of its lines alone. Valid only when
/// no entry is hidden.
fn visibleSubEntries(arena: Allocator, lines_text: []const u8) Allocator.Error!usize {
    var expanded_path: std.ArrayList(bool) = .empty;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, lines_text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, blanks);
        if (trimmed.len == 0 or trimmed[0] != '/') continue;
        const rest = std.mem.trimStart(u8, trimmed, "/");
        const depth = trimmed.len - rest.len;
        if (depth > expanded_path.items.len + 1) continue;
        expanded_path.shrinkRetainingCapacity(depth - 1);
        const is_top_level = depth == 1;
        if (!is_top_level and std.mem.indexOfScalar(bool, expanded_path.items, false) == null) count += 1;
        try expanded_path.append(arena, rest.len != 0 and rest[0] == '+');
    }
    return count;
}

fn startsTopLevelEntryIn(text: []const u8, span: limine_conf.Span) bool {
    var it = std.mem.splitScalar(u8, text[span.start..span.end], '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, blanks);
        if (trimmed.len != 0 and trimmed[0] == '/' and (trimmed.len == 1 or trimmed[1] != '/')) return true;
    }
    return false;
}

fn hasEmptyBlockRow(menu: Menu, block: Block) bool {
    for (menu.rows) |row| {
        if (row.kind == .empty_block and row.block == block) return true;
    }
    return false;
}

fn hasExpandedEntryLine(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, blanks);
        if (trimmed.len == 0 or trimmed[0] != '/') continue;
        const rest = std.mem.trimStart(u8, trimmed, "/");
        if (rest.len != 0 and rest[0] == '+') return true;
    }
    return false;
}

test "fuzz: reading the menu of limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzRead, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzRead(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        "/Linux",
        "/+Other distros",
        "  /Indented",
        "/",
        "//6.18.66_1",
        "//+Nested",
        "///Deep",
        "////Deeper",
        "    protocol: linux",
        "    protocol: efi",
        "\tPROTOCOL: bios",
        "    protocol: BIOS",
        "    protocol: bios_chainload",
        "    protocol:",
        "    if_fw_type: UEFI",
        "    if_fw_type: uefi",
        "    if_fw_type: BIOS",
        "    if_fw_type:",
        "default_entry: 2",
        "default_entry:",
        "remember_last_entry: yes",
        "REMEMBER_LAST_ENTRY: no",
        "    comment: x",
        "timeout: 3",
        limine_conf.kernels_begin,
        limine_conf.kernels_end,
        limine_conf.snapshots_begin,
        limine_conf.snapshots_end,
        "# comment",
        "",
    });

    const menu = try read(arena, text);

    var entry_rows: usize = 0;
    var previous_start: ?usize = null;
    var previous_number: usize = 0;
    var first_numbered = false;
    var previous_numbered_start: ?usize = null;
    const no_hidden_possible = std.ascii.findIgnoreCase(text, "bios") == null and
        std.ascii.findIgnoreCase(text, "if_fw_type") == null;
    var defaults: usize = 0;
    const neither_set = menu.default_entry == null and !menu.remember_last_entry;
    const blocks = limine_conf.findBlocks(text);
    for (menu.rows) |row| {
        if (previous_start) |previous| try testing.expect(row.start > previous);
        previous_start = row.start;

        switch (row.kind) {
            .empty_block => {
                try testing.expect(row.number == null and row.title.len == 0 and row.block != null);
                try testing.expect(!row.hidden and !row.default);
            },
            else => entry_rows += 1,
        }
        if (row.hidden) {
            try testing.expect(row.number == null);
            try testing.expect(row.kind == .entry);
        }
        try testing.expectEqual(row.hidden or row.kind == .empty_block, row.number == null);
        if (row.number) |number| {
            if (!first_numbered) try testing.expectEqual(1, number);
            first_numbered = true;
            try testing.expect(number > previous_number);
            if (!hasExpandedEntryLine(text)) try testing.expectEqual(previous_number + 1, number);
            if (previous_numbered_start) |start| {
                if (!isExpandedLineAt(text, start)) try testing.expectEqual(previous_number + 1, number);
                if (no_hidden_possible) {
                    const taken = try visibleSubEntries(arena, text[start..row.start]);
                    try testing.expectEqual(previous_number + 1 + taken, number);
                }
            }
            previous_numbered_start = row.start;
            previous_number = number;
        }
        if (row.default) {
            defaults += 1;
            try testing.expectEqual(1, row.number);
            try testing.expect(neither_set);
        }
        switch (blocks) {
            .problem => try testing.expect(row.block == null),
            .ok => |ok| {
                const span = if (row.block) |block| switch (block) {
                    .kernels => ok.kernels,
                    .snapshots => ok.snapshots,
                } else null;
                if (row.block != null) {
                    const holder = span.?;
                    const inside = row.start >= holder.start and row.start < holder.end;
                    try testing.expect(inside or (row.kind == .empty_block and row.start == holder.start));
                } else {
                    for ([_]?limine_conf.Span{ ok.kernels, ok.snapshots }) |other| {
                        if (other) |o| try testing.expect(row.start < o.start or row.start >= o.end);
                    }
                }
            },
        }
    }
    switch (blocks) {
        .problem => try testing.expect(!hasEmptyBlockRow(menu, .kernels) and !hasEmptyBlockRow(menu, .snapshots)),
        .ok => |ok| {
            if (ok.kernels) |span| try testing.expectEqual(!startsTopLevelEntryIn(text, span), hasEmptyBlockRow(menu, .kernels));
            if (ok.snapshots) |span| try testing.expectEqual(!startsTopLevelEntryIn(text, span), hasEmptyBlockRow(menu, .snapshots));
            if (ok.kernels == null) try testing.expect(!hasEmptyBlockRow(menu, .kernels));
            if (ok.snapshots == null) try testing.expect(!hasEmptyBlockRow(menu, .snapshots));
        },
    }
    try testing.expectEqual(countEntryLines(text), entry_rows);
    try testing.expect(defaults <= 1);
    if (neither_set and first_numbered) try testing.expectEqual(1, defaults);
}

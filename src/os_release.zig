const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");

pub fn title(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var pretty_name: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "PRETTY_NAME=")) {
            pretty_name = try unquote(arena, line["PRETTY_NAME=".len..]);
        } else if (std.mem.startsWith(u8, line, "NAME=")) {
            name = try unquote(arena, line["NAME=".len..]);
        }
    }
    if (pretty_name) |value| if (try normalizeTitle(arena, value)) |usable| return usable;
    if (name) |value| if (try normalizeTitle(arena, value)) |usable| return usable;
    return null;
}

// A leading '/' would turn the entry into a sub-entry and an empty name into a bare '/'.
pub fn normalizeTitle(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    const spaced = try arena.dupe(u8, raw);
    for (spaced) |*c| {
        if (std.ascii.isControl(c.*)) c.* = ' ';
    }
    const trimmed = std.mem.trimStart(u8, std.mem.trim(u8, spaced, " "), "/ ");
    return if (trimmed.len == 0) null else trimmed;
}

fn unquote(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
        return arena.dupe(u8, value[1 .. value.len - 1]);
    }
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return arena.dupe(u8, value);

    const inner = value[1 .. value.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        const escaped = inner[i] == '\\' and i + 1 < inner.len and std.mem.findScalar(u8, "\"\\$`", inner[i + 1]) != null;
        if (escaped) i += 1;
        try out.append(arena, inner[i]);
    }
    return out.items;
}

test "PRETTY_NAME, then NAME" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Foo Linux", (try title(arena, "NAME=Foo\nPRETTY_NAME=\"Foo Linux\"\n")).?);
    try testing.expectEqualStrings("Bar", (try title(arena, "NAME='Bar'\n")).?);
    try testing.expectEqualStrings("A \"B\" $C", (try title(arena, "PRETTY_NAME=\"A \\\"B\\\" \\$C\"\n")).?);
    try testing.expect((try title(arena, "ID=x\n")) == null);
}

test "titles never start with '/' and fall through when empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Foo", (try title(arena, "PRETTY_NAME=\"   \"\nNAME=Foo\n")).?);
    try testing.expectEqualStrings("Foo", (try title(arena, "PRETTY_NAME=\"/Foo\"\n")).?);
    try testing.expectEqualStrings("Foo", (try title(arena, "PRETTY_NAME=\"// Foo\"\n")).?);
    try testing.expectEqualStrings("Bar", (try title(arena, "PRETTY_NAME=\"\t \t\"\nNAME=Bar\n")).?);
    try testing.expectEqualStrings("A B", (try normalizeTitle(arena, " A\tB ")).?);
    try testing.expect((try normalizeTitle(arena, "\t / \t")) == null);
    try testing.expect((try title(arena, "PRETTY_NAME=\"/\"\nNAME=\" \"\n")) == null);
}

test "fuzz: the title from os-release fits a limine.conf entry line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzTitle, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzTitle(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        "PRETTY_NAME=\"Example Linux\"",
        "NAME=Example",
        "PRETTY_NAME='x'",
        "NAME=\"/\"",
        "PRETTY_NAME=\"\\\"q\\\"\"",
        "PRETTY_NAME=\"\x01a\x7f\"",
        "PRETTY_NAME=\" / x \"",
        "NAME=",
        "ID=example",
        "\"\"",
    });

    const result = (try title(arena, text)) orelse return;
    try testing.expect(result.len > 0);
    for (result) |c| try testing.expect(!std.ascii.isControl(c));
    try testing.expect(result[0] != '/' and result[0] != ' ');
    try testing.expect(result[result.len - 1] != ' ');
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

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
    if (pretty_name) |value| if (value.len > 0) return value;
    if (name) |value| if (value.len > 0) return value;
    return null;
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

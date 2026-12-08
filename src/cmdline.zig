const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const rootflags_prefix = "rootflags=";
const subvol_prefix = "subvol=";
const subvolid_prefix = "subvolid=";

const Tokens = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *Tokens) ?[]const u8 {
        while (self.pos < self.text.len and self.text[self.pos] == ' ') self.pos += 1;
        if (self.pos == self.text.len) return null;
        const start = self.pos;
        var quoted = false;
        while (self.pos < self.text.len and (quoted or self.text[self.pos] != ' ')) : (self.pos += 1) {
            if (self.text[self.pos] == '"') quoted = !quoted;
        }
        return self.text[start..self.pos];
    }
};

pub fn tokenize(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it: Tokens = .{ .text = text };
    while (it.next()) |token| try list.append(arena, token);
    return list.items;
}

fn lastRootflags(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it: Tokens = .{ .text = text };
    while (it.next()) |token| {
        if (std.mem.startsWith(u8, token, rootflags_prefix)) found = token[rootflags_prefix.len..];
    }
    return found;
}

pub fn rootflagsSubvol(text: []const u8) ?[]const u8 {
    const flags = lastRootflags(text) orelse return null;
    var found: ?[]const u8 = null;
    var options = std.mem.splitScalar(u8, flags, ',');
    while (options.next()) |option| {
        if (std.mem.startsWith(u8, option, subvol_prefix)) found = option[subvol_prefix.len..];
    }
    return found;
}

pub fn hasTokens(text: []const u8, wanted: []const []const u8) bool {
    for (wanted) |token| {
        var it: Tokens = .{ .text = text };
        const found = while (it.next()) |present| {
            if (std.mem.eql(u8, present, token)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

fn rewriteRootflags(arena: Allocator, flags: []const u8, subvol: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, rootflags_prefix);
    var options = std.mem.splitScalar(u8, flags, ',');
    while (options.next()) |option| {
        if (std.mem.startsWith(u8, option, subvol_prefix)) continue;
        if (std.mem.startsWith(u8, option, subvolid_prefix)) continue;
        if (option.len == 0) continue;
        try out.appendSlice(arena, option);
        try out.append(arena, ',');
    }
    try out.appendSlice(arena, subvol_prefix);
    try out.appendSlice(arena, subvol);
    return out.items;
}

fn contains(tokens: []const []const u8, token: []const u8) bool {
    for (tokens) |present| {
        if (std.mem.eql(u8, present, token)) return true;
    }
    return false;
}

pub fn snapshotCmdline(
    arena: Allocator,
    base: []const u8,
    subvol: []const u8,
    overlay: []const []const u8,
    append: []const u8,
) Allocator.Error![]const u8 {
    const base_tokens = try tokenize(arena, base);
    var tokens: std.ArrayList([]const u8) = .empty;
    var last_rootflags: ?usize = null;
    for (base_tokens) |token| {
        if (std.mem.startsWith(u8, token, rootflags_prefix)) last_rootflags = tokens.items.len;
        try tokens.append(arena, token);
    }
    if (last_rootflags) |index| {
        tokens.items[index] = try rewriteRootflags(arena, tokens.items[index][rootflags_prefix.len..], subvol);
    } else {
        try tokens.append(arena, try rewriteRootflags(arena, "", subvol));
    }
    for (overlay) |token| {
        if (!contains(tokens.items, token)) try tokens.append(arena, token);
    }
    for (try tokenize(arena, append)) |token| {
        if (!contains(tokens.items, token)) try tokens.append(arena, token);
    }
    return std.mem.join(arena, " ", tokens.items);
}

const snapshot = "/@snapshots/4/snapshot";
const test_overlay: []const []const u8 = &.{"rd.overlay=1"};

fn expectCmdline(base: []const u8, append: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const actual = try snapshotCmdline(arena_state.allocator(), base, snapshot, test_overlay, append);
    try testing.expectEqualStrings(expected, actual);
}

test "the spec's example" {
    try expectCmdline(
        "root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@ rw loglevel=4",
        "",
        "root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/4/snapshot rw loglevel=4 rd.overlay=1",
    );
}

test "other rootflags options stay" {
    try expectCmdline(
        "rootflags=rw,noatime,subvolid=256,subvol=/@,subvol=@ quiet",
        "",
        "rootflags=rw,noatime,subvol=/@snapshots/4/snapshot quiet rd.overlay=1",
    );
}

test "no rootflags" {
    try expectCmdline("root=UUID=x rw", "", "root=UUID=x rw rootflags=subvol=/@snapshots/4/snapshot rd.overlay=1");
}

test "only the last rootflags changes" {
    try expectCmdline(
        "rootflags=a rootflags=b,subvol=/@",
        "",
        "rootflags=a rootflags=b,subvol=/@snapshots/4/snapshot rd.overlay=1",
    );
}

test "quoted values are one token" {
    try expectCmdline(
        "acpi_osi=\"Windows 2020\" rootflags=subvol=/@",
        "",
        "acpi_osi=\"Windows 2020\" rootflags=subvol=/@snapshots/4/snapshot rd.overlay=1",
    );
}

test "present tokens are not added twice" {
    try expectCmdline(
        "rootflags=subvol=/@ rd.overlay=1 quiet",
        "quiet splash",
        "rootflags=subvol=/@snapshots/4/snapshot rd.overlay=1 quiet splash",
    );
}

test "subvol lookup" {
    try testing.expectEqualStrings(
        snapshot,
        rootflagsSubvol("root=UUID=x rootflags=rw,subvol=/@snapshots/4/snapshot rd.overlay=1").?,
    );
    try testing.expect(rootflagsSubvol("root=UUID=x rw") == null);
}

test "token lookup" {
    try testing.expect(hasTokens("root=UUID=x rd.overlay=1 rw", &.{ "rw", "rd.overlay=1" }));
    try testing.expect(!hasTokens("root=UUID=x rd.overlay=10", &.{"rd.overlay=1"}));
    try testing.expect(!hasTokens("acpi_osi=\"rd.overlay=1 x\"", &.{"rd.overlay=1"}));
    try testing.expect(hasTokens("root=UUID=x", &.{}));
}

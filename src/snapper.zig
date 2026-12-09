const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");
const time = @import("time.zig");

pub const Kind = enum { single, pre, post };

pub const Info = struct {
    num: u32,
    kind: Kind,
    date: i64,
    description: ?[]const u8,
    pre_num: ?u32,
};

pub fn parseInfo(arena: Allocator, text: []const u8) Allocator.Error!?Info {
    var fields: Fields = .{};
    var depth: usize = 0;
    var name: []const u8 = "";
    var content_start: usize = 0;
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, text, pos, '<')) |lt| {
        const rest = text[lt..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            pos = skipPast(text, lt, "-->") orelse break;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "<?") or std.mem.startsWith(u8, rest, "<!")) {
            pos = skipPast(text, lt, ">") orelse break;
            continue;
        }
        const gt = std.mem.findScalarPos(u8, text, lt, '>') orelse break;
        pos = gt + 1;
        const tag = text[lt + 1 .. gt];
        if (tag.len > 0 and tag[0] == '/') {
            if (depth == 2) try fields.set(arena, name, text[content_start..lt]);
            depth -|= 1;
            continue;
        }
        const self_closing = tag.len > 0 and tag[tag.len - 1] == '/';
        if (self_closing) {
            if (depth == 1) try fields.set(arena, tagName(tag), "");
            continue;
        }
        depth += 1;
        if (depth == 2) {
            name = tagName(tag);
            content_start = pos;
        }
    }
    return fields.finish();
}

fn skipPast(text: []const u8, from: usize, needle: []const u8) ?usize {
    const at = std.mem.find(u8, text[from..], needle) orelse return null;
    return from + at + needle.len;
}

fn tagName(tag: []const u8) []const u8 {
    const end = std.mem.findAny(u8, tag, " \t\r\n/") orelse tag.len;
    return tag[0..end];
}

const Fields = struct {
    num: ?[]const u8 = null,
    type: ?[]const u8 = null,
    date: ?[]const u8 = null,
    description: ?[]const u8 = null,
    pre_num: ?[]const u8 = null,

    fn set(self: *Fields, arena: Allocator, name: []const u8, raw: []const u8) Allocator.Error!void {
        const slot = if (std.mem.eql(u8, name, "num"))
            &self.num
        else if (std.mem.eql(u8, name, "type"))
            &self.type
        else if (std.mem.eql(u8, name, "date"))
            &self.date
        else if (std.mem.eql(u8, name, "description"))
            &self.description
        else if (std.mem.eql(u8, name, "pre_num"))
            &self.pre_num
        else
            return;
        slot.* = try decode(arena, raw);
    }

    fn finish(self: Fields) ?Info {
        const num = parseNumber(self.num orelse return null) orelse return null;
        const kind = std.meta.stringToEnum(Kind, std.mem.trim(u8, self.type orelse return null, " \t\r\n")) orelse return null;
        const date = time.parseUtc(std.mem.trim(u8, self.date orelse return null, " \t\r\n")) orelse return null;
        const description: ?[]const u8 = if (self.description) |d| (if (d.len == 0) null else d) else null;
        return .{
            .num = num,
            .kind = kind,
            .date = date,
            .description = description,
            .pre_num = if (self.pre_num) |p| parseNumber(p) else null,
        };
    }
};

fn parseNumber(text: []const u8) ?u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

fn decode(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.findScalarPos(u8, raw, i, ';')) |semi| {
                var buf: [4]u8 = undefined;
                if (entity(raw[i + 1 .. semi], &buf)) |decoded| {
                    try out.appendSlice(arena, decoded);
                    i = semi + 1;
                    continue;
                }
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

fn entity(name: []const u8, buf: *[4]u8) ?[]const u8 {
    const predefined = [_]struct { []const u8, []const u8 }{
        .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" },
    };
    for (predefined) |p| {
        if (std.mem.eql(u8, name, p[0])) return p[1];
    }
    if (name.len < 2 or name[0] != '#') return null;
    const code = if (name[1] == 'x')
        std.fmt.parseInt(u21, name[2..], 16) catch return null
    else
        std.fmt.parseInt(u21, name[1..], 10) catch return null;
    const len = std.unicode.utf8Encode(code, buf) catch return null;
    return buf[0..len];
}

const spec_xml =
    \\<?xml version="1.0"?>
    \\<snapshot>
    \\  <type>single</type>
    \\  <num>2</num>
    \\  <date>2026-02-07 13:55:10</date>
    \\  <uid>1000</uid>
    \\  <description>Stable v1.0.0</description>
    \\  <cleanup>timeline</cleanup>
    \\</snapshot>
    \\
;

test "the spec's info.xml" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const info = (try parseInfo(arena.allocator(), spec_xml)).?;
    try testing.expectEqual(@as(u32, 2), info.num);
    try testing.expectEqual(Kind.single, info.kind);
    try testing.expectEqual(@as(i64, 1770472510), info.date);
    try testing.expectEqualStrings("Stable v1.0.0", info.description.?);
    try testing.expectEqual(@as(?u32, null), info.pre_num);
}

fn wrap(arena: Allocator, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "<?xml version=\"1.0\"?>\n<snapshot>{s}</snapshot>\n", .{body});
}

const valid_core = "<type>single</type><num>2</num><date>2026-02-07 13:55:10</date>";

test "entities" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml = try wrap(a, valid_core ++ "<description>a &amp; b &lt;c&gt; &quot;d&quot; &apos;e&apos; &#65;&#x42;</description>");
    const info = (try parseInfo(a, xml)).?;
    try testing.expectEqualStrings("a & b <c> \"d\" 'e' AB", info.description.?);
}

test "post snapshots" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml = try wrap(a, "<type>post</type><num>4</num><pre_num>3</pre_num><date>2026-02-07 13:55:10</date>");
    const info = (try parseInfo(a, xml)).?;
    try testing.expectEqual(Kind.post, info.kind);
    try testing.expectEqual(@as(?u32, 3), info.pre_num);
    try testing.expectEqual(@as(?[]const u8, null), info.description);
}

test "userdata is ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml = try wrap(a, "<userdata><key>num</key><value>9</value><description>no</description></userdata>" ++
        valid_core ++ "<description>yes</description>");
    const info = (try parseInfo(a, xml)).?;
    try testing.expectEqual(@as(u32, 2), info.num);
    try testing.expectEqualStrings("yes", info.description.?);
}

test "empty descriptions are null" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "<description></description>", "<description/>" }) |d| {
        const info = (try parseInfo(a, try wrap(a, valid_core ++ d))).?;
        try testing.expectEqual(@as(?[]const u8, null), info.description);
    }
}

test "invalid metadata" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bodies = [_][]const u8{
        "<type>single</type><date>2026-02-07 13:55:10</date>",
        "<type>single</type><num>x</num><date>2026-02-07 13:55:10</date>",
        "<type>single</type><num>2</num>",
        "<type>single</type><num>2</num><date>garbage</date>",
        "<type>other</type><num>2</num><date>2026-02-07 13:55:10</date>",
        "<num>2</num><date>2026-02-07 13:55:10</date>",
    };
    for (bodies) |body| {
        try testing.expectEqual(@as(?Info, null), try parseInfo(a, try wrap(a, body)));
    }
}

test "fuzz: info.xml gives a snapshot with a date snapper can write, or none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzInfo, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzInfo(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        "<?xml version=\"1.0\"?>",
        "<snapshot>",
        "</snapshot>",
        "<type>single</type>",
        "<type>pre</type>",
        "<type>post</type>",
        "<num>12</num>",
        "<num>99999999999</num>",
        "<pre_num>3</pre_num>",
        "<date>2026-01-01 10:00:00</date>",
        "<date>0000-01-01 00:00:00</date>",
        "<date>9999-12-31 23:59:59</date>",
        "<date>2026-02-30 10:00:00</date>",
        "<description>a &amp; b &#x41;&#65;&#xFFFFFF;&#55296;&bogus;</description>",
        "<description>&;&#;&#x;</description>",
        "<description>",
        "<!-- c -->",
        "<!-- ",
        "&",
        "<",
    });

    const info = (try parseInfo(arena, text)) orelse return;
    try testing.expect(info.date >= time.parseUtc("0000-01-01 00:00:00").?);
    try testing.expect(info.date <= time.parseUtc("9999-12-31 23:59:59").?);
}

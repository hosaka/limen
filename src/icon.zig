const std = @import("std");

pub const Depth = enum { truecolor, ansi256 };

const Rgb = [3]u8;

const pixels = [16]*const [16]u8{
    "       ##       ",
    "      #aa#      ",
    "      #aa#.     ",
    "    ###aa#.     ",
    "   #bb#aa#.     ",
    "   #bb#aa#####  ",
    " ###bb#aaaaaaa# ",
    "#cc#bb#aaaaaaa#.",
    "#cc#bb########..",
    "#cc#bbbbbbb#... ",
    "#cc#bbbbbbb#.   ",
    "#cc########..   ",
    "#ccccccc#...    ",
    "#ccccccc#.      ",
    " #######..      ",
    "  .......       ",
};

const rows_per_frame = 8;
const shine: Rgb = .{ 0xf7, 0xfe, 0xe7 };
// The band only touches green pixels (x + y from 8 to 20) between 5.5 and 22.5, so the sweep starts and ends there.
const band_start: f32 = 6;
const band_step: f32 = 1.5;
const band_end: f32 = 22.5;
const reach: f32 = 2.5;
const peak_brightness: f32 = 0.85;
const brightness_falloff: f32 = 0.35;

fn baseColor(letter: u8) ?Rgb {
    return switch (letter) {
        '#' => .{ 0x00, 0x00, 0x00 },
        '.' => .{ 0xaa, 0xaa, 0xaa },
        'a' => .{ 0x4d, 0x7c, 0x0f },
        'b' => .{ 0x84, 0xcc, 0x16 },
        'c' => .{ 0xbe, 0xf2, 0x64 },
        else => null,
    };
}

fn pixelColor(x: usize, y: usize, band: ?f32) ?Rgb {
    const letter = pixels[y][x];
    const base = baseColor(letter) orelse return null;
    const position = band orelse return base;
    if (letter == '#' or letter == '.') return base;
    const distance = @abs(@as(f32, @floatFromInt(x + y)) - position);
    if (distance >= reach) return base;
    const t = @max(0, peak_brightness - brightness_falloff * distance);
    var out: Rgb = undefined;
    for (&out, base, shine) |*channel, from, to| {
        const f: f32 = @floatFromInt(from);
        const target: f32 = @floatFromInt(to);
        channel.* = @intFromFloat(@round(f + (target - f) * t));
    }
    return out;
}

pub fn shouldShow(stdout_tty: bool, stderr_tty: bool, no_color: ?[]const u8, term: ?[]const u8) bool {
    if (!stdout_tty or !stderr_tty) return false;
    if (no_color) |value| if (value.len != 0) return false;
    const name = term orelse return false;
    return !std.mem.eql(u8, name, "dumb");
}

pub fn fits(columns: u16, rows: u16) bool {
    return columns >= pixels[0].len and rows > rows_per_frame;
}

pub fn depth(colorterm: ?[]const u8) Depth {
    const value = colorterm orelse return .ansi256;
    if (std.mem.eql(u8, value, "truecolor") or std.mem.eql(u8, value, "24bit")) return .truecolor;
    return .ansi256;
}

fn cubeLevel(v: u8) u8 {
    if (v < 48) return 0;
    if (v < 115) return 1;
    return (v - 35) / 40;
}

fn xtermIndex(rgb: Rgb) u8 {
    return 16 + 36 * cubeLevel(rgb[0]) + 6 * cubeLevel(rgb[1]) + cubeLevel(rgb[2]);
}

fn writeColor(w: *std.Io.Writer, d: Depth, selector: u8, rgb: Rgb) std.Io.Writer.Error!void {
    switch (d) {
        .truecolor => try w.print("{d};2;{d};{d};{d}", .{ selector, rgb[0], rgb[1], rgb[2] }),
        .ansi256 => try w.print("{d};5;{d}", .{ selector, xtermIndex(rgb) }),
    }
}

fn writeCell(w: *std.Io.Writer, d: Depth, top: ?Rgb, bottom: ?Rgb) std.Io.Writer.Error!void {
    if (top == null and bottom == null) return w.writeAll(" ");
    try w.writeAll("\x1b[");
    if (top) |rgb| try writeColor(w, d, 38, rgb);
    if (top != null and bottom != null) {
        try w.writeAll(";");
        try writeColor(w, d, 48, bottom.?);
    } else if (bottom) |rgb| {
        try writeColor(w, d, 38, rgb);
    }
    try w.writeAll(if (top != null) "m▀\x1b[0m" else "m▄\x1b[0m");
}

pub fn writeFrame(w: *std.Io.Writer, d: Depth, band: ?f32) std.Io.Writer.Error!void {
    for (0..rows_per_frame) |row| {
        for (0..pixels[0].len) |x| {
            try writeCell(w, d, pixelColor(x, 2 * row, band), pixelColor(x, 2 * row + 1, band));
        }
        try w.writeAll("\n");
    }
}

const rewind = std.fmt.comptimePrint("\x1b[{d}A", .{rows_per_frame});

// Each frame is flushed on its own so the animation shows as it is drawn instead of all at once.
pub fn play(w: *std.Io.Writer, io: std.Io, d: Depth, frame_delay: std.Io.Duration) !void {
    try writeFrame(w, d, null);
    try w.flush();
    var band = band_start;
    while (band < band_end) : (band += band_step) {
        try std.Io.sleep(io, frame_delay, .awake);
        try w.writeAll(rewind);
        try writeFrame(w, d, band);
        try w.flush();
    }
    try w.writeAll(rewind);
    try writeFrame(w, d, null);
    try w.writeAll("\n");
    try w.flush();
}

test "the grid matches the SVG" {
    const svg = @embedFile("limen_icon_16_svg");
    var cells: [16][16]u8 = @splat(@splat(' '));
    var rest: []const u8 = svg;
    const fill_tag = "<path fill=\"#";
    while (std.mem.find(u8, rest, fill_tag)) |at| {
        rest = rest[at + fill_tag.len ..];
        const rgb: Rgb = .{
            try std.fmt.parseInt(u8, rest[0..2], 16),
            try std.fmt.parseInt(u8, rest[2..4], 16),
            try std.fmt.parseInt(u8, rest[4..6], 16),
        };
        const letter = for ("#.abc") |candidate| {
            if (std.mem.eql(u8, &baseColor(candidate).?, &rgb)) break candidate;
        } else return error.UnknownFill;
        const d_start = std.mem.find(u8, rest, "d=\"").? + 3;
        const d_end = std.mem.findPos(u8, rest, d_start, "\"").?;
        var segments = std.mem.tokenizeScalar(u8, rest[d_start..d_end], 'M');
        while (segments.next()) |segment| {
            const space = std.mem.find(u8, segment, " ").?;
            const h = std.mem.find(u8, segment, "h").?;
            const v = std.mem.find(u8, segment, "v").?;
            const x = try std.fmt.parseInt(usize, segment[0..space], 10);
            const y = try std.fmt.parseInt(usize, segment[space + 1 .. h], 10);
            const w = try std.fmt.parseInt(usize, segment[h + 1 .. v], 10);
            for (x..x + w) |column| cells[y][column] = letter;
        }
        rest = rest[d_end..];
    }
    for (pixels, cells) |expected, actual| try std.testing.expectEqualStrings(expected, &actual);
}

test "the icon shows only on a color terminal on both streams" {
    try std.testing.expect(shouldShow(true, true, null, "xterm-256color"));
    try std.testing.expect(!shouldShow(false, true, null, "xterm"));
    try std.testing.expect(!shouldShow(true, false, null, "xterm"));
    try std.testing.expect(!shouldShow(true, true, "1", "xterm"));
    try std.testing.expect(shouldShow(true, true, "", "xterm"));
    try std.testing.expect(!shouldShow(true, true, null, "dumb"));
    try std.testing.expect(!shouldShow(true, true, null, null));
}

test "the icon needs a terminal of at least 16 columns and 9 rows" {
    try std.testing.expect(fits(16, 9));
    try std.testing.expect(fits(80, 24));
    try std.testing.expect(!fits(15, 24));
    try std.testing.expect(!fits(80, 8));
    try std.testing.expect(!fits(0, 0));
}

test "truecolor needs COLORTERM to say so" {
    try std.testing.expectEqual(Depth.truecolor, depth("truecolor"));
    try std.testing.expectEqual(Depth.truecolor, depth("24bit"));
    try std.testing.expectEqual(Depth.ansi256, depth(null));
    try std.testing.expectEqual(Depth.ansi256, depth(""));
    try std.testing.expectEqual(Depth.ansi256, depth("xterm"));
}

test "the shimmer brightens green pixels near the band and leaves outlines alone" {
    try std.testing.expectEqual(Rgb{ 238, 252, 211 }, pixelColor(1, 7, 8).?);
    try std.testing.expectEqual(Rgb{ 199, 244, 120 }, pixelColor(1, 7, 10).?);
    try std.testing.expectEqual(Rgb{ 190, 242, 100 }, pixelColor(1, 7, 11).?);
    try std.testing.expectEqual(Rgb{ 0, 0, 0 }, pixelColor(0, 7, 7).?);
    try std.testing.expectEqual(Rgb{ 0, 0, 0 }, pixelColor(0, 7, null).?);
}

test "colors map to the xterm-256 cube" {
    try std.testing.expectEqual(@as(u8, 16), xtermIndex(.{ 0, 0, 0 }));
    try std.testing.expectEqual(@as(u8, 145), xtermIndex(.{ 170, 170, 170 }));
    try std.testing.expectEqual(@as(u8, 155), xtermIndex(.{ 190, 242, 100 }));
}

test "the first line of the still frame" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeFrame(&out.writer, .truecolor, null);
    const expected = "      \x1b[38;2;0;0;0m▄\x1b[0m" ++
        "\x1b[38;2;0;0;0;48;2;77;124;15m▀\x1b[0m" ++
        "\x1b[38;2;0;0;0;48;2;77;124;15m▀\x1b[0m" ++
        "\x1b[38;2;0;0;0m▄\x1b[0m      \n";
    try std.testing.expect(std.mem.startsWith(u8, out.written(), expected));

    out.clearRetainingCapacity();
    try writeFrame(&out.writer, .ansi256, null);
    const expected_256 = "      \x1b[38;5;16m▄\x1b[0m" ++
        "\x1b[38;5;16;48;5;64m▀\x1b[0m" ++
        "\x1b[38;5;16;48;5;64m▀\x1b[0m" ++
        "\x1b[38;5;16m▄\x1b[0m      \n";
    try std.testing.expect(std.mem.startsWith(u8, out.written(), expected_256));
}

test "play draws the still icon, 11 frames and the still icon again" {
    var still: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer still.deinit();
    try writeFrame(&still.writer, .truecolor, null);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try play(&out.writer, std.testing.io, .truecolor, .fromMilliseconds(0));

    const written = out.written();
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, written, rewind));
    try std.testing.expect(std.mem.startsWith(u8, written, still.written()));
    const closing = try std.mem.concat(std.testing.allocator, u8, &.{ still.written(), "\n" });
    defer std.testing.allocator.free(closing);
    try std.testing.expect(std.mem.endsWith(u8, written, closing));
}

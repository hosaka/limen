const std = @import("std");
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");

const seconds_per_day = 86400;

pub fn formatLocal(w: *std.Io.Writer, unix: i64, tz: ?*const std.tz.Tz) std.Io.Writer.Error!void {
    const offset: i64 = if (tz) |zone| offsetAt(zone, unix) else 0;
    const local: u64 = @intCast(@max(unix + offset, 0));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = local };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    });
    if (tz == null) try w.writeAll(" UTC");
}

fn offsetAt(tz: *const std.tz.Tz, unix: i64) i64 {
    const transitions = tz.transitions;
    if (transitions.len == 0 or unix >= transitions[transitions.len - 1].ts) {
        if (tz.footer) |footer| {
            if (footerOffset(footer, unix)) |offset| return offset;
        }
        if (transitions.len == 0) return tz.timetypes[0].offset;
        return transitions[transitions.len - 1].timetype.offset;
    }
    var current = &tz.timetypes[0];
    for (transitions) |transition| {
        if (transition.ts > unix) break;
        current = transition.timetype;
    }
    return current.offset;
}

const Rule = struct {
    day: union(enum) {
        julian: i64,
        zero_based: i64,
        month_week_day: struct { month: i64, week: i64, weekday: i64 },
    },
    time: i64 = 2 * 3600,

    fn localSeconds(rule: Rule, year: i64) i64 {
        const january_first = daysFromCivil(year, 1, 1);
        const day = switch (rule.day) {
            .julian => |n| january_first + n - 1 + @intFromBool(isLeap(year) and n >= 60),
            .zero_based => |n| january_first + n,
            .month_week_day => |d| monthWeekDay(year, d.month, d.week, d.weekday),
        };
        return day * seconds_per_day + rule.time;
    }

    fn monthWeekDay(year: i64, month: i64, week: i64, weekday: i64) i64 {
        const first = daysFromCivil(year, month, 1);
        const first_weekday = @mod(first + 4, 7);
        var day = first + @mod(weekday - first_weekday, 7) + (week - 1) * 7;
        const next_month_first = if (month == 12) daysFromCivil(year + 1, 1, 1) else daysFromCivil(year, month + 1, 1);
        while (day >= next_month_first) day -= 7;
        return day;
    }
};

fn isLeap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

const FooterParser = struct {
    text: []const u8,
    pos: usize = 0,

    fn atEnd(p: *const FooterParser) bool {
        return p.pos == p.text.len;
    }

    fn peek(p: *const FooterParser) ?u8 {
        return if (p.atEnd()) null else p.text[p.pos];
    }

    fn eat(p: *FooterParser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    fn name(p: *FooterParser) bool {
        const start = p.pos;
        if (p.eat('<')) {
            const first = p.pos;
            while (p.peek()) |c| : (p.pos += 1) {
                if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-') break;
            }
            return p.pos - first >= 3 and p.eat('>');
        }
        while (p.peek()) |c| : (p.pos += 1) {
            if (!std.ascii.isAlphabetic(c)) break;
        }
        return p.pos - start >= 3;
    }

    fn number(p: *FooterParser, max: i64) ?i64 {
        const start = p.pos;
        var value: i64 = 0;
        while (p.peek()) |c| : (p.pos += 1) {
            if (c < '0' or c > '9') break;
            value = value * 10 + (c - '0');
            if (value > max) return null;
        }
        return if (p.pos == start) null else value;
    }

    // [+|-]hh[:mm[:ss]] in seconds, as written.
    fn clock(p: *FooterParser, max_hours: i64) ?i64 {
        const negative = p.eat('-');
        if (!negative) _ = p.eat('+');
        var seconds = (p.number(max_hours) orelse return null) * 3600;
        if (p.eat(':')) {
            seconds += (p.number(59) orelse return null) * 60;
            if (p.eat(':')) seconds += p.number(59) orelse return null;
        }
        return if (negative) -seconds else seconds;
    }

    fn rule(p: *FooterParser) ?Rule {
        var result: Rule = undefined;
        if (p.eat('M')) {
            const month = p.number(12) orelse return null;
            if (month < 1 or !p.eat('.')) return null;
            const week = p.number(5) orelse return null;
            if (week < 1 or !p.eat('.')) return null;
            const weekday = p.number(6) orelse return null;
            result = .{ .day = .{ .month_week_day = .{ .month = month, .week = week, .weekday = weekday } } };
        } else if (p.eat('J')) {
            const day = p.number(365) orelse return null;
            if (day < 1) return null;
            result = .{ .day = .{ .julian = day } };
        } else {
            result = .{ .day = .{ .zero_based = p.number(365) orelse return null } };
        }
        if (p.eat('/')) result.time = p.clock(167) orelse return null;
        return result;
    }
};

// POSIX TZ offsets are the value added to local time to get UTC, so the footer's sign is the opposite of utoff
// (RFC 8536 section 3.3).
fn footerOffset(footer: []const u8, unix: i64) ?i64 {
    var p: FooterParser = .{ .text = footer };
    if (!p.name()) return null;
    const standard = -(p.clock(24) orelse return null);
    if (p.atEnd()) return standard;
    if (!p.name()) return null;
    const daylight = if (p.peek() == ',') standard + 3600 else -(p.clock(24) orelse return null);
    if (!p.eat(',')) return null;
    const start = p.rule() orelse return null;
    if (!p.eat(',')) return null;
    const end = p.rule() orelse return null;
    if (!p.atEnd()) return null;

    const local_days: u47 = @intCast(@divFloor(@max(unix + standard, 0), seconds_per_day));
    const year: i64 = (std.time.epoch.EpochDay{ .day = local_days }).calculateYearDay().year;
    const start_utc = start.localSeconds(year) - standard;
    const end_utc = end.localSeconds(year) - daylight;
    const in_daylight = if (start_utc < end_utc)
        unix >= start_utc and unix < end_utc
    else
        unix >= start_utc or unix < end_utc;
    return if (in_daylight) daylight else standard;
}

pub fn loadTestZone(allocator: std.mem.Allocator, path: []const u8) !std.tz.Tz {
    const file = try std.Io.Dir.cwd().openFile(testing.io, path, .{});
    defer file.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);
    return std.tz.Tz.parse(allocator, &reader.interface);
}

pub fn parseUtc(text: []const u8) ?i64 {
    if (text.len != "YYYY-MM-DD HH:MM:SS".len) return null;
    if (text[4] != '-' or text[7] != '-' or text[10] != ' ' or text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59) return null;
    const epoch_year: std.time.epoch.Year = @intCast(year);
    const month_enum: std.time.epoch.Month = @fromBackingInt(@intCast(month));
    if (day < 1 or day > std.time.epoch.getDaysInMonth(epoch_year, month_enum)) return null;
    const days = daysFromCivil(year, month, day);
    return days * seconds_per_day + hour * 3600 + minute * 60 + second;
}

fn digits(text: []const u8) ?i64 {
    var value: i64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

// Howard Hinnant's days_from_civil, with March as the first month of the shifted year.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const shifted_month = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

test "UTC dates" {
    try testing.expectEqual(@as(?i64, 0), parseUtc("1970-01-01 00:00:00"));
    try testing.expectEqual(@as(?i64, 1770472510), parseUtc("2026-02-07 13:55:10"));
    try testing.expect(parseUtc("2028-02-29 00:00:00") != null);
    try testing.expectEqual(@as(?i64, null), parseUtc("2026-02-29 00:00:00"));
    try testing.expectEqual(@as(?i64, null), parseUtc("2026-13-01 00:00:00"));
    try testing.expectEqual(@as(?i64, null), parseUtc("2026-02-07"));
    try testing.expectEqual(@as(?i64, null), parseUtc("2026-02-07T13:55:10"));
}

test "local time" {
    var zone = try loadTestZone(testing.allocator, @import("build_options").testdata_dir ++ "/tz/Asia-Tokyo");
    defer zone.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try formatLocal(&out.writer, 1796697420, &zone);
    try testing.expectEqualStrings("2026-12-08 11:37", out.written());
    out.clearRetainingCapacity();
    try formatLocal(&out.writer, 1796697420, null);
    try testing.expectEqualStrings("2026-12-08 02:37 UTC", out.written());
}

fn expectLocal(zone: *const std.tz.Tz, unix_text: []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try formatLocal(&out.writer, parseUtc(unix_text).?, zone);
    try testing.expectEqualStrings(expected, out.written());
}

test "a slim zone follows its footer" {
    var zone = try loadTestZone(testing.allocator, @import("build_options").testdata_dir ++ "/tz/Europe-Berlin-slim");
    defer zone.deinit();
    try expectLocal(&zone, "2026-07-01 12:00:00", "2026-07-01 14:00");
    try expectLocal(&zone, "2026-12-08 02:37:00", "2026-12-08 03:37");
    try expectLocal(&zone, "2026-03-29 00:59:00", "2026-03-29 01:59");
    try expectLocal(&zone, "2026-03-29 01:00:00", "2026-03-29 03:00");
    try expectLocal(&zone, "2026-10-25 00:59:00", "2026-10-25 02:59");
    try expectLocal(&zone, "2026-10-25 01:00:00", "2026-10-25 02:00");
}

test "footer rules" {
    const at = struct {
        fn utc(text: []const u8) i64 {
            return parseUtc(text).?;
        }
    }.utc;
    const aus = "AEST-10AEDT,M10.1.0,M4.1.0/3";
    try testing.expectEqual(@as(?i64, 39600), footerOffset(aus, at("2026-01-15 00:00:00")));
    try testing.expectEqual(@as(?i64, 36000), footerOffset(aus, at("2026-07-01 00:00:00")));
    try testing.expectEqual(@as(?i64, 32400), footerOffset("JST-9", at("2026-07-01 00:00:00")));
    try testing.expectEqual(@as(?i64, -3600), footerOffset("<-02>2<-01>,M3.5.0/-1,M10.5.0/0", at("2026-07-01 00:00:00")));
    const dublin = "IST-1GMT0,M10.5.0,M3.5.0/1";
    try testing.expectEqual(@as(?i64, 3600), footerOffset(dublin, at("2026-07-01 00:00:00")));
    try testing.expectEqual(@as(?i64, 0), footerOffset(dublin, at("2026-12-01 00:00:00")));
    const julian = "XST-1XDT,J60/0,J300/0";
    try testing.expectEqual(@as(?i64, 3600), footerOffset(julian, at("2028-02-29 22:59:59")));
    try testing.expectEqual(@as(?i64, 7200), footerOffset(julian, at("2028-02-29 23:00:00")));
    const zero_based = "XST-1XDT,59/0,299/0";
    try testing.expectEqual(@as(?i64, 3600), footerOffset(zero_based, at("2028-02-28 22:59:59")));
    try testing.expectEqual(@as(?i64, 7200), footerOffset(zero_based, at("2028-02-28 23:00:00")));
    try testing.expectEqual(@as(?i64, null), footerOffset("garbage", at("2026-07-01 00:00:00")));
    try testing.expectEqual(@as(?i64, null), footerOffset("CET-1CEST,M3.5", at("2026-07-01 00:00:00")));
}

test "footer zone names" {
    const t = 1782864000;
    try testing.expectEqual(@as(?i64, 12600), footerOffset("<+0330>-3:30", t));
    try testing.expectEqual(@as(?i64, -10800), footerOffset("<-03>3", t));
    try testing.expectEqual(@as(?i64, 10800), footerOffset("<+03>-3", t));
    try testing.expectEqual(@as(?i64, null), footerOffset("<ab>1", t));
    try testing.expectEqual(@as(?i64, null), footerOffset("<a b>1", t));
    try testing.expectEqual(@as(?i64, null), footerOffset("<+03-3", t));
    try testing.expectEqual(@as(?i64, null), footerOffset("<>1", t));
    try testing.expectEqual(@as(?i64, null), footerOffset("AB1", t));
}

test "before the first transition, time type 0 applies" {
    var timetypes = [_]std.tz.Timetype{
        .{ .offset = 7200, .flags = 1, .name_data = "XDT\x00\x00\x00".* },
        .{ .offset = 3600, .flags = 0, .name_data = "XST\x00\x00\x00".* },
    };
    const transitions = [_]std.tz.Transition{.{ .ts = 1000, .timetype = &timetypes[1] }};
    const zone: std.tz.Tz = .{
        .allocator = testing.allocator,
        .transitions = &transitions,
        .timetypes = &timetypes,
        .leapseconds = &.{},
        .footer = null,
    };
    try testing.expectEqual(@as(i64, 7200), offsetAt(&zone, 999));
    try testing.expectEqual(@as(i64, 3600), offsetAt(&zone, 1000));
}

test "after the last transition, the footer applies, or the last transition's type when the footer cannot be parsed" {
    var timetypes = [_]std.tz.Timetype{
        .{ .offset = 7200, .flags = 0, .name_data = "XST\x00\x00\x00".* },
        .{ .offset = 3600, .flags = 0, .name_data = "YST\x00\x00\x00".* },
    };
    const transitions = [_]std.tz.Transition{.{ .ts = 1000, .timetype = &timetypes[1] }};
    var zone: std.tz.Tz = .{
        .allocator = testing.allocator,
        .transitions = &transitions,
        .timetypes = &timetypes,
        .leapseconds = &.{},
        .footer = "JST-9",
    };
    try testing.expectEqual(@as(i64, 32400), offsetAt(&zone, 2000));
    try testing.expectEqual(@as(i64, 32400), offsetAt(&zone, 1000));
    try testing.expectEqual(@as(i64, 7200), offsetAt(&zone, 999));
    const unusable = [_]?[]const u8{ "garbage", "CET-1CEST,M3.5", null };
    for (unusable) |footer| {
        zone.footer = footer;
        try testing.expectEqual(@as(i64, 3600), offsetAt(&zone, 2000));
    }
}

test "fuzz: snapper dates print back and any zone prints a date" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzTime, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzTime(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var date_buf: [19]u8 = undefined;
    const structured = smith.value(bool);
    const text = if (structured) drawStructuredDate(smith, &date_buf) else drawRandomDate(smith, &date_buf);
    const parsed = parseUtc(text);
    if (structured) try testing.expect(parsed != null);

    const zone = if (smith.value(bool)) try drawZone(smith, arena) else null;

    // Years before 1970 are clamped to the epoch by formatLocal.
    const unix = parsed orelse return;
    if (std.mem.order(u8, text[0..4], "1970") != .lt) {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatLocal(&w, unix, null);
        try testing.expectEqualStrings(text[0..16] ++ " UTC", w.buffered());
    }
    if (zone) |z| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatLocal(&w, unix, &z);
    }
}

fn drawStructuredDate(smith: *testing.Smith, buf: *[19]u8) []const u8 {
    const year = smith.valueRangeAtMost(u16, 0, 9999);
    const month = smith.valueRangeAtMost(u4, 1, 12);
    const days = std.time.epoch.getDaysInMonth(year, @fromBackingInt(month));
    const day = smith.valueRangeAtMost(u8, 1, days);
    const hour = smith.valueRangeAtMost(u8, 0, 23);
    const minute = smith.valueRangeAtMost(u8, 0, 59);
    const second = smith.valueRangeAtMost(u8, 0, 59);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        year, month, day, hour, minute, second,
    }) catch unreachable;
}

fn drawRandomDate(smith: *testing.Smith, buf: *[19]u8) []const u8 {
    const alphabet = "0123456789-: ";
    for (buf) |*c| c.* = alphabet[smith.index(alphabet.len)];
    if (smith.value(bool)) {
        for ([_]usize{ 4, 7 }) |at| buf[at] = '-';
        buf[10] = ' ';
        for ([_]usize{ 13, 16 }) |at| buf[at] = ':';
    }
    return buf;
}

fn drawZone(smith: *testing.Smith, arena: std.mem.Allocator) !std.tz.Tz {
    const timetypes = try arena.alloc(std.tz.Timetype, smith.valueRangeAtMost(u8, 1, 4));
    for (timetypes) |*timetype| timetype.* = .{
        .offset = smith.valueRangeAtMost(i32, std.math.minInt(i32) + 1, std.math.maxInt(i32)),
        .flags = smith.value(u8),
        .name_data = "XXX\x00\x00\x00".*,
    };

    const first_ts = parseUtc("0000-01-01 00:00:00").?;
    const last_ts = parseUtc("9999-12-31 23:59:59").?;
    const transitions = try arena.alloc(std.tz.Transition, smith.valueRangeAtMost(u8, 0, 4));
    for (transitions) |*transition| transition.* = .{
        .ts = smith.valueRangeAtMost(i64, first_ts, last_ts),
        .timetype = &timetypes[smith.index(timetypes.len)],
    };
    std.mem.sort(std.tz.Transition, transitions, {}, struct {
        fn lessThan(_: void, a: std.tz.Transition, b: std.tz.Transition) bool {
            return a.ts < b.ts;
        }
    }.lessThan);

    return .{
        .allocator = arena,
        .transitions = transitions,
        .timetypes = timetypes,
        .leapseconds = &.{},
        .footer = try drawFooter(smith, arena),
    };
}

fn drawFooter(smith: *testing.Smith, arena: std.mem.Allocator) !?[]const u8 {
    const known = [_][]const u8{
        "UTC0",
        "EST5EDT,M3.2.0,M11.1.0",
        "CET-1CEST,M3.5.0,M10.5.0/3",
        "<+0330>-3:30",
        "<-03>3",
        "IST-2IDT,M3.4.4/26,M10.5.0",
        "XXX3YYY,J60/2,300/25",
        "AAA-24BBB,0/0,J365/25",
    };
    switch (smith.index(3)) {
        0 => return null,
        1 => return known[smith.index(known.len)],
        else => {
            const alphabet = "<>+-:,./0123456789ABCDEFGHJMNOPSTUVWXYZ";
            const footer = try arena.alloc(u8, smith.valueRangeAtMost(u8, 0, 40));
            for (footer) |*c| c.* = alphabet[smith.index(alphabet.len)];
            return footer;
        },
    }
}

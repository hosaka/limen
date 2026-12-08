const std = @import("std");
const testing = std.testing;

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

// Transitions after the last stored one (a POSIX TZ footer in slim files) are not evaluated: the last transition's
// offset applies.
fn offsetAt(tz: *const std.tz.Tz, unix: i64) i64 {
    var current: ?*const std.tz.Timetype = null;
    for (tz.transitions) |transition| {
        if (transition.ts > unix) break;
        current = transition.timetype;
    }
    if (current) |timetype| return timetype.offset;
    for (tz.timetypes) |timetype| {
        if (!timetype.isDst()) return timetype.offset;
    }
    return tz.timetypes[0].offset;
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

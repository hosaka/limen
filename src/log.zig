const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const epoch = std.time.epoch;
const testing = std.testing;

pub const path = "var/log/limen.log";

pub fn formatLine(w: *Io.Writer, unix_seconds: i64, command: []const u8, outcome: []const u8) Io.Writer.Error!void {
    const epoch_seconds: epoch.EpochSeconds = .{ .secs = @intCast(unix_seconds) };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z {s}: ", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        command,
    });
    for (outcome) |c| try w.writeByte(if (c == '\n') ' ' else c);
    try w.writeByte('\n');
}

pub fn append(io: Io, root: Dir, line: []const u8) !void {
    const file = try root.createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    try file.writePositionalAll(io, line, try file.length(io));
}

fn expectLine(expected: []const u8, unix_seconds: i64, command: []const u8, outcome: []const u8) !void {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try formatLine(&w, unix_seconds, command, outcome);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "formatLine" {
    try expectLine("2026-12-08T02:37:05Z sync: limine.conf unchanged\n", 1796697425, "sync", "limine.conf unchanged");
    try expectLine("1970-01-01T00:00:00Z kernel-hook: a b\n", 0, "kernel-hook", "a\nb");
}

test "append adds lines at the end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "var/log");
    try append(io, tmp.dir, "one\n");
    try append(io, tmp.dir, "two\n");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("one\ntwo\n", try tmp.dir.readFile(io, path, &buf));
}

test "append without var/log fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, append(testing.io, tmp.dir, "x\n"));
}

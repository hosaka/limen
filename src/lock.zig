const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const testing = std.testing;

pub const path = "run/limen.lock";

const retry_interval: Io.Duration = .fromMilliseconds(100);

pub fn acquire(io: Io, root: Dir, timeout: Io.Duration) !Io.File {
    const file = try root.createFile(io, path, .{ .truncate = false });
    errdefer file.close(io);
    const start = Io.Clock.awake.now(io);
    while (!try file.tryLock(io, .exclusive)) {
        if (start.untilNow(io, .awake).nanoseconds >= timeout.nanoseconds) return error.LockTimeout;
        try io.sleep(retry_interval, .awake);
    }
    return file;
}

test "a second acquire times out while the first holds the lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDir(io, "run", .default_dir);
    const first = try acquire(io, tmp.dir, .fromSeconds(1));
    try testing.expectError(error.LockTimeout, acquire(io, tmp.dir, .fromMilliseconds(300)));
    first.close(io);
    const again = try acquire(io, tmp.dir, .fromSeconds(1));
    again.close(io);
}

test "acquire without run/ fails at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, acquire(testing.io, tmp.dir, .fromSeconds(1)));
}

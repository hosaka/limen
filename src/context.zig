const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const snapshots = @import("snapshots.zig");
const esp_files = @import("esp.zig");

pub const Exit = enum(u8) { ok = 0, failure = 1, usage = 2 };
pub const Mode = enum { interactive, hook, plugin };

pub const Context = struct {
    io: Io,
    arena: Allocator,
    root: Dir,
    root_display: []const u8,
    config: Config,
    dry_run: bool,
    verbose: bool,
    out: *Io.Writer,
    err: *Io.Writer,
    lock_timeout: Io.Duration = .fromSeconds(60),
    running_cmdline: ?[]const u8 = null,
    osrelease: ?[]const u8 = null,
    live: ?snapshots.Live = null,
    space_override: ?esp_files.Space = null,
    privileged: bool = true,
    quiet_invalid: []const u32 = &.{},
};

pub const Outcome = struct {
    text: []const u8 = "",

    // The stderr message and the log outcome share this one formatting so they cannot drift.
    pub fn fail(self: *Outcome, ctx: *const Context, comptime fmt: []const u8, args: anytype) Exit {
        const message = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        ctx.err.print("limen: {s}\n", .{message}) catch {};
        self.text = std.fmt.allocPrint(ctx.arena, "error: {s}", .{message}) catch "error: out of memory";
        return .failure;
    }

    /// Ends a run that does not apply. Other commands fail; the snapper plugin exits 0 and leaves the reason to the
    /// log, because snapper shows none of its output and reports a non-zero exit as a failed snapper command.
    pub fn refuse(self: *Outcome, ctx: *const Context, mode: Mode, comptime fmt: []const u8, args: anytype) Exit {
        if (mode != .plugin) return self.fail(ctx, fmt, args);
        self.text = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        return .ok;
    }
};

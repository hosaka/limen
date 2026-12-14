const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const snapshots = @import("snapshots.zig");
const esp_files = @import("esp.zig");
const rollback = @import("rollback.zig");
const sign = @import("sign.zig");
const syslog = @import("syslog.zig");

pub const Exit = enum(u8) { ok = 0, failure = 1, usage = 2 };
pub const Mode = enum { interactive, hook, plugin };
/// What a rollback finds on the btrfs top level, given instead of mounting it.
pub const TopLevelOverride = struct { top: rollback.Top, dir: Dir };

pub const Confirm = union(enum) {
    /// --yes: go on without asking.
    yes,
    /// Ask, and read the answer from this terminal.
    ask: *Io.Reader,
    /// stdin is not a terminal and --yes was not given.
    no_terminal,
};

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
    top_level_override: ?TopLevelOverride = null,
    /// Whether an existing `snapshots_dir` is a btrfs subvolume, given instead of reading its inode number.
    snapshots_dir_subvolume_override: ?bool = null,
    privileged: bool = true,
    // Yes by default, because main always sets it and tests build contexts without a terminal to ask on.
    confirm: Confirm = .yes,
    syslog_socket: []const u8 = syslog.socket_path,
    /// Signs the Limine binaries that `secure_boot = yes` rewrites.
    signer: sign.Signer = .{},
    /// The `PATH` limen runs with, where sbctl is looked for.
    path_env: ?[]const u8 = null,
};

pub const Outcome = struct {
    text: []const u8 = "",

    const error_prefix = "error: ";

    // The stderr message and the log outcome share this one formatting so they cannot drift.
    pub fn fail(self: *Outcome, ctx: *const Context, comptime fmt: []const u8, args: anytype) Exit {
        const message = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        ctx.err.print("limen: {s}\n", .{message}) catch {};
        self.text = std.fmt.allocPrint(ctx.arena, error_prefix ++ "{s}", .{message}) catch error_prefix ++ "out of memory";
        return .failure;
    }

    /// Fails with `fmt`, keeping the failure already in `text` as its cause so the log names both.
    pub fn failWithCause(self: *Outcome, ctx: *const Context, comptime fmt: []const u8, args: anytype) Exit {
        const message = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
        ctx.err.print("limen: {s}\n", .{message}) catch {};
        const cause = if (std.mem.startsWith(u8, self.text, error_prefix)) self.text[error_prefix.len..] else self.text;
        self.text = std.fmt.allocPrint(ctx.arena, error_prefix ++ "{s}: {s}", .{ message, cause }) catch error_prefix ++ "out of memory";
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

test "failWithCause logs the earlier failure as the cause" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const ctx: Context = .{
        .io = std.testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_display = "",
        .config = .{},
        .dry_run = false,
        .verbose = false,
        .out = &out.writer,
        .err = &err.writer,
    };

    var outcome: Outcome = .{};
    _ = outcome.fail(&ctx, "could not write {s}", .{"/boot/limen/records/4"});
    try std.testing.expectEqual(Exit.failure, outcome.failWithCause(&ctx, "snapshot {d} was not captured", .{4}));
    try std.testing.expectEqualStrings("limen: could not write /boot/limen/records/4\nlimen: snapshot 4 was not captured\n", err.written());
    try std.testing.expectEqualStrings("error: snapshot 4 was not captured: could not write /boot/limen/records/4", outcome.text);

    var refused: Outcome = .{ .text = "snapshot support is not active" };
    _ = refused.failWithCause(&ctx, "x", .{});
    try std.testing.expectEqualStrings("error: x: snapshot support is not active", refused.text);
}

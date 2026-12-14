const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const test_support = @import("test_support.zig");
const fuzz_support = @import("fuzz_support.zig");
const reason = @import("reason.zig").reason;

/// `root_path` is the root's path as programs see it, empty for the running system.
pub const Request = struct { io: Io, arena: Allocator, root: Dir, root_path: []const u8, path_env: ?[]const u8, bytes: []const u8 };

/// `ok` is the signed image, `failed` says why there is none.
pub const Signed = union(enum) { ok: []const u8, failed: []const u8 };

pub const Signer = struct {
    context: ?*anyopaque = null,
    signFn: *const fn (context: ?*anyopaque, request: Request) Allocator.Error!Signed = sbctl,

    pub fn sign(self: Signer, request: Request) Allocator.Error!Signed {
        return self.signFn(self.context, request);
    }
};

/// Where sbctl is looked for when `PATH` is unset or empty, as it can be in package hooks.
pub const fallback_dirs = [_][]const u8{ "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" };

const work_dir = "run/limen-sign";
const unsigned_name = "unsigned.efi";
const signed_name = "signed.efi";
const output_limit = 64 * 1024;
const timeout_seconds = 60;
// A larger binary is no candidate for the next run (SPEC 6.4), so a larger copy is refused here.
const signed_limit = 16 * 1024 * 1024;

/// The path of the first executable `sbctl` in the absolute entries of `path_env`, or in `fallback_dirs` when
/// `path_env` is unset or empty, as seen from `root`.
pub fn findSbctl(io: Io, arena: Allocator, root: Dir, path_env: ?[]const u8) Allocator.Error!?[]const u8 {
    const path = path_env orelse "";
    if (path.len == 0) {
        for (fallback_dirs) |dir| if (try executableIn(io, arena, root, dir)) |found| return found;
        return null;
    }
    var entries = std.mem.splitScalar(u8, path, ':');
    while (entries.next()) |dir| {
        // A relative entry depends on the working directory, which a hook does not choose.
        if (!std.fs.path.isAbsolute(dir)) continue;
        if (try executableIn(io, arena, root, dir)) |found| return found;
    }
    return null;
}

fn executableIn(io: Io, arena: Allocator, root: Dir, dir: []const u8) Allocator.Error!?[]const u8 {
    const candidate = try std.fs.path.join(arena, &.{ dir, "sbctl" });
    root.access(io, std.mem.trimStart(u8, candidate, "/"), .{ .execute = true }) catch return null;
    return candidate;
}

/// Signs `request.bytes` with `sbctl sign -o`, never `-s`, so the temporary path stays out of sbctl's database.
pub fn sbctl(context: ?*anyopaque, request: Request) Allocator.Error!Signed {
    _ = context;
    const program = try findSbctl(request.io, request.arena, request.root, request.path_env) orelse
        return .{ .failed = "sbctl was not found" };
    const signed = signIn(request, program);
    request.root.deleteTree(request.io, work_dir) catch {};
    return signed;
}

fn signIn(request: Request, program: []const u8) Allocator.Error!Signed {
    const io = request.io;
    const arena = request.arena;
    const work_display = try std.fmt.allocPrint(arena, "{s}/{s}", .{ request.root_path, work_dir });
    request.root.deleteTree(io, work_dir) catch |err| return failed(arena, "could not clear {s}: {s}", .{ work_display, reason(err) });
    request.root.createDir(io, work_dir, .fromMode(0o700)) catch |err|
        return failed(arena, "could not create {s}: {s}", .{ work_display, reason(err) });
    var dir = request.root.openDir(io, work_dir, .{}) catch |err|
        return failed(arena, "could not open {s}: {s}", .{ work_display, reason(err) });
    defer dir.close(io);
    dir.writeFile(io, .{ .sub_path = unsigned_name, .data = request.bytes }) catch |err|
        return failed(arena, "could not write {s}/{s}: {s}", .{ work_display, unsigned_name, reason(err) });

    const signed_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ work_display, signed_name });
    const unsigned_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ work_display, unsigned_name });
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_seconds), .clock = .awake } };
    const result = std.process.run(arena, io, .{
        .argv = &.{ try std.mem.concat(arena, u8, &.{ request.root_path, program }), "sign", "-o", signed_path, unsigned_path },
        .stdout_limit = .limited(output_limit),
        .stderr_limit = .limited(output_limit),
        .timeout = timeout.toDeadline(io),
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => failed(arena, "it did not finish within {d} seconds", .{timeout_seconds}),
        error.StreamTooLong => failed(arena, "it wrote more than {d} KiB of output", .{output_limit / 1024}),
        else => failed(arena, "could not run {s}: {s}", .{ program, reason(err) }),
    };
    switch (result.term) {
        .exited => |code| if (code != 0) {
            const line = lastLine(result.stderr) orelse lastLine(result.stdout) orelse
                return failed(arena, "it exited with status {d}", .{code});
            return .{ .failed = line };
        },
        .signal, .stopped => |signal| return failed(arena, "it was stopped by signal {d}", .{@backingInt(signal)}),
        .unknown => |status| return failed(arena, "it ended with status {d}", .{status}),
    }
    const copy = dir.readFileAlloc(io, signed_name, arena, .limited(signed_limit + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed(arena, "could not read {s}: {s}", .{ signed_path, reason(err) }),
    };
    return .{ .ok = copy };
}

fn failed(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Signed {
    return .{ .failed = try std.fmt.allocPrint(arena, fmt, args) };
}

fn lastLine(output: []const u8) ?[]const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

fn tmpRootPath(arena: Allocator, tmp: *testing.TmpDir) ![]const u8 {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    return arena.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
}

fn writeScript(dir: Dir, path: []const u8, script: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = script, .flags = .{ .permissions = .executable_file } });
}

const stub_ok = "#!/bin/sh\n";

test "findSbctl takes the first PATH entry that holds sbctl" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScript(tmp.dir, "opt/a/sbctl", stub_ok);
    try writeScript(tmp.dir, "opt/b/sbctl", stub_ok);
    try tmp.dir.createDirPath(testing.io, "opt/empty");
    const found = try findSbctl(testing.io, arena, tmp.dir, "/opt/empty:/opt/b/:/opt/a");
    try testing.expectEqualStrings("/opt/b/sbctl", found.?);
}

test "findSbctl falls back to the usual directories without PATH" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScript(tmp.dir, "usr/bin/sbctl", stub_ok);
    for ([_]?[]const u8{ null, "" }) |path_env| {
        try testing.expectEqualStrings("/usr/bin/sbctl", (try findSbctl(testing.io, arena, tmp.dir, path_env)).?);
    }
    // A PATH that is set names the only places to look.
    try testing.expectEqual(@as(?[]const u8, null), try findSbctl(testing.io, arena, tmp.dir, "/opt"));
}

test "findSbctl skips relative PATH entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScript(tmp.dir, "bin/sbctl", stub_ok);
    try writeScript(tmp.dir, "usr/sbin/sbctl", stub_ok);
    try testing.expectEqual(@as(?[]const u8, null), try findSbctl(testing.io, arena, tmp.dir, "bin:./bin"));
    try testing.expectEqualStrings("/usr/sbin/sbctl", (try findSbctl(testing.io, arena, tmp.dir, "bin:/usr/sbin")).?);
}

fn signWithStub(arena: Allocator, tmp: *testing.TmpDir, script: []const u8, bytes: []const u8) !Signed {
    try writeScript(tmp.dir, "usr/bin/sbctl", script);
    try tmp.dir.createDirPath(testing.io, "run");
    const signer: Signer = .{};
    return signer.signFn(signer.context, .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_path = try tmpRootPath(arena, tmp),
        .path_env = null,
        .bytes = bytes,
    });
}

test "sbctl signs through a temporary directory and reads the copy back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The stub checks the arguments and the directory's mode, then appends SIG to a copy, as a signature stands in.
    const script =
        \\#!/bin/sh
        \\[ "$1" = sign ] && [ "$2" = -o ] && [ $# -eq 4 ] || { echo "bad arguments: $*" >&2; exit 2; }
        \\case "$3" in */run/limen-sign/signed.efi) ;; *) echo "bad output $3" >&2; exit 2;; esac
        \\case "$4" in */run/limen-sign/unsigned.efi) ;; *) echo "bad input $4" >&2; exit 2;; esac
        \\[ "$(stat -c %a "$(dirname "$4")")" = 700 ] || { echo "bad mode" >&2; exit 2; }
        \\cat "$4" > "$3" && printf SIG >> "$3"
        \\
    ;
    // A leftover of an interrupted run is replaced.
    try test_support.writeFile(tmp.dir, "run/limen-sign/leftover", "x");
    const signed = try signWithStub(arena, &tmp, script, "image");
    try testing.expectEqualStrings("imageSIG", signed.ok);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "run/limen-sign", .{}));
}

test "sbctl failure gives its last error line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = "#!/bin/sh\necho signing >&2\necho 'key not found' >&2\necho >&2\nexit 1\n";
    try testing.expectEqualStrings("key not found", (try signWithStub(arena, &tmp, script, "image")).failed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "run/limen-sign", .{}));

    const stdout_only = "#!/bin/sh\necho 'first'\necho 'not set up'\nexit 1\n";
    try testing.expectEqualStrings("not set up", (try signWithStub(arena, &tmp, stdout_only, "image")).failed);
    const silent = "#!/bin/sh\nexit 3\n";
    try testing.expectEqualStrings("it exited with status 3", (try signWithStub(arena, &tmp, silent, "image")).failed);
}

test "no sbctl gives sbctl was not found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "run");
    const result = try sbctl(null, .{
        .io = testing.io,
        .arena = arena,
        .root = tmp.dir,
        .root_path = try tmpRootPath(arena, &tmp),
        .path_env = "/usr/bin",
        .bytes = "image",
    });
    try testing.expectEqualStrings("sbctl was not found", result.failed);
}

test "fuzz: sbctl's last output line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.fuzz({}, fuzzLastLine, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzLastLine(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const output = fuzz_support.lines(smith, &buf, &.{ "", " ", "\t", "error: key not found", "  indented" });
    const blank = " \t\r\n";
    const after = if (lastLine(output)) |line| after: {
        try testing.expect(line.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
        try testing.expect(std.mem.indexOfScalar(u8, blank, line[0]) == null);
        try testing.expect(std.mem.indexOfScalar(u8, blank, line[line.len - 1]) == null);
        const start = @intFromPtr(line.ptr) - @intFromPtr(output.ptr);
        try testing.expect(start + line.len <= output.len);
        break :after output[start + line.len ..];
    } else output;
    // Only blank space follows the line, so no later line was skipped.
    for (after) |byte| try testing.expect(std.mem.indexOfScalar(u8, blank, byte) != null);
}

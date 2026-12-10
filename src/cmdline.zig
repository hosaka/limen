const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");

const rootflags_name = "rootflags";
const rootflags_prefix = rootflags_name ++ "=";
const subvol_prefix = "subvol=";
const subvolid_prefix = "subvolid=";

/// The kernel's isspace, which dracut shares. Its character table is Latin-1, so the no-break space 0xa0 counts,
/// even as a byte inside a UTF-8 character.
fn isSpace(c: u8) bool {
    return std.ascii.isWhitespace(c) or c == 0xa0;
}

const Tokens = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *Tokens) ?[]const u8 {
        while (self.pos < self.text.len and isSpace(self.text[self.pos])) self.pos += 1;
        if (self.pos == self.text.len) return null;
        const start = self.pos;
        var quoted = false;
        while (self.pos < self.text.len and (quoted or !isSpace(self.text[self.pos]))) : (self.pos += 1) {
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

/// A `rootflags` parameter cut around the flags dracut reads from it. dracut-getarg drops the quotes that open the
/// parameter and its value, and with them one quote at the parameter's end. A rewrite puts the new flags between
/// `head` and `tail`, so the quotes stay where dracut looks for them.
const Rootflags = struct { head: []const u8, flags: []const u8, tail: []const u8 };

const no_rootflags: Rootflags = .{ .head = rootflags_prefix, .flags = "", .tail = "" };

fn parseRootflags(token: []const u8) ?Rootflags {
    const quoted = std.mem.startsWith(u8, token, "\"");
    const unquoted = token[@intFromBool(quoted)..];
    if (!std.mem.startsWith(u8, unquoted, rootflags_name)) return null;
    const after = unquoted[rootflags_name.len..];
    if (after.len == 0 or (quoted and std.mem.eql(u8, after, "\""))) {
        return .{ .head = if (quoted) "\"" ++ rootflags_prefix else rootflags_prefix, .flags = "", .tail = after };
    }
    if (after[0] != '=') return null;
    var head_len = token.len - after.len + 1;
    const value_quoted = head_len < token.len and token[head_len] == '"';
    if (value_quoted) head_len += 1;
    const value = token[head_len..];
    const closed = (quoted or value_quoted) and std.mem.endsWith(u8, value, "\"");
    return .{
        .head = token[0..head_len],
        .flags = if (closed) value[0 .. value.len - 1] else value,
        .tail = if (closed) "\"" else "",
    };
}

fn lastRootflags(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it: Tokens = .{ .text = text };
    while (it.next()) |token| {
        if (parseRootflags(token)) |rootflags| found = rootflags.flags;
    }
    return found;
}

pub fn hasRootflags(text: []const u8) bool {
    return lastRootflags(text) != null;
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

pub const RootSubvolume = enum { by_path, missing, by_id };

/// A `subvolid=` goes stale after a rollback just as the path of a snapshot does, so only a path names the root.
pub fn rootSubvolume(text: []const u8) RootSubvolume {
    const flags = lastRootflags(text) orelse return .missing;
    var naming: RootSubvolume = .missing;
    var options = std.mem.splitScalar(u8, flags, ',');
    while (options.next()) |option| {
        if (std.mem.startsWith(u8, option, subvolid_prefix)) return .by_id;
        if (std.mem.startsWith(u8, option, subvol_prefix)) {
            naming = if (option.len > subvol_prefix.len) .by_path else .missing;
        }
    }
    return naming;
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

fn rewriteRootflags(arena: Allocator, rootflags: Rootflags, subvol: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, rootflags.head);
    var options = std.mem.splitScalar(u8, rootflags.flags, ',');
    while (options.next()) |option| {
        if (std.mem.startsWith(u8, option, subvol_prefix)) continue;
        if (std.mem.startsWith(u8, option, subvolid_prefix)) continue;
        if (option.len == 0) continue;
        try out.appendSlice(arena, option);
        try out.append(arena, ',');
    }
    try out.appendSlice(arena, subvol_prefix);
    try out.appendSlice(arena, subvol);
    try out.appendSlice(arena, rootflags.tail);
    return out.items;
}

/// The subvolume goes into `rootflags` unquoted. Quoting would keep whitespace in one parameter, but dracut's
/// mount-root.sh copies `rootflags` unescaped into an fstab line and remounts from it.
pub fn fitsRootflags(subvol: []const u8) bool {
    for (subvol) |c| {
        if (isSpace(c) or std.ascii.isControl(c) or c == ',' or c == '"') return false;
    }
    return true;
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
        if (parseRootflags(token) != null) last_rootflags = tokens.items.len;
        try tokens.append(arena, token);
    }
    if (last_rootflags) |index| {
        tokens.items[index] = try rewriteRootflags(arena, parseRootflags(tokens.items[index]).?, subvol);
    } else {
        try tokens.append(arena, try rewriteRootflags(arena, no_rootflags, subvol));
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

test "a quoted rootflags value is rewritten inside its quotes" {
    try expectCmdline(
        "root=UUID=x rootflags=\"subvol=@,compress=zstd\" rw",
        "",
        "root=UUID=x rootflags=\"compress=zstd,subvol=/@snapshots/4/snapshot\" rw rd.overlay=1",
    );
}

test "a quoted rootflags parameter is rewritten inside its quotes" {
    try expectCmdline(
        "root=UUID=x \"rootflags=subvol=@,compress=zstd\" rw",
        "",
        "root=UUID=x \"rootflags=compress=zstd,subvol=/@snapshots/4/snapshot\" rw rd.overlay=1",
    );
}

test "a bare rootflags after the others is the one rewritten" {
    try expectCmdline(
        "root=UUID=x rootflags=compress=zstd rootflags rw",
        "",
        "root=UUID=x rootflags=compress=zstd rootflags=subvol=/@snapshots/4/snapshot rw rd.overlay=1",
    );
}

test "the subvolume dracut reads from a quoted or bare rootflags" {
    try testing.expectEqualStrings("@", rootflagsSubvol("rootflags=\"subvol=@,compress=zstd\"").?);
    try testing.expectEqualStrings(
        "/@snapshots/4/snapshot",
        rootflagsSubvol("\"rootflags=compress=zstd,subvol=/@snapshots/4/snapshot\"").?,
    );
    try testing.expectEqual(@as(?[]const u8, null), rootflagsSubvol("rootflags=subvol=@ rootflags"));
}

test "subvolume paths a rootflags value can carry" {
    for ([_][]const u8{ "/@snapshots", "@snapshots/4/snapshot", "/\xc3\xbc" }) |ok| try testing.expect(fitsRootflags(ok));
    for ([_][]const u8{ "/a b", "/a,b", "/a\"b", "/a\tb", "/a\nb", "/a\x7fb", "/\xc3\xa0" }) |bad| try testing.expect(!fitsRootflags(bad));
}

test "a rootflags parameter is found in any form" {
    for ([_][]const u8{ "quiet rootflags=x", "\"rootflags=x\"", "rootflags", "a \"rootflags\"" }) |t| try testing.expect(hasRootflags(t));
    for ([_][]const u8{ "quiet", "myrootflags=x", "rootflagsx=1", "\"quiet\"" }) |t| try testing.expect(!hasRootflags(t));
}

test "any whitespace separates parameters, as the kernel and dracut split them" {
    try expectCmdline(
        "root=UUID=x rootflags=compress=zstd\trw",
        "",
        "root=UUID=x rootflags=compress=zstd,subvol=/@snapshots/4/snapshot rw rd.overlay=1",
    );
    try expectCmdline(
        "root=UUID=x rootflags=compress=zstd\xa0rw",
        "",
        "root=UUID=x rootflags=compress=zstd,subvol=/@snapshots/4/snapshot rw rd.overlay=1",
    );
    try testing.expect(hasRootflags("quiet\trootflags=x"));
}

const Param = struct { name: []const u8, value: ?[]const u8 };

// dracut-getarg's reading, kept apart from Tokens on purpose: the fuzz test checks limen against it.
fn dracutParams(arena: Allocator, text: []const u8) Allocator.Error![]const Param {
    var params: std.ArrayList(Param) = .empty;
    var pos: usize = 0;
    while (true) {
        while (pos < text.len and dracutSpace(text[pos])) pos += 1;
        if (pos == text.len) break;
        const quoted = text[pos] == '"';
        if (quoted) pos += 1;
        const start = pos;
        var in_quote = quoted;
        var equals: ?usize = null;
        while (pos < text.len and (in_quote or !dracutSpace(text[pos]))) : (pos += 1) {
            if (equals == null and pos > start and text[pos] == '=') equals = pos;
            if (text[pos] == '"') in_quote = !in_quote;
        }
        var end = pos;
        var param: Param = .{ .name = text[start..end], .value = null };
        if (equals) |eq| {
            var value_start = eq + 1;
            var stripped = false;
            if (value_start < end and text[value_start] == '"') {
                value_start += 1;
                if (end > value_start and text[end - 1] == '"') end -= 1;
                stripped = true;
            }
            if (quoted and !stripped and end > value_start and text[end - 1] == '"') end -= 1;
            param = .{ .name = text[start..eq], .value = text[value_start..@max(end, value_start)] };
        } else if (quoted and end > start and text[end - 1] == '"') {
            param.name = text[start .. end - 1];
        }
        try params.append(arena, param);
    }
    return params.items;
}

fn dracutSpace(c: u8) bool {
    return switch (c) {
        '\t'...'\r', ' ', 0xa0 => true,
        else => false,
    };
}

fn dracutRootflags(params: []const Param) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (params) |param| {
        if (std.mem.eql(u8, param.name, rootflags_name)) found = param.value orelse "";
    }
    return found;
}

test "the root subvolume is named by path only by a non-empty subvol= without subvolid=" {
    try testing.expectEqual(RootSubvolume.by_path, rootSubvolume("root=UUID=x rootflags=subvol=/@ rw"));
    try testing.expectEqual(RootSubvolume.by_path, rootSubvolume("rootflags=compress=zstd,subvol=@"));
    try testing.expectEqual(RootSubvolume.by_path, rootSubvolume("rootflags=\"subvol=/@\""));
    try testing.expectEqual(RootSubvolume.by_path, rootSubvolume("\"rootflags=subvol=/@\""));
    try testing.expectEqual(RootSubvolume.by_path, rootSubvolume("rootflags=subvolid=256\trootflags=subvol=/@"));
    try testing.expectEqual(RootSubvolume.missing, rootSubvolume("root=UUID=x rw"));
    try testing.expectEqual(RootSubvolume.missing, rootSubvolume("rootflags=compress=zstd"));
    try testing.expectEqual(RootSubvolume.missing, rootSubvolume("rootflags=subvol="));
    try testing.expectEqual(RootSubvolume.missing, rootSubvolume("rootflags=subvol=/@,subvol="));
    try testing.expectEqual(RootSubvolume.missing, rootSubvolume("rootflags=subvol=/@ rootflags=compress=zstd"));
    try testing.expectEqual(RootSubvolume.by_id, rootSubvolume("rootflags=subvolid=256"));
    try testing.expectEqual(RootSubvolume.by_id, rootSubvolume("rootflags=subvol=/@,subvolid=256"));
}

test "dracut's reading of a command line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "rootflags=a rootflags=b", "b" },
        .{ "rootflags=a rootflags", "" },
        .{ "rootflags=\"a b\"c x", "a b\"c" },
        .{ "\"rootflags=a\"b x", "a\"b" },
        .{ "rootflags=a\"b c\" x", "a\"b c\"" },
        .{ "rootflags=\"a", "a" },
        .{ "x \"rootflags=q\" rootflags=z", "z" },
        .{ "rw -- rootflags=subvol=/after", "subvol=/after" },
        .{ "rootflags=a\tb", "a" },
        .{ "rootflags=a\xa0b", "a" },
        .{ "rootflags=\"a\xa0b\"", "a\xa0b" },
    };
    for (cases) |case| {
        const cmdline, const value = case;
        try testing.expectEqualStrings(value, dracutRootflags(try dracutParams(arena, cmdline)).?);
    }
    try testing.expectEqual(@as(?[]const u8, null), dracutRootflags(try dracutParams(arena, "=rootflags=a")));
}

test "a rootflags parameter quoted twice ends in the snapshot's subvolume as dracut reads it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{
            "\"rootflags=\"a,b\"\" rw",
            "\"rootflags=\"a,b\",subvol=/@snapshots/4/snapshot\" rw rd.overlay=1",
            "a,b\",subvol=/@snapshots/4/snapshot",
        },
        .{
            "\"rootflags=\" rw",
            "\"rootflags=\"subvol=/@snapshots/4/snapshot rw rd.overlay=1",
            "subvol=/@snapshots/4/snapshot",
        },
    };
    for (cases) |case| {
        const base, const expected, const dracut_reads = case;
        try expectCmdline(base, "", expected);
        try testing.expectEqualStrings(dracut_reads, dracutRootflags(try dracutParams(arena, expected)).?);
    }
}

test "fuzz: a snapshot command line mounts the snapshot and keeps the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzSnapshotCmdline, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzSnapshotCmdline(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var base_buf: [1024]u8 = undefined;
    const base = try drawCmdline(smith, &base_buf);
    var append_buf: [1024]u8 = undefined;
    const append = try drawCmdline(smith, &append_buf);
    // The config rejects an append that sets rootflags.
    if (hasRootflags(append)) return;

    var subvol_buf: [32]u8 = undefined;
    var subvol_writer: std.Io.Writer = .fixed(&subvol_buf);
    const slash = if (smith.value(bool)) "/" else "";
    try subvol_writer.print("{s}@snapshots/{d}/snapshot", .{ slash, smith.valueRangeAtMost(u32, 0, 99999) });
    var subvol: []const u8 = subvol_writer.buffered();
    // An unfit path ends the run, so it is drawn less often.
    if (smith.boolWeighted(3, 1)) {
        const unfit = " ,\"\t\n\x01\xa0";
        const at = smith.index(subvol.len + 1);
        subvol = try std.mem.concat(arena, u8, &.{ subvol[0..at], &.{unfit[smith.index(unfit.len)]}, subvol[at..] });
    }
    if (!fitsRootflags(subvol)) return;

    const overlay_tokens = [_][]const u8{ "rd.overlay=1", "rd.live.overlay.overlayfs=1" };
    var overlay_buf: [2][]const u8 = undefined;
    const overlay = overlay_buf[0..smith.valueRangeAtMost(u8, 0, 2)];
    for (overlay) |*token| token.* = overlay_tokens[smith.index(overlay_tokens.len)];

    const result = try snapshotCmdline(arena, base, subvol, overlay, append);
    const base_params = try dracutParams(arena, base);
    const result_params = try dracutParams(arena, result);
    const result_flags = dracutRootflags(result_params) orelse "";

    const subvol_option = try std.mem.concat(arena, u8, &.{ subvol_prefix, subvol });
    var subvol_options: usize = 0;
    var result_options = std.mem.splitScalar(u8, result_flags, ',');
    while (result_options.next()) |option| {
        if (!isSubvolOption(option)) continue;
        subvol_options += 1;
        try testing.expectEqualStrings(subvol_option, option);
    }
    try testing.expectEqual(1, subvol_options);

    var next: usize = 0;
    for (base_params) |param| {
        if (std.mem.eql(u8, param.name, rootflags_name)) continue;
        while (next < result_params.len and !paramEql(result_params[next], param)) next += 1;
        try testing.expect(next < result_params.len);
        next += 1;
    }

    var base_subvol: ?[]const u8 = null;
    var base_options = std.mem.splitScalar(u8, dracutRootflags(base_params) orelse "", ',');
    var kept_options = std.mem.splitScalar(u8, result_flags, ',');
    while (base_options.next()) |option| {
        if (std.mem.startsWith(u8, option, subvol_prefix)) base_subvol = option[subvol_prefix.len..];
        if (option.len == 0 or isSubvolOption(option)) continue;
        const kept = while (kept_options.next()) |present| {
            if (std.mem.eql(u8, present, option)) break true;
        } else false;
        try testing.expect(kept);
    }

    for (overlay) |token| try expectParamsIn(result_params, try dracutParams(arena, token));
    try expectParamsIn(result_params, try dracutParams(arena, append));

    try testing.expectEqualDeep(@as(?[]const u8, subvol), rootflagsSubvol(result));
    try testing.expectEqualDeep(base_subvol, rootflagsSubvol(base));

    var expected_naming: RootSubvolume = .missing;
    var naming_options = std.mem.splitScalar(u8, dracutRootflags(base_params) orelse "", ',');
    while (naming_options.next()) |option| {
        if (std.mem.startsWith(u8, option, subvolid_prefix)) {
            expected_naming = .by_id;
            break;
        }
        if (std.mem.startsWith(u8, option, subvol_prefix)) {
            expected_naming = if (option.len > subvol_prefix.len) .by_path else .missing;
        }
    }
    try testing.expectEqual(expected_naming, rootSubvolume(base));
}

fn isSubvolOption(option: []const u8) bool {
    return std.mem.startsWith(u8, option, subvol_prefix) or std.mem.startsWith(u8, option, subvolid_prefix);
}

fn paramEql(a: Param, b: Param) bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    const a_value = a.value orelse return b.value == null;
    const b_value = b.value orelse return false;
    return std.mem.eql(u8, a_value, b_value);
}

fn expectParamsIn(params: []const Param, wanted: []const Param) !void {
    for (wanted) |param| {
        const found = for (params) |present| {
            if (paramEql(present, param)) break true;
        } else false;
        try testing.expect(found);
    }
}

const kernel_spaces = " \t\n\x0b\x0c\r\xa0";

fn drawCmdline(smith: *testing.Smith, buf: []u8) std.Io.Writer.Error![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    for (0..smith.valueRangeAtMost(u8, 0, 12)) |i| {
        if (i > 0) {
            for (0..smith.valueRangeAtMost(u8, 1, 3)) |_| try writer.writeByte(kernel_spaces[smith.index(kernel_spaces.len)]);
        }
        try drawToken(smith, &writer);
    }
    return writer.buffered();
}

fn drawToken(smith: *testing.Smith, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const Form = enum { bare, param, quoted_value, quoted_param };
    const form = smith.value(Form);
    if (form == .bare) {
        const words = [_][]const u8{ "ro", "rw", "quiet", "single", "--", "rootflags", "\"rootflags\"" };
        return writer.writeAll(words[smith.index(words.len)]);
    }
    const names = [_][]const u8{ "root", "rootflags", "loglevel", "init", "rd.overlay" };
    var name_buf: [8]u8 = undefined;
    const name = if (smith.value(bool))
        names[smith.index(names.len)]
    else
        drawChars(smith, &name_buf, 1, "abcdefghijklmnopqrstuvwxyz.");
    if (form == .quoted_param) try writer.writeByte('"');
    try writer.writeAll(name);
    try writer.writeByte('=');
    if (form == .quoted_value) try writer.writeByte('"');
    if (std.mem.eql(u8, name, rootflags_name)) {
        const options = [_][]const u8{ "subvol=@", "subvol=/@", "subvolid=256", "compress=zstd:3", "noatime", "" };
        for (0..smith.valueRangeAtMost(u8, 0, 4)) |i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll(options[smith.index(options.len)]);
        }
    } else {
        const value_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789=,./_-";
        var value_buf: [12]u8 = undefined;
        try writer.writeAll(drawChars(smith, &value_buf, 0, if (form == .param) value_chars else value_chars ++ kernel_spaces));
    }
    if (form != .param) try writer.writeByte('"');
}

fn drawChars(smith: *testing.Smith, buf: []u8, min_len: u8, alphabet: []const u8) []const u8 {
    const len = smith.valueRangeAtMost(u8, min_len, @intCast(buf.len));
    for (buf[0..len]) |*c| c.* = alphabet[smith.index(alphabet.len)];
    return buf[0..len];
}

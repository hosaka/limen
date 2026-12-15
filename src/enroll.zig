const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const efi_binary = @import("efi_binary.zig");
const esp = @import("esp.zig");
const fuzz_support = @import("fuzz_support.zig");
const plan_types = @import("plan.zig");
const store = @import("store.zig");
const test_support = @import("test_support.zig");

/// `updates` holds the pairs that are updated from the package today. `interim_conf` and `final_conf` are null for a
/// text the run does not write.
pub const Input = struct {
    secure_boot: bool,
    limine: []const plan_types.LimineBinary,
    updates: []const plan_types.EfiBinary,
    conf_path: []const u8,
    current_conf: []const u8,
    interim_conf: ?[]const u8,
    final_conf: ?[]const u8,
};

/// `bytes` is unsigned, `source` is the packaged file when the content comes from it.
pub const Write = struct { path: []const u8, bytes: []const u8, sign: bool, source: ?[]const u8, enrolled: bool };

pub const Kept = struct {
    path: []const u8,
    source: []const u8,
    reason: Reason,

    pub const Reason = enum { signed, enrolled };
};

pub const Foreign = struct { path: []const u8, reads: ?[]const u8 };

pub const Planned = struct {
    efi_updates: []const plan_types.EfiBinary = &.{},
    interim: []const Write = &.{},
    final: []const Write = &.{},
    kept: []const Kept = &.{},
    foreign: []const Foreign = &.{},
};

/// Each payload is the binary's ESP path.
pub const Refusal = union(enum) { enrolled: []const u8, wider_slot: []const u8 };

pub const Outcome = union(enum) { ok: Planned, refused: Refusal };

pub fn plan(arena: Allocator, input: Input) Allocator.Error!Outcome {
    return if (input.secure_boot) planOn(arena, input) else planOff(arena, input);
}

pub fn isEnrolled(slot: efi_binary.Slot) bool {
    return switch (slot) {
        .enrolled => true,
        .wider => |wider| wider.enrolled,
        .none, .plain => false,
    };
}

pub fn readsLimenConf(binary: plan_types.LimineBinary, conf_path: []const u8) bool {
    const reads = binary.reads orelse return false;
    return esp.sameEspPath(reads, conf_path);
}

fn planOff(arena: Allocator, input: Input) Allocator.Error!Outcome {
    if (input.interim_conf != null or input.final_conf != null) {
        for (input.limine) |binary| {
            if (isEnrolled(binary.slot) and readsLimenConf(binary, input.conf_path)) return .{ .refused = .{ .enrolled = binary.path } };
        }
    }
    var efi_updates: std.ArrayList(plan_types.EfiBinary) = .empty;
    var kept: std.ArrayList(Kept) = .empty;
    for (input.updates) |update| switch (try pairing(arena, false, input.limine, update)) {
        .current => {},
        .update => try efi_updates.append(arena, update),
        .kept => |why| try kept.append(arena, .{ .path = update.path, .source = update.source, .reason = why }),
    };
    return .{ .ok = .{ .efi_updates = efi_updates.items, .kept = kept.items } };
}

/// What a run does with a binary and the package of its CPU type: nothing, an update from the package, or with the
/// switch off, keeping a signed or enrolled binary as it is.
pub const Pairing = union(enum) { current, update, kept: Kept.Reason };

/// How a run with `secure_boot` treats the binary of the pair `update`, so that verify reports it the same way.
pub fn pairing(arena: Allocator, secure_boot: bool, limine: []const plan_types.LimineBinary, update: plan_types.EfiBinary) Allocator.Error!Pairing {
    if (!update.differs) return .current;
    const reason: ?Kept.Reason = if (secure_boot) null else if (update.signed) .signed else if (update.enrolled) .enrolled else null;
    if (!secure_boot and reason == null) return .update;
    if (try matchesPackage(arena, limine, update)) return .current;
    return if (reason) |why| .{ .kept = why } else .update;
}

/// A signed or enrolled binary never equals the plain package byte for byte, so a current one is told apart by comparing
/// the package with the binary's own slot and signature set aside.
fn matchesPackage(arena: Allocator, limine: []const plan_types.LimineBinary, update: plan_types.EfiBinary) Allocator.Error!bool {
    for (limine) |binary| {
        if (esp.sameEspPath(binary.path, update.path)) return holdsPackage(arena, binary, update);
    }
    return false;
}

fn holdsPackage(arena: Allocator, binary: plan_types.LimineBinary, update: plan_types.EfiBinary) Allocator.Error!bool {
    const wanted = try contentWithSlot(arena, binary, try packageContent(arena, update), .keep_own, "");
    return efi_binary.sameIgnoringSignature(binary.bytes, wanted);
}

// A packaged binary someone signed in efi_dir must not carry its signature into the comparison or into the binary,
// which sbctl signs again.
fn packageContent(arena: Allocator, update: plan_types.EfiBinary) Allocator.Error![]const u8 {
    return efi_binary.unsignedImage(arena, update.package_bytes);
}

/// The package update of `binary`, unless the binary holds the package's content already and differs from it only in
/// its slot or signature.
fn packageUpdate(arena: Allocator, binary: plan_types.LimineBinary, updates: []const plan_types.EfiBinary) Allocator.Error!?plan_types.EfiBinary {
    const update = findUpdate(updates, binary.path) orelse return null;
    return if (try holdsPackage(arena, binary, update)) null else update;
}

fn findUpdate(updates: []const plan_types.EfiBinary, path: []const u8) ?plan_types.EfiBinary {
    for (updates) |update| {
        if (esp.sameEspPath(update.path, path)) return update;
    }
    return null;
}

/// What a binary's slot becomes: limen's hash of the limine.conf text, or whatever the binary holds today.
const SlotRule = enum { untouched, limen, keep_own };

fn contentWithSlot(arena: Allocator, binary: plan_types.LimineBinary, content: []const u8, rule: SlotRule, text: []const u8) Allocator.Error![]const u8 {
    const at = efi_binary.slotOffset(efi_binary.readSlot(content)) orelse return content;
    switch (rule) {
        .untouched => return content,
        .limen => return efi_binary.withSlot(arena, content, at, &store.digestBytes(text)),
        .keep_own => {
            const own_at = efi_binary.slotOffset(binary.slot) orelse return content;
            return efi_binary.withSlot(arena, content, at, efi_binary.slotText(binary.bytes, own_at));
        },
    }
}

fn hasStandardSlot(bytes: []const u8) bool {
    return switch (efi_binary.readSlot(bytes)) {
        .plain, .enrolled => true,
        .none, .wider => false,
    };
}

fn planOn(arena: Allocator, input: Input) Allocator.Error!Outcome {
    var interim: std.ArrayList(Write) = .empty;
    var final: std.ArrayList(Write) = .empty;
    var foreign: std.ArrayList(Foreign) = .empty;
    for (input.limine) |binary| {
        const update = try packageUpdate(arena, binary, input.updates);
        const content = if (update) |u| try packageContent(arena, u) else try efi_binary.unsignedImage(arena, binary.bytes);
        const enrolled = isEnrolled(binary.slot);
        const reads_limen = readsLimenConf(binary, input.conf_path);
        const rule: SlotRule = if (!enrolled) .untouched else if (reads_limen) .limen else .keep_own;
        if (rule == .keep_own) try foreign.append(arena, .{ .path = binary.path, .reads = binary.reads });

        const final_text = input.final_conf orelse input.current_conf;
        const phases = [_]struct { text: ?[]const u8, writes: *std.ArrayList(Write) }{
            .{ .text = input.interim_conf, .writes = &interim },
            .{ .text = final_text, .writes = &final },
        };
        var before = binary.bytes;
        for (phases) |phase| {
            const text = phase.text orelse continue;
            const wanted = try contentWithSlot(arena, binary, content, rule, text);
            if (efi_binary.sameIgnoringSignature(before, wanted)) continue;
            if (rule != .untouched and !hasStandardSlot(content)) return .{ .refused = .{ .wider_slot = binary.path } };
            try phase.writes.append(arena, .{
                .path = binary.path,
                .bytes = wanted,
                .sign = binary.signed,
                .source = if (update) |u| u.source else null,
                .enrolled = rule == .limen,
            });
            before = wanted;
        }
    }
    return .{ .ok = .{ .interim = interim.items, .final = final.items, .foreign = foreign.items } };
}

const test_conf = "limine.conf";

fn testBinary(arena: Allocator, path: []const u8, bytes: []const u8, reads: ?[]const u8) !plan_types.LimineBinary {
    return .{
        .path = path,
        .bytes = bytes,
        .machine = efi_binary.limineMachine(bytes).?,
        .slot = efi_binary.readSlot(bytes),
        .signed = efi_binary.isSigned(bytes),
        .reads = if (reads) |r| try arena.dupe(u8, r) else null,
    };
}

fn testUpdate(binary: plan_types.LimineBinary, package: []const u8) plan_types.EfiBinary {
    return .{
        .path = binary.path,
        .source = "/usr/share/limine/BOOTX64.EFI",
        .package_bytes = package,
        .differs = true,
        .signed = binary.signed,
        .enrolled = switch (binary.slot) {
            .enrolled => true,
            .wider => |wider| wider.enrolled,
            else => false,
        },
    };
}

fn image(arena: Allocator, tag: []const u8, slot: test_support.TestSlot, signed: bool) ![]const u8 {
    return test_support.peImageWith(arena, 0x8664, tag, .{ .limine = true, .slot = slot, .signed = signed });
}

fn testInput(secure_boot: bool, limine: []const plan_types.LimineBinary, updates: []const plan_types.EfiBinary) Input {
    return .{
        .secure_boot = secure_boot,
        .limine = limine,
        .updates = updates,
        .conf_path = test_conf,
        .current_conf = "current\n",
        .interim_conf = null,
        .final_conf = "final\n",
    };
}

fn expectSlotOf(bytes: []const u8, conf: []const u8) !void {
    const at = switch (efi_binary.readSlot(bytes)) {
        .enrolled => |at| at,
        .wider => |wider| wider.at,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings(&store.digestBytes(conf), efi_binary.slotText(bytes, at));
}

test "switch off: a plain ESP passes the updates through and nothing else" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .plain, false), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .plain, false))};
    const outcome = try plan(arena, testInput(false, &.{main}, &updates));
    try testing.expectEqualDeep(Planned{ .efi_updates = &updates }, outcome.ok);
}

test "switch off: a signed binary is kept with its source" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .plain, true), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .plain, false))};
    const planned = (try plan(arena, testInput(false, &.{main}, &updates))).ok;
    try testing.expectEqual(@as(usize, 0), planned.efi_updates.len);
    try testing.expectEqual(@as(usize, 1), planned.kept.len);
    try testing.expectEqual(Kept.Reason.signed, planned.kept[0].reason);
    try testing.expectEqualStrings(updates[0].source, planned.kept[0].source);
    try testing.expectEqualStrings(main.path, planned.kept[0].path);
}

test "switch off: an enrolled binary is kept" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "x" }, false), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .plain, false))};
    var in = testInput(false, &.{main}, &updates);
    in.final_conf = null;
    const planned = (try plan(arena, in)).ok;
    try testing.expectEqual(@as(usize, 0), planned.efi_updates.len);
    try testing.expectEqual(Kept.Reason.enrolled, planned.kept[0].reason);
}

test "switch off: a signed and enrolled binary is kept as signed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "x" }, true), "other.conf");
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .plain, false))};
    const planned = (try plan(arena, testInput(false, &.{main}, &updates))).ok;
    try testing.expectEqual(Kept.Reason.signed, planned.kept[0].reason);
}

test "switch off: an enrolled binary refuses a limine.conf write" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const plain = try testBinary(arena, "EFI/BOOT/BOOTAA64.EFI", try image(arena, "v1", .plain, false), test_conf);
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "x" }, false), "LIMINE.CONF");
    const outcome = try plan(arena, testInput(false, &.{ plain, main }, &.{}));
    try testing.expectEqualStrings(main.path, outcome.refused.enrolled);
}

test "switch off: no limine.conf write, no refusal" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "x" }, false), test_conf);
    var in = testInput(false, &.{main}, &.{});
    in.final_conf = null;
    try testing.expectEqualDeep(Planned{}, (try plan(arena, in)).ok);
}

test "switch off: an enrolled binary reading another file does not refuse" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "x" }, false), "other.conf");
    const unknown = try testBinary(arena, "EFI/BOOT/BOOTAA64.EFI", try image(arena, "v1", .{ .enrolled = "x" }, false), null);
    try testing.expectEqualDeep(Planned{}, (try plan(arena, testInput(false, &.{ main, unknown }, &.{}))).ok);
}

test "switch on: a changed limine.conf re-enrolls and signs" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const own = try image(arena, "v1", .{ .enrolled = "current\n" }, true);
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", own, test_conf);
    const planned = (try plan(arena, testInput(true, &.{main}, &.{}))).ok;
    try testing.expectEqual(@as(usize, 0), planned.interim.len);
    try testing.expectEqual(@as(usize, 1), planned.final.len);
    const write = planned.final[0];
    try testing.expect(write.sign and write.enrolled);
    try testing.expect(write.source == null);
    try testing.expect(!efi_binary.isSigned(write.bytes));
    try expectSlotOf(write.bytes, "final\n");
}

test "switch on: nothing changed, nothing written" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "final\n" }, true), test_conf);
    const planned = (try plan(arena, testInput(true, &.{main}, &.{}))).ok;
    try testing.expectEqualDeep(Planned{}, planned);
}

test "switch on: a package update keeps the slot and the signature" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "final\n" }, true), test_conf);
    const package = try image(arena, "v2", .plain, false);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, package)};
    const planned = (try plan(arena, testInput(true, &.{main}, &updates))).ok;
    try testing.expectEqual(@as(usize, 0), planned.efi_updates.len);
    const write = planned.final[0];
    try testing.expect(write.sign and write.enrolled);
    try testing.expectEqualStrings(updates[0].source, write.source.?);
    const expected = try efi_binary.withSlot(arena, package, efi_binary.slotOffset(efi_binary.readSlot(package)).?, &store.digestBytes("final\n"));
    try testing.expectEqualSlices(u8, expected, write.bytes);
}

test "switch on: a binary holding its package is enrolled without an update" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "current\n" }, true), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v1", .plain, false))};
    const planned = (try plan(arena, testInput(true, &.{main}, &updates))).ok;
    try testing.expectEqual(@as(usize, 1), planned.final.len);
    try testing.expect(planned.final[0].source == null);
    try expectSlotOf(planned.final[0].bytes, "final\n");
}

test "switch on: a signed package leaves a current binary alone and lands unsigned in an update" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const package = try image(arena, "v2", .plain, true);
    const current = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v2", .{ .enrolled = "final\n" }, true), test_conf);
    const current_updates = [_]plan_types.EfiBinary{testUpdate(current, package)};
    try testing.expectEqualDeep(Planned{}, (try plan(arena, testInput(true, &.{current}, &current_updates))).ok);

    const old = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "final\n" }, true), test_conf);
    const old_updates = [_]plan_types.EfiBinary{testUpdate(old, package)};
    const write = (try plan(arena, testInput(true, &.{old}, &old_updates))).ok.final[0];
    try testing.expect(write.sign and !efi_binary.isSigned(write.bytes));
    try testing.expectEqualStrings(old_updates[0].source, write.source.?);
    try expectSlotOf(write.bytes, "final\n");
}

test "switch on: a plain fallback beside an enrolled main stays plain" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "current\n" }, true), test_conf);
    const fallback = try testBinary(arena, "EFI/limine/limine_x64.efi", try image(arena, "v1", .plain, false), test_conf);
    const planned = (try plan(arena, testInput(true, &.{ main, fallback }, &.{}))).ok;
    try testing.expectEqual(@as(usize, 1), planned.final.len);
    try testing.expectEqualStrings(main.path, planned.final[0].path);
}

test "switch on: an enrolled binary reading another file is foreign" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "other\n" }, true), "other.conf");
    const planned = (try plan(arena, testInput(true, &.{main}, &.{}))).ok;
    try testing.expectEqual(@as(usize, 0), planned.final.len);
    try testing.expectEqual(@as(usize, 1), planned.foreign.len);
    try testing.expectEqualStrings("other.conf", planned.foreign[0].reads.?);
    try testing.expectEqualStrings(main.path, planned.foreign[0].path);
}

test "switch on: a wider enrolled slot refuses a rewrite" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .wider_enrolled = "current\n" }, true), test_conf);
    const outcome = try plan(arena, testInput(true, &.{main}, &.{}));
    try testing.expectEqualStrings(main.path, outcome.refused.wider_slot);
}

test "switch on: a package with a wider slot refuses to enroll" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "current\n" }, true), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .wider_plain, false))};
    const outcome = try plan(arena, testInput(true, &.{main}, &updates));
    try testing.expectEqualStrings(main.path, outcome.refused.wider_slot);
}

test "switch on: a package with a wider slot refuses to replace a foreign binary" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "other\n" }, true), "other.conf");
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .wider_plain, false))};
    const outcome = try plan(arena, testInput(true, &.{main}, &updates));
    try testing.expectEqualStrings(main.path, outcome.refused.wider_slot);
}

test "switch off: a signed binary of the package's version is neither updated nor warned about" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const package = try image(arena, "v1", .plain, false);
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try test_support.fakeSign(arena, package), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, package)};
    try testing.expectEqualDeep(Planned{}, (try plan(arena, testInput(false, &.{main}, &updates))).ok);
}

test "switch off: an enrolled binary of the package's version is neither updated nor warned about" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const package = try image(arena, "v1", .plain, false);
    const own = try efi_binary.withSlot(arena, package, efi_binary.slotOffset(efi_binary.readSlot(package)).?, &store.digestBytes("x"));
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", own, test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, package)};
    var in = testInput(false, &.{main}, &updates);
    in.final_conf = null;
    try testing.expectEqualDeep(Planned{}, (try plan(arena, in)).ok);
}

test "a pair is current, updated or kept as a run with the switch off or on treats it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const package = try image(arena, "v1", .plain, false);
    const Case = struct { bytes: []const u8, off: Pairing, on: Pairing };
    const cases = [_]Case{
        .{ .bytes = try test_support.fakeSign(arena, package), .off = .current, .on = .current },
        .{ .bytes = try image(arena, "v0", .plain, false), .off = .update, .on = .update },
        .{ .bytes = try image(arena, "v0", .plain, true), .off = .{ .kept = .signed }, .on = .update },
        .{ .bytes = try image(arena, "v0", .{ .enrolled = "x" }, false), .off = .{ .kept = .enrolled }, .on = .update },
        .{ .bytes = try image(arena, "v1", .{ .enrolled = "x" }, true), .off = .current, .on = .current },
    };
    for (cases) |case| {
        const binary = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", case.bytes, test_conf);
        const update = testUpdate(binary, package);
        try testing.expectEqual(case.off, try pairing(arena, false, &.{binary}, update));
        try testing.expectEqual(case.on, try pairing(arena, true, &.{binary}, update));
    }
    const same = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", package, test_conf);
    var unchanged = testUpdate(same, package);
    unchanged.differs = false;
    try testing.expectEqual(Pairing.current, try pairing(arena, false, &.{same}, unchanged));
    try testing.expectEqual(Pairing.current, try pairing(arena, true, &.{same}, unchanged));
}

test "switch on: a plain wider slot is handled like any plain binary" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .wider_plain, false), test_conf);
    try testing.expectEqualDeep(Planned{}, (try plan(arena, testInput(true, &.{main}, &.{}))).ok);
}

test "switch on: without updates, enrolled binaries are enrolled from their own bytes" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const own = try image(arena, "v1", .{ .enrolled = "current\n" }, false);
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", own, test_conf);
    const write = (try plan(arena, testInput(true, &.{main}, &.{}))).ok.final[0];
    try testing.expect(!write.sign);
    try testing.expectEqual(own.len, write.bytes.len);
    try expectSlotOf(write.bytes, "final\n");
}

test "switch on: two phases enroll for each text" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "current\n" }, true), test_conf);
    var in = testInput(true, &.{main}, &.{});
    in.interim_conf = "interim\n";
    const planned = (try plan(arena, in)).ok;
    try expectSlotOf(planned.interim[0].bytes, "interim\n");
    try expectSlotOf(planned.final[0].bytes, "final\n");
}

test "switch on: a package update lands once when the interim text writes it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .plain, true), test_conf);
    const updates = [_]plan_types.EfiBinary{testUpdate(main, try image(arena, "v2", .plain, false))};
    var in = testInput(true, &.{main}, &updates);
    in.interim_conf = "interim\n";
    const planned = (try plan(arena, in)).ok;
    try testing.expectEqual(@as(usize, 1), planned.interim.len);
    try testing.expectEqual(@as(usize, 0), planned.final.len);
    try testing.expect(!planned.interim[0].enrolled);
}

test "switch on: a two-phase run without a final text enrolls for the current text" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "current\n" }, true), test_conf);
    var in = testInput(true, &.{main}, &.{});
    in.interim_conf = "interim\n";
    in.final_conf = null;
    const planned = (try plan(arena, in)).ok;
    try expectSlotOf(planned.interim[0].bytes, "interim\n");
    try expectSlotOf(planned.final[0].bytes, "current\n");
}

test "the slot gets the digest of the exact text" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try testBinary(arena, "EFI/BOOT/BOOTX64.EFI", try image(arena, "v1", .{ .enrolled = "current\n" }, true), test_conf);
    var in = testInput(true, &.{main}, &.{});
    in.final_conf = "no final newline";
    try expectSlotOf((try plan(arena, in)).ok.final[0].bytes, "no final newline");
}

test "fuzz: binaries planner" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.fuzz({}, fuzzPlan, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzPlan(_: void, smith: *testing.Smith) anyerror!void {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const secure_boot = smith.value(bool);
    const count = smith.valueRangeAtMost(u8, 0, 3);
    var limine: std.ArrayList(plan_types.LimineBinary) = .empty;
    var updates: std.ArrayList(plan_types.EfiBinary) = .empty;
    var plain_esp = true;
    const paths = [_][]const u8{ "EFI/BOOT/BOOTX64.EFI", "EFI/limine/limine_x64.efi", "EFI/BOOT/BOOTAA64.EFI" };
    const reads = [_]?[]const u8{ null, test_conf, "LIMINE.CONF", "other.conf" };
    for (paths[0..count]) |path| {
        const slot: test_support.TestSlot = switch (smith.index(5)) {
            0, 1 => .plain,
            2 => .{ .enrolled = "current\n" },
            3 => .wider_plain,
            else => .{ .wider_enrolled = "current\n" },
        };
        const signed = smith.value(bool);
        const bytes = try image(arena, "v1", slot, signed);
        if (signed or slot == .enrolled or slot == .wider_enrolled) plain_esp = false;
        const binary = try testBinary(arena, path, bytes, reads[smith.index(reads.len)]);
        try limine.append(arena, binary);
        if (smith.value(bool)) {
            const package = switch (smith.index(4)) {
                0 => try image(arena, "v2", .plain, false),
                1 => try image(arena, "v2", .wider_plain, false),
                2 => try image(arena, "v2", .plain, true),
                else => try efi_binary.unsignedImage(arena, bytes),
            };
            try updates.append(arena, testUpdate(binary, package));
        }
    }
    const input_value: Input = .{
        .secure_boot = secure_boot,
        .limine = limine.items,
        .updates = updates.items,
        .conf_path = test_conf,
        .current_conf = "current\n",
        .interim_conf = if (smith.value(bool)) "interim\n" else null,
        .final_conf = if (smith.value(bool)) "final\n" else null,
    };
    switch (try plan(arena, input_value)) {
        .refused => try testing.expect(!plain_esp),
        .ok => |planned| {
            if (secure_boot) {
                try expectEnrolledForText(input_value, planned);
                try expectNothingLeftToWrite(arena, input_value, planned);
                try testing.expectEqual(@as(usize, 0), planned.efi_updates.len);
                try testing.expectEqual(@as(usize, 0), planned.kept.len);
            } else {
                try testing.expectEqual(@as(usize, 0), planned.interim.len);
                try testing.expectEqual(@as(usize, 0), planned.final.len);
                try testing.expectEqual(@as(usize, 0), planned.foreign.len);
                try testing.expect(updates.items.len >= planned.efi_updates.len + planned.kept.len);
                if (plain_esp) try testing.expectEqualDeep(updates.items, planned.efi_updates);
            }
            for ([_][]const Write{ planned.interim, planned.final }) |writes| {
                for (writes) |write| try testing.expect(!efi_binary.isSigned(write.bytes));
            }
            try expectPairingFollowsPlan(arena, input_value, planned);
        },
    }
}

// verify reports a pair as a run treats it, so the pairing must agree with what the plan does with each update.
fn expectPairingFollowsPlan(arena: Allocator, input_value: Input, planned: Planned) !void {
    for (input_value.updates) |update| {
        const pairs = try pairing(arena, input_value.secure_boot, input_value.limine, update);
        if (input_value.secure_boot) {
            var updated = false;
            for ([_][]const Write{ planned.interim, planned.final }) |writes| {
                for (writes) |write| {
                    if (std.mem.eql(u8, write.path, update.path) and write.source != null) updated = true;
                }
            }
            try testing.expectEqual(pairs == .update, updated);
            continue;
        }
        var updated = false;
        for (planned.efi_updates) |planned_update| {
            if (std.mem.eql(u8, planned_update.path, update.path)) updated = true;
        }
        var kept: ?Kept.Reason = null;
        for (planned.kept) |planned_kept| {
            if (std.mem.eql(u8, planned_kept.path, update.path)) kept = planned_kept.reason;
        }
        try testing.expectEqual(pairs == .update, updated);
        try testing.expectEqual(if (pairs == .kept) pairs.kept else null, kept);
    }
}

/// Invariant 8: a run after this plan landed, with its binaries signed where they were, writes no binary.
fn expectNothingLeftToWrite(arena: Allocator, input_value: Input, planned: Planned) !void {
    var landed: std.ArrayList(plan_types.LimineBinary) = .empty;
    for (input_value.limine) |binary| {
        var bytes = binary.bytes;
        for ([_][]const Write{ planned.interim, planned.final }) |writes| {
            for (writes) |write| {
                if (!std.mem.eql(u8, write.path, binary.path)) continue;
                bytes = if (write.sign) try test_support.fakeSign(arena, write.bytes) else write.bytes;
            }
        }
        try landed.append(arena, try testBinary(arena, binary.path, bytes, binary.reads));
    }
    var again = input_value;
    again.limine = landed.items;
    again.current_conf = input_value.final_conf orelse input_value.current_conf;
    again.interim_conf = null;
    again.final_conf = null;
    const replanned = (try plan(arena, again)).ok;
    try testing.expectEqual(@as(usize, 0), replanned.interim.len + replanned.final.len);
}

fn expectEnrolledForText(input_value: Input, planned: Planned) !void {
    const text = input_value.final_conf orelse input_value.current_conf;
    for (input_value.limine) |binary| {
        if (!isEnrolled(binary.slot) or !readsLimenConf(binary, input_value.conf_path)) continue;
        var bytes = binary.bytes;
        for ([_][]const Write{ planned.interim, planned.final }) |writes| {
            for (writes) |write| {
                if (std.mem.eql(u8, write.path, binary.path)) bytes = write.bytes;
            }
        }
        const at = efi_binary.slotOffset(efi_binary.readSlot(bytes)).?;
        try testing.expectEqualStrings(&store.digestBytes(text), efi_binary.slotText(bytes, at));
    }
}

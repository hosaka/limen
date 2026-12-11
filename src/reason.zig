const std = @import("std");

pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.NoSpaceLeft => "no space left on the device",
        error.ReadOnlyFileSystem => "read-only file system",
        error.StreamTooLong => "file too large",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.FileSystem => "file system error",
        error.SymLinkLoop => "too many levels of symbolic links",
        error.OutOfMemory => "out of memory",
        error.Malformed => "malformed record",
        error.UnknownFormat => "unknown record format",
        error.SourceChanged => "the source changed while it was copied",
        error.CopyCorrupt => "the copy did not read back the same",
        error.StoreFileDamaged => "the store file does not match its digest",
        error.CachedPagesKept => "its cached pages could not be dropped to read it from the device",
        error.DirNotEmpty => "directory not empty",
        error.PathAlreadyExists => "already exists",
        error.NotBtrfs => "not a btrfs file system",
        error.DeviceBusy => "in use",
        error.NoDevice => "no such device",
        error.NameTooLong => "name too long",
        error.BadPathName => "invalid name",
        error.ConnectionRefused => "connection refused",
        error.WouldBlock => "the receiver is not keeping up",
        error.InputOutput => "input/output error",
        else => @errorName(err),
    };
}

test "a damaged store file reads as a sentence" {
    try std.testing.expectEqualStrings("the store file does not match its digest", reason(error.StoreFileDamaged));
}

test "known errors read as sentences" {
    try std.testing.expectEqualStrings("no such file or directory", reason(error.FileNotFound));
    try std.testing.expectEqualStrings("permission denied", reason(error.AccessDenied));
    try std.testing.expectEqualStrings("permission denied", reason(error.PermissionDenied));
    try std.testing.expectEqualStrings("file too large", reason(error.StreamTooLong));
    try std.testing.expectEqualStrings("input/output error", reason(error.InputOutput));
}

test "file system errors" {
    try std.testing.expectEqualStrings("file system error", reason(error.FileSystem));
    try std.testing.expectEqualStrings("too many levels of symbolic links", reason(error.SymLinkLoop));
}

test "syslog errors" {
    try std.testing.expectEqualStrings("connection refused", reason(error.ConnectionRefused));
    try std.testing.expectEqualStrings("the receiver is not keeping up", reason(error.WouldBlock));
}

test "directory errors" {
    try std.testing.expectEqualStrings("not a directory", reason(error.NotDir));
}

test "record errors" {
    try std.testing.expectEqualStrings("malformed record", reason(error.Malformed));
    try std.testing.expectEqualStrings("unknown record format", reason(error.UnknownFormat));
}

test "store copy errors" {
    try std.testing.expectEqualStrings("the source changed while it was copied", reason(error.SourceChanged));
    try std.testing.expectEqualStrings("the copy did not read back the same", reason(error.CopyCorrupt));
}

test "a file whose cache stays reads as a sentence" {
    try std.testing.expectEqualStrings("its cached pages could not be dropped to read it from the device", reason(error.CachedPagesKept));
}

test "btrfs errors read as sentences" {
    try std.testing.expectEqualStrings("directory not empty", reason(error.DirNotEmpty));
    try std.testing.expectEqualStrings("already exists", reason(error.PathAlreadyExists));
    try std.testing.expectEqualStrings("not a btrfs file system", reason(error.NotBtrfs));
    try std.testing.expectEqualStrings("in use", reason(error.DeviceBusy));
    try std.testing.expectEqualStrings("no such device", reason(error.NoDevice));
    try std.testing.expectEqualStrings("name too long", reason(error.NameTooLong));
    try std.testing.expectEqualStrings("invalid name", reason(error.BadPathName));
}

test "other errors fall back to the error name" {
    try std.testing.expectEqualStrings("Unexpected", reason(error.Unexpected));
}

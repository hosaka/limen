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
        else => @errorName(err),
    };
}

test "known errors read as sentences" {
    try std.testing.expectEqualStrings("no such file or directory", reason(error.FileNotFound));
    try std.testing.expectEqualStrings("permission denied", reason(error.AccessDenied));
    try std.testing.expectEqualStrings("permission denied", reason(error.PermissionDenied));
    try std.testing.expectEqualStrings("file too large", reason(error.StreamTooLong));
}

test "file system errors" {
    try std.testing.expectEqualStrings("file system error", reason(error.FileSystem));
    try std.testing.expectEqualStrings("too many levels of symbolic links", reason(error.SymLinkLoop));
}

test "directory errors" {
    try std.testing.expectEqualStrings("not a directory", reason(error.NotDir));
}

test "record errors" {
    try std.testing.expectEqualStrings("malformed record", reason(error.Malformed));
    try std.testing.expectEqualStrings("unknown record format", reason(error.UnknownFormat));
}

test "other errors fall back to the error name" {
    try std.testing.expectEqualStrings("Unexpected", reason(error.Unexpected));
}

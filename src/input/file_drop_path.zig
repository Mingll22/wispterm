//! Format file references for the chat composer and terminal input.
//!
//! No platform/AppWindow imports so it runs in the fast test suite (mirrors
//! assistant/conversation/layout.zig / assistant/sidebar/panel.zig). The drop pipeline
//! (src/input/clipboard.zig) calls this to turn an OS-provided absolute path
//! into the text inserted at the composer cursor.

const std = @import("std");

/// Returns the composer text for a dropped file `raw` path. If `raw` contains
/// ASCII whitespace it is single-quoted (POSIX `'\''` escaping for embedded
/// single quotes); otherwise it is inserted verbatim. A single trailing space
/// is always appended so successive drops / continued typing stay separated.
/// Caller owns the returned slice.
pub fn formatDroppedPath(allocator: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    if (needsQuoting(raw)) {
        try out.append(allocator, '\'');
        for (raw) |ch| {
            if (ch == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, ch);
            }
        }
        try out.append(allocator, '\'');
    } else {
        try out.appendSlice(allocator, raw);
    }
    try out.append(allocator, ' ');
    return out.toOwnedSlice(allocator);
}

pub const TerminalSyntax = enum { windows, powershell, posix };

/// Append a path to pasted terminal input, separated from surrounding text.
/// The clipboard contents form one paste without sending an Enter key.
pub fn appendTerminalPath(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    path: []const u8,
    syntax: TerminalSyntax,
) !void {
    for (path) |byte| {
        if (std.ascii.isControl(byte)) return error.InvalidClipboardFilePath;
    }

    const special = switch (syntax) {
        .windows => " &()^!%",
        .powershell => " &'()[]{};,`$#@",
        .posix => " \\\"'`$&;|()<>*?!#[]{}~",
    };
    if (out.items.len == 0) try out.append(allocator, ' ');
    if (std.mem.indexOfAny(u8, path, special) == null) {
        try out.appendSlice(allocator, path);
    } else if (syntax == .windows) {
        try out.append(allocator, '"');
        try out.appendSlice(allocator, path);
        try out.append(allocator, '"');
    } else {
        try out.append(allocator, '\'');
        for (path) |byte| {
            if (byte == '\'') {
                try out.appendSlice(allocator, if (syntax == .posix) "'\\''" else "''");
            } else {
                try out.append(allocator, byte);
            }
        }
        try out.append(allocator, '\'');
    }
    try out.append(allocator, ' ');
}

test "terminal file paths use the destination's quoting and reject line breaks" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try appendTerminalPath(&out, allocator, "C:\\文档\\a b.txt", .windows);
    try std.testing.expectEqualStrings(" \"C:\\文档\\a b.txt\" ", out.items);
    out.clearRetainingCapacity();

    try appendTerminalPath(&out, allocator, "C:\\文档\\a '$name'.txt", .powershell);
    try std.testing.expectEqualStrings(" 'C:\\文档\\a ''$name''.txt' ", out.items);
    out.clearRetainingCapacity();

    try appendTerminalPath(&out, allocator, "/mnt/c/文档/a '$name'.txt", .posix);
    try std.testing.expectEqualStrings(" '/mnt/c/文档/a '\\''$name'\\''.txt' ", out.items);
    out.clearRetainingCapacity();

    try std.testing.expectError(error.InvalidClipboardFilePath, appendTerminalPath(&out, allocator, "/mnt/c/a\nb", .posix));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "terminal file lists add a single space between and around path tokens" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try appendTerminalPath(&out, allocator, "/mnt/f/one.txt", .posix);
    try appendTerminalPath(&out, allocator, "/mnt/f/two files.txt", .posix);
    try std.testing.expectEqualStrings(" /mnt/f/one.txt '/mnt/f/two files.txt' ", out.items);
}

fn needsQuoting(raw: []const u8) bool {
    for (raw) |ch| {
        if (std.ascii.isWhitespace(ch)) return true;
    }
    return false;
}

test "formatDroppedPath leaves a space-free path verbatim with trailing space" {
    const out = try formatDroppedPath(std.testing.allocator, "/home/me/file.txt");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("/home/me/file.txt ", out);
}

test "formatDroppedPath single-quotes a path containing a space" {
    const out = try formatDroppedPath(std.testing.allocator, "/home/me/my file.txt");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("'/home/me/my file.txt' ", out);
}

test "formatDroppedPath escapes embedded single quotes when quoting" {
    const out = try formatDroppedPath(std.testing.allocator, "/home/me/a 'b'.txt");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("'/home/me/a '\\''b'\\''.txt' ", out);
}

test "formatDroppedPath always appends exactly one trailing space" {
    const out = try formatDroppedPath(std.testing.allocator, "plain");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("plain ", out);
}

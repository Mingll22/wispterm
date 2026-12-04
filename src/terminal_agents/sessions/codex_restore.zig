//! Exact, per-pane Codex resume metadata. Never replay terminal input.
const std = @import("std");
const history_resume = @import("resume.zig");

pub const Snapshot = struct {
    id: []const u8,
    profile: []const u8 = "",
};

pub const Session = struct {
    id: [36]u8,
    profile_buf: [64]u8 = undefined,
    profile_len: usize,

    pub fn init(snap: Snapshot) ?Session {
        if (snap.id.len != 36 or snap.profile.len > 64) return null;
        for (snap.id, 0..) |ch, i| {
            switch (i) {
                8, 13, 18, 23 => if (ch != '-') return null,
                else => if (!std.ascii.isHex(ch)) return null,
            }
        }
        for (snap.profile) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return null;
        }
        if (std.mem.startsWith(u8, snap.profile, "-")) return null;
        var self: Session = .{ .id = snap.id[0..36].*, .profile_len = snap.profile.len };
        @memcpy(self.profile_buf[0..snap.profile.len], snap.profile);
        return self;
    }

    pub fn snapshot(self: *const Session, allocator: std.mem.Allocator) !Snapshot {
        const id = try allocator.dupe(u8, &self.id);
        errdefer allocator.free(id);
        return .{
            .id = id,
            .profile = try allocator.dupe(u8, self.profile_buf[0..self.profile_len]),
        };
    }

    /// Starts Codex in the saved project. If the directory or session is
    /// unavailable, its diagnostic stays visible in the returned login shell.
    pub fn posixStartup(self: Session, cwd: []const u8, out: []u8) ![]const u8 {
        if (!std.mem.startsWith(u8, cwd, "/") or std.mem.indexOfScalar(u8, cwd, 0) != null) return error.InvalidProjectDirectory;
        var command_buf: [128]u8 = undefined;
        const profile = self.profile_buf[0..self.profile_len];
        const command = if (profile.len == 0)
            try std.fmt.bufPrint(&command_buf, "codex resume {s}", .{&self.id})
        else
            try std.fmt.bufPrint(&command_buf, "codex --profile {s} resume {s}", .{ profile, &self.id });
        var uri_buf: [1536]u8 = undefined;
        var uri = std.Io.Writer.fixed(&uri_buf);
        try std.Uri.Component.percentEncode(&uri, cwd, isUriPathByte);
        // The PTY reports its own identity after cd succeeds, including when
        // the newly started Codex does not have the optional hook installed.
        var launch_buf: [2048]u8 = undefined;
        const launch = try std.fmt.bufPrint(
            &launch_buf,
            "{{ printf '\\033]7;file://%s\\007\\033]7748;wispterm-agent;app=codex;state=idle;session_id={s};profile={s}\\007' '{s}'; {s}; }}",
            .{ &self.id, profile, uri.buffered(), command },
        );
        var checked_buf: [4096]u8 = undefined;
        const checked = try history_resume.posixCdThen(launch, cwd, &checked_buf);
        var startup_buf: [4608]u8 = undefined;
        const startup = try std.fmt.bufPrint(
            &startup_buf,
            "{s}; printf '\\033]7748;wispterm-agent;state=none;app=codex;session_id={s}\\007'; exec \"${{SHELL:-/bin/sh}}\" -l",
            .{ checked, &self.id },
        );
        return history_resume.posixUserShellCommand(startup, out);
    }
};

fn isUriPathByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "/-._~", ch) != null;
}

test "Codex startup resumes only the exact session and validates the profile" {
    const id = "019432fd-8ef3-7dc3-88ed-6128198fc123";
    const session = Session.init(.{ .id = id, .profile = "code" }).?;
    try std.testing.expect(Session.init(.{ .id = "--last" }) == null);
    try std.testing.expect(Session.init(.{ .id = id, .profile = "a; id" }) == null);
    try std.testing.expect(Session.init(.{ .id = id, .profile = "--dangerously-bypass-approvals-and-sandbox" }) == null);
    var buf: [6000]u8 = undefined;
    const cmd = try session.posixStartup("/home/me/a 'quote'", &buf);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "codex --profile code resume " ++ id) != null);
    try std.testing.expectError(error.InvalidProjectDirectory, session.posixStartup("relative", &buf));
}

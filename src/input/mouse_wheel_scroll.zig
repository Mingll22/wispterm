const std = @import("std");

/// A desktop wheel detent carries 120 units. Native viewport and alternate
/// screen scrolling use Ghostty's three rows per detent. On Windows, an
/// application tracking mouse input receives one report per detent, as in
/// Windows Terminal, and controls its own line count.
const delta_per_notch = 120;
const delta_per_row = delta_per_notch / 3;

pub const Unit = enum { row, mouse_report };

/// Per-surface fractional wheel motion. A remainder belongs to the mode that
/// collected it, so entry to and exit from mouse reporting start a fresh step.
pub const Accumulator = struct {
    pending_delta: i16 = 0,
    unit: Unit = .row,

    pub fn feed(self: *Accumulator, delta: i16, unit: Unit) isize {
        if (self.unit != unit) {
            self.pending_delta = 0;
            self.unit = unit;
        }
        // A reversal starts a new mouse-report gesture. Viewport motion keeps
        // Ghostty's signed remainder and can undo a partial row instead.
        if (unit == .mouse_report and ((delta < 0 and self.pending_delta > 0) or
            (delta > 0 and self.pending_delta < 0))) self.pending_delta = 0;

        const step: i32 = switch (unit) {
            .row => delta_per_row,
            .mouse_report => delta_per_notch,
        };
        const total = @as(i32, self.pending_delta) + delta;
        self.pending_delta = @intCast(@rem(total, step));
        return @divTrunc(total, step);
    }
};

pub const RepaintFlags = struct {
    force_rebuild: bool,
    cells_valid: bool,
};

pub fn repaintFlagsForViewportScroll(delta_rows: isize) ?RepaintFlags {
    if (delta_rows == 0) return null;
    return .{
        .force_rebuild = true,
        .cells_valid = false,
    };
}

test "viewport wheel scroll requests a repaint when rows move" {
    const flags = repaintFlagsForViewportScroll(-3) orelse return error.ExpectedRepaint;
    try std.testing.expect(flags.force_rebuild);
    try std.testing.expect(!flags.cells_valid);
}

test "zero-row wheel scroll does not request a repaint" {
    try std.testing.expect(repaintFlagsForViewportScroll(0) == null);
}

test "a full detent scrolls three rows with nothing left over" {
    var acc: Accumulator = .{};
    try std.testing.expectEqual(@as(isize, 3), acc.feed(120, .row));
    try std.testing.expectEqual(@as(i16, 0), acc.pending_delta);
    try std.testing.expectEqual(@as(isize, -6), acc.feed(-240, .row));
    try std.testing.expectEqual(@as(i16, 0), acc.pending_delta);
}

test "small deltas accumulate into rows instead of one row per event" {
    var acc: Accumulator = .{};
    // A detent delivered as 12 touchpad events of 10: 3 rows in total, not 12.
    var rows: isize = 0;
    var events_with_rows: usize = 0;
    for (0..12) |_| {
        const step = acc.feed(10, .row);
        rows += step;
        if (step != 0) events_with_rows += 1;
    }
    try std.testing.expectEqual(@as(isize, 3), rows);
    try std.testing.expectEqual(@as(usize, 3), events_with_rows);
}

test "sub-row deltas are kept, not dropped" {
    var acc: Accumulator = .{};
    // 30 is three quarters of a row: nothing yet, then a row on the second.
    try std.testing.expectEqual(@as(isize, 0), acc.feed(30, .row));
    try std.testing.expectEqual(@as(isize, 1), acc.feed(30, .row));
    try std.testing.expectEqual(@as(i16, 20), acc.pending_delta);
}

test "reversing direction undoes the pending remainder first" {
    var acc: Accumulator = .{};
    try std.testing.expectEqual(@as(isize, 0), acc.feed(30, .row));
    try std.testing.expectEqual(@as(isize, 0), acc.feed(-30, .row));
    try std.testing.expectEqual(@as(isize, -1), acc.feed(-40, .row));
}

test "the extreme deltas stay in range" {
    var acc: Accumulator = .{};
    try std.testing.expectEqual(@as(isize, 819), acc.feed(32767, .row));
    try std.testing.expectEqual(@as(isize, -819), acc.feed(-32768, .row));
}

test "Windows mouse reporting sends one report per wheel detent" {
    var acc: Accumulator = .{};
    try std.testing.expectEqual(@as(isize, 1), acc.feed(120, .mouse_report));
    try std.testing.expectEqual(@as(isize, -2), acc.feed(-240, .mouse_report));
    try std.testing.expectEqual(@as(i16, 0), acc.pending_delta);
}

test "partial and reversing mouse-report deltas follow separate gestures" {
    var acc: Accumulator = .{};
    for (0..11) |_| try std.testing.expectEqual(@as(isize, 0), acc.feed(10, .mouse_report));
    try std.testing.expectEqual(@as(isize, 1), acc.feed(10, .mouse_report));
    try std.testing.expectEqual(@as(isize, 0), acc.feed(90, .mouse_report));
    try std.testing.expectEqual(@as(isize, 0), acc.feed(-60, .mouse_report));
    try std.testing.expectEqual(@as(isize, -1), acc.feed(-60, .mouse_report));
}

test "wheel remainder stays with its surface and mode" {
    var first: Accumulator = .{};
    var second: Accumulator = .{};
    try std.testing.expectEqual(@as(isize, 0), first.feed(90, .mouse_report));
    try std.testing.expectEqual(@as(isize, 0), second.feed(30, .mouse_report));
    try std.testing.expectEqual(@as(isize, 1), first.feed(30, .mouse_report));
    try std.testing.expectEqual(@as(isize, 0), second.feed(20, .row));
    try std.testing.expectEqual(@as(isize, 0), second.feed(110, .mouse_report));
    try std.testing.expectEqual(@as(isize, 1), second.feed(10, .mouse_report));
}

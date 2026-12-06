const std = @import("std");

pub const Point = struct {
    x: usize,
    y: usize,
};

pub fn candidateScore(anchor: Point, candidate: Point) usize {
    const row_distance = absDiff(anchor.y, candidate.y);
    const col_distance = absDiff(anchor.x, candidate.x);
    return row_distance * 4096 + col_distance;
}

pub fn isBetterCandidate(anchor: Point, current: ?Point, candidate: Point) bool {
    const current_point = current orelse return true;
    const candidate_score = candidateScore(anchor, candidate);
    const current_score = candidateScore(anchor, current_point);
    if (candidate_score != current_score) return candidate_score < current_score;
    if (candidate.y != current_point.y) return candidate.y > current_point.y;
    return candidate.x < current_point.x;
}

fn absDiff(a: usize, b: usize) usize {
    return if (a > b) a - b else b - a;
}

pub const Source = enum { terminal_cursor, visual_inverse };

pub const Sample = struct {
    x: i64,
    y: i64,
    source: Source,

    pub fn eql(self: Sample, other: Sample) bool {
        return self.x == other.x and self.y == other.y and self.source == other.source;
    }
};

pub const PixelPos = struct { x: f32, y: f32 };

/// Cell (caret_x, caret_y) -> pixel position, given the surface origin (window
/// or split-rect top-left), cell padding, and cell size. Pure placement math.
pub fn pixelPosition(
    caret_x: usize,
    caret_y: usize,
    origin_x: f32,
    origin_y: f32,
    pad_left: u32,
    pad_top: u32,
    cell_w: f32,
    cell_h: f32,
) PixelPos {
    return .{
        .x = origin_x + @as(f32, @floatFromInt(pad_left)) + @as(f32, @floatFromInt(caret_x)) * cell_w,
        .y = origin_y + @as(f32, @floatFromInt(pad_top)) + @as(f32, @floatFromInt(caret_y)) * cell_h,
    };
}

/// Decides when an IME caret sample is stable enough to push to the OS. A
/// `terminal_cursor` sample must repeat on two consecutive frames at the same
/// position before it commits (skips single-frame transients during TUI status
/// repaints); a `visual_inverse` sample (an app-drawn stable cell) commits
/// immediately. A sample equal to the already-committed one is a no-op.
pub const StabilityTracker = struct {
    // {-1,-1} is a sentinel for "no sample seen yet" — real caret coords are
    // usize values cast to i64, so they never collide with it.
    last_sample: Sample = .{ .x = -1, .y = -1, .source = .terminal_cursor },
    committed: Sample = .{ .x = -1, .y = -1, .source = .terminal_cursor },

    /// Returns the sample to commit (push to the OS), or null to skip this frame.
    pub fn commit(self: *StabilityTracker, sample: Sample) ?Sample {
        if (sample.source == .terminal_cursor) {
            if (!sample.eql(self.last_sample)) {
                self.last_sample = sample;
                return null;
            }
        } else {
            self.last_sample = sample;
        }
        if (sample.eql(self.committed)) return null;
        self.committed = sample;
        return sample;
    }
};

pub const WindowState = struct {
    // TUIs can temporarily save and move the cursor while drawing. Retain the
    // stable grid anchor during composition and update its position on resize.
    tracker: StabilityTracker = .{},
    surface: ?*const anyopaque = null,
    composing: bool = false,
    display: union(enum) { overlay, hidden, terminal: []const u8 } = .overlay,

    pub fn shouldSampleCursor(self: WindowState, composing: bool) bool {
        return !composing or !self.composing or self.tracker.committed.x < 0;
    }

    pub fn updateAnchor(self: *WindowState, composing: bool, sample: ?Sample) ?Sample {
        if (sample) |point| {
            if (composing and !self.composing) {
                // The first visible composition frame has the current cursor.
                // Its previous position may have been stable before the last edit.
                self.tracker = .{ .last_sample = point, .committed = point };
            } else {
                _ = self.tracker.commit(point);
            }
        }
        self.composing = composing;
        return if (self.tracker.committed.x >= 0) self.tracker.committed else sample;
    }
};

pub const Span = struct {
    row: usize,
    start: usize,
    end: usize,

    /// Reserve the composition cells without overwriting the text after the
    /// caret. A whole glyph must still fit inside the pane after translation.
    pub fn displayColumn(self: Span, row: usize, col: usize, width: usize, cols: usize) ?usize {
        if (row != self.row) return col;
        if (col < self.start) return if (col + width <= self.start) col else null;
        const shifted = col + self.end - self.start;
        return if (shifted + width <= cols) shifted else null;
    }
};

pub const Preedit = struct {
    text: []const u8,
    span: Span,
};

/// Keep the composition in the pane and discard whole leading characters
/// only if the complete preedit is wider than the pane.
pub fn fitPreedit(text: []const u8, row: usize, col: usize, cols: usize, cellWidth: anytype) ?Preedit {
    const view = std.unicode.Utf8View.init(text) catch return null;
    var it = view.iterator();
    var width: usize = 0;
    while (it.nextCodepoint()) |cp| width += cellWidth(cp);

    it = view.iterator();
    while (width > cols) width -= cellWidth(it.nextCodepoint().?);
    if (width == 0) return null;

    // A clipped suffix must not begin with a combining mark detached from
    // the character that preceded it.
    var start_byte = it.i;
    while (it.nextCodepoint()) |cp| {
        if (cellWidth(cp) != 0) break;
        start_byte = it.i;
    }
    const start = @min(col, cols - width);
    return .{ .text = text[start_byte..], .span = .{ .row = row, .start = start, .end = start + width } };
}

/// Return a stable caret on the live grid. A history viewport does not own the
/// application's active text input and must not be scanned for inverse cells.
pub fn terminalSample(terminal: anytype) ?Sample {
    const screen = terminal.screens.active;
    if (screen.pages.viewport != .active) return null;

    const anchor: Point = .{ .x = screen.cursor.x, .y = screen.cursor.y };
    if (!terminal.modes.get(.cursor_visible)) {
        if (visualInverseCaret(terminal, anchor)) |point| {
            return .{ .x = @intCast(point.x), .y = @intCast(point.y), .source = .visual_inverse };
        }
    }
    return .{ .x = @intCast(anchor.x), .y = @intCast(anchor.y), .source = .terminal_cursor };
}

fn visualInverseCaret(terminal: anytype, anchor: Point) ?Point {
    const screen = terminal.screens.active;
    var best: ?Point = null;
    var rows = screen.pages.rowIterator(.right_down, .{ .viewport = .{} }, null);
    var row: usize = 0;
    while (rows.next()) |pin| : (row += 1) {
        const page = &pin.node.data;
        const cells = page.getCells(pin.rowAndCell().row);
        const limit = @min(cells.len, terminal.cols);
        var col: usize = 0;
        while (col < limit) {
            if (!inverseBlank(page, &cells[col])) {
                col += 1;
                continue;
            }
            const start = col;
            while (col < limit and inverseBlank(page, &cells[col])) : (col += 1) {}
            const point: Point = .{ .x = start, .y = row };
            if (col - start <= 2 and isBetterCandidate(anchor, best, point)) best = point;
        }
    }
    return best;
}

fn inverseBlank(page: anytype, cell: anytype) bool {
    const cp = cell.codepoint();
    if (cp != 0 and cp != ' ') return false;
    if (cell.wide == .spacer_tail or cell.wide == .spacer_head or !cell.hasStyling()) return false;
    return page.styles.get(page.memory, cell.style_id).flags.inverse;
}

test "preedit fits the pane and leaves complete suffix glyphs visible" {
    const width = struct {
        fn get(cp: u21) usize {
            return switch (cp) {
                0x4e2d => 2,
                0x0301 => 0,
                else => 1,
            };
        }
    }.get;
    const shifted = fitPreedit("a中", 4, 7, 8, width).?;
    try std.testing.expectEqual(Span{ .row = 4, .start = 5, .end = 8 }, shifted.span);
    try std.testing.expectEqual(@as(?usize, null), shifted.span.displayColumn(4, 4, 2, 8));
    try std.testing.expectEqual(@as(?usize, 4), shifted.span.displayColumn(4, 4, 1, 8));
    try std.testing.expectEqual(@as(?usize, 5), shifted.span.displayColumn(3, 5, 1, 8));

    // The existing closing bracket at the caret moves past the composition.
    const inline_span = fitPreedit("qis", 4, 2, 8, width).?.span;
    try std.testing.expectEqual(@as(?usize, 5), inline_span.displayColumn(4, 2, 1, 8));
    try std.testing.expectEqual(@as(?usize, null), inline_span.displayColumn(4, 4, 2, 8));
    const clipped = fitPreedit("中́abc", 4, 2, 3, width).?;
    try std.testing.expectEqualStrings("abc", clipped.text);
    try std.testing.expect(fitPreedit("中", 4, 0, 1, width) == null);
}

test "pixelPosition places cell by origin, padding, and cell size" {
    const p = pixelPosition(2, 3, 100, 30, 5, 7, 10, 20);
    try std.testing.expectEqual(@as(f32, 100 + 5 + 2 * 10), p.x);
    try std.testing.expectEqual(@as(f32, 30 + 7 + 3 * 20), p.y);
}

test "terminal_cursor caret requires two identical frames to commit" {
    var t: StabilityTracker = .{};
    const s: Sample = .{ .x = 4, .y = 9, .source = .terminal_cursor };
    try std.testing.expectEqual(@as(?Sample, null), t.commit(s));
    try std.testing.expectEqual(s, t.commit(s).?);
    try std.testing.expectEqual(@as(?Sample, null), t.commit(s));
}

test "a moved terminal_cursor caret re-arms the two-frame wait" {
    var t: StabilityTracker = .{};
    const a: Sample = .{ .x = 4, .y = 9, .source = .terminal_cursor };
    _ = t.commit(a);
    try std.testing.expectEqual(a, t.commit(a).?);
    const b: Sample = .{ .x = 5, .y = 9, .source = .terminal_cursor };
    try std.testing.expectEqual(@as(?Sample, null), t.commit(b));
    try std.testing.expectEqual(b, t.commit(b).?);
}

test "composition starts at the latest visible cursor and keeps its anchor" {
    var window: WindowState = .{};
    const before_suffix: Sample = .{ .x = 14, .y = 2, .source = .terminal_cursor };
    const end_of_line: Sample = .{ .x = 18, .y = 2, .source = .terminal_cursor };
    _ = window.updateAnchor(false, before_suffix);
    _ = window.updateAnchor(false, before_suffix);

    try std.testing.expect(window.shouldSampleCursor(true));
    try std.testing.expectEqual(end_of_line, window.updateAnchor(true, end_of_line).?);
    try std.testing.expect(!window.shouldSampleCursor(true));
    try std.testing.expectEqual(end_of_line, window.updateAnchor(true, null).?);

    // Once composition ends, normal stabilization applies to the next edit.
    try std.testing.expect(window.shouldSampleCursor(false));
    try std.testing.expectEqual(end_of_line, window.updateAnchor(false, before_suffix).?);
    try std.testing.expectEqual(before_suffix, window.updateAnchor(false, before_suffix).?);
}

test "visual_inverse caret commits immediately" {
    var t: StabilityTracker = .{};
    const v: Sample = .{ .x = 7, .y = 2, .source = .visual_inverse };
    try std.testing.expectEqual(v, t.commit(v).?);
    try std.testing.expectEqual(@as(?Sample, null), t.commit(v));
    // A moved visual_inverse caret also commits immediately (no two-frame wait).
    const v2: Sample = .{ .x = 9, .y = 2, .source = .visual_inverse };
    try std.testing.expectEqual(v2, t.commit(v2).?);
}

test "IME visual caret prefers nearest candidate to terminal anchor" {
    const anchor: Point = .{ .x = 4, .y = 20 };
    const near: Point = .{ .x = 5, .y = 20 };
    const far_right: Point = .{ .x = 100, .y = 20 };

    try std.testing.expect(isBetterCandidate(anchor, null, far_right));
    try std.testing.expect(isBetterCandidate(anchor, far_right, near));
    try std.testing.expect(!isBetterCandidate(anchor, near, far_right));
}

test "IME visual caret ranks row distance ahead of column distance" {
    const anchor: Point = .{ .x = 60, .y = 12 };
    const same_row: Point = .{ .x = 12, .y = 12 };
    const next_row_near_x: Point = .{ .x = 60, .y = 13 };

    try std.testing.expect(isBetterCandidate(anchor, next_row_near_x, same_row));
}

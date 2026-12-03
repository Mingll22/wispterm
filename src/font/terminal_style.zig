//! Style state and decoration masks for terminal text.
const std = @import("std");

pub const Glyph = packed struct(u2) {
    bold: bool = false,
    italic: bool = false,

    pub fn cacheKey(self: Glyph, codepoint: u32) u32 {
        const flags: u2 = @bitCast(self);
        return codepoint | (@as(u32, flags) << 21);
    }
};

pub const Underline = enum(u3) { none, single, double, curly, dotted, dashed };

pub const Decoration = enum(u3) {
    underline,
    double_underline,
    curly_underline,
    dotted_underline,
    dashed_underline,
    overline,
    strikethrough,
};

pub fn underlineDecoration(underline: Underline) ?Decoration {
    return switch (underline) {
        .none => null,
        .single => .underline,
        .double => .double_underline,
        .curly => .curly_underline,
        .dotted => .dotted_underline,
        .dashed => .dashed_underline,
    };
}

/// Paint a tiled decoration in top-down atlas order, using the same terminal
/// baseline and cell size as the text. Wide cells repeat the one-cell pattern.
pub fn paintDecoration(pixels: []u8, width: usize, span: usize, height: usize, baseline: usize, thickness: usize, decoration: Decoration) void {
    const stride = width * span;
    std.debug.assert(pixels.len == stride * height);
    const stroke = std.math.clamp(thickness, 1, height);
    const baseline_y = height -| baseline;
    const underline_y = @min(baseline_y + 1, height - stroke);
    const double_y = @min(underline_y, height -| (stroke * 2 + 1));
    const amplitude = @max(1, width / 6);
    const curly_y = @min(underline_y, height -| (stroke + amplitude));

    for (0..stride) |x| {
        const cell_x = x % width;
        switch (decoration) {
            .underline => paintColumn(pixels, stride, x, underline_y, stroke),
            .double_underline => {
                paintColumn(pixels, stride, x, double_y, stroke);
                paintColumn(pixels, stride, x, @min(double_y + stroke + 1, height - stroke), stroke);
            },
            .curly_underline => {
                const phase = @as(f64, @floatFromInt(cell_x)) / @as(f64, @floatFromInt(width));
                const wave = (1.0 - @cos(2.0 * std.math.pi * phase)) / 2.0;
                const offset: usize = @intFromFloat(@round(wave * @as(f64, @floatFromInt(amplitude))));
                paintColumn(pixels, stride, x, @min(curly_y + offset, height - stroke), stroke);
            },
            .dotted_underline => {
                if (cell_x % (stroke * 2) < stroke) paintColumn(pixels, stride, x, underline_y, stroke);
            },
            .dashed_underline => {
                if (cell_x < @max(1, width * 3 / 4)) paintColumn(pixels, stride, x, underline_y, stroke);
            },
            .overline => paintColumn(pixels, stride, x, 0, stroke),
            .strikethrough => paintColumn(pixels, stride, x, @min(baseline_y / 2, height - stroke), stroke),
        }
    }
}

fn paintColumn(pixels: []u8, stride: usize, x: usize, top: usize, thickness: usize) void {
    for (top..top + thickness) |y| pixels[y * stride + x] = 255;
}

test "ANSI styles use distinct glyph cache entries" {
    const regular: Glyph = .{};
    const bold: Glyph = .{ .bold = true };
    const italic: Glyph = .{ .italic = true };
    const bold_italic: Glyph = .{ .bold = true, .italic = true };
    try std.testing.expect(regular.cacheKey(0x91cd) != bold.cacheKey(0x91cd));
    try std.testing.expect(bold.cacheKey(0x91cd) != italic.cacheKey(0x91cd));
    try std.testing.expect(italic.cacheKey(0x91cd) != bold_italic.cacheKey(0x91cd));
}

test "double and dashed underlines span both columns of a wide glyph" {
    const width = 8;
    const height = 20;
    var pixels = [_]u8{0} ** (width * 2 * height);
    paintDecoration(&pixels, width, 2, height, 4, 1, .double_underline);
    for (pixels[17 * 16 .. 18 * 16]) |value| try std.testing.expectEqual(@as(u8, 255), value);
    for (pixels[18 * 16 .. 19 * 16]) |value| try std.testing.expectEqual(@as(u8, 0), value);
    for (pixels[19 * 16 .. 20 * 16]) |value| try std.testing.expectEqual(@as(u8, 255), value);

    @memset(&pixels, 0);
    paintDecoration(&pixels, width, 2, height, 4, 1, .dashed_underline);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 255, 255, 0, 0 }, pixels[17 * 16 .. 17 * 16 + 8]);
    try std.testing.expectEqualSlices(u8, pixels[17 * 16 .. 17 * 16 + 8], pixels[17 * 16 + 8 .. 18 * 16]);
}

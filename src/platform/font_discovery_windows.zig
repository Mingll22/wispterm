//! DirectWrite font discovery and fallback for Windows
//!
//! This module provides font discovery using Windows DirectWrite API.
//! It allows finding fonts by name and provides fallback fonts for
//! characters not supported by the primary font.
//!
//! Based on Alacritty's crossfont implementation.

const std = @import("std");
const Allocator = std.mem.Allocator;

// Windows API imports
const windows = std.os.windows;
const HRESULT = windows.HRESULT;
const BOOL = windows.BOOL;
const GUID = windows.GUID;
const UINT32 = u32;
const UINT16 = u16;
const FLOAT = f32;
const WCHAR = u16;
const HMODULE = windows.HMODULE;

// COM base interface
const IUnknown = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IUnknown, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IUnknown) callconv(.c) u32,
        Release: *const fn (*IUnknown) callconv(.c) u32,
    };

    pub fn release(self: *IUnknown) void {
        _ = self.vtable.Release(self);
    }
};

const GlyphMask = @import("font_backend.zig").GlyphMask;
const GlyphCoverage = @import("font_backend.zig").GlyphCoverage;

const IID_IDWriteFontFace2 = GUID{
    .Data1 = 0xd8b768ff,
    .Data2 = 0x64bc,
    .Data3 = 0x4e66,
    .Data4 = .{ 0x98, 0x2b, 0xec, 0x8e, 0x87, 0xf6, 0x93, 0xf7 },
};

const IID_IDWriteRenderingParams1 = GUID{
    .Data1 = 0x94413cf4,
    .Data2 = 0xa6fc,
    .Data3 = 0x4248,
    .Data4 = .{ 0x8b, 0x50, 0x66, 0x74, 0x34, 0x8f, 0xca, 0xd3 },
};

// DirectWrite GUIDs
const IID_IDWriteFactory2 = GUID{
    .Data1 = 0x0439fc60,
    .Data2 = 0xca44,
    .Data3 = 0x4994,
    .Data4 = .{ 0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec },
};

const IID_IDWriteFactory = GUID{
    .Data1 = 0xb859ee5a,
    .Data2 = 0xd838,
    .Data3 = 0x4b5b,
    .Data4 = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 },
};

const CLSID_DWriteFactory = GUID{
    .Data1 = 0xb859ee5a,
    .Data2 = 0xd838,
    .Data3 = 0x4b5b,
    .Data4 = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 },
};

// DirectWrite enums
pub const DWRITE_FACTORY_TYPE = enum(u32) {
    SHARED = 0,
    ISOLATED = 1,
};

pub const DWRITE_FONT_WEIGHT = enum(u32) {
    THIN = 100,
    EXTRA_LIGHT = 200,
    LIGHT = 300,
    SEMI_LIGHT = 350,
    NORMAL = 400,
    MEDIUM = 500,
    SEMI_BOLD = 600,
    BOLD = 700,
    EXTRA_BOLD = 800,
    BLACK = 900,
    EXTRA_BLACK = 950,
};

pub fn fontWeightFromValue(value: u16) DWRITE_FONT_WEIGHT {
    return switch (value) {
        100 => .THIN,
        200 => .EXTRA_LIGHT,
        300 => .LIGHT,
        350 => .SEMI_LIGHT,
        400 => .NORMAL,
        500 => .MEDIUM,
        600 => .SEMI_BOLD,
        700 => .BOLD,
        800 => .EXTRA_BOLD,
        900 => .BLACK,
        950 => .EXTRA_BLACK,
        else => .NORMAL,
    };
}

pub const DWRITE_FONT_STYLE = enum(u32) {
    NORMAL = 0,
    OBLIQUE = 1,
    ITALIC = 2,
};

pub const DWRITE_FONT_STRETCH = enum(u32) {
    UNDEFINED = 0,
    ULTRA_CONDENSED = 1,
    EXTRA_CONDENSED = 2,
    CONDENSED = 3,
    SEMI_CONDENSED = 4,
    NORMAL = 5,
    SEMI_EXPANDED = 6,
    EXPANDED = 7,
    EXTRA_EXPANDED = 8,
    ULTRA_EXPANDED = 9,
};

// DirectWrite structures
pub const DWRITE_FONT_METRICS = extern struct {
    designUnitsPerEm: UINT16,
    ascent: UINT16,
    descent: UINT16,
    lineGap: i16,
    capHeight: UINT16,
    xHeight: UINT16,
    underlinePosition: i16,
    underlineThickness: UINT16,
    strikethroughPosition: i16,
    strikethroughThickness: UINT16,
};

pub const DWRITE_GLYPH_METRICS = extern struct {
    leftSideBearing: i32,
    advanceWidth: u32,
    rightSideBearing: i32,
    topSideBearing: i32,
    advanceHeight: u32,
    bottomSideBearing: i32,
    verticalOriginY: i32,
};

pub const DWRITE_GLYPH_OFFSET = extern struct {
    advanceOffset: FLOAT,
    ascenderOffset: FLOAT,
};

pub const DWRITE_GLYPH_RUN = extern struct {
    fontFace: ?*IDWriteFontFace,
    fontEmSize: FLOAT,
    glyphCount: UINT32,
    glyphIndices: [*]const UINT16,
    glyphAdvances: ?[*]const FLOAT,
    glyphOffsets: ?[*]const DWRITE_GLYPH_OFFSET,
    isSideways: BOOL,
    bidiLevel: UINT32,
};

// Forward declarations for DirectWrite interfaces
pub const IDWriteFactory = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDWriteFactory, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFactory) callconv(.c) u32,
        Release: *const fn (*IDWriteFactory) callconv(.c) u32,
        // IDWriteFactory
        GetSystemFontCollection: *const fn (*IDWriteFactory, *?*IDWriteFontCollection, BOOL) callconv(.c) HRESULT,
        CreateCustomFontCollection: *const anyopaque,
        RegisterFontCollectionLoader: *const anyopaque,
        UnregisterFontCollectionLoader: *const anyopaque,
        CreateFontFileReference: *const anyopaque,
        CreateCustomFontFileReference: *const anyopaque,
        CreateFontFace: *const fn (
            *IDWriteFactory,
            DWRITE_FONT_FACE_TYPE,
            UINT32,
            [*]const ?*IDWriteFontFile,
            UINT32,
            DWRITE_FONT_SIMULATIONS,
            *?*IDWriteFontFace,
        ) callconv(.c) HRESULT,
        CreateRenderingParams: *const fn (*IDWriteFactory, *?*IDWriteRenderingParams) callconv(.c) HRESULT,
        CreateMonitorRenderingParams: *const anyopaque,
        CreateCustomRenderingParams: *const anyopaque,
        RegisterFontFileLoader: *const anyopaque,
        UnregisterFontFileLoader: *const anyopaque,
        CreateTextFormat: *const fn (
            *IDWriteFactory,
            [*:0]const WCHAR, // fontFamilyName
            ?*IDWriteFontCollection, // fontCollection
            DWRITE_FONT_WEIGHT,
            DWRITE_FONT_STYLE,
            DWRITE_FONT_STRETCH,
            FLOAT, // fontSize
            [*:0]const WCHAR, // localeName
            *?*IDWriteTextFormat,
        ) callconv(.c) HRESULT,
        CreateTypography: *const anyopaque,
        GetGdiInterop: *const anyopaque,
        CreateTextLayout: *const anyopaque,
        CreateGdiCompatibleTextLayout: *const anyopaque,
        CreateEllipsisTrimmingSign: *const anyopaque,
        CreateTextAnalyzer: *const anyopaque,
        CreateNumberSubstitution: *const anyopaque,
        CreateGlyphRunAnalysis: *const anyopaque,
    };

    pub fn getSystemFontCollection(self: *IDWriteFactory, check_updates: bool) !*IDWriteFontCollection {
        var collection: ?*IDWriteFontCollection = null;
        const hr = self.vtable.GetSystemFontCollection(self, &collection, if (check_updates) 1 else 0);
        if (hr < 0) return error.DirectWriteError;
        return collection orelse error.DirectWriteError;
    }

    pub fn release(self: *IDWriteFactory) void {
        _ = self.vtable.Release(self);
    }
};

const IDWriteRenderingParams = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        base: IUnknown.VTable,
        GetGamma: *const fn (*IDWriteRenderingParams) callconv(.c) f32,
        GetEnhancedContrast: *const anyopaque,
        GetClearTypeLevel: *const anyopaque,
        GetPixelGeometry: *const anyopaque,
        GetRenderingMode: *const anyopaque,
    };
};

const IDWriteRenderingParams1 = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        base: IDWriteRenderingParams.VTable,
        GetGrayscaleEnhancedContrast: *const fn (*IDWriteRenderingParams1) callconv(.c) f32,
    };
};

const RenderingMode = enum(u32) {
    default = 0,
    aliased = 1,
    gdi_classic = 2,
    gdi_natural = 3,
    natural = 4,
    natural_symmetric = 5,
    outline = 6,
    _,
};
const MeasuringMode = enum(u32) { natural = 0 };
const GridFitMode = enum(u32) { default = 0, disabled = 1, enabled = 2, _ };

const IDWriteFactory2 = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        base: IDWriteFactory.VTable,
        GetEudcFontCollection: *const anyopaque,
        CreateCustomRenderingParams1: *const anyopaque,
        GetSystemFontFallback: *const anyopaque,
        CreateFontFallbackBuilder: *const anyopaque,
        TranslateColorGlyphRun: *const anyopaque,
        CreateCustomRenderingParams2: *const anyopaque,
        CreateGlyphRunAnalysis2: *const fn (
            *IDWriteFactory2,
            *const DWRITE_GLYPH_RUN,
            ?*const anyopaque,
            RenderingMode,
            MeasuringMode,
            GridFitMode,
            enum(u32) { grayscale = 1 },
            f32,
            f32,
            *?*IDWriteGlyphRunAnalysis,
        ) callconv(.c) HRESULT,
    };

    fn query(factory: *IDWriteFactory) ?*IDWriteFactory2 {
        var result: ?*anyopaque = null;
        if (factory.vtable.QueryInterface(factory, &IID_IDWriteFactory2, &result) < 0) return null;
        return @ptrCast(@alignCast(result));
    }

    fn release(self: *IDWriteFactory2) void {
        _ = self.vtable.base.Release(@ptrCast(self));
    }
};

const IDWriteGlyphRunAnalysis = extern struct {
    vtable: *const VTable,

    const Texture = enum(u32) { alpha_1x1 = 0 };

    const VTable = extern struct {
        base: IUnknown.VTable,
        GetAlphaTextureBounds: *const fn (*IDWriteGlyphRunAnalysis, Texture, *windows.RECT) callconv(.c) HRESULT,
        CreateAlphaTexture: *const fn (*IDWriteGlyphRunAnalysis, Texture, *const windows.RECT, [*]u8, u32) callconv(.c) HRESULT,
    };
};

pub const DWRITE_FONT_FACE_TYPE = enum(u32) {
    CFF = 0,
    TRUETYPE = 1,
    TRUETYPE_COLLECTION = 2,
    TYPE1 = 3,
    VECTOR = 4,
    BITMAP = 5,
    UNKNOWN = 6,
    RAW_CFF = 7,
};

pub const DWRITE_FONT_SIMULATIONS = packed struct(u32) {
    none: bool = false,
    bold: bool = false,
    oblique: bool = false,
    _padding: u29 = 0,
};

pub const IDWriteFontFile = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IDWriteFontFile, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFontFile) callconv(.c) u32,
        Release: *const fn (*IDWriteFontFile) callconv(.c) u32,
        GetReferenceKey: *const fn (*IDWriteFontFile, *?*const anyopaque, *UINT32) callconv(.c) HRESULT,
        GetLoader: *const fn (*IDWriteFontFile, *?*IDWriteFontFileLoader) callconv(.c) HRESULT,
        Analyze: *const anyopaque,
    };

    pub fn getReferenceKey(self: *IDWriteFontFile) !struct { key: *const anyopaque, size: u32 } {
        var key: ?*const anyopaque = null;
        var size: UINT32 = 0;
        const hr = self.vtable.GetReferenceKey(self, &key, &size);
        if (hr < 0) return error.DirectWriteError;
        return .{ .key = key orelse return error.DirectWriteError, .size = size };
    }

    pub fn getLoader(self: *IDWriteFontFile) !*IDWriteFontFileLoader {
        var loader: ?*IDWriteFontFileLoader = null;
        const hr = self.vtable.GetLoader(self, &loader);
        if (hr < 0) return error.DirectWriteError;
        return loader orelse error.DirectWriteError;
    }

    pub fn release(self: *IDWriteFontFile) void {
        _ = self.vtable.Release(self);
    }
};

// GUID for IDWriteLocalFontFileLoader
const IID_IDWriteLocalFontFileLoader = GUID{
    .Data1 = 0xb2d9f3ec,
    .Data2 = 0xc9fe,
    .Data3 = 0x4a11,
    .Data4 = .{ 0xa2, 0xec, 0xd8, 0x62, 0x08, 0xf7, 0xc0, 0xa2 },
};

pub const IDWriteFontFileLoader = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IDWriteFontFileLoader, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFontFileLoader) callconv(.c) u32,
        Release: *const fn (*IDWriteFontFileLoader) callconv(.c) u32,
        CreateStreamFromKey: *const anyopaque,
    };

    pub fn queryLocalFontFileLoader(self: *IDWriteFontFileLoader) ?*IDWriteLocalFontFileLoader {
        var local_loader: ?*anyopaque = null;
        const hr = self.vtable.QueryInterface(self, &IID_IDWriteLocalFontFileLoader, &local_loader);
        if (hr < 0 or local_loader == null) return null;
        return @ptrCast(@alignCast(local_loader));
    }

    pub fn release(self: *IDWriteFontFileLoader) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteLocalFontFileLoader = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IDWriteLocalFontFileLoader, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteLocalFontFileLoader) callconv(.c) u32,
        Release: *const fn (*IDWriteLocalFontFileLoader) callconv(.c) u32,
        CreateStreamFromKey: *const anyopaque,
        GetFilePathLengthFromKey: *const fn (*IDWriteLocalFontFileLoader, *const anyopaque, UINT32, *UINT32) callconv(.c) HRESULT,
        GetFilePathFromKey: *const fn (*IDWriteLocalFontFileLoader, *const anyopaque, UINT32, [*]WCHAR, UINT32) callconv(.c) HRESULT,
        GetLastWriteTimeFromKey: *const anyopaque,
    };

    pub fn getFilePathLengthFromKey(self: *IDWriteLocalFontFileLoader, key: *const anyopaque, key_size: u32) !u32 {
        var length: UINT32 = 0;
        const hr = self.vtable.GetFilePathLengthFromKey(self, key, key_size, &length);
        if (hr < 0) return error.DirectWriteError;
        return length;
    }

    pub fn getFilePathFromKey(self: *IDWriteLocalFontFileLoader, key: *const anyopaque, key_size: u32, buffer: []WCHAR) !void {
        const hr = self.vtable.GetFilePathFromKey(self, key, key_size, buffer.ptr, @intCast(buffer.len));
        if (hr < 0) return error.DirectWriteError;
    }

    pub fn release(self: *IDWriteLocalFontFileLoader) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFontCollection = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDWriteFontCollection, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFontCollection) callconv(.c) u32,
        Release: *const fn (*IDWriteFontCollection) callconv(.c) u32,
        // IDWriteFontCollection
        GetFontFamilyCount: *const fn (*IDWriteFontCollection) callconv(.c) UINT32,
        GetFontFamily: *const fn (*IDWriteFontCollection, UINT32, *?*IDWriteFontFamily) callconv(.c) HRESULT,
        FindFamilyName: *const fn (*IDWriteFontCollection, [*:0]const WCHAR, *UINT32, *BOOL) callconv(.c) HRESULT,
        GetFontFromFontFace: *const anyopaque,
    };

    pub fn getFontFamilyCount(self: *IDWriteFontCollection) u32 {
        return self.vtable.GetFontFamilyCount(self);
    }

    pub fn getFontFamily(self: *IDWriteFontCollection, index: u32) !*IDWriteFontFamily {
        var family: ?*IDWriteFontFamily = null;
        const hr = self.vtable.GetFontFamily(self, index, &family);
        if (hr < 0) return error.DirectWriteError;
        return family orelse error.DirectWriteError;
    }

    pub fn findFamilyName(self: *IDWriteFontCollection, name: [*:0]const WCHAR) ?u32 {
        var index: UINT32 = 0;
        var exists: BOOL = 0;
        const hr = self.vtable.FindFamilyName(self, name, &index, &exists);
        if (hr < 0 or exists == 0) return null;
        return index;
    }

    pub fn release(self: *IDWriteFontCollection) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFontFamily = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDWriteFontFamily, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFontFamily) callconv(.c) u32,
        Release: *const fn (*IDWriteFontFamily) callconv(.c) u32,
        // IDWriteFontList (inherited)
        GetFontCollection: *const anyopaque,
        GetFontCount: *const fn (*IDWriteFontFamily) callconv(.c) UINT32,
        GetFont: *const fn (*IDWriteFontFamily, UINT32, *?*IDWriteFont) callconv(.c) HRESULT,
        // IDWriteFontFamily
        GetFamilyNames: *const fn (*IDWriteFontFamily, *?*IDWriteLocalizedStrings) callconv(.c) HRESULT,
        GetFirstMatchingFont: *const fn (
            *IDWriteFontFamily,
            DWRITE_FONT_WEIGHT,
            DWRITE_FONT_STRETCH,
            DWRITE_FONT_STYLE,
            *?*IDWriteFont,
        ) callconv(.c) HRESULT,
        GetMatchingFonts: *const anyopaque,
    };

    pub fn getFontCount(self: *IDWriteFontFamily) u32 {
        return self.vtable.GetFontCount(self);
    }

    pub fn getFont(self: *IDWriteFontFamily, index: u32) !*IDWriteFont {
        var font: ?*IDWriteFont = null;
        const hr = self.vtable.GetFont(self, index, &font);
        if (hr < 0) return error.DirectWriteError;
        return font orelse error.DirectWriteError;
    }

    pub fn getFirstMatchingFont(
        self: *IDWriteFontFamily,
        weight: DWRITE_FONT_WEIGHT,
        stretch: DWRITE_FONT_STRETCH,
        style: DWRITE_FONT_STYLE,
    ) !*IDWriteFont {
        var font: ?*IDWriteFont = null;
        const hr = self.vtable.GetFirstMatchingFont(self, weight, stretch, style, &font);
        if (hr < 0) return error.DirectWriteError;
        return font orelse error.DirectWriteError;
    }

    pub fn release(self: *IDWriteFontFamily) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFont = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDWriteFont, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFont) callconv(.c) u32,
        Release: *const fn (*IDWriteFont) callconv(.c) u32,
        // IDWriteFont
        GetFontFamily: *const fn (*IDWriteFont, *?*IDWriteFontFamily) callconv(.c) HRESULT,
        GetWeight: *const fn (*IDWriteFont) callconv(.c) DWRITE_FONT_WEIGHT,
        GetStretch: *const fn (*IDWriteFont) callconv(.c) DWRITE_FONT_STRETCH,
        GetStyle: *const fn (*IDWriteFont) callconv(.c) DWRITE_FONT_STYLE,
        IsSymbolFont: *const fn (*IDWriteFont) callconv(.c) BOOL,
        GetFaceNames: *const fn (*IDWriteFont, *?*IDWriteLocalizedStrings) callconv(.c) HRESULT,
        GetInformationalStrings: *const anyopaque,
        GetSimulations: *const anyopaque,
        GetMetrics: *const fn (*IDWriteFont, *DWRITE_FONT_METRICS) callconv(.c) void,
        HasCharacter: *const fn (*IDWriteFont, UINT32, *BOOL) callconv(.c) HRESULT,
        CreateFontFace: *const fn (*IDWriteFont, *?*IDWriteFontFace) callconv(.c) HRESULT,
    };

    pub fn getWeight(self: *IDWriteFont) DWRITE_FONT_WEIGHT {
        return self.vtable.GetWeight(self);
    }

    pub fn getStretch(self: *IDWriteFont) DWRITE_FONT_STRETCH {
        return self.vtable.GetStretch(self);
    }

    pub fn getStyle(self: *IDWriteFont) DWRITE_FONT_STYLE {
        return self.vtable.GetStyle(self);
    }

    pub fn hasCharacter(self: *IDWriteFont, codepoint: u32) bool {
        var exists: BOOL = 0;
        const hr = self.vtable.HasCharacter(self, codepoint, &exists);
        return hr >= 0 and exists != 0;
    }

    pub fn createFontFace(self: *IDWriteFont) !*IDWriteFontFace {
        var face: ?*IDWriteFontFace = null;
        const hr = self.vtable.CreateFontFace(self, &face);
        if (hr < 0) return error.DirectWriteError;
        return face orelse error.DirectWriteError;
    }

    pub fn release(self: *IDWriteFont) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFontFace = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDWriteFontFace, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteFontFace) callconv(.c) u32,
        Release: *const fn (*IDWriteFontFace) callconv(.c) u32,
        // IDWriteFontFace
        GetType: *const fn (*IDWriteFontFace) callconv(.c) DWRITE_FONT_FACE_TYPE,
        GetFiles: *const fn (*IDWriteFontFace, *UINT32, ?[*]?*IDWriteFontFile) callconv(.c) HRESULT,
        GetIndex: *const fn (*IDWriteFontFace) callconv(.c) UINT32,
        GetSimulations: *const anyopaque,
        IsSymbolFont: *const anyopaque,
        GetMetrics: *const fn (*IDWriteFontFace, *DWRITE_FONT_METRICS) callconv(.c) void,
        GetGlyphCount: *const fn (*IDWriteFontFace) callconv(.c) UINT16,
        GetDesignGlyphMetrics: *const fn (
            *IDWriteFontFace,
            [*]const UINT16, // glyphIndices
            UINT32, // glyphCount
            [*]DWRITE_GLYPH_METRICS, // glyphMetrics
            BOOL, // isSideways
        ) callconv(.c) HRESULT,
        GetGlyphIndices: *const fn (
            *IDWriteFontFace,
            [*]const UINT32, // codePoints
            UINT32, // codePointCount
            [*]UINT16, // glyphIndices
        ) callconv(.c) HRESULT,
        TryGetFontTable: *const anyopaque,
        ReleaseFontTable: *const anyopaque,
        GetGlyphRunOutline: *const anyopaque,
        GetRecommendedRenderingMode: *const anyopaque,
        GetGdiCompatibleMetrics: *const anyopaque,
        GetGdiCompatibleGlyphMetrics: *const anyopaque,
    };

    pub fn getMetrics(self: *IDWriteFontFace, metrics: *DWRITE_FONT_METRICS) void {
        self.vtable.GetMetrics(self, metrics);
    }

    /// Get the font files for this font face.
    /// Returns the first font file (most fonts have exactly one).
    pub fn getFiles(self: *IDWriteFontFace) !*IDWriteFontFile {
        // First call to get the count
        var file_count: UINT32 = 0;
        var hr = self.vtable.GetFiles(self, &file_count, null);
        if (hr < 0) return error.DirectWriteError;
        if (file_count == 0) return error.NoFontFiles;

        // Second call to get the files
        var files: [1]?*IDWriteFontFile = .{null};
        var count: UINT32 = 1;
        hr = self.vtable.GetFiles(self, &count, &files);
        if (hr < 0) return error.DirectWriteError;

        return files[0] orelse error.DirectWriteError;
    }

    /// Get the index of this font face within a TrueType Collection
    pub fn getIndex(self: *IDWriteFontFace) u32 {
        return self.vtable.GetIndex(self);
    }

    pub fn getGlyphIndices(self: *IDWriteFontFace, codepoints: []const u32, glyph_indices: []u16) !void {
        std.debug.assert(codepoints.len == glyph_indices.len);
        const hr = self.vtable.GetGlyphIndices(
            self,
            codepoints.ptr,
            @intCast(codepoints.len),
            glyph_indices.ptr,
        );
        if (hr < 0) return error.DirectWriteError;
    }

    pub fn getDesignGlyphMetrics(
        self: *IDWriteFontFace,
        glyph_indices: []const u16,
        metrics: []DWRITE_GLYPH_METRICS,
    ) !void {
        std.debug.assert(glyph_indices.len == metrics.len);
        const hr = self.vtable.GetDesignGlyphMetrics(
            self,
            glyph_indices.ptr,
            @intCast(glyph_indices.len),
            metrics.ptr,
            0,
        );
        if (hr < 0) return error.DirectWriteError;
    }

    pub fn release(self: *IDWriteFontFace) void {
        _ = self.vtable.Release(self);
    }
};

const IDWriteFontFace2 = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        base: IDWriteFontFace.VTable,
        face1_methods: [12]*const anyopaque,
        color_methods: [4]*const anyopaque,
        GetRecommendedRenderingMode2: *const fn (
            *IDWriteFontFace2,
            f32, // Font em size in DIPs
            f32, // Horizontal DPI
            f32, // Vertical DPI
            ?*const anyopaque,
            BOOL,
            enum(u32) { antialiased = 0 },
            MeasuringMode,
            ?*IDWriteRenderingParams,
            *RenderingMode,
            *GridFitMode,
        ) callconv(.c) HRESULT,
    };

    fn query(face: *IDWriteFontFace) ?*IDWriteFontFace2 {
        var result: ?*anyopaque = null;
        if (face.vtable.QueryInterface(face, &IID_IDWriteFontFace2, &result) < 0) return null;
        return @ptrCast(@alignCast(result));
    }
};

pub const IDWriteTextFormat = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IDWriteTextFormat, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteTextFormat) callconv(.c) u32,
        Release: *const fn (*IDWriteTextFormat) callconv(.c) u32,
        // ... other methods
    };

    pub fn release(self: *IDWriteTextFormat) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteLocalizedStrings = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const fn (*IDWriteLocalizedStrings, *const GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDWriteLocalizedStrings) callconv(.c) u32,
        Release: *const fn (*IDWriteLocalizedStrings) callconv(.c) u32,
        GetCount: *const fn (*IDWriteLocalizedStrings) callconv(.c) UINT32,
        FindLocaleName: *const anyopaque,
        GetLocaleNameLength: *const anyopaque,
        GetLocaleName: *const anyopaque,
        GetStringLength: *const fn (*IDWriteLocalizedStrings, UINT32, *UINT32) callconv(.c) HRESULT,
        GetString: *const fn (*IDWriteLocalizedStrings, UINT32, [*]WCHAR, UINT32) callconv(.c) HRESULT,
    };

    pub fn getCount(self: *IDWriteLocalizedStrings) u32 {
        return self.vtable.GetCount(self);
    }

    pub fn getStringLength(self: *IDWriteLocalizedStrings, index: u32) !u32 {
        var len: UINT32 = 0;
        const hr = self.vtable.GetStringLength(self, index, &len);
        if (hr < 0) return error.DirectWriteError;
        return len;
    }

    pub fn getString(self: *IDWriteLocalizedStrings, index: u32, buffer: []WCHAR) !void {
        const hr = self.vtable.GetString(self, index, buffer.ptr, @intCast(buffer.len));
        if (hr < 0) return error.DirectWriteError;
    }

    pub fn release(self: *IDWriteLocalizedStrings) void {
        _ = self.vtable.Release(self);
    }
};

// DWriteCreateFactory function signature
const DWriteCreateFactoryFn = *const fn (
    DWRITE_FACTORY_TYPE,
    *const GUID,
    *?*IDWriteFactory,
) callconv(.c) HRESULT;

/// DirectWrite font discovery system
pub const FontDiscovery = struct {
    factory: *IDWriteFactory,
    rasterizer: ?*IDWriteFactory2,
    rendering_params: ?*IDWriteRenderingParams,
    system_collection: *IDWriteFontCollection,
    dwrite_dll: HMODULE,

    pub fn init() !FontDiscovery {
        // Load dwrite.dll
        const dwrite_dll = windows.kernel32.LoadLibraryW(
            std.unicode.utf8ToUtf16LeStringLiteral("dwrite.dll"),
        ) orelse return error.DWriteLoadFailed;
        errdefer _ = windows.kernel32.FreeLibrary(dwrite_dll);

        // Get DWriteCreateFactory
        const create_factory: DWriteCreateFactoryFn = @ptrCast(
            windows.kernel32.GetProcAddress(dwrite_dll, "DWriteCreateFactory") orelse
                return error.DWriteCreateFactoryNotFound,
        );

        // Create factory
        var factory: ?*IDWriteFactory = null;
        const hr = create_factory(.SHARED, &IID_IDWriteFactory, &factory);
        if (hr < 0) return error.DirectWriteError;
        const factory_ptr = factory orelse return error.DirectWriteError;
        errdefer factory_ptr.release();

        // Get system font collection
        const collection = try factory_ptr.getSystemFontCollection(false);
        errdefer collection.release();

        var rendering_params: ?*IDWriteRenderingParams = null;
        if (factory_ptr.vtable.CreateRenderingParams(factory_ptr, &rendering_params) < 0) {
            rendering_params = null;
        }

        return .{
            .factory = factory_ptr,
            .rasterizer = IDWriteFactory2.query(factory_ptr),
            .rendering_params = rendering_params,
            .system_collection = collection,
            .dwrite_dll = dwrite_dll,
        };
    }

    pub fn deinit(self: *FontDiscovery) void {
        self.system_collection.release();
        if (self.rendering_params) |params| @as(*IUnknown, @ptrCast(params)).release();
        if (self.rasterizer) |rasterizer| rasterizer.release();
        self.factory.release();
        _ = windows.kernel32.FreeLibrary(self.dwrite_dll);
    }

    pub fn glyphCoverage(self: *FontDiscovery) GlyphCoverage {
        const params = self.rendering_params orelse return .{};
        const unknown: *IUnknown = @ptrCast(params);

        var result: GlyphCoverage = .{ .gamma = glyphGammaCoefficients(params.vtable.GetGamma(params)) };
        var query: ?*anyopaque = null;
        if (unknown.vtable.QueryInterface(unknown, &IID_IDWriteRenderingParams1, &query) >= 0) {
            if (query) |pointer| {
                const extended: *IDWriteRenderingParams1 = @ptrCast(@alignCast(pointer));
                defer @as(*IUnknown, @ptrCast(extended)).release();
                result.contrast = extended.vtable.GetGrayscaleEnhancedContrast(extended);
            }
        }
        return result;
    }

    /// Find a font family by name
    pub fn findFontFamily(self: *FontDiscovery, family_name: []const u8) !?*IDWriteFontFamily {
        // Convert UTF-8 to UTF-16
        var name_buf: [256]u16 = undefined;
        const name_len = std.unicode.utf8ToUtf16Le(&name_buf, family_name) catch return error.InvalidFontName;
        if (name_len >= name_buf.len) return error.FontNameTooLong;
        name_buf[name_len] = 0;

        const index = self.system_collection.findFamilyName(@ptrCast(&name_buf)) orelse return null;
        return try self.system_collection.getFontFamily(index);
    }

    /// Find the best matching font in a family
    pub fn findFont(
        self: *FontDiscovery,
        family_name: []const u8,
        weight: DWRITE_FONT_WEIGHT,
        style: DWRITE_FONT_STYLE,
    ) !?*IDWriteFont {
        const family = (try self.findFontFamily(family_name)) orelse return null;
        defer family.release();

        return try family.getFirstMatchingFont(weight, .NORMAL, style);
    }

    /// Find a fallback font that supports a specific character
    pub fn findFallbackFont(self: *FontDiscovery, codepoint: u32) !?*IDWriteFont {
        const count = self.system_collection.getFontFamilyCount();

        for (0..count) |i| {
            const family = try self.system_collection.getFontFamily(@intCast(i));
            defer family.release();

            const font_count = family.getFontCount();
            for (0..font_count) |j| {
                const font = family.getFont(@intCast(j)) catch continue;
                if (font.hasCharacter(codepoint)) {
                    return font;
                }
                font.release();
            }
        }

        return null;
    }

    /// Try a preferred family list first before falling back to a blind
    /// system-wide scan. This helps keep CJK fallback stable on Windows.
    pub fn findPreferredFallbackFont(
        self: *FontDiscovery,
        codepoint: u32,
        families: []const []const u8,
    ) !?*IDWriteFont {
        for (families) |family_name| {
            const font = (try self.findFont(family_name, .NORMAL, .NORMAL)) orelse continue;
            if (font.hasCharacter(codepoint)) return font;
            font.release();
        }

        return null;
    }

    /// List all font families (for debugging)
    pub fn listFontFamilies(self: *FontDiscovery, allocator: Allocator) ![][]const u8 {
        const count = self.system_collection.getFontFamilyCount();
        var families = try allocator.alloc([]const u8, count);
        var added: usize = 0;
        errdefer {
            for (families[0..added]) |s| allocator.free(s);
            allocator.free(families);
        }

        for (0..count) |i| {
            const family = self.system_collection.getFontFamily(@intCast(i)) catch continue;
            defer family.release();

            var names: ?*IDWriteLocalizedStrings = null;
            if (family.vtable.GetFamilyNames(family, &names) >= 0) {
                if (names) |n| {
                    defer n.release();

                    const len = n.getStringLength(0) catch continue;
                    var name_buf = try allocator.alloc(u16, len + 1);
                    defer allocator.free(name_buf);

                    n.getString(0, name_buf) catch continue;

                    // Convert UTF-16 to UTF-8
                    const utf8_buf = std.unicode.utf16LeToUtf8Alloc(allocator, name_buf[0..len]) catch continue;

                    families[added] = utf8_buf;
                    added += 1;
                }
            }
        }

        // Shrink to actual size so caller's free matches the allocation
        if (added == 0) {
            allocator.free(families);
            return try allocator.alloc([]const u8, 0);
        }
        if (added < count) {
            const result = try allocator.alloc([]const u8, added);
            @memcpy(result, families[0..added]);
            allocator.free(families);
            return result;
        }
        return families;
    }

    /// Result of font discovery including file path and face index
    pub const FontResult = struct {
        /// Font file path (UTF-8, null-terminated, owned by caller)
        path: [:0]const u8,
        /// Face index within the font file (for TTC fonts)
        face_index: u32,
        /// Allocator used for path (needed for cleanup)
        allocator: Allocator,

        pub fn deinit(self: *FontResult) void {
            self.allocator.free(self.path);
        }
    };

    /// Find a font by family name and get its file path for loading with FreeType.
    /// Returns the file path and face index. Caller owns the returned path.
    pub fn findFontFilePath(
        self: *FontDiscovery,
        allocator: Allocator,
        family_name: []const u8,
        weight: DWRITE_FONT_WEIGHT,
        style: DWRITE_FONT_STYLE,
    ) !?FontResult {
        // Find the font
        const font = (try self.findFont(family_name, weight, style)) orelse return null;
        defer font.release();

        // Create a font face to access file info
        const face = try font.createFontFace();
        defer face.release();

        // Get the face index (for TTC fonts)
        const face_index = face.getIndex();

        // Get the font file
        const font_file = try face.getFiles();
        defer font_file.release();

        // Get the file loader
        const loader = try font_file.getLoader();
        defer loader.release();

        // Try to get the local font file loader (only works for local fonts)
        const local_loader = loader.queryLocalFontFileLoader() orelse {
            return error.NotLocalFont;
        };
        defer local_loader.release();

        // Get the reference key for the file
        const ref_key = try font_file.getReferenceKey();

        // Get the path length
        const path_len = try local_loader.getFilePathLengthFromKey(ref_key.key, ref_key.size);

        // Allocate buffer for the path (UTF-16)
        var path_buf = try allocator.alloc(u16, path_len + 1);
        defer allocator.free(path_buf);

        // Get the path
        try local_loader.getFilePathFromKey(ref_key.key, ref_key.size, path_buf);

        // Convert UTF-16 to UTF-8 with null terminator
        const utf8_path = std.unicode.utf16LeToUtf8AllocZ(allocator, path_buf[0..path_len]) catch return error.InvalidPath;

        return FontResult{
            .path = utf8_path,
            .face_index = face_index,
            .allocator = allocator,
        };
    }
};

// DirectWrite coverage coefficients from Windows Terminal.
// Copyright (c) Microsoft Corporation. Licensed under the MIT License.
// https://github.com/microsoft/terminal/blob/v1.25.3131.0/src/renderer/atlas/dwrite_helpers.cpp
fn glyphGammaCoefficients(gamma: f32) [4]f32 {
    const coefficients = [_]@Vector(4, f32){
        .{ 0.0000, 0.0000, 0.0000, 0.0000 },
        .{ 0.0166, -0.0807, 0.2227, -0.0751 },
        .{ 0.0350, -0.1760, 0.4325, -0.1370 },
        .{ 0.0543, -0.2821, 0.6302, -0.1876 },
        .{ 0.0739, -0.3963, 0.8167, -0.2287 },
        .{ 0.0933, -0.5161, 0.9926, -0.2616 },
        .{ 0.1121, -0.6395, 1.1588, -0.2877 },
        .{ 0.1300, -0.7649, 1.3159, -0.3080 },
        .{ 0.1469, -0.8911, 1.4644, -0.3234 },
        .{ 0.1627, -1.0170, 1.6051, -0.3347 },
        .{ 0.1773, -1.1420, 1.7385, -0.3426 },
        .{ 0.1908, -1.2652, 1.8650, -0.3476 },
        .{ 0.2031, -1.3864, 1.9851, -0.3501 },
    };
    if (!std.math.isFinite(gamma)) return .{ 0, 0, 0, 0 };
    const index: usize = @intFromFloat(@round(std.math.clamp(gamma, 1.0, 2.2) * 10.0) - 10.0);
    const normalized = @as(f32, 256.0 / 255.0);
    return coefficients[index] * @as(@Vector(4, f32), .{ normalized * normalized, normalized, normalized * normalized, normalized });
}

const NativeGlyphFace = struct {
    face: *IDWriteFontFace,
    em_pixels: f32 = 0,
    mode: RenderingMode = .natural,
    grid: GridFitMode = .enabled,

    fn selectRasterMode(self: *NativeGlyphFace, params: ?*IDWriteRenderingParams, em_pixels: f32) void {
        if (self.em_pixels == em_pixels) return;
        self.em_pixels = em_pixels;
        self.mode = .natural;
        self.grid = .enabled;

        const extended = IDWriteFontFace2.query(self.face) orelse return;
        defer @as(*IUnknown, @ptrCast(extended)).release();
        var mode: RenderingMode = .default;
        var grid: GridFitMode = .default;
        // The em size is already in device pixels. Use 96 DPI to avoid
        // scaling it a second time when computing the grid-fitting mode.
        const hr = extended.vtable.GetRecommendedRenderingMode2(
            extended,
            em_pixels,
            96,
            96,
            null,
            0,
            .antialiased,
            .natural,
            params,
            &mode,
            &grid,
        );
        if (hr < 0) return;
        self.mode = switch (mode) {
            .aliased, .gdi_classic, .gdi_natural, .natural, .natural_symmetric => mode,
            .outline => .natural_symmetric,
            else => .natural,
        };
        self.grid = grid;
    }
};

/// Windows grid fitting for outline glyphs in the selected font family.
pub const NativeGlyphFaces = struct {
    family: *IDWriteFontFamily,
    faces: [4]?NativeGlyphFace,
    weight: DWRITE_FONT_WEIGHT,
    stretch: DWRITE_FONT_STRETCH,
    style: DWRITE_FONT_STYLE,

    pub fn init(font: *IDWriteFont) ?NativeGlyphFaces {
        var family: ?*IDWriteFontFamily = null;
        if (font.vtable.GetFontFamily(font, &family) < 0) return null;
        const owned_family = family orelse return null;
        const face = font.createFontFace() catch {
            owned_family.release();
            return null;
        };
        return .{
            .family = owned_family,
            .faces = .{ .{ .face = face }, null, null, null },
            .weight = font.getWeight(),
            .stretch = font.getStretch(),
            .style = font.getStyle(),
        };
    }

    pub fn deinit(self: *NativeGlyphFaces) void {
        for (self.faces) |entry| {
            if (entry) |face| face.face.release();
        }
        self.family.release();
    }

    fn getFace(self: *NativeGlyphFaces, bold: bool, italic: bool) ?*NativeGlyphFace {
        const index = @as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic));
        if (self.faces[index]) |*face| return face;
        const font = self.family.getFirstMatchingFont(
            if (bold and @intFromEnum(self.weight) < @intFromEnum(DWRITE_FONT_WEIGHT.BOLD)) .BOLD else self.weight,
            self.stretch,
            if (italic and self.style == .NORMAL) .ITALIC else self.style,
        ) catch return null;
        defer font.release();
        const face = font.createFontFace() catch return null;
        self.faces[index] = .{ .face = face };
        return &self.faces[index].?;
    }

    pub fn rasterize(
        self: *NativeGlyphFaces,
        discovery: *FontDiscovery,
        alloc: Allocator,
        codepoint: u32,
        em_pixels: f32,
        bold: bool,
        italic: bool,
        max_dimension: u32,
    ) ?GlyphMask {
        const factory = discovery.rasterizer orelse return null;
        const native = self.getFace(bold, italic) orelse return null;
        const face = native.face;
        var indices: [1]u16 = undefined;
        face.getGlyphIndices(&.{codepoint}, &indices) catch return null;
        if (indices[0] == 0) return null;

        const run: DWRITE_GLYPH_RUN = .{
            .fontFace = face,
            .fontEmSize = em_pixels,
            .glyphCount = 1,
            .glyphIndices = &indices,
            .glyphAdvances = null,
            .glyphOffsets = null,
            .isSideways = 0,
            .bidiLevel = 0,
        };
        var analysis_out: ?*IDWriteGlyphRunAnalysis = null;
        native.selectRasterMode(discovery.rendering_params, em_pixels);
        if (factory.vtable.CreateGlyphRunAnalysis2(factory, &run, null, native.mode, .natural, native.grid, .grayscale, 0, 0, &analysis_out) < 0) return null;
        const analysis = analysis_out orelse return null;
        defer @as(*IUnknown, @ptrCast(analysis)).release();

        // With grayscale antialiasing the 1x1 texture contains one coverage byte per pixel.
        var bounds: windows.RECT = undefined;
        if (analysis.vtable.GetAlphaTextureBounds(analysis, .alpha_1x1, &bounds) < 0) return null;
        const width = @as(i64, bounds.right) - bounds.left;
        const height = @as(i64, bounds.bottom) - bounds.top;
        if (width <= 0 or height <= 0 or width > max_dimension or height > max_dimension) return null;

        var font_metrics: DWRITE_FONT_METRICS = undefined;
        var glyph_metrics: [1]DWRITE_GLYPH_METRICS = undefined;
        face.getMetrics(&font_metrics);
        face.getDesignGlyphMetrics(&indices, &glyph_metrics) catch return null;
        if (font_metrics.designUnitsPerEm == 0) return null;

        const pixels = alloc.alloc(u8, @intCast(width * height)) catch return null;
        if (analysis.vtable.CreateAlphaTexture(analysis, .alpha_1x1, &bounds, pixels.ptr, @intCast(pixels.len)) < 0) {
            alloc.free(pixels);
            return null;
        }
        return .{
            .pixels = pixels,
            .width = @intCast(width),
            .height = @intCast(height),
            .left = bounds.left,
            .top = bounds.top,
            .advance = em_pixels * @as(f32, @floatFromInt(glyph_metrics[0].advanceWidth)) / @as(f32, @floatFromInt(font_metrics.designUnitsPerEm)),
        };
    }
};

pub const LoadedFont = struct {
    face: *IDWriteFontFace,
    metrics: DWRITE_FONT_METRICS,

    pub fn init(font: *IDWriteFont) !LoadedFont {
        const face = try font.createFontFace();
        errdefer face.release();

        var metrics: DWRITE_FONT_METRICS = undefined;
        face.getMetrics(&metrics);

        return .{
            .face = face,
            .metrics = metrics,
        };
    }

    pub fn deinit(self: *LoadedFont) void {
        self.face.release();
    }

    /// Get the glyph index for a codepoint (0 = missing glyph)
    pub fn getGlyphIndex(self: *LoadedFont, codepoint: u32) u16 {
        var codepoints = [_]u32{codepoint};
        var indices = [_]u16{0};
        self.face.getGlyphIndices(&codepoints, &indices) catch return 0;
        return indices[0];
    }

    /// Check if this font has a glyph for the given codepoint
    pub fn hasGlyph(self: *LoadedFont, codepoint: u32) bool {
        return self.getGlyphIndex(codepoint) != 0;
    }
};

// Test that the module compiles (actual tests need Windows)
test "directwrite module compiles" {
    // Just ensure the types are properly defined
    _ = FontDiscovery;
    _ = LoadedFont;
}

test "directwrite maps numeric font weights" {
    try std.testing.expectEqual(DWRITE_FONT_WEIGHT.THIN, fontWeightFromValue(100));
    try std.testing.expectEqual(DWRITE_FONT_WEIGHT.NORMAL, fontWeightFromValue(400));
    try std.testing.expectEqual(DWRITE_FONT_WEIGHT.BOLD, fontWeightFromValue(700));
    try std.testing.expectEqual(DWRITE_FONT_WEIGHT.BLACK, fontWeightFromValue(900));
    try std.testing.expectEqual(DWRITE_FONT_WEIGHT.NORMAL, fontWeightFromValue(123));
}

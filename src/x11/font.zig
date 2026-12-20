const std = @import("std");
const builtin = @import("builtin");
const xlib = @import("xlib.zig");
const c = xlib.c;

extern "c" fn malloc_trim(pad: usize) c_int;

var fontconfig_dropped: bool = false;

/// Returns unused glibc heap pages to the OS after startup bursts (Lua,
/// Fontconfig, udev). No-op on non-glibc targets.
pub fn trimHeap() void {
    if (comptime builtin.target.abi.isGnu()) {
        _ = malloc_trim(0);
    }
}

/// Opens an Xft font while stripping cache-pinning properties (`FC_CHARSET`,
/// `FC_LANG`) from the matched pattern and dropping Fontconfig's global config
/// afterwards so `.cache-*` mmaps (often 5-10+ MB RSS) are unmapped once the
/// single bar/overlay font face is open.
pub fn openLeanFont(display: *xlib.Display, screen: c_int, font_name: [:0]const u8) ?*xlib.XftFont {
    if (fontconfig_dropped) {
        _ = c.FcInitReinitialize();
        fontconfig_dropped = false;
    }

    const pat = c.FcNameParse(@ptrCast(font_name.ptr)) orelse
        return xlib.XftFontOpenName(display, screen, font_name);

    var result: c.FcResult = undefined;
    const match = c.XftFontMatch(display, screen, pat, &result);
    c.FcPatternDestroy(pat);

    if (match == null) {
        return xlib.XftFontOpenName(display, screen, font_name);
    }

    var file_path: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(match, c.FC_FILE, 0, &file_path) != c.FcResultMatch or file_path == null) {
        const font = c.XftFontOpenPattern(display, match);
        if (font == null) c.FcPatternDestroy(match);
        return font;
    }

    const lean = c.FcPatternCreate() orelse {
        const font = c.XftFontOpenPattern(display, match);
        if (font == null) c.FcPatternDestroy(match);
        return font;
    };

    _ = c.FcPatternAddString(lean, c.FC_FILE, file_path);

    const double_props = [_][*:0]const u8{
        c.FC_PIXEL_SIZE,
        c.FC_SIZE,
        c.FC_DPI,
        c.FC_SCALE,
    };
    for (double_props) |prop| {
        var val: f64 = 0;
        if (c.FcPatternGetDouble(match, prop, 0, &val) == c.FcResultMatch) {
            _ = c.FcPatternAddDouble(lean, prop, val);
        }
    }

    const int_props = [_][*:0]const u8{
        c.FC_INDEX,
        c.FC_RGBA,
        c.FC_LCD_FILTER,
        c.FC_HINT_STYLE,
        c.FC_SPACING,
        c.FC_CHAR_WIDTH,
        c.FC_WEIGHT,
    };
    for (int_props) |prop| {
        var val: c_int = 0;
        if (c.FcPatternGetInteger(match, prop, 0, &val) == c.FcResultMatch) {
            _ = c.FcPatternAddInteger(lean, prop, val);
        }
    }

    const bool_props = [_][*:0]const u8{
        c.FC_ANTIALIAS,
        c.FC_HINTING,
        c.FC_AUTOHINT,
        c.FC_EMBEDDED_BITMAP,
        c.FC_EMBOLDEN,
        c.FC_MINSPACE,
        c.FC_VERTICAL_LAYOUT,
        c.FC_COLOR,
        c.XFT_RENDER,
    };
    for (bool_props) |prop| {
        var val: c.FcBool = 0;
        if (c.FcPatternGetBool(match, prop, 0, &val) == c.FcResultMatch) {
            _ = c.FcPatternAddBool(lean, prop, val);
        }
    }

    var mat: [*c]c.FcMatrix = null;
    if (c.FcPatternGetMatrix(match, c.FC_MATRIX, 0, &mat) == c.FcResultMatch and mat != null) {
        _ = c.FcPatternAddMatrix(lean, c.FC_MATRIX, mat);
    }

    const font = c.XftFontOpenPattern(display, lean);
    if (font == null) {
        c.FcPatternDestroy(lean);
        const fallback = c.XftFontOpenPattern(display, match);
        if (fallback == null) c.FcPatternDestroy(match);
        return fallback;
    }

    c.FcPatternDestroy(match);

    if (c.FcConfigCreate()) |empty_cfg| {
        if (c.FcConfigSetCurrent(empty_cfg) != 0) {
            fontconfig_dropped = true;
        }
        c.FcConfigDestroy(empty_cfg);
    }
    trimHeap();
    return font;
}

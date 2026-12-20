const std = @import("std");
const xlib = @import("../x11/xlib.zig");
const monitor_mod = @import("../monitor.zig");
const blocks_mod = @import("blocks/blocks.zig");
const config_mod = @import("../config/config.zig");
const systray_mod = @import("systray.zig");
const client_mod = @import("../client.zig");
const scrolling = @import("../layouts/scrolling.zig");
const ColorScheme = config_mod.ColorScheme;

const Monitor = monitor_mod.Monitor;
const Block = blocks_mod.Block;
pub const Systray = systray_mod.Systray;

pub const BlockRect = struct {
    x_start: i32 = 0,
    x_end: i32 = 0,
};

const CachedXftColor = struct {
    rgb: u32,
    xft: xlib.XftColor,
};

fn getLayoutSymbol(layout_index: u32, config: config_mod.Config) []const u8 {
    const layout = std.enums.fromInt(config_mod.Layouts, layout_index) orelse return "[?]";
    return switch (layout) {
        .tiling => config.layout_tile_symbol,
        .monocle => config.layout_monocle_symbol,
        .floating => config.layout_floating_symbol,
        .scrolling => config.layout_scrolling_symbol,
        .grid => config.layout_grid_symbol,
        .dwindle => config.layout_dwindle_symbol,
    };
}

fn computeOccupiedTags(monitor: *Monitor) u32 {
    var occupied: u32 = 0;
    var current = monitor.clients;
    while (current) |client| {
        occupied |= client.tags;
        current = client.next;
    }
    return occupied;
}

pub const Bar = struct {
    window: xlib.Window,
    pixmap: xlib.Pixmap,
    graphics_context: xlib.GC,
    xft_draw: ?*xlib.XftDraw,
    screen: c_int,
    visual: *xlib.Visual,
    colormap: xlib.Colormap,
    width: i32,
    height: i32,
    monitor: *Monitor,

    font: *xlib.XftFont,
    font_height: i32,
    tag_widths: [12]i32,
    layout_widths: [6]i32,
    color_cache: [32]CachedXftColor,
    color_cache_len: usize,

    scheme_normal: ColorScheme,
    scheme_selected: ColorScheme,
    scheme_occupied: ColorScheme,
    scheme_urgent: ColorScheme,
    hide_vacant_tags: bool,

    allocator: std.mem.Allocator,
    block_rects: std.ArrayList(BlockRect),
    dirty_left: bool,
    dirty_right: bool,
    dirty_scroll: bool,
    has_drawn: bool,
    last_left_end_x: i32,
    last_right_start_x: i32,
    scroll_ind_x: i32,
    scroll_ind_w: i32,
    next: ?*Bar,
    systray: ?*Systray,
    systray_underline: bool,
    systray_color: u32,

    /// Creates a bar window for `monitor` using the given config and borrowed `font`.
    /// Returns null on allocation failure or invalid bar position.
    /// If `with_systray` is true, this bar will host the system tray.
    pub fn create(
        allocator: std.mem.Allocator,
        display: *xlib.Display,
        screen: c_int,
        monitor: *Monitor,
        config: config_mod.Config,
        font: *xlib.XftFont,
        with_systray: bool,
    ) ?*Bar {
        const bar = allocator.create(Bar) catch return null;

        const visual = xlib.XDefaultVisual(display, screen);
        const colormap = xlib.XDefaultColormap(display, screen);
        const depth = xlib.XDefaultDepth(display, screen);
        const root = xlib.XRootWindow(display, screen);

        const font_height = font.ascent + font.descent;
        const bar_height: i32 = @intCast(@as(i32, font_height) + 8);

        var bar_y: i32 = 0;

        if (std.mem.eql(u8, config.bar_position, "top")) {
            bar_y = monitor.mon_y;
            monitor.win_y = monitor.mon_y + bar_height;
        } else if (std.mem.eql(u8, config.bar_position, "bottom")) {
            bar_y = monitor.mon_y + monitor.mon_h - bar_height;
            monitor.win_y = monitor.mon_y;
        } else {
            allocator.destroy(bar);
            return null;
        }

        const window = xlib.c.XCreateSimpleWindow(
            display,
            root,
            monitor.mon_x,
            bar_y,
            @intCast(monitor.mon_w),
            @intCast(bar_height),
            0,
            0,
            config.scheme_normal.background,
        );

        var attributes: xlib.c.XSetWindowAttributes = undefined;
        attributes.override_redirect = xlib.True;
        attributes.event_mask = xlib.c.ExposureMask | xlib.c.ButtonPressMask;
        _ = xlib.c.XChangeWindowAttributes(display, window, xlib.c.CWOverrideRedirect | xlib.c.CWEventMask, &attributes);

        const pixmap = xlib.XCreatePixmap(
            display,
            window,
            @intCast(monitor.mon_w),
            @intCast(bar_height),
            @intCast(depth),
        );

        const graphics_context = xlib.XCreateGC(display, pixmap, 0, null);
        const xft_draw = xlib.XftDrawCreate(display, pixmap, visual, colormap);

        _ = xlib.XMapWindow(display, window);

        const systray: ?*Systray = if (with_systray)
            Systray.init(allocator, display, screen, window, bar_height, config.scheme_normal.background)
        else
            null;

        bar.* = Bar{
            .window = window,
            .pixmap = pixmap,
            .graphics_context = graphics_context,
            .xft_draw = xft_draw,
            .screen = screen,
            .visual = visual,
            .colormap = colormap,
            .width = monitor.mon_w,
            .height = bar_height,
            .monitor = monitor,
            .font = font,
            .font_height = font_height,
            .tag_widths = @splat(0),
            .layout_widths = @splat(0),
            .color_cache = undefined,
            .color_cache_len = 0,
            .scheme_normal = config.scheme_normal,
            .scheme_selected = config.scheme_selected,
            .scheme_occupied = config.scheme_occupied,
            .scheme_urgent = config.scheme_urgent,
            .hide_vacant_tags = config.hide_vacant_tags,
            .allocator = allocator,
            .block_rects = .empty,
            .dirty_left = true,
            .dirty_right = true,
            .dirty_scroll = false,
            .has_drawn = false,
            .last_left_end_x = 0,
            .last_right_start_x = monitor.mon_w,
            .scroll_ind_x = 0,
            .scroll_ind_w = 0,
            .next = null,
            .systray = systray,
            .systray_underline = false,
            .systray_color = 0xffffff,
        };

        const tag_limit = @min(config.tag_count, @as(u32, @intCast(bar.tag_widths.len)));
        for (config.tags[0..tag_limit], 0..) |tag, index| {
            bar.tag_widths[index] = bar.textWidth(display, tag);
        }
        for (0..bar.layout_widths.len) |lt_idx| {
            bar.layout_widths[lt_idx] = bar.textWidth(display, getLayoutSymbol(@intCast(lt_idx), config));
        }

        monitor.bar_win = window;
        monitor.win_h = monitor.mon_h - bar_height;

        return bar;
    }

    /// Destroys the bar's X resources and frees the allocation.
    /// Does not close the borrowed `font`.
    pub fn destroy(self: *Bar, display: *xlib.Display) void {
        if (self.systray) |tray| tray.deinit();

        for (self.color_cache[0..self.color_cache_len]) |*entry| {
            xlib.XftColorFree(display, self.visual, self.colormap, &entry.xft);
        }
        self.color_cache_len = 0;

        if (self.xft_draw) |xft_draw| xlib.XftDrawDestroy(xft_draw);

        _ = xlib.XFreeGC(display, self.graphics_context);
        _ = xlib.XFreePixmap(display, self.pixmap);
        _ = xlib.c.XDestroyWindow(display, self.window);
        self.block_rects.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn setSystrayConfig(self: *Bar, underline: bool, col: u32) void {
        self.systray_underline = underline;
        self.systray_color = col;
    }

    pub fn invalidate(self: *Bar) void {
        self.dirty_left = true;
        self.dirty_right = true;
        self.dirty_scroll = false;
    }

    pub fn invalidateLeft(self: *Bar) void {
        self.dirty_left = true;
        self.dirty_scroll = false;
    }

    pub fn invalidateRight(self: *Bar) void {
        self.dirty_right = true;
    }

    pub fn invalidateScrollIndicator(self: *Bar) void {
        if (!self.dirty_left) {
            self.dirty_scroll = true;
        }
    }

    pub fn needsRedraw(self: *const Bar) bool {
        return !self.has_drawn or self.dirty_left or self.dirty_right or self.dirty_scroll;
    }

    /// Serves an Expose event directly from the offscreen pixmap if nothing is
    /// dirty, avoiding Xft glyph re-rasterization.
    pub fn handleExpose(
        self: *Bar,
        display: *xlib.Display,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        config: config_mod.Config,
        blocks: []Block,
    ) void {
        if (!self.monitor.show_bar) return;
        if (self.needsRedraw()) {
            self.draw(display, config, blocks);
            return;
        }
        const cx = @max(0, @min(x, self.width));
        const cy = @max(0, @min(y, self.height));
        const cw = @max(0, @min(w, self.width - cx));
        const ch = @max(0, @min(h, self.height - cy));
        if (cw > 0 and ch > 0) {
            _ = xlib.XCopyArea(display, self.pixmap, self.window, self.graphics_context, cx, cy, @intCast(cw), @intCast(ch), cx, cy);
        }
    }

    /// Redraws only the dirty region(s) of the bar if visible.
    pub fn draw(self: *Bar, display: *xlib.Display, config: config_mod.Config, blocks: []Block) void {
        if (!self.needsRedraw() or !self.monitor.show_bar) return;

        const padding: i32 = 8;
        const text_y = @divTrunc(self.height + self.font_height, 2) - 4;

        // Fast path: only the scroll minimap moved on the left side.
        if (self.has_drawn and !self.dirty_left and self.dirty_scroll and self.scroll_ind_w > 0) {
            self.fillRect(display, self.scroll_ind_x, 0, self.scroll_ind_w, self.height, self.scheme_normal.background);
            const drawn_w = self.drawScrollIndicator(display, self.scroll_ind_x, config.scroll_indicator_width);
            const copy_w = @max(self.scroll_ind_w, drawn_w);
            self.scroll_ind_w = drawn_w;
            if (copy_w > 0) {
                _ = xlib.XCopyArea(
                    display,
                    self.pixmap,
                    self.window,
                    self.graphics_context,
                    self.scroll_ind_x,
                    0,
                    @intCast(copy_w),
                    @intCast(self.height),
                    self.scroll_ind_x,
                    0,
                );
            }
            self.dirty_scroll = false;
            if (!self.dirty_right) return;
        }

        const want_full = !self.has_drawn or (self.dirty_left and self.dirty_right);
        if (!want_full and self.dirty_right and !self.dirty_left and !self.dirty_scroll) {
            const new_right_x = self.measureRightStartX(display, blocks, padding);
            if (new_right_x >= self.last_left_end_x) {
                const clear_x = @max(self.last_left_end_x, @min(self.last_right_start_x, new_right_x));
                const clear_w = self.width - clear_x;
                if (clear_w > 0) {
                    self.fillRect(display, clear_x, 0, clear_w, self.height, self.scheme_normal.background);
                    self.last_right_start_x = self.drawRightSection(display, blocks, padding, text_y);
                    _ = xlib.XCopyArea(display, self.pixmap, self.window, self.graphics_context, clear_x, 0, @intCast(clear_w), @intCast(self.height), clear_x, 0);
                }
                self.dirty_right = false;
                return;
            }
        }

        if (!want_full and self.dirty_left and !self.dirty_right) {
            const new_left_end_x = self.measureLeftEndX(display, config, padding);
            if (new_left_end_x <= self.last_right_start_x) {
                const clear_w = @min(self.last_right_start_x, @max(self.last_left_end_x, new_left_end_x));
                if (clear_w > 0) {
                    self.fillRect(display, 0, 0, clear_w, self.height, self.scheme_normal.background);
                    self.last_left_end_x = self.drawLeftSection(display, config, padding, text_y);
                    _ = xlib.XCopyArea(display, self.pixmap, self.window, self.graphics_context, 0, 0, @intCast(clear_w), @intCast(self.height), 0, 0);
                }
                self.dirty_left = false;
                self.dirty_scroll = false;
                return;
            }
        }

        // Full bar redraw (first paint, both sides dirty, or sections overlapped).
        self.fillRect(display, 0, 0, self.width, self.height, self.scheme_normal.background);
        self.last_left_end_x = self.drawLeftSection(display, config, padding, text_y);
        self.last_right_start_x = self.drawRightSection(display, blocks, padding, text_y);

        _ = xlib.XCopyArea(display, self.pixmap, self.window, self.graphics_context, 0, 0, @intCast(self.width), @intCast(self.height), 0, 0);
        self.dirty_left = false;
        self.dirty_right = false;
        self.dirty_scroll = false;
        self.has_drawn = true;
    }

    fn measureLeftEndX(self: *Bar, display: *xlib.Display, config: config_mod.Config, padding: i32) i32 {
        var x_position: i32 = 0;
        const monitor = self.monitor;
        const current_tags = monitor.tagset[monitor.sel_tags];
        const occupied_tags = computeOccupiedTags(monitor);

        const tag_limit = @min(config.tag_count, @as(u32, @intCast(self.tag_widths.len)));
        for (0..tag_limit) |index| {
            const tag_mask: u32 = @as(u32, 1) << @intCast(index);
            const is_selected = (current_tags & tag_mask) != 0;
            const is_occupied = (occupied_tags & tag_mask) != 0;
            if (self.hide_vacant_tags and !is_occupied and !is_selected) continue;
            x_position += self.tag_widths[index] + padding * 2;
        }
        x_position += padding;

        const layout_width = if (monitor.sel_lt < self.layout_widths.len)
            self.layout_widths[monitor.sel_lt]
        else
            self.textWidth(display, getLayoutSymbol(monitor.sel_lt, config));
        x_position += layout_width + padding;

        if (config.scroll_indicator and monitor.sel_lt == @intFromEnum(config_mod.Layouts.scrolling)) {
            const ind_w: i32 = if (config.scroll_indicator_width > 0) config.scroll_indicator_width else self.height * 4;
            x_position += ind_w + padding;
        }
        return x_position;
    }

    fn measureRightStartX(self: *Bar, display: *xlib.Display, blocks: []Block, padding: i32) i32 {
        const systray_width: i32 = if (self.systray) |tray| tray.width() else 0;
        var block_x: i32 = self.width - padding - systray_width;
        if (systray_width > 0) block_x -= padding;

        var block_index: usize = blocks.len;
        while (block_index > 0) {
            block_index -= 1;
            const block = &blocks[block_index];
            const content_width = if (block.cached_width >= 0) block.cached_width else blk: {
                const w = self.textWidth(display, block.getContent());
                block.cached_width = w;
                break :blk w;
            };
            block_x -= content_width + padding;
        }
        return @max(0, block_x);
    }

    fn drawLeftSection(self: *Bar, display: *xlib.Display, config: config_mod.Config, padding: i32, text_y: i32) i32 {
        var x_position: i32 = 0;
        const monitor = self.monitor;
        const current_tags = monitor.tagset[monitor.sel_tags];
        const occupied_tags = computeOccupiedTags(monitor);

        const tag_limit = @min(config.tag_count, @as(u32, @intCast(self.tag_widths.len)));
        for (config.tags[0..tag_limit], 0..) |tag, index| {
            const tag_mask: u32 = @as(u32, 1) << @intCast(index);
            const is_selected = (current_tags & tag_mask) != 0;
            const is_occupied = (occupied_tags & tag_mask) != 0;

            if (self.hide_vacant_tags and !is_occupied and !is_selected) continue;

            const scheme = if (is_selected)
                self.scheme_selected
            else if (is_occupied)
                self.scheme_occupied
            else
                self.scheme_normal;

            const tag_text_width = self.tag_widths[index];
            const tag_width = tag_text_width + padding * 2;

            if (is_selected) {
                self.fillRect(display, x_position, self.height - 3, tag_width, 3, scheme.border);
            }

            self.drawText(display, x_position + padding, text_y, tag, scheme.foreground);
            x_position += tag_width;
        }

        x_position += padding;

        const layout_symbol = getLayoutSymbol(monitor.sel_lt, config);
        self.drawText(display, x_position, text_y, layout_symbol, self.scheme_normal.foreground);
        const layout_width = if (monitor.sel_lt < self.layout_widths.len)
            self.layout_widths[monitor.sel_lt]
        else
            self.textWidth(display, layout_symbol);
        x_position += layout_width + padding;

        if (config.scroll_indicator and monitor.sel_lt == @intFromEnum(config_mod.Layouts.scrolling)) {
            self.scroll_ind_x = x_position;
            const ind_w = self.drawScrollIndicator(display, x_position, config.scroll_indicator_width);
            self.scroll_ind_w = ind_w;
            x_position += ind_w + padding;
        } else {
            self.scroll_ind_x = 0;
            self.scroll_ind_w = 0;
        }
        return x_position;
    }

    fn drawRightSection(self: *Bar, display: *xlib.Display, blocks: []Block, padding: i32, text_y: i32) i32 {
        if (self.block_rects.items.len != blocks.len) {
            self.block_rects.resize(self.allocator, blocks.len) catch {};
        }

        const systray_width: i32 = if (self.systray) |tray| tray.width() else 0;
        var block_x: i32 = self.width - padding - systray_width;
        if (systray_width > 0) block_x -= padding;

        var block_index: usize = blocks.len;
        while (block_index > 0) {
            block_index -= 1;
            const block = &blocks[block_index];
            const content = block.getContent();
            const content_width = if (block.cached_width >= 0) block.cached_width else blk: {
                const w = self.textWidth(display, content);
                block.cached_width = w;
                break :blk w;
            };
            block_x -= content_width;
            if (block_index < self.block_rects.items.len) {
                self.block_rects.items[block_index] = .{
                    .x_start = block_x,
                    .x_end = block_x + content_width,
                };
            }
            const col: u32 = @intCast(block.color());
            self.drawText(display, block_x, text_y, content, col);
            if (block.underline) {
                self.fillRect(display, block_x, self.height - 2, content_width, 2, col);
            }
            block_x -= padding;
        }

        if (self.systray) |tray| {
            const systray_x = self.width - systray_width - padding;
            tray.updatePosition(systray_x, 0);
            if (self.systray_underline and systray_width > 0) {
                self.fillRect(display, systray_x, self.height - 2, systray_width, 2, self.systray_color);
            }
        }
        return @max(0, block_x);
    }

    /// Returns the index of the tag the user clicked on, or null if the
    /// click was outside the tag area.
    pub fn handleClick(self: *Bar, click_x: i32, config: config_mod.Config) ?usize {
        var x_position: i32 = 0;
        const padding: i32 = 8;
        const monitor = self.monitor;
        const current_tags = monitor.tagset[monitor.sel_tags];
        const occupied_tags = computeOccupiedTags(monitor);

        const tag_limit = @min(config.tag_count, @as(u32, @intCast(self.tag_widths.len)));
        for (0..tag_limit) |index| {
            const tag_mask = @as(u32, 1) << @intCast(index);
            const is_selected = (current_tags & tag_mask) != 0;
            const is_occupied = (occupied_tags & tag_mask) != 0;

            if (self.hide_vacant_tags and !is_occupied and !is_selected) continue;

            const tag_width = self.tag_widths[index] + padding * 2;
            if (click_x >= x_position and click_x < x_position + tag_width) {
                return index;
            }
            x_position += tag_width;
        }
        return null;
    }

    /// Returns the click action of the block the user clicked on, or null.
    pub fn handleBlockClick(self: *const Bar, click_x: i32, blocks: []const Block) ?config_mod.ClickAction {
        const count = @min(blocks.len, self.block_rects.items.len);
        for (blocks[0..count], self.block_rects.items[0..count]) |block, rect| {
            if (block.click != null and click_x >= rect.x_start and click_x < rect.x_end) {
                return block.click;
            }
        }
        return null;
    }

    /// toggle-able minimap on bar to indicate your scrolling position
    /// (similar to waybar per Fedesito's request)
    fn drawScrollIndicator(
        self: *Bar,
        display: *xlib.Display,
        x: i32,
        configured_width: i32,
    ) i32 {
        const monitor = self.monitor;
        const geo = scrolling.geometry(monitor);
        const content = scrolling.contentWidthWithGeo(monitor, geo);
        if (geo.count == 0 or content <= 0) return 0;

        const total: i32 = if (configured_width > 0) configured_width else self.height * 4;
        const scale = @as(f32, @floatFromInt(total)) / @as(f32, @floatFromInt(@max(content, geo.available_w)));
        const box_height = @max(4, @divTrunc(self.height, 3));
        const box_y = @divTrunc(self.height - box_height, 2);

        var current = client_mod.nextTiled(monitor.clients);
        var left: i32 = 0;
        while (current) |client| : (current = client_mod.nextTiled(client.next)) {
            const width = scrolling.windowWidth(monitor, client, geo);
            const box_x = x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(left)) * scale));
            const box_w = @max(2, @as(i32, @intFromFloat(@as(f32, @floatFromInt(width)) * scale)) - 1);
            const color = if (client == monitor.sel) self.scheme_selected.border else self.scheme_normal.border;
            self.fillRect(display, box_x, box_y, box_w, box_height, color);
            left += width + geo.inner;
        }

        const view_left = @max(0, monitor.scroll_offset);
        const view_right = @min(@max(content, geo.available_w), monitor.scroll_offset + geo.available_w);
        if (view_right > view_left) {
            const line_x = x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(view_left)) * scale));
            const line_w = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(view_right - view_left)) * scale)));
            self.fillRect(display, line_x, self.height - 3, line_w, 2, self.scheme_occupied.border);
        }

        return total;
    }

    fn fillRect(self: *Bar, display: *xlib.Display, x: i32, y: i32, width: i32, height: i32, color: c_ulong) void {
        _ = xlib.XSetForeground(display, self.graphics_context, color);
        _ = xlib.XFillRectangle(display, self.pixmap, self.graphics_context, x, y, @intCast(width), @intCast(height));
    }

    fn lookupOrAllocColor(self: *Bar, display: *xlib.Display, rgb: u32) ?struct { xft: xlib.XftColor, cached: bool } {
        for (self.color_cache[0..self.color_cache_len]) |entry| {
            if (entry.rgb == rgb) return .{ .xft = entry.xft, .cached = true };
        }

        var xft_color: xlib.XftColor = undefined;
        var render_color: xlib.XRenderColor = .{
            .red = @intCast((rgb >> 16 & 0xff) * 257),
            .green = @intCast((rgb >> 8 & 0xff) * 257),
            .blue = @intCast((rgb & 0xff) * 257),
            .alpha = 0xffff,
        };
        if (xlib.XftColorAllocValue(display, self.visual, self.colormap, &render_color, &xft_color) == 0) {
            return null;
        }

        if (self.color_cache_len < self.color_cache.len) {
            self.color_cache[self.color_cache_len] = .{ .rgb = rgb, .xft = xft_color };
            self.color_cache_len += 1;
            return .{ .xft = xft_color, .cached = true };
        }
        return .{ .xft = xft_color, .cached = false };
    }

    fn drawText(self: *Bar, display: *xlib.Display, x: i32, y: i32, text: []const u8, color: u32) void {
        if (self.xft_draw == null or text.len == 0) return;

        var entry = self.lookupOrAllocColor(display, color) orelse return;
        xlib.XftDrawStringUtf8(self.xft_draw, &entry.xft, self.font, x, y, text.ptr, @intCast(text.len));
        if (!entry.cached) {
            xlib.XftColorFree(display, self.visual, self.colormap, &entry.xft);
        }
    }

    fn textWidth(self: *Bar, display: *xlib.Display, text: []const u8) i32 {
        if (text.len == 0) return 0;

        var extents: xlib.XGlyphInfo = undefined;
        xlib.XftTextExtentsUtf8(display, self.font, text.ptr, @intCast(text.len), &extents);
        return extents.xOff;
    }
};

// Bar list helpers >.<

/// Marks all bars in the list as needing a full redraw.
pub fn invalidateBars(bars: ?*Bar) void {
    var current = bars;
    while (current) |bar| {
        bar.invalidate();
        current = bar.next;
    }
}

/// Marks the right section (blocks/systray) of all bars as needing a redraw.
pub fn invalidateBarBlocks(bars: ?*Bar) void {
    var current = bars;
    while (current) |bar| {
        bar.invalidateRight();
        current = bar.next;
    }
}

/// Destroys all bars in the list and frees their resources.
pub fn destroyBars(bars: ?*Bar, display: *xlib.Display) void {
    var current = bars;
    while (current) |bar| {
        const next = bar.next;
        bar.destroy(display);
        current = next;
    }
}

/// Returns the bar whose window matches `win`, or null.
pub fn windowToBar(bars: ?*Bar, win: xlib.Window) ?*Bar {
    var current = bars;
    while (current) |bar| {
        if (bar.window == win) return bar;
        current = bar.next;
    }
    return null;
}

pub fn getSystray(bars: ?*Bar) ?*Systray {
    var current = bars;
    while (current) |bar| {
        if (bar.systray) |tray| return tray;
        current = bar.next;
    }
    return null;
}

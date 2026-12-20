const std = @import("std");
const mem = std.mem;

const display_mod = @import("../x11/display.zig");
const font_mod = @import("../x11/font.zig");
const xlib = @import("../x11/xlib.zig");
const atoms_mod = @import("../x11/atoms.zig");
const spawn_mod = @import("../spawn.zig");
const chord_mod = @import("../keyboard/chord.zig");
const monitor_mod = @import("../monitor.zig");
const client_mod = @import("../client.zig");
const bar_mod = @import("../bar/bar.zig");
const blocks_mod = @import("../bar/blocks/blocks.zig");
const config_mod = @import("../config/config.zig");
const overlay_mod = @import("../overlay.zig");
const animations = @import("../animations.zig");
const tiling = @import("../layouts/tiling.zig");
const monocle = @import("../layouts/monocle.zig");
const floating = @import("../layouts/floating.zig");
const scrolling = @import("../layouts/scrolling.zig");
const grid = @import("../layouts/grid.zig");
const dwindle = @import("../layouts/dwindle.zig");
const gesture_mod = @import("../input/gesture.zig");
const log = @import("../log.zig");

pub const core = @import("core.zig");
pub const actions = @import("actions.zig");
pub const handlers = @import("handlers.zig");

const Display = display_mod.Display;
const Atoms = atoms_mod.Atoms;
const ChordState = chord_mod.ChordState;
const Monitor = monitor_mod.Monitor;
const Bar = bar_mod.Bar;
const Config = config_mod.Config;

// Standard ICCCM WM_STATE values used by get_state and set_client_state.
pub const NormalState: c_long = 1;
pub const WithdrawnState: c_long = 0;
pub const IconicState: c_long = 3;
pub const IsViewable: c_int = 2;

pub const gesture_deceleration: f64 = 0.997;
pub const gesture_history_size = 32;
pub const gesture_history_ms: i64 = 150;

pub const GestureSample = struct {
    dx: f64,
    time_ms: i64,
};

pub const GestureState = struct {
    active: bool = false,
    monitor: ?*Monitor = null,
    position: f64 = 0,
    history: [gesture_history_size]GestureSample = undefined,
    history_len: usize = 0,

    pub fn push(self: *GestureState, dx: f64, time_ms: i64) void {
        if (self.history_len == gesture_history_size) {
            std.mem.copyForwards(GestureSample, self.history[0 .. gesture_history_size - 1], self.history[1..]);
            self.history_len -= 1;
        }
        self.history[self.history_len] = .{ .dx = dx, .time_ms = time_ms };
        self.history_len += 1;
    }

    pub fn velocity(self: *const GestureState, now_ms: i64) f64 {
        if (self.history_len < 2) return 0.0;
        const cutoff = now_ms - gesture_history_ms;
        var total: f64 = 0.0;
        var first: ?i64 = null;
        var last: i64 = 0;
        for (self.history[0..self.history_len]) |sample| {
            if (sample.time_ms < cutoff) continue;
            total += sample.dx;
            if (first == null) first = sample.time_ms;
            last = sample.time_ms;
        }
        const start = first orelse return 0.0;
        const span = last - start;
        if (span <= 0) return 0.0;
        return total / @as(f64, @floatFromInt(span)) * 1000.0;
    }
};

pub const Cursors = struct {
    normal: xlib.Cursor,
    resize: xlib.Cursor,
    move: xlib.Cursor,

    pub fn init(display: *Display) Cursors {
        return .{
            .normal = xlib.XCreateFontCursor(display.handle, xlib.XC_left_ptr),
            .resize = xlib.XCreateFontCursor(display.handle, xlib.XC_sizing),
            .move = xlib.XCreateFontCursor(display.handle, xlib.XC_fleur),
        };
    }

    pub fn deinit(self: Cursors, display: *xlib.Display) void {
        _ = xlib.XFreeCursor(display, self.normal);
        _ = xlib.XFreeCursor(display, self.resize);
        _ = xlib.XFreeCursor(display, self.move);
    }
};

pub const WindowManager = struct {
    allocator: mem.Allocator,
    env: *std.process.Environ.Map,
    io: std.Io,

    /// The connection to the X server.
    display: Display,
    x11_fd: c_int,
    /// Invisible 1×1 window used to satisfy the _NET_SUPPORTING_WM_CHECK
    /// EWMH convention.
    wm_check_window: xlib.Window,

    atoms: Atoms,
    cursors: Cursors,
    /// Cached numlock modifier mask, refreshed before any key/button grab.
    numlock_mask: c_uint,

    config: Config,
    /// Path to the config file that was loaded.
    /// Null if using default config.
    config_path: ?[]const u8,

    /// Head of the linked list of all managed monitors.
    monitors: ?*Monitor,
    /// The monitor that currently has input focus.
    selected_monitor: ?*Monitor,

    /// Head of the linked list of status bars (one per monitor).
    bars: ?*Bar,
    /// Shared Xft font borrowed by bars and the keybind overlay.
    font: ?*xlib.XftFont,
    /// Shared status bar blocks updated once per interval across all monitors.
    blocks: std.ArrayList(blocks_mod.Block),
    next_block_update_ms: i64,
    blocks_generation: u64,

    chord: ChordState,

    overlay: ?*overlay_mod.KeybindOverlay,

    scroll_animation: animations.ScrollAnimation,
    animation_config: animations.AnimationConfig,
    animation_monitor: ?*Monitor,
    gesture: GestureState,
    gestures: ?gesture_mod.Gestures,
    gestures_init_failed: bool,

    running: bool,
    next_spawn_floating: bool = false,
    next_spawn_bypass_rules: bool = false,
    last_motion_monitor: ?*Monitor,

    /// Initialises the window manager
    ///
    /// Returns an error if the display cannot be opened or another WM is
    /// already running.
    pub fn init(allocator: mem.Allocator, config: Config, config_path: ?[]const u8, env: *std.process.Environ.Map, io: std.Io) !WindowManager {
        var display = try Display.open();
        errdefer display.close();

        try display.becomeWindowManager();

        const x11_fd = xlib.XConnectionNumber(display.handle);

        const atoms_result = Atoms.init(display.handle, display.root);
        const cursors = Cursors.init(&display);
        _ = xlib.XDefineCursor(display.handle, display.root, cursors.normal);

        tiling.setDisplay(display.handle);
        tiling.setScreenSize(display.screenWidth(), display.screenHeight());

        var wm = WindowManager{
            .allocator = allocator,
            .env = env,
            .io = io,
            .display = display,
            .x11_fd = x11_fd,
            .wm_check_window = atoms_result.check_window,
            .atoms = atoms_result.atoms,
            .cursors = cursors,
            .numlock_mask = 0,
            .config = config,
            .config_path = config_path,
            .monitors = null,
            .selected_monitor = null,
            .bars = null,
            .font = null,
            .blocks = .empty,
            .next_block_update_ms = 0,
            .blocks_generation = 0,
            .chord = .{},
            .overlay = null,
            .scroll_animation = .{},
            .animation_config = .{ .duration_ms = 150, .easing = .ease_out },
            .animation_monitor = null,
            .gesture = .{},
            .gestures = null,
            .gestures_init_failed = false,
            .running = true,
            .last_motion_monitor = null,
        };

        wm.font = wm.openSharedFont();
        wm.setupMonitors();
        wm.updateRootEventMask();
        wm.setupBlocks();
        wm.setupBars();
        wm.syncGestures();

        return wm;
    }

    pub fn openSharedFont(self: *WindowManager) ?*xlib.XftFont {
        const font_name_z = self.allocator.dupeSentinel(u8, self.config.font, 0) catch return null;
        defer self.allocator.free(font_name_z);
        return font_mod.openLeanFont(self.display.handle, self.display.screen, font_name_z);
    }

    pub fn closeSharedFont(self: *WindowManager) void {
        if (self.font) |font| {
            xlib.XftFontClose(self.display.handle, font);
            self.font = null;
        }
    }

    pub fn updateRootEventMask(self: *WindowManager) void {
        const multi_monitor = self.monitors != null and self.monitors.?.next != null;
        self.display.setRootEventMask(multi_monitor);
    }

    fn selectedMonitorUsesScrolling(self: *const WindowManager) bool {
        const mon = self.selected_monitor orelse return false;
        return core.isScrollingLayout(mon);
    }

    /// Lazily initializes libinput touchpad gestures only when scrolling
    /// layout is active, and suspends the device fd whenever the focused
    /// monitor is on a non-scrolling layout so idle/non-scrolling wakeups stay zero.
    pub fn syncGestures(self: *WindowManager) void {
        if (!gesture_mod.enabled) return;
        if (!self.config.gesture_enabled) {
            if (self.gestures) |*gestures| {
                gestures.deinit();
                self.gestures = null;
                self.gesture = .{};
            }
            return;
        }

        const want_active = self.selectedMonitorUsesScrolling();
        if (want_active) {
            if (self.gestures) |*gestures| {
                gestures.setSuspended(false);
            } else if (!self.gestures_init_failed) {
                self.gestures = gesture_mod.Gestures.init() catch |err| blk: {
                    self.gestures_init_failed = true;
                    std.debug.print("touchpad gestures unavailable: {s}\n", .{@errorName(err)});
                    break :blk null;
                };
                if (self.gestures != null) log.debug("touchpad gestures enabled\n", .{});
            }
        } else if (self.gestures) |*gestures| {
            gestures.setSuspended(true);
            self.gesture = .{};
        }
    }

    /// Release all allocated memory owned by the WM.
    pub fn deinit(self: *WindowManager) void {
        self.clearBlocks();
        self.blocks.deinit(self.allocator);
        self.reapChildren();

        if (self.gestures) |*gestures| {
            gestures.deinit();
            self.gestures = null;
        }

        bar_mod.destroyBars(self.bars, self.display.handle);
        self.bars = null;

        if (self.overlay) |o| {
            o.deinit(self.allocator);
            self.overlay = null;
        }

        self.closeSharedFont();

        var mon = self.monitors;
        while (mon) |m| {
            const next_mon = m.next;
            var c = m.clients;
            while (c) |client| {
                const next_client = client.next;
                client_mod.destroy(self.allocator, client);
                c = next_client;
            }
            m.clients = null;
            m.stack = null;
            m.sel = null;
            monitor_mod.destroy(self.allocator, m);
            mon = next_mon;
        }
        self.monitors = null;
        self.selected_monitor = null;

        self.cursors.deinit(self.display.handle);
        _ = xlib.XDestroyWindow(self.display.handle, self.wm_check_window);

        self.display.close();
        self.config.deinit();
    }

    const layouts = [_]*const monitor_mod.Layout{
        &tiling.layout,
        &monocle.layout,
        &floating.layout,
        &scrolling.layout,
        &grid.layout,
        &dwindle.layout,
    };

    fn initMonitor(self: *WindowManager, mon: *Monitor, num: usize, x: i16, y: i16, w: c_int, h: c_int) void {
        mon.num = @intCast(num);
        mon.mon_x = x;
        mon.mon_y = y;
        mon.mon_w = w;
        mon.mon_h = h;
        mon.win_x = x;
        mon.win_y = y;
        mon.win_w = w;
        mon.win_h = h;

        for (&mon.lt, layouts) |*slot, layout| {
            slot.* = layout;
        }

        if (config_mod.Layouts.fromString(self.config.layout)) |value| {
            mon.sel_lt = @intFromEnum(value);
        }

        for (0..10) |i| {
            for (0..layouts.len) |j| {
                mon.pertag.ltidxs[i][j] = mon.lt[j];
            }
            mon.pertag.sellts[i] = mon.sel_lt;
        }

        for (self.config.tag_layouts, 0..) |maybe_layout, i| {
            if (maybe_layout) |layout_name| {
                if (config_mod.Layouts.fromString(layout_name)) |value| {
                    mon.pertag.sellts[i + 1] = @intFromEnum(value);
                }
            }
        }

        self.initMonitorGaps(mon);
    }

    fn setupMonitors(self: *WindowManager) void {
        if (xlib.XineramaIsActive(self.display.handle) != 0) {
            var screen_count: c_int = 0;
            const screens = xlib.XineramaQueryScreens(self.display.handle, &screen_count);
            defer if (screens != null) {
                _ = xlib.XFree(@ptrCast(screens));
            };

            if (screen_count > 0 and screens != null) {
                var prev_monitor: ?*Monitor = null;
                for (0..@as(usize, @intCast(screen_count))) |index| {
                    const screen = screens[index];
                    const mon = monitor_mod.create(self.allocator) orelse continue;
                    self.initMonitor(mon, index, screen.x_org, screen.y_org, screen.width, screen.height);

                    if (prev_monitor) |prev| {
                        prev.next = mon;
                    } else {
                        self.monitors = mon;
                        self.selected_monitor = mon;
                    }
                    prev_monitor = mon;
                }
            }
        }

        if (self.monitors == null) {
            const mon = monitor_mod.create(self.allocator) orelse return;
            self.initMonitor(mon, 0, 0, 0, self.display.screenWidth(), self.display.screenHeight());
            self.monitors = mon;
            self.selected_monitor = mon;
        }
    }

    pub fn updateGeom(self: *WindowManager) bool {
        var dirty = false;

        if (xlib.XineramaIsActive(self.display.handle) != 0) {
            var n: usize = 0;
            var m = self.monitors;
            while (m) |mon| : (m = mon.next) n += 1;

            var nn: c_int = 0;
            const info = xlib.XineramaQueryScreens(self.display.handle, &nn);
            if (info == null) return false;
            defer _ = xlib.XFree(@ptrCast(info));

            const new_count: usize = @intCast(nn);

            for (0..new_count -| n) |_| {
                var last = self.monitors;
                while (last) |mon| {
                    if (mon.next == null) break;
                    last = mon.next;
                }
                const new_mon = monitor_mod.create(self.allocator) orelse continue;
                new_mon.lt[0] = &tiling.layout;
                new_mon.lt[1] = &monocle.layout;
                new_mon.lt[2] = &floating.layout;
                new_mon.lt[3] = &scrolling.layout;
                new_mon.lt[4] = &grid.layout;
                new_mon.lt[5] = &dwindle.layout;
                for (0..10) |i| {
                    new_mon.pertag.ltidxs[i][0] = new_mon.lt[0];
                    new_mon.pertag.ltidxs[i][1] = new_mon.lt[1];
                    new_mon.pertag.ltidxs[i][2] = new_mon.lt[2];
                    new_mon.pertag.ltidxs[i][3] = new_mon.lt[3];
                    new_mon.pertag.ltidxs[i][4] = new_mon.lt[4];
                    new_mon.pertag.ltidxs[i][5] = new_mon.lt[5];
                }
                if (last) |l| {
                    l.next = new_mon;
                } else {
                    self.monitors = new_mon;
                }
            }

            var i: usize = 0;
            m = self.monitors;
            while (m != null and i < new_count) : (i += 1) {
                const mon = m.?;
                const screen = info[i];
                if (i >= n or
                    screen.x_org != mon.mon_x or screen.y_org != mon.mon_y or
                    screen.width != mon.mon_w or screen.height != mon.mon_h)
                {
                    dirty = true;
                    mon.num = @intCast(i);
                    mon.mon_x = screen.x_org;
                    mon.mon_y = screen.y_org;
                    mon.mon_w = screen.width;
                    mon.mon_h = screen.height;
                    mon.win_x = screen.x_org;
                    mon.win_y = screen.y_org;
                    mon.win_w = screen.width;
                    mon.win_h = screen.height;
                    self.initMonitorGaps(mon);
                }
                m = mon.next;
            }

            for (0..n -| @max(new_count, 1)) |_| {
                var last: ?*Monitor = null;
                var iter = self.monitors;
                while (iter) |mon| {
                    if (mon.next == null) {
                        last = mon;
                        break;
                    }
                    iter = mon.next;
                }
                const removed = last orelse continue;

                dirty = true;

                var prev: ?*Monitor = null;
                iter = self.monitors;
                while (iter) |mon| {
                    if (mon == removed) {
                        if (prev) |p| {
                            p.next = removed.next;
                        } else {
                            self.monitors = removed.next;
                        }
                        break;
                    }
                    prev = mon;
                    iter = mon.next;
                }

                if (self.selected_monitor == removed) {
                    self.selected_monitor = self.monitors;
                }

                if (self.monitors) |target| {
                    while (removed.clients) |c| {
                        removed.clients = c.next;
                        client_mod.detachStack(c);
                        c.monitor = target;
                        c.tags = target.tagset[target.sel_tags];
                        client_mod.attachWith(c, self.config.attach_method);
                        client_mod.attachStack(c);
                    }
                }

                monitor_mod.destroy(self.allocator, removed);
            }

            tiling.setScreenSize(info[0].width, info[0].height);
        } else {
            if (self.monitors == null) {
                const mon = monitor_mod.create(self.allocator) orelse return false;
                mon.lt[0] = &tiling.layout;
                mon.lt[1] = &monocle.layout;
                mon.lt[2] = &floating.layout;
                mon.lt[3] = &scrolling.layout;
                mon.lt[4] = &grid.layout;
                mon.lt[5] = &dwindle.layout;
                self.monitors = mon;
                self.selected_monitor = mon;
            }

            const sw = self.display.screenWidth();
            const sh = self.display.screenHeight();

            if (self.monitors) |mon| {
                if (mon.mon_w != sw or mon.mon_h != sh) {
                    dirty = true;
                    mon.mon_x = 0;
                    mon.mon_y = 0;
                    mon.mon_w = sw;
                    mon.mon_h = sh;
                    mon.win_x = 0;
                    mon.win_y = 0;
                    mon.win_w = sw;
                    mon.win_h = sh;
                    self.initMonitorGaps(mon);
                }
            }

            tiling.setScreenSize(sw, sh);
        }

        if (dirty) {
            self.selected_monitor = self.monitors;
            self.selected_monitor = monitor_mod.windowToMonitor(self, self.display.root);
        }

        return dirty;
    }

    pub fn rebuildBars(self: *WindowManager) void {
        bar_mod.destroyBars(self.bars, self.display.handle);
        self.bars = null;
        self.setupBars();
        self.invalidateBars();
    }

    fn initMonitorGaps(self: *WindowManager, mon: *Monitor) void {
        const cfg = &self.config;
        const any_gap_nonzero = cfg.gap_inner_h != 0 or cfg.gap_inner_v != 0 or
            cfg.gap_outer_h != 0 or cfg.gap_outer_v != 0;

        mon.smartgaps_enabled = cfg.smartgaps_enabled;
        mon.scroll_default_width = cfg.scroll_default_width;

        if (cfg.gaps_enabled and any_gap_nonzero) {
            mon.gap_inner_h = cfg.gap_inner_h;
            mon.gap_inner_v = cfg.gap_inner_v;
            mon.gap_outer_h = cfg.gap_outer_h;
            mon.gap_outer_v = cfg.gap_outer_v;
        } else {
            mon.gap_inner_h = 0;
            mon.gap_inner_v = 0;
            mon.gap_outer_h = 0;
            mon.gap_outer_v = 0;
        }
    }

    pub fn setupBlocks(self: *WindowManager) void {
        self.clearBlocks();
        if (self.config.blocks.items.len > 0) {
            for (self.config.blocks.items) |cfg_block| {
                if (cfg_block.block_type != .systray) {
                    self.blocks.append(self.allocator, configBlockToBarBlock(cfg_block)) catch {};
                }
            }
        } else {
            self.blocks.append(self.allocator, blocks_mod.Block.initRam("", 5, 0x7aa2f7, true)) catch {};
            self.blocks.append(self.allocator, blocks_mod.Block.initStatic(" | ", 0x666666, false)) catch {};
            self.blocks.append(self.allocator, blocks_mod.Block.initDatetime("", "%H:%M", 1, 0x0db9d7, true)) catch {};
        }
        self.next_block_update_ms = 0;
    }

    pub fn clearBlocks(self: *WindowManager) void {
        for (self.blocks.items) |*block| {
            block.deinit();
        }
        self.blocks.clearRetainingCapacity();
        self.blocks_generation +%= 1;
    }

    pub fn reapChildren(self: *WindowManager) void {
        while (true) {
            const pid = std.c.waitpid(-1, null, std.c.W.NOHANG);
            if (pid <= 0) break;
            for (self.blocks.items) |*block| {
                block.onChildReaped(pid);
            }
        }
    }

    pub fn anyBarVisible(self: *const WindowManager) bool {
        var current = self.bars;
        while (current) |bar| : (current = bar.next) {
            if (bar.monitor.show_bar) return true;
        }
        return false;
    }

    pub fn setupBars(self: *WindowManager) void {
        const font = self.font orelse return;
        var current_monitor = self.monitors;
        var last_bar: ?*Bar = null;
        var is_first_bar = true;
        const want_systray = configHasSystray(self.config);

        while (current_monitor) |monitor| {
            const bar = Bar.create(
                self.allocator,
                self.display.handle,
                self.display.screen,
                monitor,
                self.config,
                font,
                is_first_bar and want_systray,
            ) orelse {
                current_monitor = monitor.next;
                continue;
            };
            is_first_bar = false;

            if (tiling.bar_height == 0) {
                tiling.setBarHeight(bar.height);
            }

            for (self.config.blocks.items) |cfg_block| {
                if (cfg_block.block_type == .systray) {
                    bar.setSystrayConfig(cfg_block.underline, cfg_block.color);
                }
            }

            if (last_bar) |prev| {
                prev.next = bar;
            } else {
                self.bars = bar;
            }
            last_bar = bar;

            log.debug("bar created for monitor {d}\n", .{monitor.num});
            current_monitor = monitor.next;
        }
    }

    pub fn ensureOverlay(self: *WindowManager) ?*overlay_mod.KeybindOverlay {
        if (self.overlay) |o| return o;
        const font = self.font orelse return null;
        self.overlay = overlay_mod.KeybindOverlay.init(
            self.display.handle,
            self.display.screen,
            self.display.root,
            font,
            self.allocator,
        );
        return self.overlay;
    }

    // Wrap free functions in `bar_mod` with `self.bars` passed in.

    pub fn invalidateBars(self: *WindowManager) void {
        bar_mod.invalidateBars(self.bars);
    }

    pub fn invalidateBarBlocks(self: *WindowManager) void {
        bar_mod.invalidateBarBlocks(self.bars);
    }

    pub fn invalidateBarForMonitor(self: *WindowManager, monitor: *Monitor) void {
        var current = self.bars;
        while (current) |bar| : (current = bar.next) {
            if (bar.monitor == monitor) {
                bar.invalidate();
                return;
            }
        }
    }

    pub fn invalidateBarLeftForMonitor(self: *WindowManager, monitor: *Monitor) void {
        var current = self.bars;
        while (current) |bar| : (current = bar.next) {
            if (bar.monitor == monitor) {
                bar.invalidateLeft();
                return;
            }
        }
    }

    pub fn invalidateBarScrollForMonitor(self: *WindowManager, monitor: *Monitor) void {
        var current = self.bars;
        while (current) |bar| : (current = bar.next) {
            if (bar.monitor == monitor) {
                bar.invalidateScrollIndicator();
                return;
            }
        }
    }

    pub fn drawBars(self: *WindowManager) void {
        var current_bar = self.bars;
        while (current_bar) |bar| {
            bar.draw(self.display.handle, self.config, self.blocks.items);
            current_bar = bar.next;
        }
    }

    pub fn windowToBar(self: *WindowManager, win: xlib.Window) ?*Bar {
        return bar_mod.windowToBar(self.bars, win);
    }

    pub fn getSystray(self: *WindowManager) ?*bar_mod.Systray {
        return bar_mod.getSystray(self.bars);
    }

    /// Refreshes the cached numlock modifier bitmask from the X server's
    /// current modifier map. Called before any key or button grab so that
    /// grabs cover all numlock combinations.
    pub fn updateNumlockMask(self: *WindowManager) void {
        self.numlock_mask = 0;
        const modmap = xlib.XGetModifierMapping(self.display.handle);
        if (modmap == null) return;
        defer _ = xlib.XFreeModifiermap(modmap);

        const numlock_keycode = xlib.XKeysymToKeycode(self.display.handle, xlib.XK_Num_Lock);

        var modifier_index: usize = 0;
        while (modifier_index < 8) : (modifier_index += 1) {
            var key_index: usize = 0;
            while (key_index < @as(usize, @intCast(modmap.*.max_keypermod))) : (key_index += 1) {
                const keycode = modmap.*.modifiermap[modifier_index * @as(usize, @intCast(modmap.*.max_keypermod)) + key_index];
                if (keycode == numlock_keycode) {
                    self.numlock_mask = @as(c_uint, 1) << @intCast(modifier_index);
                }
            }
        }
    }

    /// Grabs all configured keybinds and mouse buttons from the X server.
    /// Replaces any existing grabs. Call after config load or reload.
    pub fn grabKeybinds(self: *WindowManager) void {
        self.updateNumlockMask();
        const modifiers = [_]c_uint{ 0, xlib.LockMask, self.numlock_mask, self.numlock_mask | xlib.LockMask };

        _ = xlib.XUngrabKey(self.display.handle, xlib.AnyKey, xlib.AnyModifier, self.display.root);

        for (self.config.keybinds.items) |keybind| {
            if (keybind.key_count == 0) continue;
            const first_key = keybind.keys[0];
            const keycode = xlib.XKeysymToKeycode(self.display.handle, @intCast(first_key.keysym));
            if (keycode != 0) {
                for (modifiers) |modifier| {
                    _ = xlib.XGrabKey(
                        self.display.handle,
                        keycode,
                        first_key.mod_mask | modifier,
                        self.display.root,
                        xlib.True,
                        xlib.GrabModeAsync,
                        xlib.GrabModeAsync,
                    );
                }
            }
        }

        for (self.config.buttons.items) |button| {
            if (button.click == .client_win) {
                for (modifiers) |modifier| {
                    _ = xlib.XGrabButton(
                        self.display.handle,
                        @intCast(button.button),
                        button.mod_mask | modifier,
                        self.display.root,
                        xlib.True,
                        xlib.ButtonPressMask | xlib.ButtonReleaseMask | xlib.PointerMotionMask,
                        xlib.GrabModeAsync,
                        xlib.GrabModeAsync,
                        xlib.None,
                        xlib.None,
                    );
                }
            }
        }

        log.debug("grabbed {d} keybinds from config\n", .{self.config.keybinds.items.len});
    }

    pub fn ungrabKeybinds(self: *WindowManager) void {
        _ = xlib.XUngrabKey(self.display.handle, xlib.AnyKey, xlib.AnyModifier, self.display.root);
    }

    /// Walk the existing window tree and call `manageFn` for each window
    /// that should be managed. Non-transient windows are processed first
    /// so transient (dialog) windows can be stacked on top, using a single
    /// XGetWindowAttributes + XGetTransientForHint pass.
    pub fn scanExistingWindows(self: *WindowManager, manageFn: fn (xlib.Window, *xlib.XWindowAttributes, *WindowManager) void) void {
        var root_return: xlib.Window = undefined;
        var parent_return: xlib.Window = undefined;
        var children: [*c]xlib.Window = undefined;
        var num_children: c_uint = undefined;

        if (xlib.XQueryTree(self.display.handle, self.display.root, &root_return, &parent_return, &children, &num_children) == 0) {
            return;
        }
        defer if (children != null) {
            _ = xlib.XFree(@ptrCast(children));
        };

        const TransientEntry = struct {
            win: xlib.Window,
            attrs: xlib.XWindowAttributes,
        };
        var transients: std.ArrayListUnmanaged(TransientEntry) = .empty;
        defer transients.deinit(self.allocator);

        var index: c_uint = 0;
        while (index < num_children) : (index += 1) {
            const win = children[index];
            var window_attrs: xlib.XWindowAttributes = undefined;
            if (xlib.XGetWindowAttributes(self.display.handle, win, &window_attrs) == 0) {
                continue;
            }
            if (window_attrs.override_redirect != 0) continue;

            var trans: xlib.Window = 0;
            const is_transient = xlib.XGetTransientForHint(self.display.handle, win, &trans) != 0;

            if (window_attrs.map_state == IsViewable or self.getState(win) == IconicState) {
                if (is_transient) {
                    transients.append(self.allocator, .{ .win = win, .attrs = window_attrs }) catch {
                        manageFn(win, &window_attrs, self);
                    };
                } else {
                    manageFn(win, &window_attrs, self);
                }
            }
        }

        for (transients.items) |*entry| {
            manageFn(entry.win, &entry.attrs, self);
        }
    }

    /// Reads the ICCCM WM_STATE property for a window.
    /// Returns WithdrawnState if the property is absent or malformed.
    pub fn getState(self: *WindowManager, window: xlib.Window) c_long {
        var actual_type: xlib.Atom = 0;
        var actual_format: c_int = 0;
        var num_items: c_ulong = 0;
        var bytes_after: c_ulong = 0;
        var prop: [*c]u8 = null;

        const result = xlib.XGetWindowProperty(
            self.display.handle,
            window,
            self.atoms.wm_state,
            0,
            2,
            xlib.False,
            self.atoms.wm_state,
            &actual_type,
            &actual_format,
            &num_items,
            &bytes_after,
            &prop,
        );

        if (result != 0 or actual_type != self.atoms.wm_state or num_items < 1) {
            if (prop != null) _ = xlib.XFree(prop);
            return WithdrawnState;
        }

        const state: c_long = @as(*c_long, @ptrCast(@alignCast(prop))).*;
        _ = xlib.XFree(prop);
        return state;
    }

    /// Run the event loop until `self.running` is set to false.
    pub fn run(
        self: *WindowManager,
        eventFn: fn (*xlib.XEvent, *WindowManager) void,
        tickFn: fn (*WindowManager) void,
        gestureFn: fn (*WindowManager, gesture_mod.Event) void,
    ) void {
        const max_poll_shell_fds = 64;
        var fds: [2 + max_poll_shell_fds]std.posix.pollfd = undefined;
        fds[0] = .{ .fd = self.x11_fd, .events = std.posix.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = -1, .events = std.posix.POLL.IN, .revents = 0 };
        var shell_block_indices: [max_poll_shell_fds]usize = undefined;
        var prev_shell_count: usize = 0;
        var prev_blocks_gen: u64 = self.blocks_generation;
        var first_pass = true;

        while (self.running) {
            while (xlib.XPending(self.display.handle) > 0) {
                var event = self.display.nextEvent();
                eventFn(&event, self);
            }

            if (self.gestures) |*gestures| {
                if (first_pass or (fds[1].revents & std.posix.POLL.IN) != 0) {
                    gestures.dispatch(self, gestureFn);
                }
            }
            first_pass = false;

            if (prev_blocks_gen == self.blocks_generation) {
                var block_changed = false;
                for (0..prev_shell_count) |i| {
                    const revents = fds[2 + i].revents;
                    if ((revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) == 0) continue;
                    const idx = shell_block_indices[i];
                    if (idx < self.blocks.items.len and self.blocks.items[idx].shellFd() == fds[2 + i].fd) {
                        if (self.blocks.items[idx].pollShell()) {
                            block_changed = true;
                        }
                    }
                }
                if (block_changed) self.invalidateBarBlocks();
            }

            if (spawn_mod.consumeSigchld()) {
                self.reapChildren();
            }
            tickFn(self);

            const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            if (self.anyBarVisible() and now_ms >= self.next_block_update_ms) {
                var block_changed = false;
                var next_due: i64 = std.math.maxInt(i64);
                for (self.blocks.items) |*block| {
                    if (block.update(self.io, now_ms)) {
                        block_changed = true;
                    }
                    if (block.nextUpdateMs(now_ms)) |due| {
                        if (due < next_due) next_due = due;
                    }
                }
                if (block_changed) self.invalidateBarBlocks();
                self.next_block_update_ms = next_due;
            }

            self.drawBars();

            // XPending flushes Xlib's output buffer before checking for queued events.
            if (xlib.XPending(self.display.handle) > 0) {
                fds[1].revents = 0;
                prev_shell_count = 0;
                prev_blocks_gen = self.blocks_generation;
                continue;
            }

            fds[0] = .{ .fd = self.x11_fd, .events = std.posix.POLL.IN, .revents = 0 };
            fds[1] = .{ .fd = if (self.gestures) |*gestures| gestures.pollFd() else -1, .events = std.posix.POLL.IN, .revents = 0 };
            var nfds: usize = 2;
            prev_shell_count = 0;
            for (self.blocks.items, 0..) |*block, idx| {
                if (prev_shell_count >= max_poll_shell_fds) break;
                if (block.shellFd()) |sfd| {
                    fds[nfds] = .{ .fd = sfd, .events = std.posix.POLL.IN, .revents = 0 };
                    shell_block_indices[prev_shell_count] = idx;
                    prev_shell_count += 1;
                    nfds += 1;
                }
            }
            prev_blocks_gen = self.blocks_generation;

            const poll_timeout = computePollTimeoutMs(
                self.scroll_animation.isActive(),
                self.anyBarVisible(),
                self.next_block_update_ms,
                now_ms,
            );
            _ = std.posix.poll(fds[0..nfds], poll_timeout) catch 0;
        }
    }

    /// Reloads the configuration
    ///
    /// `loadFn` repopulates `self.config`
    /// keys/buttons are unbound before reload and rebound after
    pub fn reloadConfig(
        self: *WindowManager,
        loadFn: fn (*WindowManager) void,
    ) void {
        log.debug("reloading config...\n", .{});

        self.ungrabKeybinds();
        self.clearBlocks();

        bar_mod.destroyBars(self.bars, self.display.handle);
        self.bars = null;
        if (self.overlay) |o| {
            o.deinit(self.allocator);
            self.overlay = null;
        }
        self.closeSharedFont();

        self.config.resetForReload();
        self.gestures_init_failed = false;

        loadFn(self);

        var mon = self.monitors;
        while (mon) |m| : (mon = m.next) {
            m.scroll_default_width = self.config.scroll_default_width;
            self.initMonitorGaps(m);
        }
        self.syncGestures();

        self.font = self.openSharedFont();
        self.setupBlocks();
        self.setupBars();
        self.next_block_update_ms = 0;

        self.grabKeybinds();
        font_mod.trimHeap();
    }
};

pub fn computePollTimeoutMs(animation_active: bool, any_bar_visible: bool, next_block_update_ms: i64, now_ms: i64) i32 {
    if (animation_active) return 8;
    if (!any_bar_visible or next_block_update_ms == std.math.maxInt(i64)) return -1;
    if (next_block_update_ms <= now_ms) return 0;
    const diff = next_block_update_ms - now_ms;
    return @intCast(@min(diff, @as(i64, std.math.maxInt(i32))));
}

test "computePollTimeoutMs handles animation, hidden bars, static bars, and deadlines" {
    const testing = std.testing;
    try testing.expectEqual(@as(i32, 8), computePollTimeoutMs(true, true, 5000, 1000));
    try testing.expectEqual(@as(i32, 8), computePollTimeoutMs(true, false, 5000, 1000));
    try testing.expectEqual(@as(i32, -1), computePollTimeoutMs(false, false, 5000, 1000));
    try testing.expectEqual(@as(i32, -1), computePollTimeoutMs(false, true, std.math.maxInt(i64), 1000));
    try testing.expectEqual(@as(i32, 0), computePollTimeoutMs(false, true, 1000, 1500));
    try testing.expectEqual(@as(i32, 4200), computePollTimeoutMs(false, true, 5200, 1000));
}

fn configHasSystray(config: Config) bool {
    for (config.blocks.items) |block| {
        if (block.block_type == .systray) return true;
    }
    return false;
}

/// Converts a config block description into a live status bar block.
pub fn configBlockToBarBlock(cfg: config_mod.Block) blocks_mod.Block {
    var block = switch (cfg.block_type) {
        .static => blocks_mod.Block.initStatic(cfg.format, cfg.color, cfg.underline),
        .datetime => blocks_mod.Block.initDatetime(
            cfg.format,
            cfg.datetime_format orelse "%H:%M",
            cfg.interval,
            cfg.color,
            cfg.underline,
        ),
        .ram => blocks_mod.Block.initRam(cfg.format, cfg.interval, cfg.color, cfg.underline),
        .shell => blocks_mod.Block.initShell(
            cfg.format,
            cfg.command orelse "",
            cfg.interval,
            cfg.color,
            cfg.underline,
        ),
        .battery => blocks_mod.Block.initBattery(
            cfg.format_charging orelse "",
            cfg.format_discharging orelse "",
            cfg.format_full orelse "",
            cfg.battery_name orelse "BAT0",
            cfg.interval,
            cfg.color,
            cfg.underline,
        ),
        .cpu_temp => blocks_mod.Block.initCpuTemp(
            cfg.format,
            cfg.thermal_zone orelse "thermal_zone0",
            cfg.interval,
            cfg.color,
            cfg.underline,
        ),
        .systray => blocks_mod.Block.initStatic("", 0, false),
    };
    block.click = cfg.click;
    return block;
}

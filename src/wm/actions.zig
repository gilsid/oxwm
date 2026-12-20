const std = @import("std");

const client_mod = @import("../client.zig");
const config_mod = @import("../config/config.zig");
const lua = @import("../config/lua.zig");
const core = @import("core.zig");
const handlers = @import("handlers.zig");
const tiling = @import("../layouts/tiling.zig");
const monitor_mod = @import("../monitor.zig");
const bar_mod = @import("../bar/bar.zig");
const wm_mod = @import("wm.zig");
const xlib = @import("../x11/xlib.zig");
const spawn_mod = @import("../spawn.zig");
const log = @import("../log.zig");

const Client = client_mod.Client;
const Monitor = monitor_mod.Monitor;
const WindowManager = wm_mod.WindowManager;

const snap_distance: i32 = 32;
const drag_frame_ms: c_ulong = 8;

pub fn spawnCommand(wm: *WindowManager, cmd: []const u8) void {
    _ = wm;
    log.debug("running cmd: {s}\n", .{cmd});
    _ = spawn_mod.spawnDetachedCommand(cmd);
}

pub fn spawnTerminal(wm: *WindowManager) void {
    _ = spawn_mod.spawnDetachedSingle(wm.config.terminal);
}

pub fn movestack(direction: i32, wm: *WindowManager) void {
    if (direction == 0) return;
    const monitor = wm.selected_monitor orelse return;
    const current = monitor.sel orelse return;

    if (current.is_floating) {
        return;
    }

    var target: ?*Client = null;

    if (direction > 0) {
        target = current.next;
        while (target) |client| {
            if (client_mod.isVisible(client) and !client.is_floating) {
                break;
            }
            target = client.next;
        }
        if (target == null) {
            target = monitor.clients;
            while (target) |client| {
                if (client == current) {
                    break;
                }
                if (client_mod.isVisible(client) and !client.is_floating) {
                    break;
                }
                target = client.next;
            }
        }
    } else {
        var prev: ?*Client = null;
        var iter = monitor.clients;
        while (iter) |client| {
            if (client == current) {
                break;
            }
            if (client_mod.isVisible(client) and !client.is_floating) {
                prev = client;
            }
            iter = client.next;
        }
        if (prev == null) {
            iter = current.next;
            while (iter) |client| {
                if (client_mod.isVisible(client) and !client.is_floating) {
                    prev = client;
                }
                iter = client.next;
            }
        }
        target = prev;
    }

    if (target) |swap_client| {
        if (swap_client != current) {
            client_mod.swapClients(current, swap_client);
            core.arrange(monitor, wm);
            core.focus(current, wm);
        }
    }
}

pub fn toggleView(tag_mask: u32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const new_tags = monitor.tagset[monitor.sel_tags] ^ tag_mask;
    if (new_tags != 0) {
        monitor.tagset[monitor.sel_tags] = new_tags;

        if (new_tags == ~@as(u32, 0)) {
            monitor.pertag.prevtag = monitor.pertag.curtag;
            monitor.pertag.curtag = 0;
        }

        if ((new_tags & (@as(u32, 1) << @intCast(monitor.pertag.curtag -| 1))) == 0) {
            monitor.pertag.prevtag = monitor.pertag.curtag;
            var i: u32 = 0;
            while (i < wm.config.tag_count) : (i += 1) {
                if ((new_tags & (@as(u32, 1) << @intCast(i))) != 0) break;
            }
            monitor.pertag.curtag = i + 1;
        }

        monitor.nmaster = monitor.pertag.nmasters[monitor.pertag.curtag];
        monitor.mfact = monitor.pertag.mfacts[monitor.pertag.curtag];
        monitor.sel_lt = monitor.pertag.sellts[monitor.pertag.curtag];

        const new_show_bar = monitor.pertag.showbars[monitor.pertag.curtag];
        if (new_show_bar != monitor.show_bar) {
            monitor.show_bar = new_show_bar;
            updateBarVisibility(monitor, wm);
        }

        wm.syncGestures();
        core.focusTopClient(monitor, wm);
        core.arrange(monitor, wm);
        wm.invalidateBarLeftForMonitor(monitor);
    }
}

pub fn toggleClientTag(tag_mask: u32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const client = monitor.sel orelse return;
    const new_tags = client.tags ^ tag_mask;
    if (new_tags != 0) {
        client.tags = new_tags;
        core.focusTopClient(monitor, wm);
        core.arrange(monitor, wm);
        wm.invalidateBarLeftForMonitor(monitor);
    }
}

pub fn toggleGaps(wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    if (monitor.gap_inner_h == 0) {
        monitor.gap_inner_h = wm.config.gap_inner_h;
        monitor.gap_inner_v = wm.config.gap_inner_v;
        monitor.gap_outer_h = wm.config.gap_outer_h;
        monitor.gap_outer_v = wm.config.gap_outer_v;
    } else {
        monitor.gap_inner_h = 0;
        monitor.gap_inner_v = 0;
        monitor.gap_outer_h = 0;
        monitor.gap_outer_v = 0;
    }
    core.arrange(monitor, wm);
}

pub fn updateBarVisibility(monitor: *Monitor, wm: *WindowManager) void {
    const bar = bar_mod.windowToBar(wm.bars, monitor.bar_win) orelse return;

    if (monitor.show_bar) {
        _ = xlib.XMapWindow(wm.display.handle, bar.window);
        monitor.win_h -= bar.height;
        if (std.mem.eql(u8, wm.config.bar_position, "top")) {
            monitor.win_y += bar.height;
        }
        wm.invalidateBarForMonitor(monitor);
        wm.next_block_update_ms = 0;
    } else {
        _ = xlib.XUnmapWindow(wm.display.handle, bar.window);
        monitor.win_h += bar.height;
        if (std.mem.eql(u8, wm.config.bar_position, "top")) {
            monitor.win_y -= bar.height;
        }
    }
}

pub fn toggleBar(wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    monitor.show_bar = !monitor.show_bar;
    monitor.pertag.showbars[monitor.pertag.curtag] = monitor.show_bar;

    updateBarVisibility(monitor, wm);

    core.arrange(monitor, wm);
    wm.invalidateBarForMonitor(monitor);
}

pub fn killFocused(wm: *WindowManager) void {
    const selected = wm.selected_monitor orelse return;
    const client = selected.sel orelse return;
    log.debug("killing window: 0x{x}\n", .{client.window});

    if (!core.sendEvent(client, wm.atoms.wm_delete, wm)) {
        _ = xlib.XGrabServer(wm.display.handle);
        _ = xlib.XKillClient(wm.display.handle, client.window);
        _ = xlib.XSync(wm.display.handle, xlib.False);
        _ = xlib.XUngrabServer(wm.display.handle);
    }
}

pub fn toggleFullscreen(wm: *WindowManager) void {
    const selected = wm.selected_monitor orelse return;
    const client = selected.sel orelse return;
    core.setFullscreen(client, !client.is_fullscreen, wm);
}

pub fn viewAdjacentTag(direction: i32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const current_tag = monitor.pertag.curtag;
    const max_tag: i32 = @intCast(wm.config.tag_count);
    var new_tag: i32 = @intCast(current_tag);

    new_tag += direction;
    if (new_tag < 1) new_tag = max_tag;
    if (new_tag > max_tag) new_tag = 1;

    const tag_mask: u32 = @as(u32, 1) << @intCast(new_tag - 1);
    core.view(tag_mask, wm);
}

pub fn viewAdjacentNonemptyTag(direction: i32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const current_tag = monitor.pertag.curtag;
    const max_tag: i32 = @intCast(wm.config.tag_count);
    var new_tag: i32 = @intCast(current_tag);

    var attempts: i32 = 0;
    while (attempts < max_tag) : (attempts += 1) {
        new_tag += direction;
        if (new_tag < 1) new_tag = max_tag;
        if (new_tag > max_tag) new_tag = 1;

        const tag_mask: u32 = @as(u32, 1) << @intCast(new_tag - 1);
        if (core.hasClientsOnTag(monitor, tag_mask)) {
            core.view(tag_mask, wm);
            return;
        }
    }
}

pub fn tagClient(tag_mask: u32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const client = monitor.sel orelse return;
    if (tag_mask == 0) {
        return;
    }
    client.tags = tag_mask;
    core.focusTopClient(monitor, wm);
    core.arrange(monitor, wm);
    wm.invalidateBarLeftForMonitor(monitor);
    log.debug("tag_client: window=0x{x} tag_mask={d}\n", .{ client.window, tag_mask });
}

pub fn focusstack(direction: i32, wm: *WindowManager) void {
    if (direction == 0) return;
    const monitor = wm.selected_monitor orelse return;
    const current = monitor.sel orelse return;

    var next_client: ?*Client = null;

    if (direction > 0) {
        next_client = current.next;
        while (next_client) |client| {
            if (client_mod.isVisible(client)) {
                break;
            }
            next_client = client.next;
        }
        if (next_client == null) {
            next_client = monitor.clients;
            while (next_client) |client| {
                if (client_mod.isVisible(client)) {
                    break;
                }
                next_client = client.next;
            }
        }
    } else {
        var prev: ?*Client = null;
        var iter = monitor.clients;
        while (iter) |client| {
            if (client == current) {
                break;
            }
            if (client_mod.isVisible(client)) {
                prev = client;
            }
            iter = client.next;
        }
        if (prev == null) {
            iter = current.next;
            while (iter) |client| {
                if (client_mod.isVisible(client)) {
                    prev = client;
                }
                iter = client.next;
            }
        }
        next_client = prev;
    }

    if (next_client) |client| {
        core.focus(client, wm);
        if (client.monitor) |client_monitor| {
            core.restack(client_monitor, wm);
        }
    }
}

pub fn toggleFloating(wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const client = monitor.sel orelse return;

    if (client.is_fullscreen) {
        return;
    }

    client.is_floating = !client.is_floating;

    if (client.is_floating) {
        tiling.resize(client, client.x, client.y, client.width, client.height, false);
    }

    core.arrange(monitor, wm);
    log.debug("toggle_floating: window=0x{x} floating={}\n", .{ client.window, client.is_floating });
}

pub fn incnmaster(delta: i32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const new_val = @max(0, monitor.nmaster + delta);
    monitor.nmaster = new_val;
    monitor.pertag.nmasters[monitor.pertag.curtag] = new_val;
    core.arrange(monitor, wm);
    log.debug("incnmaster: nmaster={d}\n", .{monitor.nmaster});
}

fn focusedScrollClient(wm: *WindowManager) ?*Client {
    const monitor = wm.selected_monitor orelse return null;
    if (!core.isScrollingLayout(monitor)) return null;
    const client = monitor.sel orelse return null;
    if (client.is_floating) return null;
    return client;
}

fn effectiveScrollWidth(client: *Client) f32 {
    if (client.scroll_width > 0) return client.scroll_width;
    if (client.monitor) |monitor| return monitor.scroll_default_width;
    return 0.5;
}

pub fn cycleWidth(direction: i32, wm: *WindowManager) void {
    const client = focusedScrollClient(wm) orelse return;
    const monitor = client.monitor orelse return;
    const count: usize = @intCast(wm.config.scroll_width_preset_count);
    if (count == 0) return;
    const presets = wm.config.scroll_width_presets[0..count];
    const current = effectiveScrollWidth(client);

    var matched: ?usize = null;
    for (presets, 0..) |preset, index| {
        if (@abs(preset - current) < 0.001) matched = index;
    }

    var next: usize = 0;
    if (matched) |index| {
        const step: i32 = if (direction >= 0) 1 else -1;
        next = @intCast(@mod(@as(i32, @intCast(index)) + step, @as(i32, @intCast(count))));
    } else if (direction >= 0) {
        next = 0;
        for (presets, 0..) |preset, index| {
            if (preset > current) {
                next = index;
                break;
            }
        }
    } else {
        next = count - 1;
        var index: usize = count;
        while (index > 0) {
            index -= 1;
            if (presets[index] < current) {
                next = index;
                break;
            }
        }
    }

    client.scroll_width = presets[next];
    core.arrange(monitor, wm);
    log.debug("cycle_width: width={d:.3}\n", .{client.scroll_width});
}

pub fn setWidth(permille: i32, wm: *WindowManager) void {
    if (permille <= 0) return;
    const client = focusedScrollClient(wm) orelse return;
    const monitor = client.monitor orelse return;
    client.scroll_width = @as(f32, @floatFromInt(permille)) / 1000.0;
    core.arrange(monitor, wm);
    log.debug("set_width: width={d:.3}\n", .{client.scroll_width});
}

fn adjustScrollWidth(delta: f32, wm: *WindowManager) void {
    const client = focusedScrollClient(wm) orelse return;
    const monitor = client.monitor orelse return;
    const current = effectiveScrollWidth(client);
    if (current > 1.0) {
        const available: f32 = @floatFromInt(monitor.win_w - 2 * monitor.gap_outer_v);
        client.scroll_width = @max(100.0, @min(current + delta * available, available));
    } else {
        client.scroll_width = @max(0.1, @min(current + delta, 1.0));
    }
    core.arrange(monitor, wm);
    log.debug("adjust_width: width={d:.3}\n", .{client.scroll_width});
}

pub fn setmfact(delta: f32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    if (core.isScrollingLayout(monitor)) {
        adjustScrollWidth(delta, wm);
        return;
    }
    const new_mfact = monitor.mfact + delta;
    if (new_mfact < 0.05 or new_mfact > 0.95) {
        return;
    }
    monitor.mfact = new_mfact;
    monitor.pertag.mfacts[monitor.pertag.curtag] = new_mfact;
    core.arrange(monitor, wm);
    log.debug("setmfact: mfact={d:.2}\n", .{monitor.mfact});
}

pub fn cycleLayout(wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const new_lt = (monitor.sel_lt + 1) % @as(u32, @intCast(@typeInfo(config_mod.Layouts).@"enum".field_names.len));
    monitor.sel_lt = new_lt;
    monitor.pertag.sellts[monitor.pertag.curtag] = new_lt;
    if (new_lt != @intFromEnum(config_mod.Layouts.scrolling)) {
        monitor.scroll_offset = 0;
    }
    wm.syncGestures();
    core.arrange(monitor, wm);
    wm.invalidateBarLeftForMonitor(monitor);
    if (monitor.lt[@as(usize, monitor.sel_lt)]) |layout| {
        log.debug("cycle_layout: {s}\n", .{layout.symbol});
    }
}

pub fn setLayout(layout_name: ?[]const u8, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const name = layout_name orelse return;
    const new_lt: u32 = if (config_mod.Layouts.fromString(name)) |value|
        @intFromEnum(value)
    else {
        std.debug.print("set_layout: unknown layout '{s}'\n", .{name});
        return;
    };
    monitor.sel_lt = new_lt;
    monitor.pertag.sellts[monitor.pertag.curtag] = new_lt;
    if (new_lt != @intFromEnum(config_mod.Layouts.scrolling)) {
        monitor.scroll_offset = 0;
    }
    wm.syncGestures();
    core.arrange(monitor, wm);
    wm.invalidateBarLeftForMonitor(monitor);
    if (monitor.lt[@as(usize, monitor.sel_lt)]) |layout| {
        log.debug("set_layout: {s}\n", .{layout.symbol});
    }
}

pub fn setLayoutIndex(index: u32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const lt_index = index % @as(u32, @intCast(@typeInfo(config_mod.Layouts).@"enum".field_names.len));
    monitor.sel_lt = lt_index;
    monitor.pertag.sellts[monitor.pertag.curtag] = lt_index;
    if (lt_index != @intFromEnum(config_mod.Layouts.scrolling)) {
        monitor.scroll_offset = 0;
    }
    wm.syncGestures();
    core.arrange(monitor, wm);
    wm.invalidateBarLeftForMonitor(monitor);
    if (monitor.lt[@as(usize, monitor.sel_lt)]) |layout| {
        log.debug("set_layout_index: {s}\n", .{layout.symbol});
    }
}

fn warpCursorToMonitor(monitor: *Monitor, wm: *WindowManager) void {
    const center_x = monitor.win_x + @divTrunc(monitor.win_w, 2);
    const center_y = monitor.win_y + @divTrunc(monitor.win_h, 2);
    _ = xlib.XWarpPointer(wm.display.handle, xlib.None, wm.display.root, 0, 0, 0, 0, center_x, center_y);
}

pub fn focusmon(direction: i32, wm: *WindowManager) void {
    const selmon = wm.selected_monitor orelse return;
    const target = monitor_mod.dirToMonitor(wm, direction) orelse return;
    if (target == selmon) {
        return;
    }
    core.unfocusClient(selmon.sel, false, wm);
    wm.selected_monitor = target;
    wm.syncGestures();
    core.focus(null, wm);
    if (wm.config.warp_cursor_to_monitor) {
        warpCursorToMonitor(target, wm);
    }
    log.debug("focusmon: monitor {d}\n", .{target.num});
}

pub fn sendmon(direction: i32, wm: *WindowManager) void {
    const source_monitor = wm.selected_monitor orelse return;
    const client = source_monitor.sel orelse return;
    const target = monitor_mod.dirToMonitor(wm, direction) orelse return;

    if (target == source_monitor) {
        return;
    }

    client_mod.detach(client);
    client_mod.detachStack(client);
    client.monitor = target;
    client.tags = target.tagset[target.sel_tags];
    client_mod.attachWith(client, wm.config.attach_method);
    client_mod.attachStack(client);

    core.focusTopClient(source_monitor, wm);
    core.arrange(source_monitor, wm);
    core.arrange(target, wm);
    wm.invalidateBarLeftForMonitor(source_monitor);
    wm.invalidateBarLeftForMonitor(target);

    if (wm.config.warp_cursor_on_send) {
        warpCursorToMonitor(target, wm);
    }

    log.debug("sendmon: window=0x{x} to monitor {d}\n", .{ client.window, target.num });
}

pub fn snapX(client: *Client, new_x: i32, monitor: *Monitor) i32 {
    const client_width = client.width + 2 * client.border_width;
    if (@abs(monitor.win_x - new_x) < snap_distance) {
        return monitor.win_x;
    } else if (@abs((monitor.win_x + monitor.win_w) - (new_x + client_width)) < snap_distance) {
        return monitor.win_x + monitor.win_w - client_width;
    }
    return new_x;
}

pub fn snapY(client: *Client, new_y: i32, monitor: *Monitor) i32 {
    const client_height = client.height + 2 * client.border_width;
    if (@abs(monitor.win_y - new_y) < snap_distance) {
        return monitor.win_y;
    } else if (@abs((monitor.win_y + monitor.win_h) - (new_y + client_height)) < snap_distance) {
        return monitor.win_y + monitor.win_h - client_height;
    }
    return new_y;
}

pub fn movemouse(wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const client = monitor.sel orelse return;

    if (client.is_fullscreen) {
        return;
    }

    core.restack(monitor, wm);

    const was_floating = client.is_floating;
    if (!client.is_floating) {
        client.is_floating = true;
    }

    var root_x: c_int = undefined;
    var root_y: c_int = undefined;
    var dummy_win: xlib.Window = undefined;
    var dummy_int: c_int = undefined;
    var dummy_uint: c_uint = undefined;

    _ = xlib.XQueryPointer(wm.display.handle, wm.display.root, &dummy_win, &dummy_win, &root_x, &root_y, &dummy_int, &dummy_int, &dummy_uint);

    const grab_result = xlib.XGrabPointer(
        wm.display.handle,
        wm.display.root,
        xlib.False,
        xlib.ButtonPressMask | xlib.ButtonReleaseMask | xlib.PointerMotionMask,
        xlib.GrabModeAsync,
        xlib.GrabModeAsync,
        xlib.None,
        wm.cursors.move,
        xlib.CurrentTime,
    );

    if (grab_result != xlib.GrabSuccess) {
        return;
    }

    const dragged_window = client.window;
    const start_x = client.x;
    const start_y = client.y;
    const pointer_start_x = root_x;
    const pointer_start_y = root_y;
    var last_time: c_ulong = 0;
    var pending_motion = false;
    var pending_root_x: i32 = pointer_start_x;
    var pending_root_y: i32 = pointer_start_y;
    var client_alive = true;

    var event: xlib.XEvent = undefined;
    var done = false;

    while (!done) {
        _ = xlib.XNextEvent(wm.display.handle, &event);

        switch (event.type) {
            xlib.MotionNotify => {
                while (xlib.XCheckTypedEvent(wm.display.handle, xlib.MotionNotify, &event) != 0) {}
                const motion = &event.xmotion;
                if (last_time != 0 and (motion.time -% last_time) < drag_frame_ms) {
                    pending_motion = true;
                    pending_root_x = motion.x_root;
                    pending_root_y = motion.y_root;
                    continue;
                }
                pending_motion = false;
                last_time = motion.time;
                var new_x = start_x + (motion.x_root - pointer_start_x);
                var new_y = start_y + (motion.y_root - pointer_start_y);
                if (client.monitor) |client_monitor| {
                    new_x = snapX(client, new_x, client_monitor);
                    new_y = snapY(client, new_y, client_monitor);
                }
                tiling.resize(client, new_x, new_y, client.width, client.height, true);
                _ = xlib.XFlush(wm.display.handle);
            },
            xlib.Expose => {
                if (bar_mod.windowToBar(wm.bars, event.xexpose.window)) |bar| {
                    bar.handleExpose(wm.display.handle, event.xexpose.x, event.xexpose.y, event.xexpose.width, event.xexpose.height, wm.config, wm.blocks.items);
                    if (event.xexpose.count == 0) _ = xlib.XFlush(wm.display.handle);
                }
            },
            xlib.ButtonRelease => {
                if (pending_motion and client_alive) {
                    var new_x = start_x + (pending_root_x - pointer_start_x);
                    var new_y = start_y + (pending_root_y - pointer_start_y);
                    if (client.monitor) |client_monitor| {
                        new_x = snapX(client, new_x, client_monitor);
                        new_y = snapY(client, new_y, client_monitor);
                    }
                    tiling.resize(client, new_x, new_y, client.width, client.height, true);
                }
                done = true;
            },
            xlib.DestroyNotify, xlib.UnmapNotify, xlib.MapRequest, xlib.ConfigureRequest, xlib.ClientMessage, xlib.PropertyNotify => {
                handlers.handleEvent(&event, wm);
                if (client_mod.windowToClient(wm.monitors, dragged_window) == null) {
                    client_alive = false;
                    done = true;
                }
            },
            else => {},
        }
    }

    _ = xlib.XUngrabPointer(wm.display.handle, xlib.CurrentTime);
    if (!client_alive) return;

    const new_mon = monitor_mod.rectToMonitor(wm, client.x, client.y, client.width, client.height);
    if (new_mon != null and new_mon != monitor) {
        client_mod.detach(client);
        client_mod.detachStack(client);
        client.monitor = new_mon;
        client.tags = new_mon.?.tagset[new_mon.?.sel_tags];
        client_mod.attachWith(client, wm.config.attach_method);
        client_mod.attachStack(client);
        wm.selected_monitor = new_mon;
        wm.syncGestures();
        core.focus(client, wm);
        core.arrange(monitor, wm);
        core.arrange(new_mon.?, wm);
        wm.invalidateBarLeftForMonitor(monitor);
        wm.invalidateBarLeftForMonitor(new_mon.?);
    } else {
        core.arrange(monitor, wm);
    }

    if (wm.config.auto_tile and !was_floating) {
        const drop_monitor = client.monitor orelse return;
        const center_x = client.x + @divTrunc(client.width, 2);
        const center_y = client.y + @divTrunc(client.height, 2);

        if (client_mod.tiledWindowAt(client, drop_monitor, center_x, center_y)) |target| {
            client_mod.insertBefore(client, target);
        }

        client.is_floating = false;
        core.arrange(drop_monitor, wm);
    }
}

pub fn resizemouse(wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    const client = monitor.sel orelse return;

    if (client.is_fullscreen) {
        return;
    }

    core.restack(monitor, wm);

    // If tiled_resize_mode is enabled and window is tiled, adjust mfact instead
    if (wm.config.tiled_resize_mode and !client.is_floating) {
        resizemouseTiled(wm, monitor);
        return;
    }

    if (!client.is_floating) {
        client.is_floating = true;
    }

    const grab_result = xlib.XGrabPointer(
        wm.display.handle,
        wm.display.root,
        xlib.False,
        xlib.ButtonPressMask | xlib.ButtonReleaseMask | xlib.PointerMotionMask,
        xlib.GrabModeAsync,
        xlib.GrabModeAsync,
        xlib.None,
        wm.cursors.resize,
        xlib.CurrentTime,
    );

    if (grab_result != xlib.GrabSuccess) {
        return;
    }

    _ = xlib.XWarpPointer(wm.display.handle, xlib.None, client.window, 0, 0, 0, 0, client.width + client.border_width - 1, client.height + client.border_width - 1);

    const dragged_window = client.window;
    var event: xlib.XEvent = undefined;
    var done = false;
    var last_time: c_ulong = 0;
    var pending_motion = false;
    var pending_root_x: i32 = 0;
    var pending_root_y: i32 = 0;
    var client_alive = true;

    while (!done) {
        _ = xlib.XNextEvent(wm.display.handle, &event);

        switch (event.type) {
            xlib.MotionNotify => {
                while (xlib.XCheckTypedEvent(wm.display.handle, xlib.MotionNotify, &event) != 0) {}
                const motion = &event.xmotion;
                if (last_time != 0 and (motion.time -% last_time) < drag_frame_ms) {
                    pending_motion = true;
                    pending_root_x = motion.x_root;
                    pending_root_y = motion.y_root;
                    continue;
                }
                pending_motion = false;
                last_time = motion.time;
                applyResizeMotion(client, motion.x_root, motion.y_root);
                _ = xlib.XFlush(wm.display.handle);
            },
            xlib.Expose => {
                if (bar_mod.windowToBar(wm.bars, event.xexpose.window)) |bar| {
                    bar.handleExpose(wm.display.handle, event.xexpose.x, event.xexpose.y, event.xexpose.width, event.xexpose.height, wm.config, wm.blocks.items);
                    if (event.xexpose.count == 0) _ = xlib.XFlush(wm.display.handle);
                }
            },
            xlib.ButtonRelease => {
                if (pending_motion and client_alive) {
                    applyResizeMotion(client, pending_root_x, pending_root_y);
                }
                done = true;
            },
            xlib.DestroyNotify, xlib.UnmapNotify, xlib.MapRequest, xlib.ConfigureRequest, xlib.ClientMessage, xlib.PropertyNotify => {
                handlers.handleEvent(&event, wm);
                if (client_mod.windowToClient(wm.monitors, dragged_window) == null) {
                    client_alive = false;
                    done = true;
                }
            },
            else => {},
        }
    }

    _ = xlib.XUngrabPointer(wm.display.handle, xlib.CurrentTime);
    if (client_alive) core.arrange(monitor, wm);
}

fn applyResizeMotion(client: *Client, root_x: i32, root_y: i32) void {
    var new_width = @max(1, root_x - client.x - 2 * client.border_width + 1);
    var new_height = @max(1, root_y - client.y - 2 * client.border_width + 1);
    if (client.monitor) |client_monitor| {
        const client_right = client.x + new_width + 2 * client.border_width;
        const client_bottom = client.y + new_height + 2 * client.border_width;
        const mon_right = client_monitor.win_x + client_monitor.win_w;
        const mon_bottom = client_monitor.win_y + client_monitor.win_h;
        if (@abs(mon_right - client_right) < snap_distance) {
            new_width = @max(1, mon_right - client.x - 2 * client.border_width);
        }
        if (@abs(mon_bottom - client_bottom) < snap_distance) {
            new_height = @max(1, mon_bottom - client.y - 2 * client.border_width);
        }
    }
    tiling.resize(client, client.x, client.y, new_width, new_height, true);
}

/// Resize tiled windows by adjusting mfact with mouse drag (like Super+H/L but with mouse)
fn resizemouseTiled(wm: *WindowManager, monitor: *Monitor) void {
    const grab_result = xlib.XGrabPointer(
        wm.display.handle,
        wm.display.root,
        xlib.False,
        xlib.ButtonPressMask | xlib.ButtonReleaseMask | xlib.PointerMotionMask,
        xlib.GrabModeAsync,
        xlib.GrabModeAsync,
        xlib.None,
        wm.cursors.resize,
        xlib.CurrentTime,
    );

    if (grab_result != xlib.GrabSuccess) {
        return;
    }

    // Get initial pointer position
    var root_return: xlib.Window = undefined;
    var child_return: xlib.Window = undefined;
    var root_x: c_int = undefined;
    var root_y: c_int = undefined;
    var win_x: c_int = undefined;
    var win_y: c_int = undefined;
    var mask_return: c_uint = undefined;

    _ = xlib.XQueryPointer(
        wm.display.handle,
        wm.display.root,
        &root_return,
        &child_return,
        &root_x,
        &root_y,
        &win_x,
        &win_y,
        &mask_return,
    );

    const start_x = root_x;
    const initial_mfact = monitor.mfact;

    const total_width: f32 = @floatFromInt(monitor.win_w - 2 * monitor.gap_outer_v - monitor.gap_inner_v);

    var event: xlib.XEvent = undefined;
    var done = false;
    var last_time: c_ulong = 0;
    var pending_motion = false;
    var pending_root_x: i32 = start_x;

    while (!done) {
        _ = xlib.XNextEvent(wm.display.handle, &event);

        switch (event.type) {
            xlib.MotionNotify => {
                while (xlib.XCheckTypedEvent(wm.display.handle, xlib.MotionNotify, &event) != 0) {}
                const motion = &event.xmotion;
                if (last_time != 0 and (motion.time -% last_time) < drag_frame_ms) {
                    pending_motion = true;
                    pending_root_x = motion.x_root;
                    continue;
                }
                pending_motion = false;
                last_time = motion.time;
                applyTiledResizeMotion(wm, monitor, start_x, initial_mfact, total_width, motion.x_root);
            },
            xlib.Expose => {
                if (bar_mod.windowToBar(wm.bars, event.xexpose.window)) |bar| {
                    bar.handleExpose(wm.display.handle, event.xexpose.x, event.xexpose.y, event.xexpose.width, event.xexpose.height, wm.config, wm.blocks.items);
                    if (event.xexpose.count == 0) _ = xlib.XFlush(wm.display.handle);
                }
            },
            xlib.ButtonRelease => {
                if (pending_motion) {
                    applyTiledResizeMotion(wm, monitor, start_x, initial_mfact, total_width, pending_root_x);
                }
                done = true;
            },
            xlib.DestroyNotify, xlib.UnmapNotify, xlib.MapRequest, xlib.ConfigureRequest, xlib.ClientMessage, xlib.PropertyNotify => {
                handlers.handleEvent(&event, wm);
            },
            else => {},
        }
    }

    _ = xlib.XUngrabPointer(wm.display.handle, xlib.CurrentTime);
    core.restack(monitor, wm);
}

fn applyTiledResizeMotion(
    wm: *WindowManager,
    monitor: *Monitor,
    start_x: i32,
    initial_mfact: f32,
    total_width: f32,
    current_x: i32,
) void {
    const delta_x: f32 = @floatFromInt(current_x - start_x);
    const new_mfact = @max(0.05, @min(0.95, initial_mfact + delta_x / total_width));
    if (new_mfact != monitor.mfact) {
        monitor.mfact = new_mfact;
        monitor.pertag.mfacts[monitor.pertag.curtag] = new_mfact;
        if (monitor.lt[monitor.sel_lt]) |layout| {
            if (layout.arrange_fn) |arrange_fn| {
                arrange_fn(monitor);
            }
        }
        _ = xlib.XFlush(wm.display.handle);
    }
}

/// Config-loading callback for wm.reloadConfig().
/// Re-initialises Lua, loads the config file (or falls back to defaults),
/// and closes the Lua VM immediately afterwards.
pub fn reloadLoadConfig(wm: *WindowManager) void {
    if (!lua.init(&wm.config)) {
        std.debug.print("reload failed to init lua, restoring defaults\n", .{});
        config_mod.initializeDefaultConfig(&wm.config);
        return;
    }
    defer lua.deinit();

    const loaded = if (wm.config_path) |path|
        lua.loadFile(path)
    else
        lua.loadConfig(wm.env);

    if (loaded) {
        if (wm.config_path) |path| {
            log.debug("reloaded config from {s}\n", .{path});
        } else {
            log.debug("reloaded config from ~/.config/oxwm/config.lua\n", .{});
        }
    } else {
        std.debug.print("reload failed, restoring defaults\n", .{});
        config_mod.initializeDefaultConfig(&wm.config);
    }
}

pub fn executeAction(action: config_mod.Action, int_arg: i32, str_arg: ?[]const u8, wm: *WindowManager) void {
    switch (action) {
        .spawn_terminal => spawnTerminal(wm),
        .spawn => {
            if (str_arg) |cmd| spawnCommand(wm, cmd);
        },
        .kill_client => killFocused(wm),
        .quit => {
            log.debug("quit keybind pressed\n", .{});
            wm.running = false;
        },
        .reload_config => wm.reloadConfig(reloadLoadConfig),
        .restart => wm.reloadConfig(reloadLoadConfig),
        .show_keybinds => {
            if (wm.ensureOverlay()) |overlay| {
                const mon = wm.selected_monitor orelse wm.monitors;
                if (mon) |m| {
                    overlay.toggle(m.mon_x, m.mon_y, m.mon_w, m.mon_h, &wm.config);
                }
            }
        },
        .focus_next => focusstack(if (int_arg == 0) 1 else int_arg, wm),
        .focus_prev => focusstack(-1, wm),
        .move_next => movestack(if (int_arg == 0) 1 else int_arg, wm),
        .move_prev => movestack(-1, wm),
        .resize_master => setmfact(@as(f32, @floatFromInt(int_arg)) / 1000.0, wm),
        .inc_master => incnmaster(1, wm),
        .dec_master => incnmaster(-1, wm),
        .toggle_floating => toggleFloating(wm),
        .toggle_fullscreen => toggleFullscreen(wm),
        .toggle_gaps => toggleGaps(wm),
        .toggle_bar => toggleBar(wm),
        .cycle_layout => cycleLayout(wm),
        .set_layout => setLayout(str_arg, wm),
        .set_layout_tiling => setLayoutIndex(0, wm),
        .set_layout_floating => setLayoutIndex(2, wm),
        .view_tag => {
            const tag_mask: u32 = @as(u32, 1) << @intCast(int_arg);
            core.view(tag_mask, wm);
        },
        .view_next_tag => viewAdjacentTag(1, wm),
        .view_prev_tag => viewAdjacentTag(-1, wm),
        .view_next_nonempty_tag => viewAdjacentNonemptyTag(1, wm),
        .view_prev_nonempty_tag => viewAdjacentNonemptyTag(-1, wm),
        .move_to_tag => {
            const tag_mask: u32 = @as(u32, 1) << @intCast(int_arg);
            tagClient(tag_mask, wm);
        },
        .toggle_view_tag => {
            const tag_mask: u32 = @as(u32, 1) << @intCast(int_arg);
            toggleView(tag_mask, wm);
        },
        .toggle_tag => {
            const tag_mask: u32 = @as(u32, 1) << @intCast(int_arg);
            toggleClientTag(tag_mask, wm);
        },
        .focus_monitor => focusmon(int_arg, wm),
        .send_to_monitor => sendmon(int_arg, wm),
        .scroll_left => core.scrollLayout(-1, wm),
        .scroll_right => core.scrollLayout(1, wm),
        .cycle_width => cycleWidth(if (int_arg == 0) 1 else int_arg, wm),
        .set_width => setWidth(int_arg, wm),
    }
}

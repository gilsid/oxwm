const std = @import("std");
const xlib = @import("../x11/xlib.zig");
const client_mod = @import("../client.zig");
const monitor_mod = @import("../monitor.zig");
const tiling = @import("../layouts/tiling.zig");
const scrolling = @import("../layouts/scrolling.zig");
const gesture_mod = @import("../input/gesture.zig");
const window_manager = @import("wm.zig");

const config_mod = @import("../config/config.zig");
const log = @import("../log.zig");

const Client = client_mod.Client;
const Monitor = monitor_mod.Monitor;
const WindowManager = window_manager.WindowManager;

pub const NormalState = window_manager.NormalState;

pub fn manage(win: xlib.Window, window_attrs: *xlib.XWindowAttributes, wm: *WindowManager) void {
    const client = client_mod.create(wm.allocator, win) orelse return;
    var trans: xlib.Window = 0;

    const initial_geo: Geometry = .{
        .x = window_attrs.x,
        .y = window_attrs.y,
        .width = window_attrs.width,
        .height = window_attrs.height,
    };

    client.x = window_attrs.x;
    client.y = window_attrs.y;
    client.width = window_attrs.width;
    client.height = window_attrs.height;
    client.old_x = window_attrs.x;
    client.old_y = window_attrs.y;
    client.old_width = window_attrs.width;
    client.old_height = window_attrs.height;
    client.old_border_width = window_attrs.border_width;
    client.border_width = wm.config.border_width;

    if (wm.config.has_title_rules) {
        updateTitle(client, wm);
    }

    if (xlib.XGetTransientForHint(wm.display.handle, win, &trans) != 0) {
        if (client_mod.windowToClient(wm.monitors, trans)) |transient_client| {
            client.monitor = transient_client.monitor;
            client.tags = transient_client.tags;
        }
    }

    if (client.monitor == null) {
        client.monitor = wm.selected_monitor;
        if (wm.next_spawn_bypass_rules) {
            if (client.monitor) |monitor| {
                client.tags = monitor.tagset[monitor.sel_tags];
            }
            wm.next_spawn_bypass_rules = false;
        } else {
            applyRules(client, wm);
        }
    }

    if (wm.next_spawn_floating) {
        client.is_floating = true;
        wm.next_spawn_floating = false;
    }

    const monitor = client.monitor orelse return;

    if (client.x + client.width > monitor.win_x + monitor.win_w) {
        client.x = monitor.win_x + monitor.win_w - client.width - 2 * client.border_width;
    }
    if (client.y + client.height > monitor.win_y + monitor.win_h) {
        client.y = monitor.win_y + monitor.win_h - client.height - 2 * client.border_width;
    }
    client.x = @max(client.x, monitor.win_x);
    client.y = @max(client.y, monitor.win_y);

    _ = xlib.XSetWindowBorderWidth(wm.display.handle, win, @intCast(client.border_width));
    _ = xlib.XSetWindowBorder(wm.display.handle, win, wm.config.border_unfocused);
    tiling.sendConfigure(client);

    updateWindowType(client, wm);
    updateSizeHints(client, wm);
    updateWmHints(client, wm);
    updateProtocols(client, wm);

    _ = xlib.XSelectInput(
        wm.display.handle,
        win,
        xlib.EnterWindowMask | xlib.FocusChangeMask | xlib.PropertyChangeMask | xlib.StructureNotifyMask,
    );
    const will_focus_immediately = client.monitor == wm.selected_monitor and client_mod.isVisible(client);
    if (!will_focus_immediately) {
        grabbuttons(client, false, wm);
    }

    if (!client.is_floating) {
        client.is_floating = trans != 0 or client.is_fixed;
        client.old_state = client.is_floating;
    }
    if (client.is_floating and !client.is_fullscreen) {
        positionFloating(client, monitor, wm.config.floating_position);
        _ = xlib.XRaiseWindow(wm.display.handle, client.window);
    }

    client_mod.attachWith(client, wm.config.attach_method);
    client_mod.attachStack(client);

    _ = xlib.XChangeProperty(wm.display.handle, wm.display.root, wm.atoms.net_client_list, xlib.XA_WINDOW, 32, xlib.PropModeAppend, @ptrCast(&client.window), 1);
    if (!client_mod.isVisible(client)) {
        _ = xlib.XMoveResizeWindow(wm.display.handle, client.window, client.x + 2 * wm.display.screenWidth(), client.y, @intCast(client.width), @intCast(client.height));
        client.is_hidden = true;
    } else {
        client.is_hidden = false;
    }
    setClientState(client, NormalState, wm);

    if (client.monitor == wm.selected_monitor) {
        const selmon = wm.selected_monitor orelse return;
        unfocusClient(selmon.sel, false, wm);
    }
    monitor.sel = client;

    if (isScrollingLayout(monitor)) {
        scrollToWindow(client, true, wm);
    }

    const pre_arrange_geo = Geometry.fromClient(client);
    arrange(monitor, wm);
    if (needsInitialGeometrySync(
        initial_geo,
        pre_arrange_geo,
        Geometry.fromClient(client),
        client.is_hidden,
        client.is_fullscreen,
    )) {
        tiling.resizeClient(client, client.x, client.y, client.width, client.height);
    }
    wm.invalidateBarLeftForMonitor(monitor);
    _ = xlib.XMapWindow(wm.display.handle, win);
    focus(null, wm);

    if (client.rule_fullscreen) {
        setFullscreen(client, true, wm);
    }
}

pub fn unmanage(client: *Client, destroyed: bool, wm: *WindowManager) void {
    const client_monitor = client.monitor;

    if (!destroyed) {
        setClientState(client, window_manager.WithdrawnState, wm);
    }

    var next_focus: ?*Client = null;
    if (client_monitor) |monitor| {
        if (monitor.sel == client and isScrollingLayout(monitor)) {
            next_focus = client.next;
            if (next_focus == null) {
                var prev: ?*Client = null;
                var iter = monitor.clients;
                while (iter) |c| {
                    if (c == client) break;
                    prev = c;
                    iter = c.next;
                }
                next_focus = prev;
            }
        }
    }

    client_mod.detach(client);
    client_mod.detachStack(client);

    if (client_monitor) |monitor| {
        if (monitor.sel == client) {
            monitor.sel = if (next_focus) |nf| nf else monitor.stack;
        }
        if (isScrollingLayout(monitor)) {
            if (wm.animation_monitor == monitor) wm.scroll_animation.stop();
            monitor.scroll_offset = @max(0, @min(monitor.scroll_offset, scrolling.maxScroll(monitor)));
            if (monitor.sel) |sel| scrollToWindow(sel, true, wm);
        }
        arrange(monitor, wm);
    }

    if (client_monitor) |monitor| {
        if (monitor.sel) |selected| {
            focus(selected, wm);
        }
    }

    client_mod.destroy(wm.allocator, client);
    updateClientList(wm);
    if (client_monitor) |monitor| {
        wm.invalidateBarLeftForMonitor(monitor);
    } else {
        wm.invalidateBars();
    }
}

pub fn focus(target_client: ?*Client, wm: *WindowManager) void {
    const selmon = wm.selected_monitor orelse return;

    var focus_client = target_client;
    if (focus_client == null or !client_mod.isVisible(focus_client.?)) {
        focus_client = selmon.stack;
        while (focus_client) |iter| {
            if (client_mod.isVisible(iter)) break;
            focus_client = iter.stack_next;
        }
    }

    if (selmon.sel != null and selmon.sel != focus_client) {
        unfocusClient(selmon.sel, false, wm);
    }

    var urgency_cleared = false;
    var monitor_changed = false;
    if (focus_client) |client| {
        if (client.monitor != selmon) {
            wm.selected_monitor = client.monitor;
            monitor_changed = true;
        }
        if (client.is_urgent) {
            setUrgent(client, false, wm);
            urgency_cleared = true;
        }
        client_mod.detachStack(client);
        client_mod.attachStack(client);
        grabbuttons(client, true, wm);
        _ = xlib.XSetWindowBorder(wm.display.handle, client.window, wm.config.border_focused);
        if (!client.never_focus) {
            _ = xlib.XSetInputFocus(wm.display.handle, client.window, xlib.RevertToPointerRoot, xlib.CurrentTime);
            _ = xlib.XChangeProperty(wm.display.handle, wm.display.root, wm.atoms.net_active_window, xlib.XA_WINDOW, 32, xlib.PropModeReplace, @ptrCast(&client.window), 1);
        }
        _ = sendEvent(client, wm.atoms.wm_take_focus, wm);
    } else {
        _ = xlib.XSetInputFocus(wm.display.handle, wm.display.root, xlib.RevertToPointerRoot, xlib.CurrentTime);
        _ = xlib.XDeleteProperty(wm.display.handle, wm.display.root, wm.atoms.net_active_window);
    }

    const current_selmon = wm.selected_monitor orelse return;
    current_selmon.sel = focus_client;
    if (monitor_changed) wm.syncGestures();

    if (focus_client) |client| {
        if (isScrollingLayout(current_selmon)) {
            scrollToWindow(client, true, wm);
        }
    }

    if (urgency_cleared) {
        wm.invalidateBarLeftForMonitor(current_selmon);
    } else if (isScrollingLayout(current_selmon) and wm.config.scroll_indicator) {
        wm.invalidateBarScrollForMonitor(current_selmon);
    }
}

pub fn unfocusClient(client: ?*Client, reset_input_focus: bool, wm: *WindowManager) void {
    const unfocus_target = client orelse return;
    grabbuttons(unfocus_target, false, wm);
    _ = xlib.XSetWindowBorder(wm.display.handle, unfocus_target.window, wm.config.border_unfocused);
    if (reset_input_focus) {
        _ = xlib.XSetInputFocus(wm.display.handle, wm.display.root, xlib.RevertToPointerRoot, xlib.CurrentTime);
        _ = xlib.XDeleteProperty(wm.display.handle, wm.display.root, wm.atoms.net_active_window);
    }
}

pub fn setFocus(client: *Client, wm: *WindowManager) void {
    if (!client.never_focus) {
        _ = xlib.XSetInputFocus(wm.display.handle, client.window, xlib.RevertToPointerRoot, xlib.CurrentTime);
        _ = xlib.XChangeProperty(wm.display.handle, wm.display.root, wm.atoms.net_active_window, xlib.XA_WINDOW, 32, xlib.PropModeReplace, @ptrCast(&client.window), 1);
    }
    _ = sendEvent(client, wm.atoms.wm_take_focus, wm);
}

pub fn restack(monitor: *Monitor, wm: *WindowManager) void {
    const selected_client = monitor.sel orelse return;

    if (selected_client.is_floating or monitor.lt[monitor.sel_lt] == null) {
        _ = xlib.XRaiseWindow(wm.display.handle, selected_client.window);
    }

    if (monitor.lt[monitor.sel_lt] != null) {
        var window_changes: xlib.c.XWindowChanges = undefined;
        window_changes.stack_mode = xlib.c.Below;
        window_changes.sibling = monitor.bar_win;

        var current = monitor.stack;
        while (current) |client| {
            if (!client.is_floating and client_mod.isVisible(client)) {
                _ = xlib.c.XConfigureWindow(wm.display.handle, client.window, xlib.c.CWSibling | xlib.c.CWStackMode, &window_changes);
                window_changes.sibling = client.window;
            }
            current = client.stack_next;
        }
    }

    _ = xlib.XSync(wm.display.handle, xlib.False);

    var discard_event: xlib.XEvent = undefined;
    while (xlib.c.XCheckMaskEvent(wm.display.handle, xlib.EnterWindowMask, &discard_event) != 0) {}
}

pub fn arrange(monitor: *Monitor, wm: *WindowManager) void {
    showhide(monitor, wm);
    if (isScrollingLayout(monitor) and !scrollInMotion(monitor, wm)) {
        var offset: i32 = @max(0, @min(monitor.scroll_offset, scrolling.maxScroll(monitor)));
        if (monitor.sel) |sel| {
            if (!sel.is_floating and client_mod.isVisible(sel)) {
                offset = scrolling.offsetToReveal(monitor, offset, sel);
            }
        }
        monitor.scroll_offset = offset;
    }
    if (monitor.lt[monitor.sel_lt]) |layout| {
        if (layout.arrange_fn) |arrange_fn| {
            arrange_fn(monitor);
        }
    }
    restack(monitor, wm);
    if (isScrollingLayout(monitor) and wm.config.scroll_indicator) wm.invalidateBarScrollForMonitor(monitor);
}

pub fn showhide(monitor: *Monitor, wm: *WindowManager) void {
    showhideClient(monitor.stack, wm);
}

pub fn showhideClient(client: ?*Client, wm: *WindowManager) void {
    const target = client orelse return;
    if (client_mod.isVisible(target)) {
        if (target.is_hidden) {
            _ = xlib.XMoveWindow(wm.display.handle, target.window, target.x, target.y);
            target.is_hidden = false;
        }
        const monitor = target.monitor orelse return;
        if ((monitor.lt[monitor.sel_lt] == null or target.is_floating) and !target.is_fullscreen) {
            tiling.resize(target, target.x, target.y, target.width, target.height, false);
        }
        showhideClient(target.stack_next, wm);
    } else {
        showhideClient(target.stack_next, wm);
        if (!target.is_hidden) {
            const client_width = target.width + 2 * target.border_width;
            _ = xlib.XMoveWindow(wm.display.handle, target.window, -2 * client_width, target.y);
            target.is_hidden = true;
        }
    }
}

pub fn grabbuttons(client: *Client, focused: bool, wm: *WindowManager) void {
    const modifiers = [_]c_uint{ 0, xlib.LockMask, wm.numlock_mask, wm.numlock_mask | xlib.LockMask };

    _ = xlib.XUngrabButton(wm.display.handle, xlib.AnyButton, xlib.AnyModifier, client.window);
    if (!focused) {
        _ = xlib.XGrabButton(
            wm.display.handle,
            xlib.AnyButton,
            xlib.AnyModifier,
            client.window,
            xlib.False,
            xlib.ButtonPressMask | xlib.ButtonReleaseMask,
            xlib.GrabModeSync,
            xlib.GrabModeSync,
            xlib.None,
            xlib.None,
        );
    }
    for (wm.config.buttons.items) |button| {
        if (button.click == .client_win) {
            for (modifiers) |modifier| {
                _ = xlib.XGrabButton(
                    wm.display.handle,
                    @intCast(button.button),
                    button.mod_mask | modifier,
                    client.window,
                    xlib.False,
                    xlib.ButtonPressMask | xlib.ButtonReleaseMask,
                    xlib.GrabModeAsync,
                    xlib.GrabModeSync,
                    xlib.None,
                    xlib.None,
                );
            }
        }
    }
}

pub fn setClientState(client: *Client, state: c_long, wm: *WindowManager) void {
    var data: [2]c_long = .{ state, xlib.None };
    _ = xlib.c.XChangeProperty(wm.display.handle, client.window, wm.atoms.wm_state, wm.atoms.wm_state, 32, xlib.PropModeReplace, @ptrCast(&data), 2);
}

pub fn publishNetWmState(client: *Client, wm: *WindowManager) void {
    var fullscreen_atom = wm.atoms.net_wm_state_fullscreen;
    const count: c_int = if (client.is_fullscreen) 1 else 0;
    _ = xlib.XChangeProperty(
        wm.display.handle,
        client.window,
        wm.atoms.net_wm_state,
        xlib.XA_ATOM,
        32,
        xlib.PropModeReplace,
        @ptrCast(&fullscreen_atom),
        count,
    );
}

pub fn setFullscreen(client: *Client, fullscreen: bool, wm: *WindowManager) void {
    const monitor = client.monitor orelse return;

    if (fullscreen and !client.is_fullscreen) {
        client.is_fullscreen = true;
        publishNetWmState(client, wm);
        client.old_state = client.is_floating;
        client.old_border_width = client.border_width;
        client.border_width = 0;
        client.is_floating = true;

        _ = xlib.XSetWindowBorderWidth(wm.display.handle, client.window, 0);
        tiling.resizeClient(client, monitor.mon_x, monitor.mon_y, monitor.mon_w, monitor.mon_h);
        _ = xlib.XRaiseWindow(wm.display.handle, client.window);

        log.debug("fullscreen enabled: window=0x{x}\n", .{client.window});
    } else if (!fullscreen and client.is_fullscreen) {
        client.is_fullscreen = false;
        publishNetWmState(client, wm);
        client.is_floating = client.old_state;
        client.border_width = client.old_border_width;

        client.x = client.old_x;
        client.y = client.old_y;
        client.width = client.old_width;
        client.height = client.old_height;

        tiling.resizeClient(client, client.x, client.y, client.width, client.height);
        arrange(monitor, wm);

        log.debug("fullscreen disabled: window=0x{x}\n", .{client.window});
    }
}

pub fn focusTopClient(monitor: *Monitor, wm: *WindowManager) void {
    var visible_client = monitor.stack;
    while (visible_client) |client| {
        if (client_mod.isVisible(client)) {
            focus(client, wm);
            return;
        }
        visible_client = client.stack_next;
    }
    monitor.sel = null;
    _ = xlib.XSetInputFocus(wm.display.handle, wm.display.root, xlib.RevertToPointerRoot, xlib.CurrentTime);
}

pub fn tickAnimations(wm: *WindowManager) void {
    if (!wm.scroll_animation.isActive()) return;

    const monitor = wm.animation_monitor orelse return;
    if (wm.scroll_animation.update(wm.io)) |new_offset| {
        if (new_offset != monitor.scroll_offset) {
            monitor.scroll_offset = new_offset;
            if (isScrollingLayout(monitor)) {
                scrolling.scroll(monitor);
                if (wm.config.scroll_indicator) wm.invalidateBarScrollForMonitor(monitor);
            } else {
                arrange(monitor, wm);
            }
        }
        if (!wm.scroll_animation.isActive()) {
            _ = xlib.XSync(wm.display.handle, xlib.False);
            var discard_event: xlib.XEvent = undefined;
            while (xlib.XCheckMaskEvent(wm.display.handle, xlib.EnterWindowMask, &discard_event) != 0) {}
        }
    }
}

pub fn isScrollingLayout(monitor: *Monitor) bool {
    if (monitor.lt[monitor.sel_lt]) |layout| {
        return layout.arrange_fn == scrolling.layout.arrange_fn;
    }
    return false;
}

fn animationActiveOn(monitor: *Monitor, wm: *WindowManager) bool {
    return wm.scroll_animation.isActive() and wm.animation_monitor == monitor;
}

pub fn scrollInMotion(monitor: *Monitor, wm: *WindowManager) bool {
    return animationActiveOn(monitor, wm) or (wm.gesture.active and wm.gesture.monitor == monitor);
}

fn scrollTarget(monitor: *Monitor, wm: *WindowManager) i32 {
    return if (animationActiveOn(monitor, wm)) wm.scroll_animation.target() else monitor.scroll_offset;
}

fn startScrollAnimation(monitor: *Monitor, target: i32, wm: *WindowManager) void {
    wm.animation_monitor = monitor;
    wm.scroll_animation.start(wm.io, monitor.scroll_offset, target, wm.animation_config);
}

pub fn scrollLayout(direction: i32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    if (!isScrollingLayout(monitor) or wm.gesture.active) return;

    const first = client_mod.nextTiled(monitor.clients) orelse return;
    var target: ?*Client = null;
    if (monitor.sel) |sel| {
        if (!sel.is_floating and client_mod.isVisible(sel)) {
            if (direction > 0) {
                target = client_mod.nextTiled(sel.next);
            } else {
                var previous: ?*Client = null;
                var current: ?*Client = first;
                while (current) |client| : (current = client_mod.nextTiled(client.next)) {
                    if (client == sel) break;
                    previous = client;
                }
                target = previous;
            }
        }
    }
    const client = target orelse (if (monitor.sel == null or monitor.sel.?.is_floating) first else return);

    focus(client, wm);
    scrollToWindow(client, true, wm);
}

pub fn scrollToWindow(client: *Client, animate: bool, wm: *WindowManager) void {
    const monitor = client.monitor orelse return;
    if (!isScrollingLayout(monitor)) return;
    if (wm.gesture.active and wm.gesture.monitor == monitor) return;

    const base = scrollTarget(monitor, wm);
    const target = scrolling.offsetToReveal(monitor, base, client);

    if (animate) {
        if (target == base and animationActiveOn(monitor, wm)) return;
        startScrollAnimation(monitor, target, wm);
    } else {
        monitor.scroll_offset = target;
        arrange(monitor, wm);
    }
}

fn nowMs(wm: *WindowManager) i64 {
    return std.Io.Timestamp.now(wm.io, .awake).toMilliseconds();
}

pub fn handleGesture(wm: *WindowManager, event: gesture_mod.Event) void {
    switch (event.kind) {
        .begin => gestureBegin(event, wm),
        .update => gestureUpdate(event, wm),
        .end => gestureEnd(event, wm),
    }
}

fn gestureBegin(event: gesture_mod.Event, wm: *WindowManager) void {
    if (event.fingers != wm.config.gesture_fingers) return;
    const monitor = wm.selected_monitor orelse return;
    if (!isScrollingLayout(monitor)) return;

    if (animationActiveOn(monitor, wm)) wm.scroll_animation.stop();

    wm.gesture = .{
        .active = true,
        .monitor = monitor,
        .position = @floatFromInt(monitor.scroll_offset),
    };
}

fn gestureUpdate(event: gesture_mod.Event, wm: *WindowManager) void {
    if (!wm.gesture.active) return;
    const monitor = wm.gesture.monitor orelse return;
    if (!isScrollingLayout(monitor)) {
        wm.gesture.active = false;
        return;
    }

    const sign: f64 = if (wm.config.gesture_natural) -1.0 else 1.0;
    const delta = event.dx * @as(f64, wm.config.gesture_speed) * sign;

    const geo = scrolling.geometry(monitor);
    const min_position: f64 = @floatFromInt(-geo.available_w);
    const max_position: f64 = @floatFromInt(scrolling.contentWidthWithGeo(monitor, geo));

    wm.gesture.position = @max(min_position, @min(wm.gesture.position + delta, max_position));
    wm.gesture.push(delta, nowMs(wm));

    const new_offset: i32 = @intFromFloat(@round(wm.gesture.position));
    if (new_offset != monitor.scroll_offset) {
        monitor.scroll_offset = new_offset;
        scrolling.scroll(monitor);
        if (wm.config.scroll_indicator) wm.invalidateBarScrollForMonitor(monitor);
    }
}

fn gestureEnd(event: gesture_mod.Event, wm: *WindowManager) void {
    _ = event;
    if (!wm.gesture.active) return;
    wm.gesture.active = false;
    const monitor = wm.gesture.monitor orelse return;
    if (!isScrollingLayout(monitor)) return;

    const velocity = wm.gesture.velocity(nowMs(wm));
    const deceleration = 1000.0 * @log(window_manager.gesture_deceleration);
    const projected = wm.gesture.position - velocity / deceleration;

    const snap = scrolling.nearestSnap(monitor, projected) orelse {
        arrange(monitor, wm);
        return;
    };

    focus(snap.client, wm);
    wm.animation_monitor = monitor;
    wm.scroll_animation.startSpring(wm.io, monitor.scroll_offset, snap.offset, velocity, .{});
    if (!wm.scroll_animation.isActive()) arrange(monitor, wm);
}

fn positionFloating(client: *Client, monitor: *Monitor, pos: config_mod.FloatingPosition) void {
    const bw = 2 * client.border_width;
    const x: i32 = switch (pos) {
        .top_left, .center_left, .bottom_left => monitor.win_x,
        .top_center, .center, .bottom_center => monitor.win_x + @divTrunc(monitor.win_w - client.width - bw, 2),
        .top_right, .center_right, .bottom_right => monitor.win_x + monitor.win_w - client.width - bw,
    };
    const y: i32 = switch (pos) {
        .top_left, .top_center, .top_right => monitor.win_y,
        .center_left, .center, .center_right => monitor.win_y + @divTrunc(monitor.win_h - client.height - bw, 2),
        .bottom_left, .bottom_center, .bottom_right => monitor.win_y + monitor.win_h - client.height - bw,
    };
    client.x = x;
    client.y = y;
}

fn ruleMatches(rule: config_mod.Rule, class_str: []const u8, instance_str: []const u8, title_str: []const u8) bool {
    const class_matches = if (rule.class) |rc| std.mem.indexOf(u8, class_str, rc) != null else true;
    const instance_matches = if (rule.instance) |ri| std.mem.indexOf(u8, instance_str, ri) != null else true;
    const title_matches = if (rule.title) |rt| std.mem.indexOf(u8, title_str, rt) != null else true;
    return class_matches and instance_matches and title_matches;
}

pub fn updateClassHint(client: *Client, wm: *WindowManager) void {
    client.res_class_len = 0;
    client.res_name_len = 0;
    client.class_valid = true;

    var class_hint: xlib.XClassHint = .{ .res_name = null, .res_class = null };
    if (xlib.XGetClassHint(wm.display.handle, client.window, &class_hint) == 0) return;
    defer {
        if (class_hint.res_class) |ptr| _ = xlib.XFree(@ptrCast(ptr));
        if (class_hint.res_name) |ptr| _ = xlib.XFree(@ptrCast(ptr));
    }

    if (class_hint.res_class) |ptr| {
        const s = std.mem.sliceTo(ptr, 0);
        const len = @min(s.len, client.res_class.len);
        @memcpy(client.res_class[0..len], s[0..len]);
        client.res_class_len = @intCast(len);
    }
    if (class_hint.res_name) |ptr| {
        const s = std.mem.sliceTo(ptr, 0);
        const len = @min(s.len, client.res_name.len);
        @memcpy(client.res_name[0..len], s[0..len]);
        client.res_name_len = @intCast(len);
    }
}

pub fn updateProtocols(client: *Client, wm: *WindowManager) void {
    client.supports_delete = false;
    client.supports_take_focus = false;
    client.protocols_valid = true;

    var protocols: [*c]xlib.Atom = undefined;
    var num_protocols: c_int = 0;
    if (xlib.XGetWMProtocols(wm.display.handle, client.window, &protocols, &num_protocols) != 0) {
        defer _ = xlib.XFree(@ptrCast(protocols));
        var index: usize = 0;
        while (index < @as(usize, @intCast(num_protocols))) : (index += 1) {
            if (protocols[index] == wm.atoms.wm_delete) client.supports_delete = true;
            if (protocols[index] == wm.atoms.wm_take_focus) client.supports_take_focus = true;
        }
    }
}

pub fn applyFullscreenRule(client: *Client, wm: *WindowManager) void {
    if (client.rule_fullscreen or client.is_fullscreen or !wm.config.has_fullscreen_rules) return;

    if (!client.class_valid) updateClassHint(client, wm);

    const class_str = client.classSlice();
    const instance_str = client.instanceSlice();
    const title_str = std.mem.sliceTo(&client.name, 0);

    for (wm.config.rules.items) |rule| {
        if (rule.is_fullscreen and ruleMatches(rule, class_str, instance_str, title_str)) {
            client.rule_fullscreen = true;
            setFullscreen(client, true, wm);
            return;
        }
    }
}

pub fn applyRules(client: *Client, wm: *WindowManager) void {
    client.is_floating = false;
    client.tags = 0;
    client.rule_fullscreen = false;

    if (wm.config.rules.items.len == 0) {
        const monitor = client.monitor orelse return;
        client.tags = monitor.tagset[monitor.sel_tags];
        return;
    }

    if (!client.class_valid) updateClassHint(client, wm);

    const class_str = client.classSlice();
    const instance_str = client.instanceSlice();
    const title_str = std.mem.sliceTo(&client.name, 0);

    var rule_focus = false;

    for (wm.config.rules.items) |rule| {
        if (ruleMatches(rule, class_str, instance_str, title_str)) {
            client.is_floating = rule.is_floating;
            if (rule.is_fullscreen) {
                client.rule_fullscreen = true;
            }
            client.tags |= rule.tags;
            if (rule.width > 0) client.scroll_width = rule.width;
            if (rule.monitor >= 0) {
                var target = wm.monitors;
                var index: i32 = 0;
                while (target) |mon| {
                    if (index == rule.monitor) {
                        client.monitor = mon;
                        break;
                    }
                    index += 1;
                    target = mon.next;
                }
            }
            if (rule.focus) {
                rule_focus = true;
            }
        }
    }

    const monitor = client.monitor orelse return;
    if (client.tags == 0) {
        client.tags = monitor.tagset[monitor.sel_tags];
    }

    if (rule_focus and client.tags != 0) {
        const monitor_tagset = monitor.tagset[monitor.sel_tags];
        const is_tag_focused = (monitor_tagset & client.tags) == client.tags;
        if (!is_tag_focused) {
            viewSwitch(client.tags, wm);
        }
    }
}

pub fn updateSizeHints(client: *Client, wm: *WindowManager) void {
    var size_hints: xlib.XSizeHints = undefined;
    var msize: c_long = 0;

    if (xlib.XGetWMNormalHints(wm.display.handle, client.window, &size_hints, &msize) == 0) {
        size_hints.flags = xlib.PSize;
    }

    if ((size_hints.flags & xlib.PBaseSize) != 0) {
        client.base_width = size_hints.base_width;
        client.base_height = size_hints.base_height;
    } else if ((size_hints.flags & xlib.PMinSize) != 0) {
        client.base_width = size_hints.min_width;
        client.base_height = size_hints.min_height;
    } else {
        client.base_width = 0;
        client.base_height = 0;
    }

    if ((size_hints.flags & xlib.PResizeInc) != 0) {
        client.increment_width = size_hints.width_inc;
        client.increment_height = size_hints.height_inc;
    } else {
        client.increment_width = 0;
        client.increment_height = 0;
    }

    if ((size_hints.flags & xlib.PMaxSize) != 0) {
        client.max_width = size_hints.max_width;
        client.max_height = size_hints.max_height;
    } else {
        client.max_width = 0;
        client.max_height = 0;
    }

    if ((size_hints.flags & xlib.PMinSize) != 0) {
        client.min_width = size_hints.min_width;
        client.min_height = size_hints.min_height;
    } else if ((size_hints.flags & xlib.PBaseSize) != 0) {
        client.min_width = size_hints.base_width;
        client.min_height = size_hints.base_height;
    } else {
        client.min_width = 0;
        client.min_height = 0;
    }

    if ((size_hints.flags & xlib.PAspect) != 0) {
        client.min_aspect = @as(f32, @floatFromInt(size_hints.min_aspect.y)) / @as(f32, @floatFromInt(size_hints.min_aspect.x));
        client.max_aspect = @as(f32, @floatFromInt(size_hints.max_aspect.x)) / @as(f32, @floatFromInt(size_hints.max_aspect.y));
    } else {
        client.min_aspect = 0.0;
        client.max_aspect = 0.0;
    }

    client.is_fixed = (client.max_width != 0 and client.max_height != 0 and client.max_width == client.min_width and client.max_height == client.min_height);
    client.hints_valid = true;
}

pub fn updateWmHints(client: *Client, wm: *WindowManager) void {
    const wmh = xlib.XGetWMHints(wm.display.handle, client.window);
    if (wmh) |hints| {
        defer _ = xlib.XFree(@ptrCast(hints));

        if (client == (wm.selected_monitor orelse return).sel and (hints.*.flags & xlib.XUrgencyHint) != 0) {
            hints.*.flags = hints.*.flags & ~@as(c_long, xlib.XUrgencyHint);
            _ = xlib.XSetWMHints(wm.display.handle, client.window, hints);
        } else {
            client.is_urgent = (hints.*.flags & xlib.XUrgencyHint) != 0;
        }

        if ((hints.*.flags & xlib.InputHint) != 0) {
            client.never_focus = hints.*.input == 0;
        } else {
            client.never_focus = false;
        }
    }
}

pub fn updateWindowType(client: *Client, wm: *WindowManager) void {
    const state = getAtomProp(client, wm.atoms.net_wm_state, wm);
    const window_type = getAtomProp(client, wm.atoms.net_wm_window_type, wm);

    if (state == wm.atoms.net_wm_state_fullscreen) {
        setFullscreen(client, true, wm);
    }
    if (window_type == wm.atoms.net_wm_window_type_dialog) {
        client.is_floating = true;
    }
}

pub fn updateTitle(client: *Client, wm: *WindowManager) void {
    if (!getTextProp(client.window, wm.atoms.net_wm_name, &client.name, wm)) {
        _ = getTextProp(client.window, xlib.XA_WM_NAME, &client.name, wm);
    }
    if (client.name[0] == 0) {
        @memcpy(client.name[0..6], "broken");
    }
}

pub fn getAtomProp(client: *Client, prop: xlib.Atom, wm: *WindowManager) xlib.Atom {
    var actual_type: xlib.Atom = undefined;
    var actual_format: c_int = undefined;
    var num_items: c_ulong = undefined;
    var bytes_after: c_ulong = undefined;
    var prop_data: [*c]u8 = undefined;

    if (xlib.XGetWindowProperty(wm.display.handle, client.window, prop, 0, @sizeOf(xlib.Atom), xlib.False, xlib.XA_ATOM, &actual_type, &actual_format, &num_items, &bytes_after, &prop_data) == 0 and prop_data != null) {
        const atom: xlib.Atom = @as(*xlib.Atom, @ptrCast(@alignCast(prop_data))).*;
        _ = xlib.XFree(@ptrCast(prop_data));
        return atom;
    }
    return 0;
}

pub fn getTextProp(window: xlib.Window, atom: xlib.Atom, text: *[256]u8, wm: *WindowManager) bool {
    var name: xlib.XTextProperty = .{
        .value = null,
        .encoding = 0,
        .format = 0,
        .nitems = 0,
    };
    text[0] = 0;

    if (xlib.XGetTextProperty(wm.display.handle, window, &name, atom) == 0) {
        return false;
    }
    defer if (name.value != null) {
        _ = xlib.XFree(@ptrCast(name.value));
    };

    if (name.nitems == 0) {
        return false;
    }

    if (name.encoding == xlib.XA_STRING) {
        const len = @min(name.nitems, 255);
        @memcpy(text[0..len], name.value[0..len]);
        text[len] = 0;
    } else {
        var list: [*c][*c]u8 = null;
        var count: c_int = 0;
        if (xlib.XmbTextPropertyToTextList(wm.display.handle, &name, &list, &count) >= xlib.Success) {
            if (list != null) {
                defer xlib.XFreeStringList(list);
                if (count > 0 and list[0] != null) {
                    const str = std.mem.sliceTo(list[0], 0);
                    const copy_len = @min(str.len, 255);
                    @memcpy(text[0..copy_len], str[0..copy_len]);
                    text[copy_len] = 0;
                }
            }
        }
    }
    text[255] = 0;
    return true;
}

pub fn updateClientList(wm: *WindowManager) void {
    var count: usize = 0;
    var current_monitor = wm.monitors;
    while (current_monitor) |monitor| : (current_monitor = monitor.next) {
        var current_client = monitor.clients;
        while (current_client) |client| : (current_client = client.next) {
            count += 1;
        }
    }

    if (count == 0) {
        _ = xlib.XDeleteProperty(wm.display.handle, wm.display.root, wm.atoms.net_client_list);
        return;
    }

    var stack_wins: [256]xlib.Window = undefined;
    if (count <= stack_wins.len) {
        var idx: usize = 0;
        current_monitor = wm.monitors;
        while (current_monitor) |monitor| : (current_monitor = monitor.next) {
            var current_client = monitor.clients;
            while (current_client) |client| : (current_client = client.next) {
                stack_wins[idx] = client.window;
                idx += 1;
            }
        }
        _ = xlib.XChangeProperty(wm.display.handle, wm.display.root, wm.atoms.net_client_list, xlib.XA_WINDOW, 32, xlib.PropModeReplace, @ptrCast(&stack_wins), @intCast(idx));
        return;
    }

    const heap_wins = wm.allocator.alloc(xlib.Window, count) catch return;
    defer wm.allocator.free(heap_wins);
    var idx: usize = 0;
    current_monitor = wm.monitors;
    while (current_monitor) |monitor| : (current_monitor = monitor.next) {
        var current_client = monitor.clients;
        while (current_client) |client| : (current_client = client.next) {
            heap_wins[idx] = client.window;
            idx += 1;
        }
    }
    _ = xlib.XChangeProperty(wm.display.handle, wm.display.root, wm.atoms.net_client_list, xlib.XA_WINDOW, 32, xlib.PropModeReplace, @ptrCast(heap_wins.ptr), @intCast(idx));
}

pub fn sendEvent(client: *Client, protocol: xlib.Atom, wm: *WindowManager) bool {
    var exists = false;
    if (protocol == wm.atoms.wm_delete or protocol == wm.atoms.wm_take_focus) {
        if (!client.protocols_valid) updateProtocols(client, wm);
        exists = if (protocol == wm.atoms.wm_delete) client.supports_delete else client.supports_take_focus;
    } else {
        var protocols: [*c]xlib.Atom = undefined;
        var num_protocols: c_int = 0;
        if (xlib.XGetWMProtocols(wm.display.handle, client.window, &protocols, &num_protocols) != 0) {
            defer _ = xlib.XFree(@ptrCast(protocols));
            var index: usize = 0;
            while (index < @as(usize, @intCast(num_protocols))) : (index += 1) {
                if (protocols[index] == protocol) {
                    exists = true;
                    break;
                }
            }
        }
    }

    if (exists) {
        var event: xlib.XEvent = undefined;
        event.type = xlib.ClientMessage;
        event.xclient.window = client.window;
        event.xclient.message_type = wm.atoms.wm_protocols;
        event.xclient.format = 32;
        event.xclient.data.l[0] = @intCast(protocol);
        event.xclient.data.l[1] = xlib.CurrentTime;
        _ = xlib.XSendEvent(wm.display.handle, client.window, xlib.False, xlib.NoEventMask, &event);
    }
    return exists;
}

pub fn setUrgent(client: *Client, urgent: bool, wm: *WindowManager) void {
    client.is_urgent = urgent;
    const wmh = xlib.XGetWMHints(wm.display.handle, client.window);
    if (wmh) |hints| {
        if (urgent) {
            hints.*.flags = hints.*.flags | xlib.XUrgencyHint;
        } else {
            hints.*.flags = hints.*.flags & ~@as(c_long, xlib.XUrgencyHint);
        }
        _ = xlib.XSetWMHints(wm.display.handle, client.window, hints);
        _ = xlib.XFree(@ptrCast(hints));
    }
}

pub fn hasClientsOnTag(monitor: *monitor_mod.Monitor, tag_mask: u32) bool {
    var client = monitor.clients;
    while (client) |c| {
        if ((c.tags & tag_mask) != 0) {
            return true;
        }
        client = c.next;
    }
    return false;
}

pub const Geometry = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn fromClient(client: *const Client) Geometry {
        return .{ .x = client.x, .y = client.y, .width = client.width, .height = client.height };
    }

    pub fn eql(a: Geometry, b: Geometry) bool {
        return a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
    }
};

/// Pure decision helper for `manage`: returns true when `manage` adjusted a
/// visible window's cached geometry in memory (e.g. via monitor clamping or
/// `positionFloating`) and `arrange` did not subsequently move/resize it,
/// leaving the X11 server window at its original `window_attrs` coordinates.
pub fn needsInitialGeometrySync(
    initial: Geometry,
    pre_arrange: Geometry,
    post_arrange: Geometry,
    is_hidden: bool,
    is_fullscreen: bool,
) bool {
    if (is_hidden or is_fullscreen) return false;
    if (initial.eql(pre_arrange)) return false;
    return pre_arrange.eql(post_arrange);
}

pub const ViewDecision = enum { ignore, switch_new, toggle_back };

/// Pure decision helper for `view`, kept side-effect free so it can be
/// unit-tested without an X server.
pub fn resolveView(current: u32, req: u32, back_and_forth: bool) ViewDecision {
    if (req == 0) return .ignore;
    if (req != current) return .switch_new;
    return if (back_and_forth) .toggle_back else .ignore;
}

/// Returns false for masks that can never describe a real view. That is
/// zero, or any mask with bits past tag_count. The all-tags sentinel ~0U
/// stays accepted because view still handles it below.
pub fn isValidViewMask(tag_mask: u32, tag_count: u32) bool {
    if (tag_mask == 0) return false;
    if (tag_mask == ~@as(u32, 0)) return true;
    if (tag_count == 0 or tag_count >= 32) return tag_count != 0;
    const allowed: u32 = (@as(u32, 1) << @intCast(tag_count)) - 1;
    return (tag_mask & ~allowed) == 0;
}

fn clampTagIndex(value: u32, tag_count: u32) u32 {
    if (value == 0) return 0;
    if (value > 12) return 1;
    if (tag_count >= 1 and tag_count <= 12 and value > tag_count) return tag_count;
    return value;
}

/// Clamps `pertag.curtag/prevtag` into the valid range after `tag_count`
/// shrinks across a config reload. Index 0 (all-tags view) is preserved.
pub fn sanitizePertag(monitor: *Monitor, tag_count: u32) void {
    monitor.pertag.curtag = clampTagIndex(monitor.pertag.curtag, tag_count);
    monitor.pertag.prevtag = clampTagIndex(monitor.pertag.prevtag, tag_count);
}

/// Applies the per-tag settings for `monitor.pertag.curtag`.
fn applyPertag(monitor: *Monitor, wm: *WindowManager) void {
    monitor.nmaster = monitor.pertag.nmasters[monitor.pertag.curtag];
    monitor.mfact = monitor.pertag.mfacts[monitor.pertag.curtag];
    monitor.sel_lt = monitor.pertag.sellts[monitor.pertag.curtag];

    const new_show_bar = monitor.pertag.showbars[monitor.pertag.curtag];
    if (new_show_bar != monitor.show_bar) {
        monitor.show_bar = new_show_bar;
        window_manager.actions.updateBarVisibility(monitor, wm);
    }
    wm.syncGestures();
}

pub fn view(tag_mask: u32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    if (!isValidViewMask(tag_mask, wm.config.tag_count)) return;

    switch (resolveView(monitor.tagset[monitor.sel_tags], tag_mask, wm.config.tag_back_and_forth)) {
        .ignore => return,
        .toggle_back => {
            // Same tag requested with back-and-forth enabled: flip to the
            // previously viewed tagset. The other slot already holds it, so
            // tagset must NOT be overwritten here.
            monitor.sel_tags ^= 1;
            if (!isValidViewMask(monitor.tagset[monitor.sel_tags], wm.config.tag_count)) {
                // The other slot points at tags that no longer exist after a
                // reload shrank tag_count. Flip back and stay put.
                monitor.sel_tags ^= 1;
                return;
            }
            sanitizePertag(monitor, wm.config.tag_count);
            const tmp = monitor.pertag.prevtag;
            monitor.pertag.prevtag = monitor.pertag.curtag;
            monitor.pertag.curtag = tmp;
            sanitizePertag(monitor, wm.config.tag_count);
            applyPertag(monitor, wm);
            focusTopClient(monitor, wm);
            arrange(monitor, wm);
            wm.invalidateBarLeftForMonitor(monitor);
            log.debug("view: toggle-back tag_mask={d}\n", .{monitor.tagset[monitor.sel_tags]});
            return;
        },
        .switch_new => viewSwitch(tag_mask, wm),
    }
}

/// Programmatic view switch, used for window rules. Unlike `view` this
/// never toggles back: when the requested tagset is already visible
/// there is nothing to do, so a rule can not yank the user away from
/// the tag they are looking at.
pub fn viewSwitch(tag_mask: u32, wm: *WindowManager) void {
    const monitor = wm.selected_monitor orelse return;
    if (!isValidViewMask(tag_mask, wm.config.tag_count)) return;
    if (tag_mask == monitor.tagset[monitor.sel_tags]) return;

    monitor.sel_tags ^= 1;
    monitor.tagset[monitor.sel_tags] = tag_mask;
    monitor.pertag.prevtag = monitor.pertag.curtag;

    if (tag_mask == ~@as(u32, 0)) {
        monitor.pertag.curtag = 0;
    } else {
        var i: u32 = 0;
        while (i < wm.config.tag_count) : (i += 1) {
            if ((tag_mask & (@as(u32, 1) << @intCast(i))) != 0) break;
        }
        monitor.pertag.curtag = i + 1;
    }
    sanitizePertag(monitor, wm.config.tag_count);

    applyPertag(monitor, wm);

    focusTopClient(monitor, wm);
    arrange(monitor, wm);
    wm.invalidateBarLeftForMonitor(monitor);
    log.debug("view: tag_mask={d}\n", .{monitor.tagset[monitor.sel_tags]});
}

test "needsInitialGeometrySync syncs when manage clamped/repositioned and arrange skipped resize" {
    const testing = std.testing;
    // Tiled window (e.g. Nemo) whose saved size matches the tiled slot, clamped from y=0 to y=30.
    const initial: Geometry = .{ .x = 0, .y = 0, .width = 1362, .height = 734 };
    const clamped: Geometry = .{ .x = 0, .y = 30, .width = 1362, .height = 734 };
    try testing.expect(needsInitialGeometrySync(initial, clamped, clamped, false, false));

    // Floating window repositioned by positionFloating and unchanged by arrange.
    const float_init: Geometry = .{ .x = 0, .y = 0, .width = 400, .height = 300 };
    const float_pos: Geometry = .{ .x = 481, .y = 232, .width = 400, .height = 300 };
    try testing.expect(needsInitialGeometrySync(float_init, float_pos, float_pos, false, false));
}

test "needsInitialGeometrySync skips when arrange already resized or no sync is needed" {
    const testing = std.testing;
    const initial: Geometry = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    const clamped: Geometry = .{ .x = 0, .y = 30, .width = 800, .height = 600 };
    const tiled: Geometry = .{ .x = 0, .y = 30, .width = 1362, .height = 734 };

    // Arrange resized the client -> already configured on X11.
    try testing.expect(!needsInitialGeometrySync(initial, clamped, tiled, false, false));
    // Window already spawned at clamped coordinates -> X11 already matches.
    try testing.expect(!needsInitialGeometrySync(clamped, clamped, clamped, false, false));
    // Hidden (off-tag) or fullscreen clients are already positioned on X11.
    try testing.expect(!needsInitialGeometrySync(initial, clamped, clamped, true, false));
    try testing.expect(!needsInitialGeometrySync(initial, clamped, clamped, false, true));
}

test "resolveView ignores zero mask" {
    const testing = std.testing;
    try testing.expectEqual(ViewDecision.ignore, resolveView(1, 0, false));
    try testing.expectEqual(ViewDecision.ignore, resolveView(1, 0, true));
}

test "resolveView switches on different mask" {
    const testing = std.testing;
    try testing.expectEqual(ViewDecision.switch_new, resolveView(1, 8, false));
    try testing.expectEqual(ViewDecision.switch_new, resolveView(1, 8, true));
    try testing.expectEqual(ViewDecision.switch_new, resolveView(3, 1, true));
}

test "resolveView same mask depends on back-and-forth flag" {
    const testing = std.testing;
    try testing.expectEqual(ViewDecision.ignore, resolveView(8, 8, false));
    try testing.expectEqual(ViewDecision.toggle_back, resolveView(8, 8, true));
}

test "isValidViewMask rejects zero and out-of-range bits" {
    const testing = std.testing;
    try testing.expect(!isValidViewMask(0, 9));
    try testing.expect(isValidViewMask(1, 9));
    try testing.expect(isValidViewMask(@as(u32, 1) << 8, 9));
    try testing.expect(!isValidViewMask(@as(u32, 1) << 9, 9));
    try testing.expect(isValidViewMask(0b11, 9));
    try testing.expect(!isValidViewMask(0b11 << 8, 9));
    try testing.expect(isValidViewMask(~@as(u32, 0), 9));
    try testing.expect(!isValidViewMask(1, 0));
}

test "sanitizePertag keeps valid and all-view indices" {
    const testing = std.testing;
    var m: Monitor = .{};
    m.pertag.curtag = 3;
    m.pertag.prevtag = 1;
    sanitizePertag(&m, 9);
    try testing.expectEqual(@as(u32, 3), m.pertag.curtag);
    try testing.expectEqual(@as(u32, 1), m.pertag.prevtag);

    m.pertag.curtag = 0;
    m.pertag.prevtag = 0;
    sanitizePertag(&m, 9);
    try testing.expectEqual(@as(u32, 0), m.pertag.curtag);
    try testing.expectEqual(@as(u32, 0), m.pertag.prevtag);
}

test "sanitizePertag clamps after tag_count shrinks" {
    const testing = std.testing;
    var m: Monitor = .{};
    m.pertag.curtag = 9;
    m.pertag.prevtag = 8;
    sanitizePertag(&m, 5);
    try testing.expectEqual(@as(u32, 5), m.pertag.curtag);
    try testing.expectEqual(@as(u32, 5), m.pertag.prevtag);
}

test "sanitizePertag recovers corrupt indices" {
    const testing = std.testing;
    var m: Monitor = .{};
    m.pertag.curtag = 99;
    m.pertag.prevtag = 100;
    sanitizePertag(&m, 9);
    try testing.expectEqual(@as(u32, 1), m.pertag.curtag);
    try testing.expectEqual(@as(u32, 1), m.pertag.prevtag);
}

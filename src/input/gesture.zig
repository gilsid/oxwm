const std = @import("std");
const build_options = @import("build_options");
const font_mod = @import("../x11/font.zig");

pub const enabled = build_options.gestures;

const c = @import("c_libinput");

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;

pub const Kind = enum {
    begin,
    update,
    end,
};

pub const Event = struct {
    kind: Kind,
    fingers: u32,
    dx: f64 = 0,
    dy: f64 = 0,
    cancelled: bool = false,
};

pub const GestureError = error{
    Disabled,
    UdevFailed,
    ContextFailed,
    SeatFailed,
    NoTouchpad,
};

pub const Gestures = if (enabled) LibinputGestures else StubGestures;

pub const UpdateCoalescer = struct {
    pending: ?Event = null,

    pub fn push(self: *UpdateCoalescer, ev: Event) ?Event {
        if (ev.kind == .update) {
            if (self.pending) |*p| {
                if (p.fingers == ev.fingers) {
                    p.dx += ev.dx;
                    p.dy += ev.dy;
                    return null;
                }
                const flushed = p.*;
                self.pending = ev;
                return flushed;
            }
            self.pending = ev;
            return null;
        }
        const flushed = self.pending;
        self.pending = null;
        return flushed;
    }

    pub fn flush(self: *UpdateCoalescer) ?Event {
        const flushed = self.pending;
        self.pending = null;
        return flushed;
    }
};

fn openRestricted(path: [*c]const u8, flags: c_int, user_data: ?*anyopaque) callconv(.c) c_int {
    _ = user_data;
    const cloexec: c_int = @bitCast(std.c.O{ .CLOEXEC = true });
    const fd = open(path, flags | cloexec);
    if (fd < 0) return -@as(c_int, @intCast(@intFromEnum(std.posix.errno(fd))));
    return fd;
}

fn closeRestricted(fd: c_int, user_data: ?*anyopaque) callconv(.c) void {
    _ = user_data;
    _ = close(fd);
}

var interface = if (enabled) c.struct_libinput_interface{
    .open_restricted = openRestricted,
    .close_restricted = closeRestricted,
} else {};

const LibinputGestures = struct {
    li: *c.struct_libinput,
    fd: c_int,
    suspended: bool = false,

    /// Enumerates only gesture-capable touchpad devices via a short-lived udev
    /// scan and attaches them to a path-based libinput context so keyboards,
    /// mice, and other seat0 devices are never opened or polled.
    pub fn init() GestureError!LibinputGestures {
        const udev = c.udev_new() orelse return GestureError.UdevFailed;
        defer _ = c.udev_unref(udev);

        const li = c.libinput_path_create_context(&interface, null) orelse {
            return GestureError.ContextFailed;
        };
        errdefer _ = c.libinput_unref(li);

        c.libinput_log_set_priority(li, c.LIBINPUT_LOG_PRIORITY_ERROR);

        const enumerator = c.udev_enumerate_new(udev) orelse return GestureError.UdevFailed;
        defer _ = c.udev_enumerate_unref(enumerator);

        _ = c.udev_enumerate_add_match_subsystem(enumerator, "input");
        _ = c.udev_enumerate_add_match_property(enumerator, "ID_INPUT_TOUCHPAD", "1");
        _ = c.udev_enumerate_scan_devices(enumerator);

        var added: usize = 0;
        var entry = c.udev_enumerate_get_list_entry(enumerator);
        while (entry != null) : (entry = c.udev_list_entry_get_next(entry)) {
            const syspath = c.udev_list_entry_get_name(entry) orelse continue;
            const dev = c.udev_device_new_from_syspath(udev, syspath) orelse continue;
            defer _ = c.udev_device_unref(dev);

            const devnode = c.udev_device_get_devnode(dev) orelse continue;
            const node_slice = std.mem.span(devnode);
            if (!std.mem.startsWith(u8, node_slice, "/dev/input/event")) continue;

            if (c.libinput_path_add_device(li, devnode)) |ldev| {
                if (c.libinput_device_has_capability(ldev, c.LIBINPUT_DEVICE_CAP_GESTURE) != 0) {
                    added += 1;
                } else {
                    c.libinput_path_remove_device(ldev);
                }
            }
        }

        if (added == 0) {
            return GestureError.NoTouchpad;
        }

        // Drain initial DEVICE_ADDED events queued during path_add_device.
        drainNonGestureEvents(li);
        font_mod.trimHeap();

        return LibinputGestures{
            .li = li,
            .fd = c.libinput_get_fd(li),
            .suspended = false,
        };
    }

    pub fn deinit(self: *LibinputGestures) void {
        _ = c.libinput_unref(self.li);
    }

    pub fn pollFd(self: *const LibinputGestures) c_int {
        return if (self.suspended) -1 else self.fd;
    }

    pub fn setSuspended(self: *LibinputGestures, want_suspended: bool) void {
        if (want_suspended == self.suspended) return;
        if (want_suspended) {
            c.libinput_suspend(self.li);
            drainNonGestureEvents(self.li);
            self.suspended = true;
        } else {
            if (c.libinput_resume(self.li) == 0) {
                drainNonGestureEvents(self.li);
                self.suspended = false;
            }
        }
    }

    fn drainNonGestureEvents(li: *c.struct_libinput) void {
        if (c.libinput_dispatch(li) != 0) return;
        while (c.libinput_get_event(li)) |event| {
            c.libinput_event_destroy(event);
        }
    }

    /// Drains pending libinput events and calls `callback` for every swipe,
    /// coalescing consecutive update events with the same finger count.
    pub fn dispatch(self: *LibinputGestures, context: anytype, comptime callback: fn (@TypeOf(context), Event) void) void {
        if (self.suspended) return;
        if (c.libinput_dispatch(self.li) != 0) return;
        var coalescer: UpdateCoalescer = .{};
        while (c.libinput_get_event(self.li)) |event| {
            defer c.libinput_event_destroy(event);
            const kind: Kind = switch (c.libinput_event_get_type(event)) {
                c.LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN => .begin,
                c.LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE => .update,
                c.LIBINPUT_EVENT_GESTURE_SWIPE_END => .end,
                else => continue,
            };
            const gesture = c.libinput_event_get_gesture_event(event) orelse continue;
            var ev = Event{
                .kind = kind,
                .fingers = @intCast(@max(0, c.libinput_event_gesture_get_finger_count(gesture))),
            };
            switch (kind) {
                .update => {
                    ev.dx = c.libinput_event_gesture_get_dx(gesture);
                    ev.dy = c.libinput_event_gesture_get_dy(gesture);
                },
                .end => ev.cancelled = c.libinput_event_gesture_get_cancelled(gesture) != 0,
                .begin => {},
            }
            if (coalescer.push(ev)) |flushed| {
                callback(context, flushed);
            }
            if (ev.kind != .update) {
                callback(context, ev);
            }
        }
        if (coalescer.flush()) |flushed| {
            callback(context, flushed);
        }
    }
};

const StubGestures = struct {
    fd: c_int = -1,
    suspended: bool = false,

    pub fn init() GestureError!StubGestures {
        return GestureError.Disabled;
    }

    pub fn deinit(self: *StubGestures) void {
        _ = self;
    }

    pub fn pollFd(self: *const StubGestures) c_int {
        _ = self;
        return -1;
    }

    pub fn setSuspended(self: *StubGestures, want_suspended: bool) void {
        self.suspended = want_suspended;
    }

    pub fn dispatch(self: *StubGestures, context: anytype, comptime callback: fn (@TypeOf(context), Event) void) void {
        _ = self;
        _ = callback;
    }
};

test "UpdateCoalescer combines consecutive updates and flushes on boundary" {
    const testing = std.testing;
    var c_state: UpdateCoalescer = .{};

    try testing.expectEqual(@as(?Event, null), c_state.push(.{ .kind = .update, .fingers = 3, .dx = 1.5, .dy = -0.5 }));
    try testing.expectEqual(@as(?Event, null), c_state.push(.{ .kind = .update, .fingers = 3, .dx = 2.5, .dy = 1.0 }));

    const finger_flush = c_state.push(.{ .kind = .update, .fingers = 4, .dx = 0.5, .dy = 0.25 }).?;
    try testing.expectEqual(Kind.update, finger_flush.kind);
    try testing.expectEqual(@as(u32, 3), finger_flush.fingers);
    try testing.expectEqual(@as(f64, 4.0), finger_flush.dx);
    try testing.expectEqual(@as(f64, 0.5), finger_flush.dy);

    const end_flush = c_state.push(.{ .kind = .end, .fingers = 4 }).?;
    try testing.expectEqual(@as(u32, 4), end_flush.fingers);
    try testing.expectEqual(@as(f64, 0.5), end_flush.dx);
    try testing.expectEqual(@as(?Event, null), c_state.flush());

    try testing.expectEqual(@as(?Event, null), c_state.push(.{ .kind = .update, .fingers = 3, .dx = -3.0, .dy = 0.0 }));
    const begin_flush = c_state.push(.{ .kind = .begin, .fingers = 3 }).?;
    try testing.expectEqual(@as(f64, -3.0), begin_flush.dx);
}

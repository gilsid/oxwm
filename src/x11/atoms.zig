const std = @import("std");
const xlib = @import("xlib.zig");

pub const Atoms = struct {
    // ICCCM atoms
    wm_protocols: xlib.Atom,
    wm_delete: xlib.Atom,
    wm_state: xlib.Atom,
    wm_take_focus: xlib.Atom,
    wm_change_state: xlib.Atom,

    // EWHM atoms
    net_supported: xlib.Atom,
    net_wm_name: xlib.Atom,
    net_wm_state: xlib.Atom,
    net_wm_check: xlib.Atom,
    net_wm_state_fullscreen: xlib.Atom,
    net_active_window: xlib.Atom,
    net_wm_window_type: xlib.Atom,
    net_wm_window_type_dialog: xlib.Atom,
    net_client_list: xlib.Atom,

    /// Intern all atoms and set up the EWMH check window on `root`.
    ///
    /// `check_window` is a 1×1 invisible window created solely to satisfy
    /// the _NET_SUPPORTING_WM_CHECK convention. The caller owns it and
    /// should destroy it on shutdown via `XDestroyWindow`.
    pub fn init(display: *xlib.Display, root: xlib.Window) struct {
        atoms: Atoms,
        check_window: xlib.Window,
    } {
        var names = [_][*c]u8{
            @constCast("WM_PROTOCOLS"),
            @constCast("WM_DELETE_WINDOW"),
            @constCast("WM_STATE"),
            @constCast("WM_TAKE_FOCUS"),
            @constCast("WM_CHANGE_STATE"),
            @constCast("_NET_SUPPORTED"),
            @constCast("_NET_WM_NAME"),
            @constCast("_NET_WM_STATE"),
            @constCast("_NET_SUPPORTING_WM_CHECK"),
            @constCast("_NET_WM_STATE_FULLSCREEN"),
            @constCast("_NET_ACTIVE_WINDOW"),
            @constCast("_NET_WM_WINDOW_TYPE"),
            @constCast("_NET_WM_WINDOW_TYPE_DIALOG"),
            @constCast("_NET_CLIENT_LIST"),
            @constCast("UTF8_STRING"),
        };
        var interned: [names.len]xlib.Atom = @splat(0);
        _ = xlib.XInternAtoms(display, &names, @intCast(names.len), xlib.False, &interned);

        const atoms = Atoms{
            .wm_protocols = interned[0],
            .wm_delete = interned[1],
            .wm_state = interned[2],
            .wm_take_focus = interned[3],
            .wm_change_state = interned[4],

            .net_supported = interned[5],
            .net_wm_name = interned[6],
            .net_wm_state = interned[7],
            .net_wm_check = interned[8],
            .net_wm_state_fullscreen = interned[9],
            .net_active_window = interned[10],
            .net_wm_window_type = interned[11],
            .net_wm_window_type_dialog = interned[12],
            .net_client_list = interned[13],
        };

        const utf8_string = interned[14];

        // Create the EWMH check window.
        var check_win = xlib.XCreateSimpleWindow(display, root, 0, 0, 1, 1, 0, 0, 0);

        _ = xlib.XChangeProperty(display, check_win, atoms.net_wm_check, xlib.XA_WINDOW, 32, xlib.PropModeReplace, @ptrCast(&check_win), 1);
        _ = xlib.XChangeProperty(display, check_win, atoms.net_wm_name, utf8_string, 8, xlib.PropModeReplace, "oxwm", 4);
        _ = xlib.XChangeProperty(display, root, atoms.net_wm_check, xlib.XA_WINDOW, 32, xlib.PropModeReplace, @ptrCast(&check_win), 1);

        // Advertise supported EWMH hints on the root window.
        var net_atoms = [_]xlib.Atom{
            atoms.net_supported,
            atoms.net_wm_name,
            atoms.net_wm_state,
            atoms.net_wm_check,
            atoms.net_wm_state_fullscreen,
            atoms.net_active_window,
            atoms.net_wm_window_type,
            atoms.net_wm_window_type_dialog,
            atoms.net_client_list,
        };
        _ = xlib.XChangeProperty(display, root, atoms.net_supported, xlib.XA_ATOM, 32, xlib.PropModeReplace, @ptrCast(&net_atoms), net_atoms.len);

        _ = xlib.XDeleteProperty(display, root, atoms.net_client_list);

        return .{ .atoms = atoms, .check_window = check_win };
    }
};

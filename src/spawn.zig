const std = @import("std");
const c = @import("c_posix");

var sigchld_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn handleSigchld(_: std.posix.SIG) callconv(.c) void {
    sigchld_pending.store(true, .release);
}

/// Installs a lightweight async-signal-safe SIGCHLD handler so the WM only
/// calls `waitpid` when a child has actually exited.
pub fn installSigchldHandler() void {
    const action = std.posix.Sigaction{
        .handler = .{ .handler = handleSigchld },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = std.posix.SA.NOCLDSTOP,
    };
    std.posix.sigaction(.CHLD, &action, null);
}

pub fn consumeSigchld() bool {
    return sigchld_pending.swap(false, .acq_rel);
}

pub fn markSigchld() void {
    sigchld_pending.store(true, .release);
}

pub const max_direct_args = 32;

pub const DirectArgv = struct {
    buf: [1024]u8 = undefined,
    argv: [max_direct_args + 1]?[*:0]u8 = @splat(null),
    argc: usize = 0,
};

fn isShellMeta(b: u8) bool {
    return switch (b) {
        '|', '&', ';', '<', '>', '(', ')', '$', '`', '"', '\'', '\\', '*', '?', '[', ']', '~', '#', '{', '}', '!', '\n', '\r', '\t' => true,
        else => false,
    };
}

fn isShellBuiltin(cmd: []const u8) bool {
    const builtins = [_][]const u8{
        "cd",      "exec",  "eval",   "export",   "unset",  "set",
        "shift",   "exit",  "return", "trap",     "umask",  "wait",
        "read",    "alias", "unalias", "command", "builtin", "type",
        "ulimit",  "hash",  "jobs",   "fg",       "bg",     "kill",
        "test",    "[",     ".",      ":",        "true",   "false",
        "echo",    "printf", "pwd",   "if",       "for",    "while",
        "until",   "case",  "function", "time",   "source", "local",
    };
    for (builtins) |b| {
        if (std.mem.eql(u8, cmd, b)) return true;
    }
    return false;
}

/// Splits a simple whitespace-separated command with no shell metacharacters
/// into a NUL-terminated argv array for direct `posix_spawnp` execution
/// (skipping `/bin/sh -c`). Returns false if the command requires a shell.
pub fn splitSimpleCommand(cmd: []const u8, out: *DirectArgv) bool {
    if (cmd.len == 0 or cmd.len >= out.buf.len) return false;

    for (cmd) |b| {
        if (isShellMeta(b)) return false;
    }

    var argc: usize = 0;
    var buf_pos: usize = 0;
    var i: usize = 0;
    while (i < cmd.len) {
        while (i < cmd.len and cmd[i] == ' ') : (i += 1) {}
        if (i >= cmd.len) break;
        const start = i;
        while (i < cmd.len and cmd[i] != ' ') : (i += 1) {}
        const tok = cmd[start..i];
        if (argc == 0) {
            if (std.mem.indexOfScalar(u8, tok, '=') != null) return false;
            if (isShellBuiltin(tok)) return false;
        }
        if (argc >= max_direct_args) return false;
        if (buf_pos + tok.len + 1 > out.buf.len) return false;

        @memcpy(out.buf[buf_pos..][0..tok.len], tok);
        out.buf[buf_pos + tok.len] = 0;
        out.argv[argc] = @ptrCast(&out.buf[buf_pos]);
        buf_pos += tok.len + 1;
        argc += 1;
    }

    if (argc == 0) return false;
    out.argv[argc] = null;
    out.argc = argc;
    return true;
}

/// Spawns a detached command (new session via `POSIX_SPAWN_SETSID` when
/// supported, default SIGCHLD) using `posix_spawnp` so the parent avoids
/// double-`fork()` page-table copies and blocking `waitpid`.
pub fn spawnDetachedCommand(cmd: []const u8) ?std.posix.pid_t {
    if (cmd.len == 0) return null;

    var direct: DirectArgv = .{};
    if (splitSimpleCommand(cmd, &direct)) {
        return spawnDetachedArgv(direct.argv[0].?, @ptrCast(&direct.argv));
    }

    var cmd_buf: [1024]u8 = undefined;
    if (cmd.len >= cmd_buf.len) return null;
    @memcpy(cmd_buf[0..cmd.len], cmd);
    cmd_buf[cmd.len] = 0;

    var sh_buf = "/bin/sh".*;
    var dash_c_buf = "-c".*;
    var argv = [_]?[*:0]u8{
        @ptrCast(&sh_buf),
        @ptrCast(&dash_c_buf),
        @ptrCast(&cmd_buf),
        null,
    };
    return spawnDetachedArgv(@ptrCast(&sh_buf), @ptrCast(&argv));
}

pub fn spawnDetachedSingle(program: []const u8) ?std.posix.pid_t {
    var prog_buf: [256]u8 = undefined;
    if (program.len == 0 or program.len >= prog_buf.len) return null;
    @memcpy(prog_buf[0..program.len], program);
    prog_buf[program.len] = 0;

    var argv = [_]?[*:0]u8{
        @ptrCast(&prog_buf),
        null,
    };
    return spawnDetachedArgv(@ptrCast(&prog_buf), @ptrCast(&argv));
}

fn spawnDetachedArgv(file: [*:0]const u8, argv: [*c]const [*c]u8) ?std.posix.pid_t {
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return null;
    defer _ = c.posix_spawnattr_destroy(&attr);

    var flags: c_short = c.POSIX_SPAWN_SETSIGDEF;
    if (@hasDecl(c, "POSIX_SPAWN_SETSID")) {
        flags |= c.POSIX_SPAWN_SETSID;
    }
    _ = c.posix_spawnattr_setflags(&attr, flags);

    var sigdef: c.sigset_t = undefined;
    _ = c.sigemptyset(&sigdef);
    _ = c.sigaddset(&sigdef, c.SIGCHLD);
    _ = c.posix_spawnattr_setsigdefault(&attr, &sigdef);

    var pid: c.pid_t = -1;
    const rc = c.posix_spawnp(&pid, file, null, &attr, @constCast(argv), c.environ);
    if (rc != 0 or pid <= 0) return null;
    return pid;
}

pub const PipedChild = struct {
    pid: std.posix.pid_t,
    read_fd: std.posix.fd_t,
};

/// Spawns `cmd` with stdout piped into a non-blocking, close-on-exec fd and
/// stdin/stderr redirected to `/dev/null`, using `posix_spawnp` (no `fork`
/// page-table copy) and direct execution when no shell syntax is present.
pub fn spawnPiped(cmd: []const u8) ?PipedChild {
    if (cmd.len == 0) return null;

    var pipe_fds: [2]c_int = undefined;
    if (@hasDecl(c, "pipe2")) {
        if (c.pipe2(&pipe_fds, c.O_CLOEXEC) != 0) return null;
    } else {
        if (c.pipe(&pipe_fds) != 0) return null;
        _ = c.fcntl(pipe_fds[0], c.F_SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = c.fcntl(pipe_fds[1], c.F_SETFD, @as(c_int, c.FD_CLOEXEC));
    }

    const fl = c.fcntl(pipe_fds[0], c.F_GETFL, @as(c_int, 0));
    if (fl >= 0) {
        _ = c.fcntl(pipe_fds[0], c.F_SETFL, fl | c.O_NONBLOCK);
    }

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) {
        _ = c.close(pipe_fds[0]);
        _ = c.close(pipe_fds[1]);
        return null;
    }
    defer _ = c.posix_spawn_file_actions_destroy(&actions);

    if (pipe_fds[1] != 1) {
        _ = c.posix_spawn_file_actions_adddup2(&actions, pipe_fds[1], 1);
        _ = c.posix_spawn_file_actions_addclose(&actions, pipe_fds[1]);
    }
    if (pipe_fds[0] > 2) {
        _ = c.posix_spawn_file_actions_addclose(&actions, pipe_fds[0]);
    }
    _ = c.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", c.O_RDONLY, 0);
    _ = c.posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", c.O_WRONLY, 0);

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) {
        _ = c.close(pipe_fds[0]);
        _ = c.close(pipe_fds[1]);
        return null;
    }
    defer _ = c.posix_spawnattr_destroy(&attr);

    _ = c.posix_spawnattr_setflags(&attr, c.POSIX_SPAWN_SETSIGDEF);
    var sigdef: c.sigset_t = undefined;
    _ = c.sigemptyset(&sigdef);
    _ = c.sigaddset(&sigdef, c.SIGCHLD);
    _ = c.posix_spawnattr_setsigdefault(&attr, &sigdef);

    var pid: c.pid_t = -1;
    var direct: DirectArgv = .{};
    const rc = if (splitSimpleCommand(cmd, &direct))
        c.posix_spawnp(&pid, direct.argv[0].?, &actions, &attr, @ptrCast(&direct.argv), c.environ)
    else blk: {
        var cmd_buf: [1024]u8 = undefined;
        if (cmd.len >= cmd_buf.len) {
            _ = c.close(pipe_fds[0]);
            _ = c.close(pipe_fds[1]);
            return null;
        }
        @memcpy(cmd_buf[0..cmd.len], cmd);
        cmd_buf[cmd.len] = 0;

        var sh_buf = "/bin/sh".*;
        var dash_c_buf = "-c".*;
        var argv = [_]?[*:0]u8{
            @ptrCast(&sh_buf),
            @ptrCast(&dash_c_buf),
            @ptrCast(&cmd_buf),
            null,
        };
        break :blk c.posix_spawnp(&pid, @ptrCast(&sh_buf), &actions, &attr, @ptrCast(&argv), c.environ);
    };

    _ = c.close(pipe_fds[1]);
    if (rc != 0 or pid <= 0) {
        _ = c.close(pipe_fds[0]);
        return null;
    }

    return .{
        .pid = pid,
        .read_fd = pipe_fds[0],
    };
}

test "splitSimpleCommand accepts plain commands and rejects shell syntax or builtins" {
    const testing = std.testing;
    var out: DirectArgv = .{};

    try testing.expect(splitSimpleCommand("/usr/local/bin/idle.sh status", &out));
    try testing.expectEqual(@as(usize, 2), out.argc);
    try testing.expectEqualStrings("/usr/local/bin/idle.sh", std.mem.span(out.argv[0].?));
    try testing.expectEqualStrings("status", std.mem.span(out.argv[1].?));
    try testing.expectEqual(@as(?[*:0]u8, null), out.argv[2]);

    try testing.expect(splitSimpleCommand("  xset   r  rate 200 35  ", &out));
    try testing.expectEqual(@as(usize, 5), out.argc);
    try testing.expectEqualStrings("xset", std.mem.span(out.argv[0].?));
    try testing.expectEqualStrings("35", std.mem.span(out.argv[4].?));

    try testing.expect(!splitSimpleCommand("pactl get-sink-volume @DEFAULT_SINK@ | head -1", &out));
    try testing.expect(!splitSimpleCommand("xrdb -merge ~/.Xresources", &out));
    try testing.expect(!splitSimpleCommand("FOO=1 bar", &out));
    try testing.expect(!splitSimpleCommand("echo hello", &out));
    try testing.expect(!splitSimpleCommand("notify-send 'hello world'", &out));
    try testing.expect(!splitSimpleCommand("   ", &out));
}

const std = @import("std");
const format_util = @import("format.zig");

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub const Shell = struct {
    format: []const u8,
    command: []const u8,
    interval_secs: u64,
    color: c_ulong,
    pipe_fd: std.posix.fd_t = -1,
    child_pid: std.posix.pid_t = -1,
    read_buf: [256]u8 = undefined,
    read_len: usize = 0,

    pub fn init(format: []const u8, command: []const u8, interval_secs: u64, col: c_ulong) Shell {
        return .{
            .format = format,
            .command = command,
            .interval_secs = interval_secs,
            .color = col,
        };
    }

    pub fn formatOutput(format: []const u8, raw_output: []const u8, out_buffer: []u8) []const u8 {
        var len = raw_output.len;
        while (len > 0 and (raw_output[len - 1] == '\n' or raw_output[len - 1] == '\r')) {
            len -= 1;
        }
        return format_util.substitute(format, raw_output[0..len], out_buffer);
    }

    pub fn startAsync(self: *Shell, extra_close_fds: []const std.posix.fd_t) bool {
        self.reapChild();
        if (self.pipe_fd >= 0 or self.child_pid > 0) return false;

        var cmd_buf: [1024]u8 = undefined;
        if (self.command.len == 0 or self.command.len >= cmd_buf.len) return false;
        @memcpy(cmd_buf[0..self.command.len], self.command);
        cmd_buf[self.command.len] = 0;

        var pipe_fds: [2]std.posix.fd_t = undefined;
        if (std.c.pipe(&pipe_fds) != 0) return false;

        const cloexec: c_int = @intCast(std.posix.FD_CLOEXEC);
        _ = std.c.fcntl(pipe_fds[0], std.c.F.SETFD, cloexec);
        _ = std.c.fcntl(pipe_fds[1], std.c.F.SETFD, cloexec);

        const fl = std.c.fcntl(pipe_fds[0], std.c.F.GETFL, @as(c_int, 0));
        if (fl >= 0) {
            const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            _ = std.c.fcntl(pipe_fds[0], std.c.F.SETFL, fl | nonblock);
        }

        const pid = std.c.fork();
        if (pid < 0) {
            _ = std.c.close(pipe_fds[0]);
            _ = std.c.close(pipe_fds[1]);
            return false;
        }

        if (pid == 0) {
            _ = std.c.close(pipe_fds[0]);
            _ = std.c.dup2(pipe_fds[1], 1);
            if (pipe_fds[1] > 2) _ = std.c.close(pipe_fds[1]);

            const dev_null = std.c.open("/dev/null", std.c.O{ .ACCMODE = .RDWR });
            if (dev_null >= 0) {
                _ = std.c.dup2(dev_null, 0);
                _ = std.c.dup2(dev_null, 2);
                if (dev_null > 2) _ = std.c.close(dev_null);
            }

            for (extra_close_fds) |fd| {
                if (fd >= 3) _ = std.c.close(fd);
            }

            const sigchld_handler = std.posix.Sigaction{
                .handler = .{ .handler = std.posix.SIG.DFL },
                .mask = std.mem.zeroes(std.posix.sigset_t),
                .flags = 0,
            };
            std.posix.sigaction(.CHLD, &sigchld_handler, null);

            const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", @ptrCast(&cmd_buf) };
            _ = execvp("/bin/sh", &argv);
            std.c._exit(127);
        }

        _ = std.c.close(pipe_fds[1]);
        self.pipe_fd = pipe_fds[0];
        self.child_pid = pid;
        self.read_len = 0;
        return true;
    }

    pub fn pollRead(self: *Shell, out_buffer: []u8) ?[]const u8 {
        if (self.pipe_fd < 0) return null;

        var discard: [128]u8 = undefined;
        while (true) {
            const dst: []u8 = if (self.read_len < self.read_buf.len)
                self.read_buf[self.read_len..]
            else
                discard[0..];

            const n = std.c.read(self.pipe_fd, dst.ptr, dst.len);
            if (n > 0) {
                if (self.read_len < self.read_buf.len) {
                    self.read_len += @intCast(n);
                }
                continue;
            }
            if (n == 0) {
                _ = std.c.close(self.pipe_fd);
                self.pipe_fd = -1;
                self.reapChild();
                return formatOutput(self.format, self.read_buf[0..self.read_len], out_buffer);
            }
            const err = std.posix.errno(n);
            if (err == .INTR) continue;
            if (err == .AGAIN) return null;

            _ = std.c.close(self.pipe_fd);
            self.pipe_fd = -1;
            self.reapChild();
            return null;
        }
    }

    pub fn reapChild(self: *Shell) void {
        if (self.child_pid <= 0) return;
        const res = std.c.waitpid(self.child_pid, null, std.c.W.NOHANG);
        if (res == self.child_pid or res < 0) {
            self.child_pid = -1;
        }
    }

    pub fn deinit(self: *Shell, pending_reap: *std.ArrayListUnmanaged(std.posix.pid_t), allocator: std.mem.Allocator) void {
        if (self.pipe_fd >= 0) {
            _ = std.c.close(self.pipe_fd);
            self.pipe_fd = -1;
        }
        if (self.child_pid > 0) {
            self.reapChild();
            if (self.child_pid > 0) {
                _ = std.c.kill(self.child_pid, .TERM);
                self.reapChild();
                if (self.child_pid > 0) {
                    pending_reap.append(allocator, self.child_pid) catch {};
                    self.child_pid = -1;
                }
            }
        }
    }

    pub fn interval(self: *const Shell) u64 {
        return self.interval_secs;
    }

    pub fn getColor(self: *const Shell) c_ulong {
        return self.color;
    }
};

test "Shell.formatOutput trims trailing CR/LF and substitutes format" {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("vol: 42%", Shell.formatOutput("vol: {}%", "42\r\n\n", &buf));
    try testing.expectEqualStrings("hello", Shell.formatOutput("", "hello\n", &buf));
    try testing.expectEqualStrings("prefix: ", Shell.formatOutput("prefix: {}", "\n\r", &buf));
}

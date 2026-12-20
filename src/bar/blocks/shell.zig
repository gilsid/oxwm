const std = @import("std");
const format_util = @import("format.zig");
const spawn_mod = @import("../../spawn.zig");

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

    pub fn startAsync(self: *Shell) bool {
        self.reapChild();
        if (self.pipe_fd >= 0 or self.child_pid > 0) return false;

        const child = spawn_mod.spawnPiped(self.command) orelse return false;
        self.pipe_fd = child.read_fd;
        self.child_pid = child.pid;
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

    pub fn onReaped(self: *Shell, pid: std.posix.pid_t) void {
        if (self.child_pid == pid) {
            self.child_pid = -1;
        }
    }

    pub fn deinit(self: *Shell) void {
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
                    spawn_mod.markSigchld();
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

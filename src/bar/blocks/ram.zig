const std = @import("std");
const c_posix = @import("c_posix");

pub const Ram = struct {
    format: []const u8,
    interval_secs: u64,
    color: c_ulong,
    fd: std.posix.fd_t = -1,

    pub fn init(format: []const u8, interval_secs: u64, color: c_ulong) Ram {
        return .{
            .format = format,
            .interval_secs = interval_secs,
            .color = color,
        };
    }

    pub fn deinit(self: *Ram) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    fn readMeminfo(self: *Ram, buf: []u8) ?[]const u8 {
        if (self.fd < 0) {
            const fd = c_posix.open("/proc/meminfo", c_posix.O_RDONLY | c_posix.O_CLOEXEC);
            if (fd < 0) return null;
            self.fd = fd;
        }

        const n = c_posix.pread(self.fd, buf.ptr, buf.len, 0);
        if (n > 0) return buf[0..@intCast(n)];

        // Retry once after reopening in case /proc fd went stale.
        _ = std.c.close(self.fd);
        self.fd = -1;
        const fd = c_posix.open("/proc/meminfo", c_posix.O_RDONLY | c_posix.O_CLOEXEC);
        if (fd < 0) return null;
        self.fd = fd;
        const n2 = c_posix.pread(self.fd, buf.ptr, buf.len, 0);
        if (n2 > 0) return buf[0..@intCast(n2)];
        return null;
    }

    pub fn content(self: *Ram, io: std.Io, buffer: []u8) []const u8 {
        _ = io;
        var read_buffer: [256]u8 = undefined;
        const file_content = self.readMeminfo(&read_buffer) orelse return buffer[0..0];

        var total: u64 = 0;
        var available: u64 = 0;
        var found: u8 = 0;

        var lines = std.mem.splitScalar(u8, file_content, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "MemTotal:")) {
                total = parseMemValue(line);
                found |= 1;
                if (found == 3) break;
            } else if (std.mem.startsWith(u8, line, "MemAvailable:")) {
                available = parseMemValue(line);
                found |= 2;
                if (found == 3) break;
            }
        }

        if (total == 0) return buffer[0..0];

        const used = total -| available;
        const used_gb = @as(f32, @floatFromInt(used)) / 1024.0 / 1024.0;
        const total_gb = @as(f32, @floatFromInt(total)) / 1024.0 / 1024.0;
        const percent = (@as(f32, @floatFromInt(used)) / @as(f32, @floatFromInt(total))) * 100.0;

        var val_bufs: [3][16]u8 = undefined;
        const used_str = std.fmt.bufPrint(&val_bufs[0], "{d:.1}", .{used_gb}) catch return buffer[0..0];
        const total_str = std.fmt.bufPrint(&val_bufs[1], "{d:.1}", .{total_gb}) catch return buffer[0..0];
        const percent_str = std.fmt.bufPrint(&val_bufs[2], "{d:.1}", .{percent}) catch return buffer[0..0];

        return substitute(self.format, buffer, .{
            .used = used_str,
            .total = total_str,
            .percent = percent_str,
        });
    }

    pub fn interval(self: *Ram) u64 {
        return self.interval_secs;
    }

    pub fn getColor(self: *Ram) c_ulong {
        return self.color;
    }
};

fn parseMemValue(line: []const u8) u64 {
    var iter = std.mem.tokenizeAny(u8, line, ": \tkB");
    _ = iter.next();
    if (iter.next()) |value_str| {
        return std.fmt.parseInt(u64, value_str, 10) catch 0;
    }
    return 0;
}

fn substitute(format: []const u8, buffer: []u8, values: struct {
    used: []const u8,
    total: []const u8,
    percent: []const u8,
}) []const u8 {
    var pos: usize = 0;
    var i: usize = 0;

    while (i < format.len) {
        if (format[i] == '{' and i + 1 < format.len) {
            const rest = format[i..];
            const repl = if (std.mem.startsWith(u8, rest, "{used}")) blk: {
                i += 6;
                break :blk values.used;
            } else if (std.mem.startsWith(u8, rest, "{total}")) blk: {
                i += 7;
                break :blk values.total;
            } else if (std.mem.startsWith(u8, rest, "{percent}")) blk: {
                i += 9;
                break :blk values.percent;
            } else if (std.mem.startsWith(u8, rest, "{}")) blk: {
                i += 2;
                break :blk values.used;
            } else null;

            if (repl) |r| {
                if (pos + r.len > buffer.len) break;
                @memcpy(buffer[pos..][0..r.len], r);
                pos += r.len;
                continue;
            }
        }
        if (pos >= buffer.len) break;
        buffer[pos] = format[i];
        pos += 1;
        i += 1;
    }
    return buffer[0..pos];
}

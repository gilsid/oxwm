const std = @import("std");
const format_util = @import("format.zig");
const c_posix = @import("c_posix");

pub const CpuTemp = struct {
    format: []const u8,
    device: []const u8,
    interval_secs: u64,
    color: c_ulong,
    cached_path: [128]u8,
    cached_path_len: usize,
    detection_attempted: bool,
    fd: std.posix.fd_t = -1,

    pub fn init(
        format: []const u8,
        device: []const u8,
        interval_secs: u64,
        color: c_ulong,
    ) CpuTemp {
        return .{
            .format = format,
            .device = device,
            .interval_secs = interval_secs,
            .color = color,
            .cached_path = undefined,
            .cached_path_len = 0,
            .detection_attempted = false,
        };
    }

    pub fn deinit(self: *CpuTemp) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    fn detectPath(self: *CpuTemp, io: std.Io) void {
        if (self.device.len > 0 and self.device[0] == '/') {
            if (self.device.len < self.cached_path.len) {
                @memcpy(self.cached_path[0..self.device.len], self.device);
                self.cached_path[self.device.len] = 0;
                self.cached_path_len = self.device.len;
            }
            return;
        }

        if (self.device.len > 0) {
            if (self.tryPath(io, "/sys/class/thermal/{s}/temp", self.device)) return;
            if (self.tryPath(io, "/sys/class/hwmon/{s}/temp1_input", self.device)) return;
        }

        if (self.findHwmonCpu(io)) return;

        if (self.tryPath(io, "/sys/class/thermal/{s}/temp", "thermal_zone0")) return;
    }

    fn tryPath(self: *CpuTemp, io: std.Io, comptime fmt: []const u8, device: []const u8) bool {
        const path = std.fmt.bufPrint(self.cached_path[0 .. self.cached_path.len - 1], fmt, .{device}) catch return false;
        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
        file.close(io);
        self.cached_path[path.len] = 0;
        self.cached_path_len = path.len;
        return true;
    }

    fn findHwmonCpu(self: *CpuTemp, io: std.Io) bool {
        var dir = std.Io.Dir.openDirAbsolute(io, "/sys/class/hwmon", .{ .iterate = true }) catch return false;
        defer dir.close(io);

        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;

            var name_path: [128]u8 = undefined;
            const name_path_str = std.fmt.bufPrint(&name_path, "/sys/class/hwmon/{s}/name", .{entry.name}) catch continue;

            const name_file = std.Io.Dir.openFileAbsolute(io, name_path_str, .{}) catch continue;
            defer name_file.close(io);

            var name_buf: [32]u8 = undefined;
            const name_len = name_file.readStreaming(io, &.{&name_buf}) catch continue;
            const name = std.mem.trim(u8, name_buf[0..name_len], " \n\r\t");

            if (std.mem.eql(u8, name, "coretemp") or std.mem.eql(u8, name, "k10temp")) {
                const temp_path = std.fmt.bufPrint(self.cached_path[0 .. self.cached_path.len - 1], "/sys/class/hwmon/{s}/temp1_input", .{entry.name}) catch continue;
                const temp_file = std.Io.Dir.openFileAbsolute(io, temp_path, .{}) catch continue;
                temp_file.close(io);
                self.cached_path[temp_path.len] = 0;
                self.cached_path_len = temp_path.len;
                return true;
            }
        }
        return false;
    }

    fn readTemp(self: *CpuTemp, buf: []u8) ?[]const u8 {
        const path_z: [*:0]const u8 = @ptrCast(&self.cached_path);
        if (self.fd < 0) {
            const fd = c_posix.open(path_z, c_posix.O_RDONLY | c_posix.O_CLOEXEC);
            if (fd < 0) return null;
            self.fd = fd;
        }
        const n = c_posix.pread(self.fd, buf.ptr, buf.len, 0);
        if (n > 0) return buf[0..@intCast(n)];

        _ = std.c.close(self.fd);
        self.fd = -1;
        const fd = c_posix.open(path_z, c_posix.O_RDONLY | c_posix.O_CLOEXEC);
        if (fd < 0) return null;
        self.fd = fd;
        const n2 = c_posix.pread(self.fd, buf.ptr, buf.len, 0);
        if (n2 > 0) return buf[0..@intCast(n2)];
        return null;
    }

    pub fn content(self: *CpuTemp, io: std.Io, buffer: []u8) []const u8 {
        if (!self.detection_attempted) {
            self.detectPath(io);
            self.detection_attempted = true;
        }
        if (self.cached_path_len == 0) return buffer[0..0];

        var temp_buf: [16]u8 = undefined;
        const raw = self.readTemp(&temp_buf) orelse return buffer[0..0];
        const temp_str = std.mem.trim(u8, raw, " \n\r\t");

        const millidegrees = std.fmt.parseInt(i32, temp_str, 10) catch return buffer[0..0];
        const degrees = @divTrunc(millidegrees, 1000);

        var deg_buf: [8]u8 = undefined;
        const deg_str = std.fmt.bufPrint(&deg_buf, "{d}", .{degrees}) catch return buffer[0..0];

        return format_util.substitute(self.format, deg_str, buffer);
    }

    pub fn interval(self: *CpuTemp) u64 {
        return self.interval_secs;
    }

    pub fn getColor(self: *CpuTemp) c_ulong {
        return self.color;
    }
};

const std = @import("std");
const config_mod = @import("../../config/config.zig");

pub const Static = @import("static.zig").Static;
pub const DateTime = @import("datetime.zig").DateTime;
pub const Ram = @import("ram.zig").Ram;
pub const Shell = @import("shell.zig").Shell;
pub const Battery = @import("battery.zig").Battery;
pub const CpuTemp = @import("cpu_temp.zig").CpuTemp;

pub const Block = struct {
    data: Data,
    last_update_ms: i64 = 0,
    next_due_ms: i64 = 0,
    has_updated: bool = false,
    cached_content: [256]u8 = undefined,
    cached_len: usize = 0,
    cached_width: i32 = -1,
    underline: bool,
    click: ?config_mod.ClickAction = null,

    pub const Data = union(enum) {
        static: Static,
        datetime: DateTime,
        ram: Ram,
        shell: Shell,
        battery: Battery,
        cpu_temp: CpuTemp,
    };

    pub fn initStatic(text: []const u8, col: c_ulong, ul: bool) Block {
        var block = Block{
            .data = .{ .static = Static.init(text, col) },
            .underline = ul,
        };
        const copy_len = @min(text.len, block.cached_content.len);
        @memcpy(block.cached_content[0..copy_len], text[0..copy_len]);
        block.cached_len = copy_len;
        return block;
    }

    pub fn initDatetime(format: []const u8, datetime_format: []const u8, interval_secs: u64, col: c_ulong, ul: bool) Block {
        return .{
            .data = .{ .datetime = DateTime.init(format, datetime_format, interval_secs, col) },
            .underline = ul,
        };
    }

    pub fn initRam(format: []const u8, interval_secs: u64, col: c_ulong, ul: bool) Block {
        return .{
            .data = .{ .ram = Ram.init(format, interval_secs, col) },
            .underline = ul,
        };
    }

    pub fn initShell(format: []const u8, command: []const u8, interval_secs: u64, col: c_ulong, ul: bool) Block {
        return .{
            .data = .{ .shell = Shell.init(format, command, interval_secs, col) },
            .underline = ul,
        };
    }

    pub fn initBattery(
        format_charging: []const u8,
        format_discharging: []const u8,
        format_full: []const u8,
        battery_name: []const u8,
        interval_secs: u64,
        col: c_ulong,
        ul: bool,
    ) Block {
        return .{
            .data = .{ .battery = Battery.init(format_charging, format_discharging, format_full, battery_name, interval_secs, col) },
            .underline = ul,
        };
    }

    pub fn initCpuTemp(
        format: []const u8,
        thermal_zone: []const u8,
        interval_secs: u64,
        col: c_ulong,
        ul: bool,
    ) Block {
        return .{
            .data = .{ .cpu_temp = CpuTemp.init(format, thermal_zone, interval_secs, col) },
            .underline = ul,
        };
    }

    pub fn applyNewContent(self: *Block, new_content: []const u8) bool {
        const clamped_len = @min(new_content.len, self.cached_content.len);
        const clamped = new_content[0..clamped_len];
        if (std.mem.eql(u8, self.cached_content[0..self.cached_len], clamped)) {
            return false;
        }
        @memcpy(self.cached_content[0..clamped_len], clamped);
        self.cached_len = clamped_len;
        self.cached_width = -1;
        return true;
    }

    fn computeNextIntervalMs(self: *const Block) i64 {
        return switch (self.data) {
            .datetime => |*d| d.nextIntervalMs(),
            else => blk: {
                const interval_secs = self.interval();
                break :blk @intCast(@min(interval_secs, @as(u64, @intCast(std.math.maxInt(i64) / 1000))) * 1000);
            },
        };
    }

    pub fn update(self: *Block, io: std.Io, now_ms: i64) bool {
        const interval_secs = self.interval();
        if (interval_secs == 0) return false;

        if (self.has_updated and now_ms < self.next_due_ms) {
            return false;
        }

        self.last_update_ms = now_ms;
        self.has_updated = true;

        var new_buf: [256]u8 = undefined;
        const changed = switch (self.data) {
            .static => |*s| self.applyNewContent(s.content(&new_buf)),
            .datetime => |*d| self.applyNewContent(d.content(&new_buf)),
            .ram => |*r| self.applyNewContent(r.content(io, &new_buf)),
            .shell => |*s| blk: {
                _ = s.startAsync();
                break :blk false;
            },
            .battery => |*b| self.applyNewContent(b.content(io, &new_buf)),
            .cpu_temp => |*c| self.applyNewContent(c.content(io, &new_buf)),
        };

        self.next_due_ms = now_ms +| self.computeNextIntervalMs();
        return changed;
    }

    pub fn pollShell(self: *Block) bool {
        return switch (self.data) {
            .shell => |*s| {
                var new_buf: [256]u8 = undefined;
                if (s.pollRead(&new_buf)) |result| {
                    return self.applyNewContent(result);
                }
                return false;
            },
            else => false,
        };
    }

    pub fn shellFd(self: *const Block) ?std.posix.fd_t {
        return switch (self.data) {
            .shell => |s| if (s.pipe_fd >= 0) s.pipe_fd else null,
            else => null,
        };
    }

    pub fn onChildReaped(self: *Block, pid: std.posix.pid_t) void {
        switch (self.data) {
            .shell => |*s| s.onReaped(pid),
            else => {},
        }
    }

    pub fn nextUpdateMs(self: *const Block, now_ms: i64) ?i64 {
        const interval_secs = self.interval();
        if (interval_secs == 0) return null;
        if (!self.has_updated) return now_ms;
        return self.next_due_ms;
    }

    pub fn invalidateWidth(self: *Block) void {
        self.cached_width = -1;
    }

    pub fn deinit(self: *Block) void {
        switch (self.data) {
            .shell => |*s| s.deinit(),
            .ram => |*r| r.deinit(),
            .cpu_temp => |*c| c.deinit(),
            else => {},
        }
    }

    pub fn interval(self: *const Block) u64 {
        return switch (self.data) {
            .static => 0,
            .datetime => |d| d.interval_secs,
            .ram => |r| r.interval_secs,
            .shell => |s| s.interval_secs,
            .battery => |b| b.interval_secs,
            .cpu_temp => |c| c.interval_secs,
        };
    }

    pub fn color(self: *const Block) c_ulong {
        return switch (self.data) {
            .static => |s| s.color,
            .datetime => |d| d.color,
            .ram => |r| r.color,
            .shell => |s| s.color,
            .battery => |b| b.color,
            .cpu_temp => |c| c.color,
        };
    }

    pub fn getContent(self: *const Block) []const u8 {
        return self.cached_content[0..self.cached_len];
    }
};

test "Block.applyNewContent suppresses unchanged updates and invalidates width on change" {
    const testing = std.testing;
    var block = Block.initStatic("12:00", 0xffffff, false);
    block.cached_width = 42;

    try testing.expect(!block.applyNewContent("12:00"));
    try testing.expectEqual(@as(i32, 42), block.cached_width);

    try testing.expect(block.applyNewContent("12:01"));
    try testing.expectEqualStrings("12:01", block.getContent());
    try testing.expectEqual(@as(i32, -1), block.cached_width);
}

test "Block.nextUpdateMs returns null for static and schedules periodic blocks" {
    const testing = std.testing;
    const static_block = Block.initStatic(" | ", 0xffffff, false);
    try testing.expectEqual(@as(?i64, null), static_block.nextUpdateMs(1000));

    var dt_block = Block.initDatetime("{}", "%H:%M:%S", 5, 0xffffff, false);
    try testing.expectEqual(@as(?i64, 1000), dt_block.nextUpdateMs(1000));

    dt_block.has_updated = true;
    dt_block.next_due_ms = 6000;
    try testing.expectEqual(@as(?i64, 6000), dt_block.nextUpdateMs(2500));
}

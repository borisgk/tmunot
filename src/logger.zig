const std = @import("std");

var log_mutex: std.atomic.Mutex = .unlocked;

pub fn logEvent(uuid: []const u8, event_name: []const u8, t_start: f64, t_event: f64) void {
    while (!log_mutex.tryLock()) {
        std.atomic.spinLoopHint();
    }
    defer log_mutex.unlock();

    const elapsed = t_event - t_start;
    std.debug.print("[DEBUG] [{s}] Event '{s}' (elapsed: {d:.1} ms)\n", .{
        uuid,
        event_name,
        elapsed,
    });
}

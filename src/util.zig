const builtin = @import("builtin");

pub const timeval = extern struct {
    tv_sec: c_long,
    tv_usec: if (builtin.os.tag == .macos) i32 else c_long,
};
pub extern "c" fn gettimeofday(tv: *timeval, tz: ?*anyopaque) c_int;

pub const timespec = extern struct {
    tv_sec: c_long,
    tv_nsec: c_long,
};
pub extern "c" fn clock_gettime(clk_id: c_int, tp: *timespec) c_int;
pub const CLOCK_THREAD_CPUTIME_ID: c_int = if (builtin.os.tag == .macos) 16 else 3;

pub fn getWallMillis() f64 {
    var tv: timeval = undefined;
    _ = gettimeofday(&tv, null);
    return @as(f64, @floatFromInt(tv.tv_sec)) * 1000.0 + @as(f64, @floatFromInt(tv.tv_usec)) / 1000.0;
}

pub fn getThreadCpuMillis() f64 {
    var ts: timespec = undefined;
    _ = clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
    return @as(f64, @floatFromInt(ts.tv_sec)) * 1000.0 + @as(f64, @floatFromInt(ts.tv_nsec)) / 1000000.0;
}

pub extern "c" fn mkdir(pathname: [*c]const u8, mode: c_uint) c_int;

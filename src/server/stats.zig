const std = @import("std");
const auth = @import("../auth.zig");
const config_mod = @import("../config.zig");
const db = @import("../db.zig");
const storage = @import("../storage.zig");

extern "c" fn time(t: ?*i64) i64;

const cache_ttl_seconds: i64 = 60;

var cache_mutex: std.Io.Mutex = .init;
var cached_json: ?[]u8 = null;
var cached_at: i64 = 0;

pub const DirUsage = struct {
    bytes: u64 = 0,
    files: u64 = 0,
};

pub const DiskStats = struct {
    total_bytes: u64 = 0,
    free_bytes: u64 = 0,
    used_bytes: u64 = 0,
};

pub const StorageStats = struct {
    originals_bytes: u64 = 0,
    originals_files: u64 = 0,
    cache_bytes: u64 = 0,
    cache_files: u64 = 0,
    db_bytes: u64 = 0,
    db_files: u64 = 0,
    other_bytes: u64 = 0,
    other_files: u64 = 0,
    total_bytes: u64 = 0,
    disk: DiskStats = .{},
};

pub const YearStat = struct {
    year: []const u8,
    photos: u64,
    videos: u64,
    total: u64,
};

pub const UserStat = struct {
    username: []const u8,
    real_name: []const u8,
    photos: u64,
    videos: u64,
    albums: u64,
    originals_bytes: u64,
};

pub const ExtStat = struct {
    ext: []const u8,
    count: u64,
    is_video: bool,
};

pub const CameraStat = struct {
    model: []const u8,
    count: u64,
};

pub const AdminStatsPayload = struct {
    generated_at: i64,
    cached: bool = false,
    total_items: u64,
    total_photos: u64,
    total_videos: u64,
    total_albums: u64,
    total_users: u64,
    storage: StorageStats,
    by_year: []const YearStat,
    by_user: []const UserStat,
    by_extension: []const ExtStat,
    top_cameras: []const CameraStat,
};

pub fn measureDirUsage(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) DirUsage {
    var usage: DirUsage = .{};
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return usage;
    defer dir.close(io);

    var walker = dir.walk(allocator) catch return usage;
    defer walker.deinit();

    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        usage.bytes += st.size;
        usage.files += 1;
    }

    return usage;
}

pub fn measureDiskSpace(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) DiskStats {
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "df", "-kP", dir_path },
    }) catch return .{};
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) return .{};

    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    _ = lines.next() orelse return .{}; // header line
    const data_line = std.mem.trim(u8, lines.next() orelse return .{}, " \t\r");
    if (data_line.len == 0) return .{};

    var tokens = std.ArrayList([]const u8).empty;
    defer tokens.deinit(allocator);
    var it = std.mem.tokenizeAny(u8, data_line, " \t");
    while (it.next()) |tok| {
        tokens.append(allocator, tok) catch return .{};
    }

    // Locate the "<N>%" capacity column; the 3 preceding columns are 1024-blocks, Used, Available.
    for (tokens.items, 0..) |tok, idx| {
        if (tok.len >= 2 and tok[tok.len - 1] == '%' and idx >= 3) {
            const total_k = std.fmt.parseInt(u64, tokens.items[idx - 3], 10) catch continue;
            const used_k = std.fmt.parseInt(u64, tokens.items[idx - 2], 10) catch continue;
            const avail_k = std.fmt.parseInt(u64, tokens.items[idx - 1], 10) catch continue;
            return .{
                .total_bytes = total_k * 1024,
                .used_bytes = used_k * 1024,
                .free_bytes = avail_k * 1024,
            };
        }
    }
    return .{};
}

fn computeStatsJson(io: std.Io, allocator: std.mem.Allocator, auth_ctx: *auth.AuthContext, config: config_mod.Config) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const users = try auth_ctx.getUsers(a);

    var year_map = std.StringHashMap(db.YearCount).init(a);
    var ext_map = std.StringHashMap(u64).init(a);
    var camera_map = std.StringHashMap(u64).init(a);
    var user_stats = std.ArrayList(UserStat).empty;

    var total_photos: u64 = 0;
    var total_videos: u64 = 0;
    var total_albums: u64 = 0;

    for (users) |u| {
        const summary = db.collectUserStats(u.username, a, &year_map, &ext_map, &camera_map) catch db.UserDbSummary{};
        total_photos += summary.photos;
        total_videos += summary.videos;
        total_albums += summary.albums;

        const user_orig_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ config.originals_dir, u.username });
        const user_usage = measureDirUsage(io, a, user_orig_dir);

        try user_stats.append(a, .{
            .username = u.username,
            .real_name = u.real_name,
            .photos = summary.photos,
            .videos = summary.videos,
            .albums = summary.albums,
            .originals_bytes = user_usage.bytes,
        });
    }

    // Sort users by total items desc, then username asc
    std.mem.sort(UserStat, user_stats.items, {}, struct {
        fn lessThan(_: void, lhs: UserStat, rhs: UserStat) bool {
            const lt = lhs.photos + lhs.videos;
            const rt = rhs.photos + rhs.videos;
            if (lt != rt) return lt > rt;
            return std.mem.order(u8, lhs.username, rhs.username) == .lt;
        }
    }.lessThan);

    // Build & sort years (newest -> oldest; "Unknown" last)
    var years_list = std.ArrayList(YearStat).empty;
    var y_it = year_map.iterator();
    while (y_it.next()) |entry| {
        const photos_c = entry.value_ptr.photos;
        const videos_c = entry.value_ptr.videos;
        try years_list.append(a, .{
            .year = entry.key_ptr.*,
            .photos = photos_c,
            .videos = videos_c,
            .total = photos_c + videos_c,
        });
    }
    std.mem.sort(YearStat, years_list.items, {}, struct {
        fn lessThan(_: void, lhs: YearStat, rhs: YearStat) bool {
            const l_unk = std.mem.eql(u8, lhs.year, "Unknown");
            const r_unk = std.mem.eql(u8, rhs.year, "Unknown");
            if (l_unk != r_unk) return !l_unk;
            return std.mem.order(u8, lhs.year, rhs.year) == .gt;
        }
    }.lessThan);

    // Build & sort extensions (count desc)
    var exts_list = std.ArrayList(ExtStat).empty;
    var e_it = ext_map.iterator();
    while (e_it.next()) |entry| {
        try exts_list.append(a, .{
            .ext = entry.key_ptr.*,
            .count = entry.value_ptr.*,
            .is_video = storage.isVideoExtension(entry.key_ptr.*),
        });
    }
    std.mem.sort(ExtStat, exts_list.items, {}, struct {
        fn lessThan(_: void, lhs: ExtStat, rhs: ExtStat) bool {
            if (lhs.count != rhs.count) return lhs.count > rhs.count;
            return std.mem.order(u8, lhs.ext, rhs.ext) == .lt;
        }
    }.lessThan);

    // Build & sort top cameras (count desc, cap at 8)
    var cams_list = std.ArrayList(CameraStat).empty;
    var c_it = camera_map.iterator();
    while (c_it.next()) |entry| {
        try cams_list.append(a, .{
            .model = entry.key_ptr.*,
            .count = entry.value_ptr.*,
        });
    }
    std.mem.sort(CameraStat, cams_list.items, {}, struct {
        fn lessThan(_: void, lhs: CameraStat, rhs: CameraStat) bool {
            if (lhs.count != rhs.count) return lhs.count > rhs.count;
            return std.mem.order(u8, lhs.model, rhs.model) == .lt;
        }
    }.lessThan);
    const top_cams = cams_list.items[0..@min(cams_list.items.len, 8)];

    // Measure filesystem usage
    const orig_usage = measureDirUsage(io, a, config.originals_dir);
    const cache_usage = measureDirUsage(io, a, config.cache_dir);
    const db_usage = measureDirUsage(io, a, config.db_dir);
    const avatars_usage = measureDirUsage(io, a, config.avatars_dir);
    const tmp_usage = measureDirUsage(io, a, config.tmp_dir);
    const other_bytes = avatars_usage.bytes + tmp_usage.bytes;
    const other_files = avatars_usage.files + tmp_usage.files;
    const disk = measureDiskSpace(io, a, config.originals_dir);

    const payload = AdminStatsPayload{
        .generated_at = time(null),
        .cached = false,
        .total_items = total_photos + total_videos,
        .total_photos = total_photos,
        .total_videos = total_videos,
        .total_albums = total_albums,
        .total_users = users.len,
        .storage = .{
            .originals_bytes = orig_usage.bytes,
            .originals_files = orig_usage.files,
            .cache_bytes = cache_usage.bytes,
            .cache_files = cache_usage.files,
            .db_bytes = db_usage.bytes,
            .db_files = db_usage.files,
            .other_bytes = other_bytes,
            .other_files = other_files,
            .total_bytes = orig_usage.bytes + cache_usage.bytes + db_usage.bytes + other_bytes,
            .disk = disk,
        },
        .by_year = years_list.items,
        .by_user = user_stats.items,
        .by_extension = exts_list.items,
        .top_cameras = top_cams,
    };

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try std.json.Stringify.value(payload, .{}, &aw.writer);
    return try aw.toOwnedSlice();
}

pub fn handleGetAdminStats(
    req: *std.http.Server.Request,
    io: std.Io,
    req_alloc: std.mem.Allocator,
    auth_ctx: *auth.AuthContext,
    config: config_mod.Config,
    force_refresh: bool,
) !void {
    const now = time(null);

    if (!force_refresh) {
        cache_mutex.lockUncancelable(io);
        if (cached_json) |json| {
            if ((now - cached_at) < cache_ttl_seconds) {
                const copy = req_alloc.dupe(u8, json) catch null;
                cache_mutex.unlock(io);
                if (copy) |body| {
                    try req.respond(body, .{
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json" },
                            .{ .name = "cache-control", .value = "no-cache" },
                            .{ .name = "x-stats-cache", .value = "hit" },
                        },
                    });
                    return;
                }
            } else {
                cache_mutex.unlock(io);
            }
        } else {
            cache_mutex.unlock(io);
        }
    }

    const fresh_json = try computeStatsJson(io, std.heap.page_allocator, auth_ctx, config);
    const resp_copy = try req_alloc.dupe(u8, fresh_json);

    cache_mutex.lockUncancelable(io);
    if (cached_json) |old| {
        std.heap.page_allocator.free(old);
    }
    cached_json = fresh_json;
    cached_at = time(null);
    cache_mutex.unlock(io);

    try req.respond(resp_copy, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "x-stats-cache", .value = "miss" },
        },
    });
}

test "measureDirUsage and measureDiskSpace and JSON payload" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const tmp_root = "/tmp/tmunot_stats_test_dir";
    const sub_dir = "/tmp/tmunot_stats_test_dir/sub";
    std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    try std.Io.Dir.cwd().createDirPath(io, sub_dir);
    {
        var f1 = try std.Io.Dir.cwd().createFile(io, tmp_root ++ "/a.bin", .{});
        defer f1.close(io);
        var w1 = f1.writer(io, &.{});
        try w1.interface.writeAll("1234567890");
    }
    {
        var f2 = try std.Io.Dir.cwd().createFile(io, sub_dir ++ "/b.bin", .{});
        defer f2.close(io);
        var w2 = f2.writer(io, &.{});
        try w2.interface.writeAll("hello");
    }

    const usage = measureDirUsage(io, alloc, tmp_root);
    try testing.expectEqual(@as(u64, 2), usage.files);
    try testing.expectEqual(@as(u64, 15), usage.bytes);

    const disk = measureDiskSpace(io, alloc, "/tmp");
    try testing.expect(disk.total_bytes > 0);
    try testing.expect(disk.used_bytes <= disk.total_bytes);

    const payload = AdminStatsPayload{
        .generated_at = 1700000000,
        .total_items = 3,
        .total_photos = 2,
        .total_videos = 1,
        .total_albums = 1,
        .total_users = 1,
        .storage = .{
            .originals_bytes = 15,
            .originals_files = 2,
            .total_bytes = 15,
            .disk = disk,
        },
        .by_year = &.{.{ .year = "2026", .photos = 2, .videos = 1, .total = 3 }},
        .by_user = &.{.{ .username = "alice", .real_name = "Alice", .photos = 2, .videos = 1, .albums = 1, .originals_bytes = 15 }},
        .by_extension = &.{.{ .ext = "jpg", .count = 2, .is_video = false }},
        .top_cameras = &.{.{ .model = "Pixel 9a", .count = 2 }},
    };
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try std.json.Stringify.value(payload, .{}, &aw.writer);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"Pixel 9a\"") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"total_items\":3") != null);
}

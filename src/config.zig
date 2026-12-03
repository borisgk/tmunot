const std = @import("std");

pub var resolved_config_path: ?[]const u8 = null;

pub const CliOverrides = struct {
    originals_dir: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    listen_addr: ?[]const u8 = null,
    port: ?u16 = null,
    insecure_cookies: bool = false,
    read_only: bool = false,
};

const RawConfig = struct {
    originals_dir: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    listen_addr: ?[]const u8 = null,
    quality: ?i32 = null,
    gallery_thumbnail_height: ?i32 = null,
    preview_max_size: ?i32 = null,
    thumbnail_max_size: ?i32 = null,
    secure_cookies: ?bool = null,
    read_only: ?bool = null,
    transcode_token: ?[]const u8 = null,
    db_dir: ?[]const u8 = null,
    avatars_dir: ?[]const u8 = null,
    previews_dir: ?[]const u8 = null,
    thumbnails_dir: ?[]const u8 = null,
    hover_previews_dir: ?[]const u8 = null,
    cache_dir: ?[]const u8 = null,
    tmp_dir: ?[]const u8 = null,
    jwt_secret_path: ?[]const u8 = null,
};

pub const Config = struct {
    originals_dir: []const u8,
    data_dir: []const u8,
    listen_addr: []const u8,
    quality: i32,
    gallery_thumbnail_height: i32,
    preview_max_size: i32,
    thumbnail_max_size: i32,
    secure_cookies: bool,
    read_only: bool = false,
    transcode_token: ?[]const u8 = null,
    db_dir: []const u8,
    avatars_dir: []const u8,
    previews_dir: []const u8,
    thumbnails_dir: []const u8,
    hover_previews_dir: []const u8,
    cache_dir: []const u8,
    tmp_dir: []const u8,
    jwt_secret_path: []const u8,

    pub fn deinit(self: Config, allocator: std.mem.Allocator) void {
        allocator.free(self.originals_dir);
        allocator.free(self.data_dir);
        allocator.free(self.listen_addr);
        allocator.free(self.db_dir);
        allocator.free(self.avatars_dir);
        allocator.free(self.previews_dir);
        allocator.free(self.thumbnails_dir);
        allocator.free(self.hover_previews_dir);
        allocator.free(self.cache_dir);
        allocator.free(self.tmp_dir);
        allocator.free(self.jwt_secret_path);
        if (self.transcode_token) |t| allocator.free(t);
    }
};

fn trimTrailingSlashes(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') : (end -= 1) {}
    return path[0..end];
}

fn resolveSubPath(allocator: std.mem.Allocator, override_path: ?[]const u8, data_dir: []const u8, leaf: []const u8) ![]const u8 {
    if (override_path) |p| {
        if (p.len > 0) return allocator.dupe(u8, trimTrailingSlashes(p));
    }
    if (std.mem.eql(u8, data_dir, "/")) {
        return std.fmt.allocPrint(allocator, "/{s}", .{leaf});
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ data_dir, leaf });
}

fn resolveConfig(allocator: std.mem.Allocator, raw: RawConfig, overrides: CliOverrides) !Config {
    const originals_raw = overrides.originals_dir orelse raw.originals_dir orelse return error.MissingOriginalsDir;
    const originals_trimmed = std.mem.trim(u8, originals_raw, " \t\r\n");
    if (originals_trimmed.len == 0) return error.MissingOriginalsDir;

    const data_dir_raw = overrides.data_dir orelse raw.data_dir orelse "/var/lib/tmunot";
    const data_dir_trimmed = trimTrailingSlashes(std.mem.trim(u8, data_dir_raw, " \t\r\n"));
    if (data_dir_trimmed.len == 0) return error.InvalidDataDir;

    const originals_dir = try allocator.dupe(u8, trimTrailingSlashes(originals_trimmed));
    errdefer allocator.free(originals_dir);

    const data_dir = try allocator.dupe(u8, data_dir_trimmed);
    errdefer allocator.free(data_dir);

    const listen_addr = if (overrides.listen_addr) |addr|
        try allocator.dupe(u8, addr)
    else if (overrides.port) |port|
        try std.fmt.allocPrint(allocator, "127.0.0.1:{d}", .{port})
    else
        try allocator.dupe(u8, raw.listen_addr orelse "0.0.0.0:3001");
    errdefer allocator.free(listen_addr);

    const db_dir = try resolveSubPath(allocator, raw.db_dir, data_dir, "db");
    errdefer allocator.free(db_dir);

    const avatars_dir = try resolveSubPath(allocator, raw.avatars_dir, data_dir, "avatars");
    errdefer allocator.free(avatars_dir);

    const previews_dir = try resolveSubPath(allocator, raw.previews_dir, data_dir, "previews");
    errdefer allocator.free(previews_dir);

    const thumbnails_dir = try resolveSubPath(allocator, raw.thumbnails_dir, data_dir, "thumbnails");
    errdefer allocator.free(thumbnails_dir);

    const hover_previews_dir = try resolveSubPath(allocator, raw.hover_previews_dir, data_dir, "hover_previews");
    errdefer allocator.free(hover_previews_dir);

    const cache_dir = try resolveSubPath(allocator, raw.cache_dir, data_dir, "cache");
    errdefer allocator.free(cache_dir);

    const tmp_dir = try resolveSubPath(allocator, raw.tmp_dir, data_dir, "tmp");
    errdefer allocator.free(tmp_dir);

    const jwt_secret_path = try resolveSubPath(allocator, raw.jwt_secret_path, data_dir, "jwt_secret.bin");
    errdefer allocator.free(jwt_secret_path);

    const transcode_token: ?[]const u8 = if (raw.transcode_token) |t| blk: {
        const trimmed = std.mem.trim(u8, t, " \t\r\n");
        break :blk if (trimmed.len > 0) try allocator.dupe(u8, trimmed) else null;
    } else null;
    errdefer if (transcode_token) |t| allocator.free(t);

    const preview_max_size = raw.preview_max_size orelse 1200;
    const thumbnail_max_size = raw.thumbnail_max_size orelse 600;

    return .{
        .originals_dir = originals_dir,
        .data_dir = data_dir,
        .listen_addr = listen_addr,
        .quality = raw.quality orelse 90,
        .gallery_thumbnail_height = raw.gallery_thumbnail_height orelse 165,
        .preview_max_size = preview_max_size,
        .thumbnail_max_size = thumbnail_max_size,
        .secure_cookies = if (overrides.insecure_cookies) false else (raw.secure_cookies orelse true),
        .read_only = if (overrides.read_only) true else (raw.read_only orelse false),
        .transcode_token = transcode_token,
        .db_dir = db_dir,
        .avatars_dir = avatars_dir,
        .previews_dir = previews_dir,
        .thumbnails_dir = thumbnails_dir,
        .hover_previews_dir = hover_previews_dir,
        .cache_dir = cache_dir,
        .tmp_dir = tmp_dir,
        .jwt_secret_path = jwt_secret_path,
    };
}

pub fn defaultConfig(allocator: std.mem.Allocator, overrides: CliOverrides) !Config {
    return resolveConfig(allocator, .{}, overrides);
}

pub fn loadConfig(allocator: std.mem.Allocator, io: std.Io, path: []const u8, overrides: CliOverrides) !Config {
    const cwd = std.Io.Dir.cwd();
    var file = try cwd.openFile(io, path, .{});
    defer file.close(io);

    var buffer: [1024]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    const reader = &file_reader.interface;

    var out_buf: [1024 * 10]u8 = undefined; // 10KB is plenty
    const size = try reader.readSliceShort(&out_buf);

    return parseConfigJson(allocator, out_buf[0..size], overrides);
}

pub fn parseConfigJson(allocator: std.mem.Allocator, json: []const u8, overrides: CliOverrides) !Config {
    const parsed = try std.json.parseFromSlice(RawConfig, allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    return resolveConfig(allocator, parsed.value, overrides);
}

test "parseConfigJson minimal defaults and unknown fields" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const json =
        \\{
        \\    "originals_dir": "/mnt/photos/",
        \\    "data_dir": "./.local/",
        \\    "legacy_unknown_field": "ignored"
        \\}
    ;

    const config = try parseConfigJson(allocator, json, .{});
    defer config.deinit(allocator);

    try testing.expectEqualStrings("/mnt/photos", config.originals_dir);
    try testing.expectEqualStrings("./.local", config.data_dir);
    try testing.expectEqualStrings("0.0.0.0:3001", config.listen_addr);
    try testing.expectEqual(@as(i32, 90), config.quality);
    try testing.expectEqual(@as(i32, 165), config.gallery_thumbnail_height);
    try testing.expectEqual(@as(i32, 1200), config.preview_max_size);
    try testing.expectEqual(@as(i32, 600), config.thumbnail_max_size);
    try testing.expect(config.secure_cookies);
    try testing.expectEqualStrings("./.local/db", config.db_dir);
    try testing.expectEqualStrings("./.local/avatars", config.avatars_dir);
    try testing.expectEqualStrings("./.local/previews", config.previews_dir);
    try testing.expectEqualStrings("./.local/thumbnails", config.thumbnails_dir);
    try testing.expectEqualStrings("./.local/hover_previews", config.hover_previews_dir);
    try testing.expectEqualStrings("./.local/cache", config.cache_dir);
    try testing.expectEqualStrings("./.local/tmp", config.tmp_dir);
    try testing.expectEqualStrings("./.local/jwt_secret.bin", config.jwt_secret_path);
}

test "parseConfigJson CLI overrides and missing originals_dir" {
    const testing = std.testing;
    const allocator = testing.allocator;

    try testing.expectError(error.MissingOriginalsDir, parseConfigJson(allocator, "{}", .{}));

    const config = try parseConfigJson(allocator,
        \\{
        \\    "originals_dir": "/mnt/photos",
        \\    "secure_cookies": true
        \\}
    , .{
        .data_dir = "./.local",
        .port = 4000,
        .insecure_cookies = true,
    });
    defer config.deinit(allocator);

    try testing.expectEqualStrings("/mnt/photos", config.originals_dir);
    try testing.expectEqualStrings("./.local", config.data_dir);
    try testing.expectEqualStrings("127.0.0.1:4000", config.listen_addr);
    try testing.expect(!config.secure_cookies);
    try testing.expectEqualStrings("./.local/db", config.db_dir);
}

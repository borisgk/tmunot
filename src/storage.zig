const std = @import("std");
const config_mod = @import("config.zig");
const util = @import("util.zig");

extern "c" fn rename(old: [*c]const u8, new: [*c]const u8) c_int;
extern "c" fn unlink(pathname: [*c]const u8) c_int;
extern "c" fn rmdir(pathname: [*c]const u8) c_int;

pub const allowed_extensions = [_][]const u8{
    "jpg", "png", "gif", "mp4", "mov", "m4v", "webm", "avi",
};

pub fn isVideoExtension(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, "mp4") or
        std.ascii.eqlIgnoreCase(ext, "mov") or
        std.ascii.eqlIgnoreCase(ext, "m4v") or
        std.ascii.eqlIgnoreCase(ext, "webm") or
        std.ascii.eqlIgnoreCase(ext, "avi");
}

/// Strips optional leading '.', lowercases, maps "jpeg" -> "jpg", and validates against allow-list.
/// Returns a static canonical extension slice, or null if unsupported.
pub fn normalizeExtension(raw: []const u8) ?[]const u8 {
    const trimmed = if (std.mem.startsWith(u8, raw, ".")) raw[1..] else raw;
    if (trimmed.len == 0 or trimmed.len > 8) return null;

    var buf: [8]u8 = undefined;
    for (trimmed, 0..) |c, i| {
        buf[i] = std.ascii.toLower(c);
    }
    const lower = buf[0..trimmed.len];

    if (std.mem.eql(u8, lower, "jpeg") or std.mem.eql(u8, lower, "jpg")) return "jpg";
    if (std.mem.eql(u8, lower, "png")) return "png";
    if (std.mem.eql(u8, lower, "gif")) return "gif";
    if (std.mem.eql(u8, lower, "mp4")) return "mp4";
    if (std.mem.eql(u8, lower, "mov")) return "mov";
    if (std.mem.eql(u8, lower, "m4v")) return "m4v";
    if (std.mem.eql(u8, lower, "webm")) return "webm";
    if (std.mem.eql(u8, lower, "avi")) return "avi";
    return null;
}

/// Generates an RFC 9562 time-ordered UUIDv7 (36-char lowercase hyphenated string).
pub fn generateUuidV7(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);

    const wall_ms_f = util.getWallMillis();
    const ts_ms: u64 = if (wall_ms_f > 0) @intFromFloat(wall_ms_f) else 0;

    // 48-bit big-endian Unix timestamp in milliseconds
    bytes[0] = @intCast((ts_ms >> 40) & 0xff);
    bytes[1] = @intCast((ts_ms >> 32) & 0xff);
    bytes[2] = @intCast((ts_ms >> 24) & 0xff);
    bytes[3] = @intCast((ts_ms >> 16) & 0xff);
    bytes[4] = @intCast((ts_ms >> 8) & 0xff);
    bytes[5] = @intCast(ts_ms & 0xff);

    // Version 7 (0b0111)
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    // Variant 1 (0b10)
    bytes[8] = (bytes[8] & 0x3f) | 0x80;

    return std.fmt.allocPrint(
        allocator,
        "{0x:02}{1x:02}{2x:02}{3x:02}-{4x:02}{5x:02}-{6x:02}{7x:02}-{8x:02}{9x:02}-{10x:02}{11x:02}{12x:02}{13x:02}{14x:02}{15x:02}",
        .{
            bytes[0],  bytes[1],  bytes[2],  bytes[3],
            bytes[4],  bytes[5],  bytes[6],  bytes[7],
            bytes[8],  bytes[9],  bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15],
        },
    );
}

/// Computes lowercase hex SHA-256 of `data`.
pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Computes lowercase hex SHA-256 of a file on disk via streaming reads.
pub fn sha256FileHex(io: std.Io, path: []const u8) ![64]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &.{});
    while (true) {
        const n = try reader.interface.readSliceShort(&buf);
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Sanitizes an original filename stem to safe ASCII `[A-Za-z0-9_-]`, collapsing separators,
/// max 48 bytes, defaulting to `"media"` if empty.
pub fn sanitizeStem(buf: *[48]u8, orig_filename: []const u8) []const u8 {
    const base = std.fs.path.basename(orig_filename);
    const ext = std.fs.path.extension(base);
    const stem = if (ext.len > 0 and ext.len < base.len) base[0 .. base.len - ext.len] else base;

    var out_len: usize = 0;
    var last_was_sep = true; // trims leading separators

    for (stem) |c| {
        if (out_len >= buf.len) break;
        if (std.ascii.isAlphanumeric(c) or c == '-') {
            buf[out_len] = c;
            out_len += 1;
            last_was_sep = false;
        } else if (!last_was_sep) {
            buf[out_len] = '_';
            out_len += 1;
            last_was_sep = true;
        }
    }

    while (out_len > 0 and (buf[out_len - 1] == '_' or buf[out_len - 1] == '-')) {
        out_len -= 1;
    }

    if (out_len == 0) {
        @memcpy(buf[0..5], "media");
        return buf[0..5];
    }
    return buf[0..out_len];
}

/// Extracts compact `YYYYMMDD_HHMMSS` from `"YYYY-MM-DD HH:MM:SS"` (or `"YYYY:MM:DD HH:MM:SS"`),
/// falling back to `year`/`month`/`day` + `000000` when time is unavailable.
pub fn formatCompactTimestamp(buf: *[15]u8, timestamp_iso: ?[]const u8, year: []const u8, month: []const u8, day: []const u8) []const u8 {
    if (timestamp_iso) |ts| {
        if (ts.len >= 19 and
            std.ascii.isDigit(ts[0]) and std.ascii.isDigit(ts[1]) and std.ascii.isDigit(ts[2]) and std.ascii.isDigit(ts[3]) and
            std.ascii.isDigit(ts[5]) and std.ascii.isDigit(ts[6]) and
            std.ascii.isDigit(ts[8]) and std.ascii.isDigit(ts[9]) and
            std.ascii.isDigit(ts[11]) and std.ascii.isDigit(ts[12]) and
            std.ascii.isDigit(ts[14]) and std.ascii.isDigit(ts[15]) and
            std.ascii.isDigit(ts[17]) and std.ascii.isDigit(ts[18]))
        {
            buf[0] = ts[0];
            buf[1] = ts[1];
            buf[2] = ts[2];
            buf[3] = ts[3];
            buf[4] = ts[5];
            buf[5] = ts[6];
            buf[6] = ts[8];
            buf[7] = ts[9];
            buf[8] = '_';
            buf[9] = ts[11];
            buf[10] = ts[12];
            buf[11] = ts[14];
            buf[12] = ts[15];
            buf[13] = ts[17];
            buf[14] = ts[18];
            return buf[0..15];
        }
    }
    const y = if (year.len == 4) year else "0000";
    const m = if (month.len == 2) month else "00";
    const d = if (day.len == 2) day else "00";
    @memcpy(buf[0..4], y);
    @memcpy(buf[4..6], m);
    @memcpy(buf[6..8], d);
    @memcpy(buf[8..15], "_000000");
    return buf[0..15];
}

/// Builds a human-readable relative path under `originals_dir`:
/// `<username>/<YYYY>/<MM>/<YYYYMMDD_HHMMSS>_<sanitized_stem>_<short8>.<ext>`
pub fn buildOriginalRelPath(
    allocator: std.mem.Allocator,
    username: []const u8,
    year: []const u8,
    month: []const u8,
    day: []const u8,
    timestamp_iso: ?[]const u8,
    orig_filename: []const u8,
    uuid: []const u8,
    ext: []const u8,
) ![]u8 {
    var ts_buf: [15]u8 = undefined;
    const ts_str = formatCompactTimestamp(&ts_buf, timestamp_iso, year, month, day);

    var stem_buf: [48]u8 = undefined;
    const stem = sanitizeStem(&stem_buf, orig_filename);

    const short_len = @min(uuid.len, 8);
    const short_id = uuid[0..short_len];

    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}_{s}_{s}.{s}", .{
        username, year, month, ts_str, stem, short_id, ext,
    });
}

/// Resolves the full disk path for an original media file.
/// Uses `storage_path` when present; otherwise falls back to legacy `<username>/<year>/<month>/<uuid>.<ext>`.
pub fn resolveOriginalPath(
    allocator: std.mem.Allocator,
    config: config_mod.Config,
    username: []const u8,
    year: []const u8,
    month: []const u8,
    uuid: []const u8,
    extension: []const u8,
    storage_path: ?[]const u8,
) ![]u8 {
    if (storage_path) |sp| {
        if (sp.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/{s}", .{ config.originals_dir, sp });
        }
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}.{s}", .{
        config.originals_dir, username, year, month, uuid, extension,
    });
}

/// Staging path for large uploads (e.g. videos before probing metadata).
pub fn tmpStagingPath(allocator: std.mem.Allocator, config: config_mod.Config, uuid: []const u8, ext: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ config.tmp_dir, uuid, ext });
}

fn shardPrefix(uuid: []const u8) struct { a: []const u8, b: []const u8 } {
    if (uuid.len >= 4) {
        return .{ .a = uuid[0..2], .b = uuid[2..4] };
    }
    return .{ .a = "00", .b = "00" };
}

pub fn cacheShardDir(allocator: std.mem.Allocator, config: config_mod.Config, uuid: []const u8) ![]u8 {
    const s = shardPrefix(uuid);
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ config.cache_dir, s.a, s.b });
}

pub fn cachePreviewPath(allocator: std.mem.Allocator, config: config_mod.Config, uuid: []const u8) ![]u8 {
    const s = shardPrefix(uuid);
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}_preview.jpg", .{ config.cache_dir, s.a, s.b, uuid });
}

pub fn cacheThumbPath(allocator: std.mem.Allocator, config: config_mod.Config, uuid: []const u8) ![]u8 {
    const s = shardPrefix(uuid);
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}_thumb.jpg", .{ config.cache_dir, s.a, s.b, uuid });
}

pub fn cacheHoverPath(allocator: std.mem.Allocator, config: config_mod.Config, uuid: []const u8) ![]u8 {
    const s = shardPrefix(uuid);
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}_hover.mp4", .{ config.cache_dir, s.a, s.b, uuid });
}

pub fn cacheExifPathFromDir(allocator: std.mem.Allocator, cache_dir: []const u8, uuid: []const u8) ![]u8 {
    const s = shardPrefix(uuid);
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}_exif.json", .{ cache_dir, s.a, s.b, uuid });
}

pub fn cacheExifPath(allocator: std.mem.Allocator, config: config_mod.Config, uuid: []const u8) ![]u8 {
    return cacheExifPathFromDir(allocator, config.cache_dir, uuid);
}

pub fn unlinkQuiet(allocator: std.mem.Allocator, path: []const u8) void {
    const path_c = std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0) catch return;
    defer allocator.free(path_c);
    _ = unlink(path_c.ptr);
}

pub fn legacyPreviewPath(allocator: std.mem.Allocator, config: config_mod.Config, username: []const u8, year: []const u8, month: []const u8, uuid: []const u8, ext: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}.{s}", .{ config.previews_dir, username, year, month, uuid, ext });
}

pub fn legacyThumbPath(allocator: std.mem.Allocator, config: config_mod.Config, username: []const u8, year: []const u8, month: []const u8, uuid: []const u8, ext: []const u8) ![]u8 {
    const file_ext = if (isVideoExtension(ext)) "jpg" else ext;
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}.{s}", .{ config.thumbnails_dir, username, year, month, uuid, file_ext });
}

pub fn legacyHoverPath(allocator: std.mem.Allocator, config: config_mod.Config, username: []const u8, year: []const u8, month: []const u8, uuid: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}.mp4", .{ config.hover_previews_dir, username, year, month, uuid });
}

pub fn ensureDirPath(io: std.Io, dir_path: []const u8) !void {
    if (dir_path.len == 0) return;
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
}

pub fn ensureParentDir(io: std.Io, file_path: []const u8) !void {
    if (std.fs.path.dirname(file_path)) |dir| {
        try ensureDirPath(io, dir);
    }
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn renameAtomic(allocator: std.mem.Allocator, tmp_path: []const u8, final_path: []const u8) !void {
    const tmp_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_path}, 0);
    defer allocator.free(tmp_c);
    const final_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{final_path}, 0);
    defer allocator.free(final_c);

    if (rename(tmp_c.ptr, final_c.ptr) != 0) {
        _ = unlink(tmp_c.ptr);
        return error.RenameFailed;
    }
}

pub fn writeFileAtomic(allocator: std.mem.Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    try ensureParentDir(io, path);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);

    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
        errdefer {
            file.close(io);
            if (std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_path}, 0)) |c| {
                _ = unlink(c.ptr);
                allocator.free(c);
            } else |_| {}
        }
        var writer = file.writer(io, &.{});
        try writer.interface.writeAll(bytes);
        file.close(io);
    }

    try renameAtomic(allocator, tmp_path, path);
}

/// Moves `old_path` to `new_path` safely:
/// 1. No-op if identical paths.
/// 2. Creates destination parent directory.
/// 3. Attempts POSIX `rename()`.
/// 4. If `rename()` fails (e.g. EXDEV cross-filesystem), falls back to atomic streaming copy -> rename -> unlink.
pub fn moveFileSafe(allocator: std.mem.Allocator, io: std.Io, old_path: []const u8, new_path: []const u8) !void {
    if (std.mem.eql(u8, old_path, new_path)) return;
    try ensureParentDir(io, new_path);

    const old_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{old_path}, 0);
    defer allocator.free(old_c);
    const new_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{new_path}, 0);
    defer allocator.free(new_c);

    if (rename(old_c.ptr, new_c.ptr) == 0) {
        return;
    }

    // Fallback for cross-device moves (EXDEV): stream copy to temp sibling, atomic rename, then unlink source.
    var src = try std.Io.Dir.cwd().openFile(io, old_path, .{});
    defer src.close(io);

    const tmp_dest = try std.fmt.allocPrint(allocator, "{s}.tmp", .{new_path});
    defer allocator.free(tmp_dest);

    {
        var dst = try std.Io.Dir.cwd().createFile(io, tmp_dest, .{});
        errdefer {
            dst.close(io);
            if (std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_dest}, 0)) |c| {
                _ = unlink(c.ptr);
                allocator.free(c);
            } else |_| {}
        }
        var reader = src.reader(io, &.{});
        var writer = dst.writer(io, &.{});
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&buf);
            if (n == 0) break;
            try writer.interface.writeAll(buf[0..n]);
        }
        dst.close(io);
    }

    try renameAtomic(allocator, tmp_dest, new_path);
    _ = unlink(old_c.ptr);
}

/// Best-effort removal of vacated `<YYYY>/<MM>` and `<YYYY>` directories after deleting or relocating a file.
/// POSIX `rmdir` only removes empty directories, so non-empty folders are untouched.
pub fn pruneEmptyMonthDir(allocator: std.mem.Allocator, file_path: []const u8) void {
    const month_dir = std.fs.path.dirname(file_path) orelse return;
    if (std.fmt.allocPrintSentinel(allocator, "{s}", .{month_dir}, 0)) |m_c| {
        defer allocator.free(m_c);
        if (rmdir(m_c.ptr) == 0) {
            if (std.fs.path.dirname(month_dir)) |year_dir| {
                if (std.fmt.allocPrintSentinel(allocator, "{s}", .{year_dir}, 0)) |y_c| {
                    defer allocator.free(y_c);
                    _ = rmdir(y_c.ptr);
                } else |_| {}
            }
        }
    } else |_| {}
}

test "normalizeExtension and isVideoExtension" {
    const testing = std.testing;
    try testing.expectEqualStrings("jpg", normalizeExtension(".JPEG").?);
    try testing.expectEqualStrings("jpg", normalizeExtension("JPG").?);
    try testing.expectEqualStrings("png", normalizeExtension(".png").?);
    try testing.expectEqualStrings("mp4", normalizeExtension(".MP4").?);
    try testing.expect(normalizeExtension(".exe") == null);
    try testing.expect(normalizeExtension("") == null);
    try testing.expect(isVideoExtension("mov"));
    try testing.expect(!isVideoExtension("jpg"));
}

test "sanitizeStem and buildOriginalRelPath" {
    const testing = std.testing;
    var buf: [48]u8 = undefined;

    try testing.expectEqualStrings("IMG_4821", sanitizeStem(&buf, "IMG_4821.JPG"));
    try testing.expectEqualStrings("my_summer_trip", sanitizeStem(&buf, "  my summer!! trip...jpg"));
    try testing.expectEqualStrings("media", sanitizeStem(&buf, "中文照片.png"));

    const rel = try buildOriginalRelPath(
        testing.allocator,
        "boris",
        "2025",
        "07",
        "14",
        "2025-07-14 13:22:10",
        "IMG 4821.JPEG",
        "019a4f2c-1111-7222-8333-444444444444",
        "jpg",
    );
    defer testing.allocator.free(rel);
    try testing.expectEqualStrings("boris/2025/07/20250714_132210_IMG_4821_019a4f2c.jpg", rel);
}

test "generateUuidV7 format and version/variant bits" {
    const testing = std.testing;
    const uuid = try generateUuidV7(testing.allocator, testing.io);
    defer testing.allocator.free(uuid);
    try testing.expectEqual(@as(usize, 36), uuid.len);
    try testing.expectEqual(@as(u8, '-'), uuid[8]);
    try testing.expectEqual(@as(u8, '-'), uuid[13]);
    try testing.expectEqual(@as(u8, '7'), uuid[14]);
    try testing.expectEqual(@as(u8, '-'), uuid[18]);
    try testing.expect(uuid[19] == '8' or uuid[19] == '9' or uuid[19] == 'a' or uuid[19] == 'b');
    try testing.expectEqual(@as(u8, '-'), uuid[23]);
}

test "sha256Hex, sharded cache paths, moveFileSafe, and pruneEmptyMonthDir" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const digest = sha256Hex("hello");
    try testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &digest);

    const cfg = try config_mod.parseConfigJson(alloc, "{\"originals_dir\":\"/tmp/tmunot_st_orig\",\"data_dir\":\"/tmp/tmunot_st_data\"}", .{});
    defer cfg.deinit(alloc);

    const p_path = try cachePreviewPath(alloc, cfg, "019a4f2c-1111-7222-8333-444444444444");
    defer alloc.free(p_path);
    try testing.expectEqualStrings("/tmp/tmunot_st_data/cache/01/9a/019a4f2c-1111-7222-8333-444444444444_preview.jpg", p_path);

    const root = "/tmp/tmunot_storage_unit_test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const src_file = root ++ "/2025/07/old.jpg";
    const dst_file = root ++ "/2024/03/new.jpg";
    try writeFileAtomic(alloc, io, src_file, "abc123");
    try testing.expect(fileExists(io, src_file));

    try moveFileSafe(alloc, io, src_file, dst_file);
    try testing.expect(!fileExists(io, src_file));
    try testing.expect(fileExists(io, dst_file));

    const file_hash = try sha256FileHex(io, dst_file);
    const expected_hash = sha256Hex("abc123");
    try testing.expectEqualStrings(&expected_hash, &file_hash);

    pruneEmptyMonthDir(alloc, src_file);
    try testing.expect(!fileExists(io, root ++ "/2025/07"));
    try testing.expect(!fileExists(io, root ++ "/2025"));
}

const std = @import("std");
const auth = @import("../auth.zig");
const config_mod = @import("../config.zig");
const db = @import("../db.zig");
const imaging = @import("../imaging.zig");
const storage = @import("../storage.zig");

pub const MigrateStatus = struct {
    running: bool,
    total: usize,
    completed: usize,
    migrated: usize,
    skipped: usize,
    failed: usize,
};

pub const MigrateOutcome = enum {
    migrated,
    skipped,
};

var g_running = std.atomic.Value(bool).init(false);
var g_total = std.atomic.Value(usize).init(0);
var g_completed = std.atomic.Value(usize).init(0);
var g_migrated = std.atomic.Value(usize).init(0);
var g_skipped = std.atomic.Value(usize).init(0);
var g_failed = std.atomic.Value(usize).init(0);

pub fn getStatus() MigrateStatus {
    return .{
        .running = g_running.load(.acquire),
        .total = g_total.load(.acquire),
        .completed = g_completed.load(.acquire),
        .migrated = g_migrated.load(.acquire),
        .skipped = g_skipped.load(.acquire),
        .failed = g_failed.load(.acquire),
    };
}

fn migrateImageDerivative(
    allocator: std.mem.Allocator,
    io: std.Io,
    leg_path: []const u8,
    cache_path: []const u8,
    ext: []const u8,
    quality: u8,
    dry_run: bool,
) !bool {
    if (!storage.fileExists(io, leg_path)) {
        return false;
    }
    if (storage.fileExists(io, cache_path)) {
        // Cache copy already exists (e.g. regenerated beforehand) — remove superseded legacy copy.
        if (!dry_run) {
            std.Io.Dir.cwd().deleteFile(io, leg_path) catch {};
            storage.pruneEmptyMonthDir(allocator, leg_path);
        }
        return true;
    }
    if (dry_run) return true;

    const is_jpeg = std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg");
    if (is_jpeg) {
        try storage.moveFileSafe(allocator, io, leg_path, cache_path);
        storage.pruneEmptyMonthDir(allocator, leg_path);
        return true;
    }

    // Legacy .png / .gif derivative -> convert once to uniform JPEG in sharded cache, then unlink old file.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, leg_path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(bytes);

    var img = try imaging.decodeForTarget(allocator, bytes, 4096);
    defer img.deinit(allocator);

    const jpg = try imaging.jpeg_enc.encode(allocator, img, quality);
    defer allocator.free(jpg);

    try storage.writeFileAtomic(allocator, io, cache_path, jpg);
    std.Io.Dir.cwd().deleteFile(io, leg_path) catch {};
    storage.pruneEmptyMonthDir(allocator, leg_path);
    return true;
}

/// Idempotently migrates a single photo's original file, DB metadata (`storage_path` + `sha256`),
/// and legacy derivatives into the flat sharded cache.
pub fn migrateSinglePhoto(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod.Config,
    photo: db.PhotoRecord,
    dry_run: bool,
) !MigrateOutcome {
    var did_work = false;
    const quality: u8 = @intCast(std.math.clamp(config.quality, 1, 100));

    const cur_orig_path = try storage.resolveOriginalPath(
        allocator,
        config,
        photo.username,
        photo.year,
        photo.month,
        photo.uuid,
        photo.extension,
        photo.storage_path,
    );
    defer allocator.free(cur_orig_path);

    if (!storage.fileExists(io, cur_orig_path)) {
        return error.OriginalNotFound;
    }

    // 1. Original filename + SHA-256 metadata
    var sha_buf: [64]u8 = undefined;
    var sha_to_save: ?[]const u8 = null;
    if (photo.sha256 == null) {
        if (!dry_run) {
            sha_buf = try storage.sha256FileHex(io, cur_orig_path);
            sha_to_save = &sha_buf;
        }
        did_work = true;
    }

    var new_rel_owned: ?[]u8 = null;
    defer if (new_rel_owned) |r| allocator.free(r);

    if (photo.storage_path == null) {
        const ts_for_name: ?[]const u8 = photo.shooting_date orelse photo.upload_date;
        const rel = try storage.buildOriginalRelPath(
            allocator,
            photo.username,
            photo.year,
            photo.month,
            photo.day,
            ts_for_name,
            photo.filename,
            photo.uuid,
            photo.extension,
        );
        new_rel_owned = rel;
        const target_orig_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ config.originals_dir, rel });
        defer allocator.free(target_orig_path);

        if (dry_run) {
            std.debug.print("[MIGRATE DRY-RUN] {s} -> {s}\n", .{ cur_orig_path, target_orig_path });
        } else {
            try storage.moveFileSafe(allocator, io, cur_orig_path, target_orig_path);
            storage.pruneEmptyMonthDir(allocator, cur_orig_path);
        }
        did_work = true;
    }

    if (!dry_run and (new_rel_owned != null or sha_to_save != null)) {
        try db.updatePhotoStorageMeta(photo.username, photo.uuid, new_rel_owned, sha_to_save);
    }

    // 2. Derivatives -> flat sharded cache (<data_dir>/cache/<ab>/<cd>/)
    const is_video = storage.isVideoExtension(photo.extension);

    // Thumbnail (all media)
    {
        const cache_thumb = try storage.cacheThumbPath(allocator, config, photo.uuid);
        defer allocator.free(cache_thumb);
        const leg_thumb = try storage.legacyThumbPath(allocator, config, photo.username, photo.year, photo.month, photo.uuid, photo.extension);
        defer allocator.free(leg_thumb);

        const thumb_ext = if (is_video) "jpg" else photo.extension;
        if (try migrateImageDerivative(allocator, io, leg_thumb, cache_thumb, thumb_ext, quality, dry_run)) {
            did_work = true;
        }
    }

    if (is_video) {
        const cache_hover = try storage.cacheHoverPath(allocator, config, photo.uuid);
        defer allocator.free(cache_hover);
        const leg_hover = try storage.legacyHoverPath(allocator, config, photo.username, photo.year, photo.month, photo.uuid);
        defer allocator.free(leg_hover);

        if (!storage.fileExists(io, cache_hover) and storage.fileExists(io, leg_hover)) {
            if (!dry_run) {
                try storage.moveFileSafe(allocator, io, leg_hover, cache_hover);
                storage.pruneEmptyMonthDir(allocator, leg_hover);
            }
            did_work = true;
        }
    } else {
        const cache_prev = try storage.cachePreviewPath(allocator, config, photo.uuid);
        defer allocator.free(cache_prev);
        const leg_prev = try storage.legacyPreviewPath(allocator, config, photo.username, photo.year, photo.month, photo.uuid, photo.extension);
        defer allocator.free(leg_prev);

        if (try migrateImageDerivative(allocator, io, leg_prev, cache_prev, photo.extension, quality, dry_run)) {
            did_work = true;
        }
    }

    return if (did_work) .migrated else .skipped;
}

/// Runs storage migration synchronously across all users (used by `--migrate-storage [--dry-run]` CLI).
pub fn runMigrateAllSync(io: std.Io, auth_ctx: *auth.AuthContext, config: config_mod.Config, dry_run: bool) MigrateStatus {
    g_running.store(true, .release);
    defer g_running.store(false, .release);

    g_total.store(0, .release);
    g_completed.store(0, .release);
    g_migrated.store(0, .release);
    g_skipped.store(0, .release);
    g_failed.store(0, .release);

    const allocator = std.heap.page_allocator;
    std.debug.print("[MIGRATE] Starting storage layout migration (dry_run={})...\n", .{dry_run});

    const users = auth_ctx.getUsers(allocator) catch |err| {
        std.debug.print("[MIGRATE] Failed to list users: {}\n", .{err});
        return getStatus();
    };
    defer {
        for (users) |u| {
            allocator.free(u.username);
            allocator.free(u.real_name);
            if (u.avatar_ext) |ae| allocator.free(ae);
        }
        allocator.free(users);
    }

    var all_photos = std.ArrayList(db.PhotoRecord).empty;
    defer {
        for (all_photos.items) |*p| p.deinit(allocator);
        all_photos.deinit(allocator);
    }

    for (users) |user| {
        const photos = db.getUserPhotos(user.username, allocator) catch |err| {
            std.debug.print("[MIGRATE] Failed to get photos for {s}: {}\n", .{ user.username, err });
            continue;
        };
        defer allocator.free(photos);
        for (photos) |p| {
            all_photos.append(allocator, p) catch {
                var tmp = p;
                tmp.deinit(allocator);
            };
        }
    }

    g_total.store(all_photos.items.len, .release);
    std.debug.print("[MIGRATE] Scanning {d} item(s)...\n", .{all_photos.items.len});

    for (all_photos.items) |photo| {
        const res = migrateSinglePhoto(allocator, io, config, photo, dry_run);
        if (res) |outcome| {
            switch (outcome) {
                .migrated => _ = g_migrated.fetchAdd(1, .acq_rel),
                .skipped => _ = g_skipped.fetchAdd(1, .acq_rel),
            }
        } else |err| {
            std.debug.print("[MIGRATE] Failed {s}/{s}.{s}: {}\n", .{ photo.username, photo.uuid, photo.extension, err });
            _ = g_failed.fetchAdd(1, .acq_rel);
        }
        _ = g_completed.fetchAdd(1, .acq_rel);
    }

    if (!dry_run) {
        _ = db.flushAllIfDirty();
    }

    const st = getStatus();
    std.debug.print("[MIGRATE] Finished: total={d}, migrated={d}, skipped={d}, failed={d}\n", .{
        st.total, st.migrated, st.skipped, st.failed,
    });
    return st;
}

/// Starts storage migration in a background thread for the Admin API.
pub fn startMigrateAll(io: std.Io, auth_ctx: *auth.AuthContext, config: config_mod.Config) !bool {
    if (g_running.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        return false;
    }

    const thread = std.Thread.spawn(.{}, struct {
        fn run(t_io: std.Io, t_auth: *auth.AuthContext, t_cfg: config_mod.Config) void {
            _ = runMigrateAllSync(t_io, t_auth, t_cfg, false);
        }
    }.run, .{ io, auth_ctx, config }) catch |err| {
        g_running.store(false, .release);
        return err;
    };
    thread.detach();
    return true;
}

test "migrateSinglePhoto upgrades legacy JPEG and PNG into human-readable originals and sharded JPEG cache idempotently" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const base = "/tmp/tmunot-migrate-storage-test";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const cfg = config_mod.Config{
        .originals_dir = base ++ "/orig",
        .data_dir = base ++ "/data",
        .db_dir = base ++ "/data/db",
        .avatars_dir = base ++ "/data/avatars",
        .previews_dir = base ++ "/data/previews",
        .thumbnails_dir = base ++ "/data/thumbnails",
        .hover_previews_dir = base ++ "/data/hover_previews",
        .cache_dir = base ++ "/data/cache",
        .tmp_dir = base ++ "/data/tmp",
        .jwt_secret_path = base ++ "/data/jwt",
        .listen_addr = "127.0.0.1:0",
        .secure_cookies = false,
        .quality = 90,
        .gallery_thumbnail_height = 165,
        .preview_max_size = 160,
        .thumbnail_max_size = 80,
    };

    try storage.ensureDirPath(io, cfg.db_dir);
    try db.init(alloc, io, cfg.db_dir);
    defer db.deinit();

    var img = try imaging.RgbImage.init(alloc, 32, 24);
    defer img.deinit(alloc);
    @memset(img.pixels, 180);

    const jpg_bytes = try imaging.jpeg_enc.encode(alloc, img, 90);
    defer alloc.free(jpg_bytes);
    const png_bytes = try imaging.png.encode(alloc, img);
    defer alloc.free(png_bytes);

    // 1. Legacy JPEG photo + derivatives
    const u_jpg = "a1b2c3d4-0000-4000-8000-000000000001";
    try storage.writeFileAtomic(alloc, io, base ++ "/orig/alice/2025/07/" ++ u_jpg ++ ".jpg", jpg_bytes);
    try storage.writeFileAtomic(alloc, io, base ++ "/data/previews/alice/2025/07/" ++ u_jpg ++ ".jpg", jpg_bytes);
    try storage.writeFileAtomic(alloc, io, base ++ "/data/thumbnails/alice/2025/07/" ++ u_jpg ++ ".jpg", jpg_bytes);
    try db.insertPhoto(.{
        .uuid = u_jpg,
        .username = "alice",
        .filename = "IMG 0001.JPG",
        .extension = "jpg",
        .year = "2025",
        .month = "07",
        .day = "14",
        .shooting_date = "2025-07-14 10:20:30",
        .upload_date = "2025-07-15 00:00:00",
        .width = 32,
        .height = 24,
    });

    // 2. Legacy PNG screenshot + PNG derivatives
    const u_png = "e5f6a7b8-0000-4000-8000-000000000002";
    try storage.writeFileAtomic(alloc, io, base ++ "/orig/alice/2025/08/" ++ u_png ++ ".png", png_bytes);
    try storage.writeFileAtomic(alloc, io, base ++ "/data/previews/alice/2025/08/" ++ u_png ++ ".png", png_bytes);
    try storage.writeFileAtomic(alloc, io, base ++ "/data/thumbnails/alice/2025/08/" ++ u_png ++ ".png", png_bytes);
    try db.insertPhoto(.{
        .uuid = u_png,
        .username = "alice",
        .filename = "Screen Shot.png",
        .extension = "png",
        .year = "2025",
        .month = "08",
        .day = "01",
        .shooting_date = "2025-08-01 09:00:00",
        .upload_date = "2025-08-01 09:00:00",
        .width = 32,
        .height = 24,
    });

    // First run migrates both
    {
        const photos = try db.getUserPhotos("alice", alloc);
        defer {
            for (photos) |*p| p.deinit(alloc);
            alloc.free(photos);
        }
        for (photos) |p| {
            const out = try migrateSinglePhoto(alloc, io, cfg, p, false);
            try testing.expectEqual(MigrateOutcome.migrated, out);
        }
    }

    // Verify human-readable originals + sharded JPEG cache exist & old files moved/removed
    try testing.expect(storage.fileExists(io, base ++ "/orig/alice/2025/07/20250714_102030_IMG_0001_a1b2c3d4.jpg"));
    try testing.expect(!storage.fileExists(io, base ++ "/orig/alice/2025/07/" ++ u_jpg ++ ".jpg"));
    try testing.expect(storage.fileExists(io, base ++ "/data/cache/a1/b2/" ++ u_jpg ++ "_preview.jpg"));
    try testing.expect(storage.fileExists(io, base ++ "/data/cache/a1/b2/" ++ u_jpg ++ "_thumb.jpg"));

    try testing.expect(storage.fileExists(io, base ++ "/orig/alice/2025/08/20250801_090000_Screen_Shot_e5f6a7b8.png"));
    try testing.expect(storage.fileExists(io, base ++ "/data/cache/e5/f6/" ++ u_png ++ "_preview.jpg"));
    try testing.expect(storage.fileExists(io, base ++ "/data/cache/e5/f6/" ++ u_png ++ "_thumb.jpg"));
    try testing.expect(!storage.fileExists(io, base ++ "/data/previews/alice/2025/08/" ++ u_png ++ ".png"));

    // Second run must be 100% idempotent (skipped)
    {
        const photos = try db.getUserPhotos("alice", alloc);
        defer {
            for (photos) |*p| p.deinit(alloc);
            alloc.free(photos);
        }
        for (photos) |p| {
            try testing.expect(p.storage_path != null);
            try testing.expect(p.sha256 != null);
            const out = try migrateSinglePhoto(alloc, io, cfg, p, false);
            try testing.expectEqual(MigrateOutcome.skipped, out);
        }
    }
}

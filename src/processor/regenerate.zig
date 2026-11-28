const std = @import("std");
const auth = @import("../auth.zig");
const config_mod = @import("../config.zig");
const db = @import("../db.zig");
const exif = @import("../exif.zig");
const imaging = @import("../imaging.zig");
const video_meta = @import("../video_meta.zig");
const util = @import("../util.zig");
const media = @import("media.zig");

extern "c" fn rename(old: [*c]const u8, new: [*c]const u8) c_int;
extern "c" fn unlink(pathname: [*c]const u8) c_int;

pub const RegenOutcome = enum {
    regenerated,
    skipped,
};

pub const RegenStatus = struct {
    running: bool,
    total: usize,
    completed: usize,
    skipped: usize,
    failed: usize,
};

var g_running = std.atomic.Value(bool).init(false);
var g_total = std.atomic.Value(usize).init(0);
var g_completed = std.atomic.Value(usize).init(0);
var g_skipped = std.atomic.Value(usize).init(0);
var g_failed = std.atomic.Value(usize).init(0);

pub fn getStatus() RegenStatus {
    return .{
        .running = g_running.load(.acquire),
        .total = g_total.load(.acquire),
        .completed = g_completed.load(.acquire),
        .skipped = g_skipped.load(.acquire),
        .failed = g_failed.load(.acquire),
    };
}

pub fn isVideoExtension(ext: []const u8) bool {
    return std.mem.eql(u8, ext, "mp4") or
        std.mem.eql(u8, ext, "mov") or
        std.mem.eql(u8, ext, "m4v") or
        std.mem.eql(u8, ext, "webm") or
        std.mem.eql(u8, ext, "avi");
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn renameAtomic(allocator: std.mem.Allocator, tmp_path: []const u8, final_path: []const u8) !void {
    const tmp_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_path}, 0);
    defer allocator.free(tmp_c);
    const final_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{final_path}, 0);
    defer allocator.free(final_c);

    if (rename(tmp_c.ptr, final_c.ptr) != 0) {
        _ = unlink(tmp_c.ptr);
        return error.RenameFailed;
    }
}

fn writeFileAtomic(allocator: std.mem.Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);

    imaging.writeFileAll(io, tmp_path, bytes) catch |err| {
        const tmp_c = std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_path}, 0) catch null;
        if (tmp_c) |c| {
            _ = unlink(c.ptr);
            allocator.free(c);
        }
        return err;
    };

    try renameAtomic(allocator, tmp_path, path);
}

/// Regenerates preview + thumbnail (for images) or hover preview + JPEG thumbnail (for videos)
/// from the original file using the current `config` settings.
pub fn regenerateSingle(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod.Config,
    username: []const u8,
    year: []const u8,
    month: []const u8,
    uuid: []const u8,
    extension: []const u8,
    only_missing: bool,
) !RegenOutcome {
    const orig_path = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}.{s}", .{
        config.originals_dir, username, year, month, uuid, extension,
    });
    defer allocator.free(orig_path);

    if (isVideoExtension(extension)) {
        return regenerateVideo(allocator, io, config, orig_path, username, year, month, uuid, only_missing);
    } else {
        return regenerateImage(allocator, io, config, orig_path, username, year, month, uuid, extension, only_missing);
    }
}

fn regenerateImage(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod.Config,
    orig_path: []const u8,
    username: []const u8,
    year: []const u8,
    month: []const u8,
    uuid: []const u8,
    extension: []const u8,
    only_missing: bool,
) !RegenOutcome {
    const preview_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}", .{ config.previews_dir, username, year, month });
    defer allocator.free(preview_dir);
    const preview_path = try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ preview_dir, uuid, extension });
    defer allocator.free(preview_path);

    const thumb_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}", .{ config.thumbnails_dir, username, year, month });
    defer allocator.free(thumb_dir);
    const thumb_path = try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ thumb_dir, uuid, extension });
    defer allocator.free(thumb_path);

    if (only_missing and fileExists(io, preview_path) and fileExists(io, thumb_path)) {
        return .skipped;
    }

    const file_buf = blk: {
        var orig_file = try std.Io.Dir.cwd().openFile(io, orig_path, .{});
        defer orig_file.close(io);
        const file_size = (try orig_file.stat(io)).size;
        const buf = try allocator.alloc(u8, @intCast(file_size));
        errdefer allocator.free(buf);
        var reader = orig_file.reader(io, &.{});
        try reader.interface.readSliceAll(buf);
        break :blk buf;
    };
    defer allocator.free(file_buf);

    const metadata = try exif.extractExifFromBuffer(allocator, file_buf);
    defer if (metadata.shooting_date) |sd| allocator.free(sd);

    const preview_max: u32 = @intCast(@max(1, config.preview_max_size));
    const thumb_max: u32 = @intCast(@max(1, config.thumbnail_max_size));
    const quality: u8 = @intCast(std.math.clamp(config.quality, 1, 100));

    var current_img = try imaging.decodeForTarget(allocator, file_buf, preview_max);
    defer current_img.deinit(allocator);

    if (try imaging.resizeToFit(allocator, current_img, preview_max, .catmull_rom)) |resized| {
        current_img.deinit(allocator);
        current_img = resized;
    }

    if (try imaging.applyOrientation(allocator, current_img, metadata.orientation)) |oriented| {
        current_img.deinit(allocator);
        current_img = oriented;
    }

    try media.makeDirPathSync(allocator, preview_dir);
    {
        const encoded = try imaging.encodeByExtension(allocator, current_img, extension, quality);
        defer allocator.free(encoded);
        try writeFileAtomic(allocator, io, preview_path, encoded);
    }

    if (try imaging.resizeToFit(allocator, current_img, thumb_max, .catmull_rom)) |thumb| {
        current_img.deinit(allocator);
        current_img = thumb;
    }

    try media.makeDirPathSync(allocator, thumb_dir);
    {
        const encoded = try imaging.encodeByExtension(allocator, current_img, extension, quality);
        defer allocator.free(encoded);
        try writeFileAtomic(allocator, io, thumb_path, encoded);
    }

    return .regenerated;
}

fn regenerateVideo(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod.Config,
    orig_path: []const u8,
    username: []const u8,
    year: []const u8,
    month: []const u8,
    uuid: []const u8,
    only_missing: bool,
) !RegenOutcome {
    if (!video_meta.isFfmpegAvailable()) {
        return .skipped;
    }

    const hover_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}", .{ config.hover_previews_dir, username, year, month });
    defer allocator.free(hover_dir);
    const hover_path = try std.fmt.allocPrint(allocator, "{s}/{s}.mp4", .{ hover_dir, uuid });
    defer allocator.free(hover_path);

    const thumb_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}", .{ config.thumbnails_dir, username, year, month });
    defer allocator.free(thumb_dir);
    const thumb_path = try std.fmt.allocPrint(allocator, "{s}/{s}.jpg", .{ thumb_dir, uuid });
    defer allocator.free(thumb_path);

    if (only_missing and fileExists(io, hover_path) and fileExists(io, thumb_path)) {
        return .skipped;
    }

    if (!fileExists(io, orig_path)) return error.FileNotFound;

    var probed = try video_meta.probeVideo(allocator, io, orig_path, uuid);
    defer probed.deinit(allocator);
    const rot = probed.rotation;

    try media.makeDirPathSync(allocator, hover_dir);
    try media.makeDirPathSync(allocator, thumb_dir);

    const tmp_hover = try std.fmt.allocPrint(allocator, "{s}/{s}.tmp.mp4", .{ hover_dir, uuid });
    defer allocator.free(tmp_hover);
    const tmp_thumb = try std.fmt.allocPrint(allocator, "{s}/{s}.tmp.jpg", .{ thumb_dir, uuid });
    defer allocator.free(tmp_thumb);

    const is_portrait = rot == 90 or rot == -90 or rot == 270 or rot == -270;
    const hover_vf: []const u8 = if (is_portrait) "scale=-2:'min(640,ih)'" else "scale='min(640,iw)':-2";
    const thumb_vf = try std.fmt.allocPrint(
        allocator,
        "scale='min({d},iw)':'min({d},ih)':force_original_aspect_ratio=decrease",
        .{ config.thumbnail_max_size, config.thumbnail_max_size },
    );
    defer allocator.free(thumb_vf);

    const qscale_str: []const u8 = if (config.quality >= 90) "2" else if (config.quality >= 80) "3" else if (config.quality >= 70) "5" else "7";

    var ok = runFfmpeg(allocator, io, &[_][]const u8{
        "ffmpeg", "-y", "-i", orig_path,
        "-t", "3", "-an",
        "-c:v", "libsvtav1", "-pix_fmt", "yuv420p10le", "-preset", "12", "-crf", "35",
        "-vf", hover_vf, "-movflags", "+faststart", tmp_hover,
        "-vframes", "1", "-an",
        "-vf", thumb_vf, "-q:v", qscale_str, tmp_thumb,
    });

    if (!ok) {
        ok = runFfmpeg(allocator, io, &[_][]const u8{
            "ffmpeg", "-y", "-i", orig_path,
            "-t", "3", "-an",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "veryfast", "-crf", "28",
            "-vf", hover_vf, "-movflags", "+faststart", tmp_hover,
            "-vframes", "1", "-an",
            "-vf", thumb_vf, "-q:v", qscale_str, tmp_thumb,
        });
    }

    if (!ok) {
        if (std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_hover}, 0)) |c| {
            _ = unlink(c.ptr);
            allocator.free(c);
        } else |_| {}
        if (std.fmt.allocPrintSentinel(allocator, "{s}", .{tmp_thumb}, 0)) |c| {
            _ = unlink(c.ptr);
            allocator.free(c);
        } else |_| {}
        return error.FfmpegFailed;
    }

    try renameAtomic(allocator, tmp_hover, hover_path);
    try renameAtomic(allocator, tmp_thumb, thumb_path);
    return .regenerated;
}

fn runFfmpeg(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) bool {
    const res = std.process.run(allocator, io, .{ .argv = argv }) catch return false;
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    return res.term == .exited and res.term.exited == 0;
}

// ============================================================================
// Admin Full-Library Background Regeneration (2 workers, live progress)
// ============================================================================

const RegenItem = struct {
    username: []u8,
    year: []u8,
    month: []u8,
    uuid: []u8,
    extension: []u8,

    fn deinit(self: *RegenItem, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.year);
        allocator.free(self.month);
        allocator.free(self.uuid);
        allocator.free(self.extension);
    }
};

const WorkerContext = struct {
    io: std.Io,
    config: config_mod.Config,
    items: []const RegenItem,
    next_idx: *std.atomic.Value(usize),
    only_missing: bool,
};

fn workerRun(ctx: WorkerContext) void {
    const allocator = std.heap.page_allocator;
    while (true) {
        const idx = ctx.next_idx.fetchAdd(1, .acq_rel);
        if (idx >= ctx.items.len) break;

        const item = ctx.items[idx];
        const res = regenerateSingle(
            allocator,
            ctx.io,
            ctx.config,
            item.username,
            item.year,
            item.month,
            item.uuid,
            item.extension,
            ctx.only_missing,
        );

        if (res) |outcome| {
            switch (outcome) {
                .regenerated => {
                    const ver: i64 = @intFromFloat(util.getWallMillis());
                    db.bumpPhotoVersion(item.username, item.uuid, ver) catch {};
                    _ = g_completed.fetchAdd(1, .acq_rel);
                },
                .skipped => {
                    _ = g_skipped.fetchAdd(1, .acq_rel);
                    _ = g_completed.fetchAdd(1, .acq_rel);
                },
            }
        } else |err| {
            std.debug.print("[REGEN] Failed {s}/{s}.{s}: {}\n", .{ item.username, item.uuid, item.extension, err });
            _ = g_failed.fetchAdd(1, .acq_rel);
            _ = g_completed.fetchAdd(1, .acq_rel);
        }
    }
}

/// Starts a background 2-worker regeneration job across all users.
/// Returns `false` if a regeneration job is already running.
pub fn startRegenerateAll(io: std.Io, auth_ctx: *auth.AuthContext, config: config_mod.Config, only_missing: bool) !bool {
    if (g_running.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        return false;
    }

    g_total.store(0, .release);
    g_completed.store(0, .release);
    g_skipped.store(0, .release);
    g_failed.store(0, .release);

    const thread = std.Thread.spawn(.{}, regenerateAllCoordinator, .{ io, auth_ctx, config, only_missing }) catch |err| {
        g_running.store(false, .release);
        return err;
    };
    thread.detach();
    return true;
}

fn regenerateAllCoordinator(io: std.Io, auth_ctx: *auth.AuthContext, config: config_mod.Config, only_missing: bool) void {
    defer g_running.store(false, .release);

    const allocator = std.heap.page_allocator;
    std.debug.print("[REGEN] Starting library regeneration (only_missing={})...\n", .{only_missing});

    const users = auth_ctx.getUsers(allocator) catch |err| {
        std.debug.print("[REGEN] Failed to list users: {}\n", .{err});
        return;
    };
    defer {
        for (users) |u| {
            allocator.free(u.username);
            allocator.free(u.real_name);
            if (u.avatar_ext) |ae| allocator.free(ae);
        }
        allocator.free(users);
    }

    var items = std.ArrayList(RegenItem).empty;
    defer {
        for (items.items) |*it| it.deinit(allocator);
        items.deinit(allocator);
    }

    for (users) |user| {
        const photos = db.getUserPhotos(user.username, allocator) catch |err| {
            std.debug.print("[REGEN] Failed to get photos for {s}: {}\n", .{ user.username, err });
            continue;
        };
        defer {
            for (photos) |p| {
                allocator.free(p.uuid);
                allocator.free(p.username);
                allocator.free(p.filename);
                allocator.free(p.extension);
                allocator.free(p.year);
                allocator.free(p.month);
                allocator.free(p.day);
                if (p.shooting_date) |sd| allocator.free(sd);
                allocator.free(p.upload_date);
            }
            allocator.free(photos);
        }

        for (photos) |p| {
            const item = RegenItem{
                .username = allocator.dupe(u8, user.username) catch continue,
                .year = allocator.dupe(u8, p.year) catch continue,
                .month = allocator.dupe(u8, p.month) catch continue,
                .uuid = allocator.dupe(u8, p.uuid) catch continue,
                .extension = allocator.dupe(u8, p.extension) catch continue,
            };
            items.append(allocator, item) catch continue;
        }
    }

    g_total.store(items.items.len, .release);
    std.debug.print("[REGEN] Queued {d} media item(s) across 2 workers.\n", .{items.items.len});

    if (items.items.len == 0) return;

    var next_idx = std.atomic.Value(usize).init(0);
    const worker_ctx = WorkerContext{
        .io = io,
        .config = config,
        .items = items.items,
        .next_idx = &next_idx,
        .only_missing = only_missing,
    };

    const worker_count: usize = @min(2, items.items.len);
    var threads: [2]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..worker_count) |i| {
        threads[i] = std.Thread.spawn(.{}, workerRun, .{worker_ctx}) catch break;
        spawned += 1;
    }
    for (0..spawned) |i| {
        threads[i].join();
    }

    const st = getStatus();
    std.debug.print("[REGEN] Finished: total={d}, completed={d}, skipped={d}, failed={d}\n", .{
        st.total, st.completed, st.skipped, st.failed,
    });
}

test "regenerateSingle rebuilds preview and thumbnail atomically and respects only_missing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const base = "/tmp/tmunot-regen-test";
    const orig_dir = base ++ "/orig/alice/2026/08";
    const prev_dir = base ++ "/prev";
    const thumb_dir = base ++ "/thumb";
    const hover_dir = base ++ "/hover";

    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    try std.Io.Dir.cwd().createDirPath(io, orig_dir);

    // Create synthetic 320x240 JPEG original
    var src = try imaging.RgbImage.init(allocator, 320, 240);
    defer src.deinit(allocator);
    @memset(src.pixels, 140);

    const jpg = try imaging.jpeg_enc.encode(allocator, src, 90);
    defer allocator.free(jpg);

    const orig_path = orig_dir ++ "/11111111-1111-1111-1111-111111111111.jpg";
    try imaging.writeFileAll(io, orig_path, jpg);

    const cfg = config_mod.Config{
        .originals_dir = base ++ "/orig",
        .data_dir = base,
        .db_dir = base ++ "/db",
        .avatars_dir = base ++ "/avatars",
        .previews_dir = prev_dir,
        .thumbnails_dir = thumb_dir,
        .hover_previews_dir = hover_dir,
        .jwt_secret_path = base ++ "/jwt",
        .listen_addr = "127.0.0.1:0",
        .secure_cookies = false,
        .quality = 90,
        .gallery_thumbnail_height = 165,
        .preview_max_size = 160,
        .thumbnail_max_size = 80,
    };

    const out1 = try regenerateSingle(allocator, io, cfg, "alice", "2026", "08", "11111111-1111-1111-1111-111111111111", "jpg", false);
    try std.testing.expectEqual(RegenOutcome.regenerated, out1);

    // Verify generated preview and thumbnail dimensions
    const prev_bytes = try std.Io.Dir.cwd().readFileAlloc(io, prev_dir ++ "/alice/2026/08/11111111-1111-1111-1111-111111111111.jpg", allocator, .limited(1024 * 1024));
    defer allocator.free(prev_bytes);
    const pdims = imaging.probeDimensions(prev_bytes).?;
    try std.testing.expectEqual(@as(u32, 160), pdims.width);
    try std.testing.expectEqual(@as(u32, 120), pdims.height);

    const thumb_bytes = try std.Io.Dir.cwd().readFileAlloc(io, thumb_dir ++ "/alice/2026/08/11111111-1111-1111-1111-111111111111.jpg", allocator, .limited(1024 * 1024));
    defer allocator.free(thumb_bytes);
    const tdims = imaging.probeDimensions(thumb_bytes).?;
    try std.testing.expectEqual(@as(u32, 80), tdims.width);
    try std.testing.expectEqual(@as(u32, 60), tdims.height);

    // only_missing = true should skip when both exist
    const out2 = try regenerateSingle(allocator, io, cfg, "alice", "2026", "08", "11111111-1111-1111-1111-111111111111", "jpg", true);
    try std.testing.expectEqual(RegenOutcome.skipped, out2);
}

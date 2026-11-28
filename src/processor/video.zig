const std = @import("std");

const db = @import("../db.zig");
const storage = @import("../storage.zig");
const video_meta = @import("../video_meta.zig");
const queue = @import("queue.zig");

pub fn processVideo(job: *queue.FileJob, orig_path_ptr: *[]u8) !void {
    const io = queue.global_io orelse return error.NoGlobalIo;
    const cfg = queue.global_config.?.*;
    var orig_path = orig_path_ptr.*;

    // 1. Single-pass metadata probe (1 ffprobe call if available, else pure-Zig MP4/MOV header probe)
    var probed = try video_meta.probeVideo(job.allocator, io, orig_path, job.uuid);
    defer probed.deinit(job.allocator);

    const width = probed.width;
    const height = probed.height;
    const rot = probed.rotation;
    const shooting_date_opt = probed.shooting_date;

    // 2. Resolve final chronological date and move video once from staging -> human-readable originals_dir path
    var final_ts: ?[]const u8 = job.upload_date;
    if (shooting_date_opt) |sd| {
        if (sd.len >= 10) {
            job.allocator.free(job.year);
            job.allocator.free(job.month);
            job.allocator.free(job.day);
            job.year = try job.allocator.dupe(u8, sd[0..4]);
            job.month = try job.allocator.dupe(u8, sd[5..7]);
            job.day = try job.allocator.dupe(u8, sd[8..10]);
            final_ts = sd;
        }
    }

    const rel_path = try storage.buildOriginalRelPath(
        job.allocator,
        job.username,
        job.year,
        job.month,
        job.day,
        final_ts,
        job.filename,
        job.uuid,
        job.extension,
    );
    errdefer job.allocator.free(rel_path);

    const final_orig_path = try std.fmt.allocPrint(job.allocator, "{s}/{s}", .{ cfg.originals_dir, rel_path });
    defer job.allocator.free(final_orig_path);

    try storage.moveFileSafe(job.allocator, io, orig_path, final_orig_path);
    std.debug.print("Placed original video at '{s}'\n", .{final_orig_path});

    if (job.storage_path) |old_sp| job.allocator.free(old_sp);
    job.storage_path = rel_path;

    job.allocator.free(orig_path);
    orig_path = try job.allocator.dupe(u8, final_orig_path);
    orig_path_ptr.* = orig_path;

    // 3. Optional single-pass ffmpeg: generate 3s silent hover preview + static JPEG thumbnail into sharded cache.
    if (video_meta.isFfmpegAvailable()) {
        generateVideoDerivatives(job, io, orig_path, rot);
    } else {
        std.debug.print("Skipping ffmpeg preview/thumbnail for {s}.{s} (ffmpeg not available; using browser fallback)\n", .{ job.uuid, job.extension });
    }

    // 4. Write video metadata records into zembed DB
    const record = db.PhotoRecord{
        .uuid = job.uuid,
        .username = job.username,
        .filename = job.filename,
        .extension = job.extension,
        .year = job.year,
        .month = job.month,
        .day = job.day,
        .shooting_date = shooting_date_opt,
        .upload_date = job.upload_date,
        .width = width,
        .height = height,
        .storage_path = job.storage_path,
        .sha256 = job.sha256,
    };

    db.pushDbInsertPhoto(record) catch |err| {
        std.debug.print("Failed to queue video photo insert: {}\n", .{err});
        return error.DbInsertFailed;
    };

    db.pushDbInsertVideoMetadata(job.username, probed.record) catch |err| {
        std.debug.print("Failed to queue video metadata insert: {}\n", .{err});
    };
}

fn generateVideoDerivatives(job: *queue.FileJob, io: std.Io, orig_path: []const u8, rot: i32) void {
    const cfg = queue.global_config.?.*;

    const hover_path = storage.cacheHoverPath(job.allocator, cfg, job.uuid) catch return;
    defer job.allocator.free(hover_path);
    const thumb_path = storage.cacheThumbPath(job.allocator, cfg, job.uuid) catch return;
    defer job.allocator.free(thumb_path);

    storage.ensureParentDir(io, hover_path) catch |err| {
        std.debug.print("Failed to create cache dir for video {s}: {}\n", .{ job.uuid, err });
        return;
    };

    const is_portrait = rot == 90 or rot == -90 or rot == 270 or rot == -270;
    const hover_vf: []const u8 = if (is_portrait) "scale=-2:'min(640,ih)'" else "scale='min(640,iw)':-2";

    const thumb_size = cfg.thumbnail_max_size;
    const thumb_vf = std.fmt.allocPrint(
        job.allocator,
        "scale='min({d},iw)':'min({d},ih)':force_original_aspect_ratio=decrease",
        .{ thumb_size, thumb_size },
    ) catch return;
    defer job.allocator.free(thumb_vf);

    const qscale_str: []const u8 = if (job.quality >= 90) "2" else if (job.quality >= 80) "3" else if (job.quality >= 70) "5" else "7";

    std.debug.print("Generating hover preview + thumbnail in single ffmpeg pass for: {s}.{s} (rot={d})\n", .{ job.uuid, job.extension, rot });

    // Primary single-pass: AV1 hover preview + scaled JPEG poster thumbnail in one decode pass
    const primary_ok = runFfmpegDualPass(job.allocator, io, &[_][]const u8{
        "ffmpeg", "-y", "-i", orig_path,
        "-t", "3", "-an",
        "-c:v", "libsvtav1", "-pix_fmt", "yuv420p10le", "-preset", "12", "-crf", "35",
        "-vf", hover_vf, "-movflags", "+faststart", hover_path,
        "-vframes", "1", "-an",
        "-vf", thumb_vf, "-q:v", qscale_str, thumb_path,
    }, job.uuid, "AV1");

    if (primary_ok) {
        std.debug.print("[cache] Video hover + poster: {s}, {s}\n", .{ hover_path, thumb_path });
        return;
    }

    // Fallback single-pass: H.264 hover preview + thumbnail
    const h264_ok = runFfmpegDualPass(job.allocator, io, &[_][]const u8{
        "ffmpeg", "-y", "-i", orig_path,
        "-t", "3", "-an",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "veryfast", "-crf", "28",
        "-vf", hover_vf, "-movflags", "+faststart", hover_path,
        "-vframes", "1", "-an",
        "-vf", thumb_vf, "-q:v", qscale_str, thumb_path,
    }, job.uuid, "H.264");

    if (h264_ok) {
        std.debug.print("[cache] Video hover + poster (H.264): {s}, {s}\n", .{ hover_path, thumb_path });
    }
}

fn runFfmpegDualPass(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, uuid: []const u8, label: []const u8) bool {
    const res = std.process.run(allocator, io, .{ .argv = argv }) catch |err| {
        std.debug.print("Failed to run ffmpeg ({s}) for {s}: {}\n", .{ label, uuid, err });
        return false;
    };
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("ffmpeg ({s}) failed for {s}: {s}\n", .{ label, uuid, res.stderr });
        return false;
    }
    return true;
}

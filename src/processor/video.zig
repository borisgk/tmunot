const std = @import("std");

const db = @import("../db.zig");
const video_meta = @import("../video_meta.zig");
const queue = @import("queue.zig");
const media = @import("media.zig");

extern "c" fn rename(old: [*c]const u8, new: [*c]const u8) c_int;

pub fn processVideo(job: *queue.FileJob, orig_path_ptr: *[]u8) !void {
    const io = queue.global_io orelse return error.NoGlobalIo;
    var orig_path = orig_path_ptr.*;

    // 1. Single-pass metadata probe (1 ffprobe call if available, else pure-Zig MP4/MOV header probe)
    var probed = try video_meta.probeVideo(job.allocator, io, orig_path, job.uuid);
    defer probed.deinit(job.allocator);

    const width = probed.width;
    const height = probed.height;
    const rot = probed.rotation;
    const shooting_date_opt = probed.shooting_date;

    // 2. If a shooting date exists, organize folder paths and DB entries chronologically
    if (shooting_date_opt) |sd| {
        if (sd.len >= 10) {
            const shooting_year = sd[0..4];
            const shooting_month = sd[5..7];
            const shooting_day = sd[8..10];

            if (!std.mem.eql(u8, shooting_year, job.year) or !std.mem.eql(u8, shooting_month, job.month) or !std.mem.eql(u8, shooting_day, job.day)) {
                const new_orig_dir = std.fmt.allocPrint(job.allocator, "{s}/{s}/{s}/{s}", .{ queue.global_config.?.originals_dir, job.username, shooting_year, shooting_month }) catch |err| {
                    std.debug.print("Failed to format new original dir: {}\n", .{err});
                    return error.FormattingFailed;
                };
                defer job.allocator.free(new_orig_dir);

                media.makeDirPathSync(job.allocator, new_orig_dir) catch |err| {
                    std.debug.print("Failed to create folder '{s}': {}\n", .{ new_orig_dir, err });
                    return error.CreateDirFailed;
                };

                const new_orig_path = std.fmt.allocPrint(job.allocator, "{s}/{s}.{s}", .{ new_orig_dir, job.uuid, job.extension }) catch |err| {
                    std.debug.print("Failed to format new original path: {}\n", .{err});
                    return error.FormattingFailed;
                };
                defer job.allocator.free(new_orig_path);

                const old_path_c = std.fmt.allocPrintSentinel(job.allocator, "{s}", .{orig_path}, 0) catch |err| {
                    std.debug.print("Failed to format sentinel old path: {}\n", .{err});
                    return error.FormattingFailed;
                };
                defer job.allocator.free(old_path_c);

                const new_path_c = std.fmt.allocPrintSentinel(job.allocator, "{s}", .{new_orig_path}, 0) catch |err| {
                    std.debug.print("Failed to format sentinel new path: {}\n", .{err});
                    return error.FormattingFailed;
                };
                defer job.allocator.free(new_path_c);

                if (rename(old_path_c.ptr, new_path_c.ptr) != 0) {
                    std.debug.print("Failed to rename original video to shooting date path using C rename\n", .{});
                    return error.RenameFailed;
                }

                std.debug.print("Moved original video from upload date path '{s}' to shooting date path '{s}'\n", .{ orig_path, new_orig_path });

                job.allocator.free(job.year);
                job.allocator.free(job.month);
                job.allocator.free(job.day);

                job.year = job.allocator.dupe(u8, shooting_year) catch |err| {
                    std.debug.print("Failed to duplicate shooting year: {}\n", .{err});
                    return error.OutOfMemory;
                };
                job.month = job.allocator.dupe(u8, shooting_month) catch |err| {
                    std.debug.print("Failed to duplicate shooting month: {}\n", .{err});
                    return error.OutOfMemory;
                };
                job.day = job.allocator.dupe(u8, shooting_day) catch |err| {
                    std.debug.print("Failed to duplicate shooting day: {}\n", .{err});
                    return error.OutOfMemory;
                };

                job.allocator.free(orig_path);
                orig_path = job.allocator.dupe(u8, new_orig_path) catch |err| {
                    std.debug.print("Failed to duplicate new original path: {}\n", .{err});
                    return error.OutOfMemory;
                };
                orig_path_ptr.* = orig_path;
            }
        }
    }

    // 3. Optional single-pass ffmpeg: generate 3s silent hover preview + static JPEG thumbnail in one decode pass.
    //    When ffmpeg is not installed, skip gracefully — the UI streams the original via HTTP Range fallback.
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
    const cfg = queue.global_config.?;

    const hover_dir = std.fmt.allocPrint(job.allocator, "{s}/{s}/{s}/{s}", .{ cfg.hover_previews_dir, job.username, job.year, job.month }) catch return;
    defer job.allocator.free(hover_dir);
    media.makeDirPathSync(job.allocator, hover_dir) catch |err| {
        std.debug.print("Failed to create hover folder '{s}': {}\n", .{ hover_dir, err });
        return;
    };

    const thumb_dir = std.fmt.allocPrint(job.allocator, "{s}/{s}/{s}/{s}", .{ cfg.thumbnails_dir, job.username, job.year, job.month }) catch return;
    defer job.allocator.free(thumb_dir);
    media.makeDirPathSync(job.allocator, thumb_dir) catch |err| {
        std.debug.print("Failed to create thumbnails folder '{s}': {}\n", .{ thumb_dir, err });
        return;
    };

    const hover_path = std.fmt.allocPrint(job.allocator, "{s}/{s}.mp4", .{ hover_dir, job.uuid }) catch return;
    defer job.allocator.free(hover_path);

    const thumb_path = std.fmt.allocPrint(job.allocator, "{s}/{s}.jpg", .{ thumb_dir, job.uuid }) catch return;
    defer job.allocator.free(thumb_path);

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
        // Output 1: 3s silent looping AV1 hover preview
        "-t", "3", "-an",
        "-c:v", "libsvtav1", "-pix_fmt", "yuv420p10le", "-preset", "12", "-crf", "35",
        "-vf", hover_vf, "-movflags", "+faststart", hover_path,
        // Output 2: static JPEG poster thumbnail
        "-vframes", "1", "-an",
        "-vf", thumb_vf, "-q:v", qscale_str, thumb_path,
    }, job.uuid, "AV1");

    if (primary_ok) {
        std.debug.print("Generated hover preview + thumbnail: {s}, {s}\n", .{ hover_path, thumb_path });
        return;
    }

    // Fallback single-pass: H.264 hover preview + thumbnail (for ffmpeg builds without libsvtav1)
    const h264_ok = runFfmpegDualPass(job.allocator, io, &[_][]const u8{
        "ffmpeg", "-y", "-i", orig_path,
        "-t", "3", "-an",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "veryfast", "-crf", "28",
        "-vf", hover_vf, "-movflags", "+faststart", hover_path,
        "-vframes", "1", "-an",
        "-vf", thumb_vf, "-q:v", qscale_str, thumb_path,
    }, job.uuid, "H.264");

    if (h264_ok) {
        std.debug.print("Generated H.264 hover preview + thumbnail: {s}, {s}\n", .{ hover_path, thumb_path });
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

const std = @import("std");
const util = @import("../util.zig");
const imaging = @import("../imaging.zig");
const logger = @import("../logger.zig");
const db = @import("../db.zig");
const exif = @import("../exif.zig");
const queue = @import("queue.zig");
const media = @import("media.zig");

extern "c" fn rename(old: [*c]const u8, new: [*c]const u8) c_int;

pub fn processImage(job: *queue.FileJob, orig_path_ptr: *[]u8, t_start: f64) !void {
    const io = queue.global_io orelse return error.NoGlobalIo;
    var orig_path = orig_path_ptr.*;

    // Read the original file into memory once for EXIF + preview/thumbnail generation
    const file_buf = blk: {
        const cwd = std.Io.Dir.cwd();
        var orig_file = cwd.openFile(io, orig_path, .{}) catch |err| {
            std.debug.print("Failed to open original file for metadata: {}\n", .{err});
            return error.FileOpenFailed;
        };
        defer orig_file.close(io);

        const file_size = (orig_file.stat(io) catch |err| {
            std.debug.print("Failed to stat original file: {}\n", .{err});
            return error.FileStatFailed;
        }).size;

        const buf = job.allocator.alloc(u8, @intCast(file_size)) catch |err| {
            std.debug.print("Failed to allocate file buffer: {}\n", .{err});
            return error.OutOfMemory;
        };
        errdefer job.allocator.free(buf);

        var file_reader = orig_file.reader(io, &.{});
        file_reader.interface.readSliceAll(buf) catch |err| {
            std.debug.print("Failed to read original file contents: {}\n", .{err});
            return error.FileReadFailed;
        };
        break :blk buf;
    };
    defer job.allocator.free(file_buf);

    // Extract EXIF data from RAM buffer
    const metadata = exif.extractExifFromBuffer(job.allocator, file_buf) catch |err| {
        std.debug.print("Failed to extract EXIF: {}\n", .{err});
        return error.ExifExtractionFailed;
    };
    defer if (metadata.shooting_date) |sd| job.allocator.free(sd);

    // If a shooting date exists, use it to organize folder paths and DB entries (Year/Month)
    if (metadata.shooting_date) |sd| {
        if (sd.len >= 10) {
            const shooting_year = sd[0..4];
            const shooting_month = sd[5..7];
            const shooting_day = sd[8..10];

            // Only move if it differs from the upload date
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
                    std.debug.print("Failed to rename original photo to shooting date path using C rename\n", .{});
                    return error.RenameFailed;
                }

                std.debug.print("Moved original from upload date path '{s}' to shooting date path '{s}'\n", .{ orig_path, new_orig_path });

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

    // Determine dimensions in RAM (zero-decode header probe fallback if EXIF omits dimensions)
    var width = metadata.width;
    var height = metadata.height;
    if (width == null or height == null) {
        if (imaging.probeDimensions(file_buf)) |dims| {
            const swaps = metadata.orientation >= 5;
            width = @intCast(if (swaps) dims.height else dims.width);
            height = @intCast(if (swaps) dims.width else dims.height);
        }
    }

    // Write photo metadata first
    const record = db.PhotoRecord{
        .uuid = job.uuid,
        .username = job.username,
        .filename = job.filename,
        .extension = job.extension,
        .year = job.year,
        .month = job.month,
        .day = job.day,
        .shooting_date = metadata.shooting_date,
        .upload_date = job.upload_date,
        .width = width,
        .height = height,
    };

    db.pushDbInsertPhoto(record) catch |err| {
        std.debug.print("Failed to queue photo insert: {}\n", .{err});
        return error.DbInsertFailed;
    };

    // Extract Full EXIF data
    const full_exif_record = exif.extractFullExifFromBuffer(job.allocator, file_buf, job.uuid) catch |err| {
        std.debug.print("Failed to extract full EXIF: {}\n", .{err});
        return error.ExifExtractionFailed;
    };
    defer {
        @setEvalBranchQuota(10000);
        inline for (comptime std.meta.fieldNames(db.PhotoExifRecord)) |field_name| {
            if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                if (@field(full_exif_record, field_name)) |v| job.allocator.free(v);
            }
        }
        job.allocator.free(full_exif_record.uuid);
    }
    db.pushDbInsertPhotoExif(job.username, full_exif_record) catch |err| {
        std.debug.print("Failed to queue EXIF insert: {}\n", .{err});
    };

    const t_db = util.getWallMillis();
    logger.logEvent(job.uuid, "database updated (bg)", t_start, t_db);

    const cfg = queue.global_config.?;
    const preview_max: u32 = @intCast(@max(1, cfg.preview_max_size));
    const thumb_max: u32 = @intCast(@max(1, cfg.thumbnail_max_size));
    const quality: u8 = @intCast(std.math.clamp(job.quality, 1, 100));

    // 1. Decode image from RAM (JPEG uses DCT shrink-on-load targeting preview_max)
    var current_img = imaging.decodeForTarget(job.allocator, file_buf, preview_max) catch |err| {
        std.debug.print("Failed to decode image '{s}.{s}': {}\n", .{ job.uuid, job.extension, err });
        return error.ImageDecodeFailed;
    };
    defer current_img.deinit(job.allocator);
    const t_dec = util.getWallMillis();
    logger.logEvent(job.uuid, "image decoded from memory", t_start, t_dec);

    // 2. Resize to preview_max and apply EXIF orientation
    if (imaging.resizeToFit(job.allocator, current_img, preview_max, .catmull_rom) catch |err| {
        std.debug.print("Failed to resize preview '{s}.{s}': {}\n", .{ job.uuid, job.extension, err });
        return error.ImageResizeFailed;
    }) |resized| {
        current_img.deinit(job.allocator);
        current_img = resized;
    }

    if (imaging.applyOrientation(job.allocator, current_img, metadata.orientation) catch |err| {
        std.debug.print("Failed to orient preview '{s}.{s}': {}\n", .{ job.uuid, job.extension, err });
        return error.ImageResizeFailed;
    }) |oriented| {
        current_img.deinit(job.allocator);
        current_img = oriented;
    }

    // 3. Encode and write preview
    {
        const preview_dir = std.fmt.allocPrint(job.allocator, "{s}/{s}/{s}/{s}", .{ cfg.previews_dir, job.username, job.year, job.month }) catch |err| {
            std.debug.print("Failed to format previews directory: {}\n", .{err});
            return error.FormattingFailed;
        };
        defer job.allocator.free(preview_dir);

        media.makeDirPathSync(job.allocator, preview_dir) catch |err| {
            std.debug.print("Failed to recursively create previews path '{s}': {}\n", .{ preview_dir, err });
            return error.CreateDirFailed;
        };

        const preview_path = std.fmt.allocPrint(job.allocator, "{s}/{s}.{s}", .{ preview_dir, job.uuid, job.extension }) catch |err| {
            std.debug.print("Failed to format preview path: {}\n", .{err});
            return error.FormattingFailed;
        };
        defer job.allocator.free(preview_path);

        const encoded = imaging.encodeByExtension(job.allocator, current_img, job.extension, quality) catch |err| {
            std.debug.print("Failed to encode preview '{s}': {}\n", .{ preview_path, err });
            return error.ImageEncodeFailed;
        };
        defer job.allocator.free(encoded);

        imaging.writeFileAll(io, preview_path, encoded) catch |err| {
            std.debug.print("Failed to save preview '{s}': {}\n", .{ preview_path, err });
            return error.FileWriteFailed;
        };

        const t_prev = util.getWallMillis();
        std.debug.print("[previews] Resized: {s}.{s} -> {s}\n", .{ job.uuid, job.extension, preview_path });
        logger.logEvent(job.uuid, "preview created", t_start, t_prev);
    }

    // 4. Cascade resize from RAM preview -> thumbnail, encode and write
    if (imaging.resizeToFit(job.allocator, current_img, thumb_max, .catmull_rom) catch |err| {
        std.debug.print("Failed to resize thumbnail '{s}.{s}': {}\n", .{ job.uuid, job.extension, err });
        return error.ImageResizeFailed;
    }) |thumb| {
        current_img.deinit(job.allocator);
        current_img = thumb;
    }

    {
        const thumb_dir = std.fmt.allocPrint(job.allocator, "{s}/{s}/{s}/{s}", .{ cfg.thumbnails_dir, job.username, job.year, job.month }) catch |err| {
            std.debug.print("Failed to format thumbnails directory: {}\n", .{err});
            return error.FormattingFailed;
        };
        defer job.allocator.free(thumb_dir);

        media.makeDirPathSync(job.allocator, thumb_dir) catch |err| {
            std.debug.print("Failed to recursively create thumbnails path '{s}': {}\n", .{ thumb_dir, err });
            return error.CreateDirFailed;
        };

        const thumb_path = std.fmt.allocPrint(job.allocator, "{s}/{s}.{s}", .{ thumb_dir, job.uuid, job.extension }) catch |err| {
            std.debug.print("Failed to format thumbnail path: {}\n", .{err});
            return error.FormattingFailed;
        };
        defer job.allocator.free(thumb_path);

        const encoded = imaging.encodeByExtension(job.allocator, current_img, job.extension, quality) catch |err| {
            std.debug.print("Failed to encode thumbnail '{s}': {}\n", .{ thumb_path, err });
            return error.ImageEncodeFailed;
        };
        defer job.allocator.free(encoded);

        imaging.writeFileAll(io, thumb_path, encoded) catch |err| {
            std.debug.print("Failed to save thumbnail '{s}': {}\n", .{ thumb_path, err });
            return error.FileWriteFailed;
        };

        const t_thumb = util.getWallMillis();
        std.debug.print("[thumbnails] Resized: {s}.{s} -> {s}\n", .{ job.uuid, job.extension, thumb_path });
        logger.logEvent(job.uuid, "thumbnails created", t_start, t_thumb);
    }
}

const std = @import("std");

const config_mod = @import("../config.zig");
const processor = @import("../processor.zig");
const exif = @import("../exif.zig");
const storage = @import("../storage.zig");
const util = @import("../util.zig");
const db = @import("../db.zig");
const logger = @import("../logger.zig");

extern "c" fn time(t: ?*i64) i64;

pub fn getCurrentDateTime(allocator: std.mem.Allocator) !struct { year: []const u8, month: []const u8, day: []const u8, iso_str: []const u8 } {
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(time(null)) };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const hour = day_seconds.getHoursIntoDay();
    const minute = day_seconds.getMinutesIntoHour();
    const second = day_seconds.getSecondsIntoMinute();

    const numeric_month = month_day.month.numeric();
    const numeric_day = month_day.day_index + 1;

    const year_str = try std.fmt.allocPrint(allocator, "{0d:0>4}", .{year_day.year});
    const month_str = try std.fmt.allocPrint(allocator, "{0d:0>2}", .{numeric_month});
    const day_str = try std.fmt.allocPrint(allocator, "{0d:0>2}", .{numeric_day});
    const iso_str = try std.fmt.allocPrint(allocator, "{0d:0>4}-{1d:0>2}-{2d:0>2} {3d:0>2}:{4d:0>2}:{5d:0>2}", .{
        year_day.year,
        numeric_month,
        numeric_day,
        hour,
        minute,
        second,
    });

    return .{
        .year = year_str,
        .month = month_str,
        .day = day_str,
        .iso_str = iso_str,
    };
}

fn respondJson(req: *std.http.Server.Request, body: []const u8, refreshed_auth_cookie: ?[]const u8) !void {
    if (refreshed_auth_cookie) |cookie| {
        try req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "set-cookie", .value = cookie },
            },
        });
    } else {
        try req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
            },
        });
    }
}

fn addPhotoToTargetAlbum(user: []const u8, album_uuid: []const u8, photo_uuid: []const u8, added_at: []const u8) !void {
    std.debug.print("[ALBUM-ADD] Inserting photo '{s}' into album '{s}' for user '{s}'\n", .{ photo_uuid, album_uuid, user });
    try db.insertAlbumPhoto(user, .{
        .album_uuid = album_uuid,
        .photo_uuid = photo_uuid,
        .added_at = added_at,
    });
}

pub fn handleUpload(
    req: *std.http.Server.Request,
    io: std.Io,
    req_alloc: std.mem.Allocator,
    config: config_mod.Config,
    is_authenticated: bool,
    username: ?[]const u8,
    multipart_boundary: []const u8,
    refreshed_auth_cookie: ?[]const u8,
    target_album_uuid: ?[]const u8,
) !void {
    if (!is_authenticated or username == null) {
        std.debug.print("Rejected POST /upload: 401 Unauthorized (missing or expired session token)\n", .{});
        try req.respond("Unauthorized", .{ .status = .unauthorized });
        return;
    }

    const user = try req_alloc.dupe(u8, username.?);

    if (target_album_uuid) |album_uuid| {
        if (album_uuid.len != 36 or (try db.getAlbum(user, album_uuid, req_alloc)) == null) {
            std.debug.print("Rejected POST /upload (user '{s}'): 404 Target album '{s}' not found\n", .{ user, album_uuid });
            try req.respond("Album Not Found", .{ .status = .not_found });
            return;
        }
    }

    if (multipart_boundary.len == 0) {
        std.debug.print("Rejected POST /upload (user '{s}'): 400 Missing multipart boundary\n", .{user});
        try req.respond("Missing multipart boundary", .{ .status = .bad_request });
        return;
    }

    // Read the multipart body (allowing up to 500MB)
    var buf: [1024]u8 = undefined;
    var r = req.readerExpectNone(&buf);
    const body = r.allocRemaining(req_alloc, .limited(500 * 1024 * 1024)) catch |err| {
        std.debug.print("Rejected POST /upload (user '{s}'): 413 Request body too large or read error: {}\n", .{ user, err });
        try req.respond("Request body too large or error reading", .{ .status = .payload_too_large });
        return;
    };
    const t_received = util.getWallMillis();

    // Parse boundary headers
    const header_end = std.mem.indexOf(u8, body, "\r\n\r\n") orelse {
        std.debug.print("Rejected POST /upload (user '{s}'): 400 Invalid multipart body (missing header terminator)\n", .{user});
        try req.respond("Invalid multipart body", .{ .status = .bad_request });
        return;
    };
    const part_headers = body[0..header_end];

    var filename: []const u8 = "";
    if (std.mem.indexOf(u8, part_headers, "filename=\"")) |fn_idx| {
        const start = fn_idx + 10;
        if (std.mem.indexOfScalar(u8, part_headers[start..], '"')) |end_idx| {
            filename = part_headers[start .. start + end_idx];
        }
    }

    if (filename.len == 0) {
        std.debug.print("Rejected POST /upload (user '{s}'): 400 Missing filename in multipart\n", .{user});
        try req.respond("Missing filename in multipart", .{ .status = .bad_request });
        return;
    }

    const clean_filename = std.fs.path.basename(filename);
    if (clean_filename.len == 0 or std.mem.eql(u8, clean_filename, ".") or std.mem.eql(u8, clean_filename, "..")) {
        std.debug.print("Rejected POST /upload (user '{s}'): 400 Invalid filename '{s}'\n", .{ user, filename });
        try req.respond("Invalid filename", .{ .status = .bad_request });
        return;
    }

    // Construct ending boundary delimiter (\r\n--{boundary})
    const delimiter = try std.fmt.allocPrint(req_alloc, "\r\n--{s}", .{multipart_boundary});

    const file_start = header_end + 4;
    const delimiter_idx = std.mem.indexOf(u8, body[file_start..], delimiter) orelse {
        std.debug.print("Rejected POST /upload (user '{s}', file '{s}'): 400 Malformed multipart data (boundary delimiter not found)\n", .{ user, clean_filename });
        try req.respond("Malformed multipart data: boundary delimiter not found", .{ .status = .bad_request });
        return;
    };
    const file_content = body[file_start .. file_start + delimiter_idx];

    // 2. Normalize and validate extension (.jpeg -> jpg, lowercase)
    const raw_ext = std.fs.path.extension(clean_filename);
    const ext_clean = storage.normalizeExtension(raw_ext) orelse {
        std.debug.print("Rejected POST /upload (user '{s}', file '{s}'): 400 Invalid file extension '{s}'\n", .{ user, clean_filename, raw_ext });
        try req.respond("Invalid file extension", .{ .status = .bad_request });
        return;
    };

    // 3. Resolve upload timestamp & content-hash deduplication before writing anything to disk
    const current_time = try getCurrentDateTime(req_alloc);
    const sha256_arr = storage.sha256Hex(file_content);
    const sha256_slice: []const u8 = &sha256_arr;
    if (try db.findPhotoBySha256(user, sha256_slice, req_alloc)) |existing| {
        std.debug.print("Duplicate upload skipped for user '{s}': matches {s} ({s})\n", .{ user, existing.uuid, clean_filename });
        if (target_album_uuid) |album_uuid| {
            addPhotoToTargetAlbum(user, album_uuid, existing.uuid, current_time.iso_str) catch |err| {
                std.debug.print("[ALBUM-ADD] ERROR: Failed to add duplicate photo '{s}' to album '{s}': {}\n", .{ existing.uuid, album_uuid, err });
                try req.respond("Internal Server Error", .{ .status = .internal_server_error });
                return;
            };
        }
        const dup_resp = try std.fmt.allocPrint(req_alloc,
            "{{\"status\":\"duplicate\",\"uuid\":\"{s}\",\"ext\":\"{s}\"}}",
            .{ existing.uuid, existing.extension },
        );
        try respondJson(req, dup_resp, refreshed_auth_cookie);
        return;
    }

    // 4. Generate time-ordered UUIDv7
    const uuid = try storage.generateUuidV7(req_alloc, io);
    logger.logEvent(uuid, "file received", t_received, t_received);

    var final_year = current_time.year;
    var final_month = current_time.month;
    var final_day = current_time.day;
    var rel_storage_path: ?[]const u8 = null;
    var staging_path: ?[]const u8 = null;

    if (!storage.isVideoExtension(ext_clean)) {
        // Images: extract EXIF shooting date right in RAM and write ONCE to the final human-readable path.
        var name_ts: ?[]const u8 = current_time.iso_str;
        if (exif.extractExifFromBuffer(req_alloc, file_content)) |meta| {
            if (meta.shooting_date) |sd| {
                if (sd.len >= 10) {
                    final_year = sd[0..4];
                    final_month = sd[5..7];
                    final_day = sd[8..10];
                    name_ts = sd;
                }
            }
        } else |_| {}

        const rel = try storage.buildOriginalRelPath(
            req_alloc,
            user,
            final_year,
            final_month,
            final_day,
            name_ts,
            clean_filename,
            uuid,
            ext_clean,
        );
        const orig_path = try std.fmt.allocPrint(req_alloc, "{s}/{s}", .{ config.originals_dir, rel });
        storage.writeFileAtomic(req_alloc, io, orig_path, file_content) catch |err| {
            std.debug.print("Failed to write original file {s}: {}\n", .{ orig_path, err });
            try req.respond("Internal Server Error", .{ .status = .internal_server_error });
            return;
        };
        rel_storage_path = rel;
        std.debug.print("Saved original file: {s}\n", .{orig_path});
    } else {
        // Videos: stage once in tmp_dir (avoiding empty upload-date folders), then video.zig probes & moves once.
        const tmp_path = try storage.tmpStagingPath(req_alloc, config, uuid, ext_clean);
        storage.writeFileAtomic(req_alloc, io, tmp_path, file_content) catch |err| {
            std.debug.print("Failed to stage video file {s}: {}\n", .{ tmp_path, err });
            try req.respond("Internal Server Error", .{ .status = .internal_server_error });
            return;
        };
        staging_path = tmp_path;
        std.debug.print("Staged video upload: {s}\n", .{tmp_path});
    }

    // 5. Register job in ActiveJobsRegistry as pending
    try processor.registerJob(uuid, user, final_year, final_month, ext_clean);

    // 6. Enqueue FileJob for the background worker queue
    const job_alloc = std.heap.page_allocator;
    const job = try job_alloc.create(processor.FileJob);
    job.* = .{
        .allocator = job_alloc,
        .uuid = try job_alloc.dupe(u8, uuid),
        .username = try job_alloc.dupe(u8, user),
        .filename = try job_alloc.dupe(u8, clean_filename),
        .year = try job_alloc.dupe(u8, final_year),
        .month = try job_alloc.dupe(u8, final_month),
        .day = try job_alloc.dupe(u8, final_day),
        .upload_date = try job_alloc.dupe(u8, current_time.iso_str),
        .extension = try job_alloc.dupe(u8, ext_clean),
        .storage_path = if (rel_storage_path) |sp| try job_alloc.dupe(u8, sp) else null,
        .staging_path = if (staging_path) |stp| try job_alloc.dupe(u8, stp) else null,
        .sha256 = try job_alloc.dupe(u8, sha256_slice),
        .quality = config.quality,
        .t_start = t_received,
    };

    processor.pushJob(job);

    while (processor.isJobActive(uuid)) {
        try io.sleep(std.Io.Duration.fromMilliseconds(250), .awake);
    }

    if (target_album_uuid) |album_uuid| {
        addPhotoToTargetAlbum(user, album_uuid, uuid, current_time.iso_str) catch |err| {
            std.debug.print("[ALBUM-ADD] ERROR: Failed to add photo '{s}' to album '{s}': {}\n", .{ uuid, album_uuid, err });
            try req.respond("Internal Server Error", .{ .status = .internal_server_error });
            return;
        };
    }

    const response_body = try std.fmt.allocPrint(req_alloc,
        "{{\"status\":\"success\",\"uuid\":\"{s}\",\"ext\":\"{s}\"}}",
        .{ uuid, ext_clean },
    );
    try respondJson(req, response_body, refreshed_auth_cookie);
}

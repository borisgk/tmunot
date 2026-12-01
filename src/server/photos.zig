const std = @import("std");
const db = @import("../db.zig");
const server = @import("../server.zig");
const config_mod = @import("../config.zig");
const exif_mod = @import("../exif.zig");
const video_meta_mod = @import("../video_meta.zig");
const regenerate_mod = @import("../processor/regenerate.zig");
const storage = @import("../storage.zig");
const util = @import("../util.zig");

pub fn handleGetMetadata(req: *std.http.Server.Request, req_alloc: std.mem.Allocator, username: []const u8, target: []const u8) !void {
    const photo_uuid = target[12 .. target.len - 9];
    if (photo_uuid.len == 36) {
        if (try db.getPhotoExif(username, photo_uuid, req_alloc)) |exif| {
            var aw: std.Io.Writer.Allocating = .init(req_alloc);
            try std.json.Stringify.value(exif, .{}, &aw.writer);
            try req.respond(aw.written(), .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                },
            });
            return;
        } else if (try db.getVideoMetadata(username, photo_uuid, req_alloc)) |video_meta| {
            var aw: std.Io.Writer.Allocating = .init(req_alloc);
            try std.json.Stringify.value(video_meta, .{}, &aw.writer);
            try req.respond(aw.written(), .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                },
            });
            return;
        } else {
            try req.respond("Not Found", .{ .status = .not_found });
            return;
        }
    }
    try req.respond("Bad Request", .{ .status = .bad_request });
}

pub fn handleRefreshMetadata(req: *std.http.Server.Request, io: std.Io, req_alloc: std.mem.Allocator, username: []const u8, target: []const u8, config: config_mod.Config) !void {
    const photo_uuid = target[12 .. target.len - 17];
    if (photo_uuid.len == 36) {
        if (try db.getPhotoLocationForUser(username, photo_uuid, req_alloc)) |loc| {
            if (!std.mem.eql(u8, loc.username, username)) {
                try req.respond("Forbidden", .{ .status = .forbidden });
                return;
            }
            const is_video = storage.isVideoExtension(loc.extension);
            const orig_path = try storage.resolveOriginalPath(req_alloc, config, loc.username, loc.year, loc.month, photo_uuid, loc.extension, loc.storage_path);
            
            if (is_video) {
                const video_record = try video_meta_mod.extractVideoMetadata(req_alloc, io, orig_path, photo_uuid);
                defer {
                    @setEvalBranchQuota(10000);
                    inline for (comptime std.meta.fieldNames(db.VideoMetadataRecord)) |field_name| {
                        if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                            if (@field(video_record, field_name)) |v| req_alloc.free(v);
                        }
                    }
                    req_alloc.free(video_record.uuid);
                }
                try db.insertVideoMetadata(loc.username, video_record);
            } else {
                const file_buf = blk: {
                    var file = try std.Io.Dir.cwd().openFile(io, orig_path, .{});
                    defer file.close(io);
                    const file_size = try file.stat(io);
                    const buf = try req_alloc.alloc(u8, @intCast(file_size.size));
                    _ = try file.readPositionalAll(io, buf, 0);
                    break :blk buf;
                };
                const exif_record = try exif_mod.extractFullExifFromBuffer(req_alloc, file_buf, photo_uuid);
                defer {
                    @setEvalBranchQuota(10000);
                    inline for (comptime std.meta.fieldNames(db.PhotoExifRecord)) |field_name| {
                        if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                            if (@field(exif_record, field_name)) |v| req_alloc.free(v);
                        }
                    }
                    req_alloc.free(exif_record.uuid);
                }
                try db.insertPhotoExif(loc.username, exif_record);
            }
            try req.respond("", .{ .status = .ok });
            return;
        }
    }
    try req.respond("Bad Request", .{ .status = .bad_request });
}

pub fn handleGetPhotoDate(req: *std.http.Server.Request, req_alloc: std.mem.Allocator, username: []const u8, target: []const u8) !void {
    const raw_photo_uuid = target[12 .. target.len - 5];
    if (raw_photo_uuid.len == 36) {
        const photo_uuid = try req_alloc.dupe(u8, raw_photo_uuid);
        if (try db.getPhotoDate(username, photo_uuid, req_alloc)) |date_str| {
            const Response = struct {
                date: []const u8,
            };
            const resp = Response{ .date = date_str };
            var aw: std.Io.Writer.Allocating = .init(req_alloc);
            try std.json.Stringify.value(resp, .{}, &aw.writer);
            try req.respond(aw.written(), .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                },
            });
            return;
        } else {
            try req.respond("Not Found", .{ .status = .not_found });
            return;
        }
    }
    try req.respond("Bad Request", .{ .status = .bad_request });
}

const ParsedDate = struct {
    year: []const u8,
    month: []const u8,
    day: []const u8,
    shooting_date: []u8,
};

fn isDigits(slice: []const u8) bool {
    for (slice) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Parses HTML datetime-local / ISO-like date strings:
/// - "YYYY-MM-DDTHH:MM" (or with space) -> "YYYY-MM-DD HH:MM:00"
/// - "YYYY-MM-DDTHH:MM:SS..." (or with space) -> "YYYY-MM-DD HH:MM:SS"
fn parseChangeDate(allocator: std.mem.Allocator, raw: []const u8) !?ParsedDate {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len != 16 and s.len < 19) return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != ' ') or s[13] != ':') return null;
    if (!isDigits(s[0..4]) or !isDigits(s[5..7]) or !isDigits(s[8..10]) or !isDigits(s[11..13]) or !isDigits(s[14..16])) {
        return null;
    }

    const shooting_date = if (s.len == 16)
        try std.fmt.allocPrint(allocator, "{s} {s}:00", .{ s[0..10], s[11..16] })
    else blk: {
        if (s[16] != ':' or !isDigits(s[17..19])) return null;
        break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ s[0..10], s[11..19] });
    };

    return ParsedDate{
        .year = s[0..4],
        .month = s[5..7],
        .day = s[8..10],
        .shooting_date = shooting_date,
    };
}

pub fn handleChangeDate(req: *std.http.Server.Request, io: std.Io, req_alloc: std.mem.Allocator, username: []const u8, target: []const u8, config: config_mod.Config) !void {
    const raw_photo_uuid = target[12 .. target.len - 5];
    if (raw_photo_uuid.len == 36) {
        const photo_uuid = try req_alloc.dupe(u8, raw_photo_uuid);
        var buf: [1024]u8 = undefined;
        var r = req.readerExpectNone(&buf);
        const body_str = r.allocRemaining(req_alloc, .limited(4 * 1024)) catch |err| {
            std.debug.print("Failed to read body: {}\n", .{err});
            try req.respond("Bad Request", .{ .status = .bad_request });
            return;
        };
        defer req_alloc.free(body_str);

        const ChangeDateRequest = struct {
            date: []const u8,
        };

        const parsed = std.json.parseFromSlice(
            ChangeDateRequest,
            req_alloc,
            body_str,
            .{ .ignore_unknown_fields = true },
        ) catch |err| {
            std.debug.print("JSON parse error: {}\n", .{err});
            try req.respond("Invalid JSON", .{ .status = .bad_request });
            return;
        };
        defer parsed.deinit();

        const parsed_date = (try parseChangeDate(req_alloc, parsed.value.date)) orelse {
            try req.respond("Bad Request: invalid date", .{ .status = .bad_request });
            return;
        };
        defer req_alloc.free(parsed_date.shooting_date);

        const new_year = parsed_date.year;
        const new_month = parsed_date.month;
        const new_day = parsed_date.day;
        const new_shooting_date = parsed_date.shooting_date;

        if (try db.getPhotoLocationForUser(username, photo_uuid, req_alloc)) |loc| {
            if (!std.mem.eql(u8, loc.username, username)) {
                try req.respond("Forbidden", .{ .status = .forbidden });
                return;
            }

            // Relocate ONLY the original to its new human-readable date path (sharded cache is date-independent!).
            // Verify move succeeds BEFORE mutating the database so files can never be orphaned.
            const old_orig_path = try storage.resolveOriginalPath(req_alloc, config, loc.username, loc.year, loc.month, photo_uuid, loc.extension, loc.storage_path);
            const new_rel_path = try storage.buildOriginalRelPath(
                req_alloc,
                loc.username,
                new_year,
                new_month,
                new_day,
                new_shooting_date,
                loc.filename,
                photo_uuid,
                loc.extension,
            );
            const new_orig_path = try std.fmt.allocPrint(req_alloc, "{s}/{s}", .{ config.originals_dir, new_rel_path });

            if (!std.mem.eql(u8, old_orig_path, new_orig_path) and storage.fileExists(io, old_orig_path)) {
                storage.moveFileSafe(req_alloc, io, old_orig_path, new_orig_path) catch |err| {
                    std.debug.print("Failed to relocate original '{s}' -> '{s}': {}\n", .{ old_orig_path, new_orig_path, err });
                    try req.respond("Failed to move original media file", .{ .status = .internal_server_error });
                    return;
                };
                storage.pruneEmptyMonthDir(req_alloc, old_orig_path);
            }

            // If legacy date-mirrored derivatives still exist (pre-migration), move them into the flat sharded cache now.
            if (!std.mem.eql(u8, loc.year, new_year) or !std.mem.eql(u8, loc.month, new_month)) {
                const is_video = storage.isVideoExtension(loc.extension);
                const leg_thumb = try storage.legacyThumbPath(req_alloc, config, loc.username, loc.year, loc.month, photo_uuid, loc.extension);
                const new_thumb = try storage.cacheThumbPath(req_alloc, config, photo_uuid);
                if (storage.fileExists(io, leg_thumb) and !storage.fileExists(io, new_thumb) and (is_video or std.ascii.eqlIgnoreCase(loc.extension, "jpg") or std.ascii.eqlIgnoreCase(loc.extension, "jpeg"))) {
                    storage.moveFileSafe(req_alloc, io, leg_thumb, new_thumb) catch {};
                }
                if (is_video) {
                    const leg_hover = try storage.legacyHoverPath(req_alloc, config, loc.username, loc.year, loc.month, photo_uuid);
                    const new_hover = try storage.cacheHoverPath(req_alloc, config, photo_uuid);
                    if (storage.fileExists(io, leg_hover) and !storage.fileExists(io, new_hover)) {
                        storage.moveFileSafe(req_alloc, io, leg_hover, new_hover) catch {};
                    }
                } else if (std.ascii.eqlIgnoreCase(loc.extension, "jpg") or std.ascii.eqlIgnoreCase(loc.extension, "jpeg")) {
                    const leg_prev = try storage.legacyPreviewPath(req_alloc, config, loc.username, loc.year, loc.month, photo_uuid, loc.extension);
                    const new_prev = try storage.cachePreviewPath(req_alloc, config, photo_uuid);
                    if (storage.fileExists(io, leg_prev) and !storage.fileExists(io, new_prev)) {
                        storage.moveFileSafe(req_alloc, io, leg_prev, new_prev) catch {};
                    }
                }
            }

            try db.updatePhotoDate(loc.username, photo_uuid, new_year, new_month, new_day, new_shooting_date, new_rel_path);
            try req.respond("", .{ .status = .ok });
            return;
        }
    }
    try req.respond("Bad Request", .{ .status = .bad_request });
}

fn deleteMediaFiles(io: std.Io, alloc: std.mem.Allocator, config: config_mod.Config, l: db.LocationRecord, photo_uuid: []const u8) !void {
    const cwd = std.Io.Dir.cwd();

    const orig_path = try storage.resolveOriginalPath(alloc, config, l.username, l.year, l.month, photo_uuid, l.extension, l.storage_path);
    cwd.deleteFile(io, orig_path) catch |err| if (err != error.FileNotFound) std.debug.print("Failed to delete orig: {}\n", .{err});
    storage.pruneEmptyMonthDir(alloc, orig_path);

    // Delete flat sharded cache derivatives
    const c_prev = try storage.cachePreviewPath(alloc, config, photo_uuid);
    const c_thumb = try storage.cacheThumbPath(alloc, config, photo_uuid);
    const c_hover = try storage.cacheHoverPath(alloc, config, photo_uuid);
    cwd.deleteFile(io, c_prev) catch {};
    cwd.deleteFile(io, c_thumb) catch {};
    cwd.deleteFile(io, c_hover) catch {};

    // Best-effort cleanup of any legacy date-mirrored derivatives
    const l_prev = try storage.legacyPreviewPath(alloc, config, l.username, l.year, l.month, photo_uuid, l.extension);
    const l_thumb = try storage.legacyThumbPath(alloc, config, l.username, l.year, l.month, photo_uuid, l.extension);
    const l_hover = try storage.legacyHoverPath(alloc, config, l.username, l.year, l.month, photo_uuid);
    cwd.deleteFile(io, l_prev) catch {};
    cwd.deleteFile(io, l_thumb) catch {};
    cwd.deleteFile(io, l_hover) catch {};
}

pub fn handleDeletePhoto(req: *std.http.Server.Request, io: std.Io, req_alloc: std.mem.Allocator, username: []const u8, target: []const u8, config: config_mod.Config) !void {
    const photo_uuid = target[8..];

    const loc = try db.getPhotoLocationForUser(username, photo_uuid, req_alloc);
    if (loc) |l| {
        if (std.mem.eql(u8, l.username, username)) {
            try deleteMediaFiles(io, req_alloc, config, l, photo_uuid);
            try db.deletePhoto(username, photo_uuid);
            try req.respond("Deleted", .{});
            return;
        } else {
            try req.respond("Forbidden", .{ .status = .forbidden });
            return;
        }
    }
    try req.respond("Not Found", .{ .status = .not_found });
}

pub fn handleDeleteBatch(req: *std.http.Server.Request, io: std.Io, req_alloc: std.mem.Allocator, username: []const u8, config: config_mod.Config) !void {
    var buf: [4096]u8 = undefined;
    var r = req.readerExpectNone(&buf);
    const body_str = r.allocRemaining(req_alloc, .limited(1024 * 1024)) catch |err| {
        std.debug.print("Failed to read body: {}\n", .{err});
        try req.respond("Bad Request", .{ .status = .bad_request });
        return;
    };
    defer req_alloc.free(body_str);

    // Parse URL encoded body. We expect "uuids=uuid1,uuid2,uuid3"
    var uuids_str: ?[]const u8 = null;
    var form_it = std.mem.tokenizeSequence(u8, body_str, "&");
    while (form_it.next()) |pair| {
        var kv_it = std.mem.splitScalar(u8, pair, '=');
        const k = kv_it.first();
        if (std.mem.eql(u8, k, "uuids")) {
            if (kv_it.next()) |v| {
                uuids_str = try server.decodeUrl(req_alloc, v);
            }
        }
    }

    if (uuids_str) |s| {
        defer req_alloc.free(s);
        var uuid_it = std.mem.splitScalar(u8, s, ',');
        while (uuid_it.next()) |uuid| {
            const trimmed = std.mem.trim(u8, uuid, " ");
            if (trimmed.len != 36) continue;

            const loc = try db.getPhotoLocationForUser(username, trimmed, req_alloc);
            if (loc) |l| {
                if (std.mem.eql(u8, l.username, username)) {
                    try deleteMediaFiles(io, req_alloc, config, l, trimmed);
                    try db.deletePhoto(username, trimmed);
                }
            }
        }
    }

    try req.respond("", .{ .status = .ok });
}

pub fn handleRegeneratePhotos(req: *std.http.Server.Request, io: std.Io, req_alloc: std.mem.Allocator, username: []const u8, config: config_mod.Config) !void {
    var buf: [4096]u8 = undefined;
    var r = req.readerExpectNone(&buf);
    const body_str = r.allocRemaining(req_alloc, .limited(1024 * 1024)) catch {
        try req.respond("Bad Request", .{ .status = .bad_request });
        return;
    };
    defer req_alloc.free(body_str);

    const RegenReq = struct {
        uuids: []const []const u8,
    };
    const parsed = std.json.parseFromSlice(RegenReq, req_alloc, body_str, .{ .ignore_unknown_fields = true }) catch {
        try req.respond("Invalid JSON", .{ .status = .bad_request });
        return;
    };
    defer parsed.deinit();

    var regenerated: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    const new_version: i64 = @intFromFloat(util.getWallMillis());

    for (parsed.value.uuids) |uuid| {
        const trimmed = std.mem.trim(u8, uuid, " ");
        if (trimmed.len != 36) continue;

        const loc = try db.getPhotoLocationForUser(username, trimmed, req_alloc);
        if (loc) |l| {
            if (!std.mem.eql(u8, l.username, username)) continue;
            const res = regenerate_mod.regenerateSingle(
                req_alloc,
                io,
                config,
                l.username,
                l.year,
                l.month,
                trimmed,
                l.extension,
                l.storage_path,
                false,
            );
            if (res) |outcome| {
                switch (outcome) {
                    .regenerated => {
                        db.bumpPhotoVersion(username, trimmed, new_version) catch {};
                        regenerated += 1;
                    },
                    .skipped => skipped += 1,
                }
            } else |err| {
                std.debug.print("Failed to regenerate {s}: {}\n", .{ trimmed, err });
                failed += 1;
            }
        } else {
            failed += 1;
        }
    }

    const resp = try std.fmt.allocPrint(
        req_alloc,
        "{{\"regenerated\":{d},\"skipped\":{d},\"failed\":{d},\"version\":{d}}}",
        .{ regenerated, skipped, failed, new_version },
    );
    try req.respond(resp, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
        },
    });
}

test "parseChangeDate handles 16-char datetime-local and 19-char timestamps" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // Browser omits :00 when seconds == 0
    const d16 = (try parseChangeDate(alloc, "2026-02-21T14:30")) orelse return error.TestUnexpectedResult;
    defer alloc.free(d16.shooting_date);
    try testing.expectEqualStrings("2026", d16.year);
    try testing.expectEqualStrings("02", d16.month);
    try testing.expectEqualStrings("21", d16.day);
    try testing.expectEqualStrings("2026-02-21 14:30:00", d16.shooting_date);

    // Full seconds with T or space
    const d19 = (try parseChangeDate(alloc, "2026-02-21T14:30:45")) orelse return error.TestUnexpectedResult;
    defer alloc.free(d19.shooting_date);
    try testing.expectEqualStrings("2026-02-21 14:30:45", d19.shooting_date);

    const d_space = (try parseChangeDate(alloc, "2026-02-21 08:05:09")) orelse return error.TestUnexpectedResult;
    defer alloc.free(d_space.shooting_date);
    try testing.expectEqualStrings("2026-02-21 08:05:09", d_space.shooting_date);

    // Invalid inputs rejected
    try testing.expect((try parseChangeDate(alloc, "2026-02-21")) == null);
    try testing.expect((try parseChangeDate(alloc, "2026-02-21T14:30:")) == null);
    try testing.expect((try parseChangeDate(alloc, "2026/02/21T14:30")) == null);
    try testing.expect((try parseChangeDate(alloc, "xxxx-02-21T14:30")) == null);
}


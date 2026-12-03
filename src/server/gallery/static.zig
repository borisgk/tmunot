const std = @import("std");
const db = @import("../../db.zig");
const server = @import("../../server.zig");
const processor = @import("../../processor.zig");
const config_mod = @import("../../config.zig");
const storage = @import("../../storage.zig");

extern "c" fn time(t: ?*i64) i64;
pub fn serveStaticFile(allocator: std.mem.Allocator, req: *std.http.Server.Request, io: std.Io, is_authenticated: bool, username: ?[]const u8, config: config_mod.Config) !bool {
    _ = allocator; // kept for API compatibility; we use a local arena below
    const target = req.head.target;

    if (std.mem.startsWith(u8, target, "/thumbnails/") or std.mem.startsWith(u8, target, "/previews/") or std.mem.startsWith(u8, target, "/hover_previews/")) {
        // Use a fresh per-request arena so concurrent requests don't share the same allocator
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        if (!is_authenticated) {
            try req.respond("Unauthorized", .{ .status = .unauthorized });
            return true;
        }

        // Decode URL encoding (e.g. %20 -> space) and strip any cache-busting query string (?v=...)
        const decoded_full = try server.decodeUrl(alloc, target);
        const decoded_target = if (std.mem.indexOfScalar(u8, decoded_full, '?')) |q_idx|
            decoded_full[0..q_idx]
        else
            decoded_full;

        var type_segment: []const u8 = undefined;
        var suffix: []const u8 = undefined;
        if (std.mem.startsWith(u8, decoded_target, "/thumbnails/")) {
            type_segment = "thumbnails";
            suffix = decoded_target[12..];
        } else if (std.mem.startsWith(u8, decoded_target, "/hover_previews/")) {
            type_segment = "hover_previews";
            suffix = decoded_target[16..];
        } else {
            type_segment = "previews";
            suffix = decoded_target[10..];
        }

        // Suffix is "<uuid>.<ext>". Extract uuid (everything before the dot)
        const dot_idx = std.mem.indexOfScalar(u8, suffix, '.') orelse {
            try req.respond("Bad Request", .{ .status = .bad_request });
            return true;
        };
        const uuid = suffix[0..dot_idx];

        // Shield DB from polling: if the job is active in registry, return 404 immediately
        if (try processor.getActiveJob(uuid, alloc)) |_| {
            try req.respond("Not Found", .{ .status = .not_found });
            return true;
        }

        // Retrieve properties from DB — query only the authenticated user's database
        if (username == null) {
            try req.respond("Unauthorized", .{ .status = .unauthorized });
            return true;
        }
        const loc = try db.getPhotoLocationForUser(username.?, uuid, alloc);
        if (loc == null) {
            try req.respond("Not Found", .{ .status = .not_found });
            return true;
        }

        // Parse conditional & Range headers
        var if_none_match: ?[]const u8 = null;
        var range_str: ?[]const u8 = null;
        var header_it = req.iterateHeaders();
        while (header_it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) {
                if_none_match = std.mem.trim(u8, header.value, " \"");
            } else if (std.ascii.eqlIgnoreCase(header.name, "range")) {
                range_str = header.value;
            }
        }

        const l = loc.?;
        const is_video = storage.isVideoExtension(l.extension);
        const is_hover = std.mem.eql(u8, type_segment, "hover_previews");
        const is_thumb = std.mem.eql(u8, type_segment, "thumbnails");
        const is_preview = std.mem.eql(u8, type_segment, "previews");

        // Resolve file with new sharded cache first, transparently falling back to legacy date-mirrored paths.
        const OpenedMedia = struct {
            file: std.Io.File,
            mime_type: []const u8,
        };

        const videoMime = struct {
            fn forExt(ext: []const u8) []const u8 {
                if (std.ascii.eqlIgnoreCase(ext, "mov")) return "video/quicktime";
                if (std.ascii.eqlIgnoreCase(ext, "webm")) return "video/webm";
                if (std.ascii.eqlIgnoreCase(ext, "avi")) return "video/x-msvideo";
                return "video/mp4";
            }
        }.forExt;

        const opened: OpenedMedia = blk: {
            const cwd = std.Io.Dir.cwd();
            if (is_thumb) {
                const cache_path = try storage.cacheThumbPath(alloc, config, uuid);
                if (cwd.openFile(io, cache_path, .{})) |f| {
                    break :blk .{ .file = f, .mime_type = "image/jpeg" };
                } else |_| {}

                const leg_path = try storage.legacyThumbPath(alloc, config, l.username, l.year, l.month, uuid, l.extension);
                if (cwd.openFile(io, leg_path, .{})) |f| {
                    const mime: []const u8 = if (!is_video and std.ascii.eqlIgnoreCase(l.extension, "png")) "image/png" else "image/jpeg";
                    break :blk .{ .file = f, .mime_type = mime };
                } else |_| {}
            } else if (is_hover) {
                const cache_path = try storage.cacheHoverPath(alloc, config, uuid);
                if (cwd.openFile(io, cache_path, .{})) |f| {
                    break :blk .{ .file = f, .mime_type = "video/mp4" };
                } else |_| {}

                const leg_path = try storage.legacyHoverPath(alloc, config, l.username, l.year, l.month, uuid);
                if (cwd.openFile(io, leg_path, .{})) |f| {
                    break :blk .{ .file = f, .mime_type = "video/mp4" };
                } else |_| {}

                if (is_video) {
                    const orig_path = try storage.resolveOriginalPath(alloc, config, l.username, l.year, l.month, uuid, l.extension, l.storage_path);
                    if (cwd.openFile(io, orig_path, .{})) |f| {
                        break :blk .{ .file = f, .mime_type = videoMime(l.extension) };
                    } else |_| {}
                }
            } else if (is_preview) {
                if (is_video) {
                    const orig_path = try storage.resolveOriginalPath(alloc, config, l.username, l.year, l.month, uuid, l.extension, l.storage_path);
                    if (cwd.openFile(io, orig_path, .{})) |f| {
                        break :blk .{ .file = f, .mime_type = videoMime(l.extension) };
                    } else |_| {}
                } else {
                    const cache_path = try storage.cachePreviewPath(alloc, config, uuid);
                    if (cwd.openFile(io, cache_path, .{})) |f| {
                        break :blk .{ .file = f, .mime_type = "image/jpeg" };
                    } else |_| {}

                    const leg_path = try storage.legacyPreviewPath(alloc, config, l.username, l.year, l.month, uuid, l.extension);
                    if (cwd.openFile(io, leg_path, .{})) |f| {
                        const mime: []const u8 = if (std.ascii.eqlIgnoreCase(l.extension, "png")) "image/png" else "image/jpeg";
                        break :blk .{ .file = f, .mime_type = mime };
                    } else |_| {}
                }
            }

            try req.respond("Not Found", .{ .status = .not_found });
            return true;
        };
        var file = opened.file;
        defer file.close(io);
        const mime_type = opened.mime_type;

        const stat = file.stat(io) catch {
            try req.respond("Internal Error", .{ .status = .internal_server_error });
            return true;
        };

        // Include mtime & size in ETag so regenerated previews/thumbnails automatically invalidate cache
        const etag_inner = try std.fmt.allocPrint(alloc, "{s}-{d}-{d}", .{ uuid, stat.mtime.toSeconds(), stat.size });
        const etag_val = try std.fmt.allocPrint(alloc, "\"{s}\"", .{etag_inner});

        if (if_none_match) |etag| {
            var clean_etag = etag;
            if (std.mem.startsWith(u8, clean_etag, "W/") or std.mem.startsWith(u8, clean_etag, "w/")) {
                clean_etag = clean_etag[2..];
            }
            clean_etag = std.mem.trim(u8, clean_etag, " \"");

            if (std.mem.eql(u8, clean_etag, etag_inner)) {
                try req.respond("", .{
                    .status = .not_modified,
                    .extra_headers = &.{
                        .{ .name = "Cache-Control", .value = "public, max-age=31536000, immutable" },
                        .{ .name = "ETag", .value = etag_val },
                    },
                });
                return true;
            }
        }

        var start_byte: u64 = 0;
        var end_byte: u64 = if (stat.size > 0) stat.size - 1 else 0;
        var is_partial = false;

        if (range_str) |r| {
            if (std.mem.startsWith(u8, r, "bytes=")) {
                const range_val = r[6..];
                var dash_idx: usize = range_val.len;
                if (std.mem.indexOfScalar(u8, range_val, '-')) |idx| {
                    dash_idx = idx;
                }
                if (dash_idx < range_val.len) {
                    const start_str = range_val[0..dash_idx];
                    const end_str = range_val[dash_idx + 1 ..];
                    if (start_str.len > 0) {
                        start_byte = std.fmt.parseInt(u64, start_str, 10) catch 0;
                        is_partial = true;
                    }
                    if (end_str.len > 0) {
                        end_byte = std.fmt.parseInt(u64, end_str, 10) catch (if (stat.size > 0) stat.size - 1 else 0);
                        is_partial = true;
                    }
                }
            }
        }

        if (stat.size > 0) {
            if (start_byte > end_byte or start_byte >= stat.size) {
                try req.respond("Requested Range Not Satisfiable", .{
                    .status = .range_not_satisfiable,
                    .extra_headers = &.{
                        .{ .name = "Content-Range", .value = try std.fmt.allocPrint(alloc, "bytes */{d}", .{stat.size}) },
                    },
                });
                return true;
            }
            if (end_byte >= stat.size) {
                end_byte = stat.size - 1;
            }
        } else {
            is_partial = false;
        }

        const content_length = if (stat.size == 0) 0 else (end_byte - start_byte + 1);
        const status: std.http.Status = if (is_partial) .partial_content else .ok;

        var extra_headers_buf: [5]std.http.Header = undefined;
        var extra_headers_count: usize = 0;
        
        extra_headers_buf[extra_headers_count] = .{ .name = "Content-Type", .value = mime_type }; extra_headers_count += 1;
        extra_headers_buf[extra_headers_count] = .{ .name = "Cache-Control", .value = "public, max-age=31536000, immutable" }; extra_headers_count += 1;
        extra_headers_buf[extra_headers_count] = .{ .name = "ETag", .value = etag_val }; extra_headers_count += 1;
        extra_headers_buf[extra_headers_count] = .{ .name = "Accept-Ranges", .value = "bytes" }; extra_headers_count += 1;

        if (is_partial) {
            const content_range = try std.fmt.allocPrint(alloc, "bytes {d}-{d}/{d}", .{ start_byte, end_byte, stat.size });
            extra_headers_buf[extra_headers_count] = .{ .name = "Content-Range", .value = content_range }; extra_headers_count += 1;
        }

        var send_buffer: [8192]u8 = undefined;
        var response = req.respondStreaming(&send_buffer, .{
            .content_length = content_length,
            .respond_options = .{
                .status = status,
                .extra_headers = extra_headers_buf[0..extra_headers_count],
            },
        }) catch {
            std.debug.print("Failed to initiate streaming response\n", .{});
            return true;
        };

        var chunk_buf: [65536]u8 = undefined;
        var bytes_left: u64 = content_length;
        var current_offset: u64 = start_byte;
        
        while (bytes_left > 0) {
            const to_read = @min(bytes_left, chunk_buf.len);
            const read_amt = file.readPositionalAll(io, chunk_buf[0..to_read], current_offset) catch |err| {
                std.debug.print("Failed to read file chunk: {}\n", .{err});
                break;
            };
            if (read_amt == 0) break;
            response.writer.writeAll(chunk_buf[0..read_amt]) catch break;
            bytes_left -= read_amt;
            current_offset += read_amt;
        }

        if (bytes_left == 0) {
            response.end() catch |err| {
                std.debug.print("Failed to end streaming response: {}\n", .{err});
            };
        }
        return true;
    }

    if (req.head.method == .GET and std.mem.startsWith(u8, target, "/avatars/")) {
        if (!is_authenticated) {
            try req.respond("Unauthorized", .{ .status = .unauthorized });
            return true;
        }
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        
        const filename = try server.decodeUrl(alloc, target[9..]);
        // Sanitize: strip path components to prevent directory traversal (e.g. ../../jwt_secret.bin)
        const safe_filename = std.fs.path.basename(filename);
        if (safe_filename.len == 0) {
            try req.respond("Bad Request", .{ .status = .bad_request });
            return true;
        }
        const file_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ config.avatars_dir, safe_filename });
        
        var file = std.Io.Dir.cwd().openFile(io, file_path, .{}) catch {
            try req.respond("Not Found", .{ .status = .not_found });
            return true;
        };
        defer file.close(io);

        const stat = file.stat(io) catch {
            try req.respond("Internal Error", .{ .status = .internal_server_error });
            return true;
        };

        const etag_inner = try std.fmt.allocPrint(alloc, "av-{s}-{d}-{d}", .{ safe_filename, stat.mtime.toSeconds(), stat.size });
        const etag_val = try std.fmt.allocPrint(alloc, "\"{s}\"", .{etag_inner});
        var av_hdr = req.iterateHeaders();
        while (av_hdr.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "if-none-match")) {
                const clean = std.mem.trim(u8, h.value, " \"");
                if (std.mem.eql(u8, clean, etag_inner)) {
                    try req.respond("", .{
                        .status = .not_modified,
                        .extra_headers = &.{
                            .{ .name = "Cache-Control", .value = "public, max-age=3600, must-revalidate" },
                            .{ .name = "ETag", .value = etag_val },
                        },
                    });
                    return true;
                }
            }
        }

        var mime_type: []const u8 = "image/jpeg";
        if (std.mem.endsWith(u8, safe_filename, ".png")) mime_type = "image/png"
        else if (std.mem.endsWith(u8, safe_filename, ".webp")) mime_type = "image/webp";

        var send_buffer: [8192]u8 = undefined;
        var response = req.respondStreaming(&send_buffer, .{
            .content_length = stat.size,
            .respond_options = .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = mime_type },
                    .{ .name = "Cache-Control", .value = "public, max-age=3600, must-revalidate" },
                    .{ .name = "ETag", .value = etag_val },
                },
            },
        }) catch return true;

        var file_reader = file.reader(io, &.{});
        var chunk_buf: [65536]u8 = undefined;
        var bytes_left: u64 = stat.size;
        while (bytes_left > 0) {
            const to_read = @min(bytes_left, chunk_buf.len);
            const read_amt = file_reader.interface.readSliceShort(chunk_buf[0..to_read]) catch break;
            if (read_amt == 0) break;
            response.writer.writeAll(chunk_buf[0..read_amt]) catch break;
            bytes_left -= read_amt;
        }
        response.end() catch {};
        return true;
    }

    if (std.mem.startsWith(u8, target, "/fonts/")) {
        const font_name = target[7..];
        if (std.mem.eql(u8, font_name, "RobotoFlex-VariableFont.woff2")) {
            try req.respond(@embedFile("../../fonts/RobotoFlex-VariableFont.woff2"), .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "font/woff2" },
                    .{ .name = "Cache-Control", .value = "public, max-age=31536000, immutable" },
                },
            });
            return true;
        }
    }

    if (req.head.method == .GET) {
        if (std.mem.eql(u8, target, "/js/core.js")) {
            try req.respond(@embedFile("../../core.js"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/javascript" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/js/gallery.js")) {
            try req.respond(@embedFile("../../gallery.js"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/javascript" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/js/upload.js")) {
            try req.respond(@embedFile("../../upload.js"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/javascript" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/js/users.js")) {
            try req.respond(@embedFile("../../users.js"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/javascript" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/js/stats.js")) {
            try req.respond(@embedFile("../../stats.js"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/javascript" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/css/styles.css")) {
            try req.respond(@embedFile("../../styles.css"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "text/css" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/css/upload.css")) {
            try req.respond(@embedFile("../../upload.css"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "text/css" }, .{ .name = "Cache-Control", .value = "no-cache" } },
            });
            return true;
        }
        if (std.mem.eql(u8, target, "/favicon.ico")) {
            try req.respond(@embedFile("../../favicon.ico"), .{
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "image/x-icon" }, .{ .name = "Cache-Control", .value = "public, max-age=86400" } },
            });
            return true;
        }
    }

    return false;
}

const std = @import("std");
const db = @import("../../db.zig");
const templates = @import("templates.zig");

pub const SLAB_SIZE: usize = 48;
pub const INITIAL_HYDRATED_PHOTOS: usize = 48;
pub const MAX_SLAB_LIMIT: usize = 200;

fn monthAbbrev(month: []const u8) []const u8 {
    if (std.mem.eql(u8, month, "01")) return "Jan";
    if (std.mem.eql(u8, month, "02")) return "Feb";
    if (std.mem.eql(u8, month, "03")) return "Mar";
    if (std.mem.eql(u8, month, "04")) return "Apr";
    if (std.mem.eql(u8, month, "05")) return "May";
    if (std.mem.eql(u8, month, "06")) return "Jun";
    if (std.mem.eql(u8, month, "07")) return "Jul";
    if (std.mem.eql(u8, month, "08")) return "Aug";
    if (std.mem.eql(u8, month, "09")) return "Sep";
    if (std.mem.eql(u8, month, "10")) return "Oct";
    if (std.mem.eql(u8, month, "11")) return "Nov";
    if (std.mem.eql(u8, month, "12")) return "Dec";
    return "";
}

fn formatMonthRange(buf: []u8, newest_month: []const u8, oldest_month: []const u8) []const u8 {
    const a = monthAbbrev(oldest_month);
    const b = monthAbbrev(newest_month);
    if (a.len == 0 and b.len == 0) return "";
    if (a.len == 0) return b;
    if (b.len == 0 or std.mem.eql(u8, a, b)) return a;
    return std.fmt.bufPrint(buf, "{s} – {s}", .{ a, b }) catch a;
}

pub fn sliceSlabPhotos(
    photos: []const db.PhotoRecord,
    year_filter: ?[]const u8,
    start_uuid: ?[]const u8,
    offset: usize,
    limit: usize,
) []const db.PhotoRecord {
    if (photos.len == 0 or limit == 0) return photos[0..0];

    const clamped_limit = @min(limit, MAX_SLAB_LIMIT);
    var start_idx: usize = @min(offset, photos.len);

    if (start_uuid) |su| {
        if (su.len > 0) {
            for (photos, 0..) |p, i| {
                if (std.mem.eql(u8, p.uuid, su)) {
                    start_idx = i;
                    break;
                }
            }
        }
    }

    if (start_idx >= photos.len) return photos[0..0];

    const max_end = @min(start_idx + clamped_limit, photos.len);
    const active_year: ?[]const u8 = if (year_filter) |yf|
        if (yf.len == 0 or std.mem.eql(u8, yf, "all")) null else yf
    else
        null;

    if (active_year) |ay| {
        var end = start_idx;
        while (end < max_end) : (end += 1) {
            const ym = templates.getDisplayYearMonth(photos[end]);
            if (!std.mem.eql(u8, ym.year, ay)) break;
        }
        return photos[start_idx..end];
    }

    return photos[start_idx..max_end];
}

pub fn renderPhotoGrid(writer: anytype, photos: []const db.PhotoRecord) !void {
    var hydrated_so_far: usize = 0;
    var i: usize = 0;

    while (i < photos.len) {
        const year = templates.getDisplayYearMonth(photos[i]).year;
        var year_end = i + 1;
        while (year_end < photos.len and std.mem.eql(u8, templates.getDisplayYearMonth(photos[year_end]).year, year)) {
            year_end += 1;
        }

        const year_count = year_end - i;
        try writer.print(
            \\<section class="year-section" data-year="{s}" data-count="{d}">
            \\<h2 class="year-delimiter">{s}</h2>
            \\<div class="gallery year-gallery">
            \\
        , .{ year, year_count, year });

        var slab_idx: usize = 0;
        var pos = i;
        while (pos < year_end) : (slab_idx += 1) {
            const slab_end = @min(pos + SLAB_SIZE, year_end);
            const slab_photos = photos[pos..slab_end];

            var ratio_sum: f64 = 0.0;
            for (slab_photos) |r| {
                ratio_sum += templates.cardRatio(r);
            }

            var month_buf: [24]u8 = undefined;
            const first_m = templates.getDisplayYearMonth(slab_photos[0]).month;
            const last_m = templates.getDisplayYearMonth(slab_photos[slab_photos.len - 1]).month;
            const months = formatMonthRange(&month_buf, first_m, last_m);

            const hydrate = hydrated_so_far < INITIAL_HYDRATED_PHOTOS;
            if (hydrate) {
                try writer.print(
                    \\<div class="slab hydrated" data-slab="{s}:{d}" data-year="{s}" data-start="{s}" data-offset="{d}" data-count="{d}" data-months="{s}" style="--ratio-sum: {d:.4};">
                    \\
                , .{ year, slab_idx, year, slab_photos[0].uuid, pos, slab_photos.len, months, ratio_sum });

                for (slab_photos, 0..) |r, local_idx| {
                    try templates.renderMediaCard(writer, r, pos + local_idx);
                }
                try writer.writeAll("</div>\n");
                hydrated_so_far += slab_photos.len;
            } else {
                try writer.print(
                    \\<div class="slab" data-slab="{s}:{d}" data-year="{s}" data-start="{s}" data-offset="{d}" data-count="{d}" data-months="{s}" style="--ratio-sum: {d:.4};"></div>
                    \\
                , .{ year, slab_idx, year, slab_photos[0].uuid, pos, slab_photos.len, months, ratio_sum });
            }

            pos = slab_end;
        }

        try templates.renderGallerySpacer(writer);
        try writer.writeAll("</div>\n</section>\n");
        i = year_end;
    }
}

pub fn generateSlabHtml(
    allocator: std.mem.Allocator,
    username: []const u8,
    year_filter: ?[]const u8,
    album_uuid: ?[]const u8,
    start_uuid: ?[]const u8,
    offset: usize,
    limit: usize,
) ![]u8 {
    _ = allocator;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    const photos = if (album_uuid) |au|
        try db.getAlbumPhotos(username, au, alloc)
    else
        try db.getUserPhotosFiltered(username, year_filter, alloc);

    const slab = sliceSlabPhotos(photos, year_filter, start_uuid, offset, limit);
    for (slab, 0..) |r, idx| {
        // Use idx >= 12 so dynamically hydrated off-fold slabs always use loading="lazy"
        try templates.renderMediaCard(writer, r, 100 + idx);
    }

    return try aw.toOwnedSlice();
}

pub fn generateGalleryHtml(
    allocator: std.mem.Allocator,
    username: []const u8,
    thumbnail_height: i32,
    year_filter: ?[]const u8,
    grid_only: bool,
) ![]u8 {
    _ = allocator;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    const photos = try db.getUserPhotosFiltered(username, year_filter, alloc);

    if (grid_only) {
        try renderPhotoGrid(writer, photos);
        return try aw.toOwnedSlice();
    }

    try writer.writeAll(templates.gallery_head_start);
    try templates.renderDynamicStyle(writer, thumbnail_height);

    if (photos.len > 0) {
        const first_photo = photos[0];
        try templates.renderPreloadTag(writer, first_photo.uuid, first_photo.version);
    }

    try templates.writeTemplateWithReadOnly(writer, templates.gallery_body_top);

    const years_list = try db.getUserPhotoYears(username, alloc);
    try templates.renderFilterSelect(writer, years_list, year_filter);

    const user_opt = try db.getUser(username, alloc);
    const is_admin = if (user_opt) |u| u.is_admin else false;
    const avatar_ext = if (user_opt) |u| u.avatar_ext else null;

    try templates.renderLogout(writer, is_admin, username, avatar_ext);
    try templates.renderSelectionActions(writer);

    try writer.writeAll(templates.gallery_header_end);
    try writer.writeAll(templates.gallery_main_start);

    try renderPhotoGrid(writer, photos);

    try writer.writeAll(templates.gallery_lightbox);
    try templates.renderSharedModals(writer);
    try writer.writeAll(templates.gallery_footer);

    return try aw.toOwnedSlice();
}

pub fn generateAlbumsHtml(allocator: std.mem.Allocator, username: []const u8) ![]u8 {
    _ = allocator;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    const albums = try db.getAlbums(username, alloc);

    try writer.writeAll(templates.albums_head_start);

    if (albums.len > 0) {
        const first_album = albums[0];
        if (first_album.cover_photo_uuid) |cover_uuid| {
            try writer.print(
                \\    <link rel="preload" as="image" href="/thumbnails/{s}.jpg" fetchpriority="high">
                \\
            , .{cover_uuid});
        }
    }

    try templates.writeTemplateWithReadOnly(writer, templates.albums_body_top);

    const user_opt = try db.getUser(username, alloc);
    const is_admin = if (user_opt) |u| u.is_admin else false;
    const avatar_ext = if (user_opt) |u| u.avatar_ext else null;

    try templates.renderLogout(writer, is_admin, username, avatar_ext);

    try writer.writeAll(templates.gallery_header_end);
    try writer.writeAll(templates.albums_main_start);

    if (albums.len == 0) {
        try templates.renderAlbumEmpty(writer);
    } else {
        for (albums, 0..) |a, idx| {
            try templates.renderAlbumCard(writer, a.uuid, a.name, a.photo_count, a.description, a.cover_photo_uuid, a.cover_photo_extension, idx);
        }
    }

    try writer.writeAll(templates.albums_footer);

    return try aw.toOwnedSlice();
}

pub fn generateAlbumDetailHtml(allocator: std.mem.Allocator, username: []const u8, album_uuid: []const u8, thumbnail_height: i32) !?[]u8 {
    _ = allocator;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const album_record = try db.getAlbum(username, album_uuid, alloc);
    const album = album_record orelse return null;

    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    const photos = try db.getAlbumPhotos(username, album_uuid, alloc);

    try writer.writeAll(templates.album_detail_head_start);
    try templates.writeEscapedHtml(writer, album.name);
    try writer.writeAll(templates.album_detail_head_end);

    try templates.renderDynamicStyle(writer, thumbnail_height);

    if (photos.len > 0) {
        const first_photo = photos[0];
        try templates.renderPreloadTag(writer, first_photo.uuid, first_photo.version);
    }

    try templates.writeTemplateWithReadOnly(writer, templates.album_detail_body_top);
    try templates.writeEscapedHtml(writer, album.name);
    try writer.writeAll(templates.album_detail_body_title_end);

    const user_opt = try db.getUser(username, alloc);
    const is_admin = if (user_opt) |u| u.is_admin else false;
    const avatar_ext = if (user_opt) |u| u.avatar_ext else null;

    try templates.renderLogout(writer, is_admin, username, avatar_ext);
    try templates.renderSelectionActions(writer);

    try writer.writeAll(templates.album_detail_main_start);
    try templates.writeEscapedHtml(writer, album.name);
    try writer.writeAll(templates.album_detail_desc_start);

    if (album.description) |desc| {
        try templates.writeEscapedHtml(writer, desc);
    }

    try writer.writeAll(templates.album_detail_desc_end_pre);
    try templates.writeEscapedHtml(writer, album_uuid);
    try writer.writeAll(templates.album_detail_desc_end_post);

    if (photos.len == 0) {
        try templates.renderAlbumPhotosEmpty(writer);
    } else {
        try renderPhotoGrid(writer, photos);
    }

    try writer.writeAll(templates.gallery_lightbox);
    try templates.renderSharedModals(writer);
    try writer.writeAll("    <a href=\"/upload?album=");
    try templates.writeEscapedHtml(writer, album_uuid);
    try writer.writeAll("\" class=\"md-fab\" title=\"Upload to Album\" aria-label=\"Upload to Album\">+</a>\n");
    try writer.writeAll(templates.album_detail_footer);

    return try aw.toOwnedSlice();
}

pub fn generateLoginHtml(allocator: std.mem.Allocator, csrf_token: []const u8, error_message: []const u8) ![]u8 {
    _ = allocator;
    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    try templates.renderLoginHtml(writer, csrf_token, error_message);

    return try aw.toOwnedSlice();
}

pub const UploadAlbumTarget = templates.UploadAlbumTarget;

pub fn generateUploadHtml(allocator: std.mem.Allocator, album: ?UploadAlbumTarget) ![]u8 {
    _ = allocator;
    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    try templates.renderUploadHtml(writer, album);

    return try aw.toOwnedSlice();
}

pub fn generateUsersHtml(allocator: std.mem.Allocator) ![]u8 {
    _ = allocator;
    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    try templates.renderUsersHtml(writer);

    return try aw.toOwnedSlice();
}

pub fn generateAdminStatsHtml(allocator: std.mem.Allocator) ![]u8 {
    _ = allocator;
    var aw = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;

    try templates.renderAdminStatsHtml(writer);

    return try aw.toOwnedSlice();
}

fn makeTestPhoto(uuid: []const u8, date: []const u8, w: i32, h: i32) db.PhotoRecord {
    return .{
        .uuid = uuid,
        .filename = "test.jpg",
        .extension = "jpg",
        .username = "alice",
        .year = date[0..4],
        .month = date[5..7],
        .day = date[8..10],
        .upload_date = date,
        .shooting_date = date,
        .width = w,
        .height = h,
        .version = 0,
    };
}

test "sliceSlabPhotos cursor lookup, year boundary, and deleted fallback" {
    const testing = std.testing;
    const records = [_]db.PhotoRecord{
        makeTestPhoto("u1", "2026-06-10 10:00:00", 1200, 800),
        makeTestPhoto("u2", "2026-05-10 10:00:00", 800, 1200),
        makeTestPhoto("u3", "2025-11-10 10:00:00", 1600, 900),
        makeTestPhoto("u4", "2025-09-10 10:00:00", 1000, 1000),
    };

    // Cursor lookup hits exact item and respects year boundary
    const s1 = sliceSlabPhotos(&records, "2026", "u1", 0, 48);
    try testing.expectEqual(@as(usize, 2), s1.len);
    try testing.expectEqualStrings("u1", s1[0].uuid);
    try testing.expectEqualStrings("u2", s1[1].uuid);

    // Cursor lookup works even if offset drifted
    const s2 = sliceSlabPhotos(&records, "2025", "u3", 0, 48);
    try testing.expectEqual(@as(usize, 2), s2.len);
    try testing.expectEqualStrings("u3", s2[0].uuid);
    try testing.expectEqualStrings("u4", s2[1].uuid);

    // Fallback to offset if start UUID was deleted
    const s3 = sliceSlabPhotos(&records, "2025", "deleted-uuid", 2, 1);
    try testing.expectEqual(@as(usize, 1), s3.len);
    try testing.expectEqualStrings("u3", s3[0].uuid);
}

test "renderPhotoGrid hydrates initial slab and emits geometric shells for rest" {
    const testing = std.testing;
    var records: [60]db.PhotoRecord = undefined;
    var uuid_bufs: [60][8]u8 = undefined;
    for (0..60) |idx| {
        const uuid = std.fmt.bufPrint(&uuid_bufs[idx], "id-{d:0>4}", .{idx}) catch unreachable;
        const date = if (idx < 50) "2026-06-01 00:00:00" else "2025-04-01 00:00:00";
        records[idx] = makeTestPhoto(uuid, date, 1200, 800);
    }

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try renderPhotoGrid(&aw.writer, &records);
    const html = aw.written();

    // First slab (48 items) is hydrated; second 2026 slab (2 items) and 2025 slab (10 items) are empty shells
    try testing.expect(std.mem.indexOf(u8, html, "class=\"slab hydrated\" data-slab=\"2026:0\"") != null);
    try testing.expect(std.mem.indexOf(u8, html, "class=\"slab\" data-slab=\"2026:1\" data-year=\"2026\" data-start=\"id-0048\"") != null);
    try testing.expect(std.mem.indexOf(u8, html, "class=\"slab\" data-slab=\"2025:0\" data-year=\"2025\" data-start=\"id-0050\"") != null);
    // Card 0 rendered inline, card 48 NOT rendered inline
    try testing.expect(std.mem.indexOf(u8, html, "data-uuid=\"id-0000\"") != null);
    try testing.expect(std.mem.indexOf(u8, html, "data-uuid=\"id-0048\"") == null);
}

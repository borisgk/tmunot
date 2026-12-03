const std = @import("std");
const testing = std.testing;
const core = @import("core.zig");
const users = @import("users.zig");
const photos = @import("photos.zig");
const albums = @import("albums.zig");

fn cleanupDir(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
}

fn freePhotoSlice(allocator: std.mem.Allocator, list: []photos.PhotoRecord) void {
    for (list) |*p| p.deinit(allocator);
    allocator.free(list);
}

fn freeAlbumRecord(allocator: std.mem.Allocator, a: albums.AlbumRecord) void {
    allocator.free(a.uuid);
    allocator.free(a.username);
    allocator.free(a.name);
    if (a.description) |d| allocator.free(d);
    if (a.cover_photo_uuid) |c| allocator.free(c);
    if (a.cover_photo_extension) |e| allocator.free(e);
    allocator.free(a.created_at);
    allocator.free(a.updated_at);
}

test "zembed users store CRUD, WAL replay, and snapshot reload" {
    const allocator = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/tmunot_zembed_test_users";
    cleanupDir(io, dir);
    defer cleanupDir(io, dir);

    // 1. Create, update, delete users
    try users.initUsersDb(allocator, io, dir);
    try users.insertUser("alice", "hash1", "Alice", true, null);
    try users.insertUser("bob", "hash2", "Bob", false, "jpg");
    try testing.expectError(error.UserAlreadyExists, users.insertUser("alice", "x", "x", false, null));

    try users.updateUser("alice", "hash1_new", "Alice Smith", null, "png");
    try users.updateUser("bob", null, null, null, ""); // clear avatar_ext

    {
        var alice = (try users.getUser("alice", allocator)).?;
        defer alice.deinit(allocator);
        try testing.expectEqualStrings("hash1_new", alice.password_hash);
        try testing.expectEqualStrings("Alice Smith", alice.real_name);
        try testing.expect(alice.is_admin);
        try testing.expectEqualStrings("png", alice.avatar_ext.?);
    }

    try users.deleteUser("bob");
    try testing.expect((try users.getUser("bob", allocator)) == null);

    // 2. Shutdown (flushes snapshot) and reload from disk
    users.deinitUsersDb();
    try users.initUsersDb(allocator, io, dir);
    defer users.deinitUsersDb();

    const all = try users.getUsers(allocator);
    defer {
        for (all) |*u| u.deinit(allocator);
        allocator.free(all);
    }
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqualStrings("alice", all[0].username);
    try testing.expectEqualStrings("Alice Smith", all[0].real_name);
    try testing.expectEqualStrings("png", all[0].avatar_ext.?);
}

test "zembed photos, EXIF, video metadata, albums, cascades, and WAL crash replay" {
    const allocator = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/tmunot_zembed_test_media";
    cleanupDir(io, dir);
    defer cleanupDir(io, dir);

    try core.init(allocator, io, dir);

    // Insert photos across two years
    try photos.insertPhoto(.{
        .uuid = "p-old",
        .username = "alice",
        .filename = "old.jpg",
        .extension = "jpg",
        .year = "2024",
        .month = "05",
        .day = "10",
        .shooting_date = "2024-05-10 12:00:00",
        .upload_date = "2026-01-01 00:00:00",
        .width = 800,
        .height = 600,
    });
    try photos.insertPhoto(.{
        .uuid = "p-new",
        .username = "alice",
        .filename = "new.mp4",
        .extension = "mp4",
        .year = "2026",
        .month = "11",
        .day = "28",
        .shooting_date = null,
        .upload_date = "2026-11-28 02:00:00",
        .width = null,
        .height = null,
    });
    try photos.updatePhotoDimensions("alice", "p-new", 1920, 1080);

    // Sparse EXIF + video metadata
    try photos.insertPhotoExif("alice", .{
        .uuid = "p-old",
        .Make = "Fujifilm",
        .Model = "X-T5",
        .FNumber = "f/2.0",
    });
    try photos.insertVideoMetadata("alice", .{
        .uuid = "p-new",
        .codec_name = "h264",
        .duration = "12.5",
    });

    // Verify sorting (DESC), year filtering, and distinct years
    {
        const all_photos = try photos.getUserPhotos("alice", allocator);
        defer freePhotoSlice(allocator, all_photos);
        try testing.expectEqual(@as(usize, 2), all_photos.len);
        try testing.expectEqualStrings("p-new", all_photos[0].uuid);
        try testing.expectEqual(@as(?i32, 1920), all_photos[0].width);
        try testing.expectEqualStrings("p-old", all_photos[1].uuid);

        const only_2024 = try photos.getUserPhotosFiltered("alice", "2024", allocator);
        defer freePhotoSlice(allocator, only_2024);
        try testing.expectEqual(@as(usize, 1), only_2024.len);
        try testing.expectEqualStrings("p-old", only_2024[0].uuid);

        const years = try photos.getUserPhotoYears("alice", allocator);
        defer {
            for (years) |y| allocator.free(y);
            allocator.free(years);
        }
        try testing.expectEqual(@as(usize, 2), years.len);
        try testing.expectEqualStrings("2026", years[0]);
        try testing.expectEqualStrings("2024", years[1]);
    }

    // Albums + deduplicated insertAlbumPhoto + auto-cover
    try albums.insertAlbum(.{
        .uuid = "alb-1",
        .username = "alice",
        .name = "Trips",
        .description = "Favorites",
        .cover_photo_uuid = null,
        .cover_photo_extension = null,
        .photo_count = 0,
        .created_at = "2026-11-28 01:00:00",
        .updated_at = "2026-11-28 01:00:00",
    });
    try albums.insertAlbumPhoto("alice", .{ .album_uuid = "alb-1", .photo_uuid = "p-old", .added_at = "2026-11-28 01:01:00" });
    try albums.insertAlbumPhoto("alice", .{ .album_uuid = "alb-1", .photo_uuid = "p-old", .added_at = "2026-11-28 01:02:00" }); // duplicate ignored
    try albums.insertAlbumPhoto("alice", .{ .album_uuid = "alb-1", .photo_uuid = "p-new", .added_at = "2026-11-28 01:03:00" });

    {
        const alb = (try albums.getAlbum("alice", "alb-1", allocator)).?;
        defer freeAlbumRecord(allocator, alb);
        try testing.expectEqual(@as(i32, 2), alb.photo_count);
        try testing.expectEqualStrings("p-old", alb.cover_photo_uuid.?);
        try testing.expectEqualStrings("jpg", alb.cover_photo_extension.?);

        // Album photos are sorted chronologically ASC (oldest first)
        const alb_photos = try albums.getAlbumPhotos("alice", "alb-1", allocator);
        defer freePhotoSlice(allocator, alb_photos);
        try testing.expectEqual(@as(usize, 2), alb_photos.len);
        try testing.expectEqualStrings("p-old", alb_photos[0].uuid);
        try testing.expectEqualStrings("p-new", alb_photos[1].uuid);
    }

    // Update date + storage_path + sha256 on p-new
    try photos.updatePhotoDate("alice", "p-new", "2025", "03", "15", "2025-03-15 09:30:00", "alice/2025/03/20250315_093000_new_p-new.mp4");
    try photos.updatePhotoStorageMeta("alice", "p-new", null, "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567");
    {
        const d = (try photos.getPhotoDate("alice", "p-new", allocator)).?;
        defer allocator.free(d);
        try testing.expectEqualStrings("2025-03-15 09:30:00", d);

        var dup_match = (try photos.findPhotoBySha256("alice", "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567", allocator)).?;
        defer dup_match.deinit(allocator);
        try testing.expectEqualStrings("p-new", dup_match.uuid);
        try testing.expectEqualStrings("alice/2025/03/20250315_093000_new_p-new.mp4", dup_match.storage_path.?);
    }

    // Delete p-old -> must cascade EXIF, album_photos link, and clear album cover_photo_uuid
    try photos.deletePhoto("alice", "p-old");

    // Simulate ungraceful crash (NO snapshot flush on close!) -> verify WAL replay recovers everything
    core.deinitWithFlush(false);

    try core.init(allocator, io, dir);
    defer core.deinit();

    try testing.expect((try photos.getPhotoLocationForUser("alice", "p-old", allocator)) == null);
    try testing.expect((try photos.getPhotoExif("alice", "p-old", allocator)) == null);

    {
        const loc = (try photos.getPhotoLocation("p-new", allocator)).?;
        defer loc.deinit(allocator);
        try testing.expectEqualStrings("alice", loc.username);
        try testing.expectEqualStrings("2025", loc.year);
        try testing.expectEqualStrings("03", loc.month);
        try testing.expectEqualStrings("mp4", loc.extension);
        try testing.expectEqualStrings("alice/2025/03/20250315_093000_new_p-new.mp4", loc.storage_path.?);
    }

    {
        var vm = (try photos.getVideoMetadata("alice", "p-new", allocator)).?;
        defer vm.deinit(allocator);
        try testing.expectEqualStrings("h264", vm.codec_name.?);
        try testing.expectEqualStrings("12.5", vm.duration.?);
    }

    {
        const alb = (try albums.getAlbum("alice", "alb-1", allocator)).?;
        defer freeAlbumRecord(allocator, alb);
        try testing.expectEqual(@as(i32, 1), alb.photo_count);
        try testing.expect(alb.cover_photo_uuid == null);
        try testing.expect(alb.cover_photo_extension == null);
    }

    // Delete album and verify snapshot flush + reload
    try albums.deleteAlbum("alice", "alb-1");
    core.deinit();

    try core.init(allocator, io, dir);
    const remaining_albums = try albums.getAlbums("alice", allocator);
    defer {
        for (remaining_albums) |a| freeAlbumRecord(allocator, a);
        allocator.free(remaining_albums);
    }
    try testing.expectEqual(@as(usize, 0), remaining_albums.len);
}

test "externalized photo_exif, camera_model backfill, compact snapshot, and delete cleanup" {
    const allocator = testing.allocator;
    const io = testing.io;
    const storage = @import("../storage.zig");

    const root_dir = "/tmp/tmunot_exif_ext_test";
    const db_dir = root_dir ++ "/db";
    const cache_dir = root_dir ++ "/cache";
    std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

    try std.Io.Dir.cwd().createDirPath(io, db_dir);
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);

    // 1. Seed a legacy DB (without cache_dir) so photo_exif lands in bob.snap.json
    try core.init(allocator, io, db_dir);
    try photos.insertPhoto(.{
        .uuid = "abcd1234-0000-7000-8000-000000000001",
        .username = "bob",
        .filename = "IMG_001.jpg",
        .extension = "jpg",
        .year = "2026",
        .month = "02",
        .day = "21",
        .shooting_date = "2026-02-21 10:00:00",
        .upload_date = "2026-02-21 10:01:00",
        .width = 1920,
        .height = 1080,
    });
    try photos.insertPhotoExif("bob", .{
        .uuid = "abcd1234-0000-7000-8000-000000000001",
        .Make = "Google",
        .Model = "Pixel 9a",
        .ISOSpeedRatings = "100",
    });
    core.deinit();

    // 2. Reopen WITH cache_dir enabled -> legacy photo_exif auto-externalizes & backfills camera_model
    try core.init(allocator, io, db_dir);
    defer core.deinit();
    try core.setRuntimeOptions(cache_dir, false);

    // Trigger load + migration
    const list = try photos.getUserPhotos("bob", allocator);
    defer {
        for (list) |*p| @constCast(p).deinit(allocator);
        allocator.free(list);
    }
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("bob", list[0].username);
    try testing.expectEqualStrings("Pixel 9a", list[0].camera_model.?);

    // Sharded EXIF file exists and is readable via getPhotoExif
    const exif_path = try storage.cacheExifPathFromDir(allocator, cache_dir, "abcd1234-0000-7000-8000-000000000001");
    defer allocator.free(exif_path);
    try testing.expect(storage.fileExists(io, exif_path));

    var ex = (try photos.getPhotoExif("bob", "abcd1234-0000-7000-8000-000000000001", allocator)).?;
    defer ex.deinit(allocator);
    try testing.expectEqualStrings("Google", ex.Make.?);
    try testing.expectEqualStrings("100", ex.ISOSpeedRatings.?);

    // Compact snapshot on disk omits photo_exif, redundant username, and version=0
    {
        var f = try std.Io.Dir.cwd().openFile(io, db_dir ++ "/bob.snap.json", .{});
        defer f.close(io);
        var buf: [1024]u8 = undefined;
        var r = f.reader(io, &buf);
        const snap_bytes = try r.interface.allocRemaining(allocator, .limited(64 * 1024));
        defer allocator.free(snap_bytes);
        try testing.expect(std.mem.indexOf(u8, snap_bytes, "\"photo_exif\"") == null);
        try testing.expect(std.mem.indexOf(u8, snap_bytes, "\"username\":\"bob\"") == null);
        try testing.expect(std.mem.indexOf(u8, snap_bytes, "\"version\":0") == null);
        try testing.expect(std.mem.indexOf(u8, snap_bytes, "\"camera_model\":\"Pixel 9a\"") != null);
    }

    // Deleting photo unlinks externalized EXIF file
    try photos.deletePhoto("bob", "abcd1234-0000-7000-8000-000000000001");
    try testing.expect(!storage.fileExists(io, exif_path));
    try testing.expect((try photos.getPhotoExif("bob", "abcd1234-0000-7000-8000-000000000001", allocator)) == null);

    // Video replacement updates extension, storage_path, and version while preserving original sha256
    try photos.insertPhoto(.{
        .uuid = "abcd1234-0000-7000-8000-000000000002",
        .username = "bob",
        .filename = "CLIP_001.mov",
        .extension = "mov",
        .year = "2026",
        .month = "02",
        .day = "21",
        .shooting_date = "2026-02-21 11:00:00",
        .upload_date = "2026-02-21 11:01:00",
        .width = 1920,
        .height = 1080,
        .storage_path = "bob/2026/02/20260221_110000_CLIP_001_abcd1234.mov",
        .sha256 = "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567",
    });
    try photos.updatePhotoVideoReplacement(
        "bob",
        "abcd1234-0000-7000-8000-000000000002",
        "mp4",
        "bob/2026/02/20260221_110000_CLIP_001_abcd1234.mp4",
        1920,
        1080,
        1700000001,
    );
    const v_list = try photos.getUserPhotos("bob", allocator);
    defer {
        for (v_list) |*p| @constCast(p).deinit(allocator);
        allocator.free(v_list);
    }
    try testing.expectEqual(@as(usize, 1), v_list.len);
    try testing.expectEqualStrings("mp4", v_list[0].extension);
    try testing.expectEqualStrings("bob/2026/02/20260221_110000_CLIP_001_abcd1234.mp4", v_list[0].storage_path.?);
    try testing.expectEqualStrings("deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567", v_list[0].sha256.?);
    try testing.expectEqual(@as(i64, 1700000001), v_list[0].version);
}

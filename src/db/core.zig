const std = @import("std");
const zembed = @import("zembed");
const photos_mod = @import("photos.zig");
const albums_mod = @import("albums.zig");
const storage = @import("../storage.zig");

extern "c" fn time(t: ?*i64) i64;

pub const COL_PHOTOS: u16 = 1;
pub const COL_PHOTO_EXIF: u16 = 2;
pub const COL_VIDEO_META: u16 = 3;
pub const COL_ALBUMS: u16 = 4;
pub const COL_ALBUM_PHOTOS: u16 = 5;

const MAX_SNAPSHOT_BYTES: usize = 256 * 1024 * 1024;

pub const AlbumPhotoKeyPayload = struct {
    album_uuid: []const u8,
    photo_uuid: []const u8,
};

const UserSnapshot = struct {
    version: u32 = 1,
    photos: []const photos_mod.PhotoRecord = &.{},
    photo_exif: []const photos_mod.PhotoExifRecord = &.{},
    video_metadata: []const photos_mod.VideoMetadataRecord = &.{},
    albums: []const albums_mod.StoredAlbumRecord = &.{},
    album_photos: []const albums_mod.AlbumPhotoRecord = &.{},
};

pub const UserStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    username: []u8,
    snapshot_path: []u8,
    wal_path: []u8,
    engine: zembed.Engine,

    photos: zembed.Table(photos_mod.PhotoRecord, .{ .primary_key = "uuid", .auto_increment = false }),
    photo_exif: zembed.Table(photos_mod.PhotoExifRecord, .{ .primary_key = "uuid", .auto_increment = false }),
    video_metadata: zembed.Table(photos_mod.VideoMetadataRecord, .{ .primary_key = "uuid", .auto_increment = false }),
    albums: zembed.Table(albums_mod.StoredAlbumRecord, .{ .primary_key = "uuid", .auto_increment = false }),
    album_photos: zembed.Table(albums_mod.StoredAlbumPhoto, .{ .primary_key = "key", .auto_increment = false }),

    // Secondary in-memory indexes for O(1) album counts, album photo lists, and photo delete cascades.
    album_to_photos: std.StringHashMap(std.StringHashMap(void)),
    photo_to_albums: std.StringHashMap(std.StringHashMap(void)),
    last_snap_mtime_ns: i96 = 0,
    last_snap_size: u64 = 0,
    last_write_time: i64 = 0,
    first_dirty_time: i64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, db_dir: []const u8, username: []const u8) !*UserStore {
        const username_dup = try allocator.dupe(u8, username);
        errdefer allocator.free(username_dup);

        const snapshot_path = try std.fmt.allocPrint(allocator, "{s}/{s}.snap.json", .{ db_dir, username });
        errdefer allocator.free(snapshot_path);

        const wal_path = try std.fmt.allocPrint(allocator, "{s}/{s}.wal", .{ db_dir, username });
        errdefer allocator.free(wal_path);

        const store = try allocator.create(UserStore);
        errdefer allocator.destroy(store);

        store.* = .{
            .allocator = allocator,
            .io = io,
            .username = username_dup,
            .snapshot_path = snapshot_path,
            .wal_path = wal_path,
            .engine = zembed.Engine.init(allocator, io, .{
                .snapshot_path = snapshot_path,
                .wal_path = wal_path,
                .max_wal_records = 500,
                .max_wal_bytes = 512 * 1024,
                .durability = .deferred_sync,
            }),
            .photos = zembed.Table(photos_mod.PhotoRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(allocator),
            .photo_exif = zembed.Table(photos_mod.PhotoExifRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(allocator),
            .video_metadata = zembed.Table(photos_mod.VideoMetadataRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(allocator),
            .albums = zembed.Table(albums_mod.StoredAlbumRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(allocator),
            .album_photos = zembed.Table(albums_mod.StoredAlbumPhoto, .{ .primary_key = "key", .auto_increment = false }).init(allocator),
            .album_to_photos = std.StringHashMap(std.StringHashMap(void)).init(allocator),
            .photo_to_albums = std.StringHashMap(std.StringHashMap(void)).init(allocator),
        };
        errdefer store.deinitTablesOnly();

        try store.loadFromDisk();
        return store;
    }

    fn deinitSecondaryIndex(allocator: std.mem.Allocator, index: *std.StringHashMap(std.StringHashMap(void))) void {
        var outer_it = index.iterator();
        while (outer_it.next()) |outer_entry| {
            var inner_it = outer_entry.value_ptr.keyIterator();
            while (inner_it.next()) |inner_key| {
                allocator.free(inner_key.*);
            }
            outer_entry.value_ptr.deinit();
            allocator.free(outer_entry.key_ptr.*);
        }
        index.deinit();
    }

    fn deinitTablesOnly(self: *UserStore) void {
        deinitSecondaryIndex(self.allocator, &self.album_to_photos);
        deinitSecondaryIndex(self.allocator, &self.photo_to_albums);
        self.album_photos.deinit();
        self.albums.deinit();
        self.video_metadata.deinit();
        self.photo_exif.deinit();
        self.photos.deinit();
    }

    pub fn deinit(self: *UserStore, flush_on_close: bool) void {
        if (flush_on_close) {
            self.engine.writeLock();
            if (self.engine.wal) |*w| {
                if (w.uncompacted_records > 0) {
                    self.flushSnapshotLocked() catch |err| {
                        std.debug.print("Failed to flush snapshot for user '{s}': {}\n", .{ self.username, err });
                    };
                }
            }
            self.engine.writeUnlock();
        }

        self.deinitTablesOnly();
        const alloc = self.allocator;
        alloc.free(self.username);
        alloc.free(self.snapshot_path);
        alloc.free(self.wal_path);
        alloc.destroy(self);
    }

    fn addIndexEdge(
        allocator: std.mem.Allocator,
        index: *std.StringHashMap(std.StringHashMap(void)),
        outer_key: []const u8,
        inner_key: []const u8,
    ) !void {
        if (index.getPtr(outer_key)) |inner_map| {
            if (!inner_map.contains(inner_key)) {
                const inner_dup = try allocator.dupe(u8, inner_key);
                errdefer allocator.free(inner_dup);
                try inner_map.put(inner_dup, {});
            }
        } else {
            const outer_dup = try allocator.dupe(u8, outer_key);
            errdefer allocator.free(outer_dup);

            var inner_map = std.StringHashMap(void).init(allocator);
            errdefer {
                var it = inner_map.keyIterator();
                while (it.next()) |k| allocator.free(k.*);
                inner_map.deinit();
            }

            const inner_dup = try allocator.dupe(u8, inner_key);
            errdefer allocator.free(inner_dup);
            try inner_map.put(inner_dup, {});
            try index.put(outer_dup, inner_map);
        }
    }

    fn removeIndexEdge(
        allocator: std.mem.Allocator,
        index: *std.StringHashMap(std.StringHashMap(void)),
        outer_key: []const u8,
        inner_key: []const u8,
    ) void {
        if (index.getPtr(outer_key)) |inner_map| {
            if (inner_map.fetchRemove(inner_key)) |removed| {
                allocator.free(removed.key);
            }
            if (inner_map.count() == 0) {
                if (index.fetchRemove(outer_key)) |outer_removed| {
                    var m = outer_removed.value;
                    m.deinit();
                    allocator.free(outer_removed.key);
                }
            }
        }
    }

    fn indexAlbumPhoto(self: *UserStore, album_uuid: []const u8, photo_uuid: []const u8) !void {
        try addIndexEdge(self.allocator, &self.album_to_photos, album_uuid, photo_uuid);
        errdefer removeIndexEdge(self.allocator, &self.album_to_photos, album_uuid, photo_uuid);
        try addIndexEdge(self.allocator, &self.photo_to_albums, photo_uuid, album_uuid);
    }

    fn unindexAlbumPhoto(self: *UserStore, album_uuid: []const u8, photo_uuid: []const u8) void {
        removeIndexEdge(self.allocator, &self.album_to_photos, album_uuid, photo_uuid);
        removeIndexEdge(self.allocator, &self.photo_to_albums, photo_uuid, album_uuid);
    }

    fn removeAllLinksForPhoto(self: *UserStore, photo_uuid: []const u8) void {
        if (self.photo_to_albums.fetchRemove(photo_uuid)) |removed| {
            var album_set = removed.value;
            defer {
                var it = album_set.keyIterator();
                while (it.next()) |k| self.allocator.free(k.*);
                album_set.deinit();
                self.allocator.free(removed.key);
            }

            var key_buf: [128]u8 = undefined;
            var it = album_set.keyIterator();
            while (it.next()) |album_key_ptr| {
                const album_uuid = album_key_ptr.*;
                removeIndexEdge(self.allocator, &self.album_to_photos, album_uuid, photo_uuid);

                if (std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ album_uuid, photo_uuid })) |composite| {
                    _ = self.album_photos.delete(composite);
                } else |_| {
                    if (std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ album_uuid, photo_uuid })) |composite| {
                        defer self.allocator.free(composite);
                        _ = self.album_photos.delete(composite);
                    } else |_| {}
                }
            }
        }
    }

    fn removeAllLinksForAlbum(self: *UserStore, album_uuid: []const u8) void {
        if (self.album_to_photos.fetchRemove(album_uuid)) |removed| {
            var photo_set = removed.value;
            defer {
                var it = photo_set.keyIterator();
                while (it.next()) |k| self.allocator.free(k.*);
                photo_set.deinit();
                self.allocator.free(removed.key);
            }

            var key_buf: [128]u8 = undefined;
            var it = photo_set.keyIterator();
            while (it.next()) |photo_key_ptr| {
                const photo_uuid = photo_key_ptr.*;
                removeIndexEdge(self.allocator, &self.photo_to_albums, photo_uuid, album_uuid);

                if (std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ album_uuid, photo_uuid })) |composite| {
                    _ = self.album_photos.delete(composite);
                } else |_| {
                    if (std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ album_uuid, photo_uuid })) |composite| {
                        defer self.allocator.free(composite);
                        _ = self.album_photos.delete(composite);
                    } else |_| {}
                }
            }
        }
    }

    fn loadFromDisk(self: *UserStore) !void {
        if (try self.engine.loadSnapshot(MAX_SNAPSHOT_BYTES)) |snap_bytes| {
            defer self.allocator.free(snap_bytes);

            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const parsed = try std.json.parseFromSlice(UserSnapshot, a, snap_bytes, .{
                .ignore_unknown_fields = true,
            });

            for (parsed.value.photos) |p_raw| {
                var p = p_raw;
                if (p.username.len == 0) p.username = self.username;
                _ = try self.photos.insert(p);
            }
            for (parsed.value.photo_exif) |e| {
                _ = try self.photo_exif.insert(e);
            }
            for (parsed.value.video_metadata) |v| {
                _ = try self.video_metadata.insert(v);
            }
            for (parsed.value.albums) |alb_raw| {
                var alb = alb_raw;
                if (alb.username.len == 0) alb.username = self.username;
                _ = try self.albums.insert(alb);
            }
            for (parsed.value.album_photos) |ap| {
                const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ ap.album_uuid, ap.photo_uuid });
                _ = try self.album_photos.insert(.{
                    .key = key,
                    .album_uuid = ap.album_uuid,
                    .photo_uuid = ap.photo_uuid,
                    .added_at = ap.added_at,
                });
                try self.indexAlbumPhoto(ap.album_uuid, ap.photo_uuid);
            }
            if (std.Io.Dir.cwd().statFile(self.io, self.snapshot_path, .{})) |st| {
                self.last_snap_mtime_ns = st.mtime.nanoseconds;
                self.last_snap_size = st.size;
            } else |_| {}
        }

        const replayed = try zembed.WalReader.replay(self.allocator, self.io, self.wal_path, self, applyWalRecord);
        if (self.engine.wal) |*w| {
            w.uncompacted_records = replayed;
            if (replayed > 0) {
                const now = time(null);
                self.first_dirty_time = now;
                self.last_write_time = now;
            }
        }
        if (self.engine.shouldCompact()) {
            try self.flushSnapshotLocked();
        }

        // One-time automatic migration: externalize legacy in-snapshot photo_exif into sharded cache files
        // and backfill PhotoRecord.camera_model so <user>.snap.json stays compact (~75% smaller).
        if (global_cache_dir) |cache_dir| {
            if (!global_read_only and self.photo_exif.count() > 0) {
                self.externalizeLegacyExifLocked(cache_dir) catch |err| {
                    std.debug.print("[zembed] warning: failed to externalize legacy EXIF for '{s}': {}\n", .{ self.username, err });
                };
            }
        }
    }

    fn externalizeLegacyExifLocked(self: *UserStore, cache_dir: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var migrated: usize = 0;
        var ex_it = self.photo_exif.valueIterator();
        while (ex_it.next()) |ex_ptr| {
            const ex = ex_ptr.*;
            const exif_path = try storage.cacheExifPathFromDir(a, cache_dir, ex.uuid);
            if (!storage.fileExists(self.io, exif_path)) {
                var aw: std.Io.Writer.Allocating = .init(a);
                try std.json.Stringify.value(ex, .{ .emit_null_optional_fields = false }, &aw.writer);
                try storage.writeFileAtomic(a, self.io, exif_path, aw.written());
            }

            if (ex.Model) |raw_model| {
                const trimmed = std.mem.trim(u8, raw_model, " \t\r\n\x00");
                if (trimmed.len > 0) {
                    if (self.photos.getPtr(ex.uuid)) |photo_ptr| {
                        if (photo_ptr.camera_model == null) {
                            photo_ptr.camera_model = try self.allocator.dupe(u8, trimmed);
                        }
                    }
                }
            }
            migrated += 1;
        }

        self.photo_exif.deinit();
        self.photo_exif = zembed.Table(photos_mod.PhotoExifRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(self.allocator);

        try self.flushSnapshotLocked();
        std.debug.print("[zembed] externalized {d} legacy photo_exif record(s) for '{s}' into cache\n", .{ migrated, self.username });
    }

    /// Hot-reloads this user's in-memory tables from `<username>.snap.json` if the file
    /// on disk has changed (mtime or size). Used in read_only mirror mode so rsync updates
    /// become visible immediately without restarting the server.
    pub fn reloadFromSnapshotIfChanged(self: *UserStore) bool {
        const st = std.Io.Dir.cwd().statFile(self.io, self.snapshot_path, .{}) catch return false;
        if (st.mtime.nanoseconds == self.last_snap_mtime_ns and st.size == self.last_snap_size) {
            return false;
        }

        const snap_bytes = (self.engine.loadSnapshot(MAX_SNAPSHOT_BYTES) catch |err| {
            std.debug.print("[zembed] mirror reload failed to read {s}: {}\n", .{ self.snapshot_path, err });
            return false;
        }) orelse return false;
        defer self.allocator.free(snap_bytes);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const parsed = std.json.parseFromSlice(UserSnapshot, a, snap_bytes, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.print("[zembed] mirror reload failed to parse {s}: {}\n", .{ self.snapshot_path, err });
            return false;
        };

        self.engine.writeLock();
        defer self.engine.writeUnlock();

        self.deinitTablesOnly();
        self.photos = zembed.Table(photos_mod.PhotoRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(self.allocator);
        self.photo_exif = zembed.Table(photos_mod.PhotoExifRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(self.allocator);
        self.video_metadata = zembed.Table(photos_mod.VideoMetadataRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(self.allocator);
        self.albums = zembed.Table(albums_mod.StoredAlbumRecord, .{ .primary_key = "uuid", .auto_increment = false }).init(self.allocator);
        self.album_photos = zembed.Table(albums_mod.StoredAlbumPhoto, .{ .primary_key = "key", .auto_increment = false }).init(self.allocator);
        self.album_to_photos = std.StringHashMap(std.StringHashMap(void)).init(self.allocator);
        self.photo_to_albums = std.StringHashMap(std.StringHashMap(void)).init(self.allocator);

        for (parsed.value.photos) |p_raw| {
            var p = p_raw;
            if (p.username.len == 0) p.username = self.username;
            _ = self.photos.insert(p) catch continue;
        }
        for (parsed.value.photo_exif) |e| {
            _ = self.photo_exif.insert(e) catch continue;
        }
        for (parsed.value.video_metadata) |v| {
            _ = self.video_metadata.insert(v) catch continue;
        }
        for (parsed.value.albums) |alb_raw| {
            var alb = alb_raw;
            if (alb.username.len == 0) alb.username = self.username;
            _ = self.albums.insert(alb) catch continue;
        }
        for (parsed.value.album_photos) |ap| {
            const key = std.fmt.allocPrint(a, "{s}:{s}", .{ ap.album_uuid, ap.photo_uuid }) catch continue;
            _ = self.album_photos.insert(.{
                .key = key,
                .album_uuid = ap.album_uuid,
                .photo_uuid = ap.photo_uuid,
                .added_at = ap.added_at,
            }) catch continue;
            self.indexAlbumPhoto(ap.album_uuid, ap.photo_uuid) catch continue;
        }

        self.last_snap_mtime_ns = st.mtime.nanoseconds;
        self.last_snap_size = st.size;
        std.debug.print("[zembed] hot-reloaded {s}.snap.json ({d} photos, {d} albums)\n", .{
            self.username,
            parsed.value.photos.len,
            parsed.value.albums.len,
        });
        return true;
    }

    pub fn applyWalRecord(self: *UserStore, rec: zembed.WalRecord) !void {
        switch (rec.collection_id) {
            COL_PHOTOS => switch (rec.opcode) {
                .insert, .update => {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const parsed = try std.json.parseFromSlice(photos_mod.PhotoRecord, arena.allocator(), rec.payload, .{
                        .ignore_unknown_fields = true,
                    });
                    _ = try self.photos.insert(parsed.value);
                },
                .delete => {
                    const photo_uuid = rec.payload;
                    _ = self.photos.delete(photo_uuid);
                    _ = self.photo_exif.delete(photo_uuid);
                    _ = self.video_metadata.delete(photo_uuid);
                    self.removeAllLinksForPhoto(photo_uuid);

                    // Cascade ON DELETE SET NULL for album cover_photo_uuid
                    var album_it = self.albums.valueIterator();
                    while (album_it.next()) |album_ptr| {
                        if (album_ptr.cover_photo_uuid) |cover| {
                            if (std.mem.eql(u8, cover, photo_uuid)) {
                                self.allocator.free(cover);
                                album_ptr.cover_photo_uuid = null;
                            }
                        }
                    }
                },
                else => {},
            },
            COL_PHOTO_EXIF => switch (rec.opcode) {
                .insert, .update => {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const parsed = try std.json.parseFromSlice(photos_mod.PhotoExifRecord, arena.allocator(), rec.payload, .{
                        .ignore_unknown_fields = true,
                    });
                    _ = try self.photo_exif.insert(parsed.value);
                },
                .delete => {
                    _ = self.photo_exif.delete(rec.payload);
                },
                else => {},
            },
            COL_VIDEO_META => switch (rec.opcode) {
                .insert, .update => {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const parsed = try std.json.parseFromSlice(photos_mod.VideoMetadataRecord, arena.allocator(), rec.payload, .{
                        .ignore_unknown_fields = true,
                    });
                    _ = try self.video_metadata.insert(parsed.value);
                },
                .delete => {
                    _ = self.video_metadata.delete(rec.payload);
                },
                else => {},
            },
            COL_ALBUMS => switch (rec.opcode) {
                .insert, .update => {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const parsed = try std.json.parseFromSlice(albums_mod.StoredAlbumRecord, arena.allocator(), rec.payload, .{
                        .ignore_unknown_fields = true,
                    });
                    _ = try self.albums.insert(parsed.value);
                },
                .delete => {
                    const album_uuid = rec.payload;
                    _ = self.albums.delete(album_uuid);
                    self.removeAllLinksForAlbum(album_uuid);
                },
                else => {},
            },
            COL_ALBUM_PHOTOS => switch (rec.opcode) {
                .insert => {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const a = arena.allocator();

                    const parsed = try std.json.parseFromSlice(albums_mod.AlbumPhotoRecord, a, rec.payload, .{
                        .ignore_unknown_fields = true,
                    });
                    const ap = parsed.value;
                    const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ ap.album_uuid, ap.photo_uuid });

                    if (!self.album_photos.contains(key)) {
                        _ = try self.album_photos.insert(.{
                            .key = key,
                            .album_uuid = ap.album_uuid,
                            .photo_uuid = ap.photo_uuid,
                            .added_at = ap.added_at,
                        });
                        try self.indexAlbumPhoto(ap.album_uuid, ap.photo_uuid);
                    }

                    // Auto-set cover photo if album currently has no cover
                    if (self.albums.getPtr(ap.album_uuid)) |album_ptr| {
                        if (album_ptr.cover_photo_uuid == null) {
                            album_ptr.cover_photo_uuid = try self.allocator.dupe(u8, ap.photo_uuid);
                        }
                    }
                },
                .delete => {
                    var arena = std.heap.ArenaAllocator.init(self.allocator);
                    defer arena.deinit();
                    const a = arena.allocator();

                    const parsed = try std.json.parseFromSlice(AlbumPhotoKeyPayload, a, rec.payload, .{
                        .ignore_unknown_fields = true,
                    });
                    const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ parsed.value.album_uuid, parsed.value.photo_uuid });
                    _ = self.album_photos.delete(key);
                    self.unindexAlbumPhoto(parsed.value.album_uuid, parsed.value.photo_uuid);
                },
                else => {},
            },
            else => {},
        }
    }

    pub fn flushSnapshotLocked(self: *UserStore) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const CompactPhoto = struct {
            uuid: []const u8,
            username: ?[]const u8 = null,
            filename: []const u8,
            extension: []const u8,
            year: []const u8,
            month: []const u8,
            day: []const u8,
            shooting_date: ?[]const u8 = null,
            upload_date: []const u8,
            width: ?i32 = null,
            height: ?i32 = null,
            version: ?i64 = null,
            storage_path: ?[]const u8 = null,
            sha256: ?[]const u8 = null,
            camera_model: ?[]const u8 = null,
        };

        const CompactAlbum = struct {
            uuid: []const u8,
            username: ?[]const u8 = null,
            name: []const u8,
            description: ?[]const u8 = null,
            cover_photo_uuid: ?[]const u8 = null,
            created_at: []const u8,
            updated_at: []const u8,
        };

        const CompactSnapshot = struct {
            version: u32 = 1,
            photos: []const CompactPhoto = &.{},
            photo_exif: ?[]const photos_mod.PhotoExifRecord = null,
            video_metadata: []const photos_mod.VideoMetadataRecord = &.{},
            albums: []const CompactAlbum = &.{},
            album_photos: []const albums_mod.AlbumPhotoRecord = &.{},
        };

        var photos_list = std.ArrayList(CompactPhoto).empty;
        var p_it = self.photos.valueIterator();
        while (p_it.next()) |v| {
            try photos_list.append(a, .{
                .uuid = v.uuid,
                .username = if (std.mem.eql(u8, v.username, self.username)) null else v.username,
                .filename = v.filename,
                .extension = v.extension,
                .year = v.year,
                .month = v.month,
                .day = v.day,
                .shooting_date = v.shooting_date,
                .upload_date = v.upload_date,
                .width = v.width,
                .height = v.height,
                .version = if (v.version == 0) null else v.version,
                .storage_path = v.storage_path,
                .sha256 = v.sha256,
                .camera_model = v.camera_model,
            });
        }

        var exif_list = std.ArrayList(photos_mod.PhotoExifRecord).empty;
        var e_it = self.photo_exif.valueIterator();
        while (e_it.next()) |v| try exif_list.append(a, v.*);

        var video_list = std.ArrayList(photos_mod.VideoMetadataRecord).empty;
        var v_it = self.video_metadata.valueIterator();
        while (v_it.next()) |v| try video_list.append(a, v.*);

        var albums_list = std.ArrayList(CompactAlbum).empty;
        var a_it = self.albums.valueIterator();
        while (a_it.next()) |v| {
            try albums_list.append(a, .{
                .uuid = v.uuid,
                .username = if (std.mem.eql(u8, v.username, self.username)) null else v.username,
                .name = v.name,
                .description = v.description,
                .cover_photo_uuid = v.cover_photo_uuid,
                .created_at = v.created_at,
                .updated_at = v.updated_at,
            });
        }

        var ap_list = std.ArrayList(albums_mod.AlbumPhotoRecord).empty;
        var ap_it = self.album_photos.valueIterator();
        while (ap_it.next()) |v| {
            try ap_list.append(a, .{
                .album_uuid = v.album_uuid,
                .photo_uuid = v.photo_uuid,
                .added_at = v.added_at,
            });
        }

        // Deterministic ordering makes rsync rolling-checksum deltas tiny (~1-2 KB per new photo).
        std.mem.sort(CompactPhoto, photos_list.items, {}, struct {
            fn lessThan(_: void, lhs: CompactPhoto, rhs: CompactPhoto) bool {
                return std.mem.order(u8, lhs.uuid, rhs.uuid) == .lt;
            }
        }.lessThan);
        std.mem.sort(photos_mod.PhotoExifRecord, exif_list.items, {}, struct {
            fn lessThan(_: void, lhs: photos_mod.PhotoExifRecord, rhs: photos_mod.PhotoExifRecord) bool {
                return std.mem.order(u8, lhs.uuid, rhs.uuid) == .lt;
            }
        }.lessThan);
        std.mem.sort(photos_mod.VideoMetadataRecord, video_list.items, {}, struct {
            fn lessThan(_: void, lhs: photos_mod.VideoMetadataRecord, rhs: photos_mod.VideoMetadataRecord) bool {
                return std.mem.order(u8, lhs.uuid, rhs.uuid) == .lt;
            }
        }.lessThan);
        std.mem.sort(CompactAlbum, albums_list.items, {}, struct {
            fn lessThan(_: void, lhs: CompactAlbum, rhs: CompactAlbum) bool {
                return std.mem.order(u8, lhs.uuid, rhs.uuid) == .lt;
            }
        }.lessThan);
        std.mem.sort(albums_mod.AlbumPhotoRecord, ap_list.items, {}, struct {
            fn lessThan(_: void, lhs: albums_mod.AlbumPhotoRecord, rhs: albums_mod.AlbumPhotoRecord) bool {
                const a_ord = std.mem.order(u8, lhs.album_uuid, rhs.album_uuid);
                if (a_ord != .eq) return a_ord == .lt;
                return std.mem.order(u8, lhs.photo_uuid, rhs.photo_uuid) == .lt;
            }
        }.lessThan);

        const snap = CompactSnapshot{
            .version = 1,
            .photos = photos_list.items,
            .photo_exif = if (exif_list.items.len > 0) exif_list.items else null,
            .video_metadata = video_list.items,
            .albums = albums_list.items,
            .album_photos = ap_list.items,
        };

        var aw: std.Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(snap, .{ .emit_null_optional_fields = false }, &aw.writer);
        try self.engine.saveSnapshot(aw.written());
        self.first_dirty_time = 0;
        self.last_write_time = 0;
    }

    pub fn commitWalAndApplyLocked(self: *UserStore, collection_id: u16, opcode: zembed.Opcode, payload: []const u8) !void {
        try self.engine.writeWal(collection_id, opcode, payload);
        try self.applyWalRecord(.{
            .collection_id = collection_id,
            .opcode = opcode,
            .payload = payload,
        });
        const now = time(null);
        if (self.first_dirty_time == 0) self.first_dirty_time = now;
        self.last_write_time = now;
        if (self.engine.shouldCompact()) {
            try self.flushSnapshotLocked();
        }
    }

    pub fn albumPhotoCountLocked(self: *const UserStore, album_uuid: []const u8) i32 {
        if (self.album_to_photos.get(album_uuid)) |photo_set| {
            return @intCast(photo_set.count());
        }
        return 0;
    }
};

pub var registry_mutex: std.Io.Mutex = .init;
pub var user_stores: std.StringHashMap(*UserStore) = undefined;
pub var global_io: ?std.Io = null;
pub var global_allocator: std.mem.Allocator = undefined;
pub var global_db_dir: []const u8 = undefined;
pub var global_cache_dir: ?[]u8 = null;
pub var global_read_only: bool = false;

pub fn setRuntimeOptions(cache_dir: []const u8, read_only: bool) !void {
    const io = global_io orelse return error.DbNotInitialized;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);

    if (global_cache_dir) |old| global_allocator.free(old);
    global_cache_dir = try global_allocator.dupe(u8, cache_dir);
    global_read_only = read_only;
}

pub fn init(allocator: std.mem.Allocator, io: std.Io, db_dir: []const u8) !void {
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);

    if (global_io != null) return;
    global_io = io;
    global_allocator = allocator;
    global_db_dir = try allocator.dupe(u8, db_dir);
    user_stores = std.StringHashMap(*UserStore).init(allocator);

    std.Io.Dir.cwd().createDirPath(io, global_db_dir) catch {};
}

pub fn getStore(username: []const u8) !*UserStore {
    const io = global_io orelse return error.DbNotInitialized;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);

    if (user_stores.get(username)) |store| {
        return store;
    }

    const store = try UserStore.init(global_allocator, io, global_db_dir, username);
    errdefer store.deinit(false);

    const key_dup = try global_allocator.dupe(u8, username);
    errdefer global_allocator.free(key_dup);
    try user_stores.put(key_dup, store);

    return store;
}

pub fn flushAllUserStoresIfDirty() usize {
    const io = global_io orelse return 0;

    var stores = std.ArrayList(*UserStore).empty;
    defer stores.deinit(global_allocator);

    registry_mutex.lockUncancelable(io);
    var it = user_stores.valueIterator();
    while (it.next()) |store_ptr| {
        stores.append(global_allocator, store_ptr.*) catch break;
    }
    registry_mutex.unlock(io);

    var flushed: usize = 0;
    for (stores.items) |store| {
        store.engine.writeLock();
        defer store.engine.writeUnlock();

        if (store.engine.wal) |*w| {
            if (w.uncompacted_records > 0) {
                store.flushSnapshotLocked() catch |err| {
                    std.debug.print("[zembed] failed to flush snapshot for '{s}': {}\n", .{ store.username, err });
                    continue;
                };
                std.debug.print("[zembed] flushed {s}.snap.json\n", .{store.username});
                flushed += 1;
            }
        }
    }
    return flushed;
}

pub fn flushAllUserStoresIfIdle(idle_secs: i64, max_dirty_age_secs: i64) usize {
    const io = global_io orelse return 0;
    const now = time(null);

    var stores = std.ArrayList(*UserStore).empty;
    defer stores.deinit(global_allocator);

    registry_mutex.lockUncancelable(io);
    var it = user_stores.valueIterator();
    while (it.next()) |store_ptr| {
        stores.append(global_allocator, store_ptr.*) catch break;
    }
    registry_mutex.unlock(io);

    var flushed: usize = 0;
    for (stores.items) |store| {
        store.engine.writeLock();
        defer store.engine.writeUnlock();

        if (store.engine.wal) |*w| {
            if (w.uncompacted_records > 0) {
                const idle = (store.last_write_time == 0) or ((now - store.last_write_time) >= idle_secs);
                const max_aged = (store.first_dirty_time > 0) and ((now - store.first_dirty_time) >= max_dirty_age_secs);
                if (idle or max_aged) {
                    store.flushSnapshotLocked() catch |err| {
                        std.debug.print("[zembed] failed to flush snapshot for '{s}': {}\n", .{ store.username, err });
                        continue;
                    };
                    std.debug.print("[zembed] flushed {s}.snap.json\n", .{store.username});
                    flushed += 1;
                }
            }
        }
    }
    return flushed;
}

pub fn reloadAllUserStoresIfChanged() usize {
    const io = global_io orelse return 0;

    var stores = std.ArrayList(*UserStore).empty;
    defer stores.deinit(global_allocator);

    registry_mutex.lockUncancelable(io);
    var it = user_stores.valueIterator();
    while (it.next()) |store_ptr| {
        stores.append(global_allocator, store_ptr.*) catch break;
    }
    registry_mutex.unlock(io);

    var reloaded: usize = 0;
    for (stores.items) |store| {
        if (store.reloadFromSnapshotIfChanged()) {
            reloaded += 1;
        }
    }
    return reloaded;
}

pub fn deinit() void {
    deinitWithFlush(true);
}

pub fn deinitWithFlush(flush_on_close: bool) void {
    if (global_io) |io| {
        registry_mutex.lockUncancelable(io);
        defer registry_mutex.unlock(io);

        var it = user_stores.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit(flush_on_close);
            global_allocator.free(entry.key_ptr.*);
        }
        user_stores.deinit();
        global_allocator.free(global_db_dir);
        if (global_cache_dir) |cd| {
            global_allocator.free(cd);
            global_cache_dir = null;
        }
        global_read_only = false;
        global_io = null;
    }
}

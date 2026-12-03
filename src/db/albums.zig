const std = @import("std");
const core = @import("core.zig");
const photos = @import("photos.zig");

pub const AlbumRecord = struct {
    uuid: []const u8,
    username: []const u8,
    name: []const u8,
    description: ?[]const u8,
    cover_photo_uuid: ?[]const u8,
    cover_photo_extension: ?[]const u8,
    photo_count: i32,
    created_at: []const u8,
    updated_at: []const u8,
};

pub const StoredAlbumRecord = struct {
    uuid: []const u8,
    username: []const u8 = "",
    name: []const u8,
    description: ?[]const u8 = null,
    cover_photo_uuid: ?[]const u8 = null,
    created_at: []const u8,
    updated_at: []const u8,

    pub fn clone(self: StoredAlbumRecord, allocator: std.mem.Allocator) !StoredAlbumRecord {
        const uuid = try allocator.dupe(u8, self.uuid);
        errdefer allocator.free(uuid);

        const username = try allocator.dupe(u8, self.username);
        errdefer allocator.free(username);

        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);

        const description = if (self.description) |d| try allocator.dupe(u8, d) else null;
        errdefer if (description) |d| allocator.free(d);

        const cover_photo_uuid = if (self.cover_photo_uuid) |c| try allocator.dupe(u8, c) else null;
        errdefer if (cover_photo_uuid) |c| allocator.free(c);

        const created_at = try allocator.dupe(u8, self.created_at);
        errdefer allocator.free(created_at);

        const updated_at = try allocator.dupe(u8, self.updated_at);

        return .{
            .uuid = uuid,
            .username = username,
            .name = name,
            .description = description,
            .cover_photo_uuid = cover_photo_uuid,
            .created_at = created_at,
            .updated_at = updated_at,
        };
    }

    pub fn deinit(self: *StoredAlbumRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.uuid);
        allocator.free(self.username);
        allocator.free(self.name);
        if (self.description) |d| allocator.free(d);
        if (self.cover_photo_uuid) |c| allocator.free(c);
        allocator.free(self.created_at);
        allocator.free(self.updated_at);
    }
};

pub const AlbumPhotoRecord = struct {
    album_uuid: []const u8,
    photo_uuid: []const u8,
    added_at: []const u8,
};

pub const StoredAlbumPhoto = struct {
    key: []const u8,
    album_uuid: []const u8,
    photo_uuid: []const u8,
    added_at: []const u8,

    pub fn clone(self: StoredAlbumPhoto, allocator: std.mem.Allocator) !StoredAlbumPhoto {
        const key = try allocator.dupe(u8, self.key);
        errdefer allocator.free(key);

        const album_uuid = try allocator.dupe(u8, self.album_uuid);
        errdefer allocator.free(album_uuid);

        const photo_uuid = try allocator.dupe(u8, self.photo_uuid);
        errdefer allocator.free(photo_uuid);

        const added_at = try allocator.dupe(u8, self.added_at);

        return .{
            .key = key,
            .album_uuid = album_uuid,
            .photo_uuid = photo_uuid,
            .added_at = added_at,
        };
    }

    pub fn deinit(self: *StoredAlbumPhoto, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        allocator.free(self.album_uuid);
        allocator.free(self.photo_uuid);
        allocator.free(self.added_at);
    }
};

fn buildAlbumRecordLocked(store: *const core.UserStore, stored: StoredAlbumRecord, allocator: std.mem.Allocator) !AlbumRecord {
    const uuid = try allocator.dupe(u8, stored.uuid);
    errdefer allocator.free(uuid);

    const username = try allocator.dupe(u8, stored.username);
    errdefer allocator.free(username);

    const name = try allocator.dupe(u8, stored.name);
    errdefer allocator.free(name);

    const description = if (stored.description) |d| try allocator.dupe(u8, d) else null;
    errdefer if (description) |d| allocator.free(d);

    const cover_photo_uuid = if (stored.cover_photo_uuid) |c| try allocator.dupe(u8, c) else null;
    errdefer if (cover_photo_uuid) |c| allocator.free(c);

    var cover_photo_extension: ?[]const u8 = null;
    if (stored.cover_photo_uuid) |cover_uuid| {
        if (store.photos.get(cover_uuid)) |cover_photo| {
            cover_photo_extension = try allocator.dupe(u8, cover_photo.extension);
        }
    }
    errdefer if (cover_photo_extension) |ext| allocator.free(ext);

    const created_at = try allocator.dupe(u8, stored.created_at);
    errdefer allocator.free(created_at);

    const updated_at = try allocator.dupe(u8, stored.updated_at);

    return AlbumRecord{
        .uuid = uuid,
        .username = username,
        .name = name,
        .description = description,
        .cover_photo_uuid = cover_photo_uuid,
        .cover_photo_extension = cover_photo_extension,
        .photo_count = store.albumPhotoCountLocked(stored.uuid),
        .created_at = created_at,
        .updated_at = updated_at,
    };
}

pub fn insertAlbum(record: AlbumRecord) !void {
    const store = try core.getStore(record.username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const stored = StoredAlbumRecord{
        .uuid = record.uuid,
        .username = record.username,
        .name = record.name,
        .description = record.description,
        .cover_photo_uuid = record.cover_photo_uuid,
        .created_at = record.created_at,
        .updated_at = record.updated_at,
    };

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(stored, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_ALBUMS, .insert, aw.written());
}

pub fn updateAlbumCover(username: []const u8, album_uuid: []const u8, cover_photo_uuid: []const u8) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.albums.get(album_uuid) orelse return;
    var updated = existing;
    updated.cover_photo_uuid = cover_photo_uuid;

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_ALBUMS, .update, aw.written());
}

pub fn insertAlbumPhoto(username: []const u8, record: AlbumPhotoRecord) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_ALBUM_PHOTOS, .insert, aw.written());
}

pub fn getAlbums(username: []const u8, allocator: std.mem.Allocator) ![]AlbumRecord {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    var list = std.ArrayList(AlbumRecord).empty;
    errdefer {
        for (list.items) |r| {
            allocator.free(r.uuid);
            allocator.free(r.username);
            allocator.free(r.name);
            if (r.description) |desc| allocator.free(desc);
            if (r.cover_photo_uuid) |cover| allocator.free(cover);
            if (r.cover_photo_extension) |ext| allocator.free(ext);
            allocator.free(r.created_at);
            allocator.free(r.updated_at);
        }
        list.deinit(allocator);
    }

    var it = store.albums.valueIterator();
    while (it.next()) |stored| {
        if (!std.mem.eql(u8, stored.username, username)) continue;
        try list.append(allocator, try buildAlbumRecordLocked(store, stored.*, allocator));
    }

    std.mem.sort(AlbumRecord, list.items, {}, struct {
        fn lessThan(_: void, a: AlbumRecord, b: AlbumRecord) bool {
            return std.mem.order(u8, a.created_at, b.created_at) == .gt;
        }
    }.lessThan);

    return try list.toOwnedSlice(allocator);
}

pub fn getAlbum(username: []const u8, album_uuid: []const u8, allocator: std.mem.Allocator) !?AlbumRecord {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    const stored = store.albums.get(album_uuid) orelse return null;
    if (!std.mem.eql(u8, stored.username, username)) return null;

    return try buildAlbumRecordLocked(store, stored, allocator);
}

pub fn getAlbumPhotos(username: []const u8, album_uuid: []const u8, allocator: std.mem.Allocator) ![]photos.PhotoRecord {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    var list = std.ArrayList(photos.PhotoRecord).empty;
    errdefer {
        for (list.items) |*r| r.deinit(allocator);
        list.deinit(allocator);
    }

    if (store.album_to_photos.get(album_uuid)) |photo_set| {
        var it = photo_set.keyIterator();
        while (it.next()) |photo_uuid_ptr| {
            if (store.photos.get(photo_uuid_ptr.*)) |photo| {
                try list.append(allocator, try photo.clone(allocator));
            }
        }
    }

    std.mem.sort(photos.PhotoRecord, list.items, {}, photos.photoOrderAsc);
    return try list.toOwnedSlice(allocator);
}

pub fn deleteAlbum(username: []const u8, album_uuid: []const u8) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    try store.commitWalAndApplyLocked(core.COL_ALBUMS, .delete, album_uuid);
}

pub fn deleteAlbumPhoto(username: []const u8, album_uuid: []const u8, photo_uuid: []const u8) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const payload_struct = core.AlbumPhotoKeyPayload{
        .album_uuid = album_uuid,
        .photo_uuid = photo_uuid,
    };

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(payload_struct, .{}, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_ALBUM_PHOTOS, .delete, aw.written());
}

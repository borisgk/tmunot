const std = @import("std");
const zembed = @import("zembed");

pub const UserRecord = struct {
    username: []const u8,
    password_hash: []const u8,
    real_name: []const u8,
    is_admin: bool,
    avatar_ext: ?[]const u8 = null,

    pub fn clone(self: UserRecord, allocator: std.mem.Allocator) !UserRecord {
        const username = try allocator.dupe(u8, self.username);
        errdefer allocator.free(username);

        const password_hash = try allocator.dupe(u8, self.password_hash);
        errdefer allocator.free(password_hash);

        const real_name = try allocator.dupe(u8, self.real_name);
        errdefer allocator.free(real_name);

        const avatar_ext = if (self.avatar_ext) |ext| try allocator.dupe(u8, ext) else null;

        return .{
            .username = username,
            .password_hash = password_hash,
            .real_name = real_name,
            .is_admin = self.is_admin,
            .avatar_ext = avatar_ext,
        };
    }

    pub fn deinit(self: *UserRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.password_hash);
        allocator.free(self.real_name);
        if (self.avatar_ext) |ext| allocator.free(ext);
    }
};

const COL_USERS: u16 = 1;
const MAX_SNAPSHOT_BYTES: usize = 64 * 1024 * 1024;

const UsersSnapshot = struct {
    version: u32 = 1,
    users: []const UserRecord = &.{},
};

const UsersStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    snapshot_path: []u8,
    wal_path: []u8,
    engine: zembed.Engine,
    users: zembed.Table(UserRecord, .{ .primary_key = "username", .auto_increment = false }),
    last_snap_mtime_ns: i96 = 0,
    last_snap_size: u64 = 0,

    fn init(allocator: std.mem.Allocator, io: std.Io, db_dir: []const u8) !*UsersStore {
        std.Io.Dir.cwd().createDirPath(io, db_dir) catch {};

        const snapshot_path = try std.fmt.allocPrint(allocator, "{s}/users.snap.json", .{db_dir});
        errdefer allocator.free(snapshot_path);

        const wal_path = try std.fmt.allocPrint(allocator, "{s}/users.wal", .{db_dir});
        errdefer allocator.free(wal_path);

        const store = try allocator.create(UsersStore);
        errdefer allocator.destroy(store);

        store.* = .{
            .allocator = allocator,
            .io = io,
            .snapshot_path = snapshot_path,
            .wal_path = wal_path,
            .engine = zembed.Engine.init(allocator, io, .{
                .snapshot_path = snapshot_path,
                .wal_path = wal_path,
                .max_wal_records = 500,
                .max_wal_bytes = 512 * 1024,
                .durability = .deferred_sync,
            }),
            .users = zembed.Table(UserRecord, .{ .primary_key = "username", .auto_increment = false }).init(allocator),
        };
        errdefer store.users.deinit();

        try store.loadFromDisk();
        return store;
    }

    fn deinit(self: *UsersStore) void {
        self.engine.writeLock();
        if (self.engine.wal) |*w| {
            if (w.uncompacted_records > 0) {
                self.flushSnapshotLocked() catch |err| {
                    std.debug.print("Failed to flush users snapshot on shutdown: {}\n", .{err});
                };
            }
        }
        self.engine.writeUnlock();

        self.users.deinit();
        const alloc = self.allocator;
        alloc.free(self.snapshot_path);
        alloc.free(self.wal_path);
        alloc.destroy(self);
    }

    fn loadFromDisk(self: *UsersStore) !void {
        if (try self.engine.loadSnapshot(MAX_SNAPSHOT_BYTES)) |snap_bytes| {
            defer self.allocator.free(snap_bytes);

            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();

            const parsed = try std.json.parseFromSlice(UsersSnapshot, arena.allocator(), snap_bytes, .{
                .ignore_unknown_fields = true,
            });
            for (parsed.value.users) |u| {
                _ = try self.users.insert(u);
            }
            if (std.Io.Dir.cwd().statFile(self.io, self.snapshot_path, .{})) |st| {
                self.last_snap_mtime_ns = st.mtime.nanoseconds;
                self.last_snap_size = st.size;
            } else |_| {}
        }

        const replayed = try zembed.WalReader.replay(self.allocator, self.io, self.wal_path, self, applyWalRecord);
        if (self.engine.wal) |*w| {
            w.uncompacted_records = replayed;
        }
        if (self.engine.shouldCompact()) {
            try self.flushSnapshotLocked();
        }
    }

    fn applyWalRecord(self: *UsersStore, rec: zembed.WalRecord) !void {
        if (rec.collection_id != COL_USERS) return;

        switch (rec.opcode) {
            .insert, .update => {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const parsed = try std.json.parseFromSlice(UserRecord, arena.allocator(), rec.payload, .{
                    .ignore_unknown_fields = true,
                });
                _ = try self.users.insert(parsed.value);
            },
            .delete => {
                _ = self.users.delete(rec.payload);
            },
            else => {},
        }
    }

    fn flushSnapshotLocked(self: *UsersStore) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var list = std.ArrayList(UserRecord).empty;
        var it = self.users.valueIterator();
        while (it.next()) |val_ptr| {
            try list.append(a, val_ptr.*);
        }
        std.mem.sort(UserRecord, list.items, {}, struct {
            fn lessThan(_: void, lhs: UserRecord, rhs: UserRecord) bool {
                return std.mem.order(u8, lhs.username, rhs.username) == .lt;
            }
        }.lessThan);

        const snap = UsersSnapshot{
            .version = 1,
            .users = list.items,
        };

        var aw: std.Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(snap, .{ .emit_null_optional_fields = false }, &aw.writer);
        try self.engine.saveSnapshot(aw.written());
    }

    fn commitWalAndApplyLocked(self: *UsersStore, opcode: zembed.Opcode, payload: []const u8) !void {
        try self.engine.writeWal(COL_USERS, opcode, payload);
        try self.applyWalRecord(.{
            .collection_id = COL_USERS,
            .opcode = opcode,
            .payload = payload,
        });
        if (self.engine.shouldCompact()) {
            try self.flushSnapshotLocked();
        }
    }
};

var global_users_store: ?*UsersStore = null;

pub fn initUsersDb(allocator: std.mem.Allocator, io: std.Io, db_dir: []const u8) !void {
    if (global_users_store != null) return;
    global_users_store = try UsersStore.init(allocator, io, db_dir);
}

pub fn deinitUsersDb() void {
    if (global_users_store) |store| {
        store.deinit();
        global_users_store = null;
    }
}

pub fn flushUsersSnapshot() !void {
    const store = global_users_store orelse return error.DbNotInitialized;
    store.engine.writeLock();
    defer store.engine.writeUnlock();
    try store.flushSnapshotLocked();
}

pub fn flushUsersIfDirty() !bool {
    const store = global_users_store orelse return false;
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    if (store.engine.wal) |*w| {
        if (w.uncompacted_records > 0) {
            try store.flushSnapshotLocked();
            std.debug.print("[zembed] flushed users.snap.json\n", .{});
            return true;
        }
    }
    return false;
}

pub fn reloadUsersIfChanged() bool {
    const store = global_users_store orelse return false;
    const st = std.Io.Dir.cwd().statFile(store.io, store.snapshot_path, .{}) catch return false;
    if (st.mtime.nanoseconds == store.last_snap_mtime_ns and st.size == store.last_snap_size) {
        return false;
    }

    const snap_bytes = (store.engine.loadSnapshot(MAX_SNAPSHOT_BYTES) catch return false) orelse return false;
    defer store.allocator.free(snap_bytes);

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();

    const parsed = std.json.parseFromSlice(UsersSnapshot, arena.allocator(), snap_bytes, .{
        .ignore_unknown_fields = true,
    }) catch return false;

    store.engine.writeLock();
    defer store.engine.writeUnlock();

    store.users.deinit();
    store.users = zembed.Table(UserRecord, .{ .primary_key = "username", .auto_increment = false }).init(store.allocator);
    for (parsed.value.users) |u| {
        _ = store.users.insert(u) catch continue;
    }

    store.last_snap_mtime_ns = st.mtime.nanoseconds;
    store.last_snap_size = st.size;
    std.debug.print("[zembed] hot-reloaded users.snap.json ({d} users)\n", .{parsed.value.users.len});
    return true;
}

pub fn insertUser(username: []const u8, password_hash: []const u8, real_name: []const u8, is_admin: bool, avatar_ext: ?[]const u8) !void {
    const store = global_users_store orelse return error.DbNotInitialized;
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    if (store.users.contains(username)) return error.UserAlreadyExists;

    const record = UserRecord{
        .username = username,
        .password_hash = password_hash,
        .real_name = real_name,
        .is_admin = is_admin,
        .avatar_ext = avatar_ext,
    };

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(.insert, aw.written());
}

pub fn updateUser(username: []const u8, password_hash: ?[]const u8, real_name: ?[]const u8, is_admin: ?bool, avatar_ext: ?[]const u8) !void {
    const store = global_users_store orelse return error.DbNotInitialized;
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.users.get(username) orelse return error.UserNotFound;

    if (password_hash == null and real_name == null and is_admin == null and avatar_ext == null) return;

    const new_avatar: ?[]const u8 = if (avatar_ext) |ext|
        if (ext.len == 0) null else ext
    else
        existing.avatar_ext;

    const updated = UserRecord{
        .username = existing.username,
        .password_hash = password_hash orelse existing.password_hash,
        .real_name = real_name orelse existing.real_name,
        .is_admin = is_admin orelse existing.is_admin,
        .avatar_ext = new_avatar,
    };

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(.update, aw.written());
}

pub fn deleteUser(username: []const u8) !void {
    const store = global_users_store orelse return error.DbNotInitialized;
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    if (!store.users.contains(username)) return error.UserNotFound;
    try store.commitWalAndApplyLocked(.delete, username);
}

pub fn getUser(username: []const u8, allocator: std.mem.Allocator) !?UserRecord {
    const store = global_users_store orelse return error.DbNotInitialized;
    store.engine.readLock();
    defer store.engine.readUnlock();

    return try store.users.getCloned(allocator, username);
}

pub fn getUsers(allocator: std.mem.Allocator) ![]UserRecord {
    const store = global_users_store orelse return error.DbNotInitialized;
    store.engine.readLock();
    defer store.engine.readUnlock();

    return try store.users.getAll(allocator);
}

const std = @import("std");
const hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;
const argon2 = std.crypto.pwhash.argon2;
const db = @import("db.zig");

extern "c" fn time(t: ?*i64) i64;

pub const jwt_ttl_seconds: i64 = 7 * 24 * 3600; // 7 days
pub const jwt_refresh_threshold_seconds: i64 = 6 * 24 * 3600; // Refresh when < 6 days remain (at most once per 24h)

pub const VerifiedJwt = struct {
    username: []const u8,
    exp: i64,
    needs_refresh: bool,
};

pub fn formatAuthCookie(allocator: std.mem.Allocator, jwt: []const u8, secure_cookies: bool) ![]u8 {
    const secure_attr: []const u8 = if (secure_cookies) "; Secure" else "";
    return std.fmt.allocPrint(
        allocator,
        "token={s}; HttpOnly{s}; SameSite=Lax; Path=/; Max-Age={d}",
        .{ jwt, secure_attr, jwt_ttl_seconds },
    );
}

pub const User = struct {
    username: []const u8,
    password_hash: []const u8,
    real_name: []const u8 = "",
};

pub const PublicUser = struct {
    username: []const u8,
    real_name: []const u8,
    is_admin: bool,
    avatar_ext: ?[]const u8,
};

pub const AuthContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    jwt_secret: []const u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, db_dir: []const u8, jwt_secret_path: []const u8) !*AuthContext {
        var self = try allocator.create(AuthContext);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .jwt_secret = try initJwtSecret(allocator, io, jwt_secret_path),
        };

        try db.initUsersDb(allocator, io, db_dir);

        try self.migrateFromJSON("users.json");

        // Ensure admin exists
        const users_list = try db.getUsers(allocator);
        defer {
            for (users_list) |u| {
                allocator.free(u.username);
                allocator.free(u.password_hash);
                allocator.free(u.real_name);
                if (u.avatar_ext) |ext| allocator.free(ext);
            }
            allocator.free(users_list);
        }

        if (users_list.len == 0) {
            std.debug.print("users store is empty, creating default admin user.\n", .{});
            try self.createUser("admin", "admin", "Administrator", true);
        }

        return self;
    }

    pub fn deinit(self: *AuthContext) void {
        db.deinitUsersDb();
        self.allocator.free(self.jwt_secret);
        self.allocator.destroy(self);
    }

    fn initJwtSecret(allocator: std.mem.Allocator, io: std.Io, secret_file_path: []const u8) ![]const u8 {
        if (std.c.getenv("JWT_SECRET_KEY")) |env_secret_c| {
            const env_secret = std.mem.span(env_secret_c);
            return allocator.dupe(u8, env_secret);
        }

        const cwd = std.Io.Dir.cwd();

        // 1. Try to open and read existing secret
        if (cwd.openFile(io, secret_file_path, .{})) |file| {
            defer file.close(io);
            const stat = file.stat(io) catch |err| {
                std.debug.print("Failed to stat secret file: {}\n", .{err});
                return error.SecretFileError;
            };
            if (stat.size == 32) {
                var secret_buf: [32]u8 = undefined;
                var reader = file.reader(io, &.{});
                reader.interface.readSliceAll(&secret_buf) catch |err| {
                    std.debug.print("Failed to read secret file: {}\n", .{err});
                    return error.SecretFileError;
                };
                std.debug.print("Loaded persisted JWT secret key from {s}\n", .{secret_file_path});
                return allocator.dupe(u8, &secret_buf);
            }
        } else |err| {
            if (err != error.FileNotFound) {
                std.debug.print("Failed to open secret file: {}\n", .{err});
            }
        }

        // 2. Generate and persist new secret
        std.debug.print("Generating new JWT secret key and persisting to {s}\n", .{secret_file_path});
        var secret: [32]u8 = undefined;
        try io.randomSecure(&secret);

        var file = try cwd.createFile(io, secret_file_path, .{});
        defer file.close(io);
        var writer = file.writer(io, &.{});
        try writer.interface.writeAll(&secret);

        return allocator.dupe(u8, &secret);
    }

    fn migrateFromJSON(self: *AuthContext, json_path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        var file = cwd.openFile(self.io, json_path, .{}) catch {
            return; // no json file or error, skip
        };
        defer file.close(self.io);

        const stat = file.stat(self.io) catch return;
        if (stat.size == 0) return;

        const contents = try self.allocator.alloc(u8, @intCast(stat.size));
        defer self.allocator.free(contents);
        var reader = file.reader(self.io, &.{});
        reader.interface.readSliceAll(contents) catch return;

        const parsed = std.json.parseFromSlice([]User, self.allocator, contents, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();

        for (parsed.value) |u| {
            const existing = db.getUser(u.username, self.allocator) catch null;
            if (existing) |e| {
                self.allocator.free(e.username);
                self.allocator.free(e.password_hash);
                self.allocator.free(e.real_name);
                if (e.avatar_ext) |ext| self.allocator.free(ext);
                continue;
            }

            const is_admin = std.mem.eql(u8, u.username, "admin");
            db.insertUser(u.username, u.password_hash, u.real_name, is_admin, null) catch |e| {
                std.debug.print("Failed to migrate user {s}: {}\n", .{u.username, e});
            };
        }
        
        cwd.rename(json_path, cwd, "users.json.bak", self.io) catch {};
    }

    pub fn createUser(self: *AuthContext, username: []const u8, password: []const u8, real_name: []const u8, is_admin: bool) !void {
        const existing = try db.getUser(username, self.allocator);
        if (existing) |e| {
            self.allocator.free(e.username);
            self.allocator.free(e.password_hash);
            self.allocator.free(e.real_name);
            if (e.avatar_ext) |ext| self.allocator.free(ext);
            return error.UserAlreadyExists;
        }

        var out_buf: [128]u8 = undefined;
        const hash = try argon2.strHash(password, .{ .allocator = self.allocator, .params = argon2.Params.interactive_2id }, &out_buf, self.io);
        
        try db.insertUser(username, hash, real_name, is_admin, null);
    }

    pub fn verifyCredentials(self: *AuthContext, username: []const u8, password: []const u8) bool {
        const user_opt = db.getUser(username, self.allocator) catch return false;
        const user = user_opt orelse return false;
        defer {
            self.allocator.free(user.username);
            self.allocator.free(user.password_hash);
            self.allocator.free(user.real_name);
            if (user.avatar_ext) |ext| self.allocator.free(ext);
        }

        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        argon2.strVerify(user.password_hash, password, .{ .allocator = arena.allocator() }, self.io) catch {
            return false;
        };
        return true;
    }

    pub fn deleteUser(self: *AuthContext, username: []const u8) !void {
        _ = self;
        try db.deleteUser(username);
    }

    pub fn getUsers(self: *AuthContext, allocator: std.mem.Allocator) ![]PublicUser {
        _ = self;
        const db_users = try db.getUsers(allocator);
        var user_list = std.ArrayList(PublicUser).empty;
        errdefer user_list.deinit(allocator);

        for (db_users) |u| {
            try user_list.append(allocator, .{
                .username = u.username,
                .real_name = u.real_name,
                .is_admin = u.is_admin,
                .avatar_ext = u.avatar_ext,
            });
            allocator.free(u.password_hash); // Free what we don't need
        }
        allocator.free(db_users);

        return user_list.toOwnedSlice(allocator);
    }

    pub fn isAdmin(self: *AuthContext, username: []const u8) bool {
        if (db.getUser(username, self.allocator) catch null) |user| {
            defer {
                self.allocator.free(user.username);
                self.allocator.free(user.password_hash);
                self.allocator.free(user.real_name);
                if (user.avatar_ext) |ext| self.allocator.free(ext);
            }
            return user.is_admin;
        }
        return false;
    }

    pub fn editUser(self: *AuthContext, username: []const u8, new_password: ?[]const u8, new_real_name: ?[]const u8, new_is_admin: ?bool, new_avatar_ext: ?[]const u8) !void {
        var new_hash_opt: ?[]const u8 = null;
        if (new_password) |pwd| {
            if (pwd.len > 0) {
                var out_buf: [128]u8 = undefined;
                const hash = try argon2.strHash(pwd, .{ .allocator = self.allocator, .params = argon2.Params.interactive_2id }, &out_buf, self.io);
                new_hash_opt = try self.allocator.dupe(u8, hash);
            }
        }
        defer {
            if (new_hash_opt) |hash| self.allocator.free(hash);
        }
        
        try db.updateUser(username, new_hash_opt, new_real_name, new_is_admin, new_avatar_ext);
    }

    pub fn generateJwt(self: *AuthContext, username: []const u8) ![]u8 {
        return self.generateJwtWithTtl(username, jwt_ttl_seconds);
    }

    pub fn generateJwtWithTtl(self: *AuthContext, username: []const u8, ttl_seconds: i64) ![]u8 {
        // Use a local arena for all scratch buffers; only the final token is
        // returned and must be freed by the caller (using the caller's allocator).
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const header = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
        const exp = time(null) + ttl_seconds;

        const payload = try std.fmt.allocPrint(a, "{{\"sub\":\"{s}\",\"exp\":{d}}}", .{ username, exp });

        const header_b64 = try a.alloc(u8, base64.Encoder.calcSize(header.len));
        _ = base64.Encoder.encode(header_b64, header);

        const payload_b64 = try a.alloc(u8, base64.Encoder.calcSize(payload.len));
        _ = base64.Encoder.encode(payload_b64, payload);

        const msg = try std.fmt.allocPrint(a, "{s}.{s}", .{ header_b64, payload_b64 });

        var mac: [hmac.mac_length]u8 = undefined;
        hmac.create(&mac, msg, self.jwt_secret);

        const sig_b64 = try a.alloc(u8, base64.Encoder.calcSize(mac.len));
        _ = base64.Encoder.encode(sig_b64, &mac);

        // Duplicate the final token into the shared allocator so the caller can
        // manage its lifetime independently of the local arena.
        return self.allocator.dupe(u8, try std.fmt.allocPrint(a, "{s}.{s}", .{ msg, sig_b64 }));
    }

    pub fn verifyAndParseJwt(self: *AuthContext, token: []const u8, allocator: std.mem.Allocator) ?VerifiedJwt {
        // Local arena for all scratch allocations — never touches the shared GPA.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var parts = std.mem.splitScalar(u8, token, '.');
        const header_b64 = parts.next() orelse return null;
        const payload_b64 = parts.next() orelse return null;
        const sig_b64 = parts.next() orelse return null;
        if (parts.next() != null) return null;

        const msg = std.fmt.allocPrint(a, "{s}.{s}", .{ header_b64, payload_b64 }) catch return null;

        var mac: [hmac.mac_length]u8 = undefined;
        hmac.create(&mac, msg, self.jwt_secret);

        const sig_len = comptime base64.Encoder.calcSize(hmac.mac_length);
        if (sig_b64.len != sig_len) return null;

        var expected_sig_b64: [sig_len]u8 = undefined;
        _ = base64.Encoder.encode(&expected_sig_b64, &mac);

        if (!std.crypto.timing_safe.eql([sig_len]u8, sig_b64[0..sig_len].*, expected_sig_b64)) return null;

        const payload = a.alloc(u8, base64.Decoder.calcSizeForSlice(payload_b64) catch return null) catch return null;
        base64.Decoder.decode(payload, payload_b64) catch return null;

        const exp_idx = std.mem.indexOf(u8, payload, "\"exp\":") orelse return null;
        var end_idx = exp_idx + 6;
        if (end_idx < payload.len and payload[end_idx] == '-') end_idx += 1;
        while (end_idx < payload.len and std.ascii.isDigit(payload[end_idx])) : (end_idx += 1) {}

        const exp_str = payload[exp_idx + 6 .. end_idx];
        const exp = std.fmt.parseInt(i64, exp_str, 10) catch return null;

        const now = time(null);
        if (now > exp) return null;

        // Parse username from payload: {"sub":"username","exp":123456}
        const sub_idx = std.mem.indexOf(u8, payload, "\"sub\":\"") orelse return null;
        const start = sub_idx + 7;
        const end = std.mem.indexOfPos(u8, payload, start, "\"") orelse return null;

        const username = allocator.dupe(u8, payload[start..end]) catch return null;
        return VerifiedJwt{
            .username = username,
            .exp = exp,
            .needs_refresh = (exp - now) < jwt_refresh_threshold_seconds,
        };
    }

    pub fn verifyJwt(self: *AuthContext, token: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        return self.verifyAndParseJwt(token, arena.allocator()) != null;
    }

    pub fn generateCsrfToken(self: *AuthContext, allocator: std.mem.Allocator) ![]u8 {
        var token_bytes: [32]u8 = undefined;
        try self.io.randomSecure(&token_bytes);
        const token_b64 = try allocator.alloc(u8, base64.Encoder.calcSize(token_bytes.len));
        _ = base64.Encoder.encode(token_b64, &token_bytes);
        return token_b64;
    }

    pub fn getUsernameFromJwt(self: *AuthContext, token: []const u8, allocator: std.mem.Allocator) ?[]const u8 {
        const verified = self.verifyAndParseJwt(token, allocator) orelse return null;
        return verified.username;
    }
};

test "JWT sliding refresh threshold and verification" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var ctx = AuthContext{
        .allocator = alloc,
        .io = undefined,
        .jwt_secret = "0123456789abcdef0123456789abcdef",
    };

    // 1. Fresh 7-day token should verify and not require refresh yet
    const fresh = try ctx.generateJwt("alice");
    defer alloc.free(fresh);
    const v_fresh = ctx.verifyAndParseJwt(fresh, alloc) orelse return error.TestUnexpectedResult;
    defer alloc.free(v_fresh.username);
    try testing.expectEqualStrings("alice", v_fresh.username);
    try testing.expect(!v_fresh.needs_refresh);

    // 2. Token with < 6 days remaining (e.g. legacy 24h token or 12h left) should trigger sliding refresh
    const aging = try ctx.generateJwtWithTtl("bob", 12 * 3600);
    defer alloc.free(aging);
    const v_aging = ctx.verifyAndParseJwt(aging, alloc) orelse return error.TestUnexpectedResult;
    defer alloc.free(v_aging.username);
    try testing.expectEqualStrings("bob", v_aging.username);
    try testing.expect(v_aging.needs_refresh);

    // 3. Expired token must be rejected
    const expired = try ctx.generateJwtWithTtl("carol", -10);
    defer alloc.free(expired);
    try testing.expect(ctx.verifyAndParseJwt(expired, alloc) == null);

    // 4. Tampered signature must be rejected
    const tampered = try alloc.dupe(u8, fresh);
    defer alloc.free(tampered);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == 'A') 'B' else 'A';
    try testing.expect(ctx.verifyAndParseJwt(tampered, alloc) == null);

    // 5. Cookie formatting respects secure_cookies and includes Max-Age
    const cookie_insecure = try formatAuthCookie(alloc, "tok123", false);
    defer alloc.free(cookie_insecure);
    try testing.expectEqualStrings("token=tok123; HttpOnly; SameSite=Lax; Path=/; Max-Age=604800", cookie_insecure);

    const cookie_secure = try formatAuthCookie(alloc, "tok123", true);
    defer alloc.free(cookie_secure);
    try testing.expectEqualStrings("token=tok123; HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=604800", cookie_secure);
}

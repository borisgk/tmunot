const std = @import("std");
const auth = @import("../auth.zig");
const config_mod = @import("../config.zig");
const refresh_mod = @import("../processor/refresh.zig");
const regenerate_mod = @import("../processor/regenerate.zig");
const migrate_storage = @import("../processor/migrate_storage.zig");
const stats_mod = @import("stats.zig");

pub fn handleAdminApi(req: *std.http.Server.Request, io: std.Io, req_alloc: std.mem.Allocator, auth_ctx: *auth.AuthContext, config: config_mod.Config, username: []const u8) !void {
    const target = req.head.target;

    // GET /api/admin/stats (?refresh=1 optional)
    if (req.head.method == .GET and (std.mem.eql(u8, target, "/api/admin/stats") or std.mem.startsWith(u8, target, "/api/admin/stats?"))) {
        const force_refresh = std.mem.indexOf(u8, target, "refresh=1") != null or
            std.mem.indexOf(u8, target, "refresh=true") != null;
        try stats_mod.handleGetAdminStats(req, io, req_alloc, auth_ctx, config, force_refresh);
        return;
    }

    // POST /api/admin/refresh-metadata
    if (req.head.method == .POST and std.mem.eql(u8, target, "/api/admin/refresh-metadata")) {
        // Spawn a background thread to handle the refresh
        // We use a dedicated allocator for the thread to avoid sharing req_alloc
        const thread_alloc = std.heap.page_allocator;
        const thread = try std.Thread.spawn(.{}, refresh_mod.refreshMetadataTask, .{ io, thread_alloc, auth_ctx, config });
        thread.detach();

        try req.respond("{\"status\":\"started\"}", .{
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    // POST /api/admin/regenerate-thumbnails (?missing_only=1 optional)
    if (req.head.method == .POST and std.mem.startsWith(u8, target, "/api/admin/regenerate-thumbnails")) {
        const only_missing = std.mem.indexOf(u8, target, "missing_only=1") != null or
            std.mem.indexOf(u8, target, "missing_only=true") != null;
        const started = try regenerate_mod.startRegenerateAll(io, auth_ctx, config, only_missing);
        if (!started) {
            try req.respond("{\"status\":\"already_running\"}", .{
                .status = .conflict,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
            });
            return;
        }
        try req.respond("{\"status\":\"started\"}", .{
            .status = .accepted,
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    // GET /api/admin/regenerate-thumbnails/status
    if (req.head.method == .GET and std.mem.eql(u8, target, "/api/admin/regenerate-thumbnails/status")) {
        const st = regenerate_mod.getStatus();
        const body = try std.fmt.allocPrint(
            req_alloc,
            "{{\"running\":{},\"total\":{d},\"completed\":{d},\"skipped\":{d},\"failed\":{d}}}",
            .{ st.running, st.total, st.completed, st.skipped, st.failed },
        );
        try req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        });
        return;
    }

    // POST /api/admin/migrate-storage
    if (req.head.method == .POST and std.mem.eql(u8, target, "/api/admin/migrate-storage")) {
        const started = try migrate_storage.startMigrateAll(io, auth_ctx, config);
        if (!started) {
            try req.respond("{\"status\":\"already_running\"}", .{
                .status = .conflict,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
            });
            return;
        }
        try req.respond("{\"status\":\"started\"}", .{
            .status = .accepted,
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    // GET /api/admin/migrate-storage/status
    if (req.head.method == .GET and std.mem.eql(u8, target, "/api/admin/migrate-storage/status")) {
        const st = migrate_storage.getStatus();
        const body = try std.fmt.allocPrint(
            req_alloc,
            "{{\"running\":{},\"total\":{d},\"completed\":{d},\"migrated\":{d},\"skipped\":{d},\"failed\":{d}}}",
            .{ st.running, st.total, st.completed, st.migrated, st.skipped, st.failed },
        );
        try req.respond(body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        });
        return;
    }

    // GET /api/admin/users
    if (req.head.method == .GET and std.mem.eql(u8, target, "/api/admin/users")) {
        const users = try auth_ctx.getUsers(req_alloc);
        var aw: std.Io.Writer.Allocating = .init(req_alloc);
        try std.json.Stringify.value(users, .{}, &aw.writer);
        try req.respond(aw.written(), .{
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    // POST /api/admin/users
    if (req.head.method == .POST and std.mem.eql(u8, target, "/api/admin/users")) {
        var buf: [1024]u8 = undefined;
        var r = req.readerExpectNone(&buf);
        const body_str = r.allocRemaining(req_alloc, .limited(1024 * 1024)) catch {
            try req.respond("Payload too large", .{ .status = .payload_too_large });
            return;
        };

        const CreateUserReq = struct { username: []const u8, password: []const u8, real_name: []const u8 = "", is_admin: bool = false };
        const parsed = std.json.parseFromSlice(CreateUserReq, req_alloc, body_str, .{ .ignore_unknown_fields = true }) catch {
            try req.respond("Invalid JSON", .{ .status = .bad_request });
            return;
        };
        defer parsed.deinit();

        auth_ctx.createUser(parsed.value.username, parsed.value.password, parsed.value.real_name, parsed.value.is_admin) catch |err| {
            if (err == error.UserAlreadyExists) {
                try req.respond("User already exists", .{ .status = .conflict });
            } else {
                try req.respond("Error creating user", .{ .status = .internal_server_error });
            }
            return;
        };

        try req.respond("{\"status\":\"ok\"}", .{
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    // DELETE /api/admin/users/:username
    if (req.head.method == .DELETE and std.mem.startsWith(u8, target, "/api/admin/users/")) {
        const target_username = target[17..];
        
        // decode url first
        const decoded_username = try @import("../server.zig").decodeUrl(req_alloc, target_username);
        
        if (std.mem.eql(u8, decoded_username, username)) {
            try req.respond("Cannot delete yourself", .{ .status = .forbidden });
            return;
        }

        auth_ctx.deleteUser(decoded_username) catch |err| {
            if (err == error.UserNotFound) {
                try req.respond("Not Found", .{ .status = .not_found });
            } else {
                try req.respond("Error", .{ .status = .internal_server_error });
            }
            return;
        };

        try req.respond("{\"status\":\"ok\"}", .{
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    // PUT /api/admin/users/:username
    if (req.head.method == .PUT and std.mem.startsWith(u8, target, "/api/admin/users/")) {
        const target_username = target[17..];
        const decoded_username = try @import("../server.zig").decodeUrl(req_alloc, target_username);
        
        var buf: [1024]u8 = undefined;
        var r = req.readerExpectNone(&buf);
        const body_str = r.allocRemaining(req_alloc, .limited(1024 * 1024)) catch {
            try req.respond("Payload too large", .{ .status = .payload_too_large });
            return;
        };

        const EditUserReq = struct { password: ?[]const u8 = null, real_name: ?[]const u8 = null, is_admin: ?bool = null };
        const parsed = std.json.parseFromSlice(EditUserReq, req_alloc, body_str, .{ .ignore_unknown_fields = true }) catch {
            try req.respond("Invalid JSON", .{ .status = .bad_request });
            return;
        };
        defer parsed.deinit();

        auth_ctx.editUser(decoded_username, parsed.value.password, parsed.value.real_name, parsed.value.is_admin, null) catch |err| {
            if (err == error.UserNotFound) {
                try req.respond("User not found", .{ .status = .not_found });
            } else {
                try req.respond("Error updating user", .{ .status = .internal_server_error });
            }
            return;
        };

        try req.respond("{\"status\":\"ok\"}", .{
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" } },
        });
        return;
    }

    try req.respond("Not Found", .{ .status = .not_found });
}

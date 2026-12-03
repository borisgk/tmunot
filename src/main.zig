const std = @import("std");
const build_options = @import("build_options");
const config_mod = @import("config.zig");
const processor = @import("processor.zig");
const server = @import("server.zig");
const auth = @import("auth.zig");
const db = @import("db.zig");
const video_meta = @import("video_meta.zig");
const storage = @import("storage.zig");
const migrate_storage = @import("processor/migrate_storage.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var config_path_arg: ?[]const u8 = null;
    var overrides: config_mod.CliOverrides = .{};
    var run_migrate_storage = false;
    var migrate_dry_run = false;

    var args_it = init.minimal.args.iterate();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            var stdout_buf: [256]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            try stdout_writer.interface.print("tmunot {s}\n", .{build_options.version});
            try stdout_writer.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var stdout_buf: [1536]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            try stdout_writer.interface.writeAll(
                \\Usage: tmunot [options]
                \\
                \\Options:
                \\  -c, --config <path>         Path to config.json (default: ./config.json, then /etc/tmunot/config.json)
                \\      --originals-dir <path>  Directory for original photos/videos (required if not set in config)
                \\      --data-dir <path>       Directory for databases, secrets, avatars, and cache (default: /var/lib/tmunot)
                \\      --listen <host:port>    Listen address (default: 0.0.0.0:3001)
                \\      --port <port>           Listen on 127.0.0.1:<port> (convenience for local testing)
                \\      --insecure-cookies      Omit Secure flag on auth cookies (for plain HTTP localhost testing)
                \\      --read-only             Run in read-only mirror mode (block mutations, auto-reload synced DB snapshots)
                \\      --migrate-storage       Migrate legacy UUID originals & date-mirrored derivatives to new layout and exit
                \\      --dry-run               Preview --migrate-storage changes without modifying files or DB
                \\  -v, --version               Print version and exit
                \\  -h, --help                  Show this help and exit
                \\
            );
            try stdout_writer.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            config_path_arg = args_it.next() orelse {
                std.debug.print("Error: {s} requires a path argument.\n", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--originals-dir")) {
            overrides.originals_dir = args_it.next() orelse {
                std.debug.print("Error: --originals-dir requires a path argument.\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--data-dir")) {
            overrides.data_dir = args_it.next() orelse {
                std.debug.print("Error: --data-dir requires a path argument.\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--listen")) {
            overrides.listen_addr = args_it.next() orelse {
                std.debug.print("Error: --listen requires a host:port argument.\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--port")) {
            const port_str = args_it.next() orelse {
                std.debug.print("Error: --port requires a port number.\n", .{});
                std.process.exit(1);
            };
            overrides.port = std.fmt.parseInt(u16, port_str, 10) catch {
                std.debug.print("Error: invalid port '{s}'.\n", .{port_str});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--insecure-cookies")) {
            overrides.insecure_cookies = true;
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            overrides.read_only = true;
        } else if (std.mem.eql(u8, arg, "--migrate-storage")) {
            run_migrate_storage = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            migrate_dry_run = true;
        } else {
            std.debug.print("Error: unknown argument '{s}'. Run with --help for usage.\n", .{arg});
            std.process.exit(1);
        }
    }

    std.debug.print("Starting tmunot {s}\n", .{build_options.version});

    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // 1. Load config: explicit --config, otherwise ./config.json then /etc/tmunot/config.json,
    //    or pure CLI defaults if --originals-dir was passed without a config file.
    var config: config_mod.Config = undefined;
    var path_to_free: ?[]const u8 = null;
    defer if (path_to_free) |p| allocator.free(p);

    if (config_path_arg) |explicit_path| {
        config = config_mod.loadConfig(allocator, io, explicit_path, overrides) catch |err| {
            printConfigError(explicit_path, err);
            std.process.exit(1);
        };
        const dupe_path = try allocator.dupe(u8, explicit_path);
        path_to_free = dupe_path;
        config_mod.resolved_config_path = dupe_path;
        std.debug.print("Loaded config from: {s}\n", .{explicit_path});
    } else {
        const config_paths = [_][]const u8{
            "config.json",
            "/etc/tmunot/config.json",
        };
        var loaded = false;
        for (config_paths) |path| {
            if (config_mod.loadConfig(allocator, io, path, overrides)) |cfg| {
                config = cfg;
                const dupe_path = try allocator.dupe(u8, path);
                path_to_free = dupe_path;
                config_mod.resolved_config_path = dupe_path;
                std.debug.print("Loaded config from: {s}\n", .{path});
                loaded = true;
                break;
            } else |err| {
                if (err == error.FileNotFound) {
                    continue;
                }
                printConfigError(path, err);
                std.process.exit(1);
            }
        }

        if (!loaded) {
            if (overrides.originals_dir != null) {
                config = config_mod.defaultConfig(allocator, overrides) catch |err| {
                    std.debug.print("Error resolving CLI config: {}\n", .{err});
                    std.process.exit(1);
                };
                std.debug.print("Using CLI configuration (no config.json found).\n", .{});
            } else {
                std.debug.print(
                    "Error: No config.json found in ./config.json or /etc/tmunot/config.json.\n" ++
                    "Copy config.local.example.json to config.json, or pass --originals-dir <path> --data-dir ./.local --port 3001 --insecure-cookies.\n",
                    .{},
                );
                std.process.exit(1);
            }
        }
    }
    defer config.deinit(allocator);

    // 2. Verify originals_dir exists (and is writable when not running in read-only mirror mode)
    const cwd = std.Io.Dir.cwd();
    {
        var orig_dir = cwd.openDir(io, config.originals_dir, .{}) catch |err| {
            std.debug.print("Error: originals_dir '{s}' is not accessible: {}\n", .{ config.originals_dir, err });
            std.debug.print("Please create or mount the directory and check permissions.\n", .{});
            std.process.exit(1);
        };
        orig_dir.close(io);
        if (!config.read_only) {
            cwd.access(io, config.originals_dir, .{ .write = true }) catch |err| {
                std.debug.print("Error: originals_dir '{s}' is not writable: {}\n", .{ config.originals_dir, err });
                std.process.exit(1);
            };
        }
    }

    // 3. Ensure app-managed state directories exist
    const managed_dirs = [_][]const u8{
        config.data_dir,
        config.db_dir,
        config.avatars_dir,
        config.cache_dir,
        config.tmp_dir,
    };
    for (managed_dirs) |dir_path| {
        cwd.createDirPath(io, dir_path) catch |err| {
            std.debug.print("Error: failed to create directory '{s}': {}\n", .{ dir_path, err });
            std.process.exit(1);
        };
    }

    std.debug.print("Originals dir: {s}\n", .{config.originals_dir});
    std.debug.print("Data dir: {s} (db: {s}, cache: {s})\n", .{ config.data_dir, config.db_dir, config.cache_dir });
    std.debug.print("Quality: {d}, Preview: {d}px, Thumbnail: {d}px\n", .{
        config.quality,
        config.preview_max_size,
        config.thumbnail_max_size,
    });

    // Detect optional video tools (ffmpeg/ffprobe) once at startup
    video_meta.detectTools(allocator, io);

    // 4. Initialize DB
    try db.init(allocator, io, config.db_dir);
    defer db.deinit();
    try db.setRuntimeOptions(config.cache_dir, config.read_only);

    // 5. Initialize AuthContext
    var auth_ctx = try auth.AuthContext.init(allocator, io, config.db_dir, config.jwt_secret_path);
    defer auth_ctx.deinit();

    if (run_migrate_storage) {
        const st = migrate_storage.runMigrateAllSync(io, auth_ctx, config, migrate_dry_run);
        if (st.failed > 0) std.process.exit(1);
        return;
    }

    if (config.read_only) {
        @import("server/gallery/templates.zig").read_only_mode = true;
        std.debug.print("Mode: READ-ONLY MIRROR (mutations disabled, auto-reloading synced DB snapshots)\n", .{});
    }

    // Install SIGINT/SIGTERM handlers and start periodic snapshot maintenance + shutdown watcher
    installSignalHandlers();
    _ = io.async(maintenanceLoop, .{ io, config.read_only });

    if (!config.read_only) {
        // Start the DB write queue drain fiber on the main async io context.
        try db.write_queue.startDrainFiber(io);

        // 6. Start background job processor
        try processor.startQueueWorker(allocator, io, &config);
    }

    // 7. Start web server
    try server.startServer(io, auth_ctx, config);
}

var shutdown_requested = std.atomic.Value(bool).init(false);

fn handleShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
}

fn installSignalHandlers() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

fn maintenanceLoop(io: std.Io, read_only: bool) void {
    const tick_ms: i64 = 200;
    const flush_check_ticks: usize = 10 * 1000 / @as(usize, @intCast(tick_ms)); // check every 10s
    const reload_interval_ticks: usize = 15 * 1000 / @as(usize, @intCast(tick_ms)); // 15s
    var ticks: usize = 0;

    while (true) {
        io.sleep(std.Io.Duration.fromMilliseconds(tick_ms), .awake) catch {};

        if (shutdown_requested.load(.acquire)) {
            if (read_only) {
                std.debug.print("Shutdown signal received (read-only mode). Exiting cleanly.\n", .{});
            } else {
                std.debug.print("Shutdown signal received, flushing zembed snapshots...\n", .{});
                const flushed = db.flushAllIfDirty();
                std.debug.print("Flushed {d} snapshot(s). Exiting cleanly.\n", .{flushed});
            }
            std.process.exit(0);
        }

        ticks += 1;
        if (read_only) {
            if (ticks >= reload_interval_ticks) {
                ticks = 0;
                _ = db.reloadAllIfChanged();
            }
        } else {
            if (ticks >= flush_check_ticks) {
                ticks = 0;
                // Flush dirty snapshots after 30s of write idle (or 5m max dirty age during continuous uploads)
                _ = db.flushAllIfIdle(30, 300);
            }
        }
    }
}

fn printConfigError(path: []const u8, err: anyerror) void {
    if (err == error.MissingOriginalsDir) {
        std.debug.print("Error: 'originals_dir' is required in {s} (or pass --originals-dir <path>).\n", .{path});
    } else {
        std.debug.print("Error loading config from {s}: {}\n", .{ path, err });
    }
}

test {
    _ = auth;
    _ = config_mod;
    _ = server;
    _ = db;
    _ = video_meta;
    _ = @import("exif.zig");
    _ = @import("imaging/imaging_test.zig");
    _ = @import("processor/regenerate.zig");
    _ = @import("server/gallery/render.zig");
    _ = @import("server/photos.zig");
    _ = @import("server/stats.zig");
    _ = storage;
    _ = migrate_storage;
}

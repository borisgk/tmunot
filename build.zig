const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version_override = b.option([]const u8, "version", "Override application version string");
    const app_version = version_override orelse resolveGitVersion(b);

    const options = b.addOptions();
    options.addOption([]const u8, "version", app_version);

    const zembed_dep = b.dependency("zembed", .{
        .target = target,
        .optimize = optimize,
    });
    const zembed_mod = zembed_dep.module("zembed");

    const exe = b.addExecutable(.{
        .name = "tmunot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addOptions("build_options", options);
    exe.root_module.addImport("zembed", zembed_mod);

    // Link dynamic system libraries directly
    exe.root_module.linkSystemLibrary("vips", .{});
    exe.root_module.linkSystemLibrary("exif", .{});

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const exe_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe_unit_tests.root_module.addOptions("build_options", options);
    exe_unit_tests.root_module.addImport("zembed", zembed_mod);
    exe_unit_tests.root_module.linkSystemLibrary("vips", .{});
    exe_unit_tests.root_module.linkSystemLibrary("exif", .{});

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);
}

fn resolveGitVersion(b: *std.Build) []const u8 {
    const raw = switch (b.runFallible(
        &.{ "git", "-c", "core.abbrev=7", "show", "-s", "--format=%ct-%h", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |out| out,
        else => return "dev",
    };

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const dash_idx = std.mem.indexOfScalar(u8, trimmed, '-') orelse return "dev";
    const ts = std.fmt.parseInt(u64, trimmed[0..dash_idx], 10) catch return "dev";
    const sha = trimmed[dash_idx + 1 ..];
    if (sha.len == 0) return "dev";

    const es = std.time.epoch.EpochSeconds{ .secs = ts };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();

    const dirty_suffix = switch (b.runFallible(
        &.{ "git", "status", "--porcelain", "--untracked-files=no" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |status_out| if (std.mem.trim(u8, status_out, " \t\r\n").len > 0) "-dirty" else "",
        else => "",
    };

    return b.fmt("{d:0>4}.{d:0>2}.{d:0>2}-{d:0>2}{d:0>2}-{s}{s}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        sha,
        dirty_suffix,
    });
}

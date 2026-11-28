const std = @import("std");
const db = @import("db.zig");

var tools_detected = std.atomic.Value(bool).init(false);
var ffmpeg_available = std.atomic.Value(bool).init(false);
var ffprobe_available = std.atomic.Value(bool).init(false);

pub fn detectTools(allocator: std.mem.Allocator, io: std.Io) void {
    const has_ffmpeg = probeBinary(allocator, io, "ffmpeg");
    const has_ffprobe = probeBinary(allocator, io, "ffprobe");
    ffmpeg_available.store(has_ffmpeg, .release);
    ffprobe_available.store(has_ffprobe, .release);
    tools_detected.store(true, .release);

    if (has_ffmpeg and has_ffprobe) {
        std.debug.print("Video tools: ffmpeg & ffprobe detected\n", .{});
    } else {
        std.debug.print(
            "Video tools: ffmpeg={s}, ffprobe={s} (using pure-Zig MP4/MOV header prober and browser video fallback where unavailable)\n",
            .{ if (has_ffmpeg) "yes" else "no", if (has_ffprobe) "yes" else "no" },
        );
    }
}

pub fn isFfmpegAvailable() bool {
    return ffmpeg_available.load(.acquire);
}

pub fn isFfprobeAvailable() bool {
    return ffprobe_available.load(.acquire);
}

fn probeBinary(allocator: std.mem.Allocator, io: std.Io, bin: []const u8) bool {
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ bin, "-version" },
    }) catch return false;
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    return res.term == .exited and res.term.exited == 0;
}

pub const VideoProbeResult = struct {
    width: ?i32 = null, // Display width (rotation applied)
    height: ?i32 = null, // Display height (rotation applied)
    rotation: i32 = 0, // Rotation degrees (0, 90, -90, 180, 270)
    shooting_date: ?[]const u8 = null, // "YYYY-MM-DD HH:MM:SS"
    record: db.VideoMetadataRecord,

    pub fn deinit(self: *VideoProbeResult, allocator: std.mem.Allocator) void {
        if (self.shooting_date) |sd| allocator.free(sd);
        freeVideoMetadataRecord(allocator, self.record);
        self.shooting_date = null;
    }
};

pub fn freeVideoMetadataRecord(allocator: std.mem.Allocator, record: db.VideoMetadataRecord) void {
    @setEvalBranchQuota(10000);
    inline for (comptime std.meta.fieldNames(db.VideoMetadataRecord)) |field_name| {
        if (comptime !std.mem.eql(u8, field_name, "uuid")) {
            if (@field(record, field_name)) |v| allocator.free(v);
        }
    }
    allocator.free(record.uuid);
}

/// Probes video dimensions, rotation, shooting date, and full metadata in a single pass.
/// Uses a single `ffprobe` call when available, and falls back to pure-Zig ISO BMFF (MP4/MOV/M4V)
/// header parsing when `ffprobe` is missing or fails.
pub fn probeVideo(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, uuid: []const u8) !VideoProbeResult {
    if (isFfprobeAvailable()) {
        if (probeWithFfprobe(allocator, io, file_path, uuid)) |res| {
            return res;
        } else |err| {
            std.debug.print("ffprobe failed for '{s}' ({}), falling back to native header probe\n", .{ file_path, err });
        }
    }

    return probeMp4File(allocator, io, file_path, uuid) catch .{
        .record = .{ .uuid = try allocator.dupe(u8, uuid) },
    };
}

/// Convenience wrapper for callers that only need `db.VideoMetadataRecord` (e.g. metadata refresh).
pub fn extractVideoMetadata(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, uuid: []const u8) !db.VideoMetadataRecord {
    const probed = try probeVideo(allocator, io, file_path, uuid);
    if (probed.shooting_date) |sd| allocator.free(sd);
    return probed.record;
}

fn formatCreationTime(allocator: std.mem.Allocator, ct: []const u8) !?[]const u8 {
    if (ct.len < 19) return null;
    const date_buf = try allocator.alloc(u8, 19);
    @memcpy(date_buf[0..10], ct[0..10]);
    date_buf[10] = ' ';
    @memcpy(date_buf[11..19], ct[11..19]);
    return date_buf;
}

fn probeWithFfprobe(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, uuid: []const u8) !VideoProbeResult {
    const res = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{
            "ffprobe",
            "-v", "error",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            file_path,
        },
    });
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }

    if (res.term != .exited or res.term.exited != 0) {
        return error.FfprobeFailed;
    }

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.stdout, .{});
    defer parsed.deinit();

    var out = VideoProbeResult{
        .record = .{ .uuid = try allocator.dupe(u8, uuid) },
    };
    errdefer out.deinit(allocator);

    const root = parsed.value;
    if (root != .object) return out;

    var raw_w: ?i32 = null;
    var raw_h: ?i32 = null;
    var rot: i32 = 0;
    var stream_creation_time: ?[]const u8 = null;

    if (root.object.get("streams")) |streams| {
        if (streams == .array) {
            for (streams.array.items) |stream| {
                if (stream != .object) continue;
                const ctype = stream.object.get("codec_type") orelse continue;
                if (ctype != .string or !std.mem.eql(u8, ctype.string, "video")) continue;

                if (stream.object.get("codec_name")) |v| {
                    if (v == .string) out.record.codec_name = try allocator.dupe(u8, v.string);
                }
                if (stream.object.get("width")) |v| {
                    if (v == .integer) {
                        raw_w = @intCast(v.integer);
                        out.record.width = try std.fmt.allocPrint(allocator, "{d}", .{v.integer});
                    }
                }
                if (stream.object.get("height")) |v| {
                    if (v == .integer) {
                        raw_h = @intCast(v.integer);
                        out.record.height = try std.fmt.allocPrint(allocator, "{d}", .{v.integer});
                    }
                }
                if (stream.object.get("r_frame_rate")) |v| {
                    if (v == .string) out.record.frame_rate = try allocator.dupe(u8, v.string);
                }

                // Primary rotation source: display matrix side_data_list
                if (stream.object.get("side_data_list")) |sdl| {
                    if (sdl == .array) {
                        for (sdl.array.items) |sd| {
                            if (sd != .object) continue;
                            if (sd.object.get("rotation")) |rv| {
                                switch (rv) {
                                    .integer => rot = @intCast(rv.integer),
                                    .float => rot = @intFromFloat(rv.float),
                                    else => {},
                                }
                                if (rot != 0) break;
                            }
                        }
                    }
                }

                if (stream.object.get("tags")) |tags| {
                    if (tags == .object) {
                        if (rot == 0) {
                            if (tags.object.get("rotate")) |rv| {
                                if (rv == .string) {
                                    rot = std.fmt.parseInt(i32, rv.string, 10) catch 0;
                                }
                            }
                        }
                        if (tags.object.get("encoder")) |v| {
                            if (v == .string) out.record.encoder = try allocator.dupe(u8, v.string);
                        }
                        if (tags.object.get("creation_time")) |v| {
                            if (v == .string) {
                                out.record.creation_time = try allocator.dupe(u8, v.string);
                                stream_creation_time = v.string;
                            }
                        }
                    }
                }
                break;
            }
        }
    }

    var format_creation_time: ?[]const u8 = null;
    if (root.object.get("format")) |fmt| {
        if (fmt == .object) {
            if (fmt.object.get("format_name")) |v| {
                if (v == .string) out.record.format_name = try allocator.dupe(u8, v.string);
            }
            if (fmt.object.get("duration")) |v| {
                if (v == .string) out.record.duration = try allocator.dupe(u8, v.string);
            }
            if (fmt.object.get("bit_rate")) |v| {
                if (v == .string) out.record.bit_rate = try allocator.dupe(u8, v.string);
            }
            if (fmt.object.get("tags")) |tags| {
                if (tags == .object) {
                    if (out.record.encoder == null) {
                        if (tags.object.get("encoder")) |v| {
                            if (v == .string) out.record.encoder = try allocator.dupe(u8, v.string);
                        }
                    }
                    if (tags.object.get("creation_time")) |v| {
                        if (v == .string) {
                            format_creation_time = v.string;
                            if (out.record.creation_time == null) {
                                out.record.creation_time = try allocator.dupe(u8, v.string);
                            }
                        }
                    }
                    if (tags.object.get("location")) |v| {
                        if (v == .string) out.record.location = try allocator.dupe(u8, v.string);
                    }
                }
            }
        }
    }

    out.rotation = rot;
    if (raw_w != null and raw_h != null) {
        const is_rotated = rot == 90 or rot == -90 or rot == 270 or rot == -270;
        out.width = if (is_rotated) raw_h else raw_w;
        out.height = if (is_rotated) raw_w else raw_h;
    }

    if (format_creation_time orelse stream_creation_time) |ct| {
        out.shooting_date = try formatCreationTime(allocator, ct);
    }

    return out;
}

// ============================================================================
// Pure-Zig ISO BMFF (MP4 / MOV / M4V) header prober (ffprobe fallback)
// ============================================================================

const max_moov_bytes: usize = 16 * 1024 * 1024;
const mac_to_unix_epoch_secs: u64 = 2082844800; // Seconds between 1904-01-01 and 1970-01-01

fn probeMp4File(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, uuid: []const u8) !VideoProbeResult {
    var file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);

    const file_size = (try file.stat(io)).size;
    var offset: u64 = 0;
    var has_ftyp = false;

    while (offset + 8 <= file_size) {
        var hdr: [16]u8 = undefined;
        const to_read: usize = @intCast(@min(@as(u64, 16), file_size - offset));
        const got = try file.readPositionalAll(io, hdr[0..to_read], offset);
        if (got < 8) break;

        const size32 = std.mem.readInt(u32, hdr[0..4], .big);
        const box_type = hdr[4..8];

        var box_size: u64 = size32;
        var header_len: u64 = 8;
        if (size32 == 1) {
            if (got < 16) break;
            box_size = std.mem.readInt(u64, hdr[8..16], .big);
            header_len = 16;
        } else if (size32 == 0) {
            box_size = file_size - offset;
        }

        if (box_size < header_len or offset + box_size > file_size) break;

        if (std.mem.eql(u8, box_type, "ftyp")) {
            has_ftyp = true;
        } else if (std.mem.eql(u8, box_type, "moov")) {
            const payload_len: usize = @intCast(@min(box_size - header_len, max_moov_bytes));
            const moov_buf = try allocator.alloc(u8, payload_len);
            defer allocator.free(moov_buf);
            const read_n = try file.readPositionalAll(io, moov_buf, offset + header_len);
            var result = try parseMoovPayload(allocator, moov_buf[0..read_n], uuid);
            if (result.record.format_name == null and has_ftyp) {
                result.record.format_name = try allocator.dupe(u8, "mov,mp4,m4a,3gp,3g2,mj2");
            }
            return result;
        }

        offset += box_size;
    }

    return error.NoMoovBox;
}

const BoxHeader = struct {
    box_type: [4]u8,
    payload: []const u8,
    next_offset: usize,
};

fn readBox(buf: []const u8, pos: usize) ?BoxHeader {
    if (pos + 8 > buf.len) return null;
    const size32 = std.mem.readInt(u32, buf[pos..][0..4], .big);
    var box_size: usize = size32;
    var hdr_len: usize = 8;
    if (size32 == 1) {
        if (pos + 16 > buf.len) return null;
        const size64 = std.mem.readInt(u64, buf[pos + 8 ..][0..8], .big);
        if (size64 > buf.len - pos) return null;
        box_size = @intCast(size64);
        hdr_len = 16;
    } else if (size32 == 0) {
        box_size = buf.len - pos;
    }
    if (box_size < hdr_len or pos + box_size > buf.len) return null;
    return .{
        .box_type = buf[pos + 4 ..][0..4].*,
        .payload = buf[pos + hdr_len .. pos + box_size],
        .next_offset = pos + box_size,
    };
}

fn formatUnixTimestamp(allocator: std.mem.Allocator, unix_secs: u64) ![]u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = unix_secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return try std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn rotationFromMatrix(matrix: []const u8) i32 {
    if (matrix.len < 16) return 0;
    // ISO BMFF 3x3 matrix: [a, b, u, c, d, v, x, y, w], where a, b, c, d are signed 16.16 fixed-point.
    const a: i32 = std.mem.readInt(i32, matrix[0..4], .big);
    const b: i32 = std.mem.readInt(i32, matrix[4..8], .big);
    if (a == 0 and b > 0) return 90;
    if (a == 0 and b < 0) return -90;
    if (a < 0 and b == 0) return 180;
    return 0;
}

fn mapFourCCCodec(fourcc: *const [4]u8) []const u8 {
    if (std.mem.eql(u8, fourcc, "avc1") or std.mem.eql(u8, fourcc, "avc3")) return "h264";
    if (std.mem.eql(u8, fourcc, "hvc1") or std.mem.eql(u8, fourcc, "hev1")) return "hevc";
    if (std.mem.eql(u8, fourcc, "av01")) return "av1";
    if (std.mem.eql(u8, fourcc, "vp09") or std.mem.eql(u8, fourcc, "vp08")) return "vp9";
    if (std.mem.eql(u8, fourcc, "mp4v")) return "mpeg4";
    return fourcc;
}

pub fn parseMoovPayload(allocator: std.mem.Allocator, moov: []const u8, uuid: []const u8) !VideoProbeResult {
    var out = VideoProbeResult{
        .record = .{ .uuid = try allocator.dupe(u8, uuid) },
    };
    errdefer out.deinit(allocator);

    var pos: usize = 0;
    while (readBox(moov, pos)) |box| {
        pos = box.next_offset;

        if (std.mem.eql(u8, &box.box_type, "mvhd")) {
            const p = box.payload;
            if (p.len >= 24) {
                const version = p[0];
                var mac_creation: u64 = 0;
                var timescale: u32 = 0;
                var duration: u64 = 0;
                if (version == 0 and p.len >= 20) {
                    mac_creation = std.mem.readInt(u32, p[4..8], .big);
                    timescale = std.mem.readInt(u32, p[12..16], .big);
                    duration = std.mem.readInt(u32, p[16..20], .big);
                } else if (version == 1 and p.len >= 32) {
                    mac_creation = std.mem.readInt(u64, p[4..12], .big);
                    timescale = std.mem.readInt(u32, p[20..24], .big);
                    duration = std.mem.readInt(u64, p[24..32], .big);
                }

                if (mac_creation > mac_to_unix_epoch_secs and out.shooting_date == null) {
                    const unix_secs = mac_creation - mac_to_unix_epoch_secs;
                    const formatted = try formatUnixTimestamp(allocator, unix_secs);
                    out.shooting_date = formatted;
                    if (out.record.creation_time == null) {
                        out.record.creation_time = try allocator.dupe(u8, formatted);
                    }
                }
                if (timescale > 0 and duration > 0 and out.record.duration == null) {
                    const secs = @as(f64, @floatFromInt(duration)) / @as(f64, @floatFromInt(timescale));
                    out.record.duration = try std.fmt.allocPrint(allocator, "{d:.3}", .{secs});
                }
            }
        } else if (std.mem.eql(u8, &box.box_type, "trak")) {
            var tkhd_w: u32 = 0;
            var tkhd_h: u32 = 0;
            var tkhd_rot: i32 = 0;
            var is_video_track = false;
            var stsd_w: u32 = 0;
            var stsd_h: u32 = 0;
            var codec_fourcc: ?[4]u8 = null;

            var tpos: usize = 0;
            while (readBox(box.payload, tpos)) |tbox| {
                tpos = tbox.next_offset;

                if (std.mem.eql(u8, &tbox.box_type, "tkhd")) {
                    const p = tbox.payload;
                    if (p.len >= 84 and p[0] == 0) {
                        tkhd_rot = rotationFromMatrix(p[40..76]);
                        tkhd_w = std.mem.readInt(u32, p[76..80], .big) >> 16;
                        tkhd_h = std.mem.readInt(u32, p[80..84], .big) >> 16;
                    } else if (p.len >= 96 and p[0] == 1) {
                        tkhd_rot = rotationFromMatrix(p[52..88]);
                        tkhd_w = std.mem.readInt(u32, p[88..92], .big) >> 16;
                        tkhd_h = std.mem.readInt(u32, p[92..96], .big) >> 16;
                    }
                } else if (std.mem.eql(u8, &tbox.box_type, "mdia")) {
                    var mpos: usize = 0;
                    while (readBox(tbox.payload, mpos)) |mbox| {
                        mpos = mbox.next_offset;
                        if (std.mem.eql(u8, &mbox.box_type, "hdlr")) {
                            if (mbox.payload.len >= 12 and std.mem.eql(u8, mbox.payload[8..12], "vide")) {
                                is_video_track = true;
                            }
                        } else if (std.mem.eql(u8, &mbox.box_type, "minf")) {
                            var ipos: usize = 0;
                            while (readBox(mbox.payload, ipos)) |ibox| {
                                ipos = ibox.next_offset;
                                if (std.mem.eql(u8, &ibox.box_type, "stbl")) {
                                    var spos: usize = 0;
                                    while (readBox(ibox.payload, spos)) |sbox| {
                                        spos = sbox.next_offset;
                                        if (std.mem.eql(u8, &sbox.box_type, "stsd")) {
                                            // FullBox: 4 bytes version/flags + 4 bytes entry_count + first sample entry
                                            if (sbox.payload.len >= 16) {
                                                const entry_count = std.mem.readInt(u32, sbox.payload[4..8], .big);
                                                if (entry_count > 0) {
                                                    if (readBox(sbox.payload, 8)) |entry| {
                                                        codec_fourcc = entry.box_type;
                                                        // VisualSampleEntry: width @ +24, height @ +26 inside payload
                                                        if (entry.payload.len >= 28) {
                                                            stsd_w = std.mem.readInt(u16, entry.payload[24..26], .big);
                                                            stsd_h = std.mem.readInt(u16, entry.payload[26..28], .big);
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (is_video_track and out.width == null) {
                const raw_w: u32 = if (stsd_w > 0) stsd_w else tkhd_w;
                const raw_h: u32 = if (stsd_h > 0) stsd_h else tkhd_h;
                if (raw_w > 0 and raw_h > 0) {
                    out.rotation = tkhd_rot;
                    const is_rot = tkhd_rot == 90 or tkhd_rot == -90 or tkhd_rot == 270 or tkhd_rot == -270;
                    out.width = @intCast(if (is_rot) raw_h else raw_w);
                    out.height = @intCast(if (is_rot) raw_w else raw_h);
                    out.record.width = try std.fmt.allocPrint(allocator, "{d}", .{raw_w});
                    out.record.height = try std.fmt.allocPrint(allocator, "{d}", .{raw_h});
                }
                if (codec_fourcc) |fcc| {
                    out.record.codec_name = try allocator.dupe(u8, mapFourCCCodec(&fcc));
                }
            }
        }
    }

    return out;
}

test "parseMoovPayload extracts rotated portrait dimensions, codec, duration, and creation date" {
    const allocator = std.testing.allocator;

    // Build synthetic moov containing mvhd + video trak (tkhd with 90-deg rotation + mdia/hdlr/minf/stbl/stsd)
    const makeBox = struct {
        fn build(alloc: std.mem.Allocator, btype: *const [4]u8, payload: []const u8) ![]u8 {
            const out = try alloc.alloc(u8, 8 + payload.len);
            std.mem.writeInt(u32, out[0..4], @intCast(out.len), .big);
            @memcpy(out[4..8], btype);
            @memcpy(out[8..], payload);
            return out;
        }
    }.build;

    // mvhd v0: creation = 2025-06-15 12:00:00 UTC (unix 1749988800), timescale=1000, duration=4500 (4.5s)
    var mvhd_p: [24]u8 = @splat(0);
    std.mem.writeInt(u32, mvhd_p[4..8], @intCast(1749988800 + mac_to_unix_epoch_secs), .big);
    std.mem.writeInt(u32, mvhd_p[12..16], 1000, .big);
    std.mem.writeInt(u32, mvhd_p[16..20], 4500, .big);
    const mvhd = try makeBox(allocator, "mvhd", &mvhd_p);
    defer allocator.free(mvhd);

    // tkhd v0: 1920x1080 with 90-deg rotation matrix (a=0, b=0x00010000)
    var tkhd_p: [84]u8 = @splat(0);
    std.mem.writeInt(i32, tkhd_p[40..44], 0, .big); // a = 0
    std.mem.writeInt(i32, tkhd_p[44..48], 0x00010000, .big); // b = 1.0 -> 90 deg
    std.mem.writeInt(u32, tkhd_p[76..80], 1920 << 16, .big);
    std.mem.writeInt(u32, tkhd_p[80..84], 1080 << 16, .big);
    const tkhd = try makeBox(allocator, "tkhd", &tkhd_p);
    defer allocator.free(tkhd);

    // hdlr with handler "vide"
    var hdlr_p: [24]u8 = @splat(0);
    @memcpy(hdlr_p[8..12], "vide");
    const hdlr = try makeBox(allocator, "hdlr", &hdlr_p);
    defer allocator.free(hdlr);

    // stsd with 1 entry "hvc1" (HEVC) 1920x1080
    var entry_p: [28]u8 = @splat(0);
    std.mem.writeInt(u16, entry_p[24..26], 1920, .big);
    std.mem.writeInt(u16, entry_p[26..28], 1080, .big);
    const entry_box = try makeBox(allocator, "hvc1", &entry_p);
    defer allocator.free(entry_box);

    var stsd_p = std.ArrayList(u8).empty;
    defer stsd_p.deinit(allocator);
    try stsd_p.appendSlice(allocator, &.{ 0, 0, 0, 0, 0, 0, 0, 1 });
    try stsd_p.appendSlice(allocator, entry_box);
    const stsd = try makeBox(allocator, "stsd", stsd_p.items);
    defer allocator.free(stsd);

    const stbl = try makeBox(allocator, "stbl", stsd);
    defer allocator.free(stbl);
    const minf = try makeBox(allocator, "minf", stbl);
    defer allocator.free(minf);

    var mdia_p = std.ArrayList(u8).empty;
    defer mdia_p.deinit(allocator);
    try mdia_p.appendSlice(allocator, hdlr);
    try mdia_p.appendSlice(allocator, minf);
    const mdia = try makeBox(allocator, "mdia", mdia_p.items);
    defer allocator.free(mdia);

    var trak_p = std.ArrayList(u8).empty;
    defer trak_p.deinit(allocator);
    try trak_p.appendSlice(allocator, tkhd);
    try trak_p.appendSlice(allocator, mdia);
    const trak = try makeBox(allocator, "trak", trak_p.items);
    defer allocator.free(trak);

    var moov_p = std.ArrayList(u8).empty;
    defer moov_p.deinit(allocator);
    try moov_p.appendSlice(allocator, mvhd);
    try moov_p.appendSlice(allocator, trak);

    var probed = try parseMoovPayload(allocator, moov_p.items, "test-uuid");
    defer probed.deinit(allocator);

    try std.testing.expectEqual(@as(?i32, 1080), probed.width); // swapped for 90 deg portrait
    try std.testing.expectEqual(@as(?i32, 1920), probed.height);
    try std.testing.expectEqual(@as(i32, 90), probed.rotation);
    try std.testing.expectEqualStrings("2025-06-15 12:00:00", probed.shooting_date.?);
    try std.testing.expectEqualStrings("hevc", probed.record.codec_name.?);
    try std.testing.expectEqualStrings("4.500", probed.record.duration.?);
}

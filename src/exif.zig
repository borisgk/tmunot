const std = @import("std");
const db = @import("db.zig");

/// Pure-Zig Exif 3.0 (CIPA DC-008-2023) metadata parser.
/// Supports:
/// - JPEG APP1 ("Exif\0\0") and PNG eXIf chunks (plus raw TIFF payloads)
/// - Little-endian ("II") and Big-endian ("MM") TIFF headers
/// - IFD0, ExifIFD (0x8769), GPSInfoIFD (0x8825), InteropIFD (0xA005)
/// - All TIFF types + Exif 3.0 UTF-8 (TIFF type 129 / 0x0081)
/// - Exif 3.0 creator/workflow tags (0xA436..0xA43C), OffsetTime* (2.31), environmental tags (2.32)
/// - UserComment (ASCII/UTF-8/UTF-16) and Windows XP* UTF-16LE tags

pub const ExifMetadata = struct {
    shooting_date: ?[]const u8, // YYYY-MM-DD HH:MM:SS
    width: ?i32,
    height: ?i32,
    orientation: u8 = 1, // EXIF Orientation tag (1..8)
};

pub const FullExifResult = struct {
    metadata: ExifMetadata,
    record: db.PhotoExifRecord,
};

const IfdKind = enum {
    ifd0,
    exif,
    gps,
    interop,
};

// TIFF / Exif 3.0 data types
const TYPE_BYTE: u16 = 1;
const TYPE_ASCII: u16 = 2;
const TYPE_SHORT: u16 = 3;
const TYPE_LONG: u16 = 4;
const TYPE_RATIONAL: u16 = 5;
const TYPE_SBYTE: u16 = 6;
const TYPE_UNDEFINED: u16 = 7;
const TYPE_SSHORT: u16 = 8;
const TYPE_SLONG: u16 = 9;
const TYPE_SRATIONAL: u16 = 10;
const TYPE_FLOAT: u16 = 11;
const TYPE_DOUBLE: u16 = 12;
const TYPE_UTF8: u16 = 129; // Exif 3.0 (CIPA DC-008-2023)

const TagEntry = struct {
    ifd: IfdKind,
    tag: u16,
    data_type: u16,
    count: u32,
    bytes: []const u8,
};

/// Single-pass extraction returning both core `ExifMetadata` (date, rotated dimensions, orientation)
/// and the full `db.PhotoExifRecord`.
pub fn extractBothFromBuffer(allocator: std.mem.Allocator, buffer: []const u8, uuid: []const u8) !FullExifResult {
    var record = db.PhotoExifRecord{
        .uuid = try allocator.dupe(u8, uuid),
    };
    errdefer freeRecord(allocator, &record);

    var metadata = ExifMetadata{
        .shooting_date = null,
        .width = null,
        .height = null,
        .orientation = 1,
    };
    errdefer if (metadata.shooting_date) |sd| allocator.free(sd);

    const tiff = findTiffPayload(buffer) orelse return .{
        .metadata = metadata,
        .record = record,
    };

    const parsed_hdr = parseTiffHeader(tiff) orelse return .{
        .metadata = metadata,
        .record = record,
    };

    var ctx = ParseContext{
        .allocator = allocator,
        .tiff = tiff,
        .endian = parsed_hdr.endian,
        .metadata = &metadata,
        .record = &record,
    };

    try ctx.parseAllIfds(parsed_hdr.ifd0_offset);

    if (metadata.orientation >= 5) {
        const tmp = metadata.width;
        metadata.width = metadata.height;
        metadata.height = tmp;
    }

    return .{
        .metadata = metadata,
        .record = record,
    };
}

pub fn extractExifFromBuffer(allocator: std.mem.Allocator, buffer: []const u8) !ExifMetadata {
    var metadata = ExifMetadata{
        .shooting_date = null,
        .width = null,
        .height = null,
        .orientation = 1,
    };
    errdefer if (metadata.shooting_date) |sd| allocator.free(sd);

    const tiff = findTiffPayload(buffer) orelse return metadata;
    const parsed_hdr = parseTiffHeader(tiff) orelse return metadata;

    var ctx = ParseContext{
        .allocator = allocator,
        .tiff = tiff,
        .endian = parsed_hdr.endian,
        .metadata = &metadata,
        .record = null,
    };

    try ctx.parseAllIfds(parsed_hdr.ifd0_offset);

    if (metadata.orientation >= 5) {
        const tmp = metadata.width;
        metadata.width = metadata.height;
        metadata.height = tmp;
    }

    return metadata;
}

pub fn extractFullExifFromBuffer(allocator: std.mem.Allocator, buffer: []const u8, uuid: []const u8) !db.PhotoExifRecord {
    const both = try extractBothFromBuffer(allocator, buffer, uuid);
    if (both.metadata.shooting_date) |sd| allocator.free(sd);
    return both.record;
}

pub fn freeRecord(allocator: std.mem.Allocator, record: *db.PhotoExifRecord) void {
    @setEvalBranchQuota(20000);
    inline for (comptime std.meta.fieldNames(db.PhotoExifRecord)) |field_name| {
        if (comptime !std.mem.eql(u8, field_name, "uuid")) {
            if (@field(record.*, field_name)) |v| {
                allocator.free(v);
                @field(record.*, field_name) = null;
            }
        }
    }
    allocator.free(record.uuid);
}

// ============================================================================
// Container Scanning: JPEG APP1, PNG eXIf, Raw TIFF
// ============================================================================

pub fn findTiffPayload(data: []const u8) ?[]const u8 {
    // 1. JPEG (FF D8)
    if (data.len >= 4 and data[0] == 0xFF and data[1] == 0xD8) {
        var pos: usize = 2;
        while (pos + 2 <= data.len) {
            if (data[pos] != 0xFF) {
                pos += 1;
                continue;
            }
            while (pos < data.len and data[pos] == 0xFF) pos += 1;
            if (pos >= data.len) break;
            const marker = data[pos];
            pos += 1;

            if (marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8)) continue;
            if (marker == 0xD9 or marker == 0xDA) break; // EOI or SOS

            if (pos + 2 > data.len) break;
            const seg_len: usize = std.mem.readInt(u16, data[pos..][0..2], .big);
            if (seg_len < 2 or pos + seg_len > data.len) break;

            if (marker == 0xE1 and seg_len >= 16) {
                const payload = data[pos + 2 .. pos + seg_len];
                if (std.mem.eql(u8, payload[0..6], "Exif\x00\x00")) {
                    return payload[6..];
                }
            }
            pos += seg_len;
        }
        return null;
    }

    // 2. PNG (\x89PNG\r\n\x1a\n) — Exif 3.0 / PNG 1.5 eXIf chunk
    if (data.len >= 20 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        var pos: usize = 8;
        while (pos + 12 <= data.len) {
            const chunk_len: usize = std.mem.readInt(u32, data[pos..][0..4], .big);
            const chunk_type = data[pos + 4 ..][0..4];
            const data_start = pos + 8;
            if (chunk_len > data.len - data_start or data_start + chunk_len + 4 > data.len) break;
            if (std.mem.eql(u8, chunk_type, "eXIf")) {
                return data[data_start .. data_start + chunk_len];
            }
            if (std.mem.eql(u8, chunk_type, "IEND")) break;
            pos = data_start + chunk_len + 4;
        }
        return null;
    }

    // 3. Raw TIFF payload ("II*\0" or "MM\0*")
    if (data.len >= 8) {
        if ((data[0] == 'I' and data[1] == 'I' and data[2] == 0x2A and data[3] == 0x00) or
            (data[0] == 'M' and data[1] == 'M' and data[2] == 0x00 and data[3] == 0x2A))
        {
            return data;
        }
    }

    return null;
}

const TiffHeader = struct {
    endian: std.builtin.Endian,
    ifd0_offset: u32,
};

fn parseTiffHeader(tiff: []const u8) ?TiffHeader {
    if (tiff.len < 8) return null;
    const endian: std.builtin.Endian = if (tiff[0] == 'I' and tiff[1] == 'I')
        .little
    else if (tiff[0] == 'M' and tiff[1] == 'M')
        .big
    else
        return null;

    if (readU16(tiff, 2, endian) != 42) return null;
    const ifd0_offset = readU32(tiff, 4, endian);
    if (ifd0_offset >= tiff.len) return null;
    return .{ .endian = endian, .ifd0_offset = ifd0_offset };
}

inline fn readU16(buf: []const u8, off: usize, endian: std.builtin.Endian) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], endian);
}

inline fn readI16(buf: []const u8, off: usize, endian: std.builtin.Endian) i16 {
    return std.mem.readInt(i16, buf[off..][0..2], endian);
}

inline fn readU32(buf: []const u8, off: usize, endian: std.builtin.Endian) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], endian);
}

inline fn readI32(buf: []const u8, off: usize, endian: std.builtin.Endian) i32 {
    return std.mem.readInt(i32, buf[off..][0..4], endian);
}

fn typeByteSize(data_type: u16) usize {
    return switch (data_type) {
        TYPE_BYTE, TYPE_ASCII, TYPE_SBYTE, TYPE_UNDEFINED, TYPE_UTF8 => 1,
        TYPE_SHORT, TYPE_SSHORT => 2,
        TYPE_LONG, TYPE_SLONG, TYPE_FLOAT => 4,
        TYPE_RATIONAL, TYPE_SRATIONAL, TYPE_DOUBLE => 8,
        else => 0,
    };
}

// ============================================================================
// IFD Walker & Entry Dispatcher
// ============================================================================

const ParseContext = struct {
    allocator: std.mem.Allocator,
    tiff: []const u8,
    endian: std.builtin.Endian,
    metadata: *ExifMetadata,
    record: ?*db.PhotoExifRecord,

    exif_ifd_offset: ?u32 = null,
    gps_ifd_offset: ?u32 = null,
    interop_ifd_offset: ?u32 = null,
    has_date_original: bool = false,
    has_pixel_x: bool = false,
    has_pixel_y: bool = false,

    visited: [16]u32 = @splat(0),
    visited_len: usize = 0,

    fn markVisited(self: *ParseContext, offset: u32) bool {
        for (self.visited[0..self.visited_len]) |v| {
            if (v == offset) return false;
        }
        if (self.visited_len >= self.visited.len) return false;
        self.visited[self.visited_len] = offset;
        self.visited_len += 1;
        return true;
    }

    fn parseAllIfds(self: *ParseContext, ifd0_offset: u32) !void {
        try self.parseIfd(.ifd0, ifd0_offset);
        if (self.exif_ifd_offset) |off| try self.parseIfd(.exif, off);
        if (self.gps_ifd_offset) |off| try self.parseIfd(.gps, off);
        if (self.interop_ifd_offset) |off| try self.parseIfd(.interop, off);
    }

    fn parseIfd(self: *ParseContext, kind: IfdKind, offset: u32) !void {
        if (!self.markVisited(offset)) return;
        const off: usize = offset;
        if (off + 2 > self.tiff.len) return;

        const entry_count: usize = readU16(self.tiff, off, self.endian);
        const max_entries = @min(entry_count, (self.tiff.len - off - 2) / 12);

        var i: usize = 0;
        while (i < max_entries) : (i += 1) {
            const eoff = off + 2 + i * 12;
            const tag = readU16(self.tiff, eoff, self.endian);
            const data_type = readU16(self.tiff, eoff + 2, self.endian);
            const count = readU32(self.tiff, eoff + 4, self.endian);

            const elem_size = typeByteSize(data_type);
            if (elem_size == 0 or count == 0) continue;

            const total_bytes_u64 = @as(u64, count) * @as(u64, elem_size);
            if (total_bytes_u64 > self.tiff.len) continue;
            const total_bytes: usize = @intCast(total_bytes_u64);

            const val_bytes: []const u8 = if (total_bytes <= 4)
                self.tiff[eoff + 8 .. eoff + 8 + total_bytes]
            else blk: {
                const val_off: usize = readU32(self.tiff, eoff + 8, self.endian);
                if (val_off > self.tiff.len or total_bytes > self.tiff.len - val_off) continue;
                break :blk self.tiff[val_off .. val_off + total_bytes];
            };

            const entry = TagEntry{
                .ifd = kind,
                .tag = tag,
                .data_type = data_type,
                .count = count,
                .bytes = val_bytes,
            };

            // Sub-IFD pointers
            if (kind == .ifd0 and tag == 0x8769) {
                if (self.readScalarU32(entry)) |ptr| self.exif_ifd_offset = ptr;
                continue;
            }
            if (kind == .ifd0 and tag == 0x8825) {
                if (self.readScalarU32(entry)) |ptr| self.gps_ifd_offset = ptr;
                continue;
            }
            if (kind == .exif and tag == 0xA005) {
                if (self.readScalarU32(entry)) |ptr| self.interop_ifd_offset = ptr;
                continue;
            }

            try self.handleEntry(entry);
        }
    }

    fn readScalarU32(self: *const ParseContext, e: TagEntry) ?u32 {
        return switch (e.data_type) {
            TYPE_BYTE => if (e.bytes.len >= 1) e.bytes[0] else null,
            TYPE_SHORT => if (e.bytes.len >= 2) readU16(e.bytes, 0, self.endian) else null,
            TYPE_LONG => if (e.bytes.len >= 4) readU32(e.bytes, 0, self.endian) else null,
            else => null,
        };
    }

    fn readScalarI32(self: *const ParseContext, e: TagEntry) ?i32 {
        return switch (e.data_type) {
            TYPE_BYTE => if (e.bytes.len >= 1) @as(i32, e.bytes[0]) else null,
            TYPE_SBYTE => if (e.bytes.len >= 1) @as(i32, @as(i8, @bitCast(e.bytes[0]))) else null,
            TYPE_SHORT => if (e.bytes.len >= 2) @as(i32, readU16(e.bytes, 0, self.endian)) else null,
            TYPE_SSHORT => if (e.bytes.len >= 2) @as(i32, readI16(e.bytes, 0, self.endian)) else null,
            TYPE_LONG => if (e.bytes.len >= 4) @as(i32, @bitCast(readU32(e.bytes, 0, self.endian))) else null,
            TYPE_SLONG => if (e.bytes.len >= 4) readI32(e.bytes, 0, self.endian) else null,
            else => null,
        };
    }

    fn handleEntry(self: *ParseContext, e: TagEntry) !void {
        // Core metadata fast-path (always active)
        switch (e.ifd) {
            .ifd0 => switch (e.tag) {
                0x0100 => { // ImageWidth
                    if (!self.has_pixel_x and self.metadata.width == null) {
                        if (self.readScalarU32(e)) |w| {
                            if (w > 0) self.metadata.width = @intCast(w);
                        }
                    }
                },
                0x0101 => { // ImageLength
                    if (!self.has_pixel_y and self.metadata.height == null) {
                        if (self.readScalarU32(e)) |h| {
                            if (h > 0) self.metadata.height = @intCast(h);
                        }
                    }
                },
                0x0112 => { // Orientation
                    if (self.readScalarU32(e)) |ori| {
                        if (ori >= 1 and ori <= 8) self.metadata.orientation = @intCast(ori);
                    }
                },
                0x0132 => { // DateTime (fallback if DateTimeOriginal absent)
                    if (!self.has_date_original and self.metadata.shooting_date == null) {
                        if (try normalizeIsoDateTime(self.allocator, e.bytes)) |iso| {
                            self.metadata.shooting_date = iso;
                        }
                    }
                },
                else => {},
            },
            .exif => switch (e.tag) {
                0x9003 => { // DateTimeOriginal (preferred)
                    if (try normalizeIsoDateTime(self.allocator, e.bytes)) |iso| {
                        if (self.metadata.shooting_date) |old| self.allocator.free(old);
                        self.metadata.shooting_date = iso;
                        self.has_date_original = true;
                    }
                },
                0xA002 => { // PixelXDimension (preferred over IFD0 ImageWidth)
                    if (self.readScalarU32(e)) |w| {
                        if (w > 0) {
                            self.metadata.width = @intCast(w);
                            self.has_pixel_x = true;
                        }
                    }
                },
                0xA003 => { // PixelYDimension (preferred over IFD0 ImageLength)
                    if (self.readScalarU32(e)) |h| {
                        if (h > 0) {
                            self.metadata.height = @intCast(h);
                            self.has_pixel_y = true;
                        }
                    }
                },
                else => {},
            },
            else => {},
        }

        const rec = self.record orelse return;
        const field_slot = mapTagToField(rec, e.ifd, e.tag) orelse return;
        if (field_slot.* != null) return; // keep first occurrence

        if (try self.formatEntryValue(e)) |formatted| {
            if (formatted.len == 0) {
                self.allocator.free(formatted);
            } else {
                field_slot.* = formatted;
            }
        }
    }

    fn formatEntryValue(self: *const ParseContext, e: TagEntry) !?[]u8 {
        // Tag-specific formatting (human-readable strings, enums, dates, GPS, UTF-16)
        switch (e.ifd) {
            .gps => switch (e.tag) {
                0x0000 => { // GPSVersionID: 4 bytes
                    if (e.bytes.len >= 4) {
                        return try std.fmt.allocPrint(self.allocator, "{d}.{d}.{d}.{d}", .{
                            e.bytes[0], e.bytes[1], e.bytes[2], e.bytes[3],
                        });
                    }
                },
                0x0002, 0x0004, 0x0014, 0x0016 => { // GPSLatitude, GPSLongitude, GPSDest*
                    if (e.data_type == TYPE_RATIONAL and e.count >= 3 and e.bytes.len >= 24) {
                        return try self.formatGpsDms(e.bytes);
                    }
                },
                0x0005 => { // GPSAltitudeRef
                    if (self.readScalarU32(e)) |v| {
                        return try self.allocator.dupe(u8, switch (v) {
                            0 => "Sea level",
                            1 => "Sea level reference",
                            else => "Unknown",
                        });
                    }
                },
                0x0007 => { // GPSTimeStamp (3 rationals HH:MM:SS.ss)
                    if (e.data_type == TYPE_RATIONAL and e.count >= 3 and e.bytes.len >= 24) {
                        const h = self.readRationalF64(e.bytes, 0) orelse 0;
                        const m = self.readRationalF64(e.bytes, 8) orelse 0;
                        const s = self.readRationalF64(e.bytes, 16) orelse 0;
                        return try std.fmt.allocPrint(self.allocator, "{d:0>2}:{d:0>2}:{d:0>5.2}", .{
                            @as(u32, @intFromFloat(@max(0, h))),
                            @as(u32, @intFromFloat(@max(0, m))),
                            @max(0, s),
                        });
                    }
                },
                0x001B, 0x001C => { // GPSProcessingMethod, GPSAreaInformation (UserComment-style header)
                    return try self.decodeEncodedComment(e.bytes);
                },
                0x001D => { // GPSDateStamp: YYYY:MM:DD -> YYYY-MM-DD
                    const raw = trimStringBytes(e.bytes);
                    if (raw.len == 0) return null;
                    const dup = try self.allocator.dupe(u8, raw);
                    if (dup.len >= 10) {
                        if (dup[4] == ':') dup[4] = '-';
                        if (dup[7] == ':') dup[7] = '-';
                    }
                    return dup;
                },
                0x001E => { // GPSDifferential
                    if (self.readScalarU32(e)) |v| {
                        return try self.allocator.dupe(u8, switch (v) {
                            0 => "No differential correction",
                            1 => "Differential correction applied",
                            else => "Unknown",
                        });
                    }
                },
                else => {},
            },
            .interop => switch (e.tag) {
                0x0002 => { // InteroperabilityVersion (4 ASCII digits)
                    return try formatFourDigitVersion(self.allocator, e.bytes, "");
                },
                else => {},
            },
            .ifd0 => switch (e.tag) {
                0x0103 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, compressionName(v), v),
                0x0106 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, photometricName(v), v),
                0x0112 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, orientationName(v), v),
                0x011C => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, planarConfigName(v), v),
                0x0128 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, resolutionUnitName(v), v),
                0x0132 => return try normalizeDateStringAny(self.allocator, e.bytes), // DateTime
                0x0213 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, ycbcrPositioningName(v), v),
                // Binary / huge blobs in IFD0 -> concise summary
                0x012D, 0x02BC, 0x83BB, 0x8649, 0x8773, 0xC4A5, 0xEA1C => {
                    return try std.fmt.allocPrint(self.allocator, "{d} bytes undefined data", .{e.bytes.len});
                },
                // Windows XP* UTF-16LE tags
                0x9C9B, 0x9C9C, 0x9C9D, 0x9C9E, 0x9C9F => {
                    return try decodeUtf16ToUtf8(self.allocator, e.bytes, .little);
                },
                else => {},
            },
            .exif => switch (e.tag) {
                0x829A => { // ExposureTime
                    if (e.data_type == TYPE_RATIONAL and e.bytes.len >= 8) {
                        const num = readU32(e.bytes, 0, self.endian);
                        const den = readU32(e.bytes, 4, self.endian);
                        if (den == 0) return null;
                        if (num == 0) return try self.allocator.dupe(u8, "0 sec.");
                        if (num < den) {
                            const recip = @as(u64, @intFromFloat(@round(@as(f64, @floatFromInt(den)) / @as(f64, @floatFromInt(num)))));
                            return try std.fmt.allocPrint(self.allocator, "1/{d} sec.", .{@max(1, recip)});
                        }
                        const secs = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
                        return try std.fmt.allocPrint(self.allocator, "{d:.1} sec.", .{secs});
                    }
                },
                0x829D => { // FNumber
                    if (self.readRationalF64(e.bytes, 0)) |v| {
                        return try std.fmt.allocPrint(self.allocator, "f/{d:.1}", .{v});
                    }
                },
                0x8822 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, exposureProgramName(v), v),
                0x8830 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, sensitivityTypeName(v), v),
                0x9000 => return try formatFourDigitVersion(self.allocator, e.bytes, "Exif Version "),
                0x9003, 0x9004 => return try normalizeDateStringAny(self.allocator, e.bytes),
                0x9101 => { // ComponentsConfiguration
                    if (e.bytes.len >= 4) {
                        var buf = std.ArrayList(u8).empty;
                        errdefer buf.deinit(self.allocator);
                        for (e.bytes[0..4]) |c| {
                            const name: []const u8 = switch (c) {
                                0 => "-",
                                1 => "Y",
                                2 => "Cb",
                                3 => "Cr",
                                4 => "R",
                                5 => "G",
                                6 => "B",
                                else => "?",
                            };
                            if (buf.items.len > 0) try buf.append(self.allocator, ' ');
                            try buf.appendSlice(self.allocator, name);
                        }
                        return try buf.toOwnedSlice(self.allocator);
                    }
                },
                0x9201, 0x9202, 0x9203, 0x9204, 0x9205 => { // ShutterSpeedValue, ApertureValue, BrightnessValue, ExposureBiasValue, MaxApertureValue
                    if (e.data_type == TYPE_SRATIONAL) {
                        if (self.readSRationalF64(e.bytes, 0)) |v| {
                            return try std.fmt.allocPrint(self.allocator, "{d:.2} EV", .{v});
                        }
                    } else if (e.data_type == TYPE_RATIONAL) {
                        if (self.readRationalF64(e.bytes, 0)) |v| {
                            return try std.fmt.allocPrint(self.allocator, "{d:.2} EV", .{v});
                        }
                    }
                },
                0x9206 => { // SubjectDistance
                    if (self.readRationalF64(e.bytes, 0)) |v| {
                        return try std.fmt.allocPrint(self.allocator, "{d:.2} m", .{v});
                    }
                },
                0x9207 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, meteringModeName(v), v),
                0x9208 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, lightSourceName(v), v),
                0x9209 => if (self.readScalarU32(e)) |v| return try self.allocator.dupe(u8, flashName(v)),
                0x920A => { // FocalLength
                    if (self.readRationalF64(e.bytes, 0)) |v| {
                        return try std.fmt.allocPrint(self.allocator, "{d:.1} mm", .{v});
                    }
                },
                0x927C, 0x8828, 0xA20C, 0xA302, 0xA40B, 0xA462, 0xEA1C => {
                    // MakerNote, OECF, SpatialFrequencyResponse, CFAPattern, DeviceSettingDescription, SourceExposureTimes, Padding
                    return try std.fmt.allocPrint(self.allocator, "{d} bytes undefined data", .{e.bytes.len});
                },
                0x9286 => return try self.decodeEncodedComment(e.bytes), // UserComment (Exif 3.0 UTF-8 / ASCII / UTF-16)
                0x9400 => if (self.readSRationalF64(e.bytes, 0)) |v| return try std.fmt.allocPrint(self.allocator, "{d:.1} C", .{v}),
                0x9401 => if (self.readRationalF64(e.bytes, 0)) |v| return try std.fmt.allocPrint(self.allocator, "{d:.1} %", .{v}),
                0x9402 => if (self.readRationalF64(e.bytes, 0)) |v| return try std.fmt.allocPrint(self.allocator, "{d:.1} hPa", .{v}),
                0x9403 => if (self.readSRationalF64(e.bytes, 0)) |v| return try std.fmt.allocPrint(self.allocator, "{d:.2} m", .{v}),
                0x9404 => if (self.readRationalF64(e.bytes, 0)) |v| return try std.fmt.allocPrint(self.allocator, "{d:.2} mGal", .{v}),
                0x9405 => if (self.readSRationalF64(e.bytes, 0)) |v| return try std.fmt.allocPrint(self.allocator, "{d:.1} deg", .{v}),
                0xA000 => return try formatFourDigitVersion(self.allocator, e.bytes, "FlashPix Version "),
                0xA001 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, colorSpaceName(v), v),
                0xA210 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, resolutionUnitName(v), v),
                0xA217 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, sensingMethodName(v), v),
                0xA300 => { // FileSource
                    if (e.bytes.len >= 1) return try dupeEnum(self.allocator, fileSourceName(e.bytes[0]), e.bytes[0]);
                },
                0xA301 => { // SceneType
                    if (e.bytes.len >= 1) return try dupeEnum(self.allocator, sceneTypeName(e.bytes[0]), e.bytes[0]);
                },
                0xA401 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, customRenderedName(v), v),
                0xA402 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, exposureModeName(v), v),
                0xA403 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, whiteBalanceName(v), v),
                0xA406 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, sceneCaptureTypeName(v), v),
                0xA407 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, gainControlName(v), v),
                0xA408 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, contrastSatSharpName(v), v),
                0xA409 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, contrastSatSharpName(v), v),
                0xA40A => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, sharpnessName(v), v),
                0xA40C => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, subjectDistanceRangeName(v), v),
                0xA432 => { // LensSpecification (4 rationals: min_fl, max_fl, min_f, max_f)
                    if (e.data_type == TYPE_RATIONAL and e.count >= 4 and e.bytes.len >= 32) {
                        const fl1 = self.readRationalF64(e.bytes, 0) orelse 0;
                        const fl2 = self.readRationalF64(e.bytes, 8) orelse 0;
                        const f1 = self.readRationalF64(e.bytes, 16) orelse 0;
                        const f2 = self.readRationalF64(e.bytes, 24) orelse 0;
                        return try std.fmt.allocPrint(self.allocator, "{d:.1}-{d:.1} mm f/{d:.1}-{d:.1}", .{ fl1, fl2, f1, f2 });
                    }
                },
                0xA460 => if (self.readScalarU32(e)) |v| return try dupeEnum(self.allocator, compositeImageName(v), v),
                else => {},
            },
        }

        return try self.formatGeneric(e);
    }

    fn formatGeneric(self: *const ParseContext, e: TagEntry) !?[]u8 {
        switch (e.data_type) {
            TYPE_ASCII, TYPE_UTF8 => {
                const trimmed = trimStringBytes(e.bytes);
                if (trimmed.len == 0) return null;
                return try self.allocator.dupe(u8, trimmed);
            },
            TYPE_BYTE => {
                const n = @min(@as(usize, e.count), 16);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    try out.print(self.allocator, "{d}", .{e.bytes[i]});
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_SBYTE => {
                const n = @min(@as(usize, e.count), 16);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    try out.print(self.allocator, "{d}", .{@as(i8, @bitCast(e.bytes[i]))});
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_SHORT => {
                const n = @min(@as(usize, e.count), 16);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    try out.print(self.allocator, "{d}", .{readU16(e.bytes, i * 2, self.endian)});
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_SSHORT => {
                const n = @min(@as(usize, e.count), 16);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    try out.print(self.allocator, "{d}", .{readI16(e.bytes, i * 2, self.endian)});
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_LONG => {
                const n = @min(@as(usize, e.count), 16);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    try out.print(self.allocator, "{d}", .{readU32(e.bytes, i * 4, self.endian)});
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_SLONG => {
                const n = @min(@as(usize, e.count), 16);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    try out.print(self.allocator, "{d}", .{readI32(e.bytes, i * 4, self.endian)});
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_RATIONAL => {
                const n = @min(@as(usize, e.count), 8);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    const num = readU32(e.bytes, i * 8, self.endian);
                    const den = readU32(e.bytes, i * 8 + 4, self.endian);
                    if (den == 0) {
                        try out.appendSlice(self.allocator, "0");
                    } else if (den == 1 or num % den == 0) {
                        try out.print(self.allocator, "{d}", .{num / den});
                    } else {
                        const v = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
                        try out.print(self.allocator, "{d:.2}", .{v});
                    }
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_SRATIONAL => {
                const n = @min(@as(usize, e.count), 8);
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                for (0..n) |i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    const num = readI32(e.bytes, i * 8, self.endian);
                    const den = readI32(e.bytes, i * 8 + 4, self.endian);
                    if (den == 0) {
                        try out.appendSlice(self.allocator, "0");
                    } else if (den == 1 or @rem(num, den) == 0) {
                        try out.print(self.allocator, "{d}", .{@divTrunc(num, den)});
                    } else {
                        const v = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
                        try out.print(self.allocator, "{d:.2}", .{v});
                    }
                }
                return try out.toOwnedSlice(self.allocator);
            },
            TYPE_FLOAT => {
                if (e.bytes.len >= 4) {
                    const bits = readU32(e.bytes, 0, self.endian);
                    const f: f32 = @bitCast(bits);
                    return try std.fmt.allocPrint(self.allocator, "{d:.3}", .{f});
                }
                return null;
            },
            TYPE_DOUBLE => {
                if (e.bytes.len >= 8) {
                    const bits = std.mem.readInt(u64, e.bytes[0..8], self.endian);
                    const f: f64 = @bitCast(bits);
                    return try std.fmt.allocPrint(self.allocator, "{d:.4}", .{f});
                }
                return null;
            },
            TYPE_UNDEFINED => {
                if (e.bytes.len > 64) {
                    return try std.fmt.allocPrint(self.allocator, "{d} bytes undefined data", .{e.bytes.len});
                }
                const trimmed = trimStringBytes(e.bytes);
                if (trimmed.len > 0 and isPrintableUtf8(trimmed)) {
                    return try self.allocator.dupe(u8, trimmed);
                }
                return try std.fmt.allocPrint(self.allocator, "{d} bytes undefined data", .{e.bytes.len});
            },
            else => return null,
        }
    }

    fn readRationalF64(self: *const ParseContext, bytes: []const u8, off: usize) ?f64 {
        if (off + 8 > bytes.len) return null;
        const num = readU32(bytes, off, self.endian);
        const den = readU32(bytes, off + 4, self.endian);
        if (den == 0) return null;
        return @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    }

    fn readSRationalF64(self: *const ParseContext, bytes: []const u8, off: usize) ?f64 {
        if (off + 8 > bytes.len) return null;
        const num = readI32(bytes, off, self.endian);
        const den = readI32(bytes, off + 4, self.endian);
        if (den == 0) return null;
        return @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    }

    fn formatGpsDms(self: *const ParseContext, bytes: []const u8) !?[]u8 {
        const deg = self.readRationalF64(bytes, 0) orelse return null;
        const min = self.readRationalF64(bytes, 8) orelse return null;
        const sec = self.readRationalF64(bytes, 16) orelse return null;
        // Handle cameras that pack fractional degrees into deg or min
        const d_int = @floor(deg);
        const total_min = min + (deg - d_int) * 60.0;
        const m_int = @floor(total_min);
        const total_sec = sec + (total_min - m_int) * 60.0;
        return try std.fmt.allocPrint(self.allocator, "{d:.0}, {d:.0}, {d:.2}", .{ d_int, m_int, total_sec });
    }

    fn decodeEncodedComment(self: *const ParseContext, bytes: []const u8) !?[]u8 {
        if (bytes.len < 8) {
            const t = trimStringBytes(bytes);
            if (t.len == 0 or !isPrintableUtf8(t)) return null;
            return try self.allocator.dupe(u8, t);
        }
        const prefix = bytes[0..8];
        const body = bytes[8..];
        if (std.mem.eql(u8, prefix, "ASCII\x00\x00\x00") or
            std.mem.eql(u8, prefix, "UTF-8\x00\x00\x00") or
            std.mem.eql(u8, prefix, "\x00\x00\x00\x00\x00\x00\x00\x00"))
        {
            const t = trimStringBytes(body);
            if (t.len == 0 or !isPrintableUtf8(t)) return null;
            return try self.allocator.dupe(u8, t);
        }
        if (std.mem.eql(u8, prefix, "UNICODE\x00")) {
            var endian = self.endian;
            var payload = body;
            if (payload.len >= 2) {
                if (payload[0] == 0xFF and payload[1] == 0xFE) {
                    endian = .little;
                    payload = payload[2..];
                } else if (payload[0] == 0xFE and payload[1] == 0xFF) {
                    endian = .big;
                    payload = payload[2..];
                }
            }
            return try decodeUtf16ToUtf8(self.allocator, payload, endian);
        }
        const t = trimStringBytes(body);
        if (t.len > 0 and isPrintableUtf8(t)) {
            return try self.allocator.dupe(u8, t);
        }
        return null;
    }
};

// ============================================================================
// Tag -> PhotoExifRecord Field Mapping (Exif 2.32 + Exif 3.0)
// ============================================================================

fn mapTagToField(rec: *db.PhotoExifRecord, ifd: IfdKind, tag: u16) ?*?[]const u8 {
    return switch (ifd) {
        .gps => switch (tag) {
            0x0000 => &rec.GPSVersionID,
            0x0001 => &rec.GPSLatitudeRef,
            0x0002 => &rec.GPSLatitude,
            0x0003 => &rec.GPSLongitudeRef,
            0x0004 => &rec.GPSLongitude,
            0x0005 => &rec.GPSAltitudeRef,
            0x0006 => &rec.GPSAltitude,
            0x0007 => &rec.GPSTimeStamp,
            0x0008 => &rec.GPSSatellites,
            0x0009 => &rec.GPSStatus,
            0x000A => &rec.GPSMeasureMode,
            0x000B => &rec.GPSDOP,
            0x000C => &rec.GPSSpeedRef,
            0x000D => &rec.GPSSpeed,
            0x000E => &rec.GPSTrackRef,
            0x000F => &rec.GPSTrack,
            0x0010 => &rec.GPSImgDirectionRef,
            0x0011 => &rec.GPSImgDirection,
            0x0012 => &rec.GPSMapDatum,
            0x0013 => &rec.GPSDestLatitudeRef,
            0x0014 => &rec.GPSDestLatitude,
            0x0015 => &rec.GPSDestLongitudeRef,
            0x0016 => &rec.GPSDestLongitude,
            0x0017 => &rec.GPSDestBearingRef,
            0x0018 => &rec.GPSDestBearing,
            0x0019 => &rec.GPSDestDistanceRef,
            0x001A => &rec.GPSDestDistance,
            0x001B => &rec.GPSProcessingMethod,
            0x001C => &rec.GPSAreaInformation,
            0x001D => &rec.GPSDateStamp,
            0x001E => &rec.GPSDifferential,
            0x001F => &rec.GPSHPositioningError,
            else => null,
        },
        .interop => switch (tag) {
            0x0001 => &rec.InteroperabilityIndex,
            0x0002 => &rec.InteroperabilityVersion,
            0x1000 => &rec.RelatedImageFileFormat,
            0x1001 => &rec.RelatedImageWidth,
            0x1002 => &rec.RelatedImageLength,
            else => null,
        },
        .ifd0 => switch (tag) {
            0x00FE => &rec.NewSubfileType,
            0x0100 => &rec.ImageWidth,
            0x0101 => &rec.ImageLength,
            0x0102 => &rec.BitsPerSample,
            0x0103 => &rec.Compression,
            0x0106 => &rec.PhotometricInterpretation,
            0x010A => &rec.FillOrder,
            0x010D => &rec.DocumentName,
            0x010E => &rec.ImageDescription,
            0x010F => &rec.Make,
            0x0110 => &rec.Model,
            0x0111 => &rec.StripOffsets,
            0x0112 => &rec.Orientation,
            0x0115 => &rec.SamplesPerPixel,
            0x0116 => &rec.RowsPerStrip,
            0x0117 => &rec.StripByteCounts,
            0x011A => &rec.XResolution,
            0x011B => &rec.YResolution,
            0x011C => &rec.PlanarConfiguration,
            0x0128 => &rec.ResolutionUnit,
            0x012D => &rec.TransferFunction,
            0x0131 => &rec.Software,
            0x0132 => &rec.DateTime,
            0x013B => &rec.Artist,
            0x013E => &rec.WhitePoint,
            0x013F => &rec.PrimaryChromaticities,
            0x014A => &rec.SubIFDs,
            0x0156 => &rec.TransferRange,
            0x0200 => &rec.JPEGProc,
            0x0201 => &rec.JPEGInterchangeFormat,
            0x0202 => &rec.JPEGInterchangeFormatLength,
            0x0211 => &rec.YCbCrCoefficients,
            0x0212 => &rec.YCbCrSubSampling,
            0x0213 => &rec.YCbCrPositioning,
            0x0214 => &rec.ReferenceBlackWhite,
            0x02BC => &rec.XMLPacket,
            0x828D => &rec.CFARepeatPatternDim,
            0x828E => &rec.CFAPattern,
            0x828F => &rec.BatteryLevel,
            0x8298 => &rec.Copyright,
            0x83BB => &rec.IPTCNAA,
            0x8649 => &rec.ImageResources,
            0x8773 => &rec.InterColorProfile,
            0x882A => &rec.TimeZoneOffset,
            0x9216 => &rec.TIFFEPStandardID,
            0x9C9B => &rec.XPTitle,
            0x9C9C => &rec.XPComment,
            0x9C9D => &rec.XPAuthor,
            0x9C9E => &rec.XPKeywords,
            0x9C9F => &rec.XPSubject,
            0xC4A5 => &rec.PrintImageMatching,
            0xEA1C => &rec.Padding,
            else => null,
        },
        .exif => switch (tag) {
            0x829A => &rec.ExposureTime,
            0x829D => &rec.FNumber,
            0x8822 => &rec.ExposureProgram,
            0x8824 => &rec.SpectralSensitivity,
            0x8827 => &rec.ISOSpeedRatings,
            0x8828 => &rec.OECF,
            0x8830 => &rec.SensitivityType,
            0x8831 => &rec.StandardOutputSensitivity,
            0x8832 => &rec.RecommendedExposureIndex,
            0x8833 => &rec.@"ISO Speed",
            0x8834 => &rec.@"ISO Speed Latitude yyy",
            0x8835 => &rec.@"ISO Speed Latitude zzz",
            0x9000 => &rec.ExifVersion,
            0x9003 => &rec.DateTimeOriginal,
            0x9004 => &rec.DateTimeDigitized,
            0x9010 => &rec.OffsetTime,
            0x9011 => &rec.OffsetTimeOriginal,
            0x9012 => &rec.OffsetTimeDigitized,
            0x9101 => &rec.ComponentsConfiguration,
            0x9102 => &rec.CompressedBitsPerPixel,
            0x9201 => &rec.ShutterSpeedValue,
            0x9202 => &rec.ApertureValue,
            0x9203 => &rec.BrightnessValue,
            0x9204 => &rec.ExposureBiasValue,
            0x9205 => &rec.MaxApertureValue,
            0x9206 => &rec.SubjectDistance,
            0x9207 => &rec.MeteringMode,
            0x9208 => &rec.LightSource,
            0x9209 => &rec.Flash,
            0x920A => &rec.FocalLength,
            0x9214 => &rec.SubjectArea,
            0x927C => &rec.MakerNote,
            0x9286 => &rec.UserComment,
            0x9290 => &rec.SubsecTime,
            0x9291 => &rec.SubSecTimeOriginal,
            0x9292 => &rec.SubSecTimeDigitized,
            // Exif 2.32 environmental tags
            0x9400 => &rec.Temperature,
            0x9401 => &rec.Humidity,
            0x9402 => &rec.Pressure,
            0x9403 => &rec.WaterDepth,
            0x9404 => &rec.Acceleration,
            0x9405 => &rec.CameraElevationAngle,
            0xA000 => &rec.FlashpixVersion,
            0xA001 => &rec.ColorSpace,
            0xA002 => &rec.PixelXDimension,
            0xA003 => &rec.PixelYDimension,
            0xA004 => &rec.RelatedSoundFile,
            0xA20B => &rec.FlashEnergy,
            0xA20C => &rec.SpatialFrequencyResponse,
            0xA20E => &rec.FocalPlaneXResolution,
            0xA20F => &rec.FocalPlaneYResolution,
            0xA210 => &rec.FocalPlaneResolutionUnit,
            0xA214 => &rec.SubjectLocation,
            0xA215 => &rec.ExposureIndex,
            0xA217 => &rec.SensingMethod,
            0xA300 => &rec.FileSource,
            0xA301 => &rec.SceneType,
            0xA302 => &rec.CFAPattern,
            0xA401 => &rec.CustomRendered,
            0xA402 => &rec.ExposureMode,
            0xA403 => &rec.WhiteBalance,
            0xA404 => &rec.DigitalZoomRatio,
            0xA405 => &rec.FocalLengthIn35mmFilm,
            0xA406 => &rec.SceneCaptureType,
            0xA407 => &rec.GainControl,
            0xA408 => &rec.Contrast,
            0xA409 => &rec.Saturation,
            0xA40A => &rec.Sharpness,
            0xA40B => &rec.DeviceSettingDescription,
            0xA40C => &rec.SubjectDistanceRange,
            0xA420 => &rec.ImageUniqueID,
            0xA430 => &rec.CameraOwnerName,
            0xA431 => &rec.BodySerialNumber,
            0xA432 => &rec.LensSpecification,
            0xA433 => &rec.LensMake,
            0xA434 => &rec.LensModel,
            0xA435 => &rec.LensSerialNumber,
            // Exif 3.0 (CIPA DC-008-2023) UTF-8 creator & workflow tags
            0xA436 => &rec.ImageTitle,
            0xA437 => &rec.Photographer,
            0xA438 => &rec.ImageEditor,
            0xA439 => &rec.CameraFirmware,
            0xA43A => &rec.RAWDevelopingSoftware,
            0xA43B => &rec.ImageEditingSoftware,
            0xA43C => &rec.MetadataEditingSoftware,
            0xA460 => &rec.CompositeImage,
            0xA461 => &rec.SourceImageNumberOfCompositeImage,
            0xA462 => &rec.SourceExposureTimesOfCompositeImage,
            0xA500 => &rec.Gamma,
            0xEA1C => &rec.Padding,
            else => null,
        },
    };
}

// ============================================================================
// String / Encoding Helpers & Exif Enumerations
// ============================================================================

fn trimStringBytes(raw: []const u8) []const u8 {
    var slice = raw;
    if (std.mem.indexOfScalar(u8, slice, 0)) |nul| {
        slice = slice[0..nul];
    }
    return std.mem.trim(u8, slice, " \t\r\n");
}

fn isPrintableUtf8(s: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |b| {
        if (b < 0x20 and b != '\n' and b != '\r' and b != '\t') return false;
    }
    return true;
}

fn normalizeIsoDateTime(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    const s = trimStringBytes(raw);
    if (s.len < 19) return null;
    // Reject all-zero placeholder timestamps like "0000:00:00 00:00:00"
    if (std.mem.startsWith(u8, s, "0000")) return null;
    const out = try allocator.alloc(u8, 19);
    @memcpy(out, s[0..19]);
    if (out[4] == ':') out[4] = '-';
    if (out[7] == ':') out[7] = '-';
    return out;
}

fn normalizeDateStringAny(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    const s = trimStringBytes(raw);
    if (s.len == 0) return null;
    const out = try allocator.dupe(u8, s);
    if (out.len >= 10) {
        if (out[4] == ':') out[4] = '-';
        if (out[7] == ':') out[7] = '-';
    }
    return out;
}

fn formatFourDigitVersion(allocator: std.mem.Allocator, raw: []const u8, prefix: []const u8) !?[]u8 {
    if (raw.len < 4) return null;
    for (raw[0..4]) |c| {
        if (c < '0' or c > '9') return null;
    }
    const major = if (raw[0] == '0') raw[1..2] else raw[0..2];
    const minor = if (raw[3] == '0') raw[2..3] else raw[2..4];
    return try std.fmt.allocPrint(allocator, "{s}{s}.{s}", .{ prefix, major, minor });
}

fn decodeUtf16ToUtf8(allocator: std.mem.Allocator, bytes: []const u8, endian: std.builtin.Endian) !?[]u8 {
    if (bytes.len < 2) return null;
    const num_units = bytes.len / 2;
    var units = try allocator.alloc(u16, num_units);
    defer allocator.free(units);

    var len: usize = 0;
    for (0..num_units) |i| {
        const u = readU16(bytes, i * 2, endian);
        if (u == 0) break;
        units[len] = u;
        len += 1;
    }
    if (len == 0) return null;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var it = std.unicode.Utf16LeIterator.init(units[0..len]);
    while (it.nextCodepoint() catch return null) |cp| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch continue;
        try out.appendSlice(allocator, enc[0..n]);
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len == 0) {
        out.deinit(allocator);
        return null;
    }
    if (trimmed.ptr == out.items.ptr and trimmed.len == out.items.len) {
        return try out.toOwnedSlice(allocator);
    }
    const res = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return res;
}

fn dupeEnum(allocator: std.mem.Allocator, label: ?[]const u8, raw: u32) ![]u8 {
    if (label) |l| return try allocator.dupe(u8, l);
    return try std.fmt.allocPrint(allocator, "{d}", .{raw});
}

fn orientationName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Top-left",
        2 => "Top-right",
        3 => "Bottom-right",
        4 => "Bottom-left",
        5 => "Left-top",
        6 => "Right-top",
        7 => "Right-bottom",
        8 => "Left-bottom",
        else => null,
    };
}

fn compressionName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Uncompressed",
        6 => "JPEG compression",
        else => null,
    };
}

fn photometricName(v: u32) ?[]const u8 {
    return switch (v) {
        2 => "RGB",
        6 => "YCbCr",
        else => null,
    };
}

fn planarConfigName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Chunky format",
        2 => "Planar format",
        else => null,
    };
}

fn resolutionUnitName(v: u32) ?[]const u8 {
    return switch (v) {
        2 => "Inch",
        3 => "Centimeter",
        else => null,
    };
}

fn ycbcrPositioningName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Centered",
        2 => "Co-sited",
        else => null,
    };
}

fn exposureProgramName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Not defined",
        1 => "Manual",
        2 => "Normal program",
        3 => "Aperture priority",
        4 => "Shutter priority",
        5 => "Creative program",
        6 => "Action program",
        7 => "Portrait mode",
        8 => "Landscape mode",
        else => null,
    };
}

fn sensitivityTypeName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Unknown",
        1 => "Standard output sensitivity (SOS)",
        2 => "Recommended exposure index (REI)",
        3 => "ISO speed",
        4 => "SOS and REI",
        5 => "SOS and ISO speed",
        6 => "REI and ISO speed",
        7 => "SOS, REI and ISO speed",
        else => null,
    };
}

fn meteringModeName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Unknown",
        1 => "Average",
        2 => "Center-weighted average",
        3 => "Spot",
        4 => "Multi-spot",
        5 => "Pattern",
        6 => "Partial",
        255 => "Other",
        else => null,
    };
}

fn lightSourceName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Unknown",
        1 => "Daylight",
        2 => "Fluorescent",
        3 => "Tungsten",
        4 => "Flash",
        9 => "Fine weather",
        10 => "Cloudy weather",
        11 => "Shade",
        12 => "Daylight fluorescent",
        13 => "Day white fluorescent",
        14 => "Cool white fluorescent",
        15 => "White fluorescent",
        17 => "Standard light A",
        18 => "Standard light B",
        19 => "Standard light C",
        20 => "D55",
        21 => "D65",
        22 => "D75",
        23 => "D50",
        24 => "ISO studio tungsten",
        255 => "Other light source",
        else => null,
    };
}

fn flashName(v: u32) []const u8 {
    return switch (v) {
        0x00 => "Flash did not fire",
        0x01 => "Flash fired",
        0x05 => "Strobe return light not detected",
        0x07 => "Strobe return light detected",
        0x09 => "Flash fired, compulsory flash mode",
        0x0D => "Flash fired, compulsory flash mode, return light not detected",
        0x0F => "Flash fired, compulsory flash mode, return light detected",
        0x10 => "Flash did not fire, compulsory flash mode",
        0x18 => "Flash did not fire, auto mode",
        0x19 => "Flash fired, auto mode",
        0x1D => "Flash fired, auto mode, return light not detected",
        0x1F => "Flash fired, auto mode, return light detected",
        0x20 => "No flash function",
        0x41 => "Flash fired, red-eye reduction mode",
        0x45 => "Flash fired, red-eye reduction mode, return light not detected",
        0x47 => "Flash fired, red-eye reduction mode, return light detected",
        0x49 => "Flash fired, compulsory flash mode, red-eye reduction mode",
        0x4D => "Flash fired, compulsory flash mode, red-eye reduction mode, return light not detected",
        0x4F => "Flash fired, compulsory flash mode, red-eye reduction mode, return light detected",
        0x59 => "Flash fired, auto mode, red-eye reduction mode",
        0x5D => "Flash fired, auto mode, return light not detected, red-eye reduction mode",
        0x5F => "Flash fired, auto mode, return light detected, red-eye reduction mode",
        else => if ((v & 1) != 0) "Flash fired" else "Flash did not fire",
    };
}

fn colorSpaceName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "sRGB",
        0xFFFF => "Uncalibrated",
        else => null,
    };
}

fn sensingMethodName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Not defined",
        2 => "One-chip color area sensor",
        3 => "Two-chip color area sensor",
        4 => "Three-chip color area sensor",
        5 => "Color sequential area sensor",
        7 => "Trilinear sensor",
        8 => "Color sequential linear sensor",
        else => null,
    };
}

fn fileSourceName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Film scanner",
        2 => "Reflection print scanner",
        3 => "DSC",
        else => null,
    };
}

fn sceneTypeName(v: u32) ?[]const u8 {
    return switch (v) {
        1 => "Directly photographed",
        else => null,
    };
}

fn customRenderedName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Normal process",
        1 => "Custom process",
        else => null,
    };
}

fn exposureModeName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Auto exposure",
        1 => "Manual exposure",
        2 => "Auto bracket",
        else => null,
    };
}

fn whiteBalanceName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Auto white balance",
        1 => "Manual white balance",
        else => null,
    };
}

fn sceneCaptureTypeName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Standard",
        1 => "Landscape",
        2 => "Portrait",
        3 => "Night scene",
        else => null,
    };
}

fn gainControlName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Normal",
        1 => "Low gain up",
        2 => "High gain up",
        3 => "Low gain down",
        4 => "High gain down",
        else => null,
    };
}

fn contrastSatSharpName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Normal",
        1 => "Low",
        2 => "High",
        else => null,
    };
}

fn sharpnessName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Normal",
        1 => "Soft",
        2 => "Hard",
        else => null,
    };
}

fn subjectDistanceRangeName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Unknown",
        1 => "Macro",
        2 => "Close view",
        3 => "Distant view",
        else => null,
    };
}

fn compositeImageName(v: u32) ?[]const u8 {
    return switch (v) {
        0 => "Unknown",
        1 => "Not a composite image",
        2 => "General composite image",
        3 => "Composite image captured while shooting",
        else => null,
    };
}

// ============================================================================
// Unit Tests
// ============================================================================

const SyntheticTiffBuilder = struct {
    allocator: std.mem.Allocator,
    endian: std.builtin.Endian,

    const EntrySpec = struct {
        tag: u16,
        data_type: u16,
        count: u32,
        raw: []const u8,
    };

    fn buildIfd(self: SyntheticTiffBuilder, base_offset: u32, entries: []const EntrySpec) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.allocator);

        var data_buf = std.ArrayList(u8).empty;
        defer data_buf.deinit(self.allocator);

        const ifd_size: usize = 2 + entries.len * 12 + 4;
        var b2: [2]u8 = undefined;
        var b4: [4]u8 = undefined;

        std.mem.writeInt(u16, &b2, @intCast(entries.len), self.endian);
        try out.appendSlice(self.allocator, &b2);

        for (entries) |e| {
            std.mem.writeInt(u16, &b2, e.tag, self.endian);
            try out.appendSlice(self.allocator, &b2);
            std.mem.writeInt(u16, &b2, e.data_type, self.endian);
            try out.appendSlice(self.allocator, &b2);
            std.mem.writeInt(u32, &b4, e.count, self.endian);
            try out.appendSlice(self.allocator, &b4);

            if (e.raw.len <= 4) {
                var inline_val: [4]u8 = @splat(0);
                @memcpy(inline_val[0..e.raw.len], e.raw);
                try out.appendSlice(self.allocator, &inline_val);
            } else {
                const off: u32 = base_offset + @as(u32, @intCast(ifd_size + data_buf.items.len));
                std.mem.writeInt(u32, &b4, off, self.endian);
                try out.appendSlice(self.allocator, &b4);
                try data_buf.appendSlice(self.allocator, e.raw);
                if ((data_buf.items.len & 1) != 0) try data_buf.append(self.allocator, 0);
            }
        }

        // Next IFD offset = 0
        try out.appendSlice(self.allocator, &.{ 0, 0, 0, 0 });
        try out.appendSlice(self.allocator, data_buf.items);
        return out.toOwnedSlice(self.allocator);
    }
};

fn buildTestTiff(allocator: std.mem.Allocator, endian: std.builtin.Endian) ![]u8 {
    const b = SyntheticTiffBuilder{ .allocator = allocator, .endian = endian };

    var ori_val: [2]u8 = undefined;
    std.mem.writeInt(u16, &ori_val, 6, endian); // 6 = Right-top (90 CW -> swaps dims)
    var px_val: [4]u8 = undefined;
    std.mem.writeInt(u32, &px_val, 6000, endian);
    var py_val: [4]u8 = undefined;
    std.mem.writeInt(u32, &py_val, 4000, endian);
    var exp_val: [8]u8 = undefined;
    std.mem.writeInt(u32, exp_val[0..4], 1, endian);
    std.mem.writeInt(u32, exp_val[4..8], 250, endian);
    var fn_val: [8]u8 = undefined;
    std.mem.writeInt(u32, fn_val[0..4], 28, endian);
    std.mem.writeInt(u32, fn_val[4..8], 10, endian);
    var iso_val: [2]u8 = undefined;
    std.mem.writeInt(u16, &iso_val, 400, endian);

    // GPS lat: 32 deg, 4 min, 15.25 sec (1525/100)
    var gps_lat: [24]u8 = undefined;
    std.mem.writeInt(u32, gps_lat[0..4], 32, endian);
    std.mem.writeInt(u32, gps_lat[4..8], 1, endian);
    std.mem.writeInt(u32, gps_lat[8..12], 4, endian);
    std.mem.writeInt(u32, gps_lat[12..16], 1, endian);
    std.mem.writeInt(u32, gps_lat[16..20], 1525, endian);
    std.mem.writeInt(u32, gps_lat[20..24], 100, endian);

    // Exif 3.0 UTF-8 strings (Hebrew + Cyrillic + accented)
    const title_utf8 = "שקיעה בתל אביב\x00";
    const photog_utf8 = "Борис К.\x00";
    const fw_utf8 = "Ver. 3.01\x00";
    const dto = "2026:08:15 18:42:10\x00";
    const offset_orig = "+03:00\x00";
    const user_comment = "UTF-8\x00\x00\x00Café shot";

    // Build IFD0 with placeholder pointers first to know exact offset of ExifIFD and GPSIFD
    const make_str = "SONY\x00";
    const model_str = "ILCE-7M3\x00";
    var exif_ptr_val: [4]u8 = @splat(0);
    var gps_ptr_val: [4]u8 = @splat(0);

    const ifd0_entries_placeholder = [_]SyntheticTiffBuilder.EntrySpec{
        .{ .tag = 0x010F, .data_type = TYPE_ASCII, .count = make_str.len, .raw = make_str },
        .{ .tag = 0x0110, .data_type = TYPE_ASCII, .count = model_str.len, .raw = model_str },
        .{ .tag = 0x0112, .data_type = TYPE_SHORT, .count = 1, .raw = &ori_val },
        .{ .tag = 0x8769, .data_type = TYPE_LONG, .count = 1, .raw = &exif_ptr_val },
        .{ .tag = 0x8825, .data_type = TYPE_LONG, .count = 1, .raw = &gps_ptr_val },
    };
    const ifd0_probe = try b.buildIfd(8, &ifd0_entries_placeholder);
    const exif_ifd_off: u32 = 8 + @as(u32, @intCast(ifd0_probe.len));
    allocator.free(ifd0_probe);

    const exif_entries = [_]SyntheticTiffBuilder.EntrySpec{
        .{ .tag = 0x829A, .data_type = TYPE_RATIONAL, .count = 1, .raw = &exp_val },
        .{ .tag = 0x829D, .data_type = TYPE_RATIONAL, .count = 1, .raw = &fn_val },
        .{ .tag = 0x8827, .data_type = TYPE_SHORT, .count = 1, .raw = &iso_val },
        .{ .tag = 0x9000, .data_type = TYPE_UNDEFINED, .count = 4, .raw = "0300" },
        .{ .tag = 0x9003, .data_type = TYPE_ASCII, .count = dto.len, .raw = dto },
        .{ .tag = 0x9011, .data_type = TYPE_ASCII, .count = offset_orig.len, .raw = offset_orig },
        .{ .tag = 0x9286, .data_type = TYPE_UNDEFINED, .count = user_comment.len, .raw = user_comment },
        .{ .tag = 0xA002, .data_type = TYPE_LONG, .count = 1, .raw = &px_val },
        .{ .tag = 0xA003, .data_type = TYPE_LONG, .count = 1, .raw = &py_val },
        .{ .tag = 0xA436, .data_type = TYPE_UTF8, .count = title_utf8.len, .raw = title_utf8 },
        .{ .tag = 0xA437, .data_type = TYPE_UTF8, .count = photog_utf8.len, .raw = photog_utf8 },
        .{ .tag = 0xA439, .data_type = TYPE_UTF8, .count = fw_utf8.len, .raw = fw_utf8 },
    };
    const exif_ifd = try b.buildIfd(exif_ifd_off, &exif_entries);
    defer allocator.free(exif_ifd);

    const gps_ifd_off: u32 = exif_ifd_off + @as(u32, @intCast(exif_ifd.len));
    const gps_entries = [_]SyntheticTiffBuilder.EntrySpec{
        .{ .tag = 0x0001, .data_type = TYPE_ASCII, .count = 2, .raw = "N\x00" },
        .{ .tag = 0x0002, .data_type = TYPE_RATIONAL, .count = 3, .raw = &gps_lat },
        .{ .tag = 0x001D, .data_type = TYPE_ASCII, .count = 11, .raw = "2026:08:15\x00" },
    };
    const gps_ifd = try b.buildIfd(gps_ifd_off, &gps_entries);
    defer allocator.free(gps_ifd);

    std.mem.writeInt(u32, &exif_ptr_val, exif_ifd_off, endian);
    std.mem.writeInt(u32, &gps_ptr_val, gps_ifd_off, endian);
    const ifd0_entries = [_]SyntheticTiffBuilder.EntrySpec{
        .{ .tag = 0x010F, .data_type = TYPE_ASCII, .count = make_str.len, .raw = make_str },
        .{ .tag = 0x0110, .data_type = TYPE_ASCII, .count = model_str.len, .raw = model_str },
        .{ .tag = 0x0112, .data_type = TYPE_SHORT, .count = 1, .raw = &ori_val },
        .{ .tag = 0x8769, .data_type = TYPE_LONG, .count = 1, .raw = &exif_ptr_val },
        .{ .tag = 0x8825, .data_type = TYPE_LONG, .count = 1, .raw = &gps_ptr_val },
    };
    const ifd0 = try b.buildIfd(8, &ifd0_entries);
    defer allocator.free(ifd0);

    var tiff = std.ArrayList(u8).empty;
    errdefer tiff.deinit(allocator);
    try tiff.appendSlice(allocator, if (endian == .little) "II" else "MM");
    var b2: [2]u8 = undefined;
    var b4: [4]u8 = undefined;
    std.mem.writeInt(u16, &b2, 42, endian);
    try tiff.appendSlice(allocator, &b2);
    std.mem.writeInt(u32, &b4, 8, endian);
    try tiff.appendSlice(allocator, &b4);
    try tiff.appendSlice(allocator, ifd0);
    try tiff.appendSlice(allocator, exif_ifd);
    try tiff.appendSlice(allocator, gps_ifd);
    return tiff.toOwnedSlice(allocator);
}

test "Exif 3.0 parser decodes JPEG APP1 (little & big endian) and PNG eXIf with UTF-8 tags" {
    const allocator = std.testing.allocator;

    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        const tiff = try buildTestTiff(allocator, endian);
        defer allocator.free(tiff);

        // Wrap in JPEG APP1
        var jpg = std.ArrayList(u8).empty;
        defer jpg.deinit(allocator);
        try jpg.appendSlice(allocator, &.{ 0xFF, 0xD8, 0xFF, 0xE1 });
        var seg_len_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &seg_len_buf, @intCast(2 + 6 + tiff.len), .big);
        try jpg.appendSlice(allocator, &seg_len_buf);
        try jpg.appendSlice(allocator, "Exif\x00\x00");
        try jpg.appendSlice(allocator, tiff);
        try jpg.appendSlice(allocator, &.{ 0xFF, 0xD9 });

        var res = try extractBothFromBuffer(allocator, jpg.items, "uuid-1");
        defer {
            if (res.metadata.shooting_date) |sd| allocator.free(sd);
            freeRecord(allocator, &res.record);
        }

        // Core metadata (orientation 6 swaps 6000x4000 -> 4000x6000)
        try std.testing.expectEqual(@as(u8, 6), res.metadata.orientation);
        try std.testing.expectEqual(@as(?i32, 4000), res.metadata.width);
        try std.testing.expectEqual(@as(?i32, 6000), res.metadata.height);
        try std.testing.expectEqualStrings("2026-08-15 18:42:10", res.metadata.shooting_date.?);

        // Standard + Exif 3.0 fields
        try std.testing.expectEqualStrings("SONY", res.record.Make.?);
        try std.testing.expectEqualStrings("ILCE-7M3", res.record.Model.?);
        try std.testing.expectEqualStrings("Right-top", res.record.Orientation.?);
        try std.testing.expectEqualStrings("1/250 sec.", res.record.ExposureTime.?);
        try std.testing.expectEqualStrings("f/2.8", res.record.FNumber.?);
        try std.testing.expectEqualStrings("400", res.record.ISOSpeedRatings.?);
        try std.testing.expectEqualStrings("Exif Version 3.0", res.record.ExifVersion.?);
        try std.testing.expectEqualStrings("+03:00", res.record.OffsetTimeOriginal.?);
        try std.testing.expectEqualStrings("Café shot", res.record.UserComment.?);
        try std.testing.expectEqualStrings("שקיעה בתל אביב", res.record.ImageTitle.?);
        try std.testing.expectEqualStrings("Борис К.", res.record.Photographer.?);
        try std.testing.expectEqualStrings("Ver. 3.01", res.record.CameraFirmware.?);
        try std.testing.expectEqualStrings("32, 4, 15.25", res.record.GPSLatitude.?);
        try std.testing.expectEqualStrings("2026-08-15", res.record.GPSDateStamp.?);

        // Also wrap the exact same TIFF in a PNG eXIf chunk
        var png = std.ArrayList(u8).empty;
        defer png.deinit(allocator);
        try png.appendSlice(allocator, "\x89PNG\r\n\x1a\n");
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(tiff.len), .big);
        try png.appendSlice(allocator, &len_buf);
        try png.appendSlice(allocator, "eXIf");
        try png.appendSlice(allocator, tiff);
        try png.appendSlice(allocator, &.{ 0, 0, 0, 0 }); // dummy CRC
        try png.appendSlice(allocator, &.{ 0, 0, 0, 0, 'I', 'E', 'N', 'D', 0, 0, 0, 0 });

        var png_res = try extractBothFromBuffer(allocator, png.items, "uuid-png");
        defer {
            if (png_res.metadata.shooting_date) |sd| allocator.free(sd);
            freeRecord(allocator, &png_res.record);
        }
        try std.testing.expectEqualStrings("שקיעה בתל אביב", png_res.record.ImageTitle.?);
        try std.testing.expectEqualStrings("2026-08-15 18:42:10", png_res.metadata.shooting_date.?);
    }
}

test "Exif 3.0 parser safely handles malformed, truncated, and cyclic IFDs without leaking" {
    const allocator = std.testing.allocator;
    const bad_inputs = [_][]const u8{
        "",
        "not exif",
        "\xFF\xD8\xFF\xE1\x00\x04",
        "\xFF\xD8\xFF\xE1\x00\x12Exif\x00\x00II\x2A\x00\x08\x00\x00\x00",
        // Cyclic ExifIFD pointer pointing back to offset 8
        "II\x2A\x00\x08\x00\x00\x00\x01\x00\x69\x87\x04\x00\x01\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00",
    };

    for (bad_inputs) |bad| {
        var res = try extractBothFromBuffer(allocator, bad, "bad-uuid");
        if (res.metadata.shooting_date) |sd| allocator.free(sd);
        freeRecord(allocator, &res.record);
    }
}

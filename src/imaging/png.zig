const std = @import("std");
const image = @import("image.zig");

pub const RgbImage = image.RgbImage;

pub const Error = error{
    InvalidPng,
    UnsupportedPng,
    CorruptStream,
    ImageTooLarge,
    OutOfMemory,
};

const png_signature = "\x89PNG\r\n\x1a\n";

const max_pixels: u64 = 200_000_000;

/// Decodes a PNG image (grayscale, gray+alpha, RGB, RGBA, palette; 1/2/4/8/16-bit;
/// non-interlaced or Adam7 interlaced) into an owned 24-bit RGB image.
/// Alpha channels are composited over white (255, 255, 255).
pub fn decode(allocator: std.mem.Allocator, data: []const u8) Error!RgbImage {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], png_signature)) {
        return error.InvalidPng;
    }

    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var interlace: u8 = 0;
    var seen_ihdr = false;

    var palette: [256][3]u8 = @splat(.{ 0, 0, 0 });
    var palette_len: usize = 0;
    var trns_alpha: [256]u8 = @splat(255);
    var has_trns = false;
    var trns_gray: u16 = 0;
    var trns_rgb: [3]u16 = .{ 0, 0, 0 };

    // First pass: collect IHDR, PLTE, tRNS, and total IDAT size.
    var idat_total: usize = 0;
    var idat_count: usize = 0;
    var single_idat: []const u8 = &.{};

    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const chunk_len: usize = std.mem.readInt(u32, data[pos..][0..4], .big);
        const chunk_type = data[pos + 4 ..][0..4];
        const data_start = pos + 8;
        if (chunk_len > data.len - data_start or data_start + chunk_len + 4 > data.len) {
            return error.InvalidPng;
        }
        const payload = data[data_start .. data_start + chunk_len];
        pos = data_start + chunk_len + 4; // skip CRC

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_len != 13) return error.InvalidPng;
            width = std.mem.readInt(u32, payload[0..4], .big);
            height = std.mem.readInt(u32, payload[4..8], .big);
            bit_depth = payload[8];
            color_type = payload[9];
            const compression = payload[10];
            const filter_method = payload[11];
            interlace = payload[12];
            if (width == 0 or height == 0) return error.InvalidPng;
            if (@as(u64, width) * @as(u64, height) > max_pixels) return error.ImageTooLarge;
            if (compression != 0 or filter_method != 0 or interlace > 1) return error.UnsupportedPng;
            if (!isValidColorAndDepth(color_type, bit_depth)) return error.InvalidPng;
            seen_ihdr = true;
        } else if (std.mem.eql(u8, chunk_type, "PLTE")) {
            if (chunk_len % 3 != 0 or chunk_len > 256 * 3) return error.InvalidPng;
            palette_len = chunk_len / 3;
            for (0..palette_len) |i| {
                palette[i] = .{ payload[i * 3], payload[i * 3 + 1], payload[i * 3 + 2] };
            }
        } else if (std.mem.eql(u8, chunk_type, "tRNS")) {
            has_trns = true;
            if (color_type == 3) {
                const n = @min(chunk_len, 256);
                @memcpy(trns_alpha[0..n], payload[0..n]);
            } else if (color_type == 0 and chunk_len >= 2) {
                trns_gray = std.mem.readInt(u16, payload[0..2], .big);
            } else if (color_type == 2 and chunk_len >= 6) {
                trns_rgb[0] = std.mem.readInt(u16, payload[0..2], .big);
                trns_rgb[1] = std.mem.readInt(u16, payload[2..4], .big);
                trns_rgb[2] = std.mem.readInt(u16, payload[4..6], .big);
            }
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            idat_total += chunk_len;
            idat_count += 1;
            single_idat = payload;
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            break;
        }
    }

    if (!seen_ihdr or idat_total == 0) return error.InvalidPng;
    if (color_type == 3 and palette_len == 0) return error.InvalidPng;

    // Gather IDAT stream (zero-copy when single IDAT chunk).
    var idat_owned: ?[]u8 = null;
    defer if (idat_owned) |buf| allocator.free(buf);

    const idat_bytes: []const u8 = if (idat_count == 1)
        single_idat
    else blk: {
        const combined = try allocator.alloc(u8, idat_total);
        idat_owned = combined;
        var dst_pos: usize = 0;
        var scan_pos: usize = 8;
        while (scan_pos + 12 <= data.len) {
            const chunk_len: usize = std.mem.readInt(u32, data[scan_pos..][0..4], .big);
            const chunk_type = data[scan_pos + 4 ..][0..4];
            const data_start = scan_pos + 8;
            if (chunk_len > data.len - data_start or data_start + chunk_len + 4 > data.len) break;
            if (std.mem.eql(u8, chunk_type, "IDAT")) {
                @memcpy(combined[dst_pos .. dst_pos + chunk_len], data[data_start .. data_start + chunk_len]);
                dst_pos += chunk_len;
            } else if (std.mem.eql(u8, chunk_type, "IEND")) {
                break;
            }
            scan_pos = data_start + chunk_len + 4;
        }
        break :blk combined;
    };

    const samples_per_pixel: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.UnsupportedPng,
    };
    const bits_per_pixel: usize = samples_per_pixel * @as(usize, bit_depth);
    const filter_bpp: usize = @max(1, (bits_per_pixel + 7) / 8);

    // Compute exact expected decompressed byte count.
    const expected_raw_len: usize = if (interlace == 0)
        @as(usize, height) * (1 + rowByteLen(width, bits_per_pixel))
    else blk: {
        var total: usize = 0;
        for (0..7) |pass| {
            const pw = adam7PassDim(width, adam7_start_x[pass], adam7_step_x[pass]);
            const ph = adam7PassDim(height, adam7_start_y[pass], adam7_step_y[pass]);
            if (pw > 0 and ph > 0) {
                total += @as(usize, ph) * (1 + rowByteLen(pw, bits_per_pixel));
            }
        }
        break :blk total;
    };

    const raw = try allocator.alloc(u8, expected_raw_len);
    defer allocator.free(raw);

    const window_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window_buf);

    var input_reader: std.Io.Reader = .fixed(idat_bytes);
    var decomp = std.compress.flate.Decompress.init(&input_reader, .zlib, window_buf);
    decomp.reader.readSliceAll(raw) catch return error.CorruptStream;

    var img = try RgbImage.init(allocator, width, height);
    errdefer img.deinit(allocator);

    const ctx = PixelDecodeCtx{
        .color_type = color_type,
        .bit_depth = bit_depth,
        .palette = &palette,
        .palette_len = palette_len,
        .trns_alpha = &trns_alpha,
        .has_trns = has_trns,
        .trns_gray = trns_gray,
        .trns_rgb = trns_rgb,
    };

    if (interlace == 0) {
        const stride = rowByteLen(width, bits_per_pixel);
        var prev_row: ?[]const u8 = null;
        var offset: usize = 0;
        for (0..height) |y| {
            const filter_type = raw[offset];
            const row = raw[offset + 1 .. offset + 1 + stride];
            try unfilterRow(filter_type, row, prev_row, filter_bpp);
            decodeRowToRgb(row, width, ctx, img.pixels[y * @as(usize, width) * 3 ..], 0, 1);
            prev_row = row;
            offset += 1 + stride;
        }
    } else {
        var offset: usize = 0;
        for (0..7) |pass| {
            const pw = adam7PassDim(width, adam7_start_x[pass], adam7_step_x[pass]);
            const ph = adam7PassDim(height, adam7_start_y[pass], adam7_step_y[pass]);
            if (pw == 0 or ph == 0) continue;
            const stride = rowByteLen(pw, bits_per_pixel);
            var prev_row: ?[]const u8 = null;
            for (0..ph) |py| {
                const filter_type = raw[offset];
                const row = raw[offset + 1 .. offset + 1 + stride];
                try unfilterRow(filter_type, row, prev_row, filter_bpp);
                const dst_y = adam7_start_y[pass] + py * adam7_step_y[pass];
                decodeRowToRgb(
                    row,
                    pw,
                    ctx,
                    img.pixels[dst_y * @as(usize, width) * 3 ..],
                    adam7_start_x[pass],
                    adam7_step_x[pass],
                );
                prev_row = row;
                offset += 1 + stride;
            }
        }
    }

    return img;
}

/// Encodes an RgbImage as a valid 8-bit RGB PNG (using Sub scanline filter + zlib deflate).
pub fn encode(allocator: std.mem.Allocator, img: RgbImage) Error![]u8 {
    if (img.width == 0 or img.height == 0) return error.InvalidPng;

    const w: usize = img.width;
    const h: usize = img.height;
    const row_bytes = w * 3;
    const filtered_len = h * (1 + row_bytes);

    const filtered = try allocator.alloc(u8, filtered_len);
    defer allocator.free(filtered);

    // Apply PNG Sub filter (type 1): fast and typically 30-50% smaller than filter 0.
    for (0..h) |y| {
        const src_row = img.pixels[y * row_bytes ..][0..row_bytes];
        const dst_off = y * (1 + row_bytes);
        filtered[dst_off] = 1; // Sub
        const dst_row = filtered[dst_off + 1 ..][0..row_bytes];
        dst_row[0] = src_row[0];
        dst_row[1] = src_row[1];
        dst_row[2] = src_row[2];
        var i: usize = 3;
        while (i < row_bytes) : (i += 1) {
            dst_row[i] = src_row[i] -% src_row[i - 3];
        }
    }

    var comp_out = std.Io.Writer.Allocating.init(allocator);
    defer comp_out.deinit();
    try comp_out.ensureUnusedCapacity(64);

    const comp_window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(comp_window);

    // Heap-allocate Compress (~224 KB) to avoid large thread stack usage.
    const compressor = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(compressor);

    compressor.* = std.compress.flate.Compress.init(
        &comp_out.writer,
        comp_window,
        .zlib,
        .level_4,
    ) catch return error.OutOfMemory;
    compressor.writer.writeAll(filtered) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;

    const idat_payload = comp_out.written();

    // Total PNG size: 8 (sig) + 25 (IHDR) + (12 + idat_payload.len) (IDAT) + 12 (IEND)
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 8 + 25 + 12 + idat_payload.len + 12);

    try out.appendSlice(allocator, png_signature);

    // IHDR chunk
    var ihdr_data: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr_data[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr_data[4..8], img.height, .big);
    ihdr_data[8] = 8; // bit depth
    ihdr_data[9] = 2; // RGB
    ihdr_data[10] = 0; // deflate
    ihdr_data[11] = 0; // adaptive filter
    ihdr_data[12] = 0; // non-interlaced
    try writeChunk(allocator, &out, "IHDR", &ihdr_data);

    // IDAT chunk
    try writeChunk(allocator, &out, "IDAT", idat_payload);

    // IEND chunk
    try writeChunk(allocator, &out, "IEND", &.{});

    return out.toOwnedSlice(allocator);
}

fn writeChunk(allocator: std.mem.Allocator, out: *std.ArrayList(u8), chunk_type: *const [4]u8, payload: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(payload.len), .big);
    try out.appendSlice(allocator, &len_buf);
    try out.appendSlice(allocator, chunk_type);
    try out.appendSlice(allocator, payload);

    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(payload);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try out.appendSlice(allocator, &crc_buf);
}

const adam7_start_x = [7]usize{ 0, 4, 0, 2, 0, 1, 0 };
const adam7_step_x = [7]usize{ 8, 8, 4, 4, 2, 2, 1 };
const adam7_start_y = [7]usize{ 0, 0, 4, 0, 2, 0, 1 };
const adam7_step_y = [7]usize{ 8, 8, 8, 4, 4, 2, 2 };

inline fn adam7PassDim(dim: u32, start: usize, step: usize) u32 {
    if (dim <= start) return 0;
    return @intCast((@as(usize, dim) - start + step - 1) / step);
}

inline fn rowByteLen(width: u32, bits_per_pixel: usize) usize {
    return (@as(usize, width) * bits_per_pixel + 7) / 8;
}

fn isValidColorAndDepth(color_type: u8, bit_depth: u8) bool {
    return switch (color_type) {
        0 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16,
        2, 4, 6 => bit_depth == 8 or bit_depth == 16,
        3 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8,
        else => false,
    };
}

fn unfilterRow(filter_type: u8, row: []u8, prev: ?[]const u8, bpp: usize) Error!void {
    switch (filter_type) {
        0 => {}, // None
        1 => { // Sub
            var i: usize = bpp;
            while (i < row.len) : (i += 1) {
                row[i] +%= row[i - bpp];
            }
        },
        2 => { // Up
            if (prev) |p| {
                for (row, p) |*r, u| {
                    r.* +%= u;
                }
            }
        },
        3 => { // Average
            if (prev) |p| {
                for (0..@min(bpp, row.len)) |i| {
                    row[i] +%= p[i] >> 1;
                }
                var i: usize = bpp;
                while (i < row.len) : (i += 1) {
                    const avg: u8 = @intCast((@as(u16, row[i - bpp]) + @as(u16, p[i])) >> 1);
                    row[i] +%= avg;
                }
            } else {
                var i: usize = bpp;
                while (i < row.len) : (i += 1) {
                    row[i] +%= row[i - bpp] >> 1;
                }
            }
        },
        4 => { // Paeth
            if (prev) |p| {
                for (0..@min(bpp, row.len)) |i| {
                    row[i] +%= p[i];
                }
                var i: usize = bpp;
                while (i < row.len) : (i += 1) {
                    row[i] +%= paethPredictor(row[i - bpp], p[i], p[i - bpp]);
                }
            } else {
                var i: usize = bpp;
                while (i < row.len) : (i += 1) {
                    row[i] +%= row[i - bpp];
                }
            }
        },
        else => return error.InvalidPng,
    }
}

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p: i32 = ai + bi - ci;
    const pa: i32 = @intCast(@abs(p - ai));
    const pb: i32 = @intCast(@abs(p - bi));
    const pc: i32 = @intCast(@abs(p - ci));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

const PixelDecodeCtx = struct {
    color_type: u8,
    bit_depth: u8,
    palette: *const [256][3]u8,
    palette_len: usize,
    trns_alpha: *const [256]u8,
    has_trns: bool,
    trns_gray: u16,
    trns_rgb: [3]u16,
};

inline fn blendOverWhite(c: u8, a: u8) u8 {
    if (a == 255) return c;
    if (a == 0) return 255;
    const v: u32 = @as(u32, c) * @as(u32, a) + 255 * @as(u32, 255 - a) + 127;
    return @intCast(v / 255);
}

inline fn extractSubByte(row: []const u8, px: usize, bit_depth: u8) u8 {
    const bits_per_byte: usize = 8 / @as(usize, bit_depth);
    const byte_val = row[px / bits_per_byte];
    const shift: u3 = @intCast((bits_per_byte - 1 - (px % bits_per_byte)) * @as(usize, bit_depth));
    const mask: u8 = @as(u8, @intCast((@as(u16, 1) << @intCast(bit_depth)) - 1));
    return (byte_val >> shift) & mask;
}

inline fn scaleSubByteGray(val: u8, bit_depth: u8) u8 {
    return switch (bit_depth) {
        1 => if (val != 0) 255 else 0,
        2 => val * 85,
        4 => val * 17,
        else => val,
    };
}

fn decodeRowToRgb(row: []const u8, width: u32, ctx: PixelDecodeCtx, dst_row: []u8, start_x: usize, step_x: usize) void {
    const w: usize = width;
    switch (ctx.color_type) {
        2 => { // RGB
            if (ctx.bit_depth == 8 and step_x == 1 and start_x == 0 and !ctx.has_trns) {
                @memcpy(dst_row[0 .. w * 3], row[0 .. w * 3]);
                return;
            }
            if (ctx.bit_depth == 8) {
                for (0..w) |x| {
                    var r = row[x * 3];
                    var g = row[x * 3 + 1];
                    var b = row[x * 3 + 2];
                    if (ctx.has_trns and r == ctx.trns_rgb[0] and g == ctx.trns_rgb[1] and b == ctx.trns_rgb[2]) {
                        r = 255;
                        g = 255;
                        b = 255;
                    }
                    const di = (start_x + x * step_x) * 3;
                    dst_row[di] = r;
                    dst_row[di + 1] = g;
                    dst_row[di + 2] = b;
                }
            } else { // 16-bit RGB
                for (0..w) |x| {
                    const r16 = std.mem.readInt(u16, row[x * 6 ..][0..2], .big);
                    const g16 = std.mem.readInt(u16, row[x * 6 + 2 ..][0..2], .big);
                    const b16 = std.mem.readInt(u16, row[x * 6 + 4 ..][0..2], .big);
                    var r: u8 = @intCast(r16 >> 8);
                    var g: u8 = @intCast(g16 >> 8);
                    var b: u8 = @intCast(b16 >> 8);
                    if (ctx.has_trns and r16 == ctx.trns_rgb[0] and g16 == ctx.trns_rgb[1] and b16 == ctx.trns_rgb[2]) {
                        r = 255;
                        g = 255;
                        b = 255;
                    }
                    const di = (start_x + x * step_x) * 3;
                    dst_row[di] = r;
                    dst_row[di + 1] = g;
                    dst_row[di + 2] = b;
                }
            }
        },
        6 => { // RGBA
            if (ctx.bit_depth == 8) {
                for (0..w) |x| {
                    const a = row[x * 4 + 3];
                    const di = (start_x + x * step_x) * 3;
                    dst_row[di] = blendOverWhite(row[x * 4], a);
                    dst_row[di + 1] = blendOverWhite(row[x * 4 + 1], a);
                    dst_row[di + 2] = blendOverWhite(row[x * 4 + 2], a);
                }
            } else { // 16-bit RGBA
                for (0..w) |x| {
                    const a = row[x * 8 + 6];
                    const di = (start_x + x * step_x) * 3;
                    dst_row[di] = blendOverWhite(row[x * 8], a);
                    dst_row[di + 1] = blendOverWhite(row[x * 8 + 2], a);
                    dst_row[di + 2] = blendOverWhite(row[x * 8 + 4], a);
                }
            }
        },
        0 => { // Grayscale
            for (0..w) |x| {
                const gray: u8 = if (ctx.bit_depth == 8) blk: {
                    const g = row[x];
                    break :blk if (ctx.has_trns and g == ctx.trns_gray) 255 else g;
                } else if (ctx.bit_depth == 16) blk: {
                    const g16 = std.mem.readInt(u16, row[x * 2 ..][0..2], .big);
                    break :blk if (ctx.has_trns and g16 == ctx.trns_gray) 255 else @as(u8, @intCast(g16 >> 8));
                } else blk: {
                    const raw_v = extractSubByte(row, x, ctx.bit_depth);
                    break :blk if (ctx.has_trns and raw_v == ctx.trns_gray) 255 else scaleSubByteGray(raw_v, ctx.bit_depth);
                };
                const di = (start_x + x * step_x) * 3;
                dst_row[di] = gray;
                dst_row[di + 1] = gray;
                dst_row[di + 2] = gray;
            }
        },
        4 => { // Grayscale + Alpha
            if (ctx.bit_depth == 8) {
                for (0..w) |x| {
                    const g = blendOverWhite(row[x * 2], row[x * 2 + 1]);
                    const di = (start_x + x * step_x) * 3;
                    dst_row[di] = g;
                    dst_row[di + 1] = g;
                    dst_row[di + 2] = g;
                }
            } else { // 16-bit GA
                for (0..w) |x| {
                    const g = blendOverWhite(row[x * 4], row[x * 4 + 2]);
                    const di = (start_x + x * step_x) * 3;
                    dst_row[di] = g;
                    dst_row[di + 1] = g;
                    dst_row[di + 2] = g;
                }
            }
        },
        3 => { // Palette / Indexed
            for (0..w) |x| {
                const idx: usize = if (ctx.bit_depth == 8) row[x] else extractSubByte(row, x, ctx.bit_depth);
                const rgb = if (idx < ctx.palette_len) ctx.palette[idx] else [3]u8{ 0, 0, 0 };
                const a: u8 = if (ctx.has_trns) ctx.trns_alpha[idx] else 255;
                const di = (start_x + x * step_x) * 3;
                dst_row[di] = blendOverWhite(rgb[0], a);
                dst_row[di + 1] = blendOverWhite(rgb[1], a);
                dst_row[di + 2] = blendOverWhite(rgb[2], a);
            }
        },
        else => {},
    }
}

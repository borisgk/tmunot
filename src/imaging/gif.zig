const std = @import("std");
const image = @import("image.zig");

pub const RgbImage = image.RgbImage;

pub const Error = error{
    InvalidGif,
    CorruptLzw,
    ImageTooLarge,
    OutOfMemory,
};

const max_pixels: u64 = 100_000_000;

/// Decodes the first frame of a GIF87a or GIF89a image into an owned 24-bit RGB image.
pub fn decode(allocator: std.mem.Allocator, data: []const u8) Error!RgbImage {
    if (data.len < 13) return error.InvalidGif;
    if (!std.mem.eql(u8, data[0..6], "GIF87a") and !std.mem.eql(u8, data[0..6], "GIF89a")) {
        return error.InvalidGif;
    }

    const canvas_w = std.mem.readInt(u16, data[6..8], .little);
    const canvas_h = std.mem.readInt(u16, data[8..10], .little);
    if (canvas_w == 0 or canvas_h == 0) return error.InvalidGif;
    if (@as(u64, canvas_w) * @as(u64, canvas_h) > max_pixels) return error.ImageTooLarge;

    const lsd_packed = data[10];
    const bg_index = data[11];
    const has_gct = (lsd_packed & 0x80) != 0;
    const gct_size: usize = if (has_gct) (@as(usize, 1) << @intCast((lsd_packed & 0x07) + 1)) else 0;

    var pos: usize = 13;
    var gct: [256][3]u8 = @splat(.{ 0, 0, 0 });
    if (has_gct) {
        const gct_bytes = gct_size * 3;
        if (pos + gct_bytes > data.len) return error.InvalidGif;
        for (0..gct_size) |i| {
            gct[i] = .{ data[pos + i * 3], data[pos + i * 3 + 1], data[pos + i * 3 + 2] };
        }
        pos += gct_bytes;
    }

    var img = try RgbImage.init(allocator, canvas_w, canvas_h);
    errdefer img.deinit(allocator);

    // Fill canvas with background color (or white if no GCT).
    const bg_rgb: [3]u8 = if (has_gct and bg_index < gct_size) gct[bg_index] else .{ 255, 255, 255 };
    var p: usize = 0;
    while (p < img.pixels.len) : (p += 3) {
        img.pixels[p] = bg_rgb[0];
        img.pixels[p + 1] = bg_rgb[1];
        img.pixels[p + 2] = bg_rgb[2];
    }

    var transparent_idx: ?u8 = null;

    while (pos < data.len) {
        const block_id = data[pos];
        pos += 1;

        if (block_id == 0x3B) {
            // Trailer before any image descriptor
            return error.InvalidGif;
        } else if (block_id == 0x21) {
            // Extension block
            if (pos >= data.len) return error.InvalidGif;
            const ext_label = data[pos];
            pos += 1;

            if (ext_label == 0xF9) {
                // Graphic Control Extension
                if (pos >= data.len) return error.InvalidGif;
                const sub_len = data[pos];
                pos += 1;
                if (pos + sub_len > data.len) return error.InvalidGif;
                if (sub_len >= 4) {
                    const gce_flags = data[pos];
                    if ((gce_flags & 0x01) != 0) {
                        transparent_idx = data[pos + 3];
                    } else {
                        transparent_idx = null;
                    }
                }
                pos += sub_len;
                // Consume remaining sub-blocks until terminator 0
                pos = skipSubBlocks(data, pos) orelse return error.InvalidGif;
            } else {
                pos = skipSubBlocks(data, pos) orelse return error.InvalidGif;
            }
        } else if (block_id == 0x2C) {
            // Image Descriptor
            if (pos + 9 > data.len) return error.InvalidGif;
            const left = std.mem.readInt(u16, data[pos..][0..2], .little);
            const top = std.mem.readInt(u16, data[pos + 2 ..][0..2], .little);
            const frame_w = std.mem.readInt(u16, data[pos + 4 ..][0..2], .little);
            const frame_h = std.mem.readInt(u16, data[pos + 6 ..][0..2], .little);
            const img_packed = data[pos + 8];
            pos += 9;

            const has_lct = (img_packed & 0x80) != 0;
            const interlaced = (img_packed & 0x40) != 0;
            const lct_size: usize = if (has_lct) (@as(usize, 1) << @intCast((img_packed & 0x07) + 1)) else 0;

            var lct: [256][3]u8 = undefined;
            if (has_lct) {
                const lct_bytes = lct_size * 3;
                if (pos + lct_bytes > data.len) return error.InvalidGif;
                for (0..lct_size) |i| {
                    lct[i] = .{ data[pos + i * 3], data[pos + i * 3 + 1], data[pos + i * 3 + 2] };
                }
                pos += lct_bytes;
            }

            const active_ct: *const [256][3]u8 = if (has_lct) &lct else &gct;
            const active_ct_len: usize = if (has_lct) lct_size else gct_size;

            if (pos >= data.len) return error.InvalidGif;
            const min_code_size = data[pos];
            pos += 1;
            if (min_code_size < 2 or min_code_size > 11) return error.CorruptLzw;

            // Collect LZW sub-blocks into a contiguous buffer
            var lzw_data = std.ArrayList(u8).empty;
            defer lzw_data.deinit(allocator);
            while (pos < data.len) {
                const sub_len = data[pos];
                pos += 1;
                if (sub_len == 0) break;
                if (pos + sub_len > data.len) return error.InvalidGif;
                try lzw_data.appendSlice(allocator, data[pos .. pos + sub_len]);
                pos += sub_len;
            }

            const total_frame_pixels = @as(usize, frame_w) * @as(usize, frame_h);
            const indices = try allocator.alloc(u8, total_frame_pixels);
            defer allocator.free(indices);

            try decodeLzw(lzw_data.items, min_code_size, indices);

            // Blit first frame onto canvas
            const fw: usize = frame_w;
            const fh: usize = frame_h;
            const cw: usize = canvas_w;
            const ch: usize = canvas_h;

            if (!interlaced) {
                for (0..fh) |y| {
                    const cy = @as(usize, top) + y;
                    if (cy >= ch) continue;
                    blitRow(indices[y * fw ..][0..fw], left, cw, img.pixels[cy * cw * 3 ..], active_ct, active_ct_len, transparent_idx);
                }
            } else {
                const starts = [4]usize{ 0, 4, 2, 1 };
                const steps = [4]usize{ 8, 8, 4, 2 };
                var src_row_idx: usize = 0;
                for (0..4) |pass| {
                    var y = starts[pass];
                    while (y < fh) : (y += steps[pass]) {
                        if (src_row_idx >= fh) break;
                        const cy = @as(usize, top) + y;
                        if (cy < ch) {
                            blitRow(indices[src_row_idx * fw ..][0..fw], left, cw, img.pixels[cy * cw * 3 ..], active_ct, active_ct_len, transparent_idx);
                        }
                        src_row_idx += 1;
                    }
                }
            }

            return img;
        } else if (block_id == 0x00) {
            continue;
        } else {
            return error.InvalidGif;
        }
    }

    return error.InvalidGif;
}

fn blitRow(
    src_indices: []const u8,
    left: u16,
    canvas_w: usize,
    dst_row: []u8,
    ct: *const [256][3]u8,
    ct_len: usize,
    transparent_idx: ?u8,
) void {
    for (src_indices, 0..) |idx, x| {
        const cx = @as(usize, left) + x;
        if (cx >= canvas_w) break;
        if (transparent_idx) |t| {
            if (idx == t) continue;
        }
        const rgb = if (idx < ct_len) ct[idx] else [3]u8{ 0, 0, 0 };
        const di = cx * 3;
        dst_row[di] = rgb[0];
        dst_row[di + 1] = rgb[1];
        dst_row[di + 2] = rgb[2];
    }
}

fn skipSubBlocks(data: []const u8, start: usize) ?usize {
    var pos = start;
    while (pos < data.len) {
        const sub_len = data[pos];
        pos += 1;
        if (sub_len == 0) return pos;
        if (pos + sub_len > data.len) return null;
        pos += sub_len;
    }
    return null;
}

fn decodeLzw(src: []const u8, min_code_size: u8, out: []u8) Error!void {
    const clear_code: u16 = @as(u16, 1) << @intCast(min_code_size);
    const eoi_code: u16 = clear_code + 1;

    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var stack: [4096]u8 = undefined;

    for (0..clear_code) |i| {
        prefix[i] = 0;
        suffix[i] = @intCast(i);
    }

    var code_size: u5 = @as(u5, @intCast(min_code_size)) + 1;
    var next_code: u16 = eoi_code + 1;
    var prev_code: ?u16 = null;
    var first_char: u8 = 0;

    var bit_buf: u32 = 0;
    var bit_count: u5 = 0;
    var src_pos: usize = 0;
    var out_pos: usize = 0;

    while (out_pos < out.len) {
        while (bit_count < code_size) {
            if (src_pos >= src.len) return; // truncated stream: keep decoded pixels
            bit_buf |= @as(u32, src[src_pos]) << bit_count;
            src_pos += 1;
            bit_count += 8;
        }

        const mask: u32 = (@as(u32, 1) << code_size) - 1;
        const code: u16 = @intCast(bit_buf & mask);
        bit_buf >>= code_size;
        bit_count -= code_size;

        if (code == clear_code) {
            code_size = @as(u5, @intCast(min_code_size)) + 1;
            next_code = eoi_code + 1;
            prev_code = null;
            continue;
        }
        if (code == eoi_code) break;

        if (prev_code == null) {
            if (code >= clear_code) return error.CorruptLzw;
            const c = suffix[code];
            out[out_pos] = c;
            out_pos += 1;
            first_char = c;
            prev_code = code;
            continue;
        }

        var stack_len: usize = 0;
        var cur: u16 = undefined;
        if (code < next_code) {
            cur = code;
        } else if (code == next_code) {
            stack[stack_len] = first_char;
            stack_len += 1;
            cur = prev_code.?;
        } else {
            return error.CorruptLzw;
        }

        while (cur >= clear_code) {
            if (stack_len >= stack.len) return error.CorruptLzw;
            stack[stack_len] = suffix[cur];
            stack_len += 1;
            cur = prefix[cur];
        }
        first_char = suffix[cur];
        if (stack_len >= stack.len) return error.CorruptLzw;
        stack[stack_len] = first_char;
        stack_len += 1;

        while (stack_len > 0 and out_pos < out.len) {
            stack_len -= 1;
            out[out_pos] = stack[stack_len];
            out_pos += 1;
        }

        if (next_code < 4096) {
            prefix[next_code] = prev_code.?;
            suffix[next_code] = first_char;
            next_code += 1;
            if (next_code == (@as(u16, 1) << @as(u4, @intCast(code_size))) and code_size < 12) {
                code_size += 1;
            }
        }
        prev_code = code;
    }
}

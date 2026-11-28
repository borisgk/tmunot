const std = @import("std");
const testing = std.testing;
const imaging = @import("../imaging.zig");

fn makeGradientImage(allocator: std.mem.Allocator, w: u32, h: u32) !imaging.RgbImage {
    var img = try imaging.RgbImage.init(allocator, w, h);
    for (0..h) |y| {
        for (0..w) |x| {
            const idx = (y * @as(usize, w) + x) * 3;
            img.pixels[idx] = @intCast((x * 255) / @max(1, w - 1));
            img.pixels[idx + 1] = @intCast((y * 255) / @max(1, h - 1));
            img.pixels[idx + 2] = @intCast(((x + y) * 127) / @max(1, w + h - 2));
        }
    }
    return img;
}

test "fitBox preserves aspect ratio and does not upscale" {
    const d1 = imaging.fitBox(6000, 4000, 1200);
    try testing.expectEqual(@as(u32, 1200), d1.width);
    try testing.expectEqual(@as(u32, 800), d1.height);

    const d2 = imaging.fitBox(4000, 6000, 1200);
    try testing.expectEqual(@as(u32, 800), d2.width);
    try testing.expectEqual(@as(u32, 1200), d2.height);

    const d3 = imaging.fitBox(300, 200, 600);
    try testing.expectEqual(@as(u32, 300), d3.width);
    try testing.expectEqual(@as(u32, 200), d3.height);

    const d4 = imaging.fitBox(1000, 1000, 600);
    try testing.expectEqual(@as(u32, 600), d4.width);
    try testing.expectEqual(@as(u32, 600), d4.height);
}

test "applyOrientation handles all 8 EXIF orientations accurately" {
    const allocator = testing.allocator;
    // 3x2 image with 6 distinct corner/edge markers:
    // Row 0: A(10,0,0), B(20,0,0), C(30,0,0)
    // Row 1: D(40,0,0), E(50,0,0), F(60,0,0)
    var src = try imaging.RgbImage.init(allocator, 3, 2);
    defer src.deinit(allocator);
    const vals = [6]u8{ 10, 20, 30, 40, 50, 60 };
    for (vals, 0..) |v, i| {
        src.pixels[i * 3] = v;
        src.pixels[i * 3 + 1] = 0;
        src.pixels[i * 3 + 2] = 0;
    }

    // 1: identity -> returns null
    try testing.expectEqual(@as(?imaging.RgbImage, null), try imaging.applyOrientation(allocator, src, 1));

    // 2: mirror horizontal -> C B A / F E D
    {
        var dst = (try imaging.applyOrientation(allocator, src, 2)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 3), dst.width);
        try testing.expectEqual(@as(u32, 2), dst.height);
        try testing.expectEqual(@as(u8, 30), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 10), dst.pixels[6]);
        try testing.expectEqual(@as(u8, 60), dst.pixels[9]);
        try testing.expectEqual(@as(u8, 40), dst.pixels[15]);
    }

    // 3: rotate 180 -> F E D / C B A
    {
        var dst = (try imaging.applyOrientation(allocator, src, 3)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 3), dst.width);
        try testing.expectEqual(@as(u32, 2), dst.height);
        try testing.expectEqual(@as(u8, 60), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 40), dst.pixels[6]);
        try testing.expectEqual(@as(u8, 30), dst.pixels[9]);
        try testing.expectEqual(@as(u8, 10), dst.pixels[15]);
    }

    // 4: mirror vertical -> D E F / A B C
    {
        var dst = (try imaging.applyOrientation(allocator, src, 4)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 3), dst.width);
        try testing.expectEqual(@as(u32, 2), dst.height);
        try testing.expectEqual(@as(u8, 40), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 10), dst.pixels[9]);
    }

    // 5: transpose -> 2x3: A D / B E / C F
    {
        var dst = (try imaging.applyOrientation(allocator, src, 5)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 2), dst.width);
        try testing.expectEqual(@as(u32, 3), dst.height);
        try testing.expectEqual(@as(u8, 10), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 40), dst.pixels[3]);
        try testing.expectEqual(@as(u8, 30), dst.pixels[12]);
        try testing.expectEqual(@as(u8, 60), dst.pixels[15]);
    }

    // 6: rotate 90 CW -> 2x3: D A / E B / F C
    {
        var dst = (try imaging.applyOrientation(allocator, src, 6)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 2), dst.width);
        try testing.expectEqual(@as(u32, 3), dst.height);
        try testing.expectEqual(@as(u8, 40), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 10), dst.pixels[3]);
        try testing.expectEqual(@as(u8, 60), dst.pixels[12]);
        try testing.expectEqual(@as(u8, 30), dst.pixels[15]);
    }

    // 7: transverse -> 2x3: F C / E B / D A
    {
        var dst = (try imaging.applyOrientation(allocator, src, 7)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 2), dst.width);
        try testing.expectEqual(@as(u32, 3), dst.height);
        try testing.expectEqual(@as(u8, 60), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 30), dst.pixels[3]);
        try testing.expectEqual(@as(u8, 40), dst.pixels[12]);
        try testing.expectEqual(@as(u8, 10), dst.pixels[15]);
    }

    // 8: rotate 270 CW (90 CCW) -> 2x3: C F / B E / A D
    {
        var dst = (try imaging.applyOrientation(allocator, src, 8)).?;
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 2), dst.width);
        try testing.expectEqual(@as(u32, 3), dst.height);
        try testing.expectEqual(@as(u8, 30), dst.pixels[0]);
        try testing.expectEqual(@as(u8, 60), dst.pixels[3]);
        try testing.expectEqual(@as(u8, 10), dst.pixels[12]);
        try testing.expectEqual(@as(u8, 40), dst.pixels[15]);
    }
}

test "JPEG encode, probe, decode full and shrink-on-load 1/2 1/4 1/8" {
    const allocator = testing.allocator;
    var src = try makeGradientImage(allocator, 320, 240);
    defer src.deinit(allocator);

    const jpg = try imaging.jpeg_enc.encode(allocator, src, 92);
    defer allocator.free(jpg);

    try testing.expectEqual(imaging.ImageFormat.jpeg, imaging.detectFormat(jpg).?);
    const dims = imaging.probeDimensions(jpg).?;
    try testing.expectEqual(@as(u32, 320), dims.width);
    try testing.expectEqual(@as(u32, 240), dims.height);

    // 1/1 full decode
    {
        var dec = try imaging.jpeg_dec.decodeScaled(allocator, jpg, .full);
        defer dec.deinit(allocator);
        try testing.expectEqual(@as(u32, 320), dec.width);
        try testing.expectEqual(@as(u32, 240), dec.height);

        // Verify low mean absolute error across the gradient
        var sum_err: u64 = 0;
        for (src.pixels, dec.pixels) |a, b| {
            sum_err += @abs(@as(i32, a) - @as(i32, b));
        }
        const mae = @as(f64, @floatFromInt(sum_err)) / @as(f64, @floatFromInt(src.pixels.len));
        try testing.expect(mae < 4.0);
    }

    // 1/2 shrink decode (target 160)
    {
        var dec = try imaging.decodeForTarget(allocator, jpg, 160);
        defer dec.deinit(allocator);
        try testing.expectEqual(@as(u32, 160), dec.width);
        try testing.expectEqual(@as(u32, 120), dec.height);
    }

    // 1/4 shrink decode (target 80)
    {
        var dec = try imaging.decodeForTarget(allocator, jpg, 80);
        defer dec.deinit(allocator);
        try testing.expectEqual(@as(u32, 80), dec.width);
        try testing.expectEqual(@as(u32, 60), dec.height);
    }

    // 1/8 shrink decode (target 40)
    {
        var dec = try imaging.decodeForTarget(allocator, jpg, 40);
        defer dec.deinit(allocator);
        try testing.expectEqual(@as(u32, 40), dec.width);
        try testing.expectEqual(@as(u32, 30), dec.height);
    }
}

test "SIMD resizer catmull_rom and lanczos3 produce accurate output" {
    const allocator = testing.allocator;
    var src = try makeGradientImage(allocator, 200, 150);
    defer src.deinit(allocator);

    for ([_]imaging.Filter{ .catmull_rom, .lanczos3 }) |filter| {
        var dst = try imaging.resize.resizeRgb(allocator, src, 80, 60, filter);
        defer dst.deinit(allocator);
        try testing.expectEqual(@as(u32, 80), dst.width);
        try testing.expectEqual(@as(u32, 60), dst.height);

        // Top-left near (0,0,0), bottom-right near (255,255,127)
        try testing.expect(dst.pixels[0] < 10);
        try testing.expect(dst.pixels[1] < 10);
        const last = (59 * 80 + 79) * 3;
        try testing.expect(dst.pixels[last] > 245);
        try testing.expect(dst.pixels[last + 1] > 245);
    }
}

test "PNG encode and decode lossless round-trip + probe" {
    const allocator = testing.allocator;
    var src = try makeGradientImage(allocator, 97, 63);
    defer src.deinit(allocator);

    const png_bytes = try imaging.png.encode(allocator, src);
    defer allocator.free(png_bytes);

    try testing.expectEqual(imaging.ImageFormat.png, imaging.detectFormat(png_bytes).?);
    const dims = imaging.probeDimensions(png_bytes).?;
    try testing.expectEqual(@as(u32, 97), dims.width);
    try testing.expectEqual(@as(u32, 63), dims.height);

    var dec = try imaging.png.decode(allocator, png_bytes);
    defer dec.deinit(allocator);
    try testing.expectEqual(@as(u32, 97), dec.width);
    try testing.expectEqual(@as(u32, 63), dec.height);
    try testing.expectEqualSlices(u8, src.pixels, dec.pixels);
}

fn buildSyntheticPng(
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
    palette: ?[]const u8,
    trns: ?[]const u8,
    raw_scanlines: []const u8,
) ![]u8 {
    var comp_out = std.Io.Writer.Allocating.init(allocator);
    defer comp_out.deinit();
    try comp_out.ensureUnusedCapacity(64);

    const comp_window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(comp_window);
    const compressor = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(compressor);

    compressor.* = try std.compress.flate.Compress.init(&comp_out.writer, comp_window, .zlib, .level_4);
    try compressor.writer.writeAll(raw_scanlines);
    try compressor.finish();

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x89PNG\r\n\x1a\n");

    const appendChunk = struct {
        fn call(alloc: std.mem.Allocator, list: *std.ArrayList(u8), ctype: *const [4]u8, payload: []const u8) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @intCast(payload.len), .big);
            try list.appendSlice(alloc, &b4);
            try list.appendSlice(alloc, ctype);
            try list.appendSlice(alloc, payload);
            var crc = std.hash.Crc32.init();
            crc.update(ctype);
            crc.update(payload);
            std.mem.writeInt(u32, &b4, crc.final(), .big);
            try list.appendSlice(alloc, &b4);
        }
    }.call;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = interlace;
    try appendChunk(allocator, &out, "IHDR", &ihdr);

    if (palette) |p| try appendChunk(allocator, &out, "PLTE", p);
    if (trns) |t| try appendChunk(allocator, &out, "tRNS", t);
    try appendChunk(allocator, &out, "IDAT", comp_out.written());
    try appendChunk(allocator, &out, "IEND", &.{});

    return out.toOwnedSlice(allocator);
}

test "PNG decoder handles RGBA alpha blend, palette+tRNS, grayscale, and all 5 filter types" {
    const allocator = testing.allocator;

    // 1. RGBA 2x1: pixel 0 opaque red (200, 10, 20, 255), pixel 1 transparent black (0, 0, 0, 0 -> white)
    {
        const raw = [_]u8{
            0, // Filter None
            200, 10, 20, 255,
            0,   0,  0,  0,
        };
        const bytes = try buildSyntheticPng(allocator, 2, 1, 8, 6, 0, null, null, &raw);
        defer allocator.free(bytes);

        var img = try imaging.png.decode(allocator, bytes);
        defer img.deinit(allocator);
        try testing.expectEqualSlices(u8, &.{ 200, 10, 20, 255, 255, 255 }, img.pixels);
    }

    // 2. Palette 2x1 with tRNS: idx 0 = green opaque, idx 1 = blue 50% alpha
    {
        const plte = [_]u8{ 0, 200, 0, 0, 0, 200 };
        const trns = [_]u8{ 255, 0 };
        const raw = [_]u8{ 0, 0, 1 };
        const bytes = try buildSyntheticPng(allocator, 2, 1, 8, 3, 0, &plte, &trns, &raw);
        defer allocator.free(bytes);

        var img = try imaging.png.decode(allocator, bytes);
        defer img.deinit(allocator);
        try testing.expectEqualSlices(u8, &.{ 0, 200, 0, 255, 255, 255 }, img.pixels);
    }

    // 3. Grayscale 8-bit 2x5 testing all 5 scanline filters (None, Sub, Up, Average, Paeth)
    // Expected grayscale values per row:
    // Row 0 (None):    [10, 30]
    // Row 1 (Sub):     raw [20, 15] -> [20, 35]
    // Row 2 (Up):      raw [5, 10]  -> [25, 45]
    // Row 3 (Average): raw [10, 20] -> x=0: 10+(25>>1)=22, x=1: 20+((22+45)>>1)=53
    // Row 4 (Paeth):   raw [3, 7]   -> x=0: 3+22=25, x=1: 7+paeth(25,53,22)=7+53=60
    {
        const raw = [_]u8{
            0, 10, 30,
            1, 20, 15,
            2, 5,  10,
            3, 10, 20,
            4, 3,  7,
        };
        const bytes = try buildSyntheticPng(allocator, 2, 5, 8, 0, 0, null, null, &raw);
        defer allocator.free(bytes);

        var img = try imaging.png.decode(allocator, bytes);
        defer img.deinit(allocator);
        const expected_gray = [10]u8{ 10, 30, 20, 35, 25, 45, 22, 53, 25, 60 };
        for (expected_gray, 0..) |g, i| {
            try testing.expectEqual(g, img.pixels[i * 3]);
            try testing.expectEqual(g, img.pixels[i * 3 + 1]);
            try testing.expectEqual(g, img.pixels[i * 3 + 2]);
        }
    }
}

test "GIF89a decoder decodes valid 2x2 image with transparency" {
    const allocator = testing.allocator;
    // Minimal 2x2 GIF89a:
    // GCT (4 entries): 0=red(255,0,0), 1=green(0,255,0), 2=blue(0,0,255), 3=white(255,255,255)
    // Background index = 3 (white). GCE transparent index = 2.
    // Pixels (indices): 0, 1, 2(transparent -> white), 0
    // LZW min_code_size=2 -> clear=4, eoi=5, codes (LSB-first):
    // 4 (3b:100), 0 (3b:000), 1 (3b:001), 2 (3b:010 -> next_code=8, code_size becomes 4),
    // 0 (4b:0000), 5 (4b:0101)
    // byte0 = 0b01_000_100 = 0x44
    // byte1 = 0b0000_010_0 = 0x04
    // byte2 = 0b0000_0101  = 0x05
    const gif_bytes = [_]u8{
        'G', 'I', 'F', '8', '9', 'a',
        2,   0,   2,   0, // 2x2
        0x91, // GCT flag=1, color res=1, size=2^(1+1)=4
        3,    // bg index = 3 (white)
        0,    // aspect
        // Global color table (4 * 3 bytes)
        255, 0,   0,
        0,   255, 0,
        0,   0,   255,
        255, 255, 255,
        // Graphic Control Extension (transparent index = 2)
        0x21, 0xF9, 4, 0x01, 0, 0, 2, 0,
        // Image Descriptor (0, 0, 2, 2, packed=0)
        0x2C, 0, 0, 0, 0, 2, 0, 2, 0, 0,
        // LZW min_code_size = 2, sub-block len = 3, data, terminator = 0
        2, 3, 0x44, 0x04, 0x05, 0,
        // Trailer
        0x3B,
    };

    try testing.expectEqual(imaging.ImageFormat.gif, imaging.detectFormat(&gif_bytes).?);
    const dims = imaging.probeDimensions(&gif_bytes).?;
    try testing.expectEqual(@as(u32, 2), dims.width);
    try testing.expectEqual(@as(u32, 2), dims.height);

    var img = try imaging.gif.decode(allocator, &gif_bytes);
    defer img.deinit(allocator);
    try testing.expectEqual(@as(u32, 2), img.width);
    try testing.expectEqual(@as(u32, 2), img.height);
    try testing.expectEqualSlices(u8, &.{
        255, 0,   0, // idx 0: red
        0,   255, 0, // idx 1: green
        255, 255, 255, // idx 2: transparent -> bg white
        255, 0,   0, // idx 0: red
    }, img.pixels);
}

test "corrupted and truncated inputs return errors without leaking memory" {
    const allocator = testing.allocator;

    const bad_inputs = [_][]const u8{
        "",
        "not an image",
        "\xFF\xD8",
        "\xFF\xD8\xFF\xC0\x00\x05\x08\x00\x10",
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0DIHDR",
        "GIF89a\x00\x00\x00\x00\x00\x00\x00",
    };

    for (bad_inputs) |bad| {
        const res = imaging.decodeForTarget(allocator, bad, 600);
        try testing.expect(std.meta.isError(res));
    }
}

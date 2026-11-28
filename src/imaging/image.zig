const std = @import("std");

pub const Dimensions = struct {
    width: u32,
    height: u32,
};

/// Packed 24-bit RGB image (row-major, 3 bytes per pixel: R, G, B).
pub const RgbImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !RgbImage {
        const len = @as(usize, width) * @as(usize, height) * 3;
        const pixels = try allocator.alloc(u8, len);
        return .{
            .width = width,
            .height = height,
            .pixels = pixels,
        };
    }

    pub fn deinit(self: *RgbImage, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.pixels = &.{};
        self.width = 0;
        self.height = 0;
    }

    pub inline fn rowStride(self: RgbImage) usize {
        return @as(usize, self.width) * 3;
    }
};

/// Computes target dimensions preserving aspect ratio so both sides fit within max_size.
/// Does not upscale images already within max_size.
pub fn fitBox(width: u32, height: u32, max_size: u32) Dimensions {
    if (width == 0 or height == 0 or max_size == 0) return .{ .width = @max(1, width), .height = @max(1, height) };
    if (width <= max_size and height <= max_size) return .{ .width = width, .height = height };

    if (width >= height) {
        const new_h: u32 = @max(1, @as(u32, @intCast((@as(u64, height) * max_size + width / 2) / width)));
        return .{ .width = max_size, .height = new_h };
    } else {
        const new_w: u32 = @max(1, @as(u32, @intCast((@as(u64, width) * max_size + height / 2) / height)));
        return .{ .width = new_w, .height = max_size };
    }
}

/// Applies EXIF Orientation tag (1..8). Returns a new owned RgbImage if transformed,
/// or null if orientation == 1 (or invalid/identity) meaning caller can keep `src` as-is.
pub fn applyOrientation(allocator: std.mem.Allocator, src: RgbImage, orientation: u8) !?RgbImage {
    if (orientation <= 1 or orientation > 8) return null;

    const w: usize = src.width;
    const h: usize = src.height;
    const swaps = orientation >= 5;
    const dst_w: u32 = if (swaps) src.height else src.width;
    const dst_h: u32 = if (swaps) src.width else src.height;

    var dst = try RgbImage.init(allocator, dst_w, dst_h);
    errdefer dst.deinit(allocator);

    const src_stride = w * 3;
    const dst_stride = @as(usize, dst_w) * 3;

    switch (orientation) {
        // 2: Mirror horizontal
        2 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..];
                const drow = dst.pixels[y * dst_stride ..];
                for (0..w) |x| {
                    const dx = (w - 1 - x) * 3;
                    const sx = x * 3;
                    drow[dx] = srow[sx];
                    drow[dx + 1] = srow[sx + 1];
                    drow[dx + 2] = srow[sx + 2];
                }
            }
        },
        // 3: Rotate 180
        3 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..];
                const drow = dst.pixels[(h - 1 - y) * dst_stride ..];
                for (0..w) |x| {
                    const dx = (w - 1 - x) * 3;
                    const sx = x * 3;
                    drow[dx] = srow[sx];
                    drow[dx + 1] = srow[sx + 1];
                    drow[dx + 2] = srow[sx + 2];
                }
            }
        },
        // 4: Mirror vertical
        4 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..][0..src_stride];
                const drow = dst.pixels[(h - 1 - y) * dst_stride ..][0..dst_stride];
                @memcpy(drow, srow);
            }
        },
        // 5: Mirror horizontal and rotate 270 CW (transpose: (x, y) -> (y, x))
        5 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..];
                for (0..w) |x| {
                    const sx = x * 3;
                    const di = x * dst_stride + y * 3;
                    dst.pixels[di] = srow[sx];
                    dst.pixels[di + 1] = srow[sx + 1];
                    dst.pixels[di + 2] = srow[sx + 2];
                }
            }
        },
        // 6: Rotate 90 CW: (x, y) -> (h - 1 - y, x)
        6 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..];
                const dx = (h - 1 - y) * 3;
                for (0..w) |x| {
                    const sx = x * 3;
                    const di = x * dst_stride + dx;
                    dst.pixels[di] = srow[sx];
                    dst.pixels[di + 1] = srow[sx + 1];
                    dst.pixels[di + 2] = srow[sx + 2];
                }
            }
        },
        // 7: Mirror horizontal and rotate 90 CW (transverse: (x, y) -> (h - 1 - y, w - 1 - x))
        7 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..];
                const dx = (h - 1 - y) * 3;
                for (0..w) |x| {
                    const sx = x * 3;
                    const di = (w - 1 - x) * dst_stride + dx;
                    dst.pixels[di] = srow[sx];
                    dst.pixels[di + 1] = srow[sx + 1];
                    dst.pixels[di + 2] = srow[sx + 2];
                }
            }
        },
        // 8: Rotate 270 CW (90 CCW): (x, y) -> (y, w - 1 - x)
        8 => {
            for (0..h) |y| {
                const srow = src.pixels[y * src_stride ..];
                const dx = y * 3;
                for (0..w) |x| {
                    const sx = x * 3;
                    const di = (w - 1 - x) * dst_stride + dx;
                    dst.pixels[di] = srow[sx];
                    dst.pixels[di + 1] = srow[sx + 1];
                    dst.pixels[di + 2] = srow[sx + 2];
                }
            }
        },
        else => unreachable,
    }

    return dst;
}

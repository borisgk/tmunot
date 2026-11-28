const std = @import("std");

pub const image = @import("imaging/image.zig");
pub const probe = @import("imaging/probe.zig");
pub const jpeg_dec = @import("imaging/jpeg_dec.zig");
pub const resize = @import("imaging/resize.zig");
pub const jpeg_enc = @import("imaging/jpeg_enc.zig");
pub const png = @import("imaging/png.zig");
pub const gif = @import("imaging/gif.zig");

pub const Dimensions = image.Dimensions;
pub const RgbImage = image.RgbImage;
pub const Filter = resize.Filter;
pub const ImageFormat = probe.ImageFormat;

pub const fitBox = image.fitBox;
pub const applyOrientation = image.applyOrientation;
pub const probeDimensions = probe.probeDimensions;
pub const detectFormat = probe.detectFormat;

/// Decodes JPEG (with DCT shrink-on-load for `target_max`), PNG, or GIF from memory.
pub fn decodeForTarget(allocator: std.mem.Allocator, data: []const u8, target_max: u32) !RgbImage {
    const fmt = probe.detectFormat(data) orelse return error.UnsupportedImageFormat;
    return switch (fmt) {
        .jpeg => blk: {
            const dims = probe.probeDimensions(data) orelse return error.InvalidJpeg;
            const scale = jpeg_dec.chooseDctScale(dims.width, dims.height, target_max);
            break :blk jpeg_dec.decodeScaled(allocator, data, scale);
        },
        .png => png.decode(allocator, data),
        .gif => gif.decode(allocator, data),
    };
}

/// Resizes `src` to fit within `max_size × max_size` preserving aspect ratio (no upscaling).
/// Returns `null` if `src` already fits within `max_size`.
pub fn resizeToFit(allocator: std.mem.Allocator, src: RgbImage, max_size: u32, filter: Filter) !?RgbImage {
    const target = fitBox(src.width, src.height, max_size);
    if (target.width == src.width and target.height == src.height) return null;
    return try resize.resizeRgb(allocator, src, target.width, target.height, filter);
}

/// Encodes `img` to PNG when `ext` is `"png"`, otherwise baseline JPEG at `quality` (1..100).
pub fn encodeByExtension(allocator: std.mem.Allocator, img: RgbImage, ext: []const u8, quality: u8) ![]u8 {
    if (std.ascii.eqlIgnoreCase(ext, "png")) {
        return try png.encode(allocator, img);
    }
    return try jpeg_enc.encode(allocator, img, quality);
}

/// Writes `bytes` to `path` using `std.Io`.
pub fn writeFileAll(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var writer = file.writer(io, &.{});
    try writer.interface.writeAll(bytes);
}

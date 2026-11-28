const std = @import("std");
const image = @import("image.zig");

pub const Dimensions = image.Dimensions;

pub const ImageFormat = enum {
    jpeg,
    png,
    gif,
};

pub fn detectFormat(data: []const u8) ?ImageFormat {
    if (data.len >= 2 and data[0] == 0xFF and data[1] == 0xD8) return .jpeg;
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return .png;
    if (data.len >= 6 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) return .gif;
    return null;
}

/// Fast zero-decode header dimension probe for JPEG, PNG, and GIF.
pub fn probeDimensions(data: []const u8) ?Dimensions {
    const fmt = detectFormat(data) orelse return null;
    return switch (fmt) {
        .jpeg => probeJpeg(data),
        .png => probePng(data),
        .gif => probeGif(data),
    };
}

fn probePng(data: []const u8) ?Dimensions {
    if (data.len < 24) return null;
    if (!std.mem.eql(u8, data[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    if (w == 0 or h == 0) return null;
    return .{ .width = w, .height = h };
}

fn probeGif(data: []const u8) ?Dimensions {
    if (data.len < 10) return null;
    const w = std.mem.readInt(u16, data[6..8], .little);
    const h = std.mem.readInt(u16, data[8..10], .little);
    if (w == 0 or h == 0) return null;
    return .{ .width = w, .height = h };
}

fn probeJpeg(data: []const u8) ?Dimensions {
    var pos: usize = 2;
    while (pos + 2 <= data.len) {
        // Find 0xFF marker prefix
        if (data[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        while (pos < data.len and data[pos] == 0xFF) pos += 1;
        if (pos >= data.len) return null;

        const marker = data[pos];
        pos += 1;

        if (marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8)) continue;
        if (marker == 0xD9 or marker == 0xDA) return null; // EOI or SOS before SOF

        if (pos + 2 > data.len) return null;
        const seg_len: usize = std.mem.readInt(u16, data[pos..][0..2], .big);
        if (seg_len < 2 or pos + seg_len > data.len) return null;

        // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
        const is_sof = (marker >= 0xC0 and marker <= 0xC3) or
            (marker >= 0xC5 and marker <= 0xC7) or
            (marker >= 0xC9 and marker <= 0xCB) or
            (marker >= 0xCD and marker <= 0xCF);
        if (is_sof) {
            if (seg_len < 7) return null;
            const h = std.mem.readInt(u16, data[pos + 3 ..][0..2], .big);
            const w = std.mem.readInt(u16, data[pos + 5 ..][0..2], .big);
            if (w == 0 or h == 0) return null;
            return .{ .width = w, .height = h };
        }

        pos += seg_len;
    }
    return null;
}

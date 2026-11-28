const std = @import("std");
const image = @import("image.zig");

pub const RgbImage = image.RgbImage;

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

// Standard ITU-T T.81 Annex K quantization tables (in natural row-major order)
const std_luma_qt = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
};

const std_chroma_qt = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
};

// Standard Annex K Huffman tables
const dc_luma_bits = [16]u8{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
const dc_luma_vals = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

const dc_chroma_bits = [16]u8{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 };
const dc_chroma_vals = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

const ac_luma_bits = [16]u8{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125 };
const ac_luma_vals = [_]u8{
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
    0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
    0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
    0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
    0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
    0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
};

const ac_chroma_bits = [16]u8{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 119 };
const ac_chroma_vals = [_]u8{
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
    0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
    0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
    0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
    0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
    0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
};

const EncHuffCode = struct {
    code: u16 = 0,
    len: u5 = 0,
};

fn buildEncHuffTable(comptime bits: [16]u8, comptime vals: []const u8) [256]EncHuffCode {
    @setEvalBranchQuota(10000);
    var table: [256]EncHuffCode = @splat(.{});
    var code: u16 = 0;
    var vi: usize = 0;
    for (1..17) |len| {
        for (0..bits[len - 1]) |_| {
            table[vals[vi]] = .{ .code = code, .len = @intCast(len) };
            code += 1;
            vi += 1;
        }
        code <<= 1;
    }
    return table;
}

const dc_luma_enc = buildEncHuffTable(dc_luma_bits, &dc_luma_vals);
const dc_chroma_enc = buildEncHuffTable(dc_chroma_bits, &dc_chroma_vals);
const ac_luma_enc = buildEncHuffTable(ac_luma_bits, &ac_luma_vals);
const ac_chroma_enc = buildEncHuffTable(ac_chroma_bits, &ac_chroma_vals);

/// Fast Loeffler 1D 8-point integer FDCT (11 multiplies vs 64!), executed 8-wide in SIMD!
/// Output scale matches standard JPEG orthonormal DCT (DC of constant 100 = 800).
inline fn fdct1d8(v0: @Vector(8, i32), v1: @Vector(8, i32), v2: @Vector(8, i32), v3: @Vector(8, i32), v4: @Vector(8, i32), v5: @Vector(8, i32), v6: @Vector(8, i32), v7: @Vector(8, i32)) [8]@Vector(8, i32) {
    const V = @Vector(8, i32);
    const tmp0 = v0 + v7;
    const tmp7 = v0 - v7;
    const tmp1 = v1 + v6;
    const tmp6 = v1 - v6;
    const tmp2 = v2 + v5;
    const tmp5 = v2 - v5;
    const tmp3 = v3 + v4;
    const tmp4 = v3 - v4;

    // Even part (Q13)
    const tmp10 = tmp0 + tmp3;
    const tmp13 = tmp0 - tmp3;
    const tmp11 = tmp1 + tmp2;
    const tmp12 = tmp1 - tmp2;

    const z1 = (tmp12 + tmp13) * @as(V, @splat(4433)); // 0.541196100 * 8192
    const shift11: @Vector(8, u5) = @splat(11);
    const round11: V = @splat(1 << 10);

    const out0 = (tmp10 + tmp11) << @as(@Vector(8, u5), @splat(2));
    const out4 = (tmp10 - tmp11) << @as(@Vector(8, u5), @splat(2));
    const out2 = (z1 + tmp13 * @as(V, @splat(6270)) + round11) >> shift11; // 0.765366865 * 8192
    const out6 = (z1 - tmp12 * @as(V, @splat(15137)) + round11) >> shift11; // 1.847759065 * 8192

    // Odd part (Q13)
    const o_z1 = tmp4 + tmp7;
    const o_z2 = tmp5 + tmp6;
    const o_z3 = tmp4 + tmp6;
    const o_z4 = tmp5 + tmp7;
    const o_z5 = (o_z3 + o_z4) * @as(V, @splat(9633)); // 1.175875602 * 8192

    const t4 = tmp4 * @as(V, @splat(2446)); // 0.298631336 * 8192
    const t5 = tmp5 * @as(V, @splat(16819)); // 2.053119869 * 8192
    const t6 = tmp6 * @as(V, @splat(25172)); // 3.072711026 * 8192
    const t7 = tmp7 * @as(V, @splat(12299)); // 1.501321110 * 8192

    const oz1 = o_z1 * @as(V, @splat(-7373)); // -0.899976223 * 8192
    const oz2 = o_z2 * @as(V, @splat(-20995)); // -2.562915447 * 8192
    const oz3 = o_z3 * @as(V, @splat(-16069)) + o_z5; // -1.961570560 * 8192
    const oz4 = o_z4 * @as(V, @splat(-3196)) + o_z5; // -0.390180644 * 8192

    const out7 = (t4 + oz1 + oz3 + round11) >> shift11;
    const out5 = (t5 + oz2 + oz4 + round11) >> shift11;
    const out3 = (t6 + oz2 + oz3 + round11) >> shift11;
    const out1 = (t7 + oz1 + oz4 + round11) >> shift11;

    return .{ out0, out1, out2, out3, out4, out5, out6, out7 };
}

fn transpose8x8(r: [8]@Vector(8, i32)) [8]@Vector(8, i32) {
    var out: [8]@Vector(8, i32) = undefined;
    inline for (0..8) |i| {
        out[i] = .{ r[0][i], r[1][i], r[2][i], r[3][i], r[4][i], r[5][i], r[6][i], r[7][i] };
    }
    return out;
}

fn fdct8x8(block: *const [64]i32, out: *[64]i32) void {
    const V = @Vector(8, i32);
    // Pass 1: Vertical 1D Loeffler DCT across all 8 columns in SIMD (output scaled by 4x = <<2)
    const p1 = fdct1d8(
        block[0..8].*,
        block[8..16].*,
        block[16..24].*,
        block[24..32].*,
        block[32..40].*,
        block[40..48].*,
        block[48..56].*,
        block[56..64].*,
    );
    // Transpose 8x8 -> Pass 2: Horizontal 1D Loeffler DCT across all 8 rows in SIMD (total scale 16x -> /2 = 8x -> orthonormal*8!)
    // Wait: Loeffler 1D with <<2 has gain sqrt(8)*4? Let's check DC of constant 100:
    // Pass 1: tmp10 = 400, tmp11 = 400, out0 = (800)<<2 = 3200.
    // Pass 2: tmp10 = 12800, tmp11 = 12800, out0 = (25600)<<2 = 102400.
    // Desired DC of constant 100 is 800 -> 102400 / 128 = 800! (Exact shift: >> 7 with rounding +64!)
    const t = transpose8x8(p1);
    const p2 = fdct1d8(t[0], t[1], t[2], t[3], t[4], t[5], t[6], t[7]);
    const final = transpose8x8(p2);

    const round7: V = @splat(64);
    const shift7: @Vector(8, u5) = @splat(7);
    inline for (0..8) |y| {
        const row = (final[y] + round7) >> shift7;
        out[y * 8 ..][0..8].* = row;
    }
}

const BitWriter = struct {
    allocator: std.mem.Allocator,
    out: std.ArrayList(u8),
    buf: u64 = 0,
    bits: u8 = 0,

    fn init(allocator: std.mem.Allocator, cap: usize) !BitWriter {
        return .{
            .allocator = allocator,
            .out = try std.ArrayList(u8).initCapacity(allocator, cap),
        };
    }

    fn deinit(self: *BitWriter) void {
        self.out.deinit(self.allocator);
    }

    inline fn putBitsFast(self: *BitWriter, code: u32, len: u6) void {
        @setRuntimeSafety(false);
        const shift: u6 = @intCast(@as(u7, 64) - self.bits - len);
        self.buf |= @as(u64, code) << shift;
        self.bits += len;

        if (self.bits >= 32) {
            const w: u32 = @intCast(self.buf >> 32);
            const inv = ~w;
            if (((inv -% 0x0101_0101) & ~inv & 0x8080_8080) == 0) {
                const ptr = self.out.items.ptr + self.out.items.len;
                std.mem.writeInt(u32, ptr[0..4], w, .big);
                self.out.items.len += 4;
                self.buf <<= 32;
                self.bits -= 32;
                return;
            }
            self.drainBytesFast();
        }
    }

    noinline fn drainBytesFast(self: *BitWriter) void {
        @setRuntimeSafety(false);
        while (self.bits >= 8) {
            const byte: u8 = @intCast(self.buf >> 56);
            self.buf <<= 8;
            self.bits -= 8;
            self.out.appendAssumeCapacity(byte);
            if (byte == 0xFF) {
                self.out.appendAssumeCapacity(0x00);
            }
        }
    }

    fn flushBits(self: *BitWriter) !void {
        try self.out.ensureUnusedCapacity(self.allocator, 32);
        self.drainBytesFast();
        if (self.bits > 0) {
            const pad_len: u6 = @intCast(8 - self.bits);
            const pad_val: u32 = (@as(u32, 1) << @intCast(pad_len)) - 1;
            self.putBitsFast(pad_val, pad_len);
            self.drainBytesFast();
        }
    }
};

inline fn bitCategory(val: i32) u5 {
    const abs_v: u32 = @intCast(if (val < 0) -val else val);
    if (abs_v == 0) return 0;
    return @intCast(32 - @clz(abs_v));
}

inline fn encodeBlock(
    bw: *BitWriter,
    dct: *const [64]i32,
    inv_qt: *const [64]i32,
    dc_table: *const [256]EncHuffCode,
    ac_table: *const [256]EncHuffCode,
    dc_pred: *i32,
) void {
    @setRuntimeSafety(false);
    // Quantize in zigzag order using fixed-point reciprocal multiplication (Q16, zero integer division!)
    var qblk: [64]i32 = undefined;
    var last_nz: usize = 0;
    inline for (0..64) |k| {
        const c = dct[zigzag[k]];
        const iq = inv_qt[k];
        const q = if (c >= 0)
            (c * iq + (1 << 15)) >> 16
        else
            -(((-c) * iq + (1 << 15)) >> 16);
        qblk[k] = q;
        if (k > 0 and q != 0) last_nz = k;
    }

    // DC coefficient (combined code + magnitude bits in 1 putBitsFast call!)
    const dc_diff = qblk[0] - dc_pred.*;
    dc_pred.* = qblk[0];
    const dc_cat = bitCategory(dc_diff);
    const dc_code = dc_table[dc_cat];
    if (dc_cat > 0) {
        const bits_val: u32 = if (dc_diff > 0)
            @intCast(dc_diff)
        else
            @intCast(dc_diff + ((@as(i32, 1) << dc_cat) - 1));
        bw.putBitsFast((@as(u32, dc_code.code) << dc_cat) | bits_val, @as(u6, dc_code.len) + dc_cat);
    } else {
        bw.putBitsFast(dc_code.code, dc_code.len);
    }

    // AC coefficients (combined Huffman code + magnitude bits in 1 putBitsFast call!)
    var run: u8 = 0;
    var k: usize = 1;
    while (k <= last_nz) : (k += 1) {
        const v = qblk[k];
        if (v == 0) {
            run += 1;
            continue;
        }
        while (run >= 16) {
            const zrl = ac_table[0xF0];
            bw.putBitsFast(zrl.code, zrl.len);
            run -= 16;
        }
        const cat = bitCategory(v);
        const sym: u8 = (run << 4) | @as(u8, cat);
        const ac_code = ac_table[sym];
        const bits_val: u32 = if (v > 0)
            @intCast(v)
        else
            @intCast(v + ((@as(i32, 1) << cat) - 1));
        bw.putBitsFast((@as(u32, ac_code.code) << cat) | bits_val, @as(u6, ac_code.len) + cat);
        run = 0;
    }

    if (last_nz < 63) {
        const eob = ac_table[0x00];
        bw.putBitsFast(eob.code, eob.len);
    }
}

fn scaleQuantTable(base: *const [64]u8, quality: u8, out_zz: *[64]u8, out_inv_zz: *[64]i32) void {
    const q: i32 = std.math.clamp(@as(i32, quality), 1, 100);
    const s: i32 = if (q < 50) @divTrunc(5000, q) else 200 - 2 * q;
    for (0..64) |k| {
        const nat = zigzag[k];
        const v = @divTrunc(@as(i32, base[nat]) * s + 50, 100);
        const clamped: u8 = @intCast(std.math.clamp(v, 1, 255));
        out_zz[k] = clamped;
        out_inv_zz[k] = @divTrunc((1 << 16) + @divTrunc(@as(i32, clamped), 2), @as(i32, clamped));
    }
}

fn writeMarkerU16(list: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u16) !void {
    try list.append(allocator, @intCast(val >> 8));
    try list.append(allocator, @intCast(val & 0xFF));
}

fn writeDht(list: *std.ArrayList(u8), allocator: std.mem.Allocator, info: u8, bits: *const [16]u8, vals: []const u8) !void {
    try list.appendSlice(allocator, &.{ 0xFF, 0xC4 });
    try writeMarkerU16(list, allocator, @intCast(2 + 1 + 16 + vals.len));
    try list.append(allocator, info);
    try list.appendSlice(allocator, bits);
    try list.appendSlice(allocator, vals);
}

/// Encodes an RgbImage as baseline 4:2:0 JPEG bytes. Caller owns returned slice.
pub fn encode(allocator: std.mem.Allocator, img: RgbImage, quality: u8) ![]u8 {
    if (img.width == 0 or img.height == 0 or img.width > 65535 or img.height > 65535) {
        return error.InvalidImageDimensions;
    }

    var qt_luma_zz: [64]u8 = undefined;
    var qt_chroma_zz: [64]u8 = undefined;
    var inv_luma_zz: [64]i32 = undefined;
    var inv_chroma_zz: [64]i32 = undefined;
    scaleQuantTable(&std_luma_qt, quality, &qt_luma_zz, &inv_luma_zz);
    scaleQuantTable(&std_chroma_qt, quality, &qt_chroma_zz, &inv_chroma_zz);

    const est_cap = @max(@as(usize, 4096), (@as(usize, img.width) * @as(usize, img.height)) / 2);
    var bw = try BitWriter.init(allocator, est_cap);
    errdefer bw.deinit();

    // SOI + JFIF APP0
    try bw.out.appendSlice(allocator, &.{
        0xFF, 0xD8,
        0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
    });

    // DQT luma (0) & chroma (1)
    try bw.out.appendSlice(allocator, &.{ 0xFF, 0xDB, 0x00, 0x43, 0x00 });
    try bw.out.appendSlice(allocator, &qt_luma_zz);
    try bw.out.appendSlice(allocator, &.{ 0xFF, 0xDB, 0x00, 0x43, 0x01 });
    try bw.out.appendSlice(allocator, &qt_chroma_zz);

    // SOF0 (Baseline DCT, 8-bit, 3 components, 4:2:0)
    try bw.out.appendSlice(allocator, &.{ 0xFF, 0xC0, 0x00, 0x11, 0x08 });
    try writeMarkerU16(&bw.out, allocator, @intCast(img.height));
    try writeMarkerU16(&bw.out, allocator, @intCast(img.width));
    try bw.out.appendSlice(allocator, &.{
        0x03,
        0x01, 0x22, 0x00, // Y: 2x2, qt 0
        0x02, 0x11, 0x01, // Cb: 1x1, qt 1
        0x03, 0x11, 0x01, // Cr: 1x1, qt 1
    });

    // DHT (standard DC/AC luma/chroma)
    try writeDht(&bw.out, allocator, 0x00, &dc_luma_bits, &dc_luma_vals);
    try writeDht(&bw.out, allocator, 0x10, &ac_luma_bits, &ac_luma_vals);
    try writeDht(&bw.out, allocator, 0x01, &dc_chroma_bits, &dc_chroma_vals);
    try writeDht(&bw.out, allocator, 0x11, &ac_chroma_bits, &ac_chroma_vals);

    // SOS
    try bw.out.appendSlice(allocator, &.{
        0xFF, 0xDA, 0x00, 0x0C, 0x03,
        0x01, 0x00,
        0x02, 0x11,
        0x03, 0x11,
        0x00, 0x3F, 0x00,
    });

    const w: usize = img.width;
    const h: usize = img.height;
    const stride = img.rowStride();

    var dc_y: i32 = 0;
    var dc_cb: i32 = 0;
    var dc_cr: i32 = 0;

    var y_blocks: [4][64]i32 = undefined;
    var cb_block: [64]i32 = undefined;
    var cr_block: [64]i32 = undefined;
    var dct_out: [64]i32 = undefined;

    var my: usize = 0;
    while (my < h) : (my += 16) {
        var mx: usize = 0;
        while (mx < w) : (mx += 16) {
            // Convert 16x16 RGB MCU -> 4 Y blocks (8x8) + 1 Cb (8x8) + 1 Cr (8x8) with 2x2 box downsample
            for (0..8) |cy| {
                const py0 = @min(h - 1, my + cy * 2);
                const py1 = @min(h - 1, my + cy * 2 + 1);
                const row0 = img.pixels[py0 * stride ..];
                const row1 = img.pixels[py1 * stride ..];
                const yb_row = (cy >> 2) * 2; // 0 or 2
                const yr0 = (cy & 3) * 2;
                const yr1 = yr0 + 1;

                for (0..8) |cx| {
                    const px0 = @min(w - 1, mx + cx * 2);
                    const px1 = @min(w - 1, mx + cx * 2 + 1);

                    const p00 = row0[px0 * 3 ..][0..3];
                    const p01 = row0[px1 * 3 ..][0..3];
                    const p10 = row1[px0 * 3 ..][0..3];
                    const p11 = row1[px1 * 3 ..][0..3];

                    const r00: i32 = p00[0];
                    const g00: i32 = p00[1];
                    const b00: i32 = p00[2];
                    const r01: i32 = p01[0];
                    const g01: i32 = p01[1];
                    const b01: i32 = p01[2];
                    const r10: i32 = p10[0];
                    const g10: i32 = p10[1];
                    const b10: i32 = p10[2];
                    const r11: i32 = p11[0];
                    const g11: i32 = p11[1];
                    const b11: i32 = p11[2];

                    const yb = yb_row + (cx >> 2);
                    const yc0 = (cx & 3) * 2;

                    // BT.601 Y centered at 0 (-128..127)
                    y_blocks[yb][yr0 * 8 + yc0] = ((19595 * r00 + 38470 * g00 + 7471 * b00 + 32768) >> 16) - 128;
                    y_blocks[yb][yr0 * 8 + yc0 + 1] = ((19595 * r01 + 38470 * g01 + 7471 * b01 + 32768) >> 16) - 128;
                    y_blocks[yb][yr1 * 8 + yc0] = ((19595 * r10 + 38470 * g10 + 7471 * b10 + 32768) >> 16) - 128;
                    y_blocks[yb][yr1 * 8 + yc0 + 1] = ((19595 * r11 + 38470 * g11 + 7471 * b11 + 32768) >> 16) - 128;

                    // 2x2 averaged RGB -> Cb, Cr centered at 0 (-128..127)
                    const ra = (r00 + r01 + r10 + r11 + 2) >> 2;
                    const ga = (g00 + g01 + g10 + g11 + 2) >> 2;
                    const ba = (b00 + b01 + b10 + b11 + 2) >> 2;

                    cb_block[cy * 8 + cx] = (-11056 * ra - 21712 * ga + 32768 * ba + 32768) >> 16;
                    cr_block[cy * 8 + cx] = (32768 * ra - 27440 * ga - 5328 * ba + 32768) >> 16;
                }
            }

            // Reserve worst-case bytes for 6 blocks (with 0xFF byte stuffing) once per MCU
            try bw.out.ensureUnusedCapacity(allocator, 2048);

            inline for (0..4) |bi| {
                fdct8x8(&y_blocks[bi], &dct_out);
                encodeBlock(&bw, &dct_out, &inv_luma_zz, &dc_luma_enc, &ac_luma_enc, &dc_y);
            }
            fdct8x8(&cb_block, &dct_out);
            encodeBlock(&bw, &dct_out, &inv_chroma_zz, &dc_chroma_enc, &ac_chroma_enc, &dc_cb);
            fdct8x8(&cr_block, &dct_out);
            encodeBlock(&bw, &dct_out, &inv_chroma_zz, &dc_chroma_enc, &ac_chroma_enc, &dc_cr);
        }
    }

    try bw.flushBits();
    try bw.out.appendSlice(allocator, &.{ 0xFF, 0xD9 }); // EOI
    return try bw.out.toOwnedSlice(allocator);
}

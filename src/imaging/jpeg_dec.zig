const std = @import("std");
const image = @import("image.zig");

pub const RgbImage = image.RgbImage;

pub const Scale = enum(u4) {
    full = 1, // 8x8 -> 8x8
    half = 2, // 8x8 -> 4x4
    quarter = 4, // 8x8 -> 2x2
    eighth = 8, // 8x8 -> 1x1

    pub inline fn blockDim(self: Scale) usize {
        return switch (self) {
            .full => 8,
            .half => 4,
            .quarter => 2,
            .eighth => 1,
        };
    }
};

/// Picks the most aggressive DCT shrink factor (1/8, 1/4, 1/2, or 1/1) whose output
/// still has both dimensions >= target_max (when the source exceeds target_max).
pub fn chooseDctScale(src_w: u32, src_h: u32, target_max: u32) Scale {
    if (target_max == 0) return .full;
    const longest = @max(src_w, src_h);
    if (longest >= target_max * 8) return .eighth;
    if (longest >= target_max * 4) return .quarter;
    if (longest >= target_max * 2) return .half;
    return .full;
}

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

// Maps zigzag index -> compact 3x3 index for 2x2 IDCT (rows {0,1,3} x cols {0,1,3}), or 0xFF if unused.
// Row 0: (0,0)=0, (0,1)=1, (0,3)=6  -> indices 0, 1, 2
// Row 1: (1,0)=2, (1,1)=4, (1,3)=13 -> indices 3, 4, 5
// Row 3: (3,0)=9, (3,1)=12, (3,3)=25 -> indices 6, 7, 8
const zz_to_2x2 = blk: {
    var t: [64]u8 = @splat(0xFF);
    t[0] = 0;
    t[1] = 1;
    t[6] = 2;
    t[2] = 3;
    t[4] = 4;
    t[13] = 5;
    t[9] = 6;
    t[12] = 7;
    t[25] = 8;
    break :blk t;
};

// Maps zigzag index -> compact 4x4 index (rows 0..3 x cols 0..3) for 4x4 IDCT, or 0xFF if unused.
const zz_to_4x4 = blk: {
    var t: [64]u8 = @splat(0xFF);
    for (0..64) |k| {
        const natural = zigzag[k];
        const r = natural >> 3;
        const c = natural & 7;
        if (r < 4 and c < 4) {
            t[k] = @intCast(r * 4 + c);
        }
    }
    break :blk t;
};

const FAST_BITS = 12;
const FAST_SIZE = 1 << FAST_BITS;

const HuffEntry = packed struct(u16) {
    symbol: u8,
    bits: u8, // 0 means fallback to slow decode
};

/// Pre-decoded AC skip entry for high-frequency coefficients we discard during shrink-on-load.
/// skip_bits == 0 means fallback to slow path (>12-bit Huffman code).
/// For EOB (0x00), k_adv = 64 so `k += k_adv` exits `while (k < 64)` with zero extra branch.
const SkipEntry = packed struct(u16) {
    skip_bits: u8,
    k_adv: u8,
};

const HuffTable = struct {
    valid: bool = false,
    fast: [FAST_SIZE]HuffEntry = @splat(.{ .symbol = 0, .bits = 0 }),
    skip_fast: [FAST_SIZE]SkipEntry = @splat(.{ .skip_bits = 0, .k_adv = 0 }),
    max_code: [17]i32 = @splat(-1),
    /// Left-justified 16-bit upper bound (exclusive) for fast slow-path length lookup
    max_code_16: [17]u32 = @splat(0),
    val_offset: [17]i32 = @splat(0),
    values: [256]u8 = @splat(0),

    fn build(self: *HuffTable, counts: *const [16]u8, syms: []const u8) !void {
        self.* = .{};
        var total: usize = 0;
        for (counts) |c| total += c;
        if (total > 256 or total > syms.len) return error.InvalidHuffmanTable;
        @memcpy(self.values[0..total], syms[0..total]);

        var code: u32 = 0;
        var si: usize = 0;
        for (1..17) |len| {
            const cnt = counts[len - 1];
            if (cnt > 0) {
                self.val_offset[len] = @as(i32, @intCast(si)) - @as(i32, @intCast(code));
                if (len <= FAST_BITS) {
                    const shift: u5 = @intCast(FAST_BITS - len);
                    const rep: usize = @as(usize, 1) << shift;
                    for (0..cnt) |j| {
                        const sym = self.values[si + j];
                        const base: usize = @as(usize, code + @as(u32, @intCast(j))) << shift;
                        if (base + rep > FAST_SIZE) return error.InvalidHuffmanTable;
                        @memset(self.fast[base .. base + rep], .{
                            .symbol = sym,
                            .bits = @intCast(len),
                        });

                        const run: u8 = sym >> 4;
                        const ssss: u8 = sym & 0x0F;
                        const se: SkipEntry = if (sym == 0x00)
                            .{ .skip_bits = @intCast(len), .k_adv = 64 }
                        else if (ssss == 0)
                            if (run == 15)
                                .{ .skip_bits = @intCast(len), .k_adv = 16 }
                            else
                                .{ .skip_bits = @intCast(len), .k_adv = 64 }
                        else
                            .{ .skip_bits = @intCast(len + ssss), .k_adv = run + 1 };
                        @memset(self.skip_fast[base .. base + rep], se);
                    }
                }
                si += cnt;
                code += cnt;
                self.max_code[len] = @as(i32, @intCast(code)) - 1;
                self.max_code_16[len] = code << @intCast(16 - len);
            } else {
                self.max_code[len] = -1;
                self.max_code_16[len] = 0;
            }
            code <<= 1;
        }
        self.valid = true;
    }
};

const BitReader = struct {
    data: []const u8,
    pos: usize,
    buf: u64 = 0, // MSB-aligned bit buffer
    bits: u8 = 0, // number of valid bits in top of `buf` (0..64)
    hit_marker: bool = false,
    marker_byte: u8 = 0,

    fn init(data: []const u8, start_pos: usize) BitReader {
        return .{ .data = data, .pos = start_pos };
    }

    inline fn refill(self: *BitReader) void {
        @setRuntimeSafety(false);
        if (self.bits >= 32) return;

        // Ultra-fast 64-bit SWAR refill (loads 4..8 bytes at once when no 0xFF present!)
        if (!self.hit_marker and self.pos + 8 <= self.data.len) {
            const w = std.mem.readInt(u64, self.data[self.pos..][0..8], .big);
            const inv = ~w;
            if (((inv -% 0x0101_0101_0101_0101) & ~inv & 0x8080_8080_8080_8080) == 0) {
                const bytes_needed: usize = (64 - @as(usize, self.bits)) >> 3;
                if (bytes_needed == 8) {
                    self.buf = w;
                    self.bits = 64;
                    self.pos += 8;
                    return;
                }
                const load_bits: u6 = @intCast(bytes_needed << 3);
                const usable = w >> @intCast(@as(u7, 64) - load_bits);
                const lshift: u6 = @intCast(@as(u7, 64) - self.bits - load_bits);
                self.buf |= usable << lshift;
                self.bits += load_bits;
                self.pos += bytes_needed;
                return;
            }
        }

        self.refillSlow();
    }

    noinline fn refillSlow(self: *BitReader) void {
        @setRuntimeSafety(false);
        while (self.bits <= 56) {
            if (self.hit_marker or self.pos >= self.data.len) {
                self.bits = 64;
                return;
            }
            const b = self.data[self.pos];
            self.pos += 1;
            if (b == 0xFF) {
                if (self.pos >= self.data.len) {
                    self.hit_marker = true;
                    continue;
                }
                var next = self.data[self.pos];
                while (next == 0xFF) {
                    self.pos += 1;
                    if (self.pos >= self.data.len) {
                        self.hit_marker = true;
                        break;
                    }
                    next = self.data[self.pos];
                }
                if (self.hit_marker) continue;
                if (next == 0x00) {
                    self.pos += 1;
                    const shift: u6 = @intCast(56 - self.bits);
                    self.buf |= @as(u64, 0xFF) << shift;
                    self.bits += 8;
                    // Return early once we have >= 32 bits so we resume 64-bit SWAR refill!
                    if (self.bits >= 32) return;
                    continue;
                } else {
                    self.hit_marker = true;
                    self.marker_byte = next;
                    self.pos += 1;
                    continue;
                }
            }
            const shift: u6 = @intCast(56 - self.bits);
            self.buf |= @as(u64, b) << shift;
            self.bits += 8;
            if (self.bits >= 32) return;
        }
    }

    inline fn peekBits(self: *const BitReader, comptime n: u6) u32 {
        return @intCast(self.buf >> (64 - @as(u7, n)));
    }

    inline fn consume(self: *BitReader, n: u6) void {
        @setRuntimeSafety(false);
        self.buf <<= n;
        self.bits -= n;
    }

    inline fn readBits(self: *BitReader, n: u6) u32 {
        @setRuntimeSafety(false);
        if (n == 0) return 0;
        if (self.bits < n) self.refill();
        const shift: u6 = @intCast(@as(u7, 64) - n);
        const val: u32 = @intCast(self.buf >> shift);
        self.buf <<= n;
        self.bits -= n;
        return val;
    }

    inline fn decodeHuff(self: *BitReader, table: *const HuffTable) !u8 {
        @setRuntimeSafety(false);
        if (self.bits < 16) self.refill();
        const idx = self.peekBits(FAST_BITS);
        const entry = table.fast[idx];
        if (entry.bits != 0) {
            self.consume(@intCast(entry.bits));
            return entry.symbol;
        }
        return self.decodeHuffSlow(table);
    }

    noinline fn decodeHuffSlow(self: *BitReader, table: *const HuffTable) !u8 {
        @setRuntimeSafety(false);
        if (self.bits < 16) self.refill();
        const top16: u32 = @intCast(self.buf >> 48);
        var len: usize = FAST_BITS + 1;
        while (len <= 16) : (len += 1) {
            if (top16 < table.max_code_16[len]) {
                const shift: u5 = @intCast(16 - len);
                const code: i32 = @intCast(top16 >> shift);
                self.consume(@intCast(len));
                const val_idx: usize = @intCast(code + table.val_offset[len]);
                return table.values[val_idx];
            }
        }
        return error.InvalidHuffmanCode;
    }

    inline fn receiveExtend(self: *BitReader, ssss: u5) i32 {
        @setRuntimeSafety(false);
        if (ssss == 0) return 0;
        if (self.bits < ssss) self.refill();
        const shift: u6 = @intCast(@as(u7, 64) - ssss);
        const is_neg = @as(i64, @bitCast(self.buf)) >= 0;
        const val: i32 = if (is_neg)
            -@as(i32, @intCast((~self.buf) >> shift))
        else
            @intCast(self.buf >> shift);
        self.buf <<= @intCast(ssss);
        self.bits -= ssss;
        return val;
    }

    fn resetForRestart(self: *BitReader) void {
        // If we already consumed a RST marker during refillSlow, just clear the bit buffer.
        if (self.hit_marker and self.marker_byte >= 0xD0 and self.marker_byte <= 0xD7) {
            self.hit_marker = false;
            self.marker_byte = 0;
            self.buf = 0;
            self.bits = 0;
            return;
        }
        // Otherwise advance byte stream to next RST marker if present
        self.buf = 0;
        self.bits = 0;
        while (self.pos + 1 < self.data.len) {
            if (self.data[self.pos] == 0xFF) {
                var p = self.pos + 1;
                while (p < self.data.len and self.data[p] == 0xFF) p += 1;
                if (p < self.data.len and self.data[p] >= 0xD0 and self.data[p] <= 0xD7) {
                    self.pos = p + 1;
                    return;
                }
            }
            self.pos += 1;
        }
    }

    fn alignAfterScan(self: *BitReader) usize {
        if (self.hit_marker) {
            // Back up 2 bytes so marker parser sees 0xFF <marker_byte>
            return if (self.pos >= 2) self.pos - 2 else self.pos;
        }
        // Rewind any buffered whole bytes that were not consumed
        const unused_bytes = @as(usize, self.bits) / 8;
        return self.pos -| unused_bytes;
    }
};

inline fn extendSign(val: i32, ssss: u5) i32 {
    const threshold: i32 = @as(i32, 1) << (ssss - 1);
    if (val < threshold) {
        return val + (-1 * ((@as(i32, 1) << ssss) - 1));
    }
    return val;
}

inline fn clampU8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

// ---------------------------------------------------------------------------
// Scaled IDCT Kernels
// ---------------------------------------------------------------------------

/// 1/8 scale: 1x1 block (DC only).
inline fn idct1x1(dc_dequant: i32) u8 {
    return clampU8(((dc_dequant + 4) >> 3) + 128);
}

/// 1/4 scale: exact box-averaged 2x2 IDCT from 3x3 subset ({0,1,3} x {0,1,3}).
/// Q14 constants: W0 = +5793, W1 = +5249, W3 = -1843.
inline fn idct2x2(c: *const [9]i32, out: *[4]u8) void {
    const W0: i32 = 5793;
    const W1: i32 = 5249;
    const W3: i32 = 1843;

    // 3 horizontal 1D transforms (rows 0, 1, 3) -> left/right (Q3)
    const r0_dc = c[0] * W0;
    const r0_ac = c[1] * W1 - c[2] * W3;
    const t00 = (r0_dc + r0_ac) >> 11;
    const t01 = (r0_dc - r0_ac) >> 11;

    const r1_dc = c[3] * W0;
    const r1_ac = c[4] * W1 - c[5] * W3;
    const t10 = (r1_dc + r1_ac) >> 11;
    const t11 = (r1_dc - r1_ac) >> 11;

    const r3_dc = c[6] * W0;
    const r3_ac = c[7] * W1 - c[8] * W3;
    const t30 = (r3_dc + r3_ac) >> 11;
    const t31 = (r3_dc - r3_ac) >> 11;

    // 2 vertical 1D transforms -> 2x2 output
    const c0_dc = t00 * W0;
    const c0_ac = t10 * W1 - t30 * W3;
    out[0] = clampU8(((c0_dc + c0_ac + (1 << 16)) >> 17) + 128);
    out[2] = clampU8(((c0_dc - c0_ac + (1 << 16)) >> 17) + 128);

    const c1_dc = t01 * W0;
    const c1_ac = t11 * W1 - t31 * W3;
    out[1] = clampU8(((c1_dc + c1_ac + (1 << 16)) >> 17) + 128);
    out[3] = clampU8(((c1_dc - c1_ac + (1 << 16)) >> 17) + 128);
}

/// 1/2 scale: exact box-averaged 4x4 IDCT from top-left 4x4 DCT coefficients.
/// Q14 constants: u0=5793, u1=(7423,3075), u2=5352, u3=(2607,-6293).
inline fn idct4x4(c: *const [16]i32, out: *[16]u8) void {
    var tmp: [16]i32 = undefined;

    // Horizontal pass on 4 rows
    inline for (0..4) |r| {
        const base = r * 4;
        const c0 = c[base];
        const c1 = c[base + 1];
        const c2 = c[base + 2];
        const c3 = c[base + 3];

        const dc = c0 * 5793;
        const a2 = c2 * 5352;
        const e0 = dc + a2;
        const e1 = dc - a2;

        const o0 = c1 * 7423 + c3 * 2607;
        const o1 = c1 * 3075 - c3 * 6293;

        tmp[base + 0] = (e0 + o0) >> 11;
        tmp[base + 1] = (e1 + o1) >> 11;
        tmp[base + 2] = (e1 - o1) >> 11;
        tmp[base + 3] = (e0 - o0) >> 11;
    }

    // Vertical pass on 4 cols (SIMD 4-wide!)
    const Vec4 = @Vector(4, i32);
    const r0: Vec4 = tmp[0..4].*;
    const r1: Vec4 = tmp[4..8].*;
    const r2: Vec4 = tmp[8..12].*;
    const r3: Vec4 = tmp[12..16].*;

    const dc = r0 * @as(Vec4, @splat(5793));
    const a2 = r2 * @as(Vec4, @splat(5352));
    const e0 = dc + a2;
    const e1 = dc - a2;

    const o0 = r1 * @as(Vec4, @splat(7423)) + r3 * @as(Vec4, @splat(2607));
    const o1 = r1 * @as(Vec4, @splat(3075)) - r3 * @as(Vec4, @splat(6293));

    const round: Vec4 = @splat(1 << 16);
    const bias: Vec4 = @splat(128);
    const shift: @Vector(4, u5) = @splat(17);

    const rows = [4]Vec4{
        ((e0 + o0 + round) >> shift) + bias,
        ((e1 + o1 + round) >> shift) + bias,
        ((e1 - o1 + round) >> shift) + bias,
        ((e0 - o0 + round) >> shift) + bias,
    };

    inline for (0..4) |y| {
        inline for (0..4) |x| {
            out[y * 4 + x] = clampU8(rows[y][x]);
        }
    }
}

/// 1/1 full scale: exact 8x8 separable IDCT using SIMD 8-wide vectors.
/// Uses exact Q14 orthonormal cosine basis: 0.5 * alpha(u) * cos((2x+1)*u*pi/16) * 16384.
const idct8_basis = blk: {
    @setEvalBranchQuota(20000);
    var m: [8][8]i32 = undefined;
    for (0..8) |u| {
        const a: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
        for (0..8) |x| {
            const angle = @as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0;
            const v = 0.5 * a * @cos(angle) * 16384.0;
            m[u][x] = @intFromFloat(@round(v));
        }
    }
    break :blk m;
};

inline fn idct8x8(c: *const [64]i32, out: *[64]u8) void {
    const Vec8 = @Vector(8, i32);
    var rows_tmp: [8]Vec8 = undefined;

    // Pass 1: 8 horizontal transforms (each produces a Vec8 of 8 x-samples, shifted >> 11 -> Q3)
    inline for (0..8) |y| {
        var acc: Vec8 = @splat(0);
        inline for (0..8) |u| {
            const coeff = c[y * 8 + u];
            if (coeff != 0) {
                const basis: Vec8 = idct8_basis[u];
                acc += @as(Vec8, @splat(coeff)) * basis;
            }
        }
        rows_tmp[y] = acc >> @as(@Vector(8, u5), @splat(11));
    }

    // Pass 2: 8 vertical transforms in parallel across all 8 columns simultaneously!
    const round: Vec8 = @splat(1 << 16);
    const bias: Vec8 = @splat(128);
    const shift: @Vector(8, u5) = @splat(17);

    inline for (0..8) |y| {
        var acc: Vec8 = @splat(0);
        inline for (0..8) |u| {
            acc += rows_tmp[u] * @as(Vec8, @splat(idct8_basis[u][y]));
        }
        const final = ((acc + round) >> shift) + bias;
        inline for (0..8) |x| {
            out[y * 8 + x] = clampU8(final[x]);
        }
    }
}

// ---------------------------------------------------------------------------
// Fast Fixed-Point BT.601 YCbCr -> RGB
// ---------------------------------------------------------------------------

inline fn ycbcrToRgb(y_in: u8, cb_in: u8, cr_in: u8, dst: *[3]u8) void {
    const y: i32 = @as(i32, y_in) << 14;
    const cb: i32 = @as(i32, cb_in) - 128;
    const cr: i32 = @as(i32, cr_in) - 128;

    const r = (y + cr * 22970 + 8192) >> 14;
    const g = (y - cb * 5638 - cr * 11700 + 8192) >> 14;
    const b = (y + cb * 29032 + 8192) >> 14;

    dst[0] = clampU8(r);
    dst[1] = clampU8(g);
    dst[2] = clampU8(b);
}

// ---------------------------------------------------------------------------
// JPEG Decoder State
// ---------------------------------------------------------------------------

const Component = struct {
    id: u8 = 0,
    h_samp: u8 = 1,
    v_samp: u8 = 1,
    qt_id: u8 = 0,
    dc_ht: u8 = 0,
    ac_ht: u8 = 0,
    dc_pred: i32 = 0,
    blocks_w: usize = 0,
    blocks_h: usize = 0,
};

pub const DecodeError = error{
    InvalidJpeg,
    UnsupportedJpeg,
    InvalidHuffmanTable,
    InvalidHuffmanCode,
    InvalidQuantTable,
    ImageTooLarge,
    OutOfMemory,
};

pub fn decodeScaled(allocator: std.mem.Allocator, data: []const u8, scale: Scale) DecodeError!RgbImage {
    if (data.len < 4 or data[0] != 0xFF or data[1] != 0xD8) return error.InvalidJpeg;

    var qtables: [4][64]i32 = undefined;
    var qt_valid: [4]bool = @splat(false);
    var dc_tables: [4]HuffTable = @splat(.{});
    var ac_tables: [4]HuffTable = @splat(.{});

    var width: u32 = 0;
    var height: u32 = 0;
    var num_comps: usize = 0;
    var comps: [4]Component = @splat(.{});
    var max_h: usize = 1;
    var max_v: usize = 1;
    var restart_interval: usize = 0;
    var is_progressive = false;
    var has_sof = false;
    var is_adobe_rgb = false;

    // Progressive coefficient storage (only allocated if SOF2 progressive)
    var prog_coeffs: [4][]i16 = @splat(&.{});
    defer {
        for (prog_coeffs) |buf| {
            if (buf.len > 0) allocator.free(buf);
        }
    }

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
        if (marker == 0xD9) break; // EOI

        if (pos + 2 > data.len) return error.InvalidJpeg;
        const seg_len: usize = std.mem.readInt(u16, data[pos..][0..2], .big);
        if (seg_len < 2 or pos + seg_len > data.len) return error.InvalidJpeg;
        const payload = data[pos + 2 .. pos + seg_len];

        switch (marker) {
            0xDB => { // DQT
                var p: usize = 0;
                while (p < payload.len) {
                    const info = payload[p];
                    p += 1;
                    const precision = info >> 4;
                    const id = info & 0x0F;
                    if (id >= 4) return error.InvalidQuantTable;
                    if (precision == 0) {
                        if (p + 64 > payload.len) return error.InvalidQuantTable;
                        for (0..64) |k| qtables[id][k] = payload[p + k];
                        p += 64;
                    } else if (precision == 1) {
                        if (p + 128 > payload.len) return error.InvalidQuantTable;
                        for (0..64) |k| qtables[id][k] = std.mem.readInt(u16, payload[p + k * 2 ..][0..2], .big);
                        p += 128;
                    } else return error.InvalidQuantTable;
                    qt_valid[id] = true;
                }
                pos += seg_len;
            },
            0xC4 => { // DHT
                var p: usize = 0;
                while (p < payload.len) {
                    if (p + 17 > payload.len) return error.InvalidHuffmanTable;
                    const info = payload[p];
                    const cls = info >> 4;
                    const id = info & 0x0F;
                    if (cls > 1 or id >= 4) return error.InvalidHuffmanTable;
                    const counts = payload[p + 1 ..][0..16];
                    var total: usize = 0;
                    for (counts) |c| total += c;
                    if (p + 17 + total > payload.len) return error.InvalidHuffmanTable;
                    const syms = payload[p + 17 .. p + 17 + total];
                    if (cls == 0) {
                        try dc_tables[id].build(counts, syms);
                    } else {
                        try ac_tables[id].build(counts, syms);
                    }
                    p += 17 + total;
                }
                pos += seg_len;
            },
            0xDD => { // DRI
                if (payload.len < 2) return error.InvalidJpeg;
                restart_interval = std.mem.readInt(u16, payload[0..2], .big);
                pos += seg_len;
            },
            0xEE => { // APP14 Adobe color transform
                if (payload.len >= 12 and std.mem.eql(u8, payload[0..5], "Adobe")) {
                    if (payload[11] == 0) is_adobe_rgb = true;
                }
                pos += seg_len;
            },
            0xC0, 0xC1, 0xC2 => { // SOF0, SOF1, SOF2
                if (payload.len < 6) return error.InvalidJpeg;
                if (payload[0] != 8) return error.UnsupportedJpeg; // Only 8-bit precision
                height = std.mem.readInt(u16, payload[1..3], .big);
                width = std.mem.readInt(u16, payload[3..5], .big);
                num_comps = payload[5];
                if (width == 0 or height == 0 or num_comps == 0 or num_comps > 4) return error.UnsupportedJpeg;
                if (num_comps == 4) return error.UnsupportedJpeg; // CMYK rare; reject cleanly
                if (payload.len < 6 + num_comps * 3) return error.InvalidJpeg;

                max_h = 1;
                max_v = 1;
                for (0..num_comps) |ci| {
                    const off = 6 + ci * 3;
                    const hv = payload[off + 1];
                    const h_s = hv >> 4;
                    const v_s = hv & 0x0F;
                    if (h_s == 0 or v_s == 0 or h_s > 4 or v_s > 4) return error.UnsupportedJpeg;
                    comps[ci] = .{
                        .id = payload[off],
                        .h_samp = h_s,
                        .v_samp = v_s,
                        .qt_id = payload[off + 2],
                    };
                    if (comps[ci].qt_id >= 4) return error.InvalidJpeg;
                    max_h = @max(max_h, h_s);
                    max_v = @max(max_v, v_s);
                }

                is_progressive = (marker == 0xC2);
                has_sof = true;

                const mcu_cols = (width + @as(u32, @intCast(max_h * 8)) - 1) / @as(u32, @intCast(max_h * 8));
                const mcu_rows = (height + @as(u32, @intCast(max_v * 8)) - 1) / @as(u32, @intCast(max_v * 8));
                for (0..num_comps) |ci| {
                    comps[ci].blocks_w = @as(usize, mcu_cols) * comps[ci].h_samp;
                    comps[ci].blocks_h = @as(usize, mcu_rows) * comps[ci].v_samp;
                }

                if (is_progressive) {
                    for (0..num_comps) |ci| {
                        const nblocks = comps[ci].blocks_w * comps[ci].blocks_h;
                        prog_coeffs[ci] = try allocator.alloc(i16, nblocks * 64);
                        @memset(prog_coeffs[ci], 0);
                    }
                }
                pos += seg_len;
            },
            0xDA => { // SOS
                if (!has_sof) return error.InvalidJpeg;
                if (payload.len < 1) return error.InvalidJpeg;
                const ns = payload[0];
                if (ns == 0 or ns > num_comps or payload.len < 1 + @as(usize, ns) * 2 + 3) return error.InvalidJpeg;

                var scan_comps: [4]usize = undefined;
                for (0..ns) |si| {
                    const cid = payload[1 + si * 2];
                    const ht = payload[2 + si * 2];
                    var found: ?usize = null;
                    for (0..num_comps) |ci| {
                        if (comps[ci].id == cid) {
                            found = ci;
                            break;
                        }
                    }
                    const ci = found orelse return error.InvalidJpeg;
                    comps[ci].dc_ht = ht >> 4;
                    comps[ci].ac_ht = ht & 0x0F;
                    if (comps[ci].dc_ht >= 4 or comps[ci].ac_ht >= 4) return error.InvalidHuffmanTable;
                    scan_comps[si] = ci;
                }

                const ss = payload[1 + @as(usize, ns) * 2];
                const se = payload[2 + @as(usize, ns) * 2];
                const ah_al = payload[3 + @as(usize, ns) * 2];
                const ah: u4 = @intCast(ah_al >> 4);
                const al: u4 = @intCast(ah_al & 0x0F);

                const scan_start = pos + seg_len;

                if (!is_progressive) {
                    // Baseline / sequential fast path: single-pass decode directly to scaled RGB!
                    if (ns != num_comps) return error.UnsupportedJpeg;
                    for (0..num_comps) |ci| {
                        if (!qt_valid[comps[ci].qt_id]) return error.InvalidQuantTable;
                        if (!dc_tables[comps[ci].dc_ht].valid or !ac_tables[comps[ci].ac_ht].valid) return error.InvalidHuffmanTable;
                    }
                    return decodeBaselineDirect(
                        allocator,
                        data,
                        scan_start,
                        width,
                        height,
                        num_comps,
                        comps[0..num_comps],
                        max_h,
                        max_v,
                        restart_interval,
                        &qtables,
                        &dc_tables,
                        &ac_tables,
                        scale,
                        is_adobe_rgb,
                    );
                } else {
                    // Progressive scan: accumulate into prog_coeffs, then advance to next marker
                    var br = BitReader.init(data, scan_start);
                    try decodeProgressiveScan(
                        &br,
                        ns,
                        scan_comps[0..ns],
                        comps[0..num_comps],
                        max_h,
                        max_v,
                        restart_interval,
                        &dc_tables,
                        &ac_tables,
                        ss,
                        se,
                        ah,
                        al,
                        &prog_coeffs,
                    );
                    pos = br.alignAfterScan();
                }
            },
            else => {
                // Skip APP0..APP15, COM, etc. safely using usize seg_len
                pos += seg_len;
            },
        }
    }

    if (is_progressive and has_sof) {
        return renderProgressiveScaled(
            allocator,
            width,
            height,
            num_comps,
            comps[0..num_comps],
            max_h,
            max_v,
            &qtables,
            &prog_coeffs,
            scale,
            is_adobe_rgb,
        );
    }

    return error.InvalidJpeg;
}

// ---------------------------------------------------------------------------
// Baseline Fast-Path Decoder (Zero intermediate full-res planes!)
// ---------------------------------------------------------------------------

inline fn skipRemainingAc(br: *BitReader, ac_ht: *const HuffTable, start_k: usize) !void {
    @setRuntimeSafety(false);
    var k: usize = start_k;
    var buf = br.buf;
    var bits = br.bits;
    const skip_lut = &ac_ht.skip_fast;

    while (k < 64) {
        if (bits < 28) {
            br.buf = buf;
            br.bits = bits;
            br.refill();
            buf = br.buf;
            bits = br.bits;
        }
        const se = skip_lut[@intCast(buf >> (64 - FAST_BITS))];
        if (se.skip_bits != 0) {
            buf <<= @intCast(se.skip_bits);
            bits -= se.skip_bits;
            k += se.k_adv;
        } else {
            br.buf = buf;
            br.bits = bits;
            const sym = try br.decodeHuffSlow(ac_ht);
            if (sym == 0x00) return;
            const run = sym >> 4;
            const ssss: u5 = @intCast(sym & 0x0F);
            k += run;
            if (ssss == 0) {
                if (run == 15) {
                    k += 1;
                    buf = br.buf;
                    bits = br.bits;
                    continue;
                }
                return;
            }
            if (br.bits < ssss) br.refill();
            br.consume(@intCast(ssss));
            buf = br.buf;
            bits = br.bits;
            k += 1;
        }
    }
    br.buf = buf;
    br.bits = bits;
}

inline fn decodeBlock1x1(
    br: *BitReader,
    dc_ht: *const HuffTable,
    ac_ht: *const HuffTable,
    qt: *const [64]i32,
    dc_pred: *i32,
) !u8 {
    @setRuntimeSafety(false);
    if (br.bits < 28) br.refill();
    const dc_ssss: u5 = @intCast((try br.decodeHuff(dc_ht)) & 0x0F);
    const dc_diff = br.receiveExtend(dc_ssss);
    dc_pred.* += dc_diff;
    const pixel = idct1x1(dc_pred.* * qt[0]);

    try skipRemainingAc(br, ac_ht, 1);
    return pixel;
}

inline fn decodeBlock2x2(
    br: *BitReader,
    dc_ht: *const HuffTable,
    ac_ht: *const HuffTable,
    qt: *const [64]i32,
    dc_pred: *i32,
    out: *[4]u8,
) !void {
    @setRuntimeSafety(false);
    var c: [9]i32 = @splat(0);

    if (br.bits < 28) br.refill();
    const dc_ssss: u5 = @intCast((try br.decodeHuff(dc_ht)) & 0x0F);
    const dc_diff = br.receiveExtend(dc_ssss);
    dc_pred.* += dc_diff;
    c[0] = dc_pred.* * qt[0];

    // Loop 1: Only low-frequency coefficients k <= 25 (pinned in registers!)
    var k: usize = 1;
    var buf = br.buf;
    var bits = br.bits;
    const fast_lut = &ac_ht.fast;

    while (k <= 25) {
        if (bits < 28) {
            br.buf = buf;
            br.bits = bits;
            br.refill();
            buf = br.buf;
            bits = br.bits;
        }
        const entry = fast_lut[@intCast(buf >> (64 - FAST_BITS))];
        var sym: u8 = undefined;
        if (entry.bits != 0) {
            buf <<= @intCast(entry.bits);
            bits -= entry.bits;
            sym = entry.symbol;
        } else {
            br.buf = buf;
            br.bits = bits;
            sym = try br.decodeHuffSlow(ac_ht);
            buf = br.buf;
            bits = br.bits;
        }

        if (sym == 0x00) {
            br.buf = buf;
            br.bits = bits;
            idct2x2(&c, out);
            return;
        }
        const run = sym >> 4;
        const ssss: u5 = @intCast(sym & 0x0F);
        k += run;
        if (ssss == 0) {
            if (run == 15) {
                k += 1;
                continue;
            }
            br.buf = buf;
            br.bits = bits;
            idct2x2(&c, out);
            return;
        }
        if (bits < ssss) {
            br.buf = buf;
            br.bits = bits;
            br.refill();
            buf = br.buf;
            bits = br.bits;
        }
        if (k <= 25) {
            const slot = zz_to_2x2[k];
            if (slot != 0xFF) {
                const shift: u6 = @intCast(@as(u7, 64) - ssss);
                const val: i32 = if (@as(i64, @bitCast(buf)) >= 0)
                    -@as(i32, @intCast((~buf) >> shift))
                else
                    @intCast(buf >> shift);
                c[slot] = val * qt[k];
            }
        }
        buf <<= @intCast(ssss);
        bits -= ssss;
        k += 1;
    }

    br.buf = buf;
    br.bits = bits;
    // Loop 2: Ultra-fast LUT skip for all remaining AC coefficients k > 25
    try skipRemainingAc(br, ac_ht, k);
    idct2x2(&c, out);
}

inline fn decodeBlock4x4(
    br: *BitReader,
    dc_ht: *const HuffTable,
    ac_ht: *const HuffTable,
    qt: *const [64]i32,
    dc_pred: *i32,
    out: *[16]u8,
) !void {
    var c: [16]i32 = @splat(0);

    if (br.bits < 27) br.refill();
    const dc_ssss: u5 = @intCast((try br.decodeHuff(dc_ht)) & 0x0F);
    const dc_diff = br.receiveExtend(dc_ssss);
    dc_pred.* += dc_diff;
    c[0] = dc_pred.* * qt[0];

    var k: usize = 1;
    while (k <= 25) {
        if (br.bits < 27) br.refill();
        const entry = ac_ht.fast[br.peekBits(FAST_BITS)];
        const sym: u8 = if (entry.bits != 0) blk: {
            br.consume(@intCast(entry.bits));
            break :blk entry.symbol;
        } else try br.decodeHuffSlow(ac_ht);

        if (sym == 0x00) {
            idct4x4(&c, out);
            return;
        }
        const run = sym >> 4;
        const ssss: u5 = @intCast(sym & 0x0F);
        k += run;
        if (ssss == 0) {
            if (run == 15) {
                k += 1;
                continue;
            }
            idct4x4(&c, out);
            return;
        }
        if (k <= 25) {
            const slot = zz_to_4x4[k];
            if (slot != 0xFF) {
                const val = br.receiveExtend(ssss);
                c[slot] = val * qt[k];
            } else {
                if (br.bits < ssss) br.refill();
                br.consume(@intCast(ssss));
            }
        } else {
            if (br.bits < ssss) br.refill();
            br.consume(@intCast(ssss));
        }
        k += 1;
    }

    try skipRemainingAc(br, ac_ht, k);
    idct4x4(&c, out);
}

inline fn decodeBlock8x8(
    br: *BitReader,
    dc_ht: *const HuffTable,
    ac_ht: *const HuffTable,
    qt: *const [64]i32,
    dc_pred: *i32,
    out: *[64]u8,
) !void {
    var c: [64]i32 = @splat(0);

    const dc_ssss: u5 = @intCast((try br.decodeHuff(dc_ht)) & 0x0F);
    const dc_diff = br.receiveExtend(dc_ssss);
    dc_pred.* += dc_diff;
    c[0] = dc_pred.* * qt[0];

    var k: usize = 1;
    while (k < 64) {
        if (br.bits < 27) br.refill();
        const idx = br.peekBits(FAST_BITS);
        const entry = ac_ht.fast[idx];
        const sym: u8 = if (entry.bits != 0) blk: {
            br.consume(@intCast(entry.bits));
            break :blk entry.symbol;
        } else try br.decodeHuffSlow(ac_ht);

        if (sym == 0x00) break;
        const run = sym >> 4;
        const ssss: u5 = @intCast(sym & 0x0F);
        k += run;
        if (ssss == 0) {
            if (run == 15) {
                k += 1;
                continue;
            }
            break;
        }
        if (k < 64) {
            const val = br.receiveExtend(ssss);
            c[zigzag[k]] = val * qt[k];
        } else {
            if (br.bits < ssss) br.refill();
            br.consume(@intCast(ssss));
        }
        k += 1;
    }

    idct8x8(&c, out);
}

fn decodeBaselineDirect(
    allocator: std.mem.Allocator,
    data: []const u8,
    scan_start: usize,
    src_w: u32,
    src_h: u32,
    num_comps: usize,
    comps: []Component,
    max_h: usize,
    max_v: usize,
    restart_interval: usize,
    qtables: *const [4][64]i32,
    dc_tables: *const [4]HuffTable,
    ac_tables: *const [4]HuffTable,
    scale: Scale,
    is_adobe_rgb: bool,
) DecodeError!RgbImage {
    const scale_div: u32 = @intFromEnum(scale);
    const out_w: u32 = @max(1, (src_w + scale_div - 1) / scale_div);
    const out_h: u32 = @max(1, (src_h + scale_div - 1) / scale_div);

    var out_img = try RgbImage.init(allocator, out_w, out_h);
    errdefer out_img.deinit(allocator);

    const bdim = scale.blockDim();
    const mcu_w = max_h * bdim;
    const mcu_h = max_v * bdim;
    const mcu_cols = (src_w + @as(u32, @intCast(max_h * 8)) - 1) / @as(u32, @intCast(max_h * 8));
    const mcu_rows = (src_h + @as(u32, @intCast(max_v * 8)) - 1) / @as(u32, @intCast(max_v * 8));

    var br = BitReader.init(data, scan_start);
    var mcu_since_rst: usize = 0;

    // Max MCU plane size: 4*8 x 4*8 = 32x32 = 1024 bytes per component (on stack!)
    var planes: [3][1024]u8 = undefined;

    for (0..mcu_rows) |my| {
        const base_y = my * mcu_h;
        const max_py = @min(mcu_h, @as(usize, out_h) -| base_y);

        for (0..mcu_cols) |mx| {
            if (restart_interval > 0 and mcu_since_rst == restart_interval) {
                br.resetForRestart();
                for (comps) |*c| c.dc_pred = 0;
                mcu_since_rst = 0;
            }

            // Decode each component's blocks for this MCU
            for (0..num_comps) |ci| {
                const comp = &comps[ci];
                const dc_ht = &dc_tables[comp.dc_ht];
                const ac_ht = &ac_tables[comp.ac_ht];
                const qt = &qtables[comp.qt_id];
                const cw = @as(usize, comp.h_samp) * bdim;

                for (0..comp.v_samp) |bv| {
                    for (0..comp.h_samp) |bh| {
                        const bx0 = bh * bdim;
                        const by0 = bv * bdim;
                        switch (scale) {
                            .eighth => {
                                planes[ci][by0 * cw + bx0] = try decodeBlock1x1(&br, dc_ht, ac_ht, qt, &comp.dc_pred);
                            },
                            .quarter => {
                                var blk: [4]u8 = undefined;
                                try decodeBlock2x2(&br, dc_ht, ac_ht, qt, &comp.dc_pred, &blk);
                                planes[ci][by0 * cw + bx0] = blk[0];
                                planes[ci][by0 * cw + bx0 + 1] = blk[1];
                                planes[ci][(by0 + 1) * cw + bx0] = blk[2];
                                planes[ci][(by0 + 1) * cw + bx0 + 1] = blk[3];
                            },
                            .half => {
                                var blk: [16]u8 = undefined;
                                try decodeBlock4x4(&br, dc_ht, ac_ht, qt, &comp.dc_pred, &blk);
                                for (0..4) |r| {
                                    @memcpy(planes[ci][(by0 + r) * cw + bx0 ..][0..4], blk[r * 4 ..][0..4]);
                                }
                            },
                            .full => {
                                var blk: [64]u8 = undefined;
                                try decodeBlock8x8(&br, dc_ht, ac_ht, qt, &comp.dc_pred, &blk);
                                for (0..8) |r| {
                                    @memcpy(planes[ci][(by0 + r) * cw + bx0 ..][0..8], blk[r * 8 ..][0..8]);
                                }
                            },
                        }
                    }
                }
            }

            // Convert MCU planes -> packed RGB directly into out_img
            const base_x = mx * mcu_w;
            const max_px = @min(mcu_w, @as(usize, out_w) -| base_x);
            writeMcuToRgb(&out_img, &planes, num_comps, comps, max_h, max_v, bdim, base_x, base_y, max_px, max_py, is_adobe_rgb);

            mcu_since_rst += 1;
        }
    }

    return out_img;
}

inline fn writeMcuToRgb(
    out_img: *RgbImage,
    planes: *const [3][1024]u8,
    num_comps: usize,
    comps: []const Component,
    max_h: usize,
    max_v: usize,
    bdim: usize,
    base_x: usize,
    base_y: usize,
    max_px: usize,
    max_py: usize,
    is_adobe_rgb: bool,
) void {
    const stride = out_img.rowStride();
    if (num_comps == 1) {
        const cw = @as(usize, comps[0].h_samp) * bdim;
        for (0..max_py) |py| {
            const drow = out_img.pixels[(base_y + py) * stride + base_x * 3 ..];
            const srow = planes[0][py * cw ..];
            for (0..max_px) |px| {
                const g = srow[px];
                drow[px * 3] = g;
                drow[px * 3 + 1] = g;
                drow[px * 3 + 2] = g;
            }
        }
        return;
    }

    const y_w = @as(usize, comps[0].h_samp) * bdim;
    const cb_w = @as(usize, comps[1].h_samp) * bdim;
    const cr_w = @as(usize, comps[2].h_samp) * bdim;

    // Fast shift paths for standard 4:2:0, 4:2:2, and 4:4:4 (eliminates integer division per pixel!)
    if (!is_adobe_rgb and comps[0].h_samp == max_h and comps[0].v_samp == max_v and
        comps[1].h_samp == comps[2].h_samp and comps[1].v_samp == comps[2].v_samp)
    {
        const csx: u3 = @intCast(@ctz(max_h / comps[1].h_samp));
        const csy: u3 = @intCast(@ctz(max_v / comps[1].v_samp));
        if ((@as(usize, 1) << csx) == max_h / comps[1].h_samp and (@as(usize, 1) << csy) == max_v / comps[1].v_samp) {
            for (0..max_py) |py| {
                const drow = out_img.pixels[(base_y + py) * stride + base_x * 3 ..];
                const y_row = py * y_w;
                const c_row = (py >> csy) * cb_w;
                for (0..max_px) |px| {
                    const cx = px >> csx;
                    ycbcrToRgb(planes[0][y_row + px], planes[1][c_row + cx], planes[2][c_row + cx], drow[px * 3 ..][0..3]);
                }
            }
            return;
        }
    }

    const cb_sx = max_h / comps[1].h_samp;
    const cb_sy = max_v / comps[1].v_samp;
    const cr_sx = max_h / comps[2].h_samp;
    const cr_sy = max_v / comps[2].v_samp;

    const y_sx = max_h / comps[0].h_samp;
    const y_sy = max_v / comps[0].v_samp;

    for (0..max_py) |py| {
        const drow = out_img.pixels[(base_y + py) * stride + base_x * 3 ..];
        const y_row = (py / y_sy) * y_w;
        const cb_row = (py / cb_sy) * cb_w;
        const cr_row = (py / cr_sy) * cr_w;

        if (is_adobe_rgb) {
            for (0..max_px) |px| {
                drow[px * 3] = planes[0][y_row + px / y_sx];
                drow[px * 3 + 1] = planes[1][cb_row + px / cb_sx];
                drow[px * 3 + 2] = planes[2][cr_row + px / cr_sx];
            }
        } else {
            for (0..max_px) |px| {
                const yv = planes[0][y_row + px / y_sx];
                const cbv = planes[1][cb_row + px / cb_sx];
                const crv = planes[2][cr_row + px / cr_sx];
                ycbcrToRgb(yv, cbv, crv, drow[px * 3 ..][0..3]);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Progressive JPEG Scan Decoder & Scaled Renderer
// ---------------------------------------------------------------------------

fn decodeProgressiveScan(
    br: *BitReader,
    ns: usize,
    scan_comps: []const usize,
    comps: []Component,
    max_h: usize,
    max_v: usize,
    restart_interval: usize,
    dc_tables: *const [4]HuffTable,
    ac_tables: *const [4]HuffTable,
    ss: u8,
    se: u8,
    ah: u4,
    al: u4,
    prog_coeffs: *[4][]i16,
) DecodeError!void {
    var eobrun: usize = 0;
    var mcu_since_rst: usize = 0;

    for (scan_comps) |ci| comps[ci].dc_pred = 0;

    if (ns == 1) {
        // Non-interleaved scan (single component)
        const ci = scan_comps[0];
        const comp = &comps[ci];
        const coeffs = prog_coeffs[ci];
        const dc_ht = &dc_tables[comp.dc_ht];
        const ac_ht = &ac_tables[comp.ac_ht];
        const total_blocks = comp.blocks_w * comp.blocks_h;

        for (0..total_blocks) |bi| {
            if (restart_interval > 0 and mcu_since_rst == restart_interval) {
                br.resetForRestart();
                comp.dc_pred = 0;
                eobrun = 0;
                mcu_since_rst = 0;
            }
            const blk = coeffs[bi * 64 ..][0..64];
            if (ss == 0) {
                try decodeProgressiveDcBlock(br, dc_ht, &comp.dc_pred, blk, ah, al);
            } else {
                try decodeProgressiveAcBlock(br, ac_ht, blk, ss, se, ah, al, &eobrun);
            }
            mcu_since_rst += 1;
        }
    } else {
        // Interleaved DC scan
        const mcu_cols = comps[scan_comps[0]].blocks_w / comps[scan_comps[0]].h_samp;
        const mcu_rows = comps[scan_comps[0]].blocks_h / comps[scan_comps[0]].v_samp;
        _ = max_h;
        _ = max_v;

        for (0..mcu_rows) |my| {
            for (0..mcu_cols) |mx| {
                if (restart_interval > 0 and mcu_since_rst == restart_interval) {
                    br.resetForRestart();
                    for (scan_comps) |ci| comps[ci].dc_pred = 0;
                    mcu_since_rst = 0;
                }
                for (scan_comps) |ci| {
                    const comp = &comps[ci];
                    const dc_ht = &dc_tables[comp.dc_ht];
                    const coeffs = prog_coeffs[ci];
                    for (0..comp.v_samp) |bv| {
                        for (0..comp.h_samp) |bh| {
                            const bx = mx * comp.h_samp + bh;
                            const by = my * comp.v_samp + bv;
                            const blk = coeffs[(by * comp.blocks_w + bx) * 64 ..][0..64];
                            try decodeProgressiveDcBlock(br, dc_ht, &comp.dc_pred, blk, ah, al);
                        }
                    }
                }
                mcu_since_rst += 1;
            }
        }
    }
}

fn decodeProgressiveDcBlock(
    br: *BitReader,
    dc_ht: *const HuffTable,
    dc_pred: *i32,
    blk: *[64]i16,
    ah: u4,
    al: u4,
) DecodeError!void {
    if (ah == 0) {
        if (!dc_ht.valid) return error.InvalidHuffmanTable;
        const ssss: u5 = @intCast((try br.decodeHuff(dc_ht)) & 0x0F);
        const diff = br.receiveExtend(ssss);
        dc_pred.* += diff;
        blk[0] = @intCast(dc_pred.* << al);
    } else {
        const bit: i16 = @intCast(br.readBits(1));
        blk[0] |= bit << al;
    }
}

fn decodeProgressiveAcBlock(
    br: *BitReader,
    ac_ht: *const HuffTable,
    blk: *[64]i16,
    ss: u8,
    se: u8,
    ah: u4,
    al: u4,
    eobrun: *usize,
) DecodeError!void {
    if (!ac_ht.valid) return error.InvalidHuffmanTable;
    const p1: i16 = @as(i16, 1) << al;
    const m1: i16 = -p1;

    if (ah == 0) {
        if (eobrun.* > 0) {
            eobrun.* -= 1;
            return;
        }
        var k: usize = ss;
        while (k <= se and k < 64) {
            const sym = try br.decodeHuff(ac_ht);
            const r = sym >> 4;
            const s: u5 = @intCast(sym & 0x0F);
            if (s == 0) {
                if (r == 15) {
                    k += 16;
                } else {
                    eobrun.* = (@as(usize, 1) << @intCast(r)) + br.readBits(@intCast(r)) - 1;
                    break;
                }
            } else {
                k += r;
                if (k >= 64) break;
                const val = br.receiveExtend(s);
                blk[k] = @intCast(val << al);
                k += 1;
            }
        }
    } else {
        // Successive approximation AC refinement
        var k: usize = ss;
        if (eobrun.* == 0) {
            while (k <= se and k < 64) {
                const sym = try br.decodeHuff(ac_ht);
                var r: usize = sym >> 4;
                const s: u5 = @intCast(sym & 0x0F);
                var val: i16 = 0;
                if (s == 1) {
                    val = if (br.readBits(1) != 0) p1 else m1;
                } else if (s == 0) {
                    if (r != 15) {
                        eobrun.* = (@as(usize, 1) << @intCast(r)) + br.readBits(@intCast(r));
                        break;
                    }
                } else return error.InvalidJpeg;

                while (k <= se and k < 64) : (k += 1) {
                    if (blk[k] != 0) {
                        if (br.readBits(1) != 0) {
                            if (blk[k] > 0) blk[k] += p1 else blk[k] += m1;
                        }
                    } else {
                        if (r == 0) {
                            if (val != 0) blk[k] = val;
                            k += 1;
                            break;
                        }
                        r -= 1;
                    }
                }
            }
        }
        if (eobrun.* > 0) {
            while (k <= se and k < 64) : (k += 1) {
                if (blk[k] != 0) {
                    if (br.readBits(1) != 0) {
                        if (blk[k] > 0) blk[k] += p1 else blk[k] += m1;
                    }
                }
            }
            eobrun.* -= 1;
        }
    }
}

fn renderProgressiveScaled(
    allocator: std.mem.Allocator,
    src_w: u32,
    src_h: u32,
    num_comps: usize,
    comps: []const Component,
    max_h: usize,
    max_v: usize,
    qtables: *const [4][64]i32,
    prog_coeffs: *const [4][]i16,
    scale: Scale,
    is_adobe_rgb: bool,
) DecodeError!RgbImage {
    const scale_div: u32 = @intFromEnum(scale);
    const out_w: u32 = @max(1, (src_w + scale_div - 1) / scale_div);
    const out_h: u32 = @max(1, (src_h + scale_div - 1) / scale_div);

    var out_img = try RgbImage.init(allocator, out_w, out_h);
    errdefer out_img.deinit(allocator);

    const bdim = scale.blockDim();
    const mcu_w = max_h * bdim;
    const mcu_h = max_v * bdim;
    const mcu_cols = (src_w + @as(u32, @intCast(max_h * 8)) - 1) / @as(u32, @intCast(max_h * 8));
    const mcu_rows = (src_h + @as(u32, @intCast(max_v * 8)) - 1) / @as(u32, @intCast(max_v * 8));

    var planes: [3][1024]u8 = undefined;

    for (0..mcu_rows) |my| {
        const base_y = my * mcu_h;
        const max_py = @min(mcu_h, @as(usize, out_h) -| base_y);

        for (0..mcu_cols) |mx| {
            for (0..num_comps) |ci| {
                const comp = comps[ci];
                const qt = &qtables[comp.qt_id];
                const coeffs = prog_coeffs[ci];
                const cw = @as(usize, comp.h_samp) * bdim;

                for (0..comp.v_samp) |bv| {
                    for (0..comp.h_samp) |bh| {
                        const bx = mx * comp.h_samp + bh;
                        const by = my * comp.v_samp + bv;
                        const raw = coeffs[(by * comp.blocks_w + bx) * 64 ..][0..64];
                        const bx0 = bh * bdim;
                        const by0 = bv * bdim;

                        switch (scale) {
                            .eighth => {
                                planes[ci][by0 * cw + bx0] = idct1x1(@as(i32, raw[0]) * qt[0]);
                            },
                            .quarter => {
                                var c: [9]i32 = @splat(0);
                                for (0..26) |k| {
                                    const slot = zz_to_2x2[k];
                                    if (slot != 0xFF) c[slot] = @as(i32, raw[k]) * qt[k];
                                }
                                var blk: [4]u8 = undefined;
                                idct2x2(&c, &blk);
                                planes[ci][by0 * cw + bx0] = blk[0];
                                planes[ci][by0 * cw + bx0 + 1] = blk[1];
                                planes[ci][(by0 + 1) * cw + bx0] = blk[2];
                                planes[ci][(by0 + 1) * cw + bx0 + 1] = blk[3];
                            },
                            .half => {
                                var c: [16]i32 = @splat(0);
                                for (0..26) |k| {
                                    const slot = zz_to_4x4[k];
                                    if (slot != 0xFF) c[slot] = @as(i32, raw[k]) * qt[k];
                                }
                                var blk: [16]u8 = undefined;
                                idct4x4(&c, &blk);
                                for (0..4) |r| @memcpy(planes[ci][(by0 + r) * cw + bx0 ..][0..4], blk[r * 4 ..][0..4]);
                            },
                            .full => {
                                var c: [64]i32 = @splat(0);
                                for (0..64) |k| c[zigzag[k]] = @as(i32, raw[k]) * qt[k];
                                var blk: [64]u8 = undefined;
                                idct8x8(&c, &blk);
                                for (0..8) |r| @memcpy(planes[ci][(by0 + r) * cw + bx0 ..][0..8], blk[r * 8 ..][0..8]);
                            },
                        }
                    }
                }
            }

            const base_x = mx * mcu_w;
            const max_px = @min(mcu_w, @as(usize, out_w) -| base_x);
            writeMcuToRgb(&out_img, &planes, num_comps, comps, max_h, max_v, bdim, base_x, base_y, max_px, max_py, is_adobe_rgb);
        }
    }

    return out_img;
}

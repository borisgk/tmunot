const std = @import("std");
const image = @import("image.zig");

pub const RgbImage = image.RgbImage;

pub const Filter = enum {
    catmull_rom,
    lanczos3,
};

const WEIGHT_BITS = 14;
const WEIGHT_ONE: i32 = 1 << WEIGHT_BITS;
const WEIGHT_HALF: i32 = 1 << (WEIGHT_BITS - 1);

inline fn clampU8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn catmullRom(x_in: f64) f64 {
    const x = @abs(x_in);
    if (x < 1.0) {
        return (1.5 * x - 2.5) * x * x + 1.0;
    } else if (x < 2.0) {
        return ((-0.5 * x + 2.5) * x - 4.0) * x + 2.0;
    }
    return 0.0;
}

fn sinc(x: f64) f64 {
    if (x == 0.0) return 1.0;
    const px = std.math.pi * x;
    return @sin(px) / px;
}

fn lanczos3(x_in: f64) f64 {
    const x = @abs(x_in);
    if (x < 3.0) return sinc(x) * sinc(x / 3.0);
    return 0.0;
}

fn filterRadius(filter: Filter) f64 {
    return switch (filter) {
        .catmull_rom => 2.0,
        .lanczos3 => 3.0,
    };
}

fn filterWeight(filter: Filter, x: f64) f64 {
    return switch (filter) {
        .catmull_rom => catmullRom(x),
        .lanczos3 => lanczos3(x),
    };
}

const TapSpan = struct {
    start: u32,
    count: u16,
    weight_offset: u32,
};

const FilterPlan = struct {
    spans: []TapSpan,
    weights: []i16,

    fn build(allocator: std.mem.Allocator, src_len: u32, dst_len: u32, filter: Filter) !FilterPlan {
        const spans = try allocator.alloc(TapSpan, dst_len);
        errdefer allocator.free(spans);

        const ratio: f64 = @as(f64, @floatFromInt(src_len)) / @as(f64, @floatFromInt(dst_len));
        const scale: f64 = if (ratio > 1.0) ratio else 1.0;
        const radius: f64 = filterRadius(filter) * scale;
        const max_taps: usize = @as(usize, @intFromFloat(@ceil(radius * 2.0))) + 2;

        var weights_list = try std.ArrayList(i16).initCapacity(allocator, @as(usize, dst_len) * max_taps);
        errdefer weights_list.deinit(allocator);

        var temp_f = try allocator.alloc(f64, max_taps);
        defer allocator.free(temp_f);

        for (0..dst_len) |di| {
            const center = (@as(f64, @floatFromInt(di)) + 0.5) * ratio - 0.5;
            const left_i: i64 = @max(0, @as(i64, @intFromFloat(@ceil(center - radius))));
            const right_i: i64 = @min(@as(i64, src_len) - 1, @as(i64, @intFromFloat(@floor(center + radius))));

            const start: u32 = @intCast(left_i);
            const count: usize = if (right_i >= left_i) @intCast(right_i - left_i + 1) else 1;
            const w_off: u32 = @intCast(weights_list.items.len);

            var sum: f64 = 0.0;
            for (0..count) |t| {
                const s_idx = @as(f64, @floatFromInt(start + @as(u32, @intCast(t))));
                const w = filterWeight(filter, (s_idx - center) / scale);
                temp_f[t] = w;
                sum += w;
            }

            if (sum == 0.0) {
                temp_f[0] = 1.0;
                sum = 1.0;
            }

            const inv_sum = @as(f64, @floatFromInt(WEIGHT_ONE)) / sum;
            var int_sum: i32 = 0;
            var max_idx: usize = 0;
            var max_abs: i32 = -1;

            for (0..count) |t| {
                const wi: i32 = @intFromFloat(@round(temp_f[t] * inv_sum));
                const w16: i16 = @intCast(std.math.clamp(wi, -32768, 32767));
                try weights_list.append(allocator, w16);
                int_sum += w16;
                const a: i32 = if (wi < 0) -wi else wi;
                if (a > max_abs) {
                    max_abs = a;
                    max_idx = t;
                }
            }

            // Fix rounding drift so weights sum to exactly WEIGHT_ONE (no brightness shift)
            const diff = WEIGHT_ONE - int_sum;
            if (diff != 0) {
                const adj: i32 = @as(i32, weights_list.items[w_off + max_idx]) + diff;
                weights_list.items[w_off + max_idx] = @intCast(std.math.clamp(adj, -32768, 32767));
            }

            spans[di] = .{
                .start = start,
                .count = @intCast(count),
                .weight_offset = w_off,
            };
        }

        return .{
            .spans = spans,
            .weights = try weights_list.toOwnedSlice(allocator),
        };
    }

    fn deinit(self: *FilterPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.spans);
        allocator.free(self.weights);
    }
};

/// High-speed separable two-pass fixed-point RGB resizer.
pub fn resizeRgb(
    allocator: std.mem.Allocator,
    src: RgbImage,
    dst_w: u32,
    dst_h: u32,
    filter: Filter,
) !RgbImage {
    if (src.width == dst_w and src.height == dst_h) {
        const copy = try RgbImage.init(allocator, dst_w, dst_h);
        @memcpy(copy.pixels, src.pixels);
        return copy;
    }

    var h_plan = try FilterPlan.build(allocator, src.width, dst_w, filter);
    defer h_plan.deinit(allocator);

    var v_plan = try FilterPlan.build(allocator, src.height, dst_h, filter);
    defer v_plan.deinit(allocator);

    // Intermediate buffer: dst_w x src.height (packed RGB)
    const tmp_stride: usize = @as(usize, dst_w) * 3;
    const tmp = try allocator.alloc(u8, tmp_stride * @as(usize, src.height));
    defer allocator.free(tmp);

    // Pass 1: Horizontal resize (4 rows at a time to reuse span & filter weights in L1 cache!)
    @setRuntimeSafety(false);
    const src_stride = src.rowStride();
    var y: usize = 0;
    while (y + 4 <= src.height) : (y += 4) {
        const s0 = src.pixels[y * src_stride ..];
        const s1 = src.pixels[(y + 1) * src_stride ..];
        const s2 = src.pixels[(y + 2) * src_stride ..];
        const s3 = src.pixels[(y + 3) * src_stride ..];

        const t0 = tmp[y * tmp_stride ..];
        const t1 = tmp[(y + 1) * tmp_stride ..];
        const t2 = tmp[(y + 2) * tmp_stride ..];
        const t3 = tmp[(y + 3) * tmp_stride ..];

        const V4 = @Vector(4, i32);
        const half4: V4 = @splat(WEIGHT_HALF);
        const shift4: @Vector(4, u5) = @splat(WEIGHT_BITS);

        for (0..dst_w) |x| {
            const span = h_plan.spans[x];
            const ws = h_plan.weights[span.weight_offset .. span.weight_offset + span.count];

            var r_acc: V4 = half4;
            var g_acc: V4 = half4;
            var b_acc: V4 = half4;

            var s_off: usize = @as(usize, span.start) * 3;
            for (ws) |w| {
                const wv: V4 = @splat(@as(i32, w));
                r_acc += V4{ s0[s_off], s1[s_off], s2[s_off], s3[s_off] } * wv;
                g_acc += V4{ s0[s_off + 1], s1[s_off + 1], s2[s_off + 1], s3[s_off + 1] } * wv;
                b_acc += V4{ s0[s_off + 2], s1[s_off + 2], s2[s_off + 2], s3[s_off + 2] } * wv;
                s_off += 3;
            }

            const rv = r_acc >> shift4;
            const gv = g_acc >> shift4;
            const bv = b_acc >> shift4;

            const d_off = x * 3;
            t0[d_off] = clampU8(rv[0]);
            t0[d_off + 1] = clampU8(gv[0]);
            t0[d_off + 2] = clampU8(bv[0]);
            t1[d_off] = clampU8(rv[1]);
            t1[d_off + 1] = clampU8(gv[1]);
            t1[d_off + 2] = clampU8(bv[1]);
            t2[d_off] = clampU8(rv[2]);
            t2[d_off + 1] = clampU8(gv[2]);
            t2[d_off + 2] = clampU8(bv[2]);
            t3[d_off] = clampU8(rv[3]);
            t3[d_off + 1] = clampU8(gv[3]);
            t3[d_off + 2] = clampU8(bv[3]);
        }
    }
    while (y < src.height) : (y += 1) {
        const srow = src.pixels[y * src_stride ..];
        const trow = tmp[y * tmp_stride ..];

        for (0..dst_w) |x| {
            const span = h_plan.spans[x];
            const ws = h_plan.weights[span.weight_offset .. span.weight_offset + span.count];

            var r_acc: i32 = WEIGHT_HALF;
            var g_acc: i32 = WEIGHT_HALF;
            var b_acc: i32 = WEIGHT_HALF;

            var s_off: usize = @as(usize, span.start) * 3;
            for (ws) |w| {
                const wi: i32 = w;
                r_acc += @as(i32, srow[s_off]) * wi;
                g_acc += @as(i32, srow[s_off + 1]) * wi;
                b_acc += @as(i32, srow[s_off + 2]) * wi;
                s_off += 3;
            }

            const d_off = x * 3;
            trow[d_off] = clampU8(r_acc >> WEIGHT_BITS);
            trow[d_off + 1] = clampU8(g_acc >> WEIGHT_BITS);
            trow[d_off + 2] = clampU8(b_acc >> WEIGHT_BITS);
        }
    }

    // Pass 2: Vertical resize (src.height -> dst_h across packed byte rows, SIMD 16 bytes at a time!)
    var dst = try RgbImage.init(allocator, dst_w, dst_h);
    errdefer dst.deinit(allocator);

    const Vec8i = @Vector(8, i32);
    const half_v: Vec8i = @splat(WEIGHT_HALF);
    const shift_v: @Vector(8, u5) = @splat(WEIGHT_BITS);
    const zero_v: Vec8i = @splat(0);
    const max_v: Vec8i = @splat(255);

    for (0..dst_h) |dy| {
        const span = v_plan.spans[dy];
        const ws = v_plan.weights[span.weight_offset .. span.weight_offset + span.count];
        const drow = dst.pixels[dy * tmp_stride ..];

        var col: usize = 0;
        while (col + 8 <= tmp_stride) : (col += 8) {
            var acc: Vec8i = half_v;
            for (ws, 0..) |w, t| {
                const sy = @as(usize, span.start) + t;
                const src_bytes: @Vector(8, u8) = tmp[sy * tmp_stride + col ..][0..8].*;
                const src_i32: Vec8i = src_bytes;
                acc += src_i32 * @as(Vec8i, @splat(@as(i32, w)));
            }
            const shifted = acc >> shift_v;
            const clamped = @max(zero_v, @min(max_v, shifted));
            const out_u8: @Vector(8, u8) = @intCast(clamped);
            drow[col..][0..8].* = out_u8;
        }

        while (col < tmp_stride) : (col += 1) {
            var acc: i32 = WEIGHT_HALF;
            for (ws, 0..) |w, t| {
                const sy = @as(usize, span.start) + t;
                acc += @as(i32, tmp[sy * tmp_stride + col]) * @as(i32, w);
            }
            drow[col] = clampU8(acc >> WEIGHT_BITS);
        }
    }

    return dst;
}

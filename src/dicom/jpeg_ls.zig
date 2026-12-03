const std = @import("std"); // T.87; no sample-interleaved scans or point transform
const core = @import("../core.zig");
const Allocator = std.mem.Allocator;
const jpeg = @import("jpeg.zig");

pub const Error = jpeg.Error;

const run_order = [32]u8{
    0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,  2,  3,  3,  3,  3,
    4, 4, 5, 5, 6, 6, 7, 7, 8, 9, 10, 11, 12, 13, 14, 15,
};

const Bits = struct { // after 0xFF only 7 data bits; zeros past a marker
    d: []const u8,
    p: usize = 0,
    acc: u64 = 0,
    n: u7 = 0,
    prev_ff: bool = false,

    fn fill(b: *Bits) void {
        while (b.n <= 48) {
            var byte: u64 = 0;
            var k: u7 = 8;
            const at_marker = b.p + 1 < b.d.len and b.d[b.p] == 0xFF and b.d[b.p + 1] >= 0x80;
            if (b.p < b.d.len and !at_marker) {
                byte = b.d[b.p];
                b.p += 1;
                const was_ff = byte == 0xFF;
                if (b.prev_ff) {
                    k = 7;
                    byte &= 0x7F;
                }
                b.prev_ff = was_ff;
            }
            b.acc = (b.acc << @intCast(k)) | byte;
            b.n += k;
        }
    }
    fn bit(b: *Bits) u32 {
        return b.bits(1);
    }
    fn bits(b: *Bits, k: u6) u32 {
        if (k == 0) return 0;
        if (b.n < k) b.fill();
        b.n -= k;
        return @intCast((b.acc >> @intCast(b.n)) & ((@as(u64, 1) << k) - 1));
    }
};

// i64: damaged streams must not overflow `a`
const Ctx = struct { a: i64, b: i32 = 0, c: i32 = 0, n: i32 = 1, nn: i32 = 0 };

pub fn golombK(n: i32, a: i64) Error!u6 { // valid streams never need k > 16
    var k: u6 = 0;
    while ((@as(i64, n) << k) < a) {
        k += 1;
        if (k > 16) return Error.BadJpeg;
    }
    return k;
}

fn ceilLog2(v: u32) u5 {
    var k: u5 = 0;
    while ((@as(u64, 1) << k) < v) k += 1;
    return k;
}

const Decoder = struct {
    br: Bits,
    maxval: i32,
    near: i32,
    range: i32,
    qbpp: u6,
    limit: u32,
    t1: i32,
    t2: i32,
    t3: i32,
    reset: i32,
    ctx: [365 + 2]Ctx,
    run_index: u5 = 0,

    fn quant(d: *const Decoder, v: i32) i32 {
        if (v <= -d.t3) return -4;
        if (v <= -d.t2) return -3;
        if (v <= -d.t1) return -2;
        if (v < -d.near) return -1;
        if (v <= d.near) return 0;
        if (v < d.t1) return 1;
        if (v < d.t2) return 2;
        if (v < d.t3) return 3;
        return 4;
    }

    fn golomb(d: *Decoder, k: u6, limit: u32) Error!i32 { // T.87 A.5.3
        if (limit <= d.qbpp + 1) return Error.BadJpeg;
        const glimit = limit - d.qbpp - 1;
        var q: u32 = 0;
        while (d.br.bit() == 0) {
            q += 1;
            if (q > glimit) return Error.BadJpeg;
        }
        if (q == glimit) return @intCast(d.br.bits(d.qbpp) + 1);
        return @intCast((q << @intCast(k)) + d.br.bits(k));
    }

    fn clampPrediction(d: *const Decoder, v0: i32) i32 { // T.87 A.4.5 / A.5.5
        var v = v0;
        const step = d.range * (2 * d.near + 1);
        if (v < -d.near) v += step else if (v > d.maxval + d.near) v -= step;
        return std.math.clamp(v, 0, d.maxval);
    }

    fn updateBias(c: *Ctx) void {
        if (c.b <= -c.n) {
            c.b += c.n;
            if (c.c > -128) c.c -= 1;
            if (c.b <= -c.n) c.b = -c.n + 1;
        } else if (c.b > 0) {
            c.b -= c.n;
            if (c.c < 127) c.c += 1;
            if (c.b > 0) c.b = 0;
        }
    }

    fn regular(d: *Decoder, q: usize, sign: i32, px0: i32) Error!i32 {
        const c = &d.ctx[q];
        const px = std.math.clamp(px0 + sign * c.c, 0, d.maxval);
        const k = try golombK(c.n, c.a);
        const m = try d.golomb(k, d.limit);
        var err: i32 = undefined;
        if (d.near == 0 and k == 0 and 2 * c.b <= -c.n) {
            err = if (m & 1 == 1) (m - 1) >> 1 else -(m >> 1) - 1;
        } else {
            err = if (m & 1 == 0) m >> 1 else -((m + 1) >> 1);
        }
        if (@abs(err) > d.range) return Error.BadJpeg; // errors are reduced modulo range
        c.b += err * (2 * d.near + 1);
        c.a += @intCast(@abs(err));
        if (c.n == d.reset) {
            c.a >>= 1;
            c.b >>= 1;
            c.n >>= 1;
        }
        c.n += 1;
        updateBias(c);
        return d.clampPrediction(px + sign * err * (2 * d.near + 1));
    }

    fn interruption(d: *Decoder, ra: i32, rb: i32) Error!i32 {
        const ritype: i32 = @intFromBool(@abs(ra - rb) <= d.near);
        const c = &d.ctx[365 + @as(usize, @intCast(ritype))];
        const temp = c.a + (c.n >> 1) * ritype;
        const k = try golombK(c.n, temp);
        const em = try d.golomb(k, d.limit - run_order[d.run_index] - 1);
        if (em > 2 * d.range) return Error.BadJpeg;
        const t = em + ritype;
        const map = t & 1 == 1;
        const abs_err = (t + @intFromBool(map)) >> 1;
        const err = if ((k != 0 or 2 * c.nn >= c.n) == map) -abs_err else abs_err;
        if (err < 0) c.nn += 1;
        c.a += (em + 1 - ritype) >> 1;
        if (c.n == d.reset) {
            c.a >>= 1;
            c.n >>= 1;
            c.nn >>= 1;
        }
        c.n += 1;
        if (ritype == 1) return d.clampPrediction(ra + err * (2 * d.near + 1));
        const s: i32 = if (rb > ra) 1 else -1;
        return d.clampPrediction(rb + err * s * (2 * d.near + 1));
    }
    // `prev` / `cur` have a guard sample on each side
    fn decodeLine(d: *Decoder, prev: []i32, cur: []i32, w: usize) Error!void {
        cur[0] = prev[1]; // Ra of the first sample = Rb
        var x: usize = 0;
        while (x < w) {
            const ra = cur[x];
            const rb = prev[x + 1];
            const rc = prev[x];
            const rd = prev[x + 2];
            const q1 = d.quant(rd - rb);
            const q2 = d.quant(rb - rc);
            const q3 = d.quant(rc - ra);
            if (q1 == 0 and q2 == 0 and q3 == 0) { // run mode
                var remaining: usize = w - x;
                var cnt: usize = 0;
                while (d.br.bit() == 1) {
                    const full = @as(usize, 1) << @intCast(run_order[d.run_index]);
                    const seg: usize = @min(full, remaining - cnt);
                    cnt += seg;
                    if (seg == full and d.run_index < 31) d.run_index += 1;
                    if (cnt == remaining) break;
                }
                if (cnt != remaining) cnt += d.br.bits(@intCast(run_order[d.run_index]));
                if (cnt > remaining) return Error.BadJpeg;
                @memset(cur[x + 1 ..][0..cnt], ra);
                x += cnt;
                remaining -= cnt;
                if (remaining > 0) {
                    cur[x + 1] = try d.interruption(cur[x], prev[x + 1]);
                    if (d.run_index > 0) d.run_index -= 1;
                    x += 1;
                }
            } else {
                var s1 = q1;
                var s2 = q2;
                var s3 = q3;
                var sign: i32 = 1;
                if (s1 < 0 or (s1 == 0 and (s2 < 0 or (s2 == 0 and s3 < 0)))) {
                    s1 = -s1;
                    s2 = -s2;
                    s3 = -s3;
                    sign = -1;
                }
                const q: usize = @intCast(81 * s1 + 9 * s2 + s3);
                const hi = @max(ra, rb); // median edge detector
                const lo = @min(ra, rb);
                const px = if (rc >= hi) lo else if (rc <= lo) hi else ra + rb - rc;
                cur[x + 1] = try d.regular(q, sign, px);
                x += 1;
            }
        }
        cur[w + 1] = cur[w];
    }
};

pub fn decode(
    gpa: Allocator,
    src: []const u8,
    rows: u32,
    cols: u32,
    bps: usize,
    nc: usize,
    out: []u8,
) Error!void {
    if (src.len < 4 or src[0] != 0xFF or src[1] != 0xD8) return Error.BadJpeg;
    if ((nc != 1 and nc != 3) or (bps != 1 and bps != 2)) return Error.Unsupported;
    var p: usize = 2;
    var pr: Params = .{};
    var have_sof = false;
    while (try jpeg.nextSegment(src, p)) |seg_info| : (p = seg_info.next) {
        const seg = seg_info.body;
        switch (seg_info.marker) {
            0xF7 => { // SOF55
                // must match the DICOM header
                if (seg.len < 6 or seg[5] != nc or seg.len < 6 + 3 * nc) return Error.Unsupported;
                pr.prec = seg[0];
                const h = std.mem.readInt(u16, seg[1..3], .big);
                const w = std.mem.readInt(u16, seg[3..5], .big);
                if (h != rows or w != cols or pr.prec < 2 or pr.prec > 16) return Error.BadJpeg;
                have_sof = true;
            },
            0xF8 => if (seg.len >= 11 and seg[0] == 1) { // LSE type 1: preset coding parameters
                pr.maxval = std.mem.readInt(u16, seg[1..3], .big);
                pr.t1 = std.mem.readInt(u16, seg[3..5], .big);
                pr.t2 = std.mem.readInt(u16, seg[5..7], .big);
                pr.t3 = std.mem.readInt(u16, seg[7..9], .big);
                pr.reset = std.mem.readInt(u16, seg[9..11], .big);
            } else if (seg.len > 0 and seg[0] != 1) return Error.Unsupported, // mapping tables etc.
            0xDA => {
                if (!have_sof or seg.len != 1 + 2 * nc + 3 or
                    seg[0] != nc) return Error.Unsupported;
                pr.near = seg[1 + 2 * nc];
                const ilv = seg[2 + 2 * nc];
                const pt = seg[3 + 2 * nc] & 0x0F;
                // one component, or three line-interleaved
                if (pt != 0 or ilv != @intFromBool(nc > 1)) return Error.Unsupported;
                return scan(gpa, src[seg_info.next..], pr, rows, cols, bps, nc, out);
            },
            else => {},
        }
    }
    return Error.BadJpeg;
}

const Params = struct { // 0 = default
    prec: u32 = 0,
    maxval: i32 = 0,
    t1: i32 = 0,
    t2: i32 = 0,
    t3: i32 = 0,
    reset: i32 = 0,
    near: i32 = 0,
};

fn scan(
    gpa: Allocator,
    data: []const u8,
    pr: Params,
    rows: u32,
    cols: u32,
    bps: usize,
    nc: usize,
    out: []u8,
) Error!void {
    const near = pr.near;
    const need = core.mulAll(usize, .{ rows, cols, bps, nc }) orelse return Error.BadJpeg;
    if (out.len < need) return Error.BadJpeg;
    const maxval: i32 = if (pr.maxval != 0) pr.maxval else (@as(i32, 1) << @intCast(pr.prec)) - 1;
    if (pr.maxval != 0 and pr.maxval >= @as(i32, 1) << @intCast(pr.prec)) return Error.BadJpeg;
    if (near > @divTrunc(maxval, 2)) return Error.BadJpeg;
    var def_t1: i32 = undefined; // T.87 C.2.4.1.1, each 0 threshold separately
    var def_t2: i32 = undefined;
    var def_t3: i32 = undefined;
    if (maxval >= 128) {
        const factor = @divTrunc(@min(maxval, 4095) + 128, 256);
        def_t1 = std.math.clamp(factor * (3 - 2) + 2 + 3 * near, near + 1, maxval);
        def_t2 = std.math.clamp(factor * (7 - 3) + 3 + 5 * near, def_t1, maxval);
        def_t3 = std.math.clamp(factor * (21 - 4) + 4 + 7 * near, def_t2, maxval);
    } else {
        const factor = @divTrunc(256, maxval + 1);
        def_t1 = std.math.clamp(@max(2, @divTrunc(3, factor) + 3 * near), near + 1, maxval);
        def_t2 = std.math.clamp(@max(3, @divTrunc(7, factor) + 5 * near), def_t1, maxval);
        def_t3 = std.math.clamp(@max(4, @divTrunc(21, factor) + 7 * near), def_t2, maxval);
    }
    const t1 = if (pr.t1 != 0) pr.t1 else def_t1;
    const t2 = if (pr.t2 != 0) pr.t2 else def_t2;
    const t3 = if (pr.t3 != 0) pr.t3 else def_t3;
    if (pr.t1 != 0 or pr.t2 != 0 or pr.t3 != 0) { // ranges of C.2.4.1.1
        if (!(near + 1 <= t1 and t1 <= t2 and t2 <= t3 and t3 <= maxval)) return Error.BadJpeg;
    }
    if (pr.reset != 0 and (pr.reset < 3 or pr.reset > @max(255, maxval + 1))) return Error.BadJpeg;
    const range = @divTrunc(maxval + 2 * near, 2 * near + 1) + 1;
    const bpp = @max(2, ceilLog2(@intCast(maxval + 1)));
    var d: Decoder = .{
        .br = .{ .d = data },
        .maxval = maxval,
        .near = near,
        .range = range,
        .qbpp = ceilLog2(@intCast(range)),
        .limit = 2 * (@as(u32, bpp) + @max(8, @as(u32, bpp))),
        .t1 = t1,
        .t2 = t2,
        .t3 = t3,
        .reset = if (pr.reset != 0) pr.reset else 64,
        .ctx = undefined,
    };
    const a0 = @max(2, @divTrunc(range + 32, 64));
    for (&d.ctx) |*c| c.* = .{ .a = a0 };

    const w: usize = cols; // contexts are shared by components, as in CharLS
    const rowbuf = try gpa.alloc(i32, 2 * nc * (w + 2));
    defer gpa.free(rowbuf);
    @memset(rowbuf, 0);
    var prev: [3][]i32 = undefined;
    var cur: [3][]i32 = undefined;
    var run_index: [3]u5 = @splat(0);
    for (0..nc) |c| {
        prev[c] = rowbuf[(2 * c) * (w + 2) ..][0 .. w + 2];
        cur[c] = rowbuf[(2 * c + 1) * (w + 2) ..][0 .. w + 2];
    }
    for (0..rows) |y| {
        for (0..nc) |c| {
            d.run_index = run_index[c];
            try d.decodeLine(prev[c], cur[c], w);
            run_index[c] = d.run_index;
            for (0..w) |i| {
                const v: u32 = @intCast(cur[c][i + 1]);
                const o = ((y * w + i) * nc + c) * bps;
                out[o] = @truncate(v);
                if (bps == 2) out[o + 1] = @truncate(v >> 8);
            }
        }
        for (0..nc) |c| std.mem.swap([]i32, &prev[c], &cur[c]);
    }
}

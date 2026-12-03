const std = @import("std"); // T.81 baseline (SOF0 / SOF1) and lossless (SOF3) decoders
const core = @import("../core.zig");

pub const Error = error{ BadJpeg, Unsupported, OutOfMemory };

pub const Segment = struct { marker: u8, body: []const u8, next: usize };

// null at EOI; standalone markers: empty body
pub fn nextSegment(src: []const u8, p0: usize) Error!?Segment {
    var p = p0;
    if (p >= src.len) return null;
    while (p + 1 < src.len and src[p] == 0xFF and src[p + 1] == 0xFF) p += 1;
    if (src.len - p < 2) return null;
    if (src[p] != 0xFF) return Error.BadJpeg;
    const marker = src[p + 1];
    if (marker == 0xD9) return null; // EOI / EOC
    if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) or
        marker == 0x4F or marker == 0x92 or marker == 0x93)
    {
        return .{ .marker = marker, .body = &.{}, .next = p + 2 };
    }
    if (src.len - p < 4) return null;
    const len: usize = std.mem.readInt(u16, src[p + 2 ..][0..2], .big);
    if (len < 2 or len > src.len - (p + 2)) return Error.BadJpeg;
    return .{ .marker = marker, .body = src[p + 4 .. p + 2 + len], .next = p + 2 + len };
}

pub const Huff = struct {
    lut: [512]u16 = @splat(0), // len << 8 | symbol for codes <= 9 bits, 0: longer
    maxcode: [17]i32 = @splat(-1),
    valptr: [17]i32 = @splat(0),
    mincode: [17]i32 = @splat(0),
    vals: [256]u8 = @splat(0),

    pub fn build(h: *Huff, counts: *const [16]u8, symbols: []const u8) Error!void {
        h.* = .{};
        @memcpy(h.vals[0..symbols.len], symbols);
        var code: i32 = 0;
        var k: usize = 0;
        for (1..17) |len| {
            h.valptr[len] = @intCast(k);
            h.mincode[len] = code;
            for (0..counts[len - 1]) |_| {
                // oversubscribed lengths
                if (code >= @as(i32, 1) << @intCast(len)) return Error.BadJpeg;
                if (len <= 9) {
                    const shift: u4 = @intCast(9 - len);
                    const base = @as(usize, @intCast(code)) << shift;
                    const entry = @as(u16, @intCast(len)) << 8 | symbols[k];
                    for (0..@as(usize, 1) << shift) |j| h.lut[base + j] = entry;
                }
                code += 1;
                k += 1;
            }
            h.maxcode[len] = if (counts[len - 1] > 0) code - 1 else -1;
            code <<= 1;
        }
    }

    pub fn decode(h: *const Huff, b: *Bits) Error!u8 {
        b.fill();
        const e = h.lut[@as(usize, @intCast(b.acc >> 55))];
        if (e != 0) {
            b.skip(@intCast(e >> 8));
            if (b.overrun()) return Error.BadJpeg;
            return @truncate(e);
        }
        for (10..17) |len| {
            const code: i32 = @intCast(b.acc >> @intCast(64 - len));
            if (h.maxcode[len] >= 0 and code <= h.maxcode[len] and code >= h.mincode[len]) {
                b.skip(@intCast(len));
                if (b.overrun()) return Error.BadJpeg;
                return h.vals[@intCast(h.valptr[len] + code - h.mincode[len])];
            }
        }
        return Error.BadJpeg;
    }
};

pub fn readDht(dc: *[4]Huff, ac: ?*[4]Huff, seg: []const u8) Error!void { // `ac` null for lossless
    var q: usize = 0;
    while (seg.len - q >= 17) {
        const class = seg[q] >> 4;
        const id = seg[q] & 0x0F;
        const counts: *const [16]u8 = seg[q + 1 ..][0..16];
        var total: usize = 0;
        for (counts) |c| total += c;
        if (class > 1 or id > 3 or total > 256 or total > seg.len - (q + 17)) return Error.BadJpeg;
        if (class == 0) {
            try dc[id].build(counts, seg[q + 17 ..][0..total]);
        } else if (ac) |ac_tables| {
            try ac_tables[id].build(counts, seg[q + 17 ..][0..total]);
        }
        q += 17 + total;
    }
}

// past a marker or EOF it yields zeros and counts `pad_bytes`: consuming those is BadJpeg
pub const Bits = struct {
    d: []const u8,
    p: usize = 0,
    acc: u64 = 0,
    n: u7 = 0,
    pad_bytes: usize = 0,

    pub fn fill(b: *Bits) void {
        while (b.n <= 56) {
            var byte: u8 = 0;
            if (b.p < b.d.len) {
                byte = b.d[b.p];
                if (byte == 0xFF) {
                    if (b.p + 1 < b.d.len and b.d[b.p + 1] == 0) {
                        b.p += 2;
                    } else {
                        byte = 0;
                        b.pad_bytes += 1;
                    }
                } else b.p += 1;
            } else {
                b.pad_bytes += 1;
            }
            b.acc |= @as(u64, byte) << @intCast(56 - b.n);
            b.n += 8;
        }
    }
    pub fn overrun(b: *const Bits) bool {
        return b.pad_bytes * 8 > b.n;
    }
    pub fn skip(b: *Bits, k: u6) void {
        b.acc <<= k;
        b.n -= k;
    }
    pub fn get(b: *Bits, k: u6) Error!u32 { // k <= 16
        if (k == 0) return 0;
        b.fill();
        const v: u32 = @intCast(b.acc >> @intCast(64 - @as(u7, k)));
        b.skip(k);
        if (b.overrun()) return Error.BadJpeg;
        return v;
    }
    pub fn restart(b: *Bits) Error!void { // drops buffered bits, steps over RSTn
        if (b.overrun()) return Error.BadJpeg;
        b.acc = 0;
        b.n = 0;
        b.pad_bytes = 0;
        while (b.p + 1 < b.d.len) : (b.p += 1) {
            if (b.d[b.p] == 0xFF and b.d[b.p + 1] >= 0xD0 and b.d[b.p + 1] <= 0xD7) break;
        }
        if (b.p + 1 >= b.d.len) return Error.BadJpeg;
        b.p += 2;
    }
};

pub fn extend(v: u32, s: u6) i32 { // T.81 F.2.2.1
    const vv: i32 = @intCast(v);
    const one: i32 = 1;
    return if (vv < (one << @intCast(s - 1))) vv - (one << @intCast(s)) + 1 else vv;
}

// SOF0 / SOF1, 8 or 12 bit, 1 or 3 components (one interleaved scan), YCbCr returned as stored.
// The IDCT is libjpeg's "islow", so output matches libjpeg(-turbo)
pub const baseline = struct {
    const zigzag = [64]u8{
        0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    };

    const F_0_298: i64 = 2446; // libjpeg jidctint.c, CONST_BITS = 13
    const F_0_390: i64 = 3196;
    const F_0_541: i64 = 4433;
    const F_0_765: i64 = 6270;
    const F_0_899: i64 = 7373;
    const F_1_175: i64 = 9633;
    const F_1_501: i64 = 12299;
    const F_1_847: i64 = 15137;
    const F_1_961: i64 = 16069;
    const F_2_053: i64 = 16819;
    const F_2_562: i64 = 20995;
    const F_3_072: i64 = 25172;
    const const_bits = 13;

    fn descale(x: i64, n: u6) i64 {
        return (x + (@as(i64, 1) << (n - 1))) >> n;
    }

    // 1-D pass over 8 values, stride `s`
    fn idct1d(in: []const i64, out: []i64, s: usize, shift: u6) void {
        const z2 = in[2 * s];
        const z3 = in[6 * s];
        const z1 = (z2 + z3) * F_0_541;
        const tmp2 = z1 + z3 * -F_1_847;
        const tmp3 = z1 + z2 * F_0_765;
        const tmp0 = (in[0] + in[4 * s]) << const_bits;
        const tmp1 = (in[0] - in[4 * s]) << const_bits;
        const t10 = tmp0 + tmp3;
        const t13 = tmp0 - tmp3;
        const t11 = tmp1 + tmp2;
        const t12 = tmp1 - tmp2;

        var o0 = in[7 * s];
        var o1 = in[5 * s];
        var o2 = in[3 * s];
        var o3 = in[1 * s];
        var y1 = o0 + o3;
        var y2 = o1 + o2;
        var y3 = o0 + o2;
        var y4 = o1 + o3;
        const y5 = (y3 + y4) * F_1_175;
        o0 *= F_0_298;
        o1 *= F_2_053;
        o2 *= F_3_072;
        o3 *= F_1_501;
        y1 *= -F_0_899;
        y2 *= -F_2_562;
        y3 = y3 * -F_1_961 + y5;
        y4 = y4 * -F_0_390 + y5;
        o0 += y1 + y3;
        o1 += y2 + y4;
        o2 += y2 + y3;
        o3 += y1 + y4;

        out[0] = descale(t10 + o3, shift);
        out[7 * s] = descale(t10 - o3, shift);
        out[1 * s] = descale(t11 + o2, shift);
        out[6 * s] = descale(t11 - o2, shift);
        out[2 * s] = descale(t12 + o1, shift);
        out[5 * s] = descale(t12 - o1, shift);
        out[3 * s] = descale(t13 + o0, shift);
        out[4 * s] = descale(t13 - o0, shift);
    }

    fn idct(coef: *const [64]i64, prec: u5, out: *[64]u16) void {
        const pass1: u6 = if (prec == 8) 2 else 1;
        var ws: [64]i64 = undefined;
        for (0..8) |c| idct1d(coef[c..], ws[c..], 8, const_bits - pass1);
        var row: [8]i64 = undefined;
        const mid: i64 = @as(i64, 1) << @intCast(prec - 1);
        const hi: i64 = (@as(i64, 1) << @intCast(prec)) - 1;
        for (0..8) |r| {
            idct1d(ws[r * 8 ..], &row, 1, const_bits + pass1 + 3);
            for (0..8) |c| out[r * 8 + c] = @intCast(std.math.clamp(row[c] + mid, 0, hi));
        }
    }

    const Comp = struct { id: u8 = 0, h: u8 = 1, v: u8 = 1, tq: u8 = 0, dc: u8 = 0, ac: u8 = 0 };

    // `bps` bytes per sample; chroma is upsampled (libjpeg's triangle filter for 2x1)
    pub fn decode(
        gpa: std.mem.Allocator,
        src: []const u8,
        rows: u32,
        cols: u32,
        bps: usize,
        nc: usize,
        out: []u8,
    ) Error!void {
        if (src.len < 4 or src[0] != 0xFF or src[1] != 0xD8) return Error.BadJpeg;
        if ((nc != 1 and nc != 3) or (bps != 1 and bps != 2)) return Error.Unsupported;
        var tables: [2][4]Huff = undefined;
        for (&tables) |*row| for (row) |*h| {
            h.* = .{}; // `@splat(@splat(.{}))` would keep a 12 KB constant
        };
        var quant: [4][64]u16 = @splat(@splat(1));
        var comps: [3]Comp = @splat(.{});
        var prec: u5 = 0;
        var restart: u32 = 0;
        var have_sof = false;
        var p: usize = 2;
        while (try nextSegment(src, p)) |seg| : (p = seg.next) {
            switch (seg.marker) {
                0xC0, 0xC1 => { // SOF0 baseline, SOF1 extended sequential
                    const b = seg.body;
                    if (b.len < 6 or b[5] != nc or b.len < 6 + 3 * nc) return Error.Unsupported;
                    if (b[0] != 8 and b[0] != 12) return Error.Unsupported;
                    prec = @intCast(b[0]);
                    const height = std.mem.readInt(u16, b[1..3], .big);
                    const width = std.mem.readInt(u16, b[3..5], .big);
                    if (height != rows or width != cols) return Error.BadJpeg;
                    for (0..nc) |c| {
                        const sampling = b[7 + 3 * c];
                        comps[c] = .{
                            .id = b[6 + 3 * c],
                            .h = sampling >> 4,
                            .v = sampling & 15,
                            .tq = b[8 + 3 * c] & 3,
                        };
                        const h, const v = .{ comps[c].h, comps[c].v };
                        if (h < 1 or h > 2 or v < 1 or v > 2) return Error.Unsupported;
                    }
                    if (nc == 1) { // a single-component scan is not interleaved: one block per MCU
                        comps[0].h = 1;
                        comps[0].v = 1;
                    }
                    have_sof = true;
                },
                0xC2, 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return Error.Unsupported,
                0xC4 => try readDht(&tables[0], &tables[1], seg.body),
                0xDB => { // DQT
                    var q: usize = 0;
                    while (q < seg.body.len) {
                        const wide = seg.body[q] >> 4 != 0;
                        const id = seg.body[q] & 3;
                        q += 1;
                        const size: usize = if (wide) 128 else 64;
                        if (size > seg.body.len - q) return Error.BadJpeg;
                        for (0..64) |i| {
                            quant[id][zigzag[i]] = if (wide)
                                std.mem.readInt(u16, seg.body[q + 2 * i ..][0..2], .big)
                            else
                                seg.body[q + i];
                        }
                        q += size;
                    }
                },
                0xDD => if (seg.body.len >= 2) {
                    restart = std.mem.readInt(u16, seg.body[0..2], .big);
                },
                0xDA => {
                    const b = seg.body;
                    // one interleaved scan
                    if (!have_sof or b.len != 1 + 2 * nc + 3 or
                        b[0] != nc) return Error.Unsupported;
                    const need = core.mulAll(usize, .{ rows, cols, bps, nc }) orelse
                        return Error.BadJpeg;
                    if (out.len < need) return Error.BadJpeg;
                    var sos_order: [3]usize = undefined;
                    var seen: [3]bool = @splat(false);
                    for (0..nc) |k| {
                        const c = for (0..nc) |c| {
                            if (comps[c].id == b[1 + 2 * k]) break c;
                        } else return Error.BadJpeg;
                        if (seen[c]) return Error.BadJpeg;
                        seen[c] = true;
                        sos_order[k] = c;
                        comps[c].dc = b[2 + 2 * k] >> 4 & 3;
                        comps[c].ac = b[2 + 2 * k] & 3;
                    }
                    const data = src[seg.next..];
                    const cs = comps[0..nc];
                    return scan(gpa, data, &tables, &quant, cs, sos_order[0..nc], prec, restart, rows, cols, bps, out);
                },
                else => {},
            }
        }
        return Error.BadJpeg;
    }

    fn scan(
        gpa: std.mem.Allocator,
        data: []const u8,
        tables: *const [2][4]Huff,
        quant: *const [4][64]u16,
        comps: []const Comp,
        sos_order: []const usize,
        prec: u5,
        restart: u32,
        rows: u32,
        cols: u32,
        bps: usize,
        out: []u8,
    ) Error!void {
        const nc = comps.len;
        var b: Bits = .{ .d = data };
        var hmax: u32 = 1;
        var vmax: u32 = 1;
        for (comps) |c| {
            hmax = @max(hmax, c.h);
            vmax = @max(vmax, c.v);
        }
        const mcux = (cols + 8 * hmax - 1) / (8 * hmax);
        const mcuy = (rows + 8 * vmax - 1) / (8 * vmax);
        var planes: [3][]u16 = undefined; // padded to whole MCUs
        var pw: [3]usize = undefined;
        var n_alloc: usize = 0;
        defer for (planes[0..n_alloc]) |pl| gpa.free(pl);
        for (comps, 0..) |c, i| {
            pw[i] = @as(usize, mcux) * c.h * 8;
            const ph = @as(usize, mcuy) * c.v * 8;
            const n_el = std.math.mul(usize, pw[i], ph) catch return Error.OutOfMemory;
            planes[i] = try gpa.alloc(u16, n_el);
            n_alloc += 1;
        }
        var pred: [3]i64 = @splat(0);
        var count: u32 = 0;
        for (0..mcuy) |my| for (0..mcux) |mx| {
            if (restart != 0 and count == restart) { // restart interval boundary
                try b.restart();
                pred = @splat(0);
                count = 0;
            }
            count += 1;
            for (sos_order) |ci| {
                const cm = comps[ci];
                for (0..cm.v) |bv| for (0..cm.h) |bh| {
                    const dc = &tables[0][cm.dc];
                    const ac = &tables[1][cm.ac];
                    const q = &quant[cm.tq];
                    var coef: [64]i64 = @splat(0);
                    const t = try dc.decode(&b);
                    if (t > 15) return Error.BadJpeg;
                    const diff: i64 = if (t == 0) 0 else extend(try b.get(@intCast(t)), @intCast(t));
                    pred[ci] += diff;
                    // valid DC predictors are small: no IDCT overflow
                    if (@abs(pred[ci]) > 1 << 20) return Error.BadJpeg;
                    coef[0] = pred[ci] * q[0];
                    var k: usize = 1;
                    while (k < 64) {
                        const rs = try ac.decode(&b);
                        const s: u6 = @intCast(rs & 15);
                        const r = rs >> 4;
                        if (s == 0) {
                            if (r != 15) break; // end of block
                            k += 16;
                            continue;
                        }
                        k += r;
                        if (k > 63) return Error.BadJpeg;
                        const nat = zigzag[k];
                        coef[nat] = @as(i64, extend(try b.get(s), s)) * q[nat];
                        k += 1;
                    }
                    var blk: [64]u16 = undefined;
                    idct(&coef, prec, &blk);
                    const x0 = (mx * cm.h + bh) * 8;
                    const y0 = (my * cm.v + bv) * 8;
                    for (0..8) |r| {
                        @memcpy(planes[ci][(y0 + r) * pw[ci] + x0 ..][0..8], blk[r * 8 ..][0..8]);
                    }
                };
            }
        };
        for (comps, 0..) |cm, ci| {
            const sx = hmax / cm.h; // replication factor
            const sy = vmax / cm.v;
            const cw = (cols * cm.h + hmax - 1) / hmax; // real width of this component
            for (0..rows) |y| for (0..cols) |x| {
                const row = planes[ci][(y / sy) * pw[ci] ..];
                var v: u32 = row[x / sx];
                if (sx == 2 and sy == 1) { // libjpeg "fancy" h2v1 triangle filter
                    const i = x / 2;
                    const cur: u32 = row[i];
                    if (x % 2 == 0) {
                        v = if (i == 0) cur else (3 * cur + row[i - 1] + 1) >> 2;
                    } else {
                        v = if (i + 1 >= cw) cur else (3 * cur + row[i + 1] + 2) >> 2;
                    }
                }
                const o = ((y * cols + x) * nc + ci) * bps;
                out[o] = @truncate(v);
                if (bps == 2) out[o + 1] = @truncate(v >> 8);
            };
        }
    }
};

pub const lossless = struct { // SOF3: 1 or 3 components, 2-16 bit, no restarts
    pub fn decode(
        gpa: std.mem.Allocator,
        src: []const u8,
        rows: u32,
        cols: u32,
        bps: usize,
        nc: usize,
        out: []u8,
    ) Error!void {
        if (src.len < 4 or src[0] != 0xFF or src[1] != 0xD8) return Error.BadJpeg;
        if ((nc != 1 and nc != 3) or (bps != 1 and bps != 2)) return Error.Unsupported;
        var tables: [4]Huff = undefined;
        for (&tables) |*h| h.* = .{};
        var comp_ids: [3]u8 = @splat(0);
        var prec: u5 = 0;
        var have_sof = false;
        var p: usize = 2;
        while (try nextSegment(src, p)) |seg| : (p = seg.next) {
            switch (seg.marker) {
                0xC3 => { // SOF3 lossless
                    // must match the DICOM header
                    if (seg.body.len < 6 or seg.body[5] != nc or seg.body.len < 6 + 3 * nc) {
                        return Error.Unsupported;
                    }
                    const h = std.mem.readInt(u16, seg.body[1..3], .big);
                    const w = std.mem.readInt(u16, seg.body[3..5], .big);
                    const bits = seg.body[0];
                    if (h != rows or w != cols or bits < 2 or bits > 16) return Error.BadJpeg;
                    for (0..nc) |c| comp_ids[c] = seg.body[6 + 3 * c];
                    prec = @intCast(bits);
                    have_sof = true;
                },
                0xC0...0xC2, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return Error.Unsupported,
                0xC4 => try readDht(&tables, null, seg.body),
                0xDD => if (seg.body.len >= 2 and std.mem.readInt(u16, seg.body[0..2], .big) != 0) {
                    return Error.Unsupported;
                },
                0xDA => {
                    const b = seg.body;
                    if (!have_sof or b.len != 1 + 2 * nc + 3 or
                        b[0] != nc) return Error.Unsupported;
                    var hf: [3]*const Huff = undefined;
                    var sos_order: [3]usize = undefined;
                    var seen: [3]bool = @splat(false);
                    for (0..nc) |k| {
                        const c = for (0..nc) |c| {
                            if (comp_ids[c] == b[1 + 2 * k]) break c;
                        } else return Error.BadJpeg;
                        if (seen[c]) return Error.BadJpeg;
                        seen[c] = true;
                        sos_order[k] = c;
                        hf[k] = &tables[b[2 + 2 * k] >> 4 & 3];
                    }
                    const predictor = b[1 + 2 * nc];
                    const need = core.mulAll(usize, .{ rows, cols, bps, nc }) orelse
                        return Error.BadJpeg;
                    if (predictor < 1 or predictor > 7 or out.len < need) return Error.BadJpeg;
                    const point_transform = b[3 + 2 * nc] & 0x0F;
                    if (point_transform >= prec) return Error.BadJpeg;
                    const pt: u5 = @intCast(point_transform);
                    const data = src[seg.next..];
                    return scan(gpa, data, hf[0..nc], sos_order[0..nc], prec, pt, predictor, rows, cols, bps, out);
                },
                else => {},
            }
        }
        return Error.BadJpeg;
    }

    fn scan(
        gpa: std.mem.Allocator,
        data: []const u8,
        hfs: []const *const Huff,
        sos_order: []const usize,
        prec: u5,
        pt: u5,
        pred: u8,
        rows: u32,
        cols: u32,
        bps: usize,
        out: []u8,
    ) Error!void {
        var b: Bits = .{ .d = data };
        const nc = hfs.len;
        const mask: i32 = (@as(i32, 1) << prec) - 1;
        const init: i32 = @as(i32, 1) << @intCast(prec - pt - 1);
        // per component Rb and Ra rows, swapped per row
        const rows_buf = try gpa.alloc(i32, 2 * nc * cols);
        defer gpa.free(rows_buf);
        var prev: [3][]i32 = undefined;
        var cur: [3][]i32 = undefined;
        for (0..nc) |c| {
            prev[c] = rows_buf[(2 * c) * cols ..][0..cols];
            cur[c] = rows_buf[(2 * c + 1) * cols ..][0..cols];
        }
        for (0..rows) |y| {
            for (0..cols) |x| {
                for (sos_order, 0..) |c, k| {
                    const px: i32 = if (y == 0)
                        (if (x == 0) init else cur[c][x - 1])
                    else if (x == 0)
                        prev[c][0]
                    else blk: {
                        const ra = cur[c][x - 1];
                        const rb = prev[c][x];
                        const rc = prev[c][x - 1];
                        break :blk switch (pred) {
                            1 => ra,
                            2 => rb,
                            3 => rc,
                            4 => ra + rb - rc,
                            5 => ra + ((rb - rc) >> 1),
                            6 => rb + ((ra - rc) >> 1),
                            else => (ra + rb) >> 1,
                        };
                    };
                    const t = try hfs[k].decode(&b);
                    if (t > 16) return Error.BadJpeg; // above 16: corrupt table
                    const diff: i32 = if (t == 16)
                        32768
                    else if (t > 0)
                        extend(try b.get(@intCast(t)), @intCast(t))
                    else
                        0;
                    const v = (px + diff) & mask;
                    cur[c][x] = v;
                    const o = ((y * cols + x) * nc + c) * bps;
                    const sv: u32 = @intCast(v << pt);
                    out[o] = @truncate(sv);
                    if (bps == 2) out[o + 1] = @truncate(sv >> 8);
                }
            }
            for (0..nc) |c| std.mem.swap([]i32, &prev[c], &cur[c]);
        }
    }
};

// T.800 Annex C, D. Coefficients are in HALF units (value * 2 with midpoint bit): `>> 1` gives the
// reversible value, `* 0.5 * step` the irreversible one
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Orient = enum(u2) { ll, hl, lh, hh };

const Qe = struct { qe: u16, nmps: u8, nlps: u8, sw: u1 };
const qe_table = [47]Qe{
    .{ .qe = 0x5601, .nmps = 1, .nlps = 1, .sw = 1 },   .{ .qe = 0x3401, .nmps = 2, .nlps = 6, .sw = 0 },
    .{ .qe = 0x1801, .nmps = 3, .nlps = 9, .sw = 0 },   .{ .qe = 0x0AC1, .nmps = 4, .nlps = 12, .sw = 0 },
    .{ .qe = 0x0521, .nmps = 5, .nlps = 29, .sw = 0 },  .{ .qe = 0x0221, .nmps = 38, .nlps = 33, .sw = 0 },
    .{ .qe = 0x5601, .nmps = 7, .nlps = 6, .sw = 1 },   .{ .qe = 0x5401, .nmps = 8, .nlps = 14, .sw = 0 },
    .{ .qe = 0x4801, .nmps = 9, .nlps = 14, .sw = 0 },  .{ .qe = 0x3801, .nmps = 10, .nlps = 14, .sw = 0 },
    .{ .qe = 0x3001, .nmps = 11, .nlps = 17, .sw = 0 }, .{ .qe = 0x2401, .nmps = 12, .nlps = 18, .sw = 0 },
    .{ .qe = 0x1C01, .nmps = 13, .nlps = 20, .sw = 0 }, .{ .qe = 0x1601, .nmps = 29, .nlps = 21, .sw = 0 },
    .{ .qe = 0x5601, .nmps = 15, .nlps = 14, .sw = 1 }, .{ .qe = 0x5401, .nmps = 16, .nlps = 14, .sw = 0 },
    .{ .qe = 0x5101, .nmps = 17, .nlps = 15, .sw = 0 }, .{ .qe = 0x4801, .nmps = 18, .nlps = 16, .sw = 0 },
    .{ .qe = 0x3801, .nmps = 19, .nlps = 17, .sw = 0 }, .{ .qe = 0x3401, .nmps = 20, .nlps = 18, .sw = 0 },
    .{ .qe = 0x3001, .nmps = 21, .nlps = 19, .sw = 0 }, .{ .qe = 0x2801, .nmps = 22, .nlps = 19, .sw = 0 },
    .{ .qe = 0x2401, .nmps = 23, .nlps = 20, .sw = 0 }, .{ .qe = 0x2201, .nmps = 24, .nlps = 21, .sw = 0 },
    .{ .qe = 0x1C01, .nmps = 25, .nlps = 22, .sw = 0 }, .{ .qe = 0x1801, .nmps = 26, .nlps = 23, .sw = 0 },
    .{ .qe = 0x1601, .nmps = 27, .nlps = 24, .sw = 0 }, .{ .qe = 0x1401, .nmps = 28, .nlps = 25, .sw = 0 },
    .{ .qe = 0x1201, .nmps = 29, .nlps = 26, .sw = 0 }, .{ .qe = 0x1101, .nmps = 30, .nlps = 27, .sw = 0 },
    .{ .qe = 0x0AC1, .nmps = 31, .nlps = 28, .sw = 0 }, .{ .qe = 0x09C1, .nmps = 32, .nlps = 29, .sw = 0 },
    .{ .qe = 0x08A1, .nmps = 33, .nlps = 30, .sw = 0 }, .{ .qe = 0x0521, .nmps = 34, .nlps = 31, .sw = 0 },
    .{ .qe = 0x0441, .nmps = 35, .nlps = 32, .sw = 0 }, .{ .qe = 0x02A1, .nmps = 36, .nlps = 33, .sw = 0 },
    .{ .qe = 0x0221, .nmps = 37, .nlps = 34, .sw = 0 }, .{ .qe = 0x0141, .nmps = 38, .nlps = 35, .sw = 0 },
    .{ .qe = 0x0111, .nmps = 39, .nlps = 36, .sw = 0 }, .{ .qe = 0x0085, .nmps = 40, .nlps = 37, .sw = 0 },
    .{ .qe = 0x0049, .nmps = 41, .nlps = 38, .sw = 0 }, .{ .qe = 0x0025, .nmps = 42, .nlps = 39, .sw = 0 },
    .{ .qe = 0x0015, .nmps = 43, .nlps = 40, .sw = 0 }, .{ .qe = 0x0009, .nmps = 44, .nlps = 41, .sw = 0 },
    .{ .qe = 0x0005, .nmps = 45, .nlps = 42, .sw = 0 }, .{ .qe = 0x0001, .nmps = 45, .nlps = 43, .sw = 0 },
    .{ .qe = 0x5601, .nmps = 46, .nlps = 46, .sw = 0 },
};

const ctx_rl = 17; // 0-8 zero coding, 9-13 sign, 14-16 refinement
const ctx_uni = 18;

const mq_qe: [94]u16 = blk: { // index * 2 + mps, switch folded into `lps_next`
    var t: [94]u16 = undefined;
    for (0..94) |s| t[s] = qe_table[s / 2].qe;
    break :blk t;
};
const mq_mps_next: [94]u8 = blk: {
    var t: [94]u8 = undefined;
    for (0..94) |s| t[s] = @as(u8, qe_table[s / 2].nmps) * 2 + (s & 1);
    break :blk t;
};
const mq_lps_next: [94]u8 = blk: {
    var t: [94]u8 = undefined;
    for (0..94) |s| {
        const e = qe_table[s / 2];
        const mps: u8 = (s & 1) ^ e.sw;
        t[s] = @as(u8, e.nlps) * 2 + mps;
    }
    break :blk t;
};

const Mq = struct {
    d: []const u8,
    bp: usize = 0,
    c: u32 = 0,
    a: u32 = 0,
    ct: u8 = 0,
    st: [19]u8 = @splat(0),

    fn byte(m: *const Mq, i: usize) u32 {
        return if (i < m.d.len) m.d[i] else 0xFF; // past the end the stream reads as 0xFF 0xFF...
    }
    fn resetContexts(m: *Mq) void {
        @memset(&m.st, 0);
        m.st[0] = 4 * 2;
        m.st[ctx_rl] = 3 * 2;
        m.st[ctx_uni] = 46 * 2;
    }
    fn bytein(m: *Mq) void {
        if (m.byte(m.bp) == 0xFF) {
            if (m.byte(m.bp + 1) > 0x8F) {
                m.c += 0xFF00;
                m.ct = 8;
            } else {
                m.bp += 1;
                m.c += m.byte(m.bp) << 9;
                m.ct = 7;
            }
        } else {
            m.bp += 1;
            m.c += m.byte(m.bp) << 8;
            m.ct = 8;
        }
    }
    fn start(m: *Mq, d: []const u8) void { // contexts are kept
        m.d = d;
        m.bp = 0;
        m.c = m.byte(0) << 16;
        m.bytein();
        m.c <<= 7;
        m.ct -= 7;
        m.a = 0x8000;
    }
    inline fn renorm(m: *Mq) void { // shifts as many bits at once as buffered
        while (true) {
            if (m.ct == 0) m.bytein();
            const n: u5 = @intCast(@min(@as(u32, m.ct), @clz(@as(u16, @intCast(m.a)))));
            m.a <<= n;
            m.c <<= n;
            m.ct -= n;
            if (m.a >= 0x8000) break;
        }
    }
    inline fn decode(m: *Mq, cx: usize) u1 {
        const s = m.st[cx];
        const qe: u32 = mq_qe[s];
        const mps: u1 = @intCast(s & 1);
        m.a -= qe;
        var d: u1 = undefined;
        if ((m.c >> 16) < qe) { // LPS exchange
            if (m.a < qe) {
                d = mps;
                m.st[cx] = mq_mps_next[s];
            } else {
                d = ~mps;
                m.st[cx] = mq_lps_next[s];
            }
            m.a = qe;
            m.renorm();
        } else {
            m.c -= qe << 16;
            if (m.a & 0x8000 == 0) { // MPS exchange
                if (m.a < qe) {
                    d = ~mps;
                    m.st[cx] = mq_lps_next[s];
                } else {
                    d = mps;
                    m.st[cx] = mq_mps_next[s];
                }
                m.renorm();
            } else d = mps;
        }
        return d;
    }
};

const F_N: u16 = 0x01; // neighbour significance (8), signs (4), own state
const F_S: u16 = 0x02;
const F_W: u16 = 0x04;
const F_E: u16 = 0x08;
const F_NW: u16 = 0x10;
const F_NE: u16 = 0x20;
const F_SW: u16 = 0x40;
const F_SE: u16 = 0x80;
const F_SGN_N: u16 = 0x100;
const F_SGN_S: u16 = 0x200;
const F_SGN_W: u16 = 0x400;
const F_SGN_E: u16 = 0x800;
const F_SIG: u16 = 0x1000;
const F_REF: u16 = 0x2000;
const F_VISIT: u16 = 0x4000;
const F_NEG: u16 = 0x8000;
const F_NEIGH: u16 = 0xFF;

fn zcContext(h: u32, v: u32, d: u32) u8 { // T.800 Table D.1
    if (h == 2) return 8;
    if (h == 1) return if (v >= 1) 7 else if (d >= 1) 6 else 5;
    if (v == 2) return 4;
    if (v == 1) return 3;
    return if (d >= 2) 2 else if (d == 1) 1 else 0;
}

fn zcContextHh(hv: u32, d: u32) u8 { // HH depends on the diagonals first
    if (d >= 3) return 8;
    if (d == 2) return if (hv >= 1) 7 else 6;
    if (d == 1) return if (hv >= 2) 5 else if (hv == 1) 4 else 3;
    return if (hv >= 2) 2 else if (hv == 1) 1 else 0;
}

const zc_lut: [3][256]u8 = blk: {
    @setEvalBranchQuota(100000);
    var t: [3][256]u8 = undefined;
    for (0..256) |f| {
        const h = @popCount(@as(u8, @intCast(f)) & 0x0C);
        const v = @popCount(@as(u8, @intCast(f)) & 0x03);
        const d = @popCount(@as(u8, @intCast(f)) & 0xF0);
        for (0..3) |o| {
            var hh = h;
            var vv = v;
            if (o == 1) { // HL: swap horizontal and vertical
                hh = v;
                vv = h;
            }
            t[o][f] = if (o == 2) zcContextHh(h + v, d) else zcContext(hh, vv, d);
        }
    }
    break :blk t;
};

// T.800 Table D.3, ctx * 2 + xor; index bits 0-3: significance of N S W E, 4-7: negative signs
const sc_lut: [256]u8 = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u8 = undefined;
    for (0..256) |k| {
        const sig = [4]bool{ k & 1 != 0, k & 2 != 0, k & 4 != 0, k & 8 != 0 }; // N S W E
        const neg = [4]bool{ k & 16 != 0, k & 32 != 0, k & 64 != 0, k & 128 != 0 };
        var c: [4]i32 = undefined;
        for (0..4) |q| c[q] = if (!sig[q]) 0 else if (neg[q]) -1 else 1;
        const h = std.math.clamp(c[2] + c[3], -1, 1);
        const v = std.math.clamp(c[0] + c[1], -1, 1);
        var ctx: u8 = undefined;
        var xor: u8 = 0;
        if (h == 1) {
            ctx = if (v == 1) 13 else if (v == 0) 12 else 11;
        } else if (h == 0) {
            if (v == 1) ctx = 10 else if (v == 0) ctx = 9 else {
                ctx = 10;
                xor = 1;
            }
        } else {
            ctx = if (v == 1) 11 else if (v == 0) 12 else 13;
            xor = 1;
        }
        t[k] = ctx * 2 + xor;
    }
    break :blk t;
};

pub const T1 = struct {
    flags: std.ArrayList(u16) = .empty,
    mq: Mq = .{ .d = "" },
    w: u32 = 0,
    h: u32 = 0,
    fw: usize = 0,
    orient: usize = 0,
    val: std.ArrayList(i32) = .empty, // half units, row-major

    pub fn deinit(t: *T1, gpa: Allocator) void {
        t.flags.deinit(gpa);
        t.val.deinit(gpa);
    }

    fn markSignificant(t: *T1, i: usize, neg: bool) void {
        const fw = t.fw;
        const f = t.flags.items;
        const sn: u16 = @intFromBool(neg);
        f[i] |= F_SIG | (F_NEG * sn);
        f[i - fw - 1] |= F_SE;
        f[i - fw] |= F_S | (F_SGN_S * sn);
        f[i - fw + 1] |= F_SW;
        f[i - 1] |= F_E | (F_SGN_E * sn);
        f[i + 1] |= F_W | (F_SGN_W * sn);
        f[i + fw - 1] |= F_NE;
        f[i + fw] |= F_N | (F_SGN_N * sn);
        f[i + fw + 1] |= F_NW;
    }

    fn newSig(t: *T1, x: usize, y: usize, bp: u5) void {
        const i = (y + 1) * t.fw + x + 1;
        const fl = t.flags.items[i];
        const sc = sc_lut[(fl & 0x0F) | ((fl >> 4) & 0xF0)];
        const neg = (t.mq.decode(sc >> 1) ^ @as(u1, @intCast(sc & 1))) == 1;
        t.markSignificant(i, neg);
        const v: i32 = @as(i32, 3) << bp;
        t.val.items[y * t.w + x] = if (neg) -v else v;
    }

    inline fn columnFlags(t: *const T1, x: usize, y0: usize, y1: usize) u16 {
        var o: u16 = 0;
        var i = (y0 + 1) * t.fw + x + 1;
        for (y0..y1) |_| {
            o |= t.flags.items[i];
            i += t.fw;
        }
        return o;
    }

    fn sigProp(t: *T1, bp: u5) void {
        var y0: usize = 0;
        while (y0 < t.h) : (y0 += 4) {
            const y1 = @min(y0 + 4, t.h);
            for (0..t.w) |x| {
                if (t.columnFlags(x, y0, y1) & F_NEIGH == 0) continue;
                for (y0..y1) |y| {
                    const i = (y + 1) * t.fw + x + 1;
                    const f = t.flags.items[i];
                    if (f & (F_SIG | F_VISIT) != 0 or f & F_NEIGH == 0) continue;
                    const bit = t.mq.decode(zc_lut[t.orient][f & F_NEIGH]);
                    t.flags.items[i] |= F_VISIT;
                    if (bit == 1) t.newSig(x, y, bp);
                }
            }
        }
    }

    fn magRef(t: *T1, bp: u5) void {
        var y0: usize = 0;
        while (y0 < t.h) : (y0 += 4) {
            const y1 = @min(y0 + 4, t.h);
            for (0..t.w) |x| {
                if (t.columnFlags(x, y0, y1) & F_SIG == 0) continue; // nothing significant yet
                for (y0..y1) |y| {
                    const i = (y + 1) * t.fw + x + 1;
                    const f = t.flags.items[i];
                    if (f & (F_SIG | F_VISIT) != F_SIG) continue;
                    const ctx: u8 = if (f & F_REF != 0) 16 else if (f & F_NEIGH != 0) 15 else 14;
                    const bit = t.mq.decode(ctx);
                    t.flags.items[i] |= F_REF;
                    const delta: i32 = @as(i32, 1) << bp;
                    const v = &t.val.items[y * t.w + x];
                    const step = if (bit == 1) delta else -delta;
                    v.* += if (v.* < 0) -step else step;
                }
            }
        }
    }

    fn cleanup(t: *T1, bp: u5) void {
        const m = &t.mq;
        var y0: usize = 0;
        while (y0 < t.h) : (y0 += 4) {
            for (0..t.w) |x| {
                var y = y0;
                const full = y0 + 4 <= t.h;
                if (full) {
                    const col = (y0 + 1) * t.fw + x + 1;
                    const f = t.flags.items;
                    const any = f[col] | f[col + t.fw] | f[col + 2 * t.fw] | f[col + 3 * t.fw];
                    if (any & (F_SIG | F_VISIT | F_NEIGH) == 0) {
                        if (m.decode(ctx_rl) == 0) continue; // all four stay insignificant
                        const r: usize = (@as(usize, m.decode(ctx_uni)) << 1) | m.decode(ctx_uni);
                        y = y0 + r;
                        t.newSig(x, y, bp);
                        y += 1;
                    }
                }
                while (y < @min(y0 + 4, t.h)) : (y += 1) {
                    const i = (y + 1) * t.fw + x + 1;
                    const f = t.flags.items[i];
                    if (f & (F_SIG | F_VISIT) != 0) continue;
                    if (m.decode(zc_lut[t.orient][f & F_NEIGH]) == 1) t.newSig(x, y, bp);
                }
            }
        }
        for (t.flags.items) |*f| f.* &= ~F_VISIT;
    }

    // single MQ segment, default style. `mb` = magnitude bit-planes (guard + exponent - 1), `zbp` =
    // missing top planes
    pub fn decode(
        t: *T1,
        gpa: Allocator,
        w: u32,
        h: u32,
        orient: Orient,
        mb: u32,
        zbp: u32,
        data: []const u8,
        passes: u32,
    ) !void {
        t.w = w;
        t.h = h;
        t.fw = w + 2;
        t.orient = switch (orient) {
            .ll, .lh => 0,
            .hl => 1,
            .hh => 2,
        };
        try t.flags.resize(gpa, (w + 2) * (h + 2));
        @memset(t.flags.items, 0);
        try t.val.resize(gpa, w * h);
        @memset(t.val.items, 0);
        if (mb <= zbp or passes == 0) return;
        if (mb - zbp > 24) return error.Unsupported; // cap keeps 5/3 lifting and RCT in range
        var bp: i32 = @intCast(mb - zbp - 1);
        var kind: u2 = 2; // 0 sigprop, 1 magref, 2 cleanup
        t.mq.resetContexts();
        t.mq.start(data);
        for (0..passes) |_| {
            if (bp < 0) return;
            const b: u5 = @intCast(bp);
            switch (kind) {
                0 => t.sigProp(b),
                1 => t.magRef(b),
                else => t.cleanup(b),
            }
            if (kind == 2) {
                kind = 0;
                bp -= 1;
            } else kind += 1;
        }
    }
};

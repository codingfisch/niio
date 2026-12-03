// T.800 codestream, also JP2-wrapped. Up to 4 components without subsampling, up to 16 bit.
// Unsupported: code-block styles other than default (never tested on real streams), POC, PPM/PPT,
// RGN, HTJ2K
const std = @import("std");
const core = @import("../core.zig");
const Allocator = std.mem.Allocator;
const t1 = @import("jpeg2000_t1.zig");

pub const Error = error{ BadCodestream, Unsupported } || Allocator.Error;

pub const Decoded = struct { // returned by `decodeAlloc`
    width: u32,
    height: u32,
    ncomp: u32,
    depth: u8,
    signed: bool,
    bps: usize,
    data: []u8, // little-endian, interleaved

    pub fn deinit(img: Decoded, gpa: Allocator) void {
        gpa.free(img.data);
    }
};

// ── parameters ──

const CompInfo = struct { depth: u8 = 8, signed: bool = false, dx: u8 = 1, dy: u8 = 1 };

const SizMarker = struct {
    x1: u32 = 0,
    y1: u32 = 0,
    x0: u32 = 0,
    y0: u32 = 0,
    tw: u32 = 0,
    th: u32 = 0,
    tx0: u32 = 0,
    ty0: u32 = 0,
    ncomp: u32 = 0,
    comps: [4]CompInfo = @splat(.{}),
};

const CodingStyle = struct {
    nl: u8 = 0,
    cbw: u8 = 6,
    cbh: u8 = 6,
    style: u8 = 0,
    reversible: bool = true,
    ppx: [33]u8 = @splat(15),
    ppy: [33]u8 = @splat(15),
};

const Quant = struct {
    style: u8 = 0,
    guard: u8 = 0,
    n: u8 = 0,
    exps: [97]u8 = @splat(0),
    mants: [97]u16 = @splat(0),
};

const Params = struct {
    prog: u8 = 0,
    layers: u16 = 1,
    mct: u8 = 0,
    sop: bool = false,
    eph: bool = false,
    cod: CodingStyle = .{},
    coc: [4]?CodingStyle = @splat(null),
    qcd: Quant = .{},
    qcc: [4]?Quant = @splat(null),
    tile_coc_mask: u4 = 0, // components with a tile-part COC (preserved if tile COD follows)
    tile_qcc_mask: u4 = 0,
};

const Reader = struct {
    d: []const u8,
    p: usize = 0,
    fn readU8(r: *Reader) Error!u8 {
        if (r.p >= r.d.len) return Error.BadCodestream;
        r.p += 1;
        return r.d[r.p - 1];
    }
    fn readU16(r: *Reader) Error!u16 {
        return @as(u16, try r.readU8()) << 8 | try r.readU8();
    }
    fn readU32(r: *Reader) Error!u32 {
        return @as(u32, try r.readU16()) << 16 | try r.readU16();
    }
};

fn readSpcod(r: *Reader, cc: *CodingStyle, has_prec: bool) Error!void {
    cc.nl = try r.readU8();
    if (cc.nl > 32) return Error.BadCodestream;
    const xcb = try r.readU8();
    const ycb = try r.readU8();
    if (xcb > 8 or ycb > 8) return Error.BadCodestream; // exponent - 2: 255 must not overflow
    cc.cbw = xcb + 2;
    cc.cbh = ycb + 2;
    if (cc.cbw + cc.cbh > 12) return Error.BadCodestream;
    cc.style = try r.readU8();
    if (cc.style != 0) return Error.Unsupported; // bypass, reset, termall, causal, seg symbols
    cc.reversible = (try r.readU8()) == 1;
    cc.ppx = @splat(15);
    cc.ppy = @splat(15);
    if (has_prec) for (0..@as(usize, cc.nl) + 1) |i| {
        const b = try r.readU8();
        cc.ppx[i] = b & 15;
        cc.ppy[i] = b >> 4;
        // T.800 A.6.1: 0 only at resolution 0 (fuzz)
        if (i > 0 and (cc.ppx[i] == 0 or cc.ppy[i] == 0)) return Error.BadCodestream;
    };
}

fn readQuant(r: *Reader, len_left: usize) Error!Quant {
    var q: Quant = .{};
    const s = try r.readU8();
    q.style = s & 0x1F;
    q.guard = s >> 5;
    if (len_left == 0) return Error.BadCodestream;
    const n = len_left - 1;
    switch (q.style) {
        0 => {
            if (n > 97) return Error.BadCodestream;
            for (0..n) |i| q.exps[i] = (try r.readU8()) >> 3;
            q.n = @intCast(n);
        },
        1, 2 => {
            if (n / 2 > 97) return Error.BadCodestream;
            for (0..n / 2) |i| {
                const v = try r.readU16();
                q.exps[i] = @intCast(v >> 11);
                q.mants[i] = v & 0x7FF;
            }
            q.n = @intCast(n / 2);
        },
        else => return Error.BadCodestream,
    }
    return q;
}

fn applyMarker( // `r` is after the length field
    marker: u8,
    r: *Reader,
    len: usize,
    siz: *const SizMarker,
    p: *Params,
    in_tile: bool,
) Error!void {
    const start = r.p;
    switch (marker) {
        0x52 => { // COD
            const scod = try r.readU8();
            p.sop = scod & 2 != 0;
            p.eph = scod & 4 != 0;
            p.prog = try r.readU8();
            p.layers = try r.readU16();
            p.mct = try r.readU8();
            if (p.layers == 0) return Error.BadCodestream;
            try readSpcod(r, &p.cod, scod & 1 != 0);
            if (in_tile) for (0..4) |c| { // tile COD beats main COC, not tile COC
                if ((p.tile_coc_mask & (@as(u4, 1) << @intCast(c))) == 0) p.coc[c] = null;
            };
        },
        0x53 => { // COC (ncomp <= 4, so component index is always 1 byte)
            const c = try r.readU8();
            if (c >= siz.ncomp) return Error.BadCodestream;
            const scoc = try r.readU8();
            var cc: CodingStyle = .{};
            try readSpcod(r, &cc, scoc & 1 != 0);
            p.coc[c] = cc;
            if (in_tile) p.tile_coc_mask |= @as(u4, 1) << @intCast(c);
        },
        0x5C => { // QCD
            if (len < 2) return Error.BadCodestream;
            p.qcd = try readQuant(r, len - 2);
            if (in_tile) for (0..4) |c| {
                if ((p.tile_qcc_mask & (@as(u4, 1) << @intCast(c))) == 0) p.qcc[c] = null;
            };
        },
        0x5D => { // QCC
            const c = try r.readU8();
            if (c >= siz.ncomp) return Error.BadCodestream;
            const used = r.p - start;
            if (len < 2 or len - 2 < used) return Error.BadCodestream;
            p.qcc[c] = try readQuant(r, len - 2 - used);
            if (in_tile) p.tile_qcc_mask |= @as(u4, 1) << @intCast(c);
        },
        else => {},
    }
}

// ── tag tree and packet-header bit reader ──

const BitReader = struct {
    d: []const u8,
    p: usize = 0,
    buf: u32 = 0,
    ct: u8 = 0,

    fn bytein(b: *BitReader) Error!void {
        b.buf = (b.buf << 8) & 0xFFFF;
        b.ct = if (b.buf == 0xFF00) 7 else 8;
        if (b.p >= b.d.len) return Error.BadCodestream;
        b.buf |= b.d[b.p];
        b.p += 1;
    }
    fn bit(b: *BitReader) Error!u32 {
        if (b.ct == 0) try b.bytein();
        b.ct -= 1;
        return (b.buf >> @intCast(b.ct)) & 1;
    }
    fn bits(b: *BitReader, n: u32) Error!u32 {
        var v: u32 = 0;
        for (0..n) |_| v = (v << 1) | try b.bit();
        return v;
    }
    fn alignByte(b: *BitReader) Error!void {
        if (b.buf & 0xFF == 0xFF) try b.bytein();
        b.ct = 0;
    }
};

const TagTree = struct {
    value: []u32 = &.{}, // leaves first; value maxInt = unknown
    low: []u32 = &.{},
    lw: [16]u32 = undefined,
    off: [16]u32 = undefined,
    levels: u8 = 0,

    fn init(a: Allocator, w: u32, h: u32) Allocator.Error!TagTree {
        var t: TagTree = .{};
        if (w == 0 or h == 0) return t;
        var cw = w;
        var ch = h;
        var total: u32 = 0;
        while (true) {
            t.lw[t.levels] = cw;
            t.off[t.levels] = total;
            t.levels += 1;
            total += cw * ch;
            if (cw == 1 and ch == 1) break;
            cw = (cw + 1) / 2;
            ch = (ch + 1) / 2;
        }
        t.value = try a.alloc(u32, total);
        t.low = try a.alloc(u32, total);
        @memset(t.value, std.math.maxInt(u32));
        @memset(t.low, 0);
        return t;
    }

    // true if the leaf's value < threshold
    fn decode(t: *TagTree, b: *BitReader, x: u32, y: u32, threshold: u32) Error!bool {
        var path: [16]u32 = undefined;
        var lx = x;
        var ly = y;
        for (0..t.levels) |l| {
            path[l] = t.off[l] + ly * t.lw[l] + lx;
            lx >>= 1;
            ly >>= 1;
        }
        var low: u32 = 0;
        var l: usize = t.levels;
        while (l > 0) {
            l -= 1;
            const n = path[l];
            if (low > t.low[n]) t.low[n] = low else low = t.low[n];
            while (low < threshold and low < t.value[n]) {
                if (try b.bit() == 1) t.value[n] = low else low += 1;
            }
            t.low[n] = low;
        }
        return t.value[path[0]] < threshold;
    }
};

// ── tile structures ──

const CodeBlock = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    started: bool = false, // has been included in some earlier layer
    lblock: u32 = 3,
    zbp: u32 = 0,
    passes: u32 = 0, // total passes accumulated across layers (default style: one MQ segment)
    data: std.ArrayList(u8) = .empty,
    pend: u32 = 0, // byte count announced by the current packet header
};

const Band = struct { orient: t1.Orient, x0: i64, y0: i64, x1: i64, y1: i64, mb: u32, step: f32 };

const PrecinctBand = struct {
    ncw: u32 = 0,
    nch: u32 = 0,
    cbs: []CodeBlock = &.{},
    incl: TagTree = .{},
    zbp: TagTree = .{},
};

const Precinct = struct { bands: [3]PrecinctBand = @splat(.{}) };

const Resolution = struct {
    x0: i64,
    y0: i64,
    x1: i64,
    y1: i64,
    pw: u32,
    ph: u32,
    px0: i64, // index of the first precinct column/row on the global precinct grid
    py0: i64,
    ppx: u8,
    ppy: u8,
    nbands: u8,
    bands: [3]Band,
    precs: []Precinct,
};

const TileComp = struct { cod: CodingStyle, res: []Resolution };

fn ceilShift(a: i64, s: u8) i64 {
    return (a + (@as(i64, 1) << @intCast(s)) - 1) >> @intCast(s);
}
fn ceilDiv(a: i64, b: i64) i64 {
    return @divFloor(a + b - 1, b);
}

fn buildComp(
    a: Allocator,
    siz: *const SizMarker,
    p: *const Params,
    c: usize,
    tx0: i64,
    ty0: i64,
    tx1: i64,
    ty1: i64,
) Allocator.Error!TileComp {
    const cod = p.coc[c] orelse p.cod;
    const q = p.qcc[c] orelse p.qcd;
    const ci = siz.comps[c];
    const cx0 = ceilDiv(tx0, ci.dx);
    const cy0 = ceilDiv(ty0, ci.dy);
    const cx1 = ceilDiv(tx1, ci.dx);
    const cy1 = ceilDiv(ty1, ci.dy);
    const nl = cod.nl;
    const res = try a.alloc(Resolution, @as(usize, nl) + 1);
    for (res, 0..) |*rs, r| {
        const sh: u8 = nl - @as(u8, @intCast(r));
        rs.x0 = ceilShift(cx0, sh);
        rs.y0 = ceilShift(cy0, sh);
        rs.x1 = ceilShift(cx1, sh);
        rs.y1 = ceilShift(cy1, sh);
        rs.ppx = cod.ppx[r];
        rs.ppy = cod.ppy[r];
        rs.px0 = rs.x0 >> @intCast(rs.ppx);
        rs.py0 = rs.y0 >> @intCast(rs.ppy);
        rs.pw = if (rs.x1 > rs.x0) @intCast(ceilShift(rs.x1, rs.ppx) - rs.px0) else 0;
        rs.ph = if (rs.y1 > rs.y0) @intCast(ceilShift(rs.y1, rs.ppy) - rs.py0) else 0;
        rs.nbands = if (r == 0) 1 else 3;
        for (0..rs.nbands) |bi| {
            const orient: t1.Orient = if (r == 0) .ll else @fromBackingInt(@intCast(bi + 1));
            const nb: u8 = if (r == 0) nl else nl - @as(u8, @intCast(r)) + 1;
            const xob: i64 = if (orient == .hl or orient == .hh) 1 else 0;
            const yob: i64 = if (orient == .lh or orient == .hh) 1 else 0;
            var b: Band = undefined;
            b.orient = orient;
            if (r == 0) {
                b.x0 = rs.x0;
                b.y0 = rs.y0;
                b.x1 = rs.x1;
                b.y1 = rs.y1;
            } else {
                b.x0 = ceilShift(cx0 - (xob << @intCast(nb - 1)), nb);
                b.y0 = ceilShift(cy0 - (yob << @intCast(nb - 1)), nb);
                b.x1 = ceilShift(cx1 - (xob << @intCast(nb - 1)), nb);
                b.y1 = ceilShift(cy1 - (yob << @intCast(nb - 1)), nb);
            }
            const qi: usize = if (r == 0) 0 else 1 + 3 * (r - 1) + (bi);
            var eps: i32 = 0;
            var mu: u32 = 0;
            if (q.style == 1) { // derived from the LL band
                eps = @as(i32, q.exps[0]) - @as(i32, nl) + @as(i32, nb);
                mu = q.mants[0];
            } else if (qi < q.n) {
                eps = q.exps[qi];
                mu = q.mants[qi];
            }
            b.mb = @intCast(@max(0, @as(i32, q.guard) + eps - 1));
            const gain: i32 = switch (orient) {
                .ll => 0,
                .hl, .lh => 1,
                .hh => 2,
            };
            const rb: i32 = @as(i32, ci.depth) + gain;
            const mantissa = @as(f32, 1.0) + @as(f32, @floatFromInt(mu)) / 2048.0;
            b.step = if (cod.reversible) 1.0 else std.math.ldexp(mantissa, @intCast(rb - eps));
            rs.bands[bi] = b;
        }
        rs.precs = try a.alloc(Precinct, @as(usize, rs.pw) * rs.ph);
        for (rs.precs, 0..) |*pr, pi| {
            pr.* = .{};
            const i: i64 = @intCast(pi % rs.pw);
            const j: i64 = @intCast(pi / rs.pw);
            for (0..rs.nbands) |bi| {
                const b = rs.bands[bi];
                var rx0: i64 = undefined; // in band coordinates
                var rx1: i64 = undefined;
                var ry0: i64 = undefined;
                var ry1: i64 = undefined;
                var cbw_e: u8 = undefined;
                var cbh_e: u8 = undefined;
                if (r == 0) {
                    rx0 = @max(b.x0, (rs.px0 + i) << @intCast(rs.ppx));
                    rx1 = @min(b.x1, (rs.px0 + i + 1) << @intCast(rs.ppx));
                    ry0 = @max(b.y0, (rs.py0 + j) << @intCast(rs.ppy));
                    ry1 = @min(b.y1, (rs.py0 + j + 1) << @intCast(rs.ppy));
                    cbw_e = @min(cod.cbw, rs.ppx);
                    cbh_e = @min(cod.cbh, rs.ppy);
                } else {
                    rx0 = @max(b.x0, (rs.px0 + i) << @intCast(rs.ppx - 1));
                    rx1 = @min(b.x1, (rs.px0 + i + 1) << @intCast(rs.ppx - 1));
                    ry0 = @max(b.y0, (rs.py0 + j) << @intCast(rs.ppy - 1));
                    ry1 = @min(b.y1, (rs.py0 + j + 1) << @intCast(rs.ppy - 1));
                    cbw_e = @min(cod.cbw, rs.ppx - 1);
                    cbh_e = @min(cod.cbh, rs.ppy - 1);
                }
                const pb = &pr.bands[bi];
                if (rx1 <= rx0 or ry1 <= ry0) continue;
                const gx0 = rx0 >> @intCast(cbw_e);
                const gy0 = ry0 >> @intCast(cbh_e);
                pb.ncw = @intCast(ceilShift(rx1, cbw_e) - gx0);
                pb.nch = @intCast(ceilShift(ry1, cbh_e) - gy0);
                pb.cbs = try a.alloc(CodeBlock, @as(usize, pb.ncw) * pb.nch);
                for (pb.cbs, 0..) |*cb, k| {
                    const cxi: i64 = gx0 + @as(i64, @intCast(k % pb.ncw));
                    const cyi: i64 = gy0 + @as(i64, @intCast(k / pb.ncw));
                    cb.* = .{
                        .x0 = @intCast(@max(rx0, cxi << @intCast(cbw_e))),
                        .y0 = @intCast(@max(ry0, cyi << @intCast(cbh_e))),
                        .x1 = @intCast(@min(rx1, (cxi + 1) << @intCast(cbw_e))),
                        .y1 = @intCast(@min(ry1, (cyi + 1) << @intCast(cbh_e))),
                    };
                }
                pb.incl = try TagTree.init(a, pb.ncw, pb.nch);
                pb.zbp = try TagTree.init(a, pb.ncw, pb.nch);
            }
        }
    }
    return .{ .cod = cod, .res = res };
}

// ── packets ──

fn readPacket( // default style: one segment per code-block
    a: Allocator,
    d: []const u8,
    pos: *usize,
    prec: *Precinct,
    nbands: u8,
    layer: u16,
    sop: bool,
    eph: bool,
) Error!void {
    var p = pos.*;
    if (sop and d.len - p >= 6 and d[p] == 0xFF and d[p + 1] == 0x91) p += 6;
    var b: BitReader = .{ .d = d, .p = p };
    if (try b.bit() == 0) { // empty packet
        try b.alignByte();
        p = b.p;
        if (eph and d.len - p >= 2 and d[p] == 0xFF and d[p + 1] == 0x92) p += 2;
        pos.* = p;
        return;
    }
    for (0..nbands) |bi| {
        const pb = &prec.bands[bi];
        for (pb.cbs, 0..) |*cb, k| {
            const cx: u32 = @intCast(k % pb.ncw);
            const cy: u32 = @intCast(k / pb.ncw);
            cb.pend = 0;
            const included = if (cb.started)
                try b.bit() == 1
            else
                try pb.incl.decode(&b, cx, cy, layer + 1);
            if (!included) continue;
            if (!cb.started) {
                var i: u32 = 1;
                while (!try pb.zbp.decode(&b, cx, cy, i)) : (i += 1) {
                    if (i > 64) return Error.BadCodestream;
                }
                cb.zbp = i - 1;
                cb.lblock = 3;
                cb.started = true;
            }
            var np: u32 = 1;
            if (try b.bit() == 1) {
                np = 2;
                if (try b.bit() == 1) {
                    const v = try b.bits(2);
                    if (v < 3) np = 3 + v else {
                        const w = try b.bits(5);
                        np = if (w < 31) 6 + w else 37 + try b.bits(7);
                    }
                }
            }
            while (try b.bit() == 1) cb.lblock += 1;
            const nbits = cb.lblock + (31 - @clz(np)); // + floor(log2(np))
            if (nbits > 32) return Error.BadCodestream;
            cb.pend = try b.bits(nbits);
            cb.passes = std.math.add(u32, cb.passes, np) catch return Error.BadCodestream;
        }
    }
    try b.alignByte();
    p = b.p;
    if (eph and d.len - p >= 2 and d[p] == 0xFF and d[p + 1] == 0x92) p += 2;
    for (0..nbands) |bi| {
        for (prec.bands[bi].cbs) |*cb| {
            const len: usize = cb.pend;
            cb.pend = 0;
            if (len == 0) continue;
            if (len > d.len - p) return Error.BadCodestream;
            try cb.data.appendSlice(a, d[p..][0..len]);
            p += len;
        }
    }
    pos.* = p;
}

const Packet = struct { key: [5]i64, c: usize, r: usize, pi: usize, l: u16 };

fn lessPacket(_: void, a: Packet, b: Packet) bool {
    for (0..5) |i| if (a.key[i] != b.key[i]) return a.key[i] < b.key[i];
    return false;
}

fn packetKey(
    prog: u8,
    tc: *const TileComp,
    c: usize,
    r: usize,
    px: usize,
    py: usize,
    pi: usize,
    l: usize,
    tx0: i64,
    ty0: i64,
) [5]i64 {
    const li: i64 = @intCast(l);
    const ri: i64 = @intCast(r);
    const ci: i64 = @intCast(c);
    if (prog <= 1) {
        const pii: i64 = @intCast(pi);
        return if (prog == 0) .{ li, ri, ci, pii, 0 } else .{ ri, li, ci, pii, 0 };
    }
    const rs = &tc.res[r];
    const sh: u8 = @intCast(tc.cod.nl - r);
    const sx: u6 = @intCast(@min(rs.ppx + sh, 62));
    const sy: u6 = @intCast(@min(rs.ppy + sh, 62));
    const x = @max((rs.px0 + @as(i64, @intCast(px))) << sx, tx0);
    const y = @max((rs.py0 + @as(i64, @intCast(py))) << sy, ty0);
    return switch (prog) {
        2 => .{ ri, y, x, ci, li }, // RPCL
        3 => .{ y, x, ci, ri, li }, // PCRL
        4 => .{ ci, y, x, ri, li }, // CPRL
        else => unreachable,
    };
}

// ── inverse wavelet transforms ──

const k97: f32 = 1.230174104914001;
const alpha: f32 = -1.586134342059924;
const beta: f32 = -0.052980118572961;
const gamma: f32 = 0.882911075530934;
const delta: f32 = 0.443506852043971;

// i64: damaged streams must not overflow
inline fn lift53(comptime odd: bool, v: i32, l: i32, r: i32) i32 {
    const sum: i64 = @as(i64, l) + r;
    const res: i64 = if (odd) @as(i64, v) + (sum >> 1) else @as(i64, v) - ((sum + 2) >> 2);
    return @intCast(std.math.clamp(res, std.math.minInt(i32), std.math.maxInt(i32)));
}

// `p0`: parity of x[0]'s coordinate, 0 = low-pass
fn inverseLift(comptime T: type, x: []T, p0: u1) void {
    const n = x.len;
    if (n == 1) {
        if (p0 == 1) x[0] = if (T == i32) x[0] >> 1 else x[0] / 2;
        return;
    }
    const first_even: usize = if (p0 == 0) 0 else 1; // index of the first low-pass sample
    const first_odd: usize = 1 - first_even;
    const lift_steps = .{
        .{ first_even, delta },
        .{ first_odd, gamma },
        .{ first_even, beta },
        .{ first_odd, alpha },
    };
    if (T == i32) {
        inline for (.{ false, true }) |odd| {
            var k = if (odd) first_odd else first_even;
            while (k < n) : (k += 2) {
                const l = x[if (k == 0) 1 else k - 1];
                const r = x[if (k + 1 >= n) n - 2 else k + 1];
                x[k] = lift53(odd, x[k], l, r);
            }
        }
    } else {
        var k = first_even;
        while (k < n) : (k += 2) x[k] *= k97;
        k = first_odd;
        while (k < n) : (k += 2) x[k] *= 1.0 / k97;
        inline for (lift_steps) |st| {
            var q: usize = st[0];
            while (q < n) : (q += 2) {
                const l = x[if (q == 0) 1 else q - 1];
                const r = x[if (q + 1 >= n) n - 2 else q + 1];
                x[q] -= st[1] * (l + r);
            }
        }
    }
}

// vertical, over whole rows so it vectorises
fn inverseLiftRows(comptime T: type, o: []T, rw: usize, rh: usize, p0: u1) void {
    if (rh == 1) {
        if (p0 == 1) for (o[0..rw]) |*v| {
            v.* = if (T == i32) v.* >> 1 else v.* / 2;
        };
        return;
    }
    const first_even: usize = if (p0 == 0) 0 else 1;
    const first_odd: usize = 1 - first_even;
    const lift_steps = .{
        .{ first_even, delta },
        .{ first_odd, gamma },
        .{ first_even, beta },
        .{ first_odd, alpha },
    };
    if (T == i32) {
        inline for (.{ false, true }) |odd| {
            var k = if (odd) first_odd else first_even;
            while (k < rh) : (k += 2) {
                const dst = o[k * rw ..][0..rw];
                const l = o[(if (k == 0) 1 else k - 1) * rw ..][0..rw];
                const r = o[(if (k + 1 >= rh) rh - 2 else k + 1) * rw ..][0..rw];
                for (dst, l, r) |*d, a, b| d.* = lift53(odd, d.*, a, b);
            }
        }
    } else {
        var k = first_even;
        while (k < rh) : (k += 2) for (o[k * rw ..][0..rw]) |*v| {
            v.* *= k97;
        };
        k = first_odd;
        while (k < rh) : (k += 2) for (o[k * rw ..][0..rw]) |*v| {
            v.* *= 1.0 / k97;
        };
        inline for (lift_steps) |st| {
            var q: usize = st[0];
            while (q < rh) : (q += 2) {
                const dst = o[q * rw ..][0..rw];
                const l = o[(if (q == 0) 1 else q - 1) * rw ..][0..rw];
                const r = o[(if (q + 1 >= rh) rh - 2 else q + 1) * rw ..][0..rw];
                for (dst, l, r) |*d, a, b| d.* -= st[1] * (a + b);
            }
        }
    }
}

fn idwtLevel( // LL (res r-1) + HL/LH/HH (res r) -> res r
    comptime T: type,
    a: Allocator,
    ll: []const T,
    llb: [4]i64,
    bands: [3][]const T,
    bb: [3][4]i64,
    out: *[]T,
    rs: Resolution,
) Allocator.Error!void {
    const rw: usize = @intCast(rs.x1 - rs.x0);
    const rh: usize = @intCast(rs.y1 - rs.y0);
    const o = try a.alloc(T, rw * rh);
    // x/y parity picks LL, HL, LH or HH
    const srcs = [4][]const T{ ll, bands[0], bands[1], bands[2] };
    const bds = [4][4]i64{ llb, bb[0], bb[1], bb[2] };
    for (0..rh) |v| {
        const y = rs.y0 + @as(i64, @intCast(v));
        const yo: usize = @intCast(y & 1);
        for (0..2) |xo| {
            const band = yo * 2 + xo; // 0 LL, 1 HL, 2 LH, 3 HH
            const bd = bds[band];
            const bw: usize = @intCast(bd[2] - bd[0]);
            const ustart: usize = xo ^ @as(usize, @intCast(rs.x0 & 1));
            if (ustart >= rw) continue;
            const x = rs.x0 + @as(i64, @intCast(ustart));
            const ix: usize = @intCast((x >> 1) - bd[0]);
            const iy: usize = @intCast((y >> 1) - bd[1]);
            const row = srcs[band][iy * bw + ix ..];
            const dst = o[v * rw ..][0..rw];
            var u = ustart;
            var k: usize = 0;
            while (u < rw) : ({
                u += 2;
                k += 1;
            }) dst[u] = row[k];
        }
    }
    const px: u1 = @intCast(rs.x0 & 1);
    const py: u1 = @intCast(rs.y0 & 1);
    for (0..rh) |v| inverseLift(T, o[v * rw ..][0..rw], px);
    inverseLiftRows(T, o, rw, rh, py);
    out.* = o;
}

// ── tile decoding ──

fn decodeComp(comptime T: type, a: Allocator, tc: *TileComp, t1d: *t1.T1) Error![]T {
    const nres = tc.res.len;
    const bufs = try a.alloc([3][]T, nres);
    for (tc.res, 0..) |*rs, r| {
        for (0..rs.nbands) |bi| {
            const bd = rs.bands[bi];
            const bw: usize = @intCast(@max(0, bd.x1 - bd.x0));
            const bh: usize = @intCast(@max(0, bd.y1 - bd.y0));
            bufs[r][bi] = try a.alloc(T, bw * bh);
            @memset(bufs[r][bi], 0);
            for (rs.precs) |*pr| {
                for (pr.bands[bi].cbs) |*cb| {
                    if (cb.passes == 0) continue;
                    const w = cb.x1 - cb.x0;
                    const h = cb.y1 - cb.y0;
                    try t1d.decode(a, w, h, bd.orient, bd.mb, cb.zbp, cb.data.items, cb.passes);
                    const ox: usize = @intCast(@as(i64, cb.x0) - bd.x0);
                    const oy: usize = @intCast(@as(i64, cb.y0) - bd.y0);
                    for (0..h) |yy| for (0..w) |xx| {
                        const v = t1d.val.items[yy * w + xx];
                        const at = (oy + yy) * bw + ox + xx;
                        bufs[r][bi][at] = if (T == i32)
                            @divTrunc(v, 2)
                        else
                            @as(f32, @floatFromInt(v)) * 0.5 * bd.step;
                    };
                }
            }
        }
    }
    var cur: []T = bufs[0][0];
    const b0 = tc.res[0].bands[0];
    var curb: [4]i64 = .{ b0.x0, b0.y0, b0.x1, b0.y1 };
    for (1..nres) |r| {
        const rs = tc.res[r];
        var bb: [3][4]i64 = undefined;
        for (0..3) |i| bb[i] = .{ rs.bands[i].x0, rs.bands[i].y0, rs.bands[i].x1, rs.bands[i].y1 };
        var out: []T = undefined;
        try idwtLevel(T, a, cur, curb, .{ bufs[r][0], bufs[r][1], bufs[r][2] }, bb, &out, rs);
        cur = out;
        curb = .{ rs.x0, rs.y0, rs.x1, rs.y1 };
    }
    return cur;
}

fn decodeTile(
    gpa: Allocator,
    siz: *const SizMarker,
    p: *const Params,
    tile: u32,
    data: []const u8,
    dst: []u8,
    bps: usize,
) Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ntx: u64 = (@as(u64, siz.x1) - siz.tx0 + siz.tw - 1) / siz.tw;
    const tp: u32 = @intCast(tile % ntx);
    const tq: u32 = @intCast(tile / ntx);
    const tx0: i64 = @max(@as(i64, siz.tx0) + @as(i64, tp) * siz.tw, siz.x0);
    const ty0: i64 = @max(@as(i64, siz.ty0) + @as(i64, tq) * siz.th, siz.y0);
    const tx1: i64 = @min(@as(i64, siz.tx0) + (@as(i64, tp) + 1) * siz.tw, siz.x1);
    const ty1: i64 = @min(@as(i64, siz.ty0) + (@as(i64, tq) + 1) * siz.th, siz.y1);

    const nc = siz.ncomp;
    const comps = try a.alloc(TileComp, nc);
    for (comps, 0..) |*tc, c| tc.* = try buildComp(a, siz, p, c, tx0, ty0, tx1, ty1);

    if (p.prog > 4) return Error.Unsupported;
    const layers = @min(p.layers, data.len); // >= 1 byte per packet: l >= len is unreachable
    var total_precs: usize = 0;
    for (comps) |tc| for (tc.res) |rs| {
        total_precs += rs.precs.len;
    };
    const n_pkts = std.math.mul(usize, total_precs, layers) catch return Error.BadCodestream;
    if (n_pkts > (1 << 20)) return Error.BadCodestream;
    var pkts = try std.ArrayList(Packet).initCapacity(a, n_pkts);
    for (comps, 0..) |*tc, c| {
        for (tc.res, 0..) |rs, r| {
            for (0..rs.ph) |py| for (0..rs.pw) |px| {
                const pi = py * rs.pw + px;
                for (0..layers) |l| {
                    pkts.appendAssumeCapacity(.{
                        .key = packetKey(p.prog, tc, c, r, px, py, pi, l, tx0, ty0),
                        .c = c,
                        .r = r,
                        .pi = pi,
                        .l = @intCast(l),
                    });
                }
            };
        }
    }
    std.mem.sort(Packet, pkts.items, {}, lessPacket);
    var pos: usize = 0;
    for (pkts.items) |pk| {
        if (pos >= data.len) break;
        const rs = &comps[pk.c].res[pk.r];
        try readPacket(a, data, &pos, &rs.precs[pk.pi], rs.nbands, pk.l, p.sop, p.eph);
    }

    var t1d: t1.T1 = .{}; // grows through the tile arena `a`, which owns and frees it
    var ints: [4][]i32 = undefined;
    var floats: [4][]f32 = undefined;
    for (comps, 0..) |*tc, c| {
        if (tc.cod.reversible) {
            ints[c] = try decodeComp(i32, a, tc, &t1d);
        } else floats[c] = try decodeComp(f32, a, tc, &t1d);
    }

    if (p.mct == 1 and nc >= 3) {
        const rev = comps[0].cod.reversible;
        const n = if (rev) ints[0].len else floats[0].len;
        for (1..3) |c| {
            const len = if (rev) ints[c].len else floats[c].len;
            if (comps[c].cod.reversible != rev or len != n) return Error.Unsupported;
        }
        if (rev) {
            for (0..n) |i| {
                const y0: i64 = ints[0][i];
                const y1: i64 = ints[1][i];
                const y2: i64 = ints[2][i];
                const g = y0 - ((y2 + y1) >> 2);
                ints[0][i] = @intCast(std.math.clamp(y2 + g, std.math.minInt(i32), std.math.maxInt(i32)));
                ints[1][i] = @intCast(std.math.clamp(g, std.math.minInt(i32), std.math.maxInt(i32)));
                ints[2][i] = @intCast(std.math.clamp(y1 + g, std.math.minInt(i32), std.math.maxInt(i32)));
            }
        } else {
            for (0..n) |i| {
                const y0 = floats[0][i];
                const y1 = floats[1][i];
                const y2 = floats[2][i];
                floats[0][i] = y0 + 1.402 * y2;
                floats[1][i] = y0 - 0.34413 * y1 - 0.71414 * y2;
                floats[2][i] = y0 + 1.772 * y1;
            }
        }
    }

    const iw: usize = siz.x1 - siz.x0;
    for (0..nc) |c| {
        const ci = siz.comps[c];
        const w: usize = @intCast(tx1 - tx0);
        const h: usize = @intCast(ty1 - ty0);
        const half: i64 = @as(i64, 1) << @intCast(ci.depth - 1);
        const shift: i64 = if (ci.signed) 0 else half;
        const lo: i64 = if (ci.signed) -half else 0;
        const hi: i64 = if (ci.signed) half - 1 else 2 * half - 1;
        const ox: usize = @intCast(tx0 - siz.x0);
        const oy: usize = @intCast(ty0 - siz.y0);
        for (0..h) |y| for (0..w) |x| {
            const v: i64 = if (comps[c].cod.reversible)
                ints[c][y * w + x]
            else
                core.satInt(i64, @round(floats[c][y * w + x]));
            const sample: i32 = @intCast(std.math.clamp(v + shift, lo, hi));
            const u: u32 = @bitCast(sample);
            const o = (((oy + y) * iw + ox + x) * nc + c) * bps;
            dst[o] = @truncate(u);
            if (bps == 2) dst[o + 1] = @truncate(u >> 8);
        };
    }
}

// ── codestream ──

pub const Size = struct { width: u32, height: u32, ncomp: u32 };

pub const Options = struct {
    // anything else is rejected right after SIZ, so damaged bytes cannot make a huge image
    expect: ?Size = null,
};

pub fn decode( // `out`: little-endian, `nc` interleaved
    gpa: Allocator,
    src: []const u8,
    rows: u32,
    cols: u32,
    bps: usize,
    nc: usize,
    out: []u8,
) Error!void {
    if (bps != 1 and bps != 2) return Error.Unsupported;
    if (nc == 0 or nc > 4) return Error.Unsupported;
    const need = core.mulAll(usize, .{ rows, cols, bps, nc }) orelse return Error.BadCodestream;
    if (out.len < need) return Error.BadCodestream;
    const expect: Size = .{ .width = cols, .height = rows, .ncomp = @intCast(nc) };
    _ = try decodeImpl(gpa, src, .{ .expect = expect }, out[0..need], bps);
}

// raw (FF4F) or JP2, for unknown dimensions
pub fn decodeAlloc(gpa: Allocator, bytes: []const u8, opt: Options) Error!Decoded {
    return decodeImpl(gpa, bytes, opt, null, null);
}

fn decodeImpl(gpa: Allocator, bytes: []const u8, opt: Options, out: ?[]u8, bps_opt: ?usize) Error!Decoded {
    var cs = bytes;
    // JP2: find the 'jp2c' box
    if (cs.len >= 12 and std.mem.readInt(u32, cs[4..8], .big) == 0x6A502020) {
        var q: usize = 0;
        cs = &.{};
        while (bytes.len - q >= 8) {
            var len: u64 = std.mem.readInt(u32, bytes[q..][0..4], .big);
            const typ = std.mem.readInt(u32, bytes[q + 4 ..][0..4], .big);
            var hdr: usize = 8;
            if (len == 1) {
                if (bytes.len - q < 16) return Error.BadCodestream;
                len = std.mem.readInt(u64, bytes[q + 8 ..][0..8], .big);
                hdr = 16;
            }
            if (len == 0) {
                len = bytes.len - q;
            } else if (len < hdr) {
                return Error.BadCodestream;
            }
            const box_len: usize = @intCast(@min(len, @as(u64, bytes.len - q)));
            if (typ == 0x6A703263) { // 'jp2c'
                cs = bytes[q + hdr .. q + box_len];
                break;
            }
            q += box_len;
        }
    }
    var r: Reader = .{ .d = cs };
    if (cs.len < 4 or (try r.readU16()) != 0xFF4F) return Error.BadCodestream;
    var siz: SizMarker = .{};
    var params: Params = .{};
    var have_siz = false;
    var have_cod = false;
    var have_qcd = false;

    while (true) {
        if (cs.len - r.p < 2) return Error.BadCodestream;
        const m = try r.readU16();
        if (m == 0xFF90) { // SOT: end of main header
            r.p -= 2;
            break;
        }
        if (m == 0xFFD9) break;
        if (m >> 8 != 0xFF) return Error.BadCodestream;
        const len = try r.readU16();
        if (len < 2 or len - 2 > cs.len - r.p) return Error.BadCodestream;
        const end = r.p + (len - 2);
        switch (m & 0xFF) {
            0x51 => { // SIZ
                const rsiz = try r.readU16();
                if (rsiz & 0x4000 != 0) return Error.Unsupported; // HTJ2K (T.814)
                siz.x1 = try r.readU32();
                siz.y1 = try r.readU32();
                siz.x0 = try r.readU32();
                siz.y0 = try r.readU32();
                siz.tw = try r.readU32();
                siz.th = try r.readU32();
                siz.tx0 = try r.readU32();
                siz.ty0 = try r.readU32();
                siz.ncomp = try r.readU16();
                if (siz.ncomp == 0 or siz.ncomp > 4) return Error.Unsupported;
                for (0..siz.ncomp) |c| {
                    const ss = try r.readU8();
                    siz.comps[c] = .{
                        .signed = ss & 0x80 != 0,
                        .depth = (ss & 0x7F) + 1,
                        .dx = try r.readU8(),
                        .dy = try r.readU8(),
                    };
                    if (siz.comps[c].dx != 1 or siz.comps[c].dy != 1) return Error.Unsupported;
                    if (siz.comps[c].depth > 16) return Error.Unsupported;
                }
                if (siz.x1 <= siz.x0 or siz.y1 <= siz.y0 or siz.tw == 0 or siz.th == 0) {
                    return Error.BadCodestream;
                }
                if (opt.expect) |e| {
                    const same = siz.x1 - siz.x0 == e.width and siz.y1 - siz.y0 == e.height and
                        siz.ncomp == e.ncomp;
                    if (!same) return Error.BadCodestream;
                }
                have_siz = true;
            },
            0x52, 0x53, 0x5C, 0x5D => {
                if (!have_siz) return Error.BadCodestream;
                try applyMarker(@intCast(m & 0xFF), &r, len, &siz, &params, false);
                if (m & 0xFF == 0x52) have_cod = true;
                if (m & 0xFF == 0x5C) have_qcd = true;
            },
            0x50, 0x5F, 0x60, 0x5E => return Error.Unsupported, // CAP (HTJ2K), POC, PPM, RGN
            else => {},
        }
        r.p = end;
    }
    if (!have_siz or !have_cod or !have_qcd) return Error.BadCodestream;

    if (siz.tx0 > siz.x0 or siz.ty0 > siz.y0) return Error.BadCodestream; // T.800 B.3
    if (@as(u64, siz.tx0) + siz.tw <= siz.x0 or @as(u64, siz.ty0) + siz.th <= siz.y0) {
        return Error.BadCodestream;
    }
    const ntx: u64 = (@as(u64, siz.x1) - siz.tx0 + siz.tw - 1) / siz.tw;
    const nty: u64 = (@as(u64, siz.y1) - siz.ty0 + siz.th - 1) / siz.th;
    if (ntx * nty > 65535) return Error.BadCodestream; // standard's limit, bounds the tables below
    const ntiles: usize = @intCast(ntx * nty);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tparams = try a.alloc(Params, ntiles);
    @memset(tparams, params);
    const tdata = try a.alloc(std.ArrayList(u8), ntiles);
    for (tdata) |*t| t.* = .empty;
    const seen = try a.alloc(bool, ntiles);
    @memset(seen, false);
    var any_tile = false;
    while (cs.len - r.p >= 2) {
        const m = try r.readU16();
        if (m == 0xFFD9) break;
        if (m != 0xFF90 or cs.len - (r.p - 2) < 12) return Error.BadCodestream;
        const sot_start = r.p - 2;
        _ = try r.readU16(); // Lsot
        const tile = try r.readU16();
        var psot: usize = try r.readU32();
        _ = try r.readU8(); // TPsot
        _ = try r.readU8(); // TNsot
        if (tile >= ntiles) return Error.BadCodestream;
        if (psot == 0) {
            psot = cs.len - sot_start;
        } else if (psot < 12) {
            return Error.BadCodestream;
        }
        const part_end = sot_start + @min(psot, cs.len - sot_start);
        while (true) {
            const tm = try r.readU16();
            if (tm == 0xFF93) break; // SOD
            if (tm >> 8 != 0xFF) return Error.BadCodestream;
            const len = try r.readU16();
            if (len < 2 or len - 2 > part_end - r.p) return Error.BadCodestream;
            const end = r.p + (len - 2);
            switch (tm & 0xFF) {
                0x52, 0x53, 0x5C, 0x5D => {
                    try applyMarker(@intCast(tm & 0xFF), &r, len, &siz, &tparams[tile], true);
                },
                0x50, 0x5F, 0x61, 0x5E => return Error.Unsupported, // CAP, POC, PPT, RGN
                else => {},
            }
            r.p = end;
        }
        seen[tile] = true;
        any_tile = true;
        if (r.p > part_end) return Error.BadCodestream;
        try tdata[tile].appendSlice(a, cs[r.p..part_end]);
        r.p = part_end;
    }
    if (!any_tile) return Error.BadCodestream;

    const w: usize = siz.x1 - siz.x0;
    const h: usize = siz.y1 - siz.y0;
    const bps: usize = bps_opt orelse if (siz.comps[0].depth > 8) 2 else 1;
    const dst: []u8 = out orelse blk: {
        const n_bytes = core.mulAll(usize, .{ w, h, siz.ncomp, bps }) orelse
            return Error.OutOfMemory;
        break :blk try gpa.alloc(u8, n_bytes);
    };
    errdefer if (out == null) gpa.free(dst);
    @memset(dst, 0);
    for (0..ntiles) |t| {
        if (!seen[t]) continue;
        try decodeTile(gpa, &siz, &tparams[t], @intCast(t), tdata[t].items, dst, bps);
    }
    return .{
        .width = @intCast(w),
        .height = @intCast(h),
        .ncomp = siz.ncomp,
        .depth = siz.comps[0].depth,
        .signed = siz.comps[0].signed,
        .bps = bps,
        .data = dst,
    };
}

test "reversible 64x64 gradient (OpenJPEG-encoded, 2 resolutions) decodes exactly" {
    const gpa = std.testing.allocator;
    const cs = @embedFile("testdata/gradient64_5-3.j2k");
    const im = try decodeAlloc(gpa, cs, .{});
    defer im.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 64), im.width);
    try std.testing.expectEqual(@as(u32, 64), im.height);
    for (0..64) |y| for (0..64) |x| {
        try std.testing.expectEqual(@as(u8, @intCast((x + y) % 256)), im.data[y * 64 + x]);
    };
}

test "garbage is rejected, not crashed on" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(Error.BadCodestream, decodeAlloc(gpa, "not a codestream", .{}));
    const cs = @embedFile("testdata/gradient64_5-3.j2k");
    var buf: [cs.len]u8 = cs.*;
    for (0..buf.len / 3) |i| buf[buf.len / 2 + i] ^= 0x5A; // corrupt the packet data
    if (decodeAlloc(gpa, &buf, .{})) |im| im.deinit(gpa) else |_| {}
}

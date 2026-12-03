// Raw deflate (RFC 1951) in pure Zig, wasm-clean. Decodes from any bit offset with a known window
// (`dst[0..out_start]`), plus the marker mode and block finder that parallel_gunzip.zig drives. Table layout
// and fast loop follow libdeflate. Accepts the same streams as libdeflate: incomplete codes only
// when empty or a single 1-bit codeword; litlen 286/287 and distance 30/31 fail only when decoded.
const std = @import("std");

pub const Error = error{ BadData, NoSpace, Truncated };

pub const Result = struct {
    out_end: usize, // index into `dst`
    in_bit: usize, // just after the final block
};

const litlen_bits = 11;
const dist_bits = 8;
const pre_bits = 7;
const litlen_size = 2342; // zlib's `enough` bounds (as libdeflate)
const dist_size = 402;

// entry (u32): [0:8) bits to drop (codeword + extra; subtable pointer: main table bits),
// [8:12) codeword length (pointer: subtable index bits), [12:16) flags, [16:32) value
const literal: u32 = 1 << 12;
const exceptional: u32 = 1 << 13; // subtable pointer, end of block or invalid
const subtable: u32 = 1 << 14;
const end_of_block: u32 = 1 << 15;

const len_base = [29]u16{
    3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
    31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};
const len_extra = [29]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const dist_base = [30]u16{
    1,   2,   3,   4,   5,   7,    9,    13,   17,   25,   33,   49,   65,    97,    129,
    193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};
const dist_extra = [30]u8{
    0, 0, 0, 0, 1, 1, 2, 2,  3,  3,  4,  4,  5,  5,  6,
    6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};
const pre_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

fn litlenEntry(sym: u32, len: u32) u32 {
    if (sym < 256) return literal | sym << 16 | len << 8 | len;
    if (sym == 256) return exceptional | end_of_block | len << 8 | len;
    if (sym <= 285) {
        const k = sym - 257;
        return @as(u32, len_base[k]) << 16 | len << 8 | (len + len_extra[k]);
    }
    return exceptional | len << 8 | len; // 286, 287: invalid
}

fn distEntry(sym: u32, len: u32) u32 {
    if (sym < 30) return @as(u32, dist_base[sym]) << 16 | len << 8 | (len + dist_extra[sym]);
    return exceptional | len << 8 | len; // 30, 31: invalid
}

fn preEntry(sym: u32, len: u32) u32 {
    return sym << 16 | len;
}

pub const Decoder = struct { // ~11.5 KiB, keep one per thread
    litlen: [litlen_size]u32 = undefined,
    dist: [dist_size]u32 = undefined,
    pre: [1 << pre_bits]u32 = undefined,
    lens: [288 + 32]u8 = undefined,
    fixed_loaded: bool = false,
    nospace_op: usize = 0, // after NoSpace: output written up to here

    pub fn inflate(d: *Decoder, src: []const u8, start_bit: usize, dst: []u8, out_start: usize) Error!Result {
        var b: Bits = .init(src, start_bit);
        var op = out_start;
        _ = try d.blocks(u8, &b, dst, &op, std.math.maxInt(usize));
        const bit = b.pos();
        if (bit > src.len * 8) return error.Truncated;
        return .{ .out_end = op, .in_bit = bit };
    }

    // true if the final block was decoded
    pub fn blocks(d: *Decoder, comptime T: type, b: *Bits, dst: []T, op: *usize, stop_bit: usize) Error!bool {
        while (b.pos() < stop_bit) {
            if (try d.block(T, b, dst, op)) return true;
        }
        if (b.pos() > b.src.len * 8) return error.Truncated;
        return false;
    }

    // true if final. T = u16 is marker mode: values >= 256 stand for unknown window bytes. On error
    // the reader and `op` are undefined: restore a copy to retry (e.g. after NoSpace)
    pub fn block(d: *Decoder, comptime T: type, b: *Bits, dst: []T, op: *usize) Error!bool {
        if (b.pastEnd()) return error.Truncated;
        d.nospace_op = op.*; // (a stored block that does not fit writes nothing)
        b.refill();
        const head: u32 = @truncate(b.buf & 7);
        b.drop(3);
        switch (head >> 1) {
            0 => op.* = try stored(T, b, dst, op.*),
            1 => {
                if (!d.fixed_loaded) try d.loadFixed();
                op.* = try d.huffman(T, b, dst, op.*);
            },
            2 => {
                try d.readDynamic(b);
                op.* = try d.huffman(T, b, dst, op.*);
            },
            else => return error.BadData,
        }
        if (b.pos() > b.src.len * 8) return error.Truncated;
        return head & 1 != 0;
    }

    fn loadFixed(d: *Decoder) Error!void {
        @memset(d.lens[0..144], 8);
        @memset(d.lens[144..256], 9);
        @memset(d.lens[256..280], 7);
        @memset(d.lens[280..288], 8);
        @memset(d.lens[288..320], 5);
        try buildTable(&d.litlen, d.lens[0..288], litlen_bits, litlenEntry);
        try buildTable(&d.dist, d.lens[288..320], dist_bits, distEntry);
        d.fixed_loaded = true;
    }

    pub fn readDynamic(d: *Decoder, b: *Bits) Error!void {
        d.fixed_loaded = false;
        b.refill();
        const hlit = b.take(5) + 257;
        const hdist = b.take(5) + 1;
        const hclen = b.take(4) + 4;
        var pre_lens: [19]u8 = @splat(0);
        for (pre_order[0..hclen]) |sym| {
            b.need(3);
            pre_lens[sym] = @intCast(b.take(3));
        }
        try buildTable(&d.pre, &pre_lens, pre_bits, preEntry);
        const total = hlit + hdist;
        const lens = d.lens[0..total];
        var i: usize = 0;
        while (i < total) {
            if (b.pastEnd()) return error.Truncated;
            b.need(7 + 7);
            const e = d.pre[@intCast(b.buf & ((1 << pre_bits) - 1))];
            b.drop(e & 0xff);
            const sym = e >> 16;
            if (sym < 16) {
                lens[i] = @intCast(sym);
                i += 1;
                continue;
            }
            var rep: usize = undefined;
            var val: u8 = 0;
            switch (sym) {
                16 => {
                    if (i == 0) return error.BadData;
                    val = lens[i - 1];
                    rep = 3 + b.take(2);
                },
                17 => rep = 3 + b.take(3),
                else => rep = 11 + b.take(7),
            }
            if (rep > total - i) return error.BadData;
            @memset(lens[i..][0..rep], val);
            i += rep;
        }
        if (b.pos() > b.src.len * 8) return error.Truncated;
        if (lens[256] == 0) return error.BadData; // else the block never ends
        try buildTable(&d.litlen, lens[0..hlit], litlen_bits, litlenEntry);
        try buildTable(&d.dist, lens[hlit..total], dist_bits, distEntry);
    }

    fn huffman(d: *Decoder, comptime T: type, br: *Bits, dst: []T, op_start: usize) Error!usize {
        var b = br.*;
        defer br.* = b;
        var op = op_start;
        const src = b.src;
        const lt = &d.litlen;
        const dt = &d.dist;
        const lmask = (1 << litlen_bits) - 1;
        const dmask = (1 << dist_bits) - 1;

        const in_margin = 32; // two refills; two literals + match + overrun
        const out_margin = 2 + 258 + 16;
        const in_fast_end = if (src.len > in_margin) src.len - in_margin else 0;
        const out_fast_end = if (dst.len > out_margin) dst.len - out_margin else 0;
        while (b.ip < in_fast_end and op < out_fast_end) {
            b.refillFast();
            var e = lt[@intCast(b.buf & lmask)];
            if (e & literal != 0) { // main-table literals take <= 11 bits
                b.drop(e & 0xff);
                dst[op] = @truncate(e >> 16);
                op += 1;
                e = lt[@intCast(b.buf & lmask)];
                if (e & literal != 0) {
                    b.drop(e & 0xff);
                    dst[op] = @truncate(e >> 16);
                    op += 1;
                    e = lt[@intCast(b.buf & lmask)];
                    if (e & literal != 0) {
                        b.drop(e & 0xff);
                        dst[op] = @truncate(e >> 16);
                        op += 1;
                        continue;
                    }
                }
            }
            if (b.left < 48) b.refillFast(); // length + distance need <= 48, refill keeps bits
            if (e & exceptional != 0) {
                if (e & subtable != 0) {
                    b.drop(litlen_bits);
                    e = lt[(e >> 16) + @as(u32, @truncate(b.buf & mask(e >> 8 & 0xf)))];
                    if (e & literal != 0) {
                        b.drop(e & 0xff);
                        dst[op] = @truncate(e >> 16);
                        op += 1;
                        continue;
                    }
                }
                if (e & exceptional != 0) {
                    if (e & end_of_block == 0) return error.BadData;
                    b.drop(e & 0xff);
                    return op;
                }
            }
            const len = b.lengthOrDist(e);
            var de = dt[@intCast(b.buf & dmask)];
            if (de & subtable != 0) {
                b.drop(dist_bits);
                de = dt[(de >> 16) + @as(u32, @truncate(b.buf & mask(de >> 8 & 0xf)))];
            }
            if (de & exceptional != 0) return error.BadData;
            const dist = b.lengthOrDist(de);
            if (dist > op) return error.BadData;
            copyFast(T, dst, op, dist, len);
            op += len;
        }

        while (true) {
            if (b.pastEnd()) return error.Truncated;
            b.refill(); // >= 49 bits
            var e = lt[@intCast(b.buf & lmask)];
            if (e & subtable != 0) {
                b.drop(litlen_bits);
                e = lt[(e >> 16) + @as(u32, @truncate(b.buf & mask(e >> 8 & 0xf)))];
            }
            if (e & literal != 0) {
                if (op >= dst.len) {
                    d.nospace_op = op;
                    return error.NoSpace;
                }
                b.drop(e & 0xff);
                dst[op] = @truncate(e >> 16);
                op += 1;
                continue;
            }
            if (e & exceptional != 0) {
                if (e & end_of_block == 0) return error.BadData;
                b.drop(e & 0xff);
                return op;
            }
            const len = b.lengthOrDist(e); // <= 20 bits, >= 29 left
            var de = dt[@intCast(b.buf & dmask)];
            if (de & subtable != 0) {
                b.drop(dist_bits);
                de = dt[(de >> 16) + @as(u32, @truncate(b.buf & mask(de >> 8 & 0xf)))];
            }
            if (de & exceptional != 0) return error.BadData;
            const dist = b.lengthOrDist(de);
            if (dist > op) return error.BadData;
            if (len > dst.len - op) {
                d.nospace_op = op;
                return error.NoSpace;
            }
            for (0..len) |k| dst[op + k] = dst[op - dist + k];
            op += len;
        }
    }
};

fn stored(comptime T: type, b: *Bits, dst: []T, op: usize) Error!usize {
    b.drop(b.left & 7);
    var pos = b.ip - b.left / 8; // first unconsumed byte
    const src = b.src;
    if (pos > src.len or src.len - pos < 4) return error.Truncated;
    const len = std.mem.readInt(u16, src[pos..][0..2], .little);
    const nlen = std.mem.readInt(u16, src[pos + 2 ..][0..2], .little);
    if (len != ~nlen) return error.BadData;
    pos += 4;
    if (src.len - pos < len) return error.Truncated;
    if (dst.len - op < len) return error.NoSpace;
    if (T == u8) {
        @memcpy(dst[op..][0..len], src[pos..][0..len]);
    } else for (dst[op..][0..len], src[pos..][0..len]) |*o, v| {
        o.* = v;
    }
    b.* = .{ .src = src, .ip = pos + len };
    return op + len;
}

inline fn mask(n: u32) u64 {
    return (@as(u64, 1) << @intCast(n)) - 1;
}

inline fn load64(p: []const u8, i: usize) u64 {
    return std.mem.readInt(u64, p[i..][0..8], .little);
}

inline fn store64(p: []u8, i: usize, v: u64) void {
    std.mem.writeInt(u64, p[i..][0..8], v, .little);
}

const short_stride = blk: { // smallest multiple of dist that is >= 8
    var t: [8]u8 = undefined;
    for (1..8) |dd| t[dd] = @intCast(dd * ((8 + dd - 1) / dd));
    t[0] = 0;
    break :blk t;
};

// writes up to 40 past op or 7 past op + len
inline fn copyFast(comptime T: type, dst: []T, op: usize, dist: usize, len: usize) void {
    if (T == u16) return copyFast16(dst, op, dist, len);
    const end = op + len;
    var o = op;
    if (dist >= 8) {
        var s = op - dist; // most matches are short: no branch for five words
        inline for (0..5) |_| {
            store64(dst, o, load64(dst, s));
            o += 8;
            s += 8;
        }
        while (o < end) {
            store64(dst, o, load64(dst, s));
            o += 8;
            s += 8;
        }
    } else if (dist == 1) {
        const v = @as(u64, dst[op - 1]) * 0x0101010101010101;
        store64(dst, o, v);
        o += 8;
        while (o < end) {
            store64(dst, o, v);
            o += 8;
        }
    } else {
        inline for (0..8) |k| dst[op + k] = dst[op - dist + k];
        o += 8;
        var s = o - short_stride[dist];
        while (o < end) {
            store64(dst, o, load64(dst, s));
            o += 8;
            s += 8;
        }
    }
}

// same slack, in elements
inline fn copyFast16(dst: []u16, op: usize, dist: usize, len: usize) void {
    const bytes = std.mem.sliceAsBytes(dst);
    var o = op * 2;
    const end = (op + len) * 2;
    if (dist == 1) {
        const v = @as(u64, dst[op - 1]) * 0x0001000100010001;
        while (o < end) : (o += 8) store64(bytes, o, v);
        return;
    }
    var s = (op - dist) * 2;
    if (dist < 4) {
        inline for (0..4) |k| dst[op + k] = dst[op - dist + k]; // dist 2, 3: repeating 16-bit voxel
        o += 8;
        s = o - @as(usize, if (dist == 2) 8 else 12);
    } else inline for (0..5) |_| {
        store64(bytes, o, load64(bytes, s));
        o += 8;
        s += 8;
    }
    while (o < end) {
        store64(bytes, o, load64(bytes, s));
        o += 8;
        s += 8;
    }
}

pub const Bits = struct { // reads zeros past the end, caught later
    src: []const u8,
    ip: usize, // next byte to load (may run past src.len)
    // bits above `left` match the next bytes at `ip` or are zero, so OR-ing a refill is lossless
    buf: u64 = 0,
    left: u32 = 0, // < 64

    pub fn init(src: []const u8, bit: usize) Bits {
        var b: Bits = .{ .src = src, .ip = bit / 8 };
        b.refill();
        b.drop(@intCast(bit % 8));
        return b;
    }

    pub fn pos(b: *const Bits) usize {
        return b.ip * 8 - b.left;
    }

    inline fn refillFast(b: *Bits) void { // >= 56 bits, needs 8 readable bytes
        b.buf |= load64(b.src, b.ip) << @intCast(b.left);
        b.ip += (63 - b.left) >> 3;
        b.left |= 56;
    }

    inline fn refill(b: *Bits) void { // >= 49 bits
        if (b.ip + 8 <= b.src.len) return b.refillFast();
        while (b.left <= 48) {
            if (b.ip < b.src.len) b.buf |= @as(u64, b.src[b.ip]) << @intCast(b.left);
            b.ip += 1;
            b.left += 8;
        }
    }

    inline fn need(b: *Bits, n: u32) void {
        if (b.left < n) b.refill();
    }

    inline fn drop(b: *Bits, n: u32) void {
        b.buf >>= @intCast(n);
        b.left -= n;
    }

    inline fn take(b: *Bits, n: u32) u32 {
        const v: u32 = @truncate(b.buf & mask(n));
        b.drop(n);
        return v;
    }

    inline fn lengthOrDist(b: *Bits, e: u32) u32 {
        const saved = b.buf;
        const n = e & 0xff;
        b.drop(n);
        return (e >> 16) + @as(u32, @truncate((saved & mask(n)) >> @intCast(e >> 8 & 0xf)));
    }

    inline fn pastEnd(b: *const Bits) bool { // used bits that do not exist
        return b.ip > b.src.len + 8;
    }
};

// codewords longer than `table_bits` go into subtables (zlib's sizing) after the main entries
fn buildTable(table: []u32, lens: []const u8, comptime table_bits: u5, comptime entry: fn (u32, u32) u32) Error!void {
    var count: [16]u16 = @splat(0);
    for (lens) |l| count[l] += 1;
    count[0] = 0;
    var left: i32 = 1;
    var max_len: u32 = 0;
    for (1..16) |l| {
        left = (left << 1) - count[l];
        if (left < 0) return error.BadData; // over-subscribed
        if (count[l] != 0) max_len = @intCast(l);
    }
    const main_size = 1 << table_bits;
    if (left > 0) {
        var sym: u32 = 0; // incomplete: either bit value decodes
        if (max_len != 0) {
            if (max_len != 1 or count[1] != 1) return error.BadData;
            sym = @intCast(std.mem.indexOfScalar(u8, lens, 1).?);
        }
        @memset(table[0..main_size], entry(sym, 1));
        return;
    }
    var offs: [17]u16 = undefined;
    offs[1] = 0;
    for (1..16) |l| offs[l + 1] = offs[l] + count[l];
    var sorted: [320]u16 = undefined;
    for (lens, 0..) |l, s| if (l != 0) {
        sorted[offs[l]] = @intCast(s);
        offs[l] += 1;
    };
    var remaining = count;
    var code: u32 = 0; // canonical codeword, MSB first
    var i: usize = 0;
    var next_sub: usize = main_size;
    var cur_prefix: u32 = std.math.maxInt(u32);
    var sub_start: usize = 0;
    var sub_bits: u32 = 0;
    var len: u32 = 1;
    while (len <= max_len) : (len += 1) {
        for (0..count[len]) |_| {
            const sym: u32 = sorted[i];
            i += 1;
            const rev: u32 = @as(u32, @bitReverse(@as(u16, @intCast(code)))) >> @intCast(16 - len);
            if (len <= table_bits) {
                const e = entry(sym, len);
                var idx: usize = rev;
                while (idx < main_size) : (idx += @as(usize, 1) << @intCast(len)) table[idx] = e;
            } else {
                const prefix = rev & (main_size - 1);
                if (prefix != cur_prefix) {
                    cur_prefix = prefix;
                    sub_bits = len - table_bits;
                    var room: i32 = @as(i32, 1) << @intCast(sub_bits);
                    while (sub_bits + table_bits < max_len) {
                        room -= remaining[sub_bits + table_bits];
                        if (room <= 0) break;
                        sub_bits += 1;
                        room <<= 1;
                    }
                    sub_start = next_sub;
                    next_sub += @as(usize, 1) << @intCast(sub_bits);
                    if (next_sub > table.len) return error.BadData;
                    const sub_link = @as(u32, @intCast(sub_start)) << 16 | sub_bits << 8 | table_bits;
                    table[prefix] = exceptional | subtable | sub_link;
                }
                const sub_len = len - table_bits;
                const e = entry(sym, sub_len);
                var idx: usize = rev >> table_bits;
                const sub_size = @as(usize, 1) << @intCast(sub_bits);
                while (idx < sub_size) : (idx += @as(usize, 1) << @intCast(sub_len)) table[sub_start + idx] = e;
            }
            remaining[len] -= 1;
            code += 1;
        }
        code <<= 1;
    }
}

// ── gzip (RFC 1952) ──

pub fn gzipHeaderLen(src: []const u8) Error!usize {
    if (src.len < 18 or src[0] != 0x1f or src[1] != 0x8b or src[2] != 8) return error.BadData;
    const flags = src[3];
    if (flags & 0xe0 != 0) return error.BadData;
    var p: usize = 10;
    if (flags & 4 != 0) {
        if (src.len - p < 2) return error.Truncated;
        p += 2 + @as(usize, std.mem.readInt(u16, src[p..][0..2], .little));
    }
    inline for (.{ 8, 16 }) |f| if (flags & f != 0) {
        const z = std.mem.indexOfScalarPos(u8, src, @min(p, src.len), 0) orelse
            return error.Truncated;
        p = z + 1;
    };
    if (flags & 2 != 0) p += 2;
    if (p > src.len) return error.Truncated;
    return p;
}

pub fn gzipExtraSubfield(src: []const u8, id: *const [2]u8) ?[]const u8 { // null if absent or invalid
    if (src.len < 12 or src[0] != 0x1f or src[1] != 0x8b or src[2] != 8 or src[3] & 4 == 0) {
        return null;
    }
    const xlen = std.mem.readInt(u16, src[10..12], .little);
    const end = 12 + @as(usize, xlen);
    if (end > src.len) return null;
    var p: usize = 12;
    while (p + 4 <= end) {
        const slen: usize = std.mem.readInt(u16, src[p + 2 ..][0..2], .little);
        if (slen > end - (p + 4)) return null;
        if (src[p] == id[0] and src[p + 1] == id[1]) return src[p + 4 ..][0..slen];
        p += 4 + slen;
    }
    return null;
}

// Decodes concatenated members, ignoring trailing non-member bytes as gzip(1) does. `limit`: only
// that many bytes, without checking CRC32 / ISIZE of the unfinished member.
pub fn gunzipAlloc(gpa: std.mem.Allocator, src: []const u8, limit: usize, size_hint: usize) AllocError![]u8 {
    var d: Decoder = .{};
    var buf = try gpa.alloc(u8, @max(@min(size_hint, limit), 4096));
    errdefer gpa.free(buf);
    var len: usize = 0;
    var off: usize = 0;
    while (true) {
        const member = src[off..];
        const hdr = try gzipHeaderLen(member);
        const r = try inflateInto(gpa, &d, member, hdr * 8, &buf, len, limit);
        if (!r.final) {
            len = r.out_end; // the wanted prefix is complete
            break;
        }
        const end = (r.in_bit + 7) / 8;
        if (member.len - end < 8) return error.Truncated;
        const crc = std.mem.readInt(u32, member[end..][0..4], .little);
        const size = std.mem.readInt(u32, member[end + 4 ..][0..4], .little);
        const out = buf[len..r.out_end];
        if (std.hash.Crc32.hash(out) != crc or
            @as(u32, @truncate(out.len)) != size) return error.BadData;
        len = r.out_end;
        off += end + 8;
        if (len >= limit or src.len - off < 2 or src[off] != 0x1f or src[off + 1] != 0x8b) break;
    }
    return gpa.realloc(buf, @min(len, limit));
}

// ── into a growing buffer ──

pub const AllocError = Error || std.mem.Allocator.Error;

pub const Inflated = struct { out_end: usize, in_bit: usize, final: bool };

// `buf` grows as needed; matches cannot reach before `at`. If `final` is false, `limit` was reached
// and `in_bit` is meaningless
pub fn inflateInto(
    gpa: std.mem.Allocator,
    d: *Decoder,
    src: []const u8,
    start_bit: usize,
    buf: *[]u8,
    at: usize,
    limit: usize,
) AllocError!Inflated {
    const cap = limit +| 65536; // overflow then starts at or after `limit`
    var b: Bits = .init(src, start_bit);
    var op: usize = 0; // relative to `at`
    while (true) {
        const saved = b;
        const saved_op = op;
        const final = d.block(u8, &b, buf.*[at..@min(buf.len, cap)], &op) catch |e| switch (e) {
            error.NoSpace => {
                if (b.pos() > src.len * 8) return error.Truncated;
                if (at + d.nospace_op >= limit or buf.len >= cap) {
                    return .{ .out_end = at + d.nospace_op, .in_bit = 0, .final = false };
                }
                // deflate expands at most ~1032x
                const max_member: u64 = @as(u64, src.len) * 1032 + (1 << 20);
                if (@as(u64, buf.len - at) > max_member) return error.BadData;
                buf.* = try gpa.realloc(buf.*, @min(@max(buf.len *| 2, at +| (1 << 16)), cap));
                b = saved;
                op = saved_op;
                continue;
            },
            else => return e,
        };
        if (final or at + op >= limit) return .{ .out_end = at + op, .in_bit = b.pos(), .final = final };
    }
}

pub fn inflateAlloc(gpa: std.mem.Allocator, src: []const u8, size_hint: usize) AllocError![]u8 {
    var d: Decoder = .{};
    var buf = try gpa.alloc(u8, @max(size_hint, 4096));
    errdefer gpa.free(buf);
    const r = try inflateInto(gpa, &d, src, 0, &buf, 0, std.math.maxInt(usize));
    return gpa.realloc(buf, r.out_end);
}

// ── tests (libdeflate is the reference) ──

const testing = std.testing;
const builtin = @import("builtin");

const ld = @import("vendor.zig").libdeflate;

fn testDeflate(gpa: std.mem.Allocator, data: []const u8, level: c_int) ![]u8 {
    return ld.compress(gpa, data, level, .deflate);
}

const TestDataOptions = struct {
    max_run: usize = 5000,
    period: usize = 0, // > 0: repeat a pattern (rare random bytes)
};

fn testData(gpa: std.mem.Allocator, n: usize, seed: u64, opt: TestDataOptions) ![]u8 {
    const out = try gpa.alloc(u8, n);
    var rng: std.Random.DefaultPrng = .init(seed);
    const r = rng.random();
    if (opt.period > 0) {
        r.bytes(out[0..@min(opt.period, n)]);
        for (opt.period..n) |i| out[i] =
            if (r.uintLessThan(u16, 500) == 0) r.int(u8) else out[i - opt.period];
        return out;
    }
    var i: usize = 0;
    while (i < n) {
        const run = @min(n - i, r.intRangeAtMost(usize, 1, opt.max_run));
        switch (r.uintLessThan(u8, 5)) {
            0 => @memset(out[i..][0..run], 0),
            1 => r.bytes(out[i..][0..run]),
            2 => for (out[i..][0..run], 0..) |*o, k| {
                o.* = @truncate((k / 2) * 3 + r.uintLessThan(u8, 4));
            },
            3 => for (out[i..][0..run], 0..) |*o, k| {
                o.* = "abcabcabd 0123"[k % 14];
            },
            else => { // a repeated 2- or 3-byte value (match distances 2 and 3)
                const p = 2 + r.uintLessThan(usize, 2);
                const v = r.int(u32);
                for (out[i..][0..run], 0..) |*o, k| o.* = @truncate(v >> @intCast(8 * (k % p)));
            },
        }
        i += run;
    }
    return out;
}

test "inflate: same output as libdeflate (levels 0-12, sizes, fixed / stored / dynamic blocks)" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    const gpa = testing.allocator;
    var d: Decoder = .{};
    for ([_]usize{ 0, 1, 7, 100, 300, 5000, 70000, 1 << 20 }) |n| {
        const data = try testData(gpa, n, n, .{});
        defer gpa.free(data);
        for ([_]c_int{ 0, 1, 3, 6, 9, 12 }) |level| {
            const z = try testDeflate(gpa, data, level);
            defer gpa.free(z);
            const out = try gpa.alloc(u8, n);
            defer gpa.free(out);
            const r = try d.inflate(z, 0, out, 0);
            try testing.expectEqual(n, r.out_end);
            try testing.expectEqualSlices(u8, data, out);
            try testing.expect(r.in_bit <= z.len * 8 and r.in_bit + 8 > z.len * 8);
            if (n > 0) try testing.expectError(error.NoSpace, d.inflate(z, 0, out[0 .. n - 1], 0));
        }
    }
}

test "inflate: known window, start bit offset" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    var d: Decoder = .{};
    // stored block after 3 junk bits
    const src = [_]u8{ 0b00001_101, 5, 0, 0xfa, 0xff, 'h', 'e', 'l', 'l', 'o' };
    var out: [5]u8 = undefined;
    const r = try d.inflate(&src, 3, &out, 0);
    try testing.expectEqualStrings("hello", &out);
    try testing.expectEqual(@as(usize, 80), r.in_bit);
    var buf = "abc_____".*; // 'x' + match (len 4, dist 3) into the window
    var bw: BitWriter = .{};
    bw.put(0b011, 3); // final, fixed
    bw.putRev(0x30 + 'x', 8); // literal 'x'
    bw.putRev(2, 7); // length symbol 258 = length 4
    bw.putRev(2, 5); // distance symbol 2 = distance 3
    bw.putRev(0, 7); // end of block
    const w = try d.inflate(bw.bytes(), 0, &buf, 3);
    try testing.expectEqual(@as(usize, 8), w.out_end);
    try testing.expectEqualStrings("abcxbcxb", &buf);
    try testing.expectError(error.BadData, d.inflate(bw.bytes(), 0, &buf, 1));
}

const BitWriter = struct { // `putRev`: Huffman codewords go MSB first
    buf: [64]u8 = @splat(0),
    n: usize = 0,
    fn put(w: *BitWriter, v: u32, bits: u5) void {
        for (0..bits) |k| {
            if (v >> @intCast(k) & 1 != 0) w.buf[w.n / 8] |= @as(u8, 1) << @intCast(w.n % 8);
            w.n += 1;
        }
    }
    fn putRev(w: *BitWriter, v: u32, bits: u5) void {
        var k: u5 = bits;
        while (k > 0) {
            k -= 1;
            w.put(v >> k & 1, 1);
        }
    }
    fn bytes(w: *const BitWriter) []const u8 {
        return w.buf[0 .. (w.n + 7) / 8];
    }
};

test "inflate: damaged input fails or agrees with libdeflate, never crashes" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    const gpa = testing.allocator;
    var d: Decoder = .{};
    const ldd = ld.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer ld.libdeflate_free_decompressor(ldd);
    const n = 40000;
    const data = try testData(gpa, n, 7, .{});
    defer gpa.free(data);
    const z = try testDeflate(gpa, data, 6);
    defer gpa.free(z);
    const ours = try gpa.alloc(u8, n);
    defer gpa.free(ours);
    const theirs = try gpa.alloc(u8, n);
    defer gpa.free(theirs);
    var cut: usize = 0;
    while (cut < z.len) : (cut += 1 + cut / 16) {
        if (d.inflate(z[0..cut], 0, ours, 0)) |_| return error.TestUnexpectedResult else |_| {}
    }
    var rng: std.Random.DefaultPrng = .init(1); // both agree or both fail
    const bad = try gpa.dupe(u8, z);
    defer gpa.free(bad);
    var disagree: usize = 0;
    for (0..3000) |_| {
        @memcpy(bad, z);
        for (0..1 + rng.random().uintLessThan(u8, 3)) |_| {
            const bit = rng.random().uintLessThan(usize, bad.len * 8);
            bad[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        }
        var actual: usize = 0;
        const lr = ld.libdeflate_deflate_decompress(ldd, bad.ptr, bad.len, theirs.ptr, n, &actual);
        if (d.inflate(bad, 0, ours, 0)) |r| {
            const same = lr == .success and actual == r.out_end and
                std.mem.eql(u8, ours[0..r.out_end], theirs[0..actual]);
            if (!same) disagree += 1;
        } else |_| {
            if (lr == .success) disagree += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), disagree);
}

test "gunzipAlloc: multi-member > 1 MiB with small trailing member" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    const gpa = testing.allocator;
    const big = try testData(gpa, 1200 * 1024, 11, .{});
    defer gpa.free(big);
    const small = try testData(gpa, 5000, 12, .{});
    defer gpa.free(small);
    const g1 = try ld.compress(gpa, big, 6, .gzip);
    defer gpa.free(g1);
    const g2 = try ld.compress(gpa, small, 6, .gzip);
    defer gpa.free(g2);
    const both = try std.mem.concat(gpa, u8, &.{ g1, g2 });
    defer gpa.free(both);
    const out = try gunzipAlloc(gpa, both, std.math.maxInt(usize), 0);
    defer gpa.free(out);
    try testing.expectEqual(big.len + small.len, out.len);
    try testing.expectEqualSlices(u8, big, out[0..big.len]);
    try testing.expectEqualSlices(u8, small, out[big.len..]);
}

// Parallel decoding of a single-stream gzip member (dcm2niix, pigz, nibabel, gzip(1)), after
// rapidgzip (Knespel & Brunst, 2023). Measurements: scripts/bench/README.md#parallel_gunzip.
//
// 1. cut the deflate data into spans; the first dynamic block header in each is a candidate start
// 2. decode chunks speculatively on all threads, unknown window bytes written as markers
// 3. in order, a chunk counts only if the previous one ended exactly at its start, else redo it
// 4. write verified chunks with markers replaced, check CRC32 and ISIZE
//
// A wrong guess costs time only. Anything unexpected returns null: the caller then decodes
// sequentially, which also reports the error.
const std = @import("std");
const Allocator = std.mem.Allocator;
const inflate = @import("inflate.zig");
const threads = @import("threads.zig");
const libdeflate = @import("vendor.zig").libdeflate;

pub const Options = struct {
    // compressed bytes; auto: ~3 per thread, at most `chunk_output` of output, 256 KiB to 4 MiB
    span: ?usize = null,
    slots: ?usize = null, // chunks in flight, default 2 per thread
    min_input: usize = 2 << 20,
    extra_starts: []const usize = &.{}, // bit offsets; tests pass bogus ones
};

const chunk_output = 4 << 20; // memory in flight is slots x chunk (u16)
// real block starts were within 52 KiB on OpenNeuro files; data without dynamic blocks would
// otherwise be scanned bit by bit for nothing
const search_limit = 128 << 10;

const none = std.math.maxInt(usize);

const window_len = 32768;
const marker_base: u16 = 256; // + i: byte i of the unknown window; below: literals
const Window = [window_len]u8;
const ChunkError = inflate.Error || Allocator.Error || error{Canceled};

pub fn gunzip(gpa: Allocator, src: []const u8, opt: Options) Allocator.Error!?[]u8 {
    const n_threads = threads.threadCount();
    if (src.len < opt.min_input or n_threads < 2) return null;
    const hdr = inflate.gzipHeaderLen(src) catch return null;
    if (src.len - hdr < 8 + 64 or inflate.gzipExtraSubfield(src, "BC") != null) return null;
    const body = src[hdr .. src.len - 8]; // single member assumed, checked at the end
    const crc = std.mem.readInt(u32, src[src.len - 8 ..][0..4], .little);
    const size: usize = std.mem.readInt(u32, src[src.len - 4 ..][0..4], .little);
    // deflate expands at most ~1032x; ISIZE sizes buffers
    if (size == 0 or @as(u64, size) > @as(u64, body.len) * 1032 + (1 << 10)) return null;
    const by_output: usize =
        @intCast(@min(@as(u64, body.len) * chunk_output / size, std.math.maxInt(usize)));
    const auto_span = std.math.clamp(@min(body.len / (n_threads * 3), by_output), 256 << 10, 4 << 20);
    const span = @max(opt.span orelse auto_span, 64);
    const n_spans = (body.len + span - 1) / span;

    const cand = try gpa.alloc(usize, n_spans - 1 + opt.extra_starts.len);
    defer gpa.free(cand);
    threads.forEachInfallible(n_spans - 1, FindJob{ .body = body, .span = span, .out = cand }, findOne);
    @memcpy(cand[n_spans - 1 ..], opt.extra_starts);
    std.mem.sortUnstable(usize, cand, {}, std.sort.asc(usize));
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(gpa);
    try starts.append(gpa, 0);
    for (cand) |s| if (s != none and s > starts.getLast() and
        s < body.len * 8) try starts.append(gpa, s);
    if (starts.items.len < 2) return null;

    const out = try gpa.alloc(u8, size);
    const size_hint = 2 * (size / n_spans) + (1 << 20); // pages never written cost nothing
    const n_slots = @max(2, opt.slots orelse 2 * n_threads);
    const ok = decodeAll(gpa, body, starts.items, out, n_slots, n_threads, size_hint) catch |e| {
        gpa.free(out);
        return e;
    };
    if (!ok or libdeflate.libdeflate_crc32(0, out.ptr, out.len) != crc) {
        gpa.free(out);
        return null;
    }
    return out;
}

const FindJob = struct { body: []const u8, span: usize, out: []usize };

fn findOne(job: FindJob, i: usize) void {
    var d: inflate.Decoder = .{};
    const from = (i + 1) * job.span * 8;
    const limit: usize = @min(job.span, search_limit); // typed: @min with a constant narrows
    const to = @min(from + limit * 8, job.body.len * 8);
    job.out[i] = findBlockStart(&d, job.body, from, to) orelse none;
}

fn stopAt(starts: []const usize, i: usize) usize {
    return if (i < starts.len) starts[i] else none;
}

const Status = enum(u8) { free, decoding, decoded, verified, resolving };

const Slot = struct { // windows live apart so `pick` scans small structs
    status: Status = .free,
    piece: usize = 0, // index into the starts
    chunk: Chunk = .{ .start_bit = none },
    direct: bool = false, // chunk 0, decoded into the output; start_bit = none if failed
    direct_len: usize = 0,
    off: usize = 0,
};

const Pipeline = struct { // `mu` guards scheduling; bit, off, window: the verifier's
    scratch: Allocator,
    body: []const u8,
    starts: []const usize,
    out: []u8,
    size_hint: usize,
    slots: []Slot,
    windows: []Window,
    mu: threads.SpinLock = .{},
    state_seq: std.atomic.Value(u32) = .init(0), // lets idle workers wait without hammering `mu`
    next: usize = 0, // next chunk to decode
    frontier: usize = 0, // next chunk to verify
    verifying: bool = false,
    finished: bool = false, // the final block is verified
    failed: bool = false,
    ok: bool = false,
    oom: bool = false,
    cancel: std.atomic.Value(bool) = .init(false), // result decided: stop speculative decodes
    bit: usize = 0,
    off: usize = 0,
    window: Window = undefined,

    fn slotIndex(p: *Pipeline, i: usize) usize {
        return i % p.slots.len;
    }

    fn slotOf(p: *Pipeline, i: usize) *Slot {
        return &p.slots[p.slotIndex(i)];
    }

    fn notify(p: *Pipeline) void {
        _ = p.state_seq.fetchAdd(1, .release);
    }
};

const Task = union(enum) { wait: u32, exit, verify, resolve: usize, decode: *Slot };

fn pick(p: *Pipeline) Task { // order: verifying frees the way, writing frees slots
    if (p.failed) return .exit;
    if (!p.verifying and !p.finished and p.frontier < p.next and
        p.slotOf(p.frontier).status == .decoded)
    {
        p.verifying = true;
        return .verify;
    }
    for (p.slots, 0..) |*s, idx| if (s.status == .verified) {
        s.status = .resolving;
        return .{ .resolve = idx };
    };
    if (!p.finished and p.next < p.starts.len) {
        const s = p.slotOf(p.next);
        if (s.status == .free) {
            s.status = .decoding;
            s.piece = p.next;
            p.next += 1;
            return .{ .decode = s };
        }
    }
    if (p.finished and !p.verifying) return .exit;
    return .{ .wait = p.state_seq.load(.acquire) };
}

fn worker(p: *Pipeline, _: usize) void {
    var d: inflate.Decoder = .{};
    while (true) {
        p.mu.lock();
        const task = pick(p);
        p.mu.unlock();
        const r = switch (task) {
            .exit => return,
            .wait => |seq| {
                while (p.state_seq.load(.acquire) == seq and !p.cancel.load(.monotonic)) {
                    std.Thread.yield() catch {};
                }
                continue;
            },
            .verify => verify(p, &d),
            .resolve => |idx| resolveSlot(p, idx),
            .decode => |s| decodePiece(p, &d, s),
        };
        r catch {
            p.cancel.store(true, .monotonic);
            p.mu.lock();
            p.oom = true;
            p.failed = true;
            p.notify();
            p.mu.unlock();
            return;
        };
    }
}

fn decodePiece(p: *Pipeline, d: *inflate.Decoder, s: *Slot) Allocator.Error!void {
    const i = s.piece;
    const stop = stopAt(p.starts, i + 1);
    if (i == 0) {
        var b: inflate.Bits = .init(p.body, 0);
        var op: usize = 0;
        s.direct = true;
        s.chunk.start_bit = 0;
        s.chunk.final = d.blocks(u8, &b, p.out, &op, stop) catch blk: {
            s.chunk.start_bit = none;
            break :blk false;
        };
        s.chunk.end_bit = b.pos();
        s.direct_len = op;
    } else {
        decodeChunk(p.scratch, d, p.body, p.starts[i], .{
            .stop_bit = stop,
            .max_out = p.out.len,
            .size_hint = p.size_hint,
            .cancel = &p.cancel,
        }, &s.chunk) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            // not a block start (or damaged data): never matches a verified position
            s.chunk.start_bit = none;
        };
    }
    p.mu.lock();
    s.status = .decoded;
    p.notify();
    p.mu.unlock();
}

fn resolveSlot(p: *Pipeline, idx: usize) Allocator.Error!void {
    const s = &p.slots[idx];
    s.chunk.resolve(&p.windows[idx], p.out[s.off..][0..s.chunk.len()]);
    p.mu.lock();
    s.status = .free;
    p.notify();
    p.mu.unlock();
}

fn verify(p: *Pipeline, d: *inflate.Decoder) Allocator.Error!void {
    while (true) {
        const idx = p.slotIndex(p.frontier);
        const s = &p.slots[idx];
        const c = &s.chunk;
        const stop = stopAt(p.starts, p.frontier + 1);
        var bad = false;
        var keep = false; // verified, to be written out
        var final = false;
        if (s.direct) {
            s.direct = false;
            if (c.start_bit == none) {
                bad = true;
            } else {
                p.off = s.direct_len;
                const w0 = @min(p.off, window_len);
                @memcpy(p.window[window_len - w0 ..], p.out[p.off - w0 .. p.off]);
                p.bit = c.end_bit;
                final = c.final;
            }
        } else if (stop > p.bit) { // else the previous chunk ran past it
            const valid_win = @min(p.off, window_len);
            if (c.start_bit != p.bit) {
                decodeChunk(p.scratch, d, p.body, p.bit, .{
                    .stop_bit = stop,
                    .max_out = p.out.len - p.off,
                    .window = &p.window,
                    .window_valid = valid_win,
                    .size_hint = p.size_hint,
                }, c) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    bad = true;
                };
            } else if (valid_win < window_len) {
                // markers before byte 0 of the stream
                const min_marker: u16 = @intCast(marker_base + (window_len - valid_win));
                for (c.wideData()) |v| {
                    if (v >= marker_base and v < min_marker) {
                        bad = true;
                        break;
                    }
                }
            }
            if (!bad and c.len() > p.out.len - p.off) bad = true;
            if (!bad) {
                const has_wide = c.wideData().len != 0;
                if (has_wide) {
                    p.windows[idx] = p.window;
                    c.nextWindow(&p.windows[idx], &p.window);
                } else {
                    c.nextWindowNarrow(&p.window);
                }
                s.off = p.off;
                p.off += c.len();
                p.bit = c.end_bit;
                final = c.final;
                keep = true;
            }
        }
        p.mu.lock();
        s.status = if (keep) .verified else .free;
        p.frontier += 1;
        if (bad) {
            p.failed = true;
        } else if (final) {
            // single member of exactly the announced size
            p.ok = p.off == p.out.len and (p.bit + 7) / 8 == p.body.len;
            p.finished = true;
            p.failed = !p.ok;
        } else if (p.frontier == p.starts.len) {
            p.failed = true; // cannot happen
        }
        const decided = p.finished or p.failed;
        const more = !decided and p.frontier < p.next and p.slotOf(p.frontier).status == .decoded;
        if (!more) p.verifying = false;
        p.notify();
        p.mu.unlock();
        if (decided) p.cancel.store(true, .monotonic);
        if (!more) return;
    }
}

fn decodeAll(
    gpa: Allocator,
    body: []const u8,
    starts: []const usize,
    out: []u8,
    n_slots: usize,
    n_threads: usize,
    size_hint: usize,
) Allocator.Error!bool {
    const slots = try gpa.alloc(Slot, n_slots);
    defer gpa.free(slots);
    @memset(slots, .{});
    const windows = try gpa.alloc(Window, n_slots);
    defer gpa.free(windows);
    var locked: threads.LockedAllocator = .{ .parent = gpa };
    const scratch = locked.allocator();
    defer for (slots) |*s| s.chunk.deinit(scratch);
    var p: Pipeline = .{
        .scratch = scratch,
        .body = body,
        .starts = starts,
        .out = out,
        .size_hint = size_hint,
        .slots = slots,
        .windows = windows,
    };
    threads.forEachInfallible(n_threads, &p, worker); // memory errors come back in `p.oom`
    if (p.oom) return error.OutOfMemory;
    return p.ok and !p.failed;
}

// ── speculative chunk decoding & block-start scanning ──

// output: wide[window_len..wide_end] (u16, markers) then narrow[narrow_start..narrow_end].
// wide[0..window_len] are the markers, narrow[0..narrow_start] the window of the byte part
const Chunk = struct {
    start_bit: usize,
    end_bit: usize = 0,
    final: bool = false,
    wide: []u16 = &.{},
    wide_end: usize = window_len,
    narrow: []u8 = &.{},
    narrow_start: usize = window_len,
    narrow_end: usize = window_len,

    fn deinit(c: *Chunk, gpa: Allocator) void {
        gpa.free(c.wide);
        gpa.free(c.narrow);
        c.wide = &.{};
        c.narrow = &.{};
    }

    fn wideData(c: *const Chunk) []const u16 {
        return if (c.wide.len == 0) &.{} else c.wide[window_len..c.wide_end];
    }

    fn narrowData(c: *const Chunk) []const u8 {
        return if (c.narrow.len == 0) &.{} else c.narrow[c.narrow_start..c.narrow_end];
    }

    fn len(c: *const Chunk) usize {
        return c.wideData().len + c.narrowData().len;
    }

    // `w`: the 32 KiB before the chunk
    fn resolve(c: *const Chunk, w: *const Window, out: []u8) void {
        const wd = c.wideData();
        resolveWide(wd, w, out[0..wd.len]);
        @memcpy(out[wd.len..], c.narrowData());
    }

    fn nextWindow(c: *const Chunk, w: *const Window, next: *Window) void {
        const wd = c.wideData();
        const nd = c.narrowData();
        if (nd.len >= window_len) return @memcpy(next, nd[nd.len - window_len ..]);
        const n = wd.len + nd.len;
        if (n >= window_len) {
            const k = window_len - nd.len; // bytes from the wide part
            resolveWide(wd[wd.len - k ..], w, next[0..k]);
            @memcpy(next[k..], nd);
        } else {
            @memcpy(next[0 .. window_len - n], w[n..]);
            resolveWide(wd, w, next[window_len - n ..][0..wd.len]);
            @memcpy(next[window_len - nd.len ..], nd);
        }
    }

    // only if wideData() is empty: avoids a copy
    fn nextWindowNarrow(c: *const Chunk, w: *Window) void {
        const nd = c.narrowData();
        if (nd.len >= window_len) {
            @memcpy(w, nd[nd.len - window_len ..]);
        } else if (nd.len > 0) {
            std.mem.copyForwards(u8, w[0 .. window_len - nd.len], w[nd.len..]);
            @memcpy(w[window_len - nd.len ..], nd);
        }
    }
};

fn resolveWide(wd: []const u16, w: *const Window, out: []u8) void {
    if (wd.len == 0) return;
    // one table for literals and markers: no branch
    var table: [marker_base + window_len]u8 = undefined;
    for (table[0..256], 0..) |*t, i| t.* = @intCast(i);
    @memcpy(table[marker_base..], w);
    const V = 16;
    var i: usize = 0;
    while (i + V <= wd.len) : (i += V) {
        const v: @Vector(V, u16) = wd[i..][0..V].*;
        if (@reduce(.Max, v) < marker_base) {
            out[i..][0..V].* = @as(@Vector(V, u8), @truncate(v));
        } else inline for (0..V) |k| {
            out[i + k] = table[wd[i + k]];
        }
    }
    while (i < wd.len) : (i += 1) out[i] = table[wd[i]];
}

fn lastMarker(s: []const u16) ?usize {
    const V = 16;
    var i = s.len;
    while (i % V != 0) {
        i -= 1;
        if (s[i] >= marker_base) return i;
    }
    while (i > 0) {
        i -= V;
        const v: @Vector(V, u16) = s[i..][0..V].*;
        if (@reduce(.Or, v) >= marker_base) {
            var j = i + V;
            while (true) {
                j -= 1;
                if (s[j] >= marker_base) return j;
            }
        }
    }
    return null;
}

const ChunkOptions = struct {
    stop_bit: usize = std.math.maxInt(usize), // stop at the first block boundary from here
    max_out: usize, // error.BadData beyond this
    window: ?*const Window = null, // if known: decode bytes from the start
    window_valid: usize = window_len, // < window_len near the stream start
    cancel: ?*const std.atomic.Value(bool) = null,
    size_hint: usize = 1 << 20, // too big beats too small: growing copies
};

// `start_bit` may be a wrong guess: errors then mean that or damaged data, the caller decides.
// `c`'s buffers are reused (no new page faults) and stay valid for `deinit`
fn decodeChunk(
    gpa: Allocator,
    d: *inflate.Decoder,
    src: []const u8,
    start_bit: usize,
    opt: ChunkOptions,
    c: *Chunk,
) ChunkError!void {
    c.start_bit = start_bit;
    c.end_bit = 0;
    c.final = false;
    c.wide_end = window_len;
    c.narrow_start = window_len;
    c.narrow_end = window_len;
    const hint = @min(opt.size_hint, opt.max_out +| (1 << 18));
    var b: inflate.Bits = .init(src, start_bit);
    if (opt.window) |w| {
        const valid = @min(opt.window_valid, window_len);
        c.narrow_start = valid;
        c.narrow_end = valid;
        try reserve(u8, gpa, &c.narrow, valid + hint);
        @memcpy(c.narrow[0..valid], w[window_len - valid ..]);
    } else {
        try reserve(u16, gpa, &c.wide, window_len + hint);
        for (c.wide[0..window_len], 0..) |*m, i| m.* = @intCast(marker_base + i);
        var check_at: usize = 2 * window_len;
        var switched = false;
        while (b.pos() < opt.stop_bit) {
            try checkCancel(opt);
            if (try step(u16, gpa, d, &b, &c.wide, &c.wide_end, window_len + opt.max_out)) {
                c.final = true;
                break;
            }
            if (c.wide_end >= check_at) {
                const tail = c.wide_end - window_len;
                if (lastMarker(c.wide[tail..c.wide_end])) |i| {
                    check_at = tail + i + 1 + window_len;
                } else {
                    try reserve(u8, gpa, &c.narrow, window_len + hint);
                    for (c.narrow[0..window_len], c.wide[tail..c.wide_end]) |*o, v| o.* =
                        @intCast(v);
                    switched = true;
                    break;
                }
            }
        }
        if (!switched) {
            if (b.pos() > src.len * 8) return error.Truncated;
            c.end_bit = b.pos();
            return;
        }
    }
    const limit = c.narrow_start + opt.max_out - (c.wide_end - window_len);
    while (b.pos() < opt.stop_bit) {
        try checkCancel(opt);
        if (try step(u8, gpa, d, &b, &c.narrow, &c.narrow_end, limit)) {
            c.final = true;
            break;
        }
    }
    if (b.pos() > src.len * 8) return error.Truncated;
    c.end_bit = b.pos();
}

fn checkCancel(opt: ChunkOptions) error{Canceled}!void {
    if (opt.cancel) |c| if (c.load(.monotonic)) return error.Canceled;
}

fn reserve(comptime T: type, gpa: Allocator, buf: *[]T, n: usize) ChunkError!void {
    if (buf.len >= n) return;
    gpa.free(buf.*);
    buf.* = &.{};
    buf.* = try gpa.alloc(T, n);
}

fn step( // a block that does not fit is redone after growing
    comptime T: type,
    gpa: Allocator,
    d: *inflate.Decoder,
    b: *inflate.Bits,
    buf: *[]T,
    end: *usize,
    limit: usize,
) ChunkError!bool {
    while (true) {
        if (buf.len - end.* < 1 << 18) try grow(T, gpa, buf, limit);
        const save = b.*;
        const save_end = end.*;
        const final = d.block(T, b, buf.*, end) catch |e| switch (e) {
            error.NoSpace => {
                b.* = save;
                end.* = save_end;
                try grow(T, gpa, buf, limit);
                continue;
            },
            else => return e,
        };
        if (end.* > limit) return error.BadData;
        return final;
    }
}

fn grow(comptime T: type, gpa: Allocator, buf: *[]T, limit: usize) ChunkError!void {
    const max_buf = limit +| (1 << 18);
    if (buf.len >= max_buf) return error.BadData;
    const next = @min(buf.len *| 2, max_buf);
    buf.* = try gpa.realloc(buf.*, next);
}

inline fn load64(p: []const u8, i: usize) u64 {
    return std.mem.readInt(u64, p[i..][0..8], .little);
}

// next non-final dynamic block header in [from_bit, to_bit) as zlib-style encoders write them.
// Clobbers `d`'s tables
fn findBlockStart(d: *inflate.Decoder, src: []const u8, from_bit: usize, to_bit: usize) ?usize {
    if (src.len < 32) return null;
    const end = @min(to_bit, (src.len - 32) * 8);
    var p = from_bit;
    while (p < end) : (p += 1) {
        const v = load64(src, p / 8) >> @intCast(p % 8);
        // BFINAL 0, BTYPE 2, HLIT, HDIST <= 29
        if (v & 7 != 4 or (v >> 3) & 31 > 29 or (v >> 8) & 31 > 29) continue;
        const hclen = ((v >> 13) & 15) + 4;
        const q = p + 17;
        const w = load64(src, q / 8) >> @intCast(q % 8);
        var kraft: u32 = 0;
        for (0..hclen) |k| {
            const l: u5 = @intCast((w >> @intCast(3 * k)) & 7);
            if (l != 0) kraft += @as(u32, 128) >> l;
        }
        if (kraft != 128) continue;
        var b: inflate.Bits = .init(src, p + 3);
        d.readDynamic(&b) catch continue;
        return p;
    }
    return null;
}

// ── tests ──

const testing = std.testing;

fn testGzip(gpa: Allocator, data: []const u8, level: c_int) ![]u8 {
    return libdeflate.compress(gpa, data, level, .gzip);
}

fn testData(gpa: Allocator, n: usize, seed: u64, opt: struct { max_run: usize = 5000, period: usize = 0 }) ![]u8 {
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
            else => {
                const p = 2 + r.uintLessThan(usize, 2);
                const v = r.int(u32);
                for (out[i..][0..run], 0..) |*o, k| o.* = @truncate(v >> @intCast(8 * (k % p)));
            },
        }
        i += run;
    }
    return out;
}

test "parallel_gunzip: same bytes as the input, small spans, bogus extra starts, 1-4 threads" {
    const gpa = testing.allocator;
    const saved = threads.override.load(.monotonic);
    defer threads.override.store(saved, .monotonic);
    const Case = struct {
        n: usize,
        level: c_int,
        period: usize = 0,
        span: usize,
        may_decline: bool = false, // there may be no candidate at all
    };
    const cases = [_]Case{
        .{ .n = 3 << 20, .level = 6, .span = 64 << 10 },
        .{ .n = 3 << 20, .level = 1, .span = 100 << 10 },
        .{ .n = 2 << 20, .level = 9, .span = 7000 },
        // matches cross every boundary
        .{ .n = 2 << 20, .level = 6, .period = 30000, .span = 32 << 10 },
        // blocks longer than the spans
        .{ .n = 1 << 20, .level = 12, .period = 1000, .span = 16 << 10, .may_decline = true },
        // stored blocks only: one chunk
        .{ .n = 1 << 20, .level = 0, .span = 64 << 10, .may_decline = true },
    };
    for (cases, 0..) |c, ci| {
        const data = try testData(gpa, c.n, ci, .{ .max_run = 20000, .period = c.period });
        defer gpa.free(data);
        const z = try testGzip(gpa, data, c.level);
        defer gpa.free(z);
        var rng: std.Random.DefaultPrng = .init(ci); // most are not block starts
        var bogus: [12]usize = undefined;
        for (&bogus) |*s| s.* = rng.random().uintLessThan(usize, (z.len - 30) * 8);
        for ([_]u32{ 2, 4 }) |t| {
            threads.override.store(t, .monotonic);
            // 2 slots: chunks wait
            for ([_]?usize{ null, 2 }) |slots| for ([_][]const usize{ &.{}, &bogus }) |extra| {
                const o: Options = .{ .span = c.span, .slots = slots, .min_input = 0, .extra_starts = extra };
                const got = (try gunzip(gpa, z, o)) orelse {
                    try testing.expect(extra.len == 0 and c.may_decline);
                    continue;
                };
                defer gpa.free(got);
                try testing.expectEqualSlices(u8, data, got);
            };
        }
        threads.override.store(1, .monotonic);
        try testing.expect(try gunzip(gpa, z, .{ .span = c.span, .min_input = 0 }) == null);
    }
}

test "parallel_gunzip: damaged, truncated or multi-member input gives null, never wrong bytes" {
    const gpa = testing.allocator;
    const saved = threads.override.load(.monotonic);
    defer threads.override.store(saved, .monotonic);
    threads.override.store(4, .monotonic);
    const data = try testData(gpa, 1 << 20, 99, .{ .max_run = 20000 });
    defer gpa.free(data);
    const z = try testGzip(gpa, data, 6);
    defer gpa.free(z);
    const opt: Options = .{ .span = 32 << 10, .min_input = 0 };
    const two = try std.mem.concat(gpa, u8, &.{ z, z });
    defer gpa.free(two);
    try testing.expect(try gunzip(gpa, two, opt) == null);
    try testing.expect(try gunzip(gpa, z[0 .. z.len - 100], opt) == null);
    const big = try gpa.dupe(u8, z); // ISIZE beyond ~1032x
    defer gpa.free(big);
    std.mem.writeInt(u32, big[big.len - 4 ..][0..4], std.math.maxInt(u32), .little);
    try testing.expect(try gunzip(gpa, big, opt) == null);
    // BGZF `BC` subfield
    const bgzf_head = [_]u8{ 0x1f, 0x8b, 8, 4, 0, 0, 0, 0, 0, 0xff, 6, 0, 'B', 'C', 2, 0, 0, 0 };
    const bgzf = try std.mem.concat(gpa, u8, &.{ &bgzf_head, z[10..] });
    defer gpa.free(bgzf);
    try testing.expect(try gunzip(gpa, bgzf, opt) == null);
    const plain = (try gunzip(gpa, z, opt)).?; // the same stream without it decodes
    gpa.free(plain);
    var rng: std.Random.DefaultPrng = .init(5); // null, or right (flip in an unused bit)
    const bad = try gpa.dupe(u8, z);
    defer gpa.free(bad);
    for (0..60) |_| {
        @memcpy(bad, z);
        const bit = rng.random().uintLessThan(usize, (z.len - 8) * 8);
        bad[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        if (try gunzip(gpa, bad, opt)) |got| {
            defer gpa.free(got);
            try testing.expectEqualSlices(u8, data, got);
        }
    }
}

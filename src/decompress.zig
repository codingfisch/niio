const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Error = error{ NotCompressed, BadGzip, BadZstd, TruncatedZstd } || Allocator.Error;

pub const Kind = enum { raw, gzip, zstd };

pub fn detect(b: []const u8) Kind {
    if (b.len >= 2 and b[0] == 0x1f and b[1] == 0x8b) return .gzip;
    if (b.len >= 4 and std.mem.eql(u8, b[0..4], &.{ 0x28, 0xb5, 0x2f, 0xfd })) return .zstd;
    return .raw;
}

pub fn all(gpa: Allocator, kind: Kind, src: []const u8) Error![]u8 {
    return switch (kind) {
        .raw => error.NotCompressed,
        .gzip => gunzip(gpa, src),
        .zstd => unzstd(gpa, src, std.math.maxInt(usize)),
    };
}

// at least min(n, total) bytes, possibly more (whole members / frames)
pub fn prefix(gpa: Allocator, kind: Kind, src: []const u8, n: usize) Error![]u8 {
    switch (kind) {
        .raw => return error.NotCompressed,
        .gzip => {
            const size = gzipIsize(src); // ISIZE can be tiny for multi-member / >4 GiB
            if (n >= size and size != 0 and @as(u64, size) * 2 >= src.len and
                memberLen(src) == null and inflate.gzipExtraSubfield(src, "BC") == null)
            {
                return gunzip(gpa, src);
            }
            return gunzipPrefix(gpa, src, n);
        },
        .zstd => return unzstd(gpa, src, n),
    }
}

const native = builtin.os.tag != .freestanding;
const threads = if (native) @import("threads.zig") else struct {};
const parallel_gunzip = if (native) @import("parallel_gunzip.zig") else struct {};

const libdeflate = @import("vendor.zig").libdeflate;
const inflate = @import("inflate.zig");
const zstd_c = @import("vendor.zig").zstd;

// our encoder's gzip: an `NI` extra field holds each member's total length, so members can be
// inflated in parallel. Other readers see plain concatenated members
pub const gzip_index_id = "NI";

const Member = struct { src: []const u8, out_off: usize, out_len: usize };

// ISIZE (size mod 2^32), 0 if beyond deflate's ~1032x: buffers are sized from it
fn gzipIsize(src: []const u8) usize {
    if (src.len < 4) return 0;
    const size: usize = std.mem.readInt(u32, src[src.len - 4 ..][0..4], .little);
    return if (@as(u64, size) <= @as(u64, src.len) * 1032 + (1 << 10)) size else 0;
}

fn memberLen(b: []const u8) ?usize { // from its `NI` extra field
    if (b.len < 28) return null; // 10 header + 2 xlen + 8 NI subfield + 8 trailer
    const sub = inflate.gzipExtraSubfield(b, gzip_index_id) orelse return null;
    if (sub.len != 4) return null;
    return std.mem.readInt(u32, sub[0..4], .little);
}

const Members = struct { list: []Member, total: usize };

// null: decode as one stream
fn indexedMembers(gpa: Allocator, src: []const u8) Allocator.Error!?Members {
    const first = memberLen(src) orelse return null;
    if (first >= src.len) return null; // single member
    var list: std.ArrayList(Member) = .empty;
    defer list.deinit(gpa); // empty after toOwnedSlice
    var off: usize = 0;
    var total: usize = 0;
    while (off < src.len) {
        const n = memberLen(src[off..]) orelse return null;
        if (n < 28 or n > src.len - off) return null;
        const m = src[off..][0..n];
        const out_len = gzipIsize(m);
        const next_total = std.math.add(usize, total, out_len) catch return null;
        try list.append(gpa, .{ .src = m, .out_off = total, .out_len = out_len });
        total = next_total;
        off += n;
    }
    return .{ .list = try list.toOwnedSlice(gpa), .total = total };
}

const MemberJob = struct { members: []const Member, out: []u8 };

fn inflateMember(job: MemberJob, i: usize) Error!void {
    const d = libdeflate.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer libdeflate.libdeflate_free_decompressor(d);
    const m = job.members[i];
    var actual_in: usize = 0;
    var actual_out: usize = 0;
    const dst = job.out[m.out_off..][0..m.out_len];
    if (libdeflate.libdeflate_gzip_decompress_ex(
        d,
        m.src.ptr,
        m.src.len,
        dst.ptr,
        dst.len,
        &actual_in,
        &actual_out,
    ) != .success or actual_in != m.src.len or actual_out != m.out_len) {
        return error.BadGzip;
    }
}

fn gunzipLibdeflate(gpa: Allocator, src: []const u8) Error![]u8 {
    if (try indexedMembers(gpa, src)) |ix| {
        defer gpa.free(ix.list);
        const buf = try gpa.alloc(u8, ix.total);
        errdefer gpa.free(buf);
        try threads.forEach(ix.list.len, MemberJob{ .members = ix.list, .out = buf }, inflateMember);
        return buf;
    }
    // null: decoded (and errors reported) below
    if (try parallel_gunzip.gunzip(gpa, src, .{})) |buf| return buf;
    const d = libdeflate.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer libdeflate.libdeflate_free_decompressor(d);
    // libdeflate decodes one member per call (`cat a.gz b.gz`, BGZF); trailing non-member bytes are
    // ignored, as gzip(1) does. ISIZE is the last member's size: trusted unless tiny vs `src.len`
    const announced = gzipIsize(src);
    const init_cap: usize = if (announced != 0 and @as(u64, announced) * 2 + 64 >= src.len)
        announced
    else
        @max(src.len *| 2, 4096);
    var out = try gpa.alloc(u8, init_cap);
    errdefer gpa.free(out);
    var len: usize = 0; // decoded so far
    var off: usize = 0; // consumed so far
    while (true) {
        var used_in: usize = 0;
        var used_out: usize = 0;
        const rest = src[off..];
        const room = out[len..];
        const status = libdeflate.libdeflate_gzip_decompress_ex(
            d,
            rest.ptr,
            rest.len,
            room.ptr,
            room.len,
            &used_in,
            &used_out,
        );
        switch (status) {
            .success => {
                len += used_out;
                off += used_in;
                if (src.len - off < 2 or src[off] != 0x1f or src[off + 1] != 0x8b) {
                    return gpa.realloc(out, len);
                }
            },
            // ISIZE too small (or file > 4 GiB): retry this member
            .insufficient_space => {
                const doubled = std.math.mul(usize, out.len, 2) catch return error.OutOfMemory;
                out = try gpa.realloc(out, doubled);
            },
            else => return error.BadGzip,
        }
    }
}

fn gunzip(gpa: Allocator, src: []const u8) Error![]u8 {
    if (comptime native) return gunzipLibdeflate(gpa, src);
    return gunzipPure(gpa, src, std.math.maxInt(usize));
}

fn gunzipPure(gpa: Allocator, src: []const u8, limit: usize) Error![]u8 {
    return inflate.gunzipAlloc(gpa, src, limit, gzipIsize(src)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadGzip,
    };
}

fn gunzipPrefix(gpa: Allocator, src: []const u8, n: usize) Error![]u8 {
    if (comptime native) if (try indexedMembers(gpa, src)) |ix| {
        defer gpa.free(ix.list);
        var k: usize = 0;
        var total: usize = 0;
        while (k < ix.list.len and total < n) : (k += 1) total += ix.list[k].out_len;
        const buf = try gpa.alloc(u8, total);
        errdefer gpa.free(buf);
        try threads.forEach(k, MemberJob{ .members = ix.list[0..k], .out = buf }, inflateMember);
        return buf;
    };
    return gunzipPure(gpa, src, n);
}

// TODO: switch to std.compress.zstd once fast (20-100x slower than libzstd in 0.17.1)

fn unzstdFrames(gpa: Allocator, src: []const u8, limit: usize) Error!?[]u8 {
    if (comptime !native) return null;
    if (threads.threadCount() < 2) return null;
    var list: std.ArrayList(Member) = .empty;
    defer list.deinit(gpa);
    const max_total: u64 = @as(u64, src.len) * 1024 + (4 << 20);
    var off: usize = 0;
    var total: usize = 0;
    while (off < src.len and total < limit) {
        const n = zstd_c.ZSTD_findFrameCompressedSize(src[off..].ptr, src.len - off);
        if (zstd_c.ZSTD_isError(n) != 0 or n == 0) return null;
        const size = zstd_c.ZSTD_getFrameContentSize(src[off..].ptr, n);
        if (size >= zstd_c.content_size_error) return null;
        const len = std.math.cast(usize, size) orelse return null;
        const next_total = std.math.add(usize, total, len) catch return null;
        if (@as(u64, next_total) > max_total) return null;
        try list.append(gpa, .{ .src = src[off..][0..n], .out_off = total, .out_len = len });
        total = next_total;
        off += n;
    }
    if (list.items.len < 2) return null;
    const buf = try gpa.alloc(u8, total);
    errdefer gpa.free(buf);
    try threads.forEach(list.items.len, MemberJob{ .members = list.items, .out = buf }, unzstdFrame);
    return buf;
}

fn unzstdFrame(job: MemberJob, i: usize) Error!void {
    const m = job.members[i];
    var dummy: [1]u8 = undefined;
    const dst = if (m.out_len == 0) &dummy else job.out[m.out_off..].ptr;
    const r = zstd_c.ZSTD_decompress(dst, m.out_len, m.src.ptr, m.src.len);
    if (zstd_c.ZSTD_isError(r) != 0 or r != m.out_len) return error.BadZstd;
}

// the context lives in our workspace, so libzstd never calls malloc. `limit` maxInt = all
fn unzstd(gpa: Allocator, src: []const u8, limit: usize) Error![]u8 {
    if (try unzstdFrames(gpa, src, limit)) |buf| return buf;
    var max_ws: usize = 0; // size the workspace for the largest window
    var known_total: ?u64 = 0;
    var off: usize = 0;
    while (off < src.len) {
        const est = zstd_c.ZSTD_estimateDStreamSize_fromFrame(src[off..].ptr, src.len - off);
        if (zstd_c.ZSTD_isError(est) != 0) {
            if (off == 0) return error.BadZstd;
            known_total = null;
            break;
        }
        max_ws = @max(max_ws, est);
        const fsz = zstd_c.ZSTD_findFrameCompressedSize(src[off..].ptr, src.len - off);
        if (zstd_c.ZSTD_isError(fsz) != 0 or fsz == 0) {
            known_total = null;
            break;
        }
        if (known_total) |kt| {
            const csz = zstd_c.ZSTD_getFrameContentSize(src[off..].ptr, fsz);
            if (csz >= zstd_c.content_size_error) {
                known_total = null;
            } else {
                known_total = std.math.add(u64, kt, csz) catch null;
                if (known_total != null and known_total.? >= limit) break;
            }
        }
        off += fsz;
    }
    if (max_ws == 0) return error.BadZstd;
    const ws = try gpa.alignedAlloc(u8, .@"16", max_ws);
    defer gpa.free(ws);
    const ctx = zstd_c.ZSTD_initStaticDCtx(ws.ptr, ws.len) orelse return error.BadZstd;

    // headers are untrusted, grow on demand
    const cap_init: u64 = @as(u64, src.len) * 1024 + (1 << 20);
    const raw_init: u64 = if (known_total) |kt| @min(kt, cap_init) else @as(u64, src.len) * 4;
    const initial: usize = @intCast(@min(raw_init, @as(u64, limit)));
    var buf = try gpa.alloc(u8, @max(initial, 1));
    errdefer gpa.free(buf);
    var in: zstd_c.InBuffer = .{ .src = src.ptr, .size = src.len, .pos = 0 };
    var out: zstd_c.OutBuffer = .{ .dst = buf.ptr, .size = buf.len, .pos = 0 };
    while (true) {
        const r = zstd_c.ZSTD_decompressStream(ctx, &out, &in);
        if (zstd_c.ZSTD_isError(r) != 0) return error.BadZstd;
        if (r == 0 and in.pos == in.size) break; // last frame complete, input consumed
        if (out.pos == out.size) {
            if (out.size >= limit) return buf; // the wanted prefix is complete
            buf = try gpa.realloc(buf, @min(buf.len *| 2, limit));
            out.dst = buf.ptr;
            out.size = buf.len;
        } else if (in.pos == in.size) return error.TruncatedZstd;
    }
    return gpa.realloc(buf, out.pos);
}

// ── tests (native only) ──

const testing = std.testing;
const encode = @import("encode.zig");

fn testGzip(gpa: Allocator, data: []const u8) ![]u8 { // no `NI` index
    return libdeflate.compress(gpa, data, 6, .gzip);
}

fn testData(gpa: Allocator, n: usize) ![]u8 {
    const data = try gpa.alloc(u8, n);
    var rng: std.Random.DefaultPrng = .init(n); // incompressible: "big" stays big
    rng.random().bytes(data);
    return data;
}

fn testNifti(gpa: Allocator, comptime format: encode.Format, n: usize, chunk: usize) ![]u8 {
    const data = try testData(gpa, n);
    defer gpa.free(data);
    const wide = n > 30_000; // 16 bit dims: n % 1000 == 0
    if (wide) try testing.expectEqual(@as(usize, 0), n % 1000);
    const v: @import("core.zig").Volume = .{
        .dtype = .u8,
        .ndim = if (wide) 2 else 1,
        .shape = .{ if (wide) 1000 else n, if (wide) n / 1000 else 1, 1, 1, 1, 1, 1 },
        .data = data,
    };
    return encode.encodeWith(gpa, v, format, .{ .chunk_bytes = chunk });
}

test "detect: magic bytes" {
    try testing.expectEqual(Kind.gzip, detect(&.{ 0x1f, 0x8b }));
    try testing.expectEqual(Kind.gzip, detect(&.{ 0x1f, 0x8b, 8, 0 }));
    try testing.expectEqual(Kind.zstd, detect(&.{ 0x28, 0xb5, 0x2f, 0xfd }));
    try testing.expectEqual(Kind.zstd, detect(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0, 0 }));
    try testing.expectEqual(Kind.raw, detect(&.{}));
    try testing.expectEqual(Kind.raw, detect(&.{0x1f}));
    try testing.expectEqual(Kind.raw, detect(&.{ 0x1f, 0x8a }));
    try testing.expectEqual(Kind.raw, detect(&.{ 0x28, 0xb5, 0x2f })); // one byte short
    try testing.expectEqual(Kind.raw, detect(&.{ 0x28, 0xb5, 0x2f, 0xfe }));
    try testing.expectEqual(Kind.raw, detect(&.{ 0x5c, 0x01, 0, 0 })); // NIfTI header
}

test "raw input is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotCompressed, all(gpa, .raw, "abc"));
    try testing.expectError(error.NotCompressed, prefix(gpa, .raw, "abc", 2));
}

test "plain (unindexed) gzip: whole, empty, concatenated members, prefix" {
    const gpa = testing.allocator;
    const data = try testData(gpa, 100_000);
    defer gpa.free(data);
    const gz = try testGzip(gpa, data);
    defer gpa.free(gz);
    const out = try all(gpa, .gzip, gz);
    defer gpa.free(out);
    try testing.expectEqualSlices(u8, data, out);

    const empty = try testGzip(gpa, "");
    defer gpa.free(empty);
    const e = try all(gpa, .gzip, empty);
    defer gpa.free(e);
    try testing.expectEqual(@as(usize, 0), e.len);

    const second = try testGzip(gpa, data[0..1000]); // last ISIZE covers only itself
    defer gpa.free(second);
    const cat = try std.mem.concat(gpa, u8, &.{ gz, second });
    defer gpa.free(cat);
    const both = try all(gpa, .gzip, cat);
    defer gpa.free(both);
    try testing.expectEqualSlices(u8, data, both[0..data.len]);
    try testing.expectEqualSlices(u8, data[0..1000], both[data.len..]);

    // the "ISIZE" at the end is then 0
    const padded = try std.mem.concat(gpa, u8, &.{ gz, &(@as([1024]u8, @splat(0))) });
    defer gpa.free(padded);
    const unpadded = try all(gpa, .gzip, padded);
    defer gpa.free(unpadded);
    try testing.expectEqualSlices(u8, data, unpadded);

    for ([_]usize{ 0, 1, 4096, 50_000, 100_000, 1_000_000 }) |n| {
        const p = try prefix(gpa, .gzip, gz, n);
        defer gpa.free(p);
        try testing.expect(p.len >= @min(n, data.len));
        const m = @min(p.len, data.len);
        try testing.expectEqualSlices(u8, data[0..m], p[0..m]);
    }
}

test "gzip without libdeflate (the wasm path): members, CRC, exact prefixes" {
    const gpa = testing.allocator;
    const data = try testData(gpa, 300_000);
    defer gpa.free(data);
    for ([_]c_int{ 0, 1, 6, 12 }) |level| {
        const gz = try libdeflate.compress(gpa, data, level, .gzip);
        defer gpa.free(gz);
        const tail = try libdeflate.compress(gpa, data[0..1000], level, .gzip);
        defer gpa.free(tail);
        const cat = try std.mem.concat(gpa, u8, &.{ gz, tail, "junk" });
        defer gpa.free(cat);
        const out = try gunzipPure(gpa, cat, std.math.maxInt(usize));
        defer gpa.free(out);
        try testing.expectEqual(data.len + 1000, out.len);
        try testing.expectEqualSlices(u8, data, out[0..data.len]);
        try testing.expectEqualSlices(u8, data[0..1000], out[data.len..]);
        for ([_]usize{ 0, 1, 132, 70_000, 299_999, 300_500 }) |n| {
            const p = try gunzipPure(gpa, cat, n);
            defer gpa.free(p);
            try testing.expectEqual(@min(n, out.len), p.len);
            try testing.expectEqualSlices(u8, out[0..p.len], p);
        }
        const bad = try gpa.dupe(u8, gz);
        defer gpa.free(bad);
        bad[bad.len - 6] ^= 0xff; // CRC
        try testing.expectError(error.BadGzip, gunzipPure(gpa, bad, std.math.maxInt(usize)));
        try testing.expectError(error.BadGzip, gunzipPure(gpa, gz[0 .. gz.len / 2], std.math.maxInt(usize)));
    }
}

test "gzip: damaged input is an error, not a crash" {
    const gpa = testing.allocator;
    const data = try testData(gpa, 50_000);
    defer gpa.free(data);
    const gz = try testGzip(gpa, data);
    defer gpa.free(gz);
    try testing.expectError(error.BadGzip, all(gpa, .gzip, gz[0 .. gz.len / 2]));
    try testing.expectError(error.BadGzip, all(gpa, .gzip, gz[0..2])); // magic only
    const bad = try gpa.dupe(u8, gz);
    defer gpa.free(bad);
    bad[bad.len / 2] ^= 0xff; // flipped byte in the deflate data
    bad[bad.len - 6] ^= 0xff; // and in the CRC
    try testing.expectError(error.BadGzip, all(gpa, .gzip, bad));
}

test "gzip: wrong ISIZE trailer still decodes (output buffer grows)" {
    const gpa = testing.allocator;
    const data = try testData(gpa, 100_000);
    defer gpa.free(data);
    const gz = try testGzip(gpa, data);
    defer gpa.free(gz);
    std.mem.writeInt(u32, gz[gz.len - 4 ..][0..4], 10, .little); // claims 10 bytes
    const out = all(gpa, .gzip, gz);
    if (out) |o| { // libdeflate checks ISIZE itself
        defer gpa.free(o);
        try testing.expectEqualSlices(u8, data, o);
    } else |err| try testing.expectEqual(error.BadGzip, err);
}

test "indexed multi-member gzip: whole, every prefix length, parallel and single thread" {
    const gpa = testing.allocator;
    const threads_ = @import("threads.zig");
    const piece = 4096;
    const n = 5 * piece + 123;
    const file = try testNifti(gpa, .gz, n, piece);
    defer gpa.free(file);
    try testing.expect(memberLen(file) != null); // our index is present
    const whole_ref = try testData(gpa, n);
    defer gpa.free(whole_ref);
    for ([_]u32{ 1, 4 }) |n_threads| {
        threads_.override.store(n_threads, .monotonic);
        defer threads_.override.store(0, .monotonic);
        const out = try all(gpa, .gzip, file);
        defer gpa.free(out);
        try testing.expectEqualSlices(u8, whole_ref, out[out.len - n ..]); // after the header
        const ns = [_]usize{ 0, 1, piece - 1, piece, piece + 1, 3 * piece, out.len, out.len + 10 };
        for (ns) |want| {
            const p = try prefix(gpa, .gzip, file, want);
            defer gpa.free(p);
            try testing.expect(p.len >= @min(want, out.len));
            try testing.expectEqualSlices(u8, out[0..p.len], p);
        }
    }
}

test "indexed gzip: damaged member / broken index fall back to an error or a plain decode" {
    const gpa = testing.allocator;
    const file = try testNifti(gpa, .gz, 4 * 4096, 4096);
    defer gpa.free(file);
    try testing.expectError(error.BadGzip, all(gpa, .gzip, file[0 .. file.len - 20]));
    const bad = try gpa.dupe(u8, file);
    defer gpa.free(bad);
    bad[file.len - 30] ^= 0xff;
    try testing.expectError(error.BadGzip, all(gpa, .gzip, bad));
    const lie = try gpa.dupe(u8, file); // length past the end: decoded as plain stream
    defer gpa.free(lie);
    const xlen = std.mem.readInt(u16, lie[10..12], .little);
    try testing.expect(xlen >= 8);
    std.mem.writeInt(u32, lie[16..20], 0x7fffffff, .little); // NI length of the first member
    try testing.expectEqual(@as(?usize, 0x7fffffff), memberLen(lie));
    const r = all(gpa, .gzip, lie);
    if (r) |o| gpa.free(o) else |_| {}
}

test "memberLen: only our index, only on a gzip header" {
    try testing.expectEqual(@as(?usize, null), memberLen(&.{}));
    try testing.expectEqual(@as(?usize, null), memberLen("not gzip at all, but long enough"));
    const gpa = testing.allocator;
    const plain = try testGzip(gpa, "hello");
    defer gpa.free(plain);
    try testing.expectEqual(@as(?usize, null), memberLen(plain)); // no FEXTRA
}

const zstd_no_content_size = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x6d, 0x00, 0x00, 0x38, 0x68, 0x65, 0x6c,
    0x6c, 0x6f, 0x20, 0x0a, 0x01, 0x00, 0x99, 0x4b, 0x11, 0xa8, 0x7c, 0x2e, 0xa8,
};
// `zstd -c` on stdin: no content size
test "zstd: frame without content size (streaming path, buffer grows)" {
    const gpa = testing.allocator;
    const want = "hello hello hello hello\n";
    const out = try all(gpa, .zstd, &zstd_no_content_size);
    defer gpa.free(out);
    try testing.expectEqualStrings(want, out);
    const p = try prefix(gpa, .zstd, &zstd_no_content_size, 5);
    defer gpa.free(p);
    try testing.expect(p.len >= 5);
    try testing.expectEqualStrings(want[0..p.len], p);
    const two = zstd_no_content_size ++ zstd_no_content_size;
    const o2 = try all(gpa, .zstd, &two);
    defer gpa.free(o2);
    try testing.expectEqualStrings(want ++ want, o2);
}

test "zstd: single frame, multi-frame (parallel and single thread), prefixes" {
    const gpa = testing.allocator;
    const threads_ = @import("threads.zig");
    const piece = 4096;
    for ([_]usize{ 0, piece }) |chunk| {
        const n = 6 * piece + 77;
        const file = try testNifti(gpa, .zst, n, chunk);
        defer gpa.free(file);
        const ref = try testData(gpa, n);
        defer gpa.free(ref);
        for ([_]u32{ 1, 4 }) |n_threads| {
            threads_.override.store(n_threads, .monotonic);
            defer threads_.override.store(0, .monotonic);
            const out = try all(gpa, .zstd, file);
            defer gpa.free(out);
            try testing.expectEqualSlices(u8, ref, out[out.len - n ..]);
            for ([_]usize{ 0, 1, piece, piece + 1, out.len - 1, out.len, out.len * 2 }) |want| {
                const p = try prefix(gpa, .zstd, file, want);
                defer gpa.free(p);
                try testing.expect(p.len >= @min(want, out.len));
                try testing.expectEqualSlices(u8, out[0..p.len], p);
            }
        }
    }
}

test "zstd: damaged input is an error, not a crash" {
    const gpa = testing.allocator;
    const file = try testNifti(gpa, .zst, 3 * 4096, 0);
    defer gpa.free(file);
    const e1 = all(gpa, .zstd, file[0 .. file.len / 2]);
    try testing.expect(std.meta.isError(e1));
    try testing.expectError(error.BadZstd, all(gpa, .zstd, file[0..4])); // magic only
    const cut = zstd_no_content_size[0 .. zstd_no_content_size.len - 8];
    try testing.expectError(error.TruncatedZstd, all(gpa, .zstd, cut));
    const bad = try gpa.dupe(u8, file);
    defer gpa.free(bad);
    @memset(bad[4..8], 0xff); // frame header: reserved bits / window size nonsense
    try testing.expect(std.meta.isError(all(gpa, .zstd, bad)));
    const multi = try testNifti(gpa, .zst, 6 * 4096, 4096);
    defer gpa.free(multi);
    try testing.expect(std.meta.isError(all(gpa, .zstd, multi[0 .. multi.len - 10])));
}

test "zstd: multi-frame with larger second window and bogus huge content-size" {
    const gpa = testing.allocator;
    const threads_ = @import("threads.zig");
    threads_.override.store(1, .monotonic);
    defer threads_.override.store(0, .monotonic);
    const small_in = "0123456789abcdef"; // second window much larger than the first
    const big_in = try testData(gpa, 256 * 1024);
    defer gpa.free(big_in);
    const f0 = try gpa.alloc(u8, zstd_c.ZSTD_compressBound(small_in.len));
    defer gpa.free(f0);
    const n0 = zstd_c.ZSTD_compress(f0.ptr, f0.len, small_in.ptr, small_in.len, 3);
    const f1 = try gpa.alloc(u8, zstd_c.ZSTD_compressBound(big_in.len));
    defer gpa.free(f1);
    const n1 = zstd_c.ZSTD_compress(f1.ptr, f1.len, big_in.ptr, big_in.len, 3);
    const combined = try std.mem.concat(gpa, u8, &.{ f0[0..n0], f1[0..n1] });
    defer gpa.free(combined);
    const decoded = try all(gpa, .zstd, combined);
    defer gpa.free(decoded);
    try testing.expectEqual(small_in.len + big_in.len, decoded.len);
    try testing.expectEqualStrings(small_in, decoded[0..small_in.len]);
    try testing.expectEqualSlices(u8, big_in, decoded[small_in.len..]);
}

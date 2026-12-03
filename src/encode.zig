const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("core.zig");
const nifti = @import("nifti.zig");
const threads = @import("threads.zig");
const decompress = @import("decompress.zig");

pub const Format = enum {
    nii,
    gz,
    zst,

    pub fn fromPath(path: []const u8) ?Format {
        if (std.mem.endsWith(u8, path, ".nii.gz")) return .gz;
        if (std.mem.endsWith(u8, path, ".nii.zst")) return .zst;
        if (std.mem.endsWith(u8, path, ".nii")) return .nii;
        return null;
    }
};

const libdeflate = @import("vendor.zig").libdeflate;
const zstd_c = @import("vendor.zig").zstd;

pub const Error = nifti.SerializeError || Allocator.Error ||
    error{ GzipCompressFailed, ZstdCompressFailed };

pub const Options = struct {
    level: ?u8 = null, // zstd (default 3) or gzip 1-12 (default 6)
    comment: []const u8 = "", // NIfTI aux_file, cut at 24 bytes
    version: nifti.Version = .v1,
    // independent gzip members / zstd frames of this many input bytes, so niio can decode in
    // parallel (~0.1-1% larger). Null = auto (~1 MiB, at most 64 pieces) from 2 MiB on, 0 = one stream
    chunk_bytes: ?usize = null,
};

const min_chunked_bytes = 2 << 20;
// the `NI` member length and ISIZE must fit in u32
const max_gzip_chunk = 1 << 30;

fn chunkSize(raw_len: usize, chunk_bytes: ?usize, gz: bool) usize {
    if (chunk_bytes) |c| {
        if (c == 0) return raw_len;
        return if (gz) @min(c, max_gzip_chunk) else c;
    }
    if (raw_len < min_chunked_bytes) return raw_len;
    const pieces = @min(raw_len >> 20, 64);
    const sz = (raw_len + pieces - 1) / pieces;
    return if (gz) @min(sz, max_gzip_chunk) else sz;
}

pub fn encodeWith(gpa: Allocator, vol: core.Volume, format: Format, opt: Options) Error![]u8 {
    const sopt: nifti.SerializeOptions = .{ .version = opt.version, .comment = opt.comment };
    const raw = try nifti.serializeWith(gpa, vol, sopt);
    if (format == .nii) return raw;
    defer gpa.free(raw);
    const gz = format == .gz;
    const level: u8 = opt.level orelse if (gz) 6 else 3;
    const chunk = chunkSize(raw.len, opt.chunk_bytes, gz);
    if (chunk >= raw.len) return if (gz) gzip(gpa, raw, level) else zstd(gpa, raw, level);
    return compressChunked(gpa, raw, chunk, gz, level);
}

const Chunk = struct { src: []const u8, out: []u8 = &.{} };

const ChunkJob = struct { list: []Chunk, gpa: Allocator, level: u8, gz: bool };

fn compressChunk(job: ChunkJob, i: usize) Error!void {
    const p = &job.list[i];
    if (!job.gz) {
        p.out = try zstd(job.gpa, p.src, job.level);
        return;
    }
    const comp = libdeflate.libdeflate_alloc_compressor(@min(job.level, 12)) orelse
        return error.OutOfMemory;
    defer libdeflate.libdeflate_free_compressor(comp);
    const head = 10 + 2 + 8;
    const bound = libdeflate.libdeflate_deflate_compress_bound(comp, p.src.len);
    const buf = try job.gpa.alloc(u8, head + bound + 8);
    errdefer job.gpa.free(buf);
    const n = libdeflate.libdeflate_deflate_compress(comp, p.src.ptr, p.src.len, buf[head..].ptr, bound);
    if (n == 0) return error.GzipCompressFailed;
    const total = head + n + 8;
    const total_u32 = std.math.cast(u32, total) orelse return error.GzipCompressFailed;
    // magic, deflate, FEXTRA, mtime 0, XFL 0, OS unknown; "NI" = member length (see decompress.zig)
    @memcpy(buf[0..10], &[10]u8{ 0x1f, 0x8b, 8, 4, 0, 0, 0, 0, 0, 255 });
    std.mem.writeInt(u16, buf[10..12], 8, .little);
    @memcpy(buf[12..14], decompress.gzip_index_id);
    std.mem.writeInt(u16, buf[14..16], 4, .little);
    std.mem.writeInt(u32, buf[16..20], total_u32, .little);
    const crc = libdeflate.libdeflate_crc32(0, p.src.ptr, p.src.len);
    std.mem.writeInt(u32, buf[head + n ..][0..4], crc, .little);
    std.mem.writeInt(u32, buf[head + n + 4 ..][0..4], @truncate(p.src.len), .little);
    p.out = try job.gpa.realloc(buf, total);
}

fn compressChunked(gpa: Allocator, raw: []const u8, chunk: usize, gz: bool, level: u8) Error![]u8 {
    const n = (raw.len + chunk - 1) / chunk;
    const list = try gpa.alloc(Chunk, n);
    defer gpa.free(list);
    for (list, 0..) |*p, i| {
        const src = raw[i * chunk ..][0..@min(chunk, raw.len - i * chunk)];
        p.* = .{ .src = src };
    }
    defer for (list) |p| gpa.free(p.out);
    var locked: threads.LockedAllocator = .{ .parent = gpa };
    const job: ChunkJob = .{ .list = list, .gpa = locked.allocator(), .level = level, .gz = gz };
    try threads.forEach(n, job, compressChunk);
    var total: usize = 0;
    for (list) |p| total += p.out.len;
    const out = try gpa.alloc(u8, total);
    var off: usize = 0;
    for (list) |p| {
        @memcpy(out[off..][0..p.out.len], p.out);
        off += p.out.len;
    }
    return out;
}

fn zstd(gpa: Allocator, raw: []const u8, level: u8) Error![]u8 {
    const buf = try gpa.alloc(u8, zstd_c.ZSTD_compressBound(raw.len));
    errdefer gpa.free(buf);
    const n = zstd_c.ZSTD_compress(buf.ptr, buf.len, raw.ptr, raw.len, level);
    if (zstd_c.ZSTD_isError(n) != 0) return error.ZstdCompressFailed;
    return gpa.realloc(buf, n);
}

fn gzip(gpa: Allocator, raw: []const u8, level: u8) Error![]u8 {
    return libdeflate.compress(gpa, raw, @min(level, 12), .gzip) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.CompressFailed => error.GzipCompressFailed,
    };
}

test "multi-member gzip and multi-frame zstd roundtrip, parallel and single thread" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 5 * (1 << 20) + 1024 * 3); // 1024 x (5 * 1024 + 3)
    defer gpa.free(data);
    for (data, 0..) |*b, i| b.* = @truncate((i >> 5) *% 2654435761 >> 13);
    const v: core.Volume = .{
        .dtype = .u8,
        .ndim = 2,
        .shape = .{ 1024, 5 * 1024 + 3, 1, 1, 1, 1, 1 },
        .data = data,
    };
    for ([_]Format{ .gz, .zst }) |f| {
        const multi = try encodeWith(gpa, v, f, .{ .chunk_bytes = 1 << 20 });
        defer gpa.free(multi);
        const single = try encodeWith(gpa, v, f, .{ .chunk_bytes = 0 });
        defer gpa.free(single);
        for ([_]u32{ 1, 4 }) |n_threads| {
            threads.override.store(n_threads, .monotonic);
            defer threads.override.store(0, .monotonic);
            const l = try @import("load.zig").load(gpa, multi);
            defer l.deinit(gpa);
            try std.testing.expectEqualSlices(u8, data, l.volume.data);
        }
        try std.testing.expect(single.len <= multi.len + 64);
    }
}

test "chunk boundaries: sizes around multiples of the piece size roundtrip" {
    const gpa = std.testing.allocator;
    const piece = 4096;
    for ([_]usize{ 1, piece - 1, piece, piece + 1, 2 * piece, 3 * piece + 17, 7 * piece }) |n| {
        const data = try gpa.alloc(u8, n);
        defer gpa.free(data);
        for (data, 0..) |*b, i| b.* = @truncate(i *% 2654435761 >> 11);
        const v: core.Volume = .{
            .dtype = .u8,
            .ndim = 1,
            .shape = .{ n, 1, 1, 1, 1, 1, 1 },
            .data = data,
        };
        for ([_]Format{ .gz, .zst }) |f| {
            const enc = try encodeWith(gpa, v, f, .{ .chunk_bytes = piece });
            defer gpa.free(enc);
            for ([_]u32{ 1, 4 }) |n_threads| {
                threads.override.store(n_threads, .monotonic);
                defer threads.override.store(0, .monotonic);
                const l = try @import("load.zig").load(gpa, enc);
                defer l.deinit(gpa);
                try std.testing.expectEqualSlices(u8, data, l.volume.data);
            }
        }
    }
}

test "gzip and zstd roundtrip" {
    const gpa = std.testing.allocator;
    var data: [4 * 4 * 4 * 2]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i / 3);
    const v: core.Volume = .{
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ 4, 4, 4, 1, 1, 1, 1 },
        .data = &data,
    };
    for ([_]Format{ .nii, .gz, .zst }) |f| {
        const bytes = try encodeWith(gpa, v, f, .{});
        defer gpa.free(bytes);
        const l = try @import("load.zig").load(gpa, bytes);
        defer l.deinit(gpa);
        try std.testing.expectEqualSlices(u8, &data, l.volume.data);
    }
}

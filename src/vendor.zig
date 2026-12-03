// the vendored C libraries; encoder symbols are lazily analysed, so wasm (zstd decoder only) builds
const std = @import("std");

pub const zstd = struct {
    pub const DCtx = opaque {};
    pub const InBuffer = extern struct { src: ?[*]const u8, size: usize, pos: usize };
    pub const OutBuffer = extern struct { dst: ?[*]u8, size: usize, pos: usize };
    pub const content_size_error = std.math.maxInt(u64) - 1; // ZSTD_CONTENTSIZE_UNKNOWN is maxInt(u64)

    pub extern fn ZSTD_isError(code: usize) c_uint;

    pub extern fn ZSTD_estimateDStreamSize_fromFrame(src: [*]const u8, n: usize) usize;
    pub extern fn ZSTD_initStaticDCtx(workspace: *anyopaque, size: usize) ?*DCtx;
    pub extern fn ZSTD_decompressStream(ctx: *DCtx, out: *OutBuffer, in: *InBuffer) usize;
    pub extern fn ZSTD_findFrameCompressedSize(src: [*]const u8, n: usize) usize;
    pub extern fn ZSTD_getFrameContentSize(src: [*]const u8, n: usize) u64;
    pub extern fn ZSTD_decompress(dst: [*]u8, cap: usize, src: [*]const u8, n: usize) usize;

    pub extern fn ZSTD_compressBound(n: usize) usize; // native only
    pub extern fn ZSTD_compress(dst: [*]u8, cap: usize, src: [*]const u8, n: usize, level: c_int) usize;
};

pub const libdeflate = struct { // native only
    pub const Compressor = opaque {};
    pub const Decompressor = opaque {};

    pub const Result = enum(c_int) {
        success = 0,
        bad_data = 1,
        short_output = 2,
        insufficient_space = 3,
        _,
    };

    pub extern fn libdeflate_alloc_compressor(level: c_int) ?*Compressor;
    pub extern fn libdeflate_free_compressor(c: *Compressor) void;
    pub extern fn libdeflate_gzip_compress_bound(c: *Compressor, n: usize) usize;
    pub extern fn libdeflate_gzip_compress(c: *Compressor, in: [*]const u8, n: usize, out: [*]u8, avail: usize) usize;
    pub extern fn libdeflate_deflate_compress_bound(c: *Compressor, n: usize) usize;
    pub extern fn libdeflate_deflate_compress(
        c: *Compressor,
        in: [*]const u8,
        n: usize,
        out: [*]u8,
        avail: usize,
    ) usize;

    pub extern fn libdeflate_alloc_decompressor() ?*Decompressor;
    pub extern fn libdeflate_free_decompressor(d: *Decompressor) void;
    pub extern fn libdeflate_deflate_decompress(
        d: *Decompressor,
        in: [*]const u8,
        n: usize,
        out: [*]u8,
        avail: usize,
        actual: ?*usize,
    ) Result;
    pub extern fn libdeflate_gzip_decompress(
        d: *Decompressor,
        in: [*]const u8,
        n: usize,
        out: [*]u8,
        avail: usize,
        actual: ?*usize,
    ) Result;
    pub extern fn libdeflate_gzip_decompress_ex(
        d: *Decompressor,
        in: [*]const u8,
        n: usize,
        out: [*]u8,
        avail: usize,
        actual_in: *usize,
        actual_out: *usize,
    ) Result;

    pub extern fn libdeflate_crc32(crc: u32, buf: [*]const u8, n: usize) u32;

    pub fn compress(gpa: std.mem.Allocator, data: []const u8, level: c_int, format: enum { gzip, deflate }) ![]u8 {
        const c = libdeflate_alloc_compressor(level) orelse return error.OutOfMemory;
        defer libdeflate_free_compressor(c);
        const bound = switch (format) {
            .gzip => libdeflate_gzip_compress_bound(c, data.len),
            .deflate => libdeflate_deflate_compress_bound(c, data.len),
        };
        const buf = try gpa.alloc(u8, bound);
        errdefer gpa.free(buf);
        const n = switch (format) {
            .gzip => libdeflate_gzip_compress(c, data.ptr, data.len, buf.ptr, buf.len),
            .deflate => libdeflate_deflate_compress(c, data.ptr, data.len, buf.ptr, buf.len),
        };
        if (n == 0) return error.CompressFailed;
        return gpa.realloc(buf, n);
    }
};

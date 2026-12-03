// native pixel data (zero-copy) and encapsulated codecs; unsupported formats are errors, not guesses
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const threads = if (builtin.os.tag != .freestanding) @import("../threads.zig") else struct {};
const Allocator = std.mem.Allocator;
const Image = @import("parse.zig").Image;
const full_codecs = @import("build_options").full_codecs; // core builds leave out JPEG-LS and J2K
const jpeg = @import("jpeg.zig");
const jpeg2000 = @import("jpeg2000.zig");
const jpeg_ls = @import("jpeg_ls.zig");

pub const Error = error{
    UnsupportedTransferSyntax,
    UnsupportedPixelFormat,
    BadPixelData,
} || Allocator.Error;

pub fn isRgb(img: *const Image) bool { // YBR_RCT / ICT are undone by the J2K decoder
    if (img.samples != 3 or img.bits_alloc != 8) return false;
    const p = img.photometric;
    return isYbr(img) or std.mem.eql(u8, p, "RGB") or std.mem.eql(u8, p, "YBR_RCT") or
        std.mem.eql(u8, p, "YBR_ICT");
}

fn isYbr(img: *const Image) bool {
    const p = img.photometric;
    return std.mem.eql(u8, p, "YBR_FULL") or std.mem.eql(u8, p, "YBR_FULL_422");
}

fn interleave(src: []const u8, dst: []u8) void { // planar -> interleaved, one frame
    const n = dst.len / 3;
    for (0..n) |i| for (0..3) |c| {
        dst[i * 3 + c] = src[c * n + i];
    };
}

fn unpackYbr422(src: []const u8, rows: u32, cols: u32, dst: []u8) void { // Y1 Y2 Cb Cr -> 4:4:4
    const pairs = (@as(usize, cols) + 1) / 2;
    const row_bytes = pairs * 4;
    for (0..rows) |y| {
        const srow = src[y * row_bytes ..][0..row_bytes];
        const drow = dst[y * cols * 3 ..][0 .. cols * 3];
        for (0..pairs) |p| {
            const y1 = srow[p * 4];
            const y2 = srow[p * 4 + 1];
            const cb = srow[p * 4 + 2];
            const cr = srow[p * 4 + 3];
            const x = p * 2;
            drow[x * 3] = y1;
            drow[x * 3 + 1] = cb;
            drow[x * 3 + 2] = cr;
            if (x + 1 < cols) {
                drow[(x + 1) * 3] = y2;
                drow[(x + 1) * 3 + 1] = cb;
                drow[(x + 1) * 3 + 2] = cr;
            }
        }
    }
}

fn ybrToRgb(buf: []u8) void { // JFIF YBR_FULL (BT.601 full range), in place
    var i: usize = 0;
    while (i + 3 <= buf.len) : (i += 3) {
        const y: f32 = @floatFromInt(buf[i]);
        const cb: f32 = @as(f32, @floatFromInt(buf[i + 1])) - 128;
        const cr: f32 = @as(f32, @floatFromInt(buf[i + 2])) - 128;
        buf[i] = clamp8(y + 1.402 * cr);
        buf[i + 1] = clamp8(y - 0.344136 * cb - 0.714136 * cr);
        buf[i + 2] = clamp8(y + 1.772 * cb);
    }
}

fn clamp8(v: f32) u8 {
    return @import("../core.zig").satInt(u8, @round(v));
}

pub fn bytesPerSample(img: *const Image) usize {
    return (@as(usize, img.bits_alloc) + 7) / 8; // u16 from the file: 0xFFFF + 7 must not overflow
}

pub fn frameBytes(img: *const Image) usize {
    return @as(usize, img.rows) * img.cols * img.samples * bytesPerSample(img);
}

fn checkedFrameBytes(img: *const Image) Error!usize {
    const factors = .{ @as(usize, img.rows) * img.cols, img.samples, bytesPerSample(img) };
    return core.mulAll(usize, factors) orelse Error.OutOfMemory;
}

pub const Frames = struct { // `owned` set if decoded
    bytes: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(f: Frames, gpa: Allocator) void {
        if (f.owned) |o| gpa.free(o);
    }
};

fn toPixelError(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => error.UnsupportedPixelFormat,
        else => error.BadPixelData,
    };
}

fn isSupportedGrayscale(img: *const Image) bool {
    if (img.samples != 1) return false;
    return switch (img.bits_alloc) {
        8, 16, 32 => true,
        64 => img.float_pixels,
        else => false,
    };
}

// false if the caller already runs images in parallel
pub fn decode(gpa: Allocator, img: *const Image, parallel: bool) Error!Frames {
    const f = try decodeRaw(gpa, img, parallel);
    if (f.owned) |out| if (isRgb(img) and isYbr(img)) ybrToRgb(out);
    return f;
}

// YBR input always comes back owned
fn decodeRaw(gpa: Allocator, img: *const Image, parallel: bool) Error!Frames {
    // PALETTE COLOR: indices kept, as dcm2niix
    const bits1 = img.bits_alloc == 1 and img.samples == 1 and !img.pixel_encapsulated;
    if (!isRgb(img) and !bits1 and !isSupportedGrayscale(img)) return Error.UnsupportedPixelFormat;
    if (bits1) { // unpack to one byte (0 or 1) per voxel
        const fb = try checkedFrameBytes(img);
        const n = std.math.mul(usize, fb, img.n_frames) catch return Error.OutOfMemory;
        if (img.pixel.len < (n + 7) / 8) return Error.BadPixelData;
        const out = try gpa.alloc(u8, n);
        for (out, 0..) |*o, i| o.* = (img.pixel[i >> 3] >> @intCast(i & 7)) & 1;
        return .{ .bytes = out, .owned = out };
    }
    const fb = try checkedFrameBytes(img);
    const total = std.math.mul(usize, fb, img.n_frames) catch return Error.OutOfMemory;
    if (!img.pixel_encapsulated) {
        if (isRgb(img) and std.mem.eql(u8, img.photometric, "YBR_FULL_422")) {
            if (img.planar != 0) return Error.UnsupportedPixelFormat;
            const src_fb = ((@as(usize, img.cols) + 1) / 2) * 4 * img.rows;
            const src_total = core.mulAll(usize, .{ src_fb, img.n_frames }) orelse
                return Error.OutOfMemory;
            if (img.pixel.len < src_total) return Error.BadPixelData;
            const out = try gpa.alloc(u8, total);
            errdefer gpa.free(out);
            for (0..img.n_frames) |k| {
                unpackYbr422(img.pixel[k * src_fb ..][0..src_fb], img.rows, img.cols, out[k * fb ..][0..fb]);
            }
            return .{ .bytes = out, .owned = out };
        }
        if (img.pixel.len < total) return Error.BadPixelData;
        if (!isRgb(img) or (img.planar == 0 and !isYbr(img))) {
            return .{ .bytes = img.pixel[0..total] }; // zero-copy
        }
        const out = try gpa.alloc(u8, total);
        errdefer gpa.free(out);
        for (0..img.n_frames) |k| {
            const src = img.pixel[k * fb ..][0..fb];
            const dst = out[k * fb ..][0..fb];
            if (img.planar == 1) interleave(src, dst) else @memcpy(dst, src);
        }
        return .{ .bytes = out, .owned = out };
    }
    switch (img.transfer_syntax) {
        .rle, .jpeg_lossless, .jpeg_baseline => {},
        .jpeg2000, .jpeg_ls => if (!full_codecs) return Error.UnsupportedTransferSyntax,
        else => return Error.UnsupportedTransferSyntax,
    }
    if (img.transfer_syntax != .rle and bytesPerSample(img) > 2) return Error.UnsupportedPixelFormat;

    var table = try FragmentTable.init(gpa, img);
    defer table.deinit(gpa);
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);
    if (comptime builtin.os.tag != .freestanding) {
        // one fragment per frame: zero-copy
        if (parallel and img.n_frames >= 4 and table.frags.items.len == img.n_frames) {
            const job: FrameJob = .{
                .gpa = gpa,
                .img = img,
                .frags = table.frags.items,
                .out = out,
                .fb = fb,
            };
            try threads.forEach(img.n_frames, &job, FrameJob.run);
            return .{ .bytes = out, .owned = out };
        }
    }
    for (0..img.n_frames) |k| {
        try decodeFrame(gpa, img, try table.frame(gpa, k), out[k * fb ..][0..fb]);
    }
    return .{ .bytes = out, .owned = out };
}

const FrameJob = struct {
    gpa: Allocator,
    img: *const Image,
    frags: []const []const u8,
    out: []u8,
    fb: usize,

    fn run(j: *const FrameJob, k: usize) Error!void {
        try decodeFrame(j.gpa, j.img, j.frags[k], j.out[k * j.fb ..][0..j.fb]);
    }
};

fn jpegDecode(
    decoder: anytype,
    gpa: Allocator,
    img: *const Image,
    stream: []const u8,
    dst: []u8,
) Error!void {
    const bps = bytesPerSample(img);
    decoder(gpa, stream, img.rows, img.cols, bps, img.samples, dst) catch |e| return toPixelError(e);
}

fn decodeFrame(gpa: Allocator, img: *const Image, stream: []const u8, dst: []u8) Error!void {
    if (img.planar == 1 and img.transfer_syntax != .rle) return Error.UnsupportedPixelFormat;
    switch (img.transfer_syntax) {
        .rle => try rleDecode(stream, @as(usize, img.rows) * img.cols, bytesPerSample(img), img.samples, dst),
        .jpeg2000 => if (full_codecs) try jpegDecode(jpeg2000.decode, gpa, img, stream, dst) else unreachable,
        .jpeg_baseline => try jpegDecode(jpeg.baseline.decode, gpa, img, stream, dst),
        .jpeg_ls => if (full_codecs) {
            try jpegDecode(jpeg_ls.decode, gpa, img, stream, dst);
        } else unreachable,
        .jpeg_lossless => try jpegDecode(jpeg.lossless.decode, gpa, img, stream, dst),
        else => unreachable,
    }
}

fn firstFragment(px: []const u8) []const u8 { // "" if none
    var p: usize = 0;
    var item: usize = 0;
    while (px.len - p >= 8) : (item += 1) {
        const l: usize = std.mem.readInt(u32, px[p + 4 ..][0..4], .little);
        if (l > px.len - (p + 8)) return "";
        if (item == 1) return px[p + 8 ..][0..l];
        p += 8 + l;
    }
    return "";
}

fn be16(b: []const u8, at: usize) ?u16 {
    return if (b.len >= at and b.len - at >= 2) std.mem.readInt(u16, b[at..][0..2], .big) else null;
}

fn jlsNearLossy(cs: []const u8) bool { // NEAR > 0 in the first scan header
    if (cs.len < 4 or cs[0] != 0xFF or cs[1] != 0xD8) return false;
    var p: usize = 2; // after SOI
    while (jpeg.nextSegment(cs, p) catch return false) |seg| : (p = seg.next) {
        if (seg.marker == 0xDA) { // SOS: Ns, Ns x (Ci, Tmi), NEAR
            if (seg.body.len < 1) return false;
            const ns: usize = seg.body[0];
            const at = 1 + 2 * ns;
            return at < seg.body.len and seg.body[at] > 0;
        }
    }
    return false;
}

pub fn j2kIrreversible(frag: []const u8) bool { // main header only; raw codestream or JP2
    const soc = std.mem.indexOf(u8, frag, "\xFF\x4F\xFF\x51") orelse return false;
    const cs = frag[soc..];
    var n_comp: u16 = 1;
    var p: usize = 2;
    while (true) {
        const seg = (jpeg.nextSegment(cs, p) catch break) orelse break;
        p = seg.next;
        if (seg.marker == 0x90 or seg.marker == 0x93) break; // SOT / SOD: end of the main header
        switch (seg.marker) {
            0x51 => n_comp = be16(seg.body, 34) orelse 1, // SIZ: Csiz
            0x52 => if (seg.body.len >= 10 and seg.body[9] == 0) return true,
            0x53 => { // COC: Ccoc (1 or 2 bytes), Scoc, levels ... transform
                const at: usize = 5 + @as(usize, if (n_comp < 257) 1 else 2);
                if (at < seg.body.len and seg.body[at] == 0) return true;
            },
            else => {},
        }
    }
    return false;
}

// lossy by encoding, whatever the header says; J2K .91 counts unless the header says "00"
pub fn lossyMethod(img: *const Image) ?[]const u8 {
    if (!img.pixel_encapsulated) return null;
    switch (img.transfer_syntax) {
        .jpeg_baseline => return "ISO_10918_1",
        .jpeg_ls => if (jlsNearLossy(firstFragment(img.pixel))) return "ISO_14495_1",
        .jpeg2000 => {
            const may_be_lossy = std.mem.eql(u8, img.transfer_syntax_uid, "1.2.840.10008.1.2.4.91") and
                !std.mem.eql(u8, img.lossy, "00");
            if (may_be_lossy or j2kIrreversible(firstFragment(img.pixel))) return "ISO_15444_1";
        },
        else => {},
    }
    return null;
}

test "JPEG 2000 main header: 9/7 (irreversible) vs 5/3" {
    // SOC, SIZ, COD (transform byte last), SOT
    var cs = [_]u8{ 0xFF, 0x4F, 0xFF, 0x51, 0, 41 } ++ @as([34]u8, @splat(0)) ++ [_]u8{ 0, 1, 12, 1, 1 } ++
        [_]u8{ 0xFF, 0x52, 0, 12, 0, 0, 0, 1, 0, 5, 4, 4, 0, 1 } ++ [_]u8{ 0xFF, 0x90, 0, 10 };
    try std.testing.expect(!j2kIrreversible(&cs));
    cs[cs.len - 5] = 0; // transform: 9/7
    try std.testing.expect(j2kIrreversible(&cs));
    try std.testing.expect(!j2kIrreversible(cs[0..20])); // truncated: no claim
}

const FragmentTable = struct { // item 0: basic offset table
    frags: std.ArrayList([]const u8) = .empty,
    offsets: std.ArrayList(usize) = .empty, // byte offset of each fragment item (with its header)
    bot: []const u8 = "",
    n_frames: usize,
    is_rle: bool,
    joined: std.ArrayList(u8) = .empty, // fragments of the current frame, concatenated
    scan_pos: usize = 0, // next frame boundary search position in `joined`

    fn init(gpa: Allocator, img: *const Image) Error!FragmentTable {
        var t: FragmentTable = .{ .n_frames = img.n_frames, .is_rle = img.transfer_syntax == .rle };
        errdefer t.deinit(gpa);
        var p: usize = 0;
        var first = true;
        while (img.pixel.len - p >= 8) {
            const l: usize = std.mem.readInt(u32, img.pixel[p + 4 ..][0..4], .little);
            if (l > img.pixel.len - (p + 8)) return Error.BadPixelData;
            const body = img.pixel[p + 8 ..][0..l];
            if (first) t.bot = body else {
                try t.frags.append(gpa, body);
                try t.offsets.append(gpa, p - (8 + t.bot.len));
            }
            first = false;
            p += 8 + l;
        }
        return t;
    }

    fn deinit(t: *FragmentTable, gpa: Allocator) void {
        t.frags.deinit(gpa);
        t.offsets.deinit(gpa);
        t.joined.deinit(gpa);
    }

    // frames are requested in order
    fn frame(t: *FragmentTable, gpa: Allocator, k: usize) Error![]const u8 {
        if (t.frags.items.len == t.n_frames) return t.frags.items[k]; // one fragment per frame
        if (t.n_frames == 1) { // one frame in several fragments
            if (t.frags.items.len == 1) return t.frags.items[0];
            t.joined.clearRetainingCapacity();
            for (t.frags.items) |f| try t.joined.appendSlice(gpa, f);
            return t.joined.items;
        }
        if (t.bot.len >= 4 * t.n_frames) {
            const lo = std.mem.readInt(u32, t.bot[4 * k ..][0..4], .little);
            const hi: usize = if (k + 1 < t.n_frames)
                std.mem.readInt(u32, t.bot[4 * (k + 1) ..][0..4], .little)
            else
                std.math.maxInt(usize);
            t.joined.clearRetainingCapacity();
            for (t.frags.items, t.offsets.items) |f, off| {
                if (off >= lo and off < hi) try t.joined.appendSlice(gpa, f);
            }
            return t.joined.items;
        }
        // no usable offset table: split at EOI / EOC (FF D9, impossible inside entropy data)
        if (t.is_rle or t.bot.len != 0) return Error.BadPixelData;
        if (k == 0) {
            t.joined.clearRetainingCapacity();
            for (t.frags.items) |f| try t.joined.appendSlice(gpa, f);
        }
        var start = t.scan_pos;
        // 0x00 padding after odd-length fragments
        while (start < t.joined.items.len and t.joined.items[start] == 0) start += 1;
        const marker = std.mem.indexOfPos(u8, t.joined.items, start, "\xFF\xD9");
        const end = (marker orelse return Error.BadPixelData) + 2;
        t.scan_pos = end;
        return t.joined.items[start..end];
    }
};

// PS3.5 Annex G: one segment per byte plane, sample-major, MSB first; output interleaved
pub fn rleDecode(src: []const u8, n_pixels: usize, bps: usize, samples: usize, out: []u8) Error!void {
    if (src.len < 64 or bps == 0 or samples == 0) return Error.BadPixelData;
    const stride = std.math.mul(usize, bps, samples) catch return Error.BadPixelData;
    const n_seg = std.mem.readInt(u32, src[0..4], .little);
    if (n_seg != stride or n_seg > 15) return Error.BadPixelData;
    const need = std.math.mul(usize, n_pixels, stride) catch return Error.BadPixelData;
    if (out.len < need) return Error.BadPixelData;
    for (0..n_seg) |s| {
        const start: usize = std.mem.readInt(u32, src[4 + 4 * s ..][0..4], .little);
        const end: usize = if (s + 1 < n_seg)
            std.mem.readInt(u32, src[4 + 4 * (s + 1) ..][0..4], .little)
        else
            src.len;
        if (start > end or end > src.len) return Error.BadPixelData;
        const seg = src[start..end];
        const sample = s / bps;
        const lane = sample * bps + (bps - 1 - s % bps); // byte within the (little-endian) pixel
        var i: usize = 0; // input position
        var o: usize = 0; // pixel index
        while (i < seg.len and o < n_pixels) {
            const c: i8 = @bitCast(seg[i]);
            i += 1;
            if (c >= 0) {
                const n = @as(usize, @intCast(c)) + 1;
                if (n > seg.len - i) return Error.BadPixelData;
                for (0..@min(n, n_pixels - o)) |j| {
                    out[(o + j) * stride + lane] = seg[i + j];
                }
                i += n;
                o += n;
            } else if (c != -128) {
                if (i >= seg.len) return Error.BadPixelData;
                const n = 1 - @as(isize, c);
                const v = seg[i];
                i += 1;
                for (0..@min(@as(usize, @intCast(n)), n_pixels - o)) |j| {
                    out[(o + j) * stride + lane] = v;
                }
                o += @intCast(n);
            }
        }
        if (o < n_pixels) return Error.BadPixelData;
    }
}

const RleImage = struct { img: Image, stream: []u8, expect: []u8 };

// frame k: 8 times k+1, then 24 literals
fn testRleImage(gpa: Allocator, corrupt_frame: ?usize) !RleImage {
    const n_frames = 6;
    var stream: std.ArrayList(u8) = .empty;
    errdefer stream.deinit(gpa);
    const expect = try gpa.alloc(u8, n_frames * 32);
    errdefer gpa.free(expect);
    try stream.appendSlice(gpa, &.{ 0xFE, 0xFF, 0x00, 0xE0, 0, 0, 0, 0 }); // empty offset table
    for (0..n_frames) |k| {
        var body: [92]u8 = @splat(0);
        std.mem.writeInt(u32, body[0..4], if (corrupt_frame == k) 2 else 1, .little); // #segments
        std.mem.writeInt(u32, body[4..8], 64, .little);
        body[64] = 0xF9; // replicate the next byte 1 - (-7) = 8 times
        body[65] = @intCast(k + 1);
        body[66] = 23; // 24 literal bytes follow
        for (0..24) |i| body[67 + i] = @intCast(k * 40 + i);
        for (0..8) |i| expect[k * 32 + i] = @intCast(k + 1);
        for (0..24) |i| expect[k * 32 + 8 + i] = @intCast(k * 40 + i);
        try stream.appendSlice(gpa, &.{ 0xFE, 0xFF, 0x00, 0xE0 });
        try stream.appendSlice(gpa, &std.mem.toBytes(@as(u32, body.len)));
        try stream.appendSlice(gpa, &body);
    }
    const owned = try stream.toOwnedSlice(gpa);
    const img: Image = .{
        .transfer_syntax = .rle,
        .rows = 4,
        .cols = 8,
        .bits_alloc = 8,
        .n_frames = n_frames,
        .pixel = owned,
        .pixel_encapsulated = true,
    };
    return .{ .img = img, .stream = owned, .expect = expect };
}

test "RLE multi-frame decode: threaded equals single thread equals the source" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const t = try testRleImage(gpa, null);
    defer gpa.free(t.stream);
    defer gpa.free(t.expect);
    for ([_]u32{ 1, 4 }) |n_threads| {
        @import("../threads.zig").override.store(n_threads, .monotonic);
        defer @import("../threads.zig").override.store(0, .monotonic);
        for ([_]bool{ false, true }) |parallel| {
            const f = try decode(gpa, &t.img, parallel);
            defer f.deinit(gpa);
            try std.testing.expectEqualSlices(u8, t.expect, f.bytes);
        }
    }
}

test "RLE multi-frame decode: a corrupt frame is an error, threaded or not" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const t = try testRleImage(gpa, 3);
    defer gpa.free(t.stream);
    defer gpa.free(t.expect);
    @import("../threads.zig").override.store(4, .monotonic);
    defer @import("../threads.zig").override.store(0, .monotonic);
    for ([_]bool{ false, true }) |parallel| {
        try std.testing.expectError(Error.BadPixelData, decode(gpa, &t.img, parallel));
    }
}

test "native pixel data is a zero-copy view; 1-bit segmentation is unpacked" {
    const gpa = std.testing.allocator;
    const raw = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const f = try decode(gpa, &.{ .rows = 2, .cols = 2, .bits_alloc = 16, .pixel = &raw }, false);
    defer f.deinit(gpa);
    try std.testing.expect(f.owned == null and f.bytes.ptr == &raw);
    const bits = [_]u8{0b0000_0101}; // pixels 0 and 2 set (least significant bit first)
    const seg = try decode(gpa, &.{ .rows = 2, .cols = 2, .bits_alloc = 1, .pixel = &bits }, false);
    defer seg.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 1, 0 }, seg.bytes);
    const odd: Image = .{ .rows = 2, .cols = 2, .bits_alloc = 12, .pixel = &raw };
    try std.testing.expectError(Error.UnsupportedPixelFormat, decode(gpa, &odd, false));
}

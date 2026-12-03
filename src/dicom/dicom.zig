const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const decompress = @import("../decompress.zig");
// native only
const threads = if (builtin.os.tag != .freestanding) @import("../threads.zig") else struct {};
pub const parse = @import("parse.zig");
pub const pixels = @import("pixels.zig");
pub const jpeg2000 = @import("jpeg2000.zig");
pub const jpeg_ls = @import("jpeg_ls.zig");
pub const jpeg = @import("jpeg.zig"); // baseline and lossless
pub const series = @import("series.zig");
pub const sidecar = @import("sidecar.zig");
pub const naming = @import("naming.zig");
pub const charset = @import("charset.zig");
pub const untilt = @import("untilt.zig");

pub const Result = series.Result;

const Slot = struct { unpacked: ?[]u8 = null, img: ?parse.Image = null };

// cheap probe before decompressing fully, from the first 132 bytes; true if unsure (small or
// unreadable input), false without `DICM` or a group 0002 / 0008 start (e.g. .nii.gz)
fn mayBeDicom(gpa: Allocator, kind: decompress.Kind, src: []const u8) Allocator.Error!bool {
    if (kind == .raw or src.len < 256 * 1024) return true;
    const head = decompress.prefix(gpa, kind, src, 132) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    defer gpa.free(head);
    if (head.len >= 132 and std.mem.eql(u8, head[128..132], "DICM")) return true;
    return head.len >= 2 and head[1] == 0 and (head[0] == 0x02 or head[0] == 0x08);
}

const ParseJob = struct {
    gpa: Allocator,
    files: []const []const u8,
    names: ?[]const []const u8,
    slots: []Slot,

    // non-DICOM leaves `img` null, only OOM fails
    fn run(j: *const ParseJob, i: usize) Allocator.Error!void {
        const gpa = j.gpa;
        const raw = j.files[i];
        var bytes = raw;
        var unpacked: ?[]u8 = null;
        errdefer if (unpacked) |b| gpa.free(b);
        const kind = decompress.detect(raw);
        if (kind != .raw) {
            // do not decompress e.g. a .nii.gz completely
            if (!try mayBeDicom(gpa, kind, raw)) return;
            unpacked = decompress.all(gpa, kind, raw) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            bytes = unpacked.?;
        }
        var img = parse.parse(gpa, bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (unpacked) |b| gpa.free(b);
                return;
            },
        };
        if (parse.isNonImage(&img)) {
            img.deinit(gpa);
            if (unpacked) |b| gpa.free(b);
            return;
        }
        img.file_index = @intCast(i);
        if (j.names) |n| img.file_name = n[i];
        j.slots[i].unpacked = unpacked;
        j.slots[i].img = img;
    }
};

const Files = []const []const u8;

pub const Options = struct {
    names: ?Files = null, // same order as `files`, for `%b`
    only_series: ?i32 = null, // others are neither decoded nor listed
    n_not_dicom: ?*usize = null, // counts non-DICOM / unsupported files
};

// the result owns data and names: `files` can be freed
pub fn convert(gpa: Allocator, files: Files, opt: Options) !Result {
    const slots = try gpa.alloc(Slot, files.len); // decompressed buffers must outlive `images`
    @memset(slots, .{});
    defer {
        for (slots) |*sl| {
            if (sl.unpacked) |b| gpa.free(b);
            if (sl.img) |*i| i.deinit(gpa);
        }
        gpa.free(slots);
    }
    var job: ParseJob = .{ .gpa = gpa, .files = files, .names = opt.names, .slots = slots };
    if (comptime builtin.os.tag != .freestanding) {
        try threads.forEach(files.len, &job, ParseJob.run);
    } else for (0..files.len) |i| try job.run(i);
    var images: std.ArrayList(parse.Image) = .empty;
    defer images.deinit(gpa); // images are owned by `slots`
    for (slots) |sl| {
        if (sl.img) |img| try images.append(gpa, img) else if (opt.n_not_dicom) |n| n.* += 1;
    }
    return series.assembleWith(gpa, images.items, .{ .only_series = opt.only_series });
}

// ── tests: synthetic Explicit VR LE files ──

fn el(
    list: *std.ArrayList(u8),
    gpa: Allocator,
    group: u16,
    elem: u16,
    vr: *const [2]u8,
    value: []const u8,
) !void {
    var h: [8]u8 = undefined;
    std.mem.writeInt(u16, h[0..2], group, .little);
    std.mem.writeInt(u16, h[2..4], elem, .little);
    @memcpy(h[4..6], vr);
    const long = std.mem.eql(u8, vr, "OW") or std.mem.eql(u8, vr, "OB") or
        std.mem.eql(u8, vr, "SQ");
    if (long) {
        try list.appendSlice(gpa, h[0..6]);
        try list.appendSlice(gpa, &.{ 0, 0 });
        var l: [4]u8 = undefined;
        std.mem.writeInt(u32, &l, @intCast(value.len), .little);
        try list.appendSlice(gpa, &l);
    } else {
        std.mem.writeInt(u16, h[6..8], @intCast(value.len), .little);
        try list.appendSlice(gpa, &h);
    }
    try list.appendSlice(gpa, value);
}

pub fn testSlice(gpa: Allocator, z: f64, instance: u16, fill: u16) ![]u8 {
    return testSliceWith(gpa, z, instance, fill, .{});
}

// all after the meta group deflated
pub fn testSliceDeflated(gpa: Allocator, z: f64, instance: u16, fill: u16) ![]u8 {
    const plain = try testSliceWith(gpa, z, instance, fill, .{ .transfer_syntax = "1.2.840.10008.1.2.1.99" });
    defer gpa.free(plain);
    const meta_end = 128 + 4 + 8 + 22; // preamble, "DICM", the transfer syntax element
    const body = try @import("../vendor.zig").libdeflate.compress(gpa, plain[meta_end..], 6, .deflate);
    defer gpa.free(body);
    return std.mem.concat(gpa, u8, &.{ plain[0..meta_end], body });
}

const Bits = struct { stored: u16, high: u16 }; // absent when null

fn testSliceBits(gpa: Allocator, z: f64, instance: u16, fill: u16, bits: ?Bits) ![]u8 {
    return testSliceWith(gpa, z, instance, fill, .{ .bits = bits });
}

const El = struct { // VR "SQ" holds `items`
    tag: u32,
    vr: *const [2]u8 = "SQ",
    v: []const u8 = "",
    items: []const []const El = &.{},
};

const SliceOptions = struct { // defaults: u16 MONOCHROME2, 2x3, explicit VR LE
    bits: ?Bits = null,
    rows: u16 = 2,
    cols: u16 = 3,
    bits_alloc: u16 = 16,
    signed: bool = false,
    transfer_syntax: []const u8 = "1.2.840.10008.1.2.1\x00",
    extra: []const El = &.{}, // before the pixel data, repeated tags override
    encapsulated: ?[]const u8 = null, // stored encapsulated, empty offset table
};

fn us(v: u16) [2]u8 {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    return b;
}

// `body` padded to even length
fn item(b: *std.ArrayList(u8), gpa: Allocator, body: []const u8) Allocator.Error!void {
    var h = [8]u8{ 0xFE, 0xFF, 0x00, 0xE0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, h[4..8], @intCast(body.len + body.len % 2), .little);
    try b.appendSlice(gpa, &h);
    try b.appendSlice(gpa, body);
    if (body.len % 2 == 1) try b.append(gpa, 0);
}

fn putEls(b: *std.ArrayList(u8), gpa: Allocator, els: []const El) Allocator.Error!void {
    for (els) |e| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        for (e.items) |it| {
            var inner: std.ArrayList(u8) = .empty;
            defer inner.deinit(gpa);
            try putEls(&inner, gpa, it);
            try item(&body, gpa, inner.items);
        }
        const v = if (std.mem.eql(u8, e.vr, "SQ")) body.items else e.v;
        try el(b, gpa, @intCast(e.tag >> 16), @truncate(e.tag), e.vr, v);
    }
}

fn testSliceWith(gpa: Allocator, z: f64, instance: u16, fill: u16, o: SliceOptions) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    try b.appendNTimes(gpa, 0, 128);
    try b.appendSlice(gpa, "DICM");
    try el(&b, gpa, 0x0002, 0x0010, "UI", o.transfer_syntax);
    try el(&b, gpa, 0x0008, 0x103E, "LO", "synthetic ");
    try el(&b, gpa, 0x0020, 0x000E, "UI", "1.2.3\x00");
    try el(&b, gpa, 0x0020, 0x0011, "IS", "7 ");
    var buf: [64]u8 = undefined;
    try el(&b, gpa, 0x0020, 0x0013, "IS", try std.fmt.bufPrint(&buf, "{d}", .{instance}));
    try el(&b, gpa, 0x0020, 0x0032, "DS", try std.fmt.bufPrint(&buf, "10\\20\\{d:.1}", .{z}));
    try el(&b, gpa, 0x0020, 0x0037, "DS", "1\\0\\0\\0\\1\\0");
    try el(&b, gpa, 0x0028, 0x0010, "US", &us(o.rows));
    try el(&b, gpa, 0x0028, 0x0011, "US", &us(o.cols));
    try el(&b, gpa, 0x0028, 0x0030, "DS", "2\\3");
    try el(&b, gpa, 0x0028, 0x0100, "US", &us(o.bits_alloc));
    if (o.bits) |bt| {
        try el(&b, gpa, 0x0028, 0x0101, "US", &us(bt.stored));
        try el(&b, gpa, 0x0028, 0x0102, "US", &us(bt.high));
    }
    try el(&b, gpa, 0x0028, 0x0103, "US", &us(@intFromBool(o.signed)));
    try putEls(&b, gpa, o.extra);
    if (o.encapsulated) |stream| {
        // PixelData OB, undefined length, one fragment
        try b.appendSlice(gpa, &.{ 0xE0, 0x7F, 0x10, 0x00, 'O', 'B', 0, 0, 0xFF, 0xFF, 0xFF, 0xFF });
        try item(&b, gpa, "");
        try item(&b, gpa, stream);
        try b.appendSlice(gpa, &.{ 0xFE, 0xFF, 0xDD, 0xE0, 0, 0, 0, 0 });
    } else {
        const n = @as(usize, o.rows) * o.cols;
        const px = try gpa.alloc(u8, n * 2);
        defer gpa.free(px);
        for (0..n) |i| std.mem.writeInt(u16, px[i * 2 ..][0..2], fill +% @as(u16, @intCast(i)), .little);
        try el(&b, gpa, 0x7FE0, 0x0010, "OW", px);
    }
    return b.toOwnedSlice(gpa);
}

fn convertSlices(gpa: Allocator, opts: []const SliceOptions) !Result { // slices at z = 0, 3, 6, ...
    var files: [4][]u8 = undefined;
    for (opts, 0..) |o, i| {
        files[i] = try testSliceWith(gpa, @floatFromInt(3 * i), @intCast(i + 1), @intCast(100 * (i + 1)), o);
    }
    defer for (files[0..opts.len]) |f| gpa.free(f);
    return convert(gpa, files[0..opts.len], .{});
}

fn convertPair(gpa: Allocator, o: SliceOptions) !Result {
    return convertSlices(gpa, &.{ o, o });
}

test "deflated transfer syntax: same volume as explicit little endian" {
    const gpa = std.testing.allocator;
    var files: [4][]u8 = undefined;
    for (0..2) |i| {
        const z: f64 = @floatFromInt(3 * i);
        files[i] = try testSlice(gpa, z, @intCast(i + 1), 100);
        files[2 + i] = try testSliceDeflated(gpa, z, @intCast(i + 1), 100);
    }
    defer for (files) |f| gpa.free(f);
    const plain = try convert(gpa, files[0..2], .{});
    defer plain.deinit(gpa);
    const deflated = try convert(gpa, files[2..4], .{});
    defer deflated.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), deflated.series.len);
    try std.testing.expectEqualSlices(u8, plain.series[0].volume.data, deflated.series[0].volume.data);
    try std.testing.expectEqual(plain.series[0].volume.affine, deflated.series[0].volume.affine);
}

test "synthetic series: slices are ordered by position and the affine is right" {
    const gpa = std.testing.allocator;
    const f1 = try testSlice(gpa, 11.0, 1, 300); // scrambled order, spacing 2 (rows) x 3 (cols)
    defer gpa.free(f1);
    const f2 = try testSlice(gpa, 5.0, 2, 100);
    defer gpa.free(f2);
    const f3 = try testSlice(gpa, 8.0, 3, 200);
    defer gpa.free(f3);
    const res = try convert(gpa, &.{ f1, f2, f3, "not dicom" }, .{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), res.series.len);
    const v = res.series[0].volume;
    try std.testing.expectEqual(@as(u8, 3), v.ndim);
    try std.testing.expectEqualSlices(u64, &.{ 3, 2, 3 }, v.shape[0..3]); // cols, rows, slices
    const px = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(v.data)));
    try std.testing.expectEqual(@as(u16, 100), px[0]); // lowest position first
    try std.testing.expectEqual(@as(u16, 200), px[6]);
    try std.testing.expectEqual(@as(u16, 305), px[17]);
    try std.testing.expectEqual(@as(f64, -3), v.affine[0][0]); // LPS -> RAS flips x and y
    try std.testing.expectEqual(@as(f64, -2), v.affine[1][1]);
    try std.testing.expectEqual(@as(f64, 3), v.affine[2][2]);
    try std.testing.expectEqual(@as(f64, -10), v.affine[0][3]);
    try std.testing.expectEqual(@as(f64, -20), v.affine[1][3]);
    try std.testing.expectEqual(@as(f64, 5), v.affine[2][3]);
    try std.testing.expect(!res.series[0].uneven_spacing);
}

test "synthetic series: output does not depend on the order of the input files" {
    const gpa = std.testing.allocator;
    const z = [_]f64{ 0, 3, 6, 9 };
    var files: [4][]u8 = undefined;
    for (&files, z, 0..) |*f, zz, i| {
        f.* = try testSlice(gpa, zz, @intCast(i + 1), @intCast(100 * (i + 1)));
    }
    defer for (files) |f| gpa.free(f);
    const orders = [_][4]usize{
        .{ 0, 1, 2, 3 }, .{ 3, 2, 1, 0 }, .{ 2, 0, 3, 1 }, .{ 1, 3, 0, 2 },
    };
    var first: ?Result = null;
    defer if (first) |r| r.deinit(gpa);
    for (orders) |o| {
        const shuffled = [_][]const u8{ files[o[0]], files[o[1]], files[o[2]], files[o[3]] };
        const res = try convert(gpa, &shuffled, .{});
        if (first) |f| {
            defer res.deinit(gpa);
            const a, const b = .{ f.series[0].volume, res.series[0].volume };
            try std.testing.expectEqualSlices(u8, a.data, b.data);
            try std.testing.expectEqual(a.affine, b.affine);
        } else first = res;
    }
}

test "synthetic series: unequal steps are flagged, a series without position is skipped" {
    const gpa = std.testing.allocator;
    const a = try testSlice(gpa, 0, 1, 1);
    defer gpa.free(a);
    const b = try testSlice(gpa, 3, 2, 2);
    defer gpa.free(b);
    const c = try testSlice(gpa, 9, 3, 3); // 3 mm then 6 mm
    defer gpa.free(c);
    const res = try convert(gpa, &.{ a, b, c }, .{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), res.series.len);
    try std.testing.expect(res.series[0].uneven_spacing);
    const none = try convert(gpa, &.{ "", "garbage", "DICM" }, .{});
    defer none.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), none.series.len);
}

test "synthetic series: per-slice source files, SOP UIDs, and converting a single series" {
    const gpa = std.testing.allocator;
    const f0 = try testSlice(gpa, 11.0, 1, 300);
    defer gpa.free(f0);
    const f1 = try testSlice(gpa, 5.0, 2, 100);
    defer gpa.free(f1);
    const f2 = try testSlice(gpa, 8.0, 3, 200);
    defer gpa.free(f2);
    const res = try convert(gpa, &.{ "junk", f0, f1, f2 }, .{});
    defer res.deinit(gpa);
    const s = res.series[0];
    // by position: files 2, 3, 1
    try std.testing.expectEqualSlices(u32, &.{ 2, 3, 1 }, s.src_files);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0 }, s.src_frames);
    try std.testing.expectEqual(@as(u32, 3), s.n_files);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, s.sop_uids, "\x00"));
    const only = try convert(gpa, &.{ f0, f1, f2 }, .{ .only_series = 7 });
    defer only.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), only.series.len);
    try std.testing.expectEqualSlices(u8, s.volume.data, only.series[0].volume.data);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0 }, only.series[0].src_files);
    const none = try convert(gpa, &.{ f0, f1, f2 }, .{ .only_series = 8 });
    defer none.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), none.series.len);
}

test "synthetic series: unused high bits are masked; a HighBit beyond BitsAllocated is ignored" {
    const gpa = std.testing.allocator;
    const Case = struct { bits: Bits, first: u16 };
    for ([_]Case{
        .{ .bits = .{ .stored = 4, .high = 3 }, .first = 0xF123 & 0xF },
        .{ .bits = .{ .stored = 4, .high = 7 }, .first = (0xF123 >> 4) & 0xF },
        // fuzz finding: shift overflowed
        .{ .bits = .{ .stored = 12, .high = 40 }, .first = 0xF123 },
    }) |c| {
        const a = try testSliceBits(gpa, 0, 1, 0xF123, c.bits);
        defer gpa.free(a);
        const b = try testSliceBits(gpa, 3, 2, 0xF123, c.bits);
        defer gpa.free(b);
        const res = try convert(gpa, &.{ a, b }, .{});
        defer res.deinit(gpa);
        const px = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(res.series[0].volume.data)));
        try std.testing.expectEqual(c.first, px[0]);
    }
}

test "synthetic series: descriptions are UTF-8 whatever the character set" {
    const gpa = std.testing.allocator;
    const latin1 = try convertPair(gpa, .{ .extra = &.{
        .{ .tag = 0x00080005, .vr = "CS", .v = "ISO_IR 100" }, .{ .tag = 0x0008103E, .vr = "LO", .v = "M\xfcller " },
    } });
    defer latin1.deinit(gpa);
    try std.testing.expectEqualStrings("Müller", latin1.series[0].description);
    try std.testing.expectEqualStrings("Müller", latin1.series[0].meta.series_desc);
    const bad = try convertPair(gpa, .{ .extra = &.{
        .{ .tag = 0x00080005, .vr = "CS", .v = "ISO_IR 192" }, .{ .tag = 0x0008103E, .vr = "LO", .v = "x\xff" },
    } });
    defer bad.deinit(gpa);
    try std.testing.expectEqualStrings("x\u{FFFD}", bad.series[0].description);
}

const test_streams = @import("codec_tests.zig").streams;

fn metaOf(res: Result) *const sidecar.Meta {
    return &res.series[0].meta;
}

const lossy_yes: El = .{ .tag = 0x00282110, .vr = "CS", .v = "01" };

test "lossy compression: header attributes go to the sidecar; any lossy image or frame counts" {
    const gpa = std.testing.allocator;
    const res = try convertPair(gpa, .{ .extra = &.{
        lossy_yes,
        .{ .tag = 0x00282112, .vr = "DS", .v = "2.5\\3 " },
        .{ .tag = 0x00282114, .vr = "CS", .v = "ISO_10918_1\\ISO_14495_1 " },
    } });
    defer res.deinit(gpa);
    const m = metaOf(res);
    try std.testing.expectEqualStrings("01", m.lossy);
    try std.testing.expectEqualSlices(f64, &.{ 2.5, 3 }, m.lossy_ratio);
    try std.testing.expectEqual(@as(usize, 2), m.lossy_method.len);
    try std.testing.expectEqualStrings("ISO_14495_1", m.lossy_method[1]);

    // flag only in a per-frame functional group
    const in_group: El = .{ .tag = 0x52009230, .items = &.{&.{.{ .tag = 0x00289999, .items = &.{&.{lossy_yes}} }}} };
    const enh = try convertPair(gpa, .{ .extra = &.{in_group} });
    defer enh.deinit(gpa);
    try std.testing.expectEqualStrings("01", metaOf(enh).lossy);

    const lossy_no: El = .{ .tag = 0x00282110, .vr = "CS", .v = "00" };
    const mixed = try convertSlices(gpa, &.{ .{ .extra = &.{lossy_no} }, .{ .extra = &.{lossy_yes} } });
    defer mixed.deinit(gpa);
    try std.testing.expectEqualStrings("01", metaOf(mixed).lossy);

    const plain = try convertPair(gpa, .{}); // nothing claimed
    defer plain.deinit(gpa);
    try std.testing.expectEqualStrings("", metaOf(plain).lossy);
}

test "lossy compression: a lossy codestream sets the flag when the header omits it" {
    const gpa = std.testing.allocator;
    const Case = struct { stream: []const u8, ts: []const u8, bits: u16, method: []const u8 };
    for ([_]Case{
        .{ .stream = test_streams.baseline, .ts = "1.2.840.10008.1.2.4.50\x00", .bits = 8, .method = "ISO_10918_1" },
        .{ .stream = test_streams.jls_near2, .ts = "1.2.840.10008.1.2.4.81\x00", .bits = 16, .method = "ISO_14495_1" },
        // near-lossless syntax but NEAR = 0
        .{ .stream = test_streams.jls_lossless, .ts = "1.2.840.10008.1.2.4.81\x00", .bits = 16, .method = "" },
        .{ .stream = test_streams.jpeg_lossless, .ts = "1.2.840.10008.1.2.4.70\x00", .bits = 16, .method = "" },
    }) |c| {
        // core builds skip JPEG-LS series
        const jls = std.mem.startsWith(u8, c.ts, "1.2.840.10008.1.2.4.8");
        if (jls and !@import("build_options").full_codecs) continue;
        const stream = try test_streams.bytes(gpa, c.stream);
        defer gpa.free(stream);
        const res = try convertPair(gpa, .{
            .transfer_syntax = c.ts,
            .rows = test_streams.h,
            .cols = test_streams.w,
            .bits_alloc = c.bits,
            .encapsulated = stream,
        });
        defer res.deinit(gpa);
        const m = metaOf(res);
        try std.testing.expectEqualStrings(if (c.method.len > 0) "01" else "", m.lossy);
        try std.testing.expectEqualStrings(c.method, if (m.lossy_method.len > 0) m.lossy_method[0] else "");
    }
}

test "pixel padding: value and range limit in stored units; voxels unchanged" {
    const gpa = std.testing.allocator;
    const Case = struct {
        vr: *const [2]u8,
        value: u16,
        limit: u16 = 0,
        signed: bool,
        bits: ?Bits = null,
        want: i64,
        want_limit: ?i64 = null,
    };
    const neg = struct {
        fn f(x: i16) u16 {
            return @bitCast(x);
        }
    }.f;
    for ([_]Case{
        .{ .vr = "US", .value = 0, .signed = false, .want = 0 },
        .{ .vr = "SS", .value = neg(-2000), .limit = neg(-1000), .signed = true, .want = -2000, .want_limit = -1000 },
        // masked and sign-extended like the voxels
        .{ .vr = "US", .value = 0xF830, .signed = true, .bits = .{ .stored = 12, .high = 11 }, .want = -2000 },
        .{ .vr = "US", .value = 0xF123, .signed = false, .bits = .{ .stored = 12, .high = 11 }, .want = 0x123 },
    }) |c| {
        const value = us(c.value);
        const limit = us(c.limit);
        const both = [_]El{
            .{ .tag = 0x00280120, .vr = c.vr, .v = &value },
            .{ .tag = 0x00280121, .vr = c.vr, .v = &limit },
        };
        const extra = both[0 .. @as(usize, 1) + @intFromBool(c.want_limit != null)];
        const res = try convertPair(gpa, .{ .signed = c.signed, .bits = c.bits, .extra = extra });
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(?i64, c.want), metaOf(res).padding);
        try std.testing.expectEqual(c.want_limit, metaOf(res).padding_limit);
        const px = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(res.series[0].volume.data)));
        if (c.bits == null) try std.testing.expectEqual(@as(u16, 100), px[0]); // what was stored
    }
}

test "window centre / width: top level, enhanced Frame VOI LUT, Philips scaling" {
    const gpa = std.testing.allocator;
    const top = [_]El{
        .{ .tag = 0x00281050, .vr = "DS", .v = "40\\400 " },
        .{ .tag = 0x00281051, .vr = "DS", .v = "80\\2000" },
    };
    const res = try convertPair(gpa, .{ .extra = &top });
    defer res.deinit(gpa);
    try std.testing.expectEqualSlices(f64, &.{ 40, 400 }, metaOf(res).window_center);
    try std.testing.expectEqualSlices(f64, &.{ 80, 2000 }, metaOf(res).window_width);

    const frame = [_]El{ // per-frame Frame VOI LUT beats shared
        .{ .tag = 0x00281050, .vr = "DS", .v = "-600" },
        .{ .tag = 0x00281051, .vr = "DS", .v = "1500" },
    };
    const enh = try convertPair(gpa, .{ .extra = &.{
        .{ .tag = 0x52009229, .items = &.{&.{.{ .tag = 0x00289132, .items = &.{&top} }}} },
        .{ .tag = 0x52009230, .items = &.{&.{.{ .tag = 0x00289132, .items = &.{&frame} }}} },
    } });
    defer enh.deinit(gpa);
    try std.testing.expectEqualSlices(f64, &.{-600}, metaOf(enh).window_center);
    try std.testing.expectEqualSlices(f64, &.{1500}, metaOf(enh).window_width);

    // Philips precise scaling: the window is for RS/RI values, ours are (p*RS+RI)/(RS*SS)
    var ss: [4]u8 = undefined;
    std.mem.writeInt(u32, &ss, @bitCast(@as(f32, 4)), .little);
    const ph = try convertPair(gpa, .{ .extra = &(top ++ [_]El{
        .{ .tag = 0x00281053, .vr = "DS", .v = "2 " }, .{ .tag = 0x2005100E, .vr = "FL", .v = &ss },
    }) });
    defer ph.deinit(gpa);
    try std.testing.expectEqualSlices(f64, &.{ 5, 50 }, metaOf(ph).window_center);
    try std.testing.expectEqualSlices(f64, &.{ 10, 250 }, metaOf(ph).window_width);
}

test "Modality LUT Sequence: series skipped; VOI LUT Sequence: only recorded" {
    const gpa = std.testing.allocator;
    const lut = [_]El{
        .{ .tag = 0x00283002, .vr = "US", .v = &.{ 0, 16, 0, 0, 16, 0 } },
        .{ .tag = 0x00283006, .vr = "OW", .v = &.{ 0, 0, 1, 0 } },
    };
    const modality: El = .{ .tag = 0x00283000, .items = &.{&lut} };
    const res = try convertPair(gpa, .{ .extra = &.{modality} });
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.series.len);
    try std.testing.expectEqual(error.UnsupportedModalityLut, res.skipped[0].reason);
    const enh = try convertPair(gpa, .{ .extra = &.{.{ .tag = 0x52009229, .items = &.{&.{modality}} }} });
    defer enh.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), enh.skipped.len);
    // empty sequence: no table
    const empty = try convertPair(gpa, .{ .extra = &.{.{ .tag = 0x00283000 }} });
    defer empty.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), empty.series.len);
    try std.testing.expect(!metaOf(empty).voi_lut);

    const voi = try convertPair(gpa, .{ .extra = &.{.{ .tag = 0x00283010, .items = &.{&lut} }} });
    defer voi.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), voi.series.len);
    try std.testing.expect(metaOf(voi).voi_lut);
}

test "MONOCHROME1: stored values kept, interpretation recorded" {
    const gpa = std.testing.allocator;
    const res = try convertPair(gpa, .{ .extra = &.{.{ .tag = 0x00280004, .vr = "CS", .v = "MONOCHROME1 " }} });
    defer res.deinit(gpa);
    try std.testing.expectEqualStrings("MONOCHROME1", metaOf(res).photometric);
    const px = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(res.series[0].volume.data)));
    try std.testing.expectEqual(@as(u16, 100), px[0]); // not inverted
    try std.testing.expectEqual(@as(u16, 205), px[11]);
}

test "mayBeDicom: cheap probe before decompressing a big .gz or .zst" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const libdeflate = @import("../vendor.zig").libdeflate;
    const encode = @import("../encode.zig");
    try std.testing.expect(try mayBeDicom(gpa, .raw, "anything"));
    const small = try libdeflate.compress(gpa, "hello", 6, .gzip);
    defer gpa.free(small);
    try std.testing.expect(try mayBeDicom(gpa, .gzip, small));
    const n = 600_000;
    const body = try gpa.alloc(u8, n);
    defer gpa.free(body);
    var rng: std.Random.DefaultPrng = .init(n);
    rng.random().bytes(body);
    const vol: @import("../core.zig").Volume = .{
        .dtype = .u8,
        .ndim = 2,
        .shape = .{ 1000, 600, 1, 1, 1, 1, 1 },
        .data = body,
    };
    const nii_gz = try encode.encodeWith(gpa, vol, .gz, .{ .chunk_bytes = 0 });
    defer gpa.free(nii_gz);
    try std.testing.expect(nii_gz.len > 256 * 1024);
    try std.testing.expect(!try mayBeDicom(gpa, .gzip, nii_gz));
    const nii_zst = try encode.encodeWith(gpa, vol, .zst, .{ .chunk_bytes = 0 });
    defer gpa.free(nii_zst);
    try std.testing.expect(nii_zst.len > 256 * 1024);
    try std.testing.expect(!try mayBeDicom(gpa, .zstd, nii_zst));
    @memset(body[0..128], 0); // with preamble
    @memcpy(body[128..132], "DICM");
    const dcm = try libdeflate.compress(gpa, body, 6, .gzip);
    defer gpa.free(dcm);
    try std.testing.expect(dcm.len > 256 * 1024);
    try std.testing.expect(try mayBeDicom(gpa, .gzip, dcm));
    body[0..4].* = .{ 0x08, 0x00, 0x05, 0x00 }; // without preamble: group 0008, little endian
    const dcm2 = try libdeflate.compress(gpa, body, 6, .gzip);
    defer gpa.free(dcm2);
    try std.testing.expect(try mayBeDicom(gpa, .gzip, dcm2));
    body[0..4].* = .{ 0x02, 0x00, 0x00, 0x00 };
    const dcm3 = try libdeflate.compress(gpa, body, 6, .gzip);
    defer gpa.free(dcm3);
    try std.testing.expect(try mayBeDicom(gpa, .gzip, dcm3));
    @memcpy(body[128..132], "XXXX");
    body[0..4].* = .{ 0x10, 0x00, 0x10, 0x00 };
    const other = try libdeflate.compress(gpa, body, 6, .gzip);
    defer gpa.free(other);
    try std.testing.expect(!try mayBeDicom(gpa, .gzip, other));
    var junk: [300 * 1024]u8 = undefined; // unreadable: true
    @memset(&junk, 0xaa);
    junk[0] = 0x1f;
    junk[1] = 0x8b;
    try std.testing.expect(try mayBeDicom(gpa, .gzip, &junk));
}

test {
    _ = sidecar;
    _ = naming;
    _ = @import("charset.zig");
    _ = pixels;
    _ = parse;
    _ = series;
    _ = @import("codec_tests.zig");
}

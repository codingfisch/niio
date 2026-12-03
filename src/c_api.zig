// the native-only part of the C ABI (paths, threads); the rest is in c_api_common.zig
const std = @import("std");
const niio = @import("niio");
const abi = @import("c_api_common.zig");

const gpa = abi.gpa;
const io = abi.io;
const Info = abi.Info;
const Series = abi.Series;
const setError = abi.setError;

comptime {
    _ = abi;
    std.debug.assert(@sizeOf(usize) == 8); // the header declares pointers where c_api_common.zig has u64
}

export fn niio_open(path: [*:0]const u8, flags: u32) ?*abi.Image {
    return open(std.mem.span(path), flags) catch |e| {
        setError(e);
        return null;
    };
}

fn open(path: []const u8, flags: u32) !*abi.Image {
    var file = try niio.LoadedFile.open(io(), gpa, path, .{ .first_volume = flags & 1 != 0 });
    errdefer file.close(io(), gpa);
    const img = try abi.Image.create(file.loaded);
    img.file = file;
    return img;
}

export fn niio_save(path: [*:0]const u8, info: *const Info, opt: ?*const abi.SaveOptions) c_int {
    save(std.mem.span(path), info, opt) catch |e| {
        setError(e);
        return -1;
    };
    return 0;
}

fn save(path: []const u8, info: *const Info, opt: ?*const abi.SaveOptions) !void {
    const format = niio.encode.Format.fromPath(path) orelse return error.UnknownOutputExtension;
    const bytes = try niio.encode.encodeWith(gpa, try abi.volumeOf(info), format, try abi.encodeOptions(opt));
    defer gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = bytes });
}

export fn niio_set_threads(n: c_int) void {
    niio.threads.override.store(if (n < 0) 0 else @intCast(n), .monotonic);
}

export fn niio_dicom_open(dir: [*:0]const u8, series: i32) ?*abi.Dicom {
    return dicomOpen(std.mem.span(dir), series) catch |e| {
        setError(e);
        return null;
    };
}

fn dicomOpen(dir: []const u8, series: i32) !*abi.Dicom {
    var maps = try niio.MappedDir.open(io(), gpa, dir, 9);
    defer maps.close(io(), gpa);
    const paths = maps.list.items(.path);
    const owned = try gpa.alloc([:0]const u8, paths.len);
    var n: usize = 0;
    errdefer {
        for (owned[0..n]) |p| gpa.free(p);
        gpa.free(owned);
    }
    for (paths, owned) |p, *o| {
        o.* = try gpa.dupeSentinel(u8, p, 0);
        n += 1;
    }
    const d = try abi.Dicom.create(try niio.dicom.convert(gpa, maps.list.items(.bytes), abi.dicomOptions(series)));
    d.paths = owned;
    return d;
}

// ── tests: the C ABI as the Python package drives it ──

const testing = std.testing;
const niio_close = abi.niio_close;
const niio_get_info = abi.niio_get_info;
const niio_transform = abi.niio_transform;
const niio_dicom_close = abi.niio_dicom_close;

fn expectRc(want: c_int, got: c_int) !void {
    try testing.expectEqual(want, got);
}

fn lastError() []const u8 {
    return std.mem.span(abi.niio_error());
}

const Scratch = struct { // paths are NUL-terminated and cwd-relative
    tmp: testing.TmpDir,

    fn init() Scratch {
        return .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    }
    fn deinit(s: *Scratch) void {
        s.tmp.cleanup();
    }
    fn path(s: *const Scratch, buf: []u8, name: []const u8) [:0]const u8 {
        const fmt = ".zig-cache/tmp/{s}/{s}";
        return std.fmt.bufPrintSentinel(buf, fmt, .{ s.tmp.sub_path, name }, 0) catch unreachable;
    }
};

// as a C caller makes one
fn smallInfo(data: []const u8, dtype: niio.DType, shape: [7]u64, ndim: u32) Info {
    var info: Info = undefined;
    abi.niio_info_init(&info);
    info.dtype = @backingInt(dtype);
    info.ndim = ndim;
    info.shape = shape;
    info.data = @intFromPtr(data.ptr);
    info.data_len = data.len;
    return info;
}

const id: [3]i32 = .{ 0, 1, 2 };
const noflip: [3]i32 = .{ 0, 0, 0 };

test "abi layout lists every field with its offset" {
    const layout = std.mem.span(abi.niio_abi_layout());
    const head = std.fmt.comptimePrint("Info {d}: dtype@0 ndim@4 shape@8", .{@sizeOf(Info)});
    const tail = std.fmt.comptimePrint(" reason@{d}", .{@offsetOf(abi.Skipped, "reason")});
    try testing.expect(std.mem.startsWith(u8, layout, head));
    try testing.expect(std.mem.indexOf(u8, layout, "; Series ") != null);
    try testing.expect(std.mem.endsWith(u8, layout, tail));
}

test "info_init gives the documented defaults" {
    var info: Info = undefined;
    @memset(std.mem.asBytes(&info), 0xaa);
    abi.niio_info_init(&info);
    try testing.expectEqual(@as(u32, 0), info.ndim);
    try testing.expectEqual(@as(u64, 0), info.data);
    try testing.expectEqual(@as(u64, 0), info.extensions);
    try testing.expectEqual(@as(f64, 1), info.spacing[6]);
    try testing.expectEqual(@as(f64, 1), info.affine[15]);
    try testing.expectEqual(@as(f64, 0), info.affine[1]);
    try testing.expectEqual(@as(f64, 1), info.scl_slope);
    try testing.expectEqual(@as(i32, 1), info.sform_code);
    try testing.expectEqual(@as(i32, 10), info.xyzt_units);
    try testing.expect(std.mem.allEqual(f64, &info.qform, 0));
    try testing.expect(std.mem.allEqual(u8, &info.descrip, 0));
}

test "null handles are accepted by the close functions" {
    niio_close(null);
    niio_dicom_close(null);
    abi.niio_free(null);
}

test "open: missing file, garbage and empty file set an error and return null" {
    var sc = Scratch.init();
    defer sc.deinit();
    var b: [256]u8 = undefined;
    try testing.expect(niio_open(sc.path(&b, "missing.nii"), 0) == null);
    try testing.expect(lastError().len > 0);
    try testing.expect(niio_open(sc.path(&b, "missing.nii.gz"), 1) == null);

    var junk: [600]u8 = undefined;
    for (&junk, 0..) |*c, k| c.* = @truncate(k *% 31 +% 7);
    const junk_path = sc.path(&b, "junk.nii");
    try sc.tmp.dir.writeFile(testing.io, .{ .sub_path = "junk.nii", .data = &junk });
    try testing.expect(niio_open(junk_path, 0) == null);
    try testing.expect(lastError().len > 0);
    try testing.expect(abi.niio_open_memory(&junk, junk.len, null, 0, 0) == null);

    try sc.tmp.dir.writeFile(testing.io, .{ .sub_path = "empty.nii", .data = "" });
    try testing.expect(niio_open(sc.path(&b, "empty.nii"), 0) == null);
    // gzip, damaged body
    const damaged = [_]u8{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 0xff, 0xff, 0xff };
    try sc.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.nii.gz", .data = &damaged });
    try testing.expect(niio_open(sc.path(&b, "bad.nii.gz"), 0) == null);
}

test "save and open round trip for every container and version, with chunking, also in memory" {
    var sc = Scratch.init();
    defer sc.deinit();
    var b: [256]u8 = undefined;
    var data: [8 * 6 * 5 * 3]i16 = undefined; // 4D, 3 volumes
    for (&data, 0..) |*v, k| v.* = @intCast(k);
    const bytes = std.mem.sliceAsBytes(&data);
    var info = smallInfo(bytes, .i16, .{ 8, 6, 5, 3, 1, 1, 1 }, 4);
    info.scl_slope = 2;
    info.scl_inter = -1;
    info.cal_min = -5;
    info.cal_max = 250;
    info.spacing = .{ 2, 2, 3, 1.5, 1, 1, 1 };
    info.qform = @bitCast(niio.Volume.identity);
    info.affine[3] = 9; // sform != qform
    info.sform_code = 2;
    info.qform_code = 1;
    info.slice_code = 4;
    info.slice_end = 4;
    info.slice_duration = 0.5;
    info.xyzt_units = 2 | 16;
    @memcpy(info.descrip[0..5], "hello");
    var ext: [32]u8 = @splat(0);
    std.mem.writeInt(i32, ext[0..4], 32, .little);
    std.mem.writeInt(i32, ext[4..8], 44, .little);
    info.extensions = @intFromPtr(&ext);
    info.extensions_len = ext.len;
    for ([_][]const u8{ "a.nii", "a.nii.gz", "a.nii.zst" }, 0..) |name, container| {
        for ([_]i32{ 0, 1, 2 }) |version| {
            for ([_]i64{ 0, -1, 64 }) |chunk| {
                const opt: abi.SaveOptions = .{ .level = 0, .nifti_version = version, .chunk_bytes = chunk };
                const p = sc.path(&b, name);
                try expectRc(0, niio_save(p, &info, &opt));
                var len: u64 = 0; // same bytes in memory load the same
                const mem = abi.niio_save_memory(&info, @intCast(container), &opt, &len) orelse
                    return error.SaveFailed;
                defer abi.niio_free(mem);
                const file = try sc.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
                defer testing.allocator.free(file);
                try testing.expectEqualSlices(u8, file, mem[0..len]);
                const hm = abi.niio_open_memory(mem, len, null, 0, 0) orelse return error.OpenFailed;
                defer niio_close(hm);

                const h = niio_open(p, 0) orelse return error.OpenFailed;
                defer niio_close(h);
                for ([_]*const Info{ niio_get_info(h), niio_get_info(hm) }) |got| {
                    try testing.expectEqual(info.dtype, got.dtype);
                    try testing.expectEqual(@as(u32, 4), got.ndim);
                    try testing.expectEqualSlices(u64, info.shape[0..4], got.shape[0..4]);
                    try testing.expectEqualSlices(u8, bytes, abi.bytes(got.data, got.data_len));
                    try testing.expectEqual(@as(f64, 2), got.scl_slope);
                    try testing.expectEqual(@as(f64, -1), got.scl_inter);
                    try testing.expectEqual(@as(f64, -5), got.cal_min);
                    try testing.expectEqual(@as(f64, 250), got.cal_max);
                    try testing.expectEqual(@as(f64, 9), got.affine[3]);
                    try testing.expectEqual(@as(f64, 0), got.qform[3]);
                    try testing.expectEqualSlices(u8, &info.descrip, &got.descrip);
                    const fields = .{
                        "sform_code", "qform_code",     "slice_code", "slice_start",
                        "slice_end",  "slice_duration", "xyzt_units",
                    };
                    inline for (fields) |f| {
                        try testing.expectEqual(@field(info, f), @field(got, f));
                    }
                    try testing.expectEqualSlices(u8, &ext, abi.bytes(got.extensions, got.extensions_len));
                    try testing.expectEqual(@as(i32, @intFromBool(container == 0)), got.read_only);
                }
            }
        }
    }
    const h = niio_open(sc.path(&b, "a.nii.gz"), 1) orelse return error.OpenFailed;
    defer niio_close(h);
    const got = niio_get_info(h);
    try testing.expectEqual(@as(u32, 3), got.ndim);
    try testing.expectEqualSlices(u8, bytes[0 .. 8 * 6 * 5 * 2], abi.bytes(got.data, got.data_len));
    info.qform = @splat(0); // all zeros both ways: qform scale = spacing
    info.affine[0] = 2;
    info.affine[5] = 2;
    info.affine[10] = 3;
    const same = sc.path(&b, "same.nii");
    try expectRc(0, niio_save(same, &info, null));
    const hs = niio_open(same, 0) orelse return error.OpenFailed;
    defer niio_close(hs);
    try testing.expect(std.mem.allEqual(f64, &niio_get_info(hs).qform, 0));
}

test "open_memory: a NIfTI pair, and the input may go when the data is a copy" {
    var data: [4 * 3 * 2]u8 = undefined;
    for (&data, 0..) |*v, k| v.* = @intCast(k);
    const info = smallInfo(&data, .u8, .{ 4, 3, 2, 1, 1, 1, 1 }, 3);
    var len: u64 = 0;
    const nii = abi.niio_save_memory(&info, 0, null, &len) orelse return error.SaveFailed;
    defer abi.niio_free(nii);
    var hdr: [348]u8 = nii[0..348].*;
    std.mem.writeInt(u32, hdr[108..112], 0, .little); // vox_offset 0 (float 0.0)
    @memcpy(hdr[344..348], "ni1\x00");
    const img = nii[352..len];
    const h = abi.niio_open_memory(img.ptr, img.len, &hdr, hdr.len, 0) orelse
        return error.OpenFailed;
    defer niio_close(h);
    try testing.expectEqualSlices(u8, &data, abi.bytes(niio_get_info(h).data, niio_get_info(h).data_len));
    try testing.expect(abi.niio_open_memory(&hdr, hdr.len, null, 0, 0) == null);
}

test "save: bad arguments are errors, not crashes" {
    var sc = Scratch.init();
    defer sc.deinit();
    var b: [256]u8 = undefined;
    const data: [8]u8 = @splat(1);
    var info = smallInfo(&data, .u8, .{ 8, 1, 1, 1, 1, 1, 1 }, 1);
    const p = sc.path(&b, "x.nii");
    try expectRc(0, niio_save(p, &info, null));
    var opt: abi.SaveOptions = .{ .level = 0, .nifti_version = 3, .chunk_bytes = 0 };
    try expectRc(-1, niio_save(p, &info, &opt)); // NIfTI version
    try testing.expectEqualStrings("BadOptions", lastError());
    opt = .{ .level = 300, .nifti_version = 0, .chunk_bytes = 0 };
    try expectRc(-1, niio_save(p, &info, &opt));
    var b2: [256]u8 = undefined;
    try expectRc(-1, niio_save(sc.path(&b2, "x.xyz"), &info, null));
    try testing.expectEqualStrings("UnknownOutputExtension", lastError());
    var len: u64 = 0;
    try testing.expect(abi.niio_save_memory(&info, 3, null, &len) == null);
    try testing.expectEqualStrings("UnsupportedFormat", lastError());
    var bad = info;
    bad.dtype = 99;
    try expectRc(-1, niio_save(p, &bad, null));
    try testing.expectEqualStrings("BadInfo", lastError());
    bad = info;
    bad.ndim = 0;
    try expectRc(-1, niio_save(p, &bad, null));
    bad.ndim = 8;
    try expectRc(-1, niio_save(p, &bad, null));
    bad = info;
    bad.data = 0;
    try expectRc(-1, niio_save(p, &bad, null));
    bad = info;
    bad.data_len = 7;
    try expectRc(-1, niio_save(p, &bad, null));
    try testing.expectEqualStrings("DataSizeMismatch", lastError());
    bad = info;
    bad.dim_info = 256;
    try expectRc(-1, niio_save(p, &bad, null));
    var wide = info;
    wide.shape[0] = 40000;
    const big = try testing.allocator.alloc(u8, 40000);
    defer testing.allocator.free(big);
    @memset(big, 0);
    wide.data = @intFromPtr(big.ptr);
    wide.data_len = big.len;
    try expectRc(-1, niio_save(p, &wide, null));
    opt = .{ .level = 0, .nifti_version = 2, .chunk_bytes = 0 };
    try expectRc(0, niio_save(p, &wide, &opt));
    try expectRc(-1, niio_save("/nonexistent-dir/for/niio/x.nii", &info, null));
    try testing.expect(lastError().len > 0);
}

test "transform: flags, inverse, cast, and errors" {
    var data: [4 * 3 * 2]i16 = undefined;
    for (&data, 0..) |*v, k| v.* = @intCast(k * 10);
    const bytes = std.mem.sliceAsBytes(&data);
    var info = smallInfo(bytes, .i16, .{ 4, 3, 2, 1, 1, 1, 1 }, 3);
    info.scl_slope = 0.5;
    info.scl_inter = 1;

    var out: [data.len]i16 = undefined;
    const ob: [*]u8 = @ptrCast(&out);
    try expectRc(0, niio_transform(&info, &id, &noflip, 0, ob, bytes.len));
    try testing.expectEqualSlices(i16, &data, &out);
    var f: [data.len]f32 = undefined;
    const fb: [*]u8 = @ptrCast(&f);
    try expectRc(0, niio_transform(&info, &id, &noflip, 2, fb, @sizeOf(@TypeOf(f))));
    for (data, f) |d, v| try testing.expectEqual(@as(f32, @floatFromInt(d)), v);
    try expectRc(0, niio_transform(&info, &id, &noflip, 6, fb, @sizeOf(@TypeOf(f))));
    for (data, f) |d, v| try testing.expectEqual(@as(f32, @floatFromInt(d)) * 0.5 + 1, v);
    const perm: [3]i32 = .{ 2, 0, 1 }; // permute + flip, then invert
    const flips: [3]i32 = .{ 1, 0, 1 };
    try expectRc(0, niio_transform(&info, &perm, &flips, 0, ob, bytes.len));
    try testing.expectEqual(data[0 + 4 * 2], out[1]); // new (1, 0, 0) = old (0, 2, 0)
    var permuted = smallInfo(std.mem.sliceAsBytes(&out), .i16, .{ 2, 4, 3, 1, 1, 1, 1 }, 3);
    permuted.scl_slope = 1;
    var back: [data.len]i16 = undefined;
    try expectRc(0, niio_transform(&permuted, &perm, &flips, 1, @ptrCast(&back), bytes.len));
    try testing.expectEqualSlices(i16, &data, &back);
    try expectRc(0, niio_transform(&permuted, &perm, &flips, 1 | 2, fb, @sizeOf(@TypeOf(f))));
    for (data, f) |d, v| try testing.expectEqual(@as(f32, @floatFromInt(d)), v);
    try expectRc(-1, niio_transform(&info, &id, &noflip, 0, null, 0));
    try testing.expectEqualStrings("OutputTooSmall", lastError());
    try expectRc(-1, niio_transform(&info, &id, &noflip, 0, ob, bytes.len - 1));
    try testing.expectEqualStrings("OutputTooSmall", lastError());
    try expectRc(-1, niio_transform(&info, &id, &noflip, 4, fb, 96)); // scaling without the cast
    try testing.expectEqualStrings("BadFlags", lastError());
    try expectRc(-1, niio_transform(&info, &id, &noflip, 8, ob, bytes.len));
    const neg: [3]i32 = .{ 0, -1, 2 };
    try expectRc(-1, niio_transform(&info, &neg, &noflip, 0, ob, bytes.len));
    try testing.expectEqualStrings("BadPlan", lastError());
    const dup: [3]i32 = .{ 0, 0, 2 };
    try expectRc(-1, niio_transform(&info, &dup, &noflip, 0, ob, bytes.len));
    try expectRc(-1, niio_transform(&info, &dup, &noflip, 1, ob, bytes.len));
    const far: [3]i32 = .{ 0, 1, 7 };
    try expectRc(-1, niio_transform(&info, &far, &noflip, 0, ob, bytes.len));
    var short = info;
    short.data_len -= 2;
    try expectRc(-1, niio_transform(&short, &id, &noflip, 0, ob, bytes.len));
    try testing.expectEqualStrings("DataSizeMismatch", lastError());
    var flat = info;
    flat.ndim = 2;
    flat.shape[2] = 1;
    flat.data_len = 4 * 3 * 2;
    try expectRc(-1, niio_transform(&flat, &id, &noflip, 0, ob, bytes.len));
    var len: u64 = 0;
    const nii = abi.niio_save_memory(&info, 0, null, &len) orelse return error.SaveFailed;
    defer abi.niio_free(nii);
    const h = abi.niio_open_memory(nii, len, null, 0, 0) orelse return error.OpenFailed;
    defer niio_close(h);
    try expectRc(0, niio_transform(niio_get_info(h), &id, &noflip, 6, fb, @sizeOf(@TypeOf(f))));
    for (data, f) |d, v| try testing.expectEqual(@as(f32, @floatFromInt(d)) * 0.5 + 1, v);
}

test "orient plan and FSL vectors" {
    var affine: [16]f64 = @splat(0);
    for (0..4) |k| affine[5 * k] = 1;
    const sh3: [3]u64 = .{ 4, 3, 2 };
    var perm: [3]i32 = undefined;
    var flip: [3]i32 = undefined;
    var t: [16]f64 = undefined;
    try expectRc(0, abi.niio_orient_plan(&affine, &sh3, "RAS", &perm, &flip, &t));
    try testing.expectEqualSlices(i32, &id, &perm);
    try testing.expectEqualSlices(i32, &noflip, &flip);
    affine[0] = -1;
    affine[5] = -1;
    try expectRc(0, abi.niio_orient_plan(&affine, &sh3, "RAS", &perm, &flip, &t));
    try testing.expectEqualSlices(i32, &.{ 1, 1, 0 }, &flip);
    try expectRc(0, abi.niio_orient_plan(&affine, &sh3, "LPS", &perm, &flip, &t));
    try testing.expectEqualSlices(i32, &noflip, &flip);
    try expectRc(-1, abi.niio_orient_plan(&affine, &sh3, "LPX", &perm, &flip, &t));
    try testing.expectEqualStrings("BadAxisCodes", lastError());

    affine[0] = 1; // right-handed identity affine: x flips
    affine[5] = 1;
    const dirs = [_]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    var bv: [9]f64 = undefined;
    abi.niio_bvecs_fsl(&affine, &dirs, 3, &bv);
    try testing.expectEqual(@as(f64, -1), bv[0]);
    try testing.expectEqual(@as(f64, 1), bv[4]);
    abi.niio_bvecs_fsl(&affine, &dirs, 0, &bv); // no vectors: nothing written
}

test "threads setting accepts any value" {
    const before = niio.threads.override;
    defer niio.threads.override = before;
    niio_set_threads(3);
    try testing.expectEqual(@as(u32, 3), niio.threads.override.load(.monotonic));
    niio_set_threads(-5);
    try testing.expectEqual(@as(u32, 0), niio.threads.override.load(.monotonic));
    niio_set_threads(0);
    try testing.expectEqual(@as(u32, 0), niio.threads.override.load(.monotonic));
}

test "dicom: missing directory, empty directory, out-of-range indices, file names" {
    var sc = Scratch.init();
    defer sc.deinit();
    var b: [256]u8 = undefined;
    try testing.expect(niio_dicom_open(sc.path(&b, "missing"), abi.all_series) == null);
    try testing.expect(lastError().len > 0);

    // no DICOM files: nothing skipped either
    try sc.tmp.dir.writeFile(testing.io, .{ .sub_path = "note.txt", .data = "not a dicom file" });
    try sc.tmp.dir.createDirPath(testing.io, "sub");
    try sc.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/other.txt", .data = "nor this" });
    const d = niio_dicom_open(sc.path(&b, ""), abi.all_series) orelse return error.OpenFailed;
    defer niio_dicom_close(d);
    try testing.expectEqual(@as(u32, 0), abi.niio_dicom_count(d));
    try testing.expectEqual(@as(u32, 0), abi.niio_dicom_skipped_count(d));
    try testing.expect(abi.niio_dicom_get(d, 0) == null);
    try testing.expectEqualStrings("BadIndex", lastError());
    try testing.expect(abi.niio_dicom_get(d, std.math.maxInt(u32)) == null);
    try testing.expect(abi.niio_dicom_get_skipped(d, 3) == null);
    var names: [2][]const u8 = undefined; // names are relative to the folder
    for (&names, 0..) |*n, i| n.* = std.mem.span(abi.niio_dicom_file(d, @intCast(i)) orelse
        return error.NoName);
    std.mem.sort([]const u8, &names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    try testing.expectEqualStrings("note.txt", names[0]);
    try testing.expectEqualStrings("sub" ++ std.fs.path.sep_str ++ "other.txt", names[1]);
    try testing.expect(abi.niio_dicom_file(d, 2) == null);

    const files = [_][*]const u8{"not a dicom file"}; // no names from memory
    const sizes = [_]u64{16};
    const m = abi.niio_dicom_open_memory(&files, &sizes, 1, 5) orelse return error.OpenFailed;
    defer niio_dicom_close(m);
    try testing.expectEqual(@as(u32, 0), abi.niio_dicom_count(m));
    try testing.expect(abi.niio_dicom_file(m, 0) == null);
}

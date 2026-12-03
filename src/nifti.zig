const std = @import("std");
const core = @import("core.zig");
const vec3 = core.vec3;

pub const Error = error{ NotNifti, Truncated, UnsupportedDType, BadDims };

pub const Parsed = struct {
    volume: core.Volume,
    end: u64 = 0, // file bytes needed: voxel offset + data
    needs_swap: bool,
};

fn readField(comptime T: type, b: []const u8, off: usize, swap: bool) T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    var v = std.mem.readInt(U, b[off..][0..@sizeOf(T)], .little);
    if (swap) v = @byteSwap(v);
    return @bitCast(v);
}

// same order as `core.DType`
const dtype_codes = [_]i16{ 2, 256, 512, 4, 768, 8, 1280, 1024, 16, 64, 128 };

comptime {
    std.debug.assert(dtype_codes.len == std.enums.values(core.DType).len);
}

pub const ParseOptions = struct {
    first_volume: bool = false, // ndim becomes 3
    // `buf` only needs the header: no length checks, `volume.data` empty, see `Parsed.end`
    header_only: bool = false,
    img: ?[]const u8 = null, // .img of a NIfTI pair / Analyze 7.5 (`buf` is the .hdr)
};

// `volume.data` aliases `buf` (or `opt.img`) and is NOT byte-swapped (see `needs_swap`)
pub fn parseWith(buf: []const u8, opt: ParseOptions) Error!Parsed {
    if (buf.len < 348) return Error.NotNifti;
    const s_le = std.mem.readInt(i32, buf[0..4], .little); // sizeof_hdr, in the file's byte order
    const swap = s_le != 348 and s_le != 540;
    const size = if (swap) std.mem.readInt(i32, buf[0..4], .big) else s_le;
    if (size != 348 and size != 540) return Error.NotNifti;
    const v2 = size == 540;
    if (v2 and buf.len < 540) return Error.Truncated;
    // magic "n+1"/"n+2": one file; "ni1"/"ni2": .hdr/.img pair; neither (NIfTI-1 size): Analyze 7.5
    var analyze = false;
    var pair = false;
    if (v2) {
        if (std.mem.eql(u8, buf[4..12], "n+2\x00\r\n\x1a\n")) {
            pair = false;
        } else if (std.mem.eql(u8, buf[4..12], "ni2\x00\r\n\x1a\n")) {
            pair = true;
        } else return Error.NotNifti;
    } else {
        const m = buf[344..348];
        if (std.mem.eql(u8, m, "n+1\x00")) {
            pair = false;
        } else if (std.mem.eql(u8, m, "ni1\x00")) {
            pair = true;
        } else {
            analyze = true;
            pair = true;
        }
    }
    if (pair != (opt.img != null)) return Error.NotNifti;

    var vol: core.Volume = .{ .dtype = .u8, .ndim = 0, .data = buf[0..0] };
    const h = &vol.header;
    h.descrip = buf[descripOffset(if (v2) .v2 else .v1)..][0..80].*;
    var vox_offset: u64 = undefined;
    var sform: [12]f64 = undefined;
    var q: [6]f64 = undefined; // b c d ox oy oz
    var dim: [8]i64 = undefined;
    var pix: [8]f64 = undefined;
    var datatype: i16 = undefined;

    if (!v2) {
        h.dim_info = buf[39];
        datatype = readField(i16, buf, 70, swap);
        for (0..8) |i| dim[i] = readField(i16, buf, 40 + 2 * i, swap);
        h.slice_start = readField(i16, buf, 74, swap);
        for (0..8) |i| pix[i] = readField(f32, buf, 76 + 4 * i, swap);
        vox_offset = core.satInt(u64, readField(f32, buf, 108, swap));
        vol.scl_slope = readField(f32, buf, 112, swap);
        vol.scl_inter = readField(f32, buf, 116, swap);
        h.slice_end = readField(i16, buf, 120, swap);
        h.slice_code = buf[122];
        h.xyzt_units = buf[123];
        vol.cal_max = readField(f32, buf, 124, swap);
        vol.cal_min = readField(f32, buf, 128, swap);
        h.slice_duration = readField(f32, buf, 132, swap);
        h.toffset = readField(f32, buf, 136, swap);
        h.qform_code = readField(i16, buf, 252, swap);
        h.sform_code = readField(i16, buf, 254, swap);
        for (0..6) |i| q[i] = readField(f32, buf, 256 + 4 * i, swap);
        for (0..12) |i| sform[i] = readField(f32, buf, 280 + 4 * i, swap);
        if (analyze) { // bytes 252.. are Analyze's orient / originator: no qform / sform
            h.qform_code = 0;
            h.sform_code = 0;
        }
    } else {
        datatype = readField(i16, buf, 12, swap);
        for (0..8) |i| dim[i] = readField(i64, buf, 16 + 8 * i, swap);
        for (0..8) |i| pix[i] = readField(f64, buf, 104 + 8 * i, swap);
        vox_offset = @intCast(@max(0, readField(i64, buf, 168, swap)));
        vol.scl_slope = readField(f64, buf, 176, swap);
        vol.scl_inter = readField(f64, buf, 184, swap);
        vol.cal_max = readField(f64, buf, 192, swap);
        vol.cal_min = readField(f64, buf, 200, swap);
        h.slice_duration = readField(f64, buf, 208, swap);
        h.toffset = readField(f64, buf, 216, swap);
        h.slice_start = readField(i64, buf, 224, swap);
        h.slice_end = readField(i64, buf, 232, swap);
        h.qform_code = readField(i32, buf, 344, swap);
        h.sform_code = readField(i32, buf, 348, swap);
        for (0..6) |i| q[i] = readField(f64, buf, 352 + 8 * i, swap);
        for (0..12) |i| sform[i] = readField(f64, buf, 400 + 8 * i, swap);
        h.slice_code = @truncate(readField(u32, buf, 496, swap));
        h.xyzt_units = @truncate(readField(u32, buf, 500, swap));
        h.dim_info = buf[524];
    }
    vol.normalizeScaling();

    vol.dtype = for (dtype_codes, 0..) |c, i| {
        if (c == datatype) break @fromBackingInt(@intCast(i));
    } else return Error.UnsupportedDType;
    if (dim[0] < 1 or dim[0] > 7) return Error.BadDims;
    vol.ndim = @intCast(dim[0]);
    if (opt.first_volume and vol.ndim > 3) vol.ndim = 3;
    var n: u64 = 1;
    for (0..vol.ndim) |i| {
        if (dim[i + 1] < 1) return Error.BadDims;
        vol.shape[i] = @intCast(dim[i + 1]);
        vol.spacing[i] = @abs(pix[i + 1]);
        n = std.math.mul(u64, n, vol.shape[i]) catch return Error.BadDims;
    }
    const nbytes = std.math.mul(u64, n, vol.dtype.size()) catch return Error.BadDims;
    const end = std.math.add(u64, vox_offset, nbytes) catch return Error.BadDims;
    const hdr_size: u64 = @intCast(size);
    if (vox_offset < hdr_size and !pair) return Error.Truncated;
    if (!opt.header_only) {
        const src = opt.img orelse buf;
        if (end > src.len) return Error.Truncated;
        vol.data = src[@intCast(vox_offset)..@intCast(end)];
        // extender byte 0 != 0: extensions follow
        if (!pair and vox_offset >= hdr_size + 4 and buf[@intCast(hdr_size)] != 0) {
            const block = buf[@intCast(hdr_size + 4)..@intCast(vox_offset)];
            var it: ExtensionIterator = .{ .rest = block, .swap = swap };
            while (it.next()) |_| {}
            h.extensions = block[0 .. block.len - it.rest.len];
        }
    }

    var qform = qformAffine(q, pix[0]);
    for (0..3) |r| for (0..3) |c| {
        qform[r][c] *= vol.spacing[c];
    };
    if (h.sform_code > 0) {
        for (0..3) |r| for (0..4) |c| {
            vol.affine[r][c] = sform[r * 4 + c];
        };
        if (h.qform_code > 0 and !sameAffine(qform, vol.affine)) h.qform = qform;
    } else if (h.qform_code > 0) {
        vol.affine = qform;
    } else if (analyze) {
        var o: [3]f64 = undefined; // as nibabel / SPM: x flipped, SPM originator
        var use = false;
        for (0..3) |i| o[i] = @floatFromInt(readField(i16, buf, 253 + 2 * i, swap));
        for (0..3) |i| use = use or o[i] != 0;
        for (0..3) |i| {
            const d: f64 = @floatFromInt(vol.shape[i]);
            use = use and @abs(o[i] - 0.5 * d) < 1.5 * d;
        }
        for (0..3) |i| {
            const d: f64 = @floatFromInt(vol.shape[i]);
            const z = if (i == 0) -vol.spacing[0] else vol.spacing[i];
            vol.affine[i][i] = z;
            vol.affine[i][3] = 0 - z * if (use) o[i] - 1 else (d - 1) / 2; // `0 -` avoids -0
        }
    } else {
        for (0..3) |i| vol.affine[i][i] = vol.spacing[i];
    }
    return .{ .volume = vol, .needs_swap = swap, .end = end };
}

pub const Extension = struct { code: i32, data: []const u8 };

pub const ExtensionIterator = struct { // stops at the first bad record
    rest: []const u8,
    swap: bool = false,

    pub fn next(it: *ExtensionIterator) ?Extension {
        if (it.rest.len < 16) return null;
        const size = readField(i32, it.rest, 0, it.swap);
        if (size < 16 or @mod(size, 16) != 0 or size > it.rest.len) return null;
        const rec = it.rest[0..@intCast(size)];
        it.rest = it.rest[rec.len..];
        return .{ .code = readField(i32, rec, 4, it.swap), .data = rec[8..] };
    }
};

pub fn swapExtensions(block: []u8) void { // for blocks of big-endian files
    var rest = block;
    while (rest.len >= 16) {
        const size = std.mem.readInt(i32, rest[0..4], .big);
        if (size < 16 or @mod(size, 16) != 0 or size > rest.len) break;
        std.mem.reverse(u8, rest[0..4]);
        std.mem.reverse(u8, rest[4..8]);
        rest = rest[@intCast(size)..];
    }
}

fn sameAffine(a: [4][4]f64, b: [4][4]f64) bool { // up to float32 / quaternion rounding
    for (0..3) |r| for (0..4) |c| {
        if (!(@abs(a[r][c] - b[r][c]) <= 0.01)) return false;
    };
    return true;
}

// q = b c d + offset, unit spacing; qfac = pixdim[0]
fn qformAffine(q: [6]f64, qfac_in: f64) [4][4]f64 {
    const b = q[0];
    const c = q[1];
    const d = q[2];
    const a = @sqrt(@max(0, 1.0 - (b * b + c * c + d * d)));
    const qfac: f64 = if (qfac_in < 0) -1 else 1;
    var m = core.Volume.identity;
    m[0][0] = a * a + b * b - c * c - d * d;
    m[0][1] = 2 * b * c - 2 * a * d;
    m[0][2] = (2 * b * d + 2 * a * c) * qfac;
    m[1][0] = 2 * b * c + 2 * a * d;
    m[1][1] = a * a + c * c - b * b - d * d;
    m[1][2] = (2 * c * d - 2 * a * b) * qfac;
    m[2][0] = 2 * b * d - 2 * a * c;
    m[2][1] = 2 * c * d + 2 * a * b;
    m[2][2] = (a * a + d * d - c * c - b * b) * qfac;
    m[0][3] = q[3];
    m[1][3] = q[4];
    m[2][3] = q[5];
    return m;
}

pub fn swapData(dtype: core.DType, data: []u8) void {
    inline for (.{ u16, u32, u64 }) |U| if (dtype.size() == @sizeOf(U)) {
        for (std.mem.bytesAsSlice(U, data)) |*x| x.* = @byteSwap(x.*);
    };
}

pub const Version = enum { v1, v2 };

// port of nifti_mat44_to_quatern; sheared affines (gantry tilt) get the nearest proper rotation,
// the sform keeps the exact matrix
pub fn affineToQuatern(affine: [4][4]f64) struct { b: f64, c: f64, d: f64, qfac: f64 } {
    var col: [3][3]f64 = undefined; // col[j] = normalized j-th column of the 3x3 part
    for (0..3) |j| {
        var v = [3]f64{ affine[0][j], affine[1][j], affine[2][j] };
        const n = @sqrt(vec3.dot(v, v));
        if (!(n > 0) or !std.math.isFinite(n)) {
            v = @splat(0);
            v[j] = 1;
        } else for (&v) |*x| x.* /= n;
        col[j] = v;
    }
    var x: [3]f64 = undefined;
    var y: [3]f64 = undefined;
    var z: [3]f64 = undefined;
    var qfac: f64 = 1;
    const det = vec3.dot(col[0], vec3.cross(col[1], col[2]));
    if (std.math.isFinite(det) and @abs(det) > 1e-12) {
        qfac = if (det < 0) -1 else 1;
        var r = col;
        if (qfac < 0) for (&r[2]) |*t| {
            t.* = -t.*;
        };
        for (0..32) |_| { // Higham: R <- 0.5 * (R + R^-T)
            const d_r = vec3.dot(r[0], vec3.cross(r[1], r[2]));
            if (!std.math.isFinite(d_r) or @abs(d_r) <= 1e-12) break;
            const u: [3][3]f64 = .{
                vec3.cross(r[1], r[2]),
                vec3.cross(r[2], r[0]),
                vec3.cross(r[0], r[1]),
            };
            var diff: f64 = 0;
            for (0..3) |j| for (0..3) |i| {
                const inv_t = u[j][i] / d_r;
                diff = @max(diff, @abs(r[j][i] - inv_t));
                r[j][i] = 0.5 * (r[j][i] + inv_t);
            };
            if (diff < 1e-12) break;
        }
        x = r[0];
        y = r[1];
        z = r[2];
    } else {
        x = col[0]; // collinear columns: any right-handed frame
        const dot01 = vec3.dot(x, col[1]);
        y = .{ col[1][0] - dot01 * x[0], col[1][1] - dot01 * x[1], col[1][2] - dot01 * x[2] };
        var yn = @sqrt(vec3.dot(y, y));
        if (!(yn > 1e-12)) {
            const axis: [3]f64 = if (@abs(x[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
            const d0 = vec3.dot(x, axis);
            y = .{ axis[0] - d0 * x[0], axis[1] - d0 * x[1], axis[2] - d0 * x[2] };
            yn = @sqrt(vec3.dot(y, y));
        }
        for (&y) |*t| t.* /= yn;
        z = vec3.cross(x, y);
        qfac = if (vec3.dot(z, col[2]) < 0) -1 else 1;
    }
    const r11 = x[0];
    const r21 = x[1];
    const r31 = x[2];
    const r12 = y[0];
    const r22 = y[1];
    const r32 = y[2];
    const r13 = z[0];
    const r23 = z[1];
    const r33 = z[2];
    var a = r11 + r22 + r33 + 1;
    var b: f64 = undefined;
    var c: f64 = undefined;
    var d: f64 = undefined;
    if (a > 0.5) {
        a = 0.5 * @sqrt(a);
        b = 0.25 * (r32 - r23) / a;
        c = 0.25 * (r13 - r31) / a;
        d = 0.25 * (r21 - r12) / a;
    } else {
        const xd = 1 + r11 - (r22 + r33);
        const yd = 1 + r22 - (r11 + r33);
        const zd = 1 + r33 - (r11 + r22);
        if (xd >= yd and xd >= zd) {
            b = 0.5 * @sqrt(@max(0, xd));
            a = 0.25 * (r32 - r23) / b;
            c = 0.25 * (r12 + r21) / b;
            d = 0.25 * (r13 + r31) / b;
        } else if (yd >= zd) {
            c = 0.5 * @sqrt(@max(0, yd));
            a = 0.25 * (r13 - r31) / c;
            b = 0.25 * (r12 + r21) / c;
            d = 0.25 * (r23 + r32) / c;
        } else {
            d = 0.5 * @sqrt(@max(0, zd));
            a = 0.25 * (r21 - r12) / d;
            b = 0.25 * (r13 + r31) / d;
            c = 0.25 * (r23 + r32) / d;
        }
        if (a < 0) {
            b = -b;
            c = -c;
            d = -d;
        }
    }
    return .{ .b = b, .c = c, .d = d, .qfac = qfac };
}

fn putF32(out: []u8, off: usize, x: f64) void {
    std.mem.writeInt(u32, out[off..][0..4], @bitCast(@as(f32, @floatCast(x))), .little);
}

fn putF64(out: []u8, off: usize, x: f64) void {
    std.mem.writeInt(u64, out[off..][0..8], @bitCast(x), .little);
}

pub const header_size_v1 = 352; // 348 + 4 byte extender
pub const header_size_v2 = 544; // 540 + 4 byte extender

fn voxOffset(v: core.Volume, header_size: usize) usize {
    return header_size + std.mem.alignForward(usize, v.header.extensions.len, 16);
}

// extensions follow the header
pub fn writeHeaderV1(v: core.Volume, out: *[header_size_v1]u8) void {
    @memset(out, 0);
    const h = v.header;
    const w = std.mem.writeInt;
    const lossy = std.math.lossyCast; // saturates (NIfTI-2 values into NIfTI-1)
    w(i32, out[0..4], 348, .little);
    out[39] = h.dim_info;
    w(i16, out[70..72], dtype_codes[@backingInt(v.dtype)], .little);
    w(i16, out[72..74], @intCast(v.dtype.size() * 8), .little);
    w(i16, out[74..76], lossy(i16, h.slice_start), .little);
    w(i16, out[40..42], v.ndim, .little);
    for (0..v.ndim) |i| w(i16, out[42 + 2 * i ..][0..2], @intCast(v.shape[i]), .little);
    for (v.ndim..7) |i| w(i16, out[42 + 2 * i ..][0..2], 1, .little);
    const qform = h.qform orelse v.affine;
    const q = affineToQuatern(qform);
    putF32(out, 76, q.qfac);
    for (0..7) |i| putF32(out, 80 + 4 * i, v.spacing[i]);
    putF32(out, 108, @floatFromInt(voxOffset(v, header_size_v1)));
    putF32(out, 112, v.scl_slope);
    putF32(out, 116, v.scl_inter);
    w(i16, out[120..122], lossy(i16, h.slice_end), .little);
    out[122] = h.slice_code;
    out[123] = h.xyzt_units;
    putF32(out, 124, v.cal_max);
    putF32(out, 128, v.cal_min);
    putF32(out, 132, h.slice_duration);
    putF32(out, 136, h.toffset);
    w(i16, out[252..254], lossy(i16, h.qform_code), .little);
    w(i16, out[254..256], lossy(i16, h.sform_code), .little);
    putF32(out, 256, q.b);
    putF32(out, 260, q.c);
    putF32(out, 264, q.d);
    for (0..3) |i| putF32(out, 268 + 4 * i, qform[i][3]);
    for (0..12) |i| putF32(out, 280 + 4 * i, v.affine[i / 4][i % 4]);
    @memcpy(out[344..348], "n+1\x00");
    out[348] = @intFromBool(h.extensions.len > 0);
}

pub fn writeHeaderV2(v: core.Volume, out: *[header_size_v2]u8) void {
    @memset(out, 0);
    const h = v.header;
    const w = std.mem.writeInt;
    w(i32, out[0..4], 540, .little);
    @memcpy(out[4..12], "n+2\x00\r\n\x1a\n");
    w(i16, out[12..14], dtype_codes[@backingInt(v.dtype)], .little);
    w(i16, out[14..16], @intCast(v.dtype.size() * 8), .little);
    w(i64, out[16..24], v.ndim, .little);
    for (0..v.ndim) |i| w(i64, out[24 + 8 * i ..][0..8], @intCast(v.shape[i]), .little);
    for (v.ndim..7) |i| w(i64, out[24 + 8 * i ..][0..8], 1, .little);
    const qform = h.qform orelse v.affine;
    const q = affineToQuatern(qform);
    putF64(out, 104, q.qfac);
    for (0..7) |i| putF64(out, 112 + 8 * i, v.spacing[i]);
    w(i64, out[168..176], @intCast(voxOffset(v, header_size_v2)), .little);
    putF64(out, 176, v.scl_slope);
    putF64(out, 184, v.scl_inter);
    putF64(out, 192, v.cal_max);
    putF64(out, 200, v.cal_min);
    putF64(out, 208, h.slice_duration);
    putF64(out, 216, h.toffset);
    w(i64, out[224..232], h.slice_start, .little);
    w(i64, out[232..240], h.slice_end, .little);
    w(i32, out[344..348], h.qform_code, .little);
    w(i32, out[348..352], h.sform_code, .little);
    putF64(out, 352, q.b);
    putF64(out, 360, q.c);
    putF64(out, 368, q.d);
    for (0..3) |i| putF64(out, 376 + 8 * i, qform[i][3]);
    for (0..12) |i| putF64(out, 400 + 8 * i, v.affine[i / 4][i % 4]);
    w(i32, out[496..500], h.slice_code, .little);
    w(i32, out[500..504], h.xyzt_units, .little);
    out[524] = h.dim_info;
    out[540] = @intFromBool(h.extensions.len > 0);
}

fn descripOffset(version: Version) usize {
    return if (version == .v1) 148 else 240;
}

fn auxFileOffset(version: Version) usize { // CLI comment
    return if (version == .v1) 228 else 320;
}

// BadExtensions never happens for blocks the reader returned
pub const SerializeError = error{ TooLargeForNifti1, DataSizeMismatch, BadExtensions, BadDims };
const Allocator = std.mem.Allocator;
const WriteError = SerializeError || Allocator.Error;

pub const SerializeOptions = struct {
    version: Version = .v1,
    comment: []const u8 = "", // longer text is cut to 23
};

pub fn serializeWith(gpa: Allocator, v: core.Volume, opt: SerializeOptions) WriteError![]u8 {
    if (v.ndim < 1 or v.ndim > 7) return error.BadDims;
    for (v.shape[0..v.ndim]) |d| {
        if (d < 1) return error.BadDims;
        if (opt.version == .v1) {
            if (d > std.math.maxInt(i16)) return error.TooLargeForNifti1;
        } else {
            if (d > std.math.maxInt(i64)) return error.BadDims;
        }
    }
    const vox = v.checkedVoxels() orelse return error.BadDims;
    const expected_bytes = std.math.mul(u64, vox, v.dtype.size()) catch
        return error.DataSizeMismatch;
    if (v.data.len != expected_bytes) return error.DataSizeMismatch;
    var it: ExtensionIterator = .{ .rest = v.header.extensions };
    while (it.next()) |_| {}
    if (it.rest.len != 0) return error.BadExtensions;
    const hdr_size: usize = if (opt.version == .v1) header_size_v1 else header_size_v2;
    const ext_padded = std.math.add(usize, v.header.extensions.len, 15) catch
        return error.BadExtensions;
    const hdr_len = std.math.add(usize, hdr_size, ext_padded & ~@as(usize, 15)) catch
        return error.BadExtensions;
    // v1 vox_offset is float32
    if (opt.version == .v1 and hdr_len > 1 << 28) return error.TooLargeForNifti1;
    if (opt.version == .v2 and hdr_len > std.math.maxInt(i64)) return error.BadExtensions;
    const total = std.math.add(usize, hdr_len, v.data.len) catch return error.OutOfMemory;
    const buf = try gpa.alloc(u8, total);
    if (opt.version == .v1) {
        writeHeaderV1(v, buf[0..header_size_v1]);
    } else writeHeaderV2(v, buf[0..header_size_v2]);
    const ext = buf[hdr_size..hdr_len];
    @memcpy(ext[0..v.header.extensions.len], v.header.extensions);
    @memset(ext[v.header.extensions.len..], 0);
    const n = @min(opt.comment.len, 23);
    @memcpy(buf[auxFileOffset(opt.version)..][0..n], opt.comment[0..n]);
    buf[descripOffset(opt.version)..][0..80].* = v.header.descrip;
    @memcpy(buf[hdr_len..], v.data);
    return buf;
}

test "qform written by affineToQuatern reproduces the affine" {
    const gpa = std.testing.allocator;
    const affines = [_][4][4]f64{
        // 90 deg about z, flipped z (left-handed)
        .{ .{ 0, -2, 0, 10 }, .{ 2, 0, 0, -20 }, .{ 0, 0, -3, 30 }, .{ 0, 0, 0, 1 } },
        .{ // 180 deg about z + tilt: a ~ 0 branches
            .{ -3.25, 0, 0, 104 },
            .{ 0, -3.25 * @cos(0.108), -3.6 * @sin(0.108), 144.9 },
            .{ 0, -3.25 * @sin(0.108), 3.6 * @cos(0.108), -62.7 },
            .{ 0, 0, 0, 1 },
        },
        // 180 deg about x and about y
        .{ .{ 1, 0, 0, 0 }, .{ 0, -2, 0, 0 }, .{ 0, 0, -3, 0 }, .{ 0, 0, 0, 1 } },
        .{ .{ -1, 0, 0, 0 }, .{ 0, 2, 0, 0 }, .{ 0, 0, -3, 0 }, .{ 0, 0, 0, 1 } },
    };
    var data: [2 * 2 * 2 * 2]u8 = @splat(0);
    for (affines) |affine| {
        var spacing: [7]f64 = @splat(1);
        for (0..3) |j| {
            const c = [3]f64{ affine[0][j], affine[1][j], affine[2][j] };
            spacing[j] = @sqrt(c[0] * c[0] + c[1] * c[1] + c[2] * c[2]);
        }
        const v: core.Volume = .{
            .dtype = .i16,
            .ndim = 3,
            .shape = .{ 2, 2, 2, 1, 1, 1, 1 },
            .spacing = spacing,
            .affine = affine,
            .data = &data,
        };
        inline for (.{ Version.v1, Version.v2 }) |ver| {
            const buf = try serializeWith(gpa, v, .{ .version = ver, .comment = "hi" });
            defer gpa.free(buf);
            const p = try parseWith(buf, .{}); // sform path
            try std.testing.expectEqual(null, p.volume.header.qform); // qform == sform
            for (0..4) |r| for (0..4) |c| {
                try std.testing.expectApproxEqAbs(affine[r][c], p.volume.affine[r][c], 1e-4);
            };
            const m = try gpa.dupe(u8, buf); // qform path: clear sform_code
            defer gpa.free(m);
            if (ver == .v1) {
                std.mem.writeInt(i16, m[254..256], 0, .little);
            } else std.mem.writeInt(i32, m[348..352], 0, .little);
            // a = sqrt(1 - |bcd|^2) is ill-conditioned near 180 deg
            const pq = try parseWith(m, .{});
            const tol: f64 = if (ver == .v1) 5e-3 else 1e-9;
            for (0..3) |r| for (0..4) |c| {
                try std.testing.expectApproxEqAbs(affine[r][c], pq.volume.affine[r][c], tol);
            };
        }
    }
}

test "descrip, xyzt_units and cal_min / cal_max are written and read back" {
    const gpa = std.testing.allocator;
    var data: [8 * 2]u8 = @splat(0);
    var v: core.Volume = .{
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ 2, 2, 2, 1, 1, 1, 1 },
        .cal_min = -3,
        .cal_max = 99,
        .data = &data,
    };
    for ([_]Version{ .v1, .v2 }) |ver| {
        const want: [80]u8 = @splat('x');
        v.header.descrip = want;
        const opt: SerializeOptions = .{ .version = ver, .comment = "c" };
        const buf = try serializeWith(gpa, v, opt);
        defer gpa.free(buf);
        const off = descripOffset(ver);
        try std.testing.expectEqualStrings(&want, buf[off..][0..80]);
        try std.testing.expectEqual(@as(u8, 10), buf[if (ver == .v1) 123 else 500]);
        try std.testing.expectEqual(@as(u8, 'c'), buf[auxFileOffset(ver)]);
        const p = try parseWith(buf, .{});
        try std.testing.expectEqual(@as(f64, -3), p.volume.cal_min);
        try std.testing.expectEqual(@as(f64, 99), p.volume.cal_max);
        try std.testing.expectEqualStrings(&want, &p.volume.header.descrip);
        v.header.descrip = @splat(0);
        const empty = try serializeWith(gpa, v, .{ .version = ver });
        defer gpa.free(empty);
        try std.testing.expectEqual(@as(u8, 0), empty[off]);
    }
}

test "header fields, a separate qform and extensions survive a write / read round trip" {
    const gpa = std.testing.allocator;
    var data: [8 * 2]u8 = @splat(7);
    var ext: [48]u8 = @splat(0); // code 4 (AFNI, 16 B) + code 44 (JSON, 32 B)
    std.mem.writeInt(i32, ext[0..4], 16, .little);
    std.mem.writeInt(i32, ext[4..8], 4, .little);
    @memcpy(ext[8..12], "afni");
    std.mem.writeInt(i32, ext[16..20], 32, .little);
    std.mem.writeInt(i32, ext[20..24], 44, .little);
    @memcpy(ext[24..33], "{\"a\": 1}\n");
    const qform: [4][4]f64 = .{ .{ -2, 0, 0, 5 }, .{ 0, 2, 0, -6 }, .{ 0, 0, 2, 7 }, .{ 0, 0, 0, 1 } };
    const v: core.Volume = .{
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ 2, 2, 2, 1, 1, 1, 1 },
        .spacing = .{ 2, 2, 2, 1, 1, 1, 1 },
        .affine = .{ .{ 2, 0, 0, 1 }, .{ 0, 2, 0, 2 }, .{ 0, 0, 2, 3 }, .{ 0, 0, 0, 1 } },
        .header = .{
            .sform_code = 4,
            .qform_code = 2,
            .qform = qform,
            .dim_info = 1 | 2 << 2 | 3 << 4,
            .slice_code = 3,
            .slice_start = 1,
            .slice_end = 6,
            .slice_duration = 0.25,
            .toffset = -1.5,
            .xyzt_units = 3 | 16, // micron, ms
            .extensions = &ext,
        },
        .data = &data,
    };
    for ([_]Version{ .v1, .v2 }) |ver| {
        const buf = try serializeWith(gpa, v, .{ .version = ver });
        defer gpa.free(buf);
        const p = try parseWith(buf, .{});
        const h = p.volume.header;
        try std.testing.expectEqualSlices(u8, &data, p.volume.data);
        try std.testing.expectEqual(v.affine, p.volume.affine);
        try std.testing.expectEqual(@as(i32, 4), h.sform_code);
        try std.testing.expectEqual(@as(i32, 2), h.qform_code);
        for (0..4) |r| for (0..4) |c| {
            try std.testing.expectApproxEqAbs(qform[r][c], h.qform.?[r][c], 1e-6);
        };
        const fields = .{
            "dim_info",       "slice_code", "slice_start", "slice_end",
            "slice_duration", "toffset",    "xyzt_units",
        };
        inline for (fields) |f| {
            try std.testing.expectEqual(@field(v.header, f), @field(h, f));
        }
        try std.testing.expectEqualSlices(u8, &ext, h.extensions);
        var it: ExtensionIterator = .{ .rest = h.extensions };
        try std.testing.expectEqual(@as(i32, 4), it.next().?.code);
        const json = it.next().?;
        try std.testing.expectEqual(@as(i32, 44), json.code);
        try std.testing.expectEqualStrings("{\"a\": 1}\n", json.data[0..9]);
        try std.testing.expectEqual(null, it.next());

        const m = try gpa.dupe(u8, buf);
        defer gpa.free(m);
        const hs: usize = if (ver == .v1) header_size_v1 else header_size_v2;
        std.mem.writeInt(i32, m[hs + 16 ..][0..4], 64, .little);
        if (ver == .v1) {
            std.mem.writeInt(i16, m[254..256], 0, .little);
        } else std.mem.writeInt(i32, m[348..352], 0, .little);
        const pm = try parseWith(m, .{});
        try std.testing.expectEqual(null, pm.volume.header.qform);
        try std.testing.expectApproxEqAbs(@as(f64, -2), pm.volume.affine[0][0], 1e-6);
        try std.testing.expectEqualSlices(u8, ext[0..16], pm.volume.header.extensions);
    }
    for ([_]usize{ 40, 52 }) |n| { // record overrunning the block, short tail
        var bad = v;
        var big: [52]u8 = @splat(0);
        @memcpy(big[0..48], &ext);
        bad.header.extensions = big[0..n];
        try std.testing.expectError(error.BadExtensions, serializeWith(gpa, bad, .{}));
    }
}

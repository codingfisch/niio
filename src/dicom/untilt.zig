// Gantry tilt correction (dcm2niix `_Tilt`): each slice is shifted in-plane (linear interpolation)
// so that the third axis becomes the plane normal. Uniform spacing only: the caller checks
// `Series.uneven_spacing`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const vec3 = core.vec3;
const dot = vec3.dot;

pub fn tiltDegrees(v: core.Volume) f64 { // degrees, 0 if degenerate
    const f = frame(v.affine) orelse return 0;
    return std.math.radiansToDegrees(std.math.acos(std.math.clamp(f.h / f.len, 0, 1)));
}

const Frame = struct {
    c: [3][3]f64, // affine columns
    n: [3]f64, // unit plane normal, along column 2
    h: f64, // distance between planes
    len: f64, // length of the slice step
    a: f64, // in-plane shift per slice in voxels along column 0
    b: f64, // ... along column 1
};

fn frame(m: [4][4]f64) ?Frame {
    var c: [3][3]f64 = undefined;
    for (0..3) |k| for (0..3) |i| {
        const x = m[i][k];
        if (!std.math.isFinite(x)) return null;
        c[k][i] = x;
    };
    const c0_sq = dot(c[0], c[0]);
    const c1_sq = dot(c[1], c[1]);
    const c2_sq = dot(c[2], c[2]);
    if (!(c0_sq > 0) or !(c1_sq > 0) or !(c2_sq > 0)) return null;
    var n = vec3.cross(c[0], c[1]);
    const nl = @sqrt(dot(n, n));
    if (!(nl > 0) or !std.math.isFinite(nl)) return null;
    for (&n) |*x| x.* /= nl;
    if (dot(n, c[2]) < 0) for (&n) |*x| {
        x.* = -x.*;
    };
    const h = dot(n, c[2]);
    const len = @sqrt(c2_sq);
    if (!(len > 0) or !std.math.isFinite(h) or !std.math.isFinite(len)) return null;
    var t: [3]f64 = undefined; // in-plane part of the slice step
    for (0..3) |i| t[i] = c[2][i] - h * n[i];
    const a = dot(t, c[0]) / c0_sq;
    const b = dot(t, c[1]) / c1_sq;
    if (!std.math.isFinite(a) or !std.math.isFinite(b)) return null;
    return .{ .c = c, .n = n, .h = h, .len = len, .a = a, .b = b };
}

fn read(dtype: core.DType, p: []const u8, i: usize) f64 {
    switch (dtype) {
        inline .u8, .i8, .u16, .i16, .u32, .i32, .f32, .f64 => |dt| {
            const T = dt.Type();
            const U = @Int(.unsigned, @bitSizeOf(T));
            const v: T = @bitCast(std.mem.readInt(U, p[i * @sizeOf(T) ..][0..@sizeOf(T)], .little));
            return if (comptime @typeInfo(T) == .float) v else @floatFromInt(v);
        },
        else => unreachable,
    }
}

fn write(dtype: core.DType, p: []u8, i: usize, x: f64) void {
    switch (dtype) {
        inline .u8, .i8, .u16, .i16, .u32, .i32, .f32, .f64 => |dt| {
            const T = dt.Type();
            const U = @Int(.unsigned, @bitSizeOf(T));
            const v: T = if (comptime @typeInfo(T) == .float) @floatCast(x) else core.satInt(T, @round(x));
            std.mem.writeInt(U, p[i * @sizeOf(T) ..][0..@sizeOf(T)], @bitCast(v), .little);
        },
        else => unreachable,
    }
}

// null if tilted less than `min_deg`, degenerate, single-slice or unsupported dtype; caller frees
// `data`
pub fn untilt(gpa: Allocator, v: core.Volume, min_deg: f64) Allocator.Error!?core.Volume {
    switch (v.dtype) {
        .u8, .i8, .u16, .i16, .u32, .i32, .f32, .f64 => {},
        else => return null,
    }
    if (v.ndim < 3 or v.ndim > 7) return null;
    const f = frame(v.affine) orelse return null;
    const deg = std.math.radiansToDegrees(std.math.acos(std.math.clamp(f.h / f.len, 0, 1)));
    if (!(deg >= min_deg)) return null;
    const nx = std.math.cast(usize, v.shape[0]) orelse return error.OutOfMemory;
    const ny = std.math.cast(usize, v.shape[1]) orelse return error.OutOfMemory;
    const nz = std.math.cast(usize, v.shape[2]) orelse return error.OutOfMemory;
    if (nx == 0 or ny == 0 or nz <= 1) return null;
    var nt: usize = 1;
    for (v.shape[3..v.ndim]) |s| {
        if (s == 0) return null;
        const ds = std.math.cast(usize, s) orelse return error.OutOfMemory;
        nt = std.math.mul(usize, nt, ds) catch return error.OutOfMemory;
    }
    const zl: f64 = @floatFromInt(nz - 1); // i' = i + k a, j' = j + k b, shifted to 0
    const lo_a = @min(0, zl * f.a);
    const lo_b = @min(0, zl * f.b);
    const span_x = @ceil(@max(0, zl * f.a) - lo_a);
    const span_y = @ceil(@max(0, zl * f.b) - lo_b);
    if (!std.math.isFinite(span_x) or !std.math.isFinite(span_y)) return null;
    const ox: usize = core.satInt(usize, span_x);
    const oy: usize = core.satInt(usize, span_y);
    const mx = std.math.add(usize, nx, ox) catch return error.OutOfMemory;
    const my = std.math.add(usize, ny, oy) catch return error.OutOfMemory;
    const size = v.dtype.size();
    const n_xy = core.mulAll(usize, .{ nx, ny }) orelse return error.OutOfMemory;
    const n_zt = core.mulAll(usize, .{ nz, nt }) orelse return error.OutOfMemory;
    const total = core.mulAll(usize, .{ n_xy, n_zt }) orelse return error.OutOfMemory;
    const in_bytes = core.mulAll(usize, .{ total, size }) orelse return error.OutOfMemory;
    if (v.data.len < in_bytes) return null;
    const m_xy = core.mulAll(usize, .{ mx, my }) orelse return error.OutOfMemory;
    const out_bytes = core.mulAll(usize, .{ m_xy, n_zt, size }) orelse return error.OutOfMemory;
    var lo: f64 = std.math.inf(f64); // fill value outside the original data: its minimum
    for (0..total) |i| lo = @min(lo, read(v.dtype, v.data, i));
    if (!std.math.isFinite(lo)) lo = 0;
    const out = try gpa.alloc(u8, out_bytes);
    errdefer gpa.free(out);
    for (0..nt) |t| for (0..nz) |k| {
        const shx = @as(f64, @floatFromInt(k)) * f.a - lo_a; // output position of original column 0
        const shy = @as(f64, @floatFromInt(k)) * f.b - lo_b;
        const src = (t * nz + k) * n_xy;
        const dst = (t * nz + k) * m_xy;
        for (0..my) |j| for (0..mx) |i| {
            const xo = @as(f64, @floatFromInt(i)) - shx;
            const yo = @as(f64, @floatFromInt(j)) - shy;
            var val = lo;
            const fnx: f64 = @floatFromInt(nx);
            const fny: f64 = @floatFromInt(ny);
            if (xo > -1 and yo > -1 and xo < fnx and yo < fny) {
                const x0: isize = @intFromFloat(@floor(xo));
                const y0: isize = @intFromFloat(@floor(yo));
                const fx = xo - @as(f64, @floatFromInt(x0));
                const fy = yo - @as(f64, @floatFromInt(y0));
                var acc: f64 = 0;
                for ([2]usize{ 0, 1 }) |dy| for ([2]usize{ 0, 1 }) |dx| {
                    const w = (if (dx == 0) 1 - fx else fx) * (if (dy == 0) 1 - fy else fy);
                    if (w == 0) continue;
                    const px = x0 + @as(isize, @intCast(dx));
                    const py = y0 + @as(isize, @intCast(dy));
                    const outside = px < 0 or py < 0 or px >= nx or py >= ny;
                    const s = if (outside) lo else read(
                        v.dtype,
                        v.data,
                        src + @as(usize, @intCast(py)) * nx + @as(usize, @intCast(px)),
                    );
                    acc += w * s;
                };
                val = acc;
            }
            write(v.dtype, out, dst + j * mx + i, val);
        };
    };
    // column 2 = normal * plane distance; output (0,0,0) sits at original (lo_a, lo_b, 0)
    var m = v.affine;
    for (0..3) |i| {
        m[i][2] = f.n[i] * f.h;
        m[i][3] = v.affine[i][3] + lo_a * f.c[0][i] + lo_b * f.c[1][i];
    }
    var r = v;
    r.affine = m;
    r.header.qform = null;
    r.shape[0] = mx;
    r.shape[1] = my;
    r.spacing[2] = f.h;
    r.data = out;
    return r;
}

test "untilt shifts slices and removes the shear" {
    const gpa = std.testing.allocator;
    var data: [48]i16 = @splat(0); // 45 deg tilt; feature in row 3 - k of slice k
    for (0..3) |k| data[k * 16 + (3 - k) * 4 + 1] = 100;
    var aff = core.Volume.identity;
    aff[1][2] = 1;
    const v: core.Volume = .{
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ 4, 4, 3, 1, 1, 1, 1 },
        .affine = aff,
        .data = std.mem.sliceAsBytes(&data),
    };
    try std.testing.expectApproxEqAbs(45.0, tiltDegrees(v), 1e-9);
    const r = (try untilt(gpa, v, 1)).?;
    defer gpa.free(r.data);
    try std.testing.expectEqual(@as(u64, 6), r.shape[1]); // 4 + 2 shifted rows
    try std.testing.expectApproxEqAbs(0.0, r.affine[0][2], 1e-12);
    try std.testing.expectApproxEqAbs(0.0, r.affine[1][2], 1e-12);
    const out = std.mem.bytesAsSlice(i16, r.data); // feature now in row 3 of every slice
    for (0..3) |k| {
        var row: usize = 99;
        for (0..6) |j| if (out[k * 24 + j * 4 + 1] == 100) {
            row = j;
        };
        try std.testing.expectEqual(@as(usize, 3), row);
    }
}

test "untilt: fractional tilt, f64, degenerate affine, and single slice do not crash" {
    const gpa = std.testing.allocator;
    var fdata: [3 * 3 * 3]f64 = @splat(10.0); // 0.5 voxel shift: once panicked in @intCast(-1)
    var aff = core.Volume.identity;
    aff[1][2] = 0.5;
    aff[0][2] = -0.3;
    const vf: core.Volume = .{
        .dtype = .f64,
        .ndim = 3,
        .shape = .{ 3, 3, 3, 1, 1, 1, 1 },
        .affine = aff,
        .header = .{ .qform = aff },
        .data = std.mem.sliceAsBytes(&fdata),
    };
    const r = (try untilt(gpa, vf, 1)).?;
    defer gpa.free(r.data);
    try std.testing.expectEqual(null, r.header.qform);
    try std.testing.expectApproxEqAbs(0.0, tiltDegrees(r), 1e-9);

    var degen = vf;
    degen.affine = @splat(.{ 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(f64, 0), tiltDegrees(degen));
    try std.testing.expectEqual(@as(?core.Volume, null), try untilt(gpa, degen, 1));
    var single = vf;
    single.shape[2] = 1;
    try std.testing.expectEqual(@as(?core.Volume, null), try untilt(gpa, single, 1));
}

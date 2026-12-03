const std = @import("std");

// cannot trap: NaN -> 0, saturates. For floats from files
pub fn satInt(comptime T: type, x: anytype) T {
    const F = @TypeOf(x);
    if (x != x) return 0;
    if (x <= @as(F, @floatFromInt(std.math.minInt(T)))) return std.math.minInt(T);
    // maxInt rounds up to 2^bits as float: still right
    if (x >= @as(F, @floatFromInt(std.math.maxInt(T)))) return std.math.maxInt(T);
    return @intFromFloat(x);
}

pub const DType = enum {
    u8,
    i8,
    u16,
    i16,
    u32,
    i32,
    u64,
    i64,
    f32,
    f64,
    rgb24, // keep last: dtype codes are part of the C ABI

    pub fn size(t: DType) usize {
        return switch (t) {
            .u8, .i8 => 1,
            .rgb24 => 3,
            .u16, .i16 => 2,
            .u32, .i32, .f32 => 4,
            .u64, .i64, .f64 => 8,
        };
    }

    pub fn Type(comptime t: DType) type {
        return switch (t) {
            .u8 => u8,
            .i8 => i8,
            .u16 => u16,
            .i16 => i16,
            .u32 => u32,
            .i32 => i32,
            .u64 => u64,
            .i64 => i64,
            .f32 => f32,
            .f64 => f64,
            .rgb24 => [3]u8,
        };
    }
};

// only needed to write the image back; defaults are what the writers emit for e.g. DICOM
pub const Header = struct {
    sform_code: i32 = 1, // 0 unknown, 1 scanner, 2 aligned, 3 Talairach, 4 MNI, 5 template
    qform_code: i32 = 1,
    // null = `affine`; set only if they differ by > 0.01 (above float32 / quaternion rounding)
    qform: ?[4][4]f64 = null,
    dim_info: u8 = 0, // frequency / phase / slice axis, 2 bits each
    slice_code: u8 = 0,
    slice_start: i64 = 0,
    slice_end: i64 = 0,
    slice_duration: f64 = 0,
    toffset: f64 = 0,
    xyzt_units: u8 = 2 | 8, // spatial | temporal code (mm + s)
    descrip: [80]u8 = @splat(0), // not NUL-terminated when all 80 bytes are used
    // little-endian (esize, ecode, data) records, a view into the loaded buffer like `Volume.data`
    extensions: []const u8 = &.{},
};

// `data` is little-endian, x-fastest, usually a read-only view into the input (see `Loaded`)
pub const Volume = struct {
    dtype: DType,
    ndim: u8,
    shape: [7]u64 = @splat(1),
    spacing: [7]f64 = @splat(1), // mm / s
    affine: [4][4]f64 = identity, // voxel (i,j,k,1) -> world mm, row-major
    scl_slope: f64 = 1, // value = raw * slope + inter
    scl_inter: f64 = 0,
    cal_min: f64 = 0, // scaled units, both 0 = none
    cal_max: f64 = 0,
    header: Header = .{},
    data: []const u8,

    pub const identity: [4][4]f64 = .{
        .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 },
    };

    // every reader applies this: slope 0 or NaN = no scaling, NaN intercept = 0
    pub fn normalizeScaling(v: *Volume) void {
        if (v.scl_slope == 0 or std.math.isNan(v.scl_slope)) {
            v.scl_slope = 1;
            v.scl_inter = 0;
        }
        if (std.math.isNan(v.scl_inter)) v.scl_inter = 0;
    }

    pub fn checkedVoxels(v: Volume) ?u64 {
        if (v.ndim < 1 or v.ndim > 7) return null;
        var n: u64 = 1;
        for (v.shape[0..v.ndim]) |s| {
            if (s == 0) return null;
            n = std.math.mul(u64, n, s) catch return null;
        }
        return n;
    }

    pub fn voxels(v: Volume) u64 {
        const ndim = @min(v.ndim, 7);
        if (ndim == 0) return 0;
        var n: u64 = 1;
        for (v.shape[0..ndim]) |s| n = n *| s;
        return n;
    }
};

pub const vec3 = struct {
    pub fn dot(a: [3]f64, b: [3]f64) f64 {
        return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    }

    pub fn cross(a: [3]f64, b: [3]f64) [3]f64 {
        return .{
            a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0],
        };
    }

    pub fn norm(a: [3]f64) [3]f64 { // unchanged if (almost) zero
        const l = @sqrt(dot(a, a));
        return if (l > 1e-12) .{ a[0] / l, a[1] / l, a[2] / l } else a;
    }

    pub fn axpy(a: f64, x: [3]f64, y: [3]f64) [3]f64 {
        return .{ y[0] + a * x[0], y[1] + a * x[1], y[2] + a * x[2] };
    }
};

pub fn mulAll(comptime T: type, xs: anytype) ?T { // null on overflow
    var acc: T = 1;
    inline for (xs) |x| {
        const v: T = std.math.cast(T, x) orelse return null;
        acc = std.math.mul(T, acc, v) catch return null;
    }
    return acc;
}

// Axis permutation + flip + cast (+ scl_slope / scl_inter) of the first three axes in one pass.
// Pure, wasm-safe code, except threading in `transform` (native only).
//
// While x stays the fastest axis whole rows are copied; else tiles over (output axis 0, output
// axis jq = input x) keep reads and writes within a few cache lines.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const Volume = core.Volume;
const threads = @import("threads.zig");

pub const Scale = struct { slope: f32, intercept: f32 };

// output axis w takes input axis `src[w]`, reversed if `flip[w]`; axes >= 3 stay
pub const Plan = struct {
    perm: [3]u8 = .{ 0, 1, 2 },
    flip: [3]bool = .{ false, false, false },
    to_f32: bool = false, // false: keep the stored type (`scale` must be null)
    scale: ?Scale = null,
};

// output axis w points along world axis `world[w]` (RAS+ x y z), towards + if `positive[w]`
pub const Axes = struct {
    world: [3]u2,
    positive: [3]bool,

    pub const ras: Axes = .{ .world = .{ 0, 1, 2 }, .positive = .{ true, true, true } };

    pub fn parse(codes: []const u8) ?Axes { // as nibabel: "RAS", "LPS", ..., any case
        if (codes.len != 3) return null;
        var r: Axes = undefined;
        var seen: [3]bool = @splat(false);
        for (codes, 0..) |ch, w| {
            const k = std.mem.indexOfScalar(u8, "RASLPI", std.ascii.toUpper(ch)) orelse return null;
            r.world[w] = @intCast(k % 3);
            r.positive[w] = k < 3;
            if (seen[k % 3]) return null;
            seen[k % 3] = true;
        }
        return r;
    }
};

// closest grid with orientation `axes` (RAS+: as nibabel's as_closest_canonical); `t` maps new
// voxel indices to stored ones: new affine = affine * t
pub const OrientPlan = struct { perm: [3]u8, flip: [3]bool, t: [4][4]f64 };

pub fn orientPlan(affine: [4][4]f64, shape: [3]u64, axes: Axes) OrientPlan {
    var norm: [3][3]f64 = undefined; // else thick slices dominate rotations
    for (0..3) |i| {
        const len = @sqrt(affine[0][i] * affine[0][i] + affine[1][i] * affine[1][i] +
            affine[2][i] * affine[2][i]);
        for (0..3) |wa| norm[wa][i] = if (len > 0) affine[wa][i] / len else 0;
    }
    var order: [9]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }; // strongest first, stable on ties
    std.sort.insertion(u8, &order, norm, strongerEntry);
    var src: [3]?u8 = @splat(null); // voxel axis along each world axis
    var used: [3]bool = @splat(false);
    for (order) |k| {
        const wa = k / 3;
        const i = k % 3;
        if (src[wa] == null and !used[i]) {
            src[wa] = i;
            used[i] = true;
        }
    }
    var r: OrientPlan = .{ .perm = undefined, .flip = undefined, .t = Volume.identity };
    for (0..3) |w| {
        const wa = axes.world[w];
        const i = src[wa].?;
        r.perm[w] = i;
        r.flip[w] = (affine[wa][i] < 0) == axes.positive[w];
        for (0..3) |row| r.t[row][w] = 0;
        r.t[i][w] = if (r.flip[w]) -1 else 1;
        if (r.flip[w] and shape[i] > 0) r.t[i][3] = @floatFromInt(shape[i] - 1);
    }
    return r;
}

fn strongerEntry(a: [3][3]f64, k: u8, l: u8) bool {
    return @abs(a[k / 3][k % 3]) > @abs(a[l / 3][l % 3]);
}

pub const Error = error{ BadPlan, OutputTooSmall, UnsupportedCast };

const tile = 32;

inline fn convertElem(comptime S: type, comptime D: type, comptime has_scale: bool, v: S, sc: Scale) D {
    if (comptime S == D and !has_scale) return v;
    var f: f32 = switch (comptime @typeInfo(S)) {
        .int => @floatFromInt(v),
        .float => @floatCast(v),
        else => unreachable,
    };
    if (comptime has_scale) f = f * sc.slope + sc.intercept;
    return f;
}

const Strides = struct {
    n: [3]usize, // output extents
    d: [3]isize, // input step per output step along each output axis, < 0 if flipped
    base: isize, // input offset of output voxel (0,0,0) of the first outer volume
    in_vol: usize, // elements per 3D input volume
    out_vol: usize,
    jq: usize, // output axis that is the input's fastest axis
};

fn checkPerm(perm: [3]u8) Error!void {
    var seen = [3]bool{ false, false, false };
    for (perm) |a| {
        if (a > 2 or seen[a]) return error.BadPlan;
        seen[a] = true;
    }
}

fn strides(shape: [7]u64, p: Plan) Error!Strides {
    try checkPerm(p.perm);
    var in_n: [3]usize = undefined;
    for (0..3) |i| {
        if (shape[i] == 0) return error.BadPlan;
        in_n[i] = std.math.cast(usize, shape[i]) orelse return error.BadPlan;
    }
    const xy = core.mulAll(usize, .{ in_n[0], in_n[1] }) orelse return error.BadPlan;
    const in_vol = core.mulAll(usize, .{ xy, in_n[2] }) orelse return error.BadPlan;
    if (in_vol > std.math.maxInt(isize)) return error.BadPlan;
    const stride = [3]usize{ 1, in_n[0], xy };
    var g: Strides = .{
        .n = undefined,
        .d = undefined,
        .base = 0,
        .in_vol = in_vol,
        .out_vol = in_vol,
        .jq = 0,
    };
    for (0..3) |w| {
        const a = p.perm[w];
        g.n[w] = in_n[a];
        const s: isize = @intCast(stride[a]);
        if (p.flip[w]) {
            g.base += @as(isize, @intCast(in_n[a] - 1)) * s;
            g.d[w] = -s;
        } else g.d[w] = s;
        if (a == 0) g.jq = w;
    }
    return g;
}

fn outRow(g: Strides, other: usize, jq: usize, uo: usize, uj: usize) usize {
    var u: [3]usize = undefined;
    u[other] = uo;
    u[jq] = uj;
    return (u[2] * g.n[1] + u[1]) * g.n[0];
}

inline fn interleaveLanes( // lo = x0 y0 x1 y1 .., hi = upper halves
    comptime W: usize,
    comptime D: type,
    x: @Vector(W, D),
    y: @Vector(W, D),
    comptime hi: bool,
) @Vector(W, D) {
    comptime var mask: [W]i32 = undefined;
    inline for (0..W) |j| {
        const k: i32 = @intCast(j / 2 + if (hi) W / 2 else 0);
        mask[j] = if (j % 2 == 0) k else ~k;
    }
    return @shuffle(D, x, y, mask);
}

inline fn transposeBlock(comptime W: usize, comptime D: type, v: *[W]@Vector(W, D)) void {
    const rounds = comptime std.math.log2_int(usize, W);
    inline for (0..rounds) |_| {
        var nv: [W]@Vector(W, D) = undefined;
        inline for (0..W / 2) |i| {
            nv[2 * i] = interleaveLanes(W, D, v[i], v[i + W / 2], false);
            nv[2 * i + 1] = interleaveLanes(W, D, v[i], v[i + W / 2], true);
        }
        v.* = nv;
    }
}

fn copyRowReversed( // the scalar loop does not vectorise
    comptime S: type,
    comptime D: type,
    comptime has_scale: bool,
    o: []align(1) D,
    src: []align(1) const S,
    sc: Scale,
) void {
    const n = o.len;
    var i: usize = 0;
    if (comptime @typeInfo(S) != .array) {
        const W = comptime @max(4, 32 / @sizeOf(S)); // 256 bit of source per step
        const VS = @Vector(W, S);
        const VD = @Vector(W, D);
        while (i + W <= n) : (i += W) {
            const v: VS = std.simd.reverseOrder(@as(VS, src[n - i - W ..][0..W].*));
            var f: VD = if (comptime S == D) v else switch (comptime @typeInfo(S)) {
                .int => @floatFromInt(v),
                .float => @floatCast(v),
                else => unreachable,
            };
            if (comptime has_scale) f = f * @as(VD, @splat(sc.slope)) + @as(VD, @splat(sc.intercept));
            o[i..][0..W].* = f;
        }
    }
    while (i < n) : (i += 1) o[i] = convertElem(S, D, has_scale, src[n - 1 - i], sc);
}

fn kernel(
    comptime S: type,
    comptime D: type,
    comptime has_scale: bool,
    in: []align(1) const S,
    out: []align(1) D,
    g: Strides,
    sc: Scale,
    oi: usize,
    lo: usize,
    hi: usize,
) void {
    const n0 = g.n[0];
    const base: isize = g.base + @as(isize, @intCast(oi * g.in_vol));
    const obase = oi * g.out_vol;
    if (g.jq == 0) { // x stays the fastest axis: whole rows, contiguous (or reversed) reads
        const d0 = g.d[0];
        for (lo..hi) |r2| for (0..g.n[1]) |r1| {
            const ib = base + @as(isize, @intCast(r1)) * g.d[1] + @as(isize, @intCast(r2)) * g.d[2];
            const o = out[obase + (r2 * g.n[1] + r1) * n0 ..][0..n0];
            if (d0 == 1) {
                const src = in[@intCast(ib)..][0..n0];
                for (o, src) |*x, v| x.* = convertElem(S, D, has_scale, v, sc);
            } else if (d0 == -1) {
                const first: usize = @intCast(ib - @as(isize, @intCast(n0 - 1)));
                copyRowReversed(S, D, has_scale, o, in[first..][0..n0], sc);
            }
        };
        return;
    }
    const jq = g.jq; // [lo, hi) restricts whichever of jq / other is output axis 2
    const other: usize = 3 - jq;
    const jlo: usize = if (jq == 2) lo else 0;
    const jhi: usize = if (jq == 2) hi else g.n[jq];
    const olo: usize = if (other == 2) lo else 0;
    const ohi: usize = if (other == 2) hi else g.n[other];
    const d0 = g.d[0];
    // source row stride a multiple of 4 KiB: all rows of a tile hit the same L1 sets (87 vs 4 ms
    // for a float volume with x from the slowest axis), so stage tiles through contiguous scratch
    if (@abs(d0) * @sizeOf(S) % 4096 == 0) {
        const stile = if (@sizeOf(D) <= 4) 64 else 32; // two scratch tiles stay within L1
        const djq = g.d[jq]; // +-1: the input's fastest axis
        var scratch: [stile][stile]D = undefined;
        var tr: [stile][stile]D = undefined;
        var uo = olo;
        while (uo < ohi) : (uo += 1) {
            var t0: usize = 0;
            while (t0 < n0) : (t0 += stile) {
                const rows = @min(t0 + stile, n0) - t0;
                var tj = jlo; // keeps each source stream sequential (prefetcher)
                while (tj < jhi) : (tj += stile) {
                    const m = @min(tj + stile, jhi) - tj;
                    for (0..rows) |r| {
                        const ib = base + @as(isize, @intCast(uo)) * g.d[other] +
                            @as(isize, @intCast(tj)) * djq + @as(isize, @intCast(t0 + r)) * d0;
                        if (djq == 1) {
                            const src = in[@intCast(ib)..][0..m];
                            for (scratch[r][0..m], src) |*x, v| x.* =
                                convertElem(S, D, has_scale, v, sc);
                        } else {
                            const first: usize = @intCast(ib - @as(isize, @intCast(m - 1)));
                            copyRowReversed(S, D, has_scale, scratch[r][0..m], in[first..][0..m], sc);
                        }
                    }
                    // transpose into `tr`, then write contiguous output rows: partial-line stores
                    // to rows a power of two apart would thrash L1
                    var c: usize = 0;
                    if (comptime @typeInfo(D) != .array) {
                        const W = comptime if (@sizeOf(D) >= 8) 4 else 8;
                        while (c + W <= m) : (c += W) {
                            var r0: usize = 0;
                            while (r0 + W <= rows) : (r0 += W) {
                                var v: [W]@Vector(W, D) = undefined;
                                inline for (0..W) |r| v[r] = scratch[r0 + r][c..][0..W].*;
                                transposeBlock(W, D, &v);
                                inline for (0..W) |k| tr[c + k][r0..][0..W].* = v[k];
                            }
                            for (c..c + W) |cc| for (r0..rows) |r| {
                                tr[cc][r] = scratch[r][cc];
                            };
                        }
                    }
                    for (c..m) |cc| for (0..rows) |r| {
                        tr[cc][r] = scratch[r][cc];
                    };
                    for (0..m) |cc| {
                        const row = obase + outRow(g, other, jq, uo, tj + cc) + t0;
                        @memcpy(out[row..][0..rows], tr[cc][0..rows]);
                    }
                }
            }
        }
        return;
    }
    var uo = olo;
    while (uo < ohi) : (uo += 1) {
        var tj = jlo;
        while (tj < jhi) : (tj += tile) {
            const tje = @min(tj + tile, jhi);
            var t0: usize = 0;
            while (t0 < n0) : (t0 += tile) {
                const t0e = @min(t0 + tile, n0);
                var uj = tj;
                while (uj < tje) : (uj += 1) {
                    const ib = base + @as(isize, @intCast(uo)) * g.d[other] +
                        @as(isize, @intCast(uj)) * g.d[jq];
                    const o = out[obase + outRow(g, other, jq, uo, uj) ..][0..n0];
                    var x0 = t0;
                    while (x0 < t0e) : (x0 += 1) {
                        const v = in[@intCast(ib + @as(isize, @intCast(x0)) * d0)];
                        o[x0] = convertElem(S, D, has_scale, v, sc);
                    }
                }
            }
        }
    }
}

const Job = struct {
    vol: core.Volume,
    out: []u8,
    plan: Plan,
    g: Strides,
    chunk: usize, // output rows (u2) per task
    chunks: usize, // tasks per outer volume
};

fn runChunk(comptime S: type, comptime D: type, comptime has_scale: bool, job: Job, t: usize) void {
    const oi = t / job.chunks;
    const lo = (t % job.chunks) * job.chunk;
    const hi = @min(lo + job.chunk, job.g.n[2]);
    const in = std.mem.bytesAsSlice(S, job.vol.data);
    const out = std.mem.bytesAsSlice(D, job.out);
    const sc = job.plan.scale orelse Scale{ .slope = 1, .intercept = 0 };
    kernel(S, D, has_scale, in, out, job.g, sc, oi, lo, hi);
}

fn transformChunk(job: Job, t: usize) void {
    if (!job.plan.to_f32) {
        switch (job.vol.dtype.size()) { // moves depend only on size: 5 kernels, not 11
            1 => runChunk(u8, u8, false, job, t),
            2 => runChunk(u16, u16, false, job, t),
            3 => runChunk([3]u8, [3]u8, false, job, t),
            4 => runChunk(u32, u32, false, job, t),
            8 => runChunk(u64, u64, false, job, t),
            else => unreachable,
        }
        return;
    }
    if (comptime builtin.os.tag == .freestanding) unreachable; // rejected in transform()
    switch (job.vol.dtype) {
        inline .u8, .i8, .u16, .i16, .u32, .i32, .u64, .i64, .f32, .f64 => |dt| {
            const S = dt.Type();
            if (job.plan.scale != null) {
                runChunk(S, f32, true, job, t);
            } else {
                runChunk(S, f32, false, job, t);
            }
        },
        .rgb24 => unreachable,
    }
}

pub fn transform(v: core.Volume, plan: Plan, out: []u8) Error!void {
    if (plan.scale != null and !plan.to_f32) return error.BadPlan;
    if (plan.to_f32 and v.dtype == .rgb24) return error.UnsupportedCast;
    if (comptime builtin.os.tag == .freestanding) {
        if (plan.to_f32) return error.UnsupportedCast;
    }
    if (v.ndim < 3 or v.ndim > 7) return error.BadPlan;
    const g = try strides(v.shape, plan);
    var outer: usize = 1;
    for (v.shape[3..v.ndim]) |s| {
        if (s == 0) return error.BadPlan;
        const ds = std.math.cast(usize, s) orelse return error.BadPlan;
        outer = std.math.mul(usize, outer, ds) catch return error.BadPlan;
    }
    const vox = core.mulAll(usize, .{ g.in_vol, outer }) orelse return error.BadPlan;
    if (vox > std.math.maxInt(isize)) return error.BadPlan;
    const need_in = core.mulAll(usize, .{ vox, v.dtype.size() }) orelse return error.BadPlan;
    const out_size: usize = if (plan.to_f32) 4 else v.dtype.size();
    const need_out = core.mulAll(usize, .{ vox, out_size }) orelse return error.BadPlan;
    if (v.data.len < need_in) return error.BadPlan;
    if (out.len < need_out) return error.OutputTooSmall;
    var vol = v;
    vol.data = v.data[0..need_in];
    // wasm must not even analyse `threads`
    const nthreads = if (comptime builtin.os.tag == .freestanding)
        1
    else if (vox < (1 << 18))
        1
    else
        threads.threadCount();
    var chunk = g.n[2]; // multiples of 64: tiles over axis 2 stay whole
    if (nthreads > 1 and outer < nthreads * 4) {
        const want = (nthreads * 4 + outer - 1) / outer;
        chunk = @max(1, (g.n[2] + want - 1) / want);
        if (chunk > 64) chunk = (chunk + 63) / 64 * 64;
    }
    const chunks = (g.n[2] + chunk - 1) / chunk;
    const job: Job = .{
        .vol = vol,
        .out = out[0..need_out],
        .plan = plan,
        .g = g,
        .chunk = chunk,
        .chunks = chunks,
    };
    if (builtin.os.tag != .freestanding and nthreads > 1) {
        threads.forEachInfallible(outer * chunks, job, transformChunk);
        return;
    }
    for (0..outer * chunks) |t| transformChunk(job, t);
}

// moves elements of 1, 2, 3, 4 or 8 bytes. `inv`: `data` is in the grid `plan` produced and `out`
// gets the original one. `data` and `out` must not overlap
pub fn moveElements(
    data: []const u8,
    shape: [7]u64,
    esize: usize,
    plan: Plan,
    inv: bool,
    out: []u8,
) Error!void {
    if (plan.to_f32 or plan.scale != null) return error.BadPlan;
    const dtype: core.DType = switch (esize) {
        1 => .u8,
        2 => .u16,
        3 => .rgb24,
        4 => .u32,
        8 => .u64,
        else => return error.BadPlan,
    };
    var n: usize = esize;
    for (shape) |d| {
        if (d == 0) return error.BadPlan;
        const dim = std.math.cast(usize, d) orelse return error.BadPlan;
        n = std.math.mul(usize, n, dim) catch return error.BadPlan;
    }
    if (n != data.len or out.len < n) return error.OutputTooSmall;
    const v: core.Volume = .{ .dtype = dtype, .ndim = 7, .shape = shape, .data = data };
    return if (inv) inverse(v, plan, out[0..n]) else transform(v, plan, out[0..n]);
}

pub fn inversePlan(p: Plan) Error!Plan { // only src / flip: casts are not invertible
    try checkPerm(p.perm);
    var q: Plan = .{};
    for (0..3) |w| {
        const a = p.perm[w];
        q.perm[a] = @intCast(w);
        q.flip[a] = p.flip[w];
    }
    return q;
}

// no cast: to_f32 / scale are BadPlan
pub fn inverse(v: core.Volume, plan: Plan, out: []u8) Error!void {
    if (plan.to_f32 or plan.scale != null) return error.BadPlan;
    return transform(v, try inversePlan(plan), out);
}

const perms = [_][3]u8{
    .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 },
};

fn checkShape(nx: usize, ny: usize, nz: usize) !void {
    const gpa = std.testing.allocator;
    const shape = [7]u64{ nx, ny, nz, 2, 1, 1, 1 };
    const n = nx * ny * nz * 2;
    const data = try gpa.alloc(i16, n);
    defer gpa.free(data);
    for (data, 0..) |*x, i| x.* = @intCast(@rem(@as(i32, @intCast(i)) * 37, 1000) - 500);
    const v: core.Volume = .{
        .dtype = .i16,
        .ndim = 4,
        .shape = shape,
        .data = std.mem.sliceAsBytes(data),
    };
    for (perms) |perm| for (0..8) |fl| {
        const flip = [3]bool{ fl & 1 != 0, fl & 2 != 0, fl & 4 != 0 };
        const plan: Plan = .{
            .perm = perm,
            .flip = flip,
            .to_f32 = true,
            .scale = .{ .slope = 0.5, .intercept = 3 },
        };
        const out = try gpa.alloc(f32, n);
        defer gpa.free(out);
        for ([_]u32{ 1, 3 }) |n_threads| {
            threads.override.store(n_threads, .monotonic);
            defer threads.override.store(0, .monotonic);
            @memset(out, -1e9);
            try transform(v, plan, std.mem.sliceAsBytes(out));
            const ne = [3]usize{ shape[perm[0]], shape[perm[1]], shape[perm[2]] };
            for (0..2) |t| for (0..ne[2]) |c| for (0..ne[1]) |b| for (0..ne[0]) |a| {
                const u = [3]usize{ a, b, c };
                var iv: [3]usize = undefined;
                for (0..3) |w| iv[perm[w]] = if (flip[w]) ne[w] - 1 - u[w] else u[w];
                const src: f32 = @floatFromInt(data[iv[0] + nx * (iv[1] + ny * (iv[2] + nz * t))]);
                const at = a + ne[0] * (b + ne[1] * (c + ne[2] * t));
                try std.testing.expectEqual(src * 0.5 + 3, out[at]);
            };
        }
    };
}

test "transform matches a naive permute/flip/cast (direct and staged tiles)" {
    try checkShape(37, 7, 3); // direct tiles only
    try checkShape(64, 64, 5); // i16: slowest-axis stride 8 KiB -> staged tiles (4 KiB aliasing)
    try checkShape(256, 40, 3); // extents that are not tile multiples, stride 20 KiB
    try checkShape(40, 256, 3);
    try checkShape(1024, 2, 13); // staged, extents that are not multiples of the 8-lane transpose
    try checkShape(2048, 1, 11);
}

fn testValue(comptime D: type, n: usize) D {
    return if (@typeInfo(D) == .float) @floatFromInt(n) else @intCast(n);
}

test "in-register transpose" {
    inline for (.{ .{ 8, f32 }, .{ 4, f64 }, .{ 8, i16 } }) |wd| {
        const W = wd[0];
        const D = wd[1];
        var v: [W]@Vector(W, D) = undefined;
        for (0..W) |r| {
            var row: [W]D = undefined;
            for (&row, 0..) |*x, c| x.* = testValue(D, r * 10 + c);
            v[r] = row;
        }
        transposeBlock(W, D, &v);
        for (0..W) |r| {
            const row: [W]D = v[r];
            for (row, 0..) |x, c| try std.testing.expectEqual(testValue(D, c * 10 + r), x);
        }
    }
}

test "RAS plan: identity, flips and permutations" {
    var r = orientPlan(Volume.identity, .{ 4, 5, 6 }, .ras);
    try std.testing.expectEqual([3]u8{ 0, 1, 2 }, r.perm);
    try std.testing.expectEqual([3]bool{ false, false, false }, r.flip);
    // world x = -k, y = -i, z = +j (PIR-like)
    const a: [4][4]f64 = .{ .{ 0, 0, -1, 0 }, .{ -1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 0, 1 } };
    r = orientPlan(a, .{ 4, 5, 6 }, .ras);
    try std.testing.expectEqual([3]u8{ 2, 0, 1 }, r.perm);
    try std.testing.expectEqual([3]bool{ true, true, false }, r.flip);
    for (0..3) |row| for (0..3) |col| { // a * t is diagonal and positive
        var x: f64 = 0;
        for (0..4) |k| x += a[row][k] * r.t[k][col];
        try std.testing.expectEqual(if (row == col) @as(f64, 1) else 0, x);
    };
}

test "orientPlan: axis codes" {
    try std.testing.expectEqual(null, Axes.parse("RAR"));
    try std.testing.expectEqual(null, Axes.parse("RA"));
    try std.testing.expectEqual(null, Axes.parse("RAX"));
    const lps = Axes.parse("lps").?;
    var r = orientPlan(Volume.identity, .{ 4, 5, 6 }, lps);
    try std.testing.expectEqual([3]u8{ 0, 1, 2 }, r.perm);
    try std.testing.expectEqual([3]bool{ true, true, false }, r.flip);
    const a: [4][4]f64 = .{ .{ 0, 0, -1, 0 }, .{ -1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 0, 1 } };
    r = orientPlan(a, .{ 4, 5, 6 }, Axes.parse("PIR").?);
    try std.testing.expectEqual([3]u8{ 0, 1, 2 }, r.perm);
    try std.testing.expectEqual([3]bool{ false, true, true }, r.flip);
    r = orientPlan(a, .{ 4, 5, 6 }, Axes.parse("SRA").?);
    const want: [3][3]f64 = .{ .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 } };
    for (0..3) |row| for (0..3) |col| {
        var x: f64 = 0;
        for (0..4) |k| x += a[row][k] * r.t[k][col];
        try std.testing.expectEqual(want[row][col], x);
    };
}

test "inverse of transform is the identity: 6 permutations x 8 flips, odd sizes, all dtypes" {
    const gpa = std.testing.allocator;
    const dtypes = [_]core.DType{ .u8, .i16, .f32, .f64, .rgb24 };
    const shapes = [_][3]u64{ .{ 5, 3, 7 }, .{ 1, 4, 3 }, .{ 33, 2, 9 }, .{ 64, 3, 2 } };
    for (shapes) |sh| for (dtypes) |dt| for (perms) |perm| for (0..8) |fl| {
        const plan: Plan = .{ .perm = perm, .flip = .{ fl & 1 != 0, fl & 2 != 0, fl & 4 != 0 } };
        const vox = sh[0] * sh[1] * sh[2] * 2; // two volumes
        const nbytes = vox * dt.size();
        const a = try gpa.alignedAlloc(u8, .@"8", nbytes);
        defer gpa.free(a);
        const b = try gpa.alignedAlloc(u8, .@"8", nbytes);
        defer gpa.free(b);
        const c = try gpa.alignedAlloc(u8, .@"8", nbytes);
        defer gpa.free(c);
        for (a, 0..) |*x, i| x.* = @truncate(i *% 2654435761 >> 7);
        const shape: [7]u64 = .{ sh[0], sh[1], sh[2], 2, 1, 1, 1 };
        const v: core.Volume = .{ .dtype = dt, .ndim = 4, .shape = shape, .data = a };
        try transform(v, plan, b);
        var vb = v;
        vb.shape = .{ sh[perm[0]], sh[perm[1]], sh[perm[2]], 2, 1, 1, 1 };
        vb.data = b;
        try inverse(vb, plan, c);
        try std.testing.expectEqualSlices(u8, a, c);
    };
    const empty: core.Volume = .{ .dtype = .u8, .ndim = 3, .data = &.{} };
    try std.testing.expectError(error.BadPlan, inverse(empty, .{ .to_f32 = true }, &.{}));
}

test "RAS plan + transform + inverse reproduce the volume for oblique and flipped affines" {
    const gpa = std.testing.allocator;
    const affines = [_][4][4]f64{
        .{ .{ 0, 0, -1, 0 }, .{ -1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 0, 1 } },
        .{ .{ -2, 0.1, 0, 5 }, .{ 0.05, 3, 0.2, 6 }, .{ 0, -0.3, -4, 7 }, .{ 0, 0, 0, 1 } },
        .{ .{ 0.2, 0.1, 3, 0 }, .{ 2, 0.3, 0, 0 }, .{ 0.1, -4, 0.2, 0 }, .{ 0, 0, 0, 1 } },
    };
    const sh = [3]u64{ 7, 5, 3 };
    var data: [7 * 5 * 3 * 2]u8 align(8) = undefined;
    for (&data, 0..) |*x, i| x.* = @truncate(i * 31 + 7);
    for (affines) |aff| {
        const r = orientPlan(aff, sh, .ras);
        const plan: Plan = .{ .perm = r.perm, .flip = r.flip };
        const shape: [7]u64 = .{ sh[0], sh[1], sh[2], 1, 1, 1, 1 };
        const v: core.Volume = .{ .dtype = .i16, .ndim = 3, .shape = shape, .data = &data };
        const b = try gpa.alignedAlloc(u8, .@"2", data.len);
        defer gpa.free(b);
        const c = try gpa.alignedAlloc(u8, .@"2", data.len);
        defer gpa.free(c);
        try transform(v, plan, b);
        var vb = v;
        vb.shape = .{ sh[r.perm[0]], sh[r.perm[1]], sh[r.perm[2]], 1, 1, 1, 1 };
        vb.data = b;
        try inverse(vb, plan, c);
        try std.testing.expectEqualSlices(u8, &data, c);
    }
}

test "reorient edge cases: unaligned f64, oversized out, invalid dims, anisotropic orientPlan" {
    const gpa = std.testing.allocator;
    const raw = try gpa.alloc(u8, 4 + 2 * 2 * 2 * 8); // unaligned, like vox_offset 348
    defer gpa.free(raw);
    for (0..8) |i| {
        const f: f64 = @floatFromInt(i + 1);
        std.mem.writeInt(u64, raw[4 + i * 8 ..][0..8], @bitCast(f), .little);
    }
    const v: core.Volume = .{
        .dtype = .f64,
        .ndim = 3,
        .shape = .{ 2, 2, 2, 1, 1, 1, 1 },
        .data = raw[4..],
    };
    const out = try gpa.alloc(u8, 4 + 8 * 8 + 3); // unaligned + non-multiple-of-8 excess
    defer gpa.free(out);
    try transform(v, .{ .perm = .{ 2, 1, 0 }, .flip = .{ true, false, false } }, out[4..]);
    const cast = moveElements(raw[4..], v.shape, 8, .{ .to_f32 = true }, false, out[4..]);
    try std.testing.expectError(error.BadPlan, cast);

    var bad = v;
    bad.ndim = 8;
    try std.testing.expectError(error.BadPlan, transform(bad, .{}, out));
    bad = v;
    bad.shape[1] = 0;
    try std.testing.expectError(error.BadPlan, transform(bad, .{}, out));
    bad = v;
    bad.data = raw[4 .. raw.len - 1];
    try std.testing.expectError(error.BadPlan, transform(bad, .{}, out));

    const aniso: [4][4]f64 = .{ // anisotropic rotation, third column tilted toward x
        .{ 0.71, 0.40, 5.8, 0 },
        .{ -0.70, 0.45, 5.8, 0 },
        .{ 0.05, -0.80, 5.7, 0 },
        .{ 0, 0, 0, 1 },
    };
    const p = orientPlan(aniso, .{ 10, 10, 10 }, .ras);
    try std.testing.expectEqual([3]u8{ 0, 2, 1 }, p.perm);
}

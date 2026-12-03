// Series assembly: expands mosaics / enhanced frames into slices, groups them into acquisitions,
// orders them along the slice normal, detects 3D vs 4D and builds the voxel -> world affine
// (RAS+, x = DICOM column, y = row, z = slice).
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const vec3 = core.vec3;
const parse = @import("parse.zig");
const pixels = @import("pixels.zig");
const sidecar = @import("sidecar.zig");
const charset = @import("charset.zig");
const Image = parse.Image;
// native only
const threads = if (builtin.os.tag != .freestanding) @import("../threads.zig") else struct {};

// only linear rescale is applied: LUT series are skipped
pub const Error = error{ InconsistentSeries, NoPosition, UnsupportedModalityLut } || pixels.Error;

pub const Series = struct {
    volume: core.Volume, // `data` owned
    series_number: i32,
    description: [:0]u8, // UTF-8, NUL-terminated for C
    tr_ms: f64,
    te_ms: f64,
    b_values: []f64, // one per volume (-1 if unknown), owned
    b_vectors: [][3]f64, // world (RAS) unit vectors, 0 for b=0 / unknown, owned
    meta: sidecar.Meta, // owned
    uneven_spacing: bool, // the affine then uses the mean step
    overlay: []u8 = &.{}, // group 6000, 0/1 per voxel, empty if none, owned
    // source of every slice in storage order (volume * nz + z): index into `convert`'s files, frame
    // or mosaic tile within it, and NUL-terminated SOP instance UIDs concatenated. Owned
    src_files: []u32 = &.{},
    src_frames: []u32 = &.{},
    sop_uids: []u8 = &.{},
    n_files: u32 = 0, // number of distinct files that contributed

    pub fn isDiffusion(s: Series) bool {
        for (s.b_values) |b| if (b > 0) return true;
        return false;
    }

    pub fn bvecsFsl(s: Series, gpa: Allocator) Allocator.Error![][3]f64 {
        const frame = FslFrame.init(s.volume.affine);
        const out = try gpa.alloc([3]f64, s.b_vectors.len);
        for (s.b_vectors, out) |g, *o| o.* = frame.apply(g);
        return out;
    }

    pub fn deinit(s: *Series, gpa: Allocator) void {
        gpa.free(@constCast(s.volume.data));
        gpa.free(s.description);
        gpa.free(s.b_values);
        gpa.free(s.b_vectors);
        gpa.free(s.overlay);
        gpa.free(s.src_files);
        gpa.free(s.src_frames);
        gpa.free(s.sop_uids);
        s.meta.deinit();
    }
};

pub const Skipped = struct {
    series_number: i32,
    description: [:0]u8, // UTF-8
    reason: anyerror,
};

pub const Result = struct {
    series: []Series,
    skipped: []Skipped,

    pub fn deinit(r: Result, gpa: Allocator) void {
        for (r.series) |*s| @constCast(s).deinit(gpa);
        gpa.free(r.series);
        for (r.skipped) |s| gpa.free(s.description);
        gpa.free(r.skipped);
    }
};

const Slice = struct {
    img_idx: u32,
    frame_idx: u32, // frame index (enhanced) or tile index (mosaic)
    pos: [3]f64,
    normal_pos: f64, // position along the slice normal
    // temporal position / volume index, instance, acquisition time, acq. number * 65536 + frame
    keys: [4]f64,
    class: u64 = 0, // per-frame image type / echo hash (enhanced multi-frame)
    iop: [6]f64 = .{ 0, 0, 0, 0, 0, 0 }, // own orientation (enhanced frames); zero: the image's
    isotropic: bool = false, // trace / ADC, kept apart from directional
    z: u32 = 0,
    vol: u32 = 0,
};

fn typeHash(s: []const u8) u64 { // GE CT mixes images with and without "ADD"
    var h: u64 = 0;
    var it = std.mem.tokenizeScalar(u8, s, '\\');
    while (it.next()) |t| {
        if (std.mem.eql(u8, t, "ADD")) continue;
        h = std.hash.Wyhash.hash(h, t);
    }
    return h;
}

fn xaBucket(series_number: i32) i32 {
    return @divTrunc(series_number, 1000);
}

const Key = struct { // slices share a volume only if all of this matches
    uid: []const u8,
    itype: u64, // hash of the ImageType tokens that matter (see `typeHash`)
    v: Values,

    const Values = struct {
        number: i32,
        rows: u32,
        cols: u32,
        bits: u16,
        repr: u16,
        samples: u16,
        float_pixels: bool,
        echo: i32,
        mosaic_n: u32,
        tile_w: u32,
        tile_h: u32,
        iop: [6]i32, // image orientation in 1/1000
        variant: u8,
        class: u64,
    };

    // Siemens XA "Interoperability": every volume is its own series (number = 1000 * series +
    // volume, AcquisitionNumber = volume). Merged back, as dcm2niix does
    fn isXaSplitVolume(img: *const Image) bool {
        return std.mem.indexOf(u8, img.software, "MR XA") != null and
            img.series_number >= 1000 and img.n_frames <= 1 and
            img.acq_number > 0 and img.acq_number == @mod(img.series_number, 1000);
    }

    fn fromImage(img: *const Image, variant: u8, class: u64, xa: bool) Key {
        return .{
            .uid = if (xa) "" else img.series_uid,
            .itype = typeHash(img.image_type),
            .v = .{
                .number = if (xa) xaBucket(img.series_number) else img.series_number,
                .rows = img.rows,
                .cols = img.cols,
                .bits = img.bits_alloc,
                .repr = img.pixel_repr,
                .samples = img.samples,
                .float_pixels = img.float_pixels,
                .echo = img.echo,
                .mosaic_n = img.mosaic_n,
                .tile_w = img.tile_w,
                .tile_h = img.tile_h,
                .iop = roundIop(img.iop),
                .variant = variant,
                .class = class,
            },
        };
    }

    fn eql(a: Key, b: Key) bool {
        return std.mem.eql(u8, a.uid, b.uid) and a.itype == b.itype and std.meta.eql(a.v, b.v);
    }

    fn lessThan(a: Key, b: Key) bool { // total order, independent of file order
        if (a.v.number != b.v.number) return a.v.number < b.v.number;
        const u = std.mem.order(u8, a.uid, b.uid);
        if (u != .eq) return u == .lt;
        if (a.itype != b.itype) return a.itype < b.itype;
        if (a.v.echo != b.v.echo) return a.v.echo < b.v.echo;
        if (a.v.variant != b.v.variant) return a.v.variant < b.v.variant;
        if (a.v.class != b.v.class) return a.v.class < b.v.class;
        const iop_ord = std.mem.order(i32, &a.v.iop, &b.v.iop);
        if (iop_ord != .eq) return iop_ord == .lt;
        if (a.v.rows != b.v.rows) return a.v.rows < b.v.rows;
        if (a.v.cols != b.v.cols) return a.v.cols < b.v.cols;
        if (a.v.bits != b.v.bits) return a.v.bits < b.v.bits;
        if (a.v.repr != b.v.repr) return a.v.repr < b.v.repr;
        if (a.v.samples != b.v.samples) return a.v.samples < b.v.samples;
        if (a.v.float_pixels != b.v.float_pixels) return !a.v.float_pixels and b.v.float_pixels;
        if (a.v.mosaic_n != b.v.mosaic_n) return a.v.mosaic_n < b.v.mosaic_n;
        if (a.v.tile_w != b.v.tile_w) return a.v.tile_w < b.v.tile_w;
        return a.v.tile_h < b.v.tile_h;
    }

    const MapContext = struct {
        pub fn hash(_: MapContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(k.itype);
            h.update(k.uid);
            std.hash.autoHash(&h, k.v);
            return h.final();
        }
        pub fn eql(_: MapContext, a: Key, b: Key) bool {
            return a.eql(b);
        }
    };
};

const Group = struct {
    key: Key,
    slices: std.ArrayList(Slice) = .empty,

    fn lessThan(_: void, a: Group, b: Group) bool {
        return a.key.lessThan(b.key);
    }
};

// FSL: world directions along the stored voxel axes, x flipped if the affine is right-handed
pub const FslFrame = struct {
    inv: [3][3]f64,
    det: f64,

    pub fn init(a: [4][4]f64) FslFrame {
        var m = [3][3]f64{
            .{ a[0][0], a[0][1], a[0][2] },
            .{ a[1][0], a[1][1], a[1][2] },
            .{ a[2][0], a[2][1], a[2][2] },
        };
        for (0..3) |j| {
            const l = @sqrt(m[0][j] * m[0][j] + m[1][j] * m[1][j] + m[2][j] * m[2][j]);
            if (l > 1e-12) for (0..3) |i| {
                m[i][j] /= l;
            };
        }
        const det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
            m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
            m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
        var inv: [3][3]f64 = undefined; // adjugate / det
        for (0..3) |i| for (0..3) |j| {
            const r0 = (j + 1) % 3;
            const r1 = (j + 2) % 3;
            const c0 = (i + 1) % 3;
            const c1 = (i + 2) % 3;
            inv[i][j] = (m[r0][c0] * m[r1][c1] - m[r0][c1] * m[r1][c0]) / det; // cofactor of (j, i)
        };
        return .{ .inv = inv, .det = det };
    }

    pub fn apply(f: FslFrame, w: [3]f64) [3]f64 {
        var v: [3]f64 = undefined;
        for (0..3) |i| v[i] = dot(f.inv[i], w);
        v = norm(v);
        if (f.det > 0) v[0] = -v[0];
        return v;
    }
};

const dot = vec3.dot;
const cross = vec3.cross;
const norm = vec3.norm;
const axpy = vec3.axpy;

fn tileGrid(img: *const Image) ?[2]u32 { // null if `mosaic_n` tiles do not fit
    var grid: [2]u32 = undefined;
    if (img.tile_w > 0 and img.tile_h > 0) {
        grid = .{ img.cols / img.tile_w, img.rows / img.tile_h };
    } else {
        var s: u32 = 1; // smallest square grid holding all tiles
        while (@as(u64, s) * s < img.mosaic_n) s += 1;
        grid = .{ s, s };
    }
    if (grid[0] == 0 or grid[1] == 0) return null;
    if (img.cols / grid[0] == 0 or img.rows / grid[1] == 0) return null;
    if (@as(u64, grid[0]) * grid[1] < img.mosaic_n) return null;
    return grid;
}

fn slicePitch(img: *const Image) f64 { // fallback without positions, as dcm2niix
    if (img.slice_spacing > 0) return img.slice_spacing;
    return if (img.thickness > 0) img.thickness else 1;
}

// null for classic single frames and mosaics
fn enhancedFrame(img: *const Image, frame_idx: u32) ?parse.Frame {
    if (img.mosaic_n > 1 or frame_idx >= img.frames.len) return null;
    return img.frames[frame_idx];
}

fn frameB(img: *const Image, f: parse.Frame) f64 {
    return if (f.b_value >= 0) f.b_value else img.b_value;
}

fn rowCol(iop: [6]f64) [2][3]f64 {
    return .{ iop[0..3].*, iop[3..6].* };
}

fn roundIop(v: [6]f64) [6]i32 {
    var o: [6]i32 = undefined;
    for (&o, v) |*q, x| q.* = core.satInt(i32, @round(x * 1000));
    return o;
}

fn appendSlices(gpa: Allocator, list: *std.ArrayList(Slice), img: *const Image, idx: u32) !void {
    const r, const c = rowCol(img.iop);
    const n = norm(cross(r, c));
    const base = [4]f64{ // Philips may renumber AcquisitionNumber per slice
        @floatFromInt(img.temporal_pos),
        @floatFromInt(img.instance_number),
        img.acq_time,
        @as(f64, @floatFromInt(img.acq_number)) * 65536,
    };
    if (img.mosaic_n > 1) {
        const uih = img.tile_w > 0 and img.frames.len >= img.mosaic_n and img.frames[0].has_ipp;
        if (!img.has_ipp and !uih) return Error.NoPosition;
        const grid = tileGrid(img) orelse return Error.InconsistentSeries;
        const tile_cols: f64 = @floatFromInt(img.cols / grid[0]);
        const tile_rows: f64 = @floatFromInt(img.rows / grid[1]);
        // IPP: corner of mosaic, first tile centred in it
        const cols: f64 = @floatFromInt(img.cols);
        const rows: f64 = @floatFromInt(img.rows);
        var p0 = axpy(img.pixel_spacing[1] * (cols - tile_cols) / 2, r, img.ipp);
        p0 = axpy(img.pixel_spacing[0] * (rows - tile_rows) / 2, c, p0);
        const dz = slicePitch(img);
        const sn = img.slice_normal;
        const dir = if (dot(sn, sn) > 0.5) norm(sn) else n;
        for (0..img.mosaic_n) |k| {
            const kf: f64 = @floatFromInt(k);
            const pos = if (uih) img.frames[k].ipp else axpy(dz * kf, dir, p0);
            try list.append(gpa, .{
                .img_idx = idx,
                .frame_idx = @intCast(k),
                .pos = pos,
                .normal_pos = dot(pos, n),
                .keys = base,
            });
        }
    } else if (img.n_frames > 1) {
        for (0..img.n_frames) |k| {
            const f = enhancedFrame(img, @intCast(k)) orelse parse.Frame{};
            // localizers: other orientations form own series
            const fi = if (f.iop[0] != 0 or f.iop[1] != 0 or f.iop[2] != 0) f.iop else img.iop;
            const same = std.mem.eql(i32, &roundIop(fi), &roundIop(img.iop));
            const fn_ = if (same) n else norm(cross(fi[0..3].*, fi[3..6].*));
            const step = if (img.thickness > 0) img.thickness else 1;
            const pos = if (f.has_ipp)
                f.ipp
            else if (img.has_ipp)
                axpy(@as(f64, @floatFromInt(k)) * step, fn_, img.ipp)
            else
                return Error.NoPosition;
            var keys = base;
            // last dimension index first: puts Philips b=0 last and keeps ASL frames in file order
            keys[0] = @floatFromInt(f.volume_index);
            keys[1] = f.acq_datetime;
            keys[2] = if (f.time_index != 0) @floatFromInt(f.time_index) else base[0];
            keys[3] += @floatFromInt(k);
            const b = frameB(img, f);
            const iop_bytes = std.mem.asBytes(&roundIop(fi));
            const iop_class: u64 = if (same) 0 else std.hash.Wyhash.hash(7, iop_bytes);
            try list.append(gpa, .{
                .img_idx = idx,
                .frame_idx = @intCast(k),
                .pos = pos,
                .normal_pos = dot(pos, fn_),
                .keys = keys,
                .isotropic = f.isotropic and b > 0,
                .class = f.class ^ img.shared_class ^ iop_class,
                .iop = fi,
            });
        }
    } else {
        const f0 = enhancedFrame(img, 0); // 1-frame enhanced keeps flags in `frames[0]`
        const ipp = if (img.has_ipp)
            img.ipp
        else if (f0 != null and f0.?.has_ipp)
            f0.?.ipp
        else
            return Error.NoPosition;
        const iso = if (f0) |fr|
            (fr.isotropic or img.isotropic) and frameB(img, fr) > 0
        else
            img.isotropic and img.b_value > 0;
        const cls = if (f0) |fr| fr.class ^ img.shared_class else img.shared_class;
        try list.append(gpa, .{
            .img_idx = idx,
            .frame_idx = 0,
            .pos = ipp,
            .normal_pos = dot(ipp, n),
            .keys = base,
            .isotropic = iso,
            .class = cls,
        });
    }
}

fn seriesName(img: *const Image) []const u8 {
    return if (img.series_desc.len > 0) img.series_desc else img.protocol;
}

fn addSkipped(
    gpa: Allocator,
    list: *std.ArrayList(Skipped),
    img: *const Image,
    e: anyerror,
) Allocator.Error!void {
    const name = try charset.decode(gpa, img.charset, seriesName(img));
    errdefer gpa.free(name);
    try list.append(gpa, .{ .series_number = img.series_number, .description = name, .reason = e });
}

fn lessTemporal(a: Slice, b: Slice, images: []const Image) bool {
    inline for (0..4) |i| if (a.keys[i] != b.keys[i]) return a.keys[i] < b.keys[i];
    const u = std.mem.order(u8, images[a.img_idx].sop_uid, images[b.img_idx].sop_uid);
    if (u != .eq) return u == .lt;
    return a.frame_idx < b.frame_idx;
}

fn dirKey(img: *const Image, xa: bool) u64 {
    const uid = if (xa) "" else img.series_uid;
    const num: i32 = if (xa) xaBucket(img.series_number) else img.series_number;
    const h = std.hash.Wyhash.hash(0, uid);
    return std.hash.Wyhash.hash(h, std.mem.asBytes(&num));
}

pub const AssembleOptions = struct {
    only_series: ?i32 = null, // all XA volumes of a series count as it
};

pub fn assembleWith( // failures are listed in `skipped`
    gpa: Allocator,
    images: []const Image,
    opt: AssembleOptions,
) Allocator.Error!Result {
    var groups: std.ArrayList(Group) = .empty;
    defer {
        for (groups.items) |*g| g.slices.deinit(gpa);
        groups.deinit(gpa);
    }
    var series: std.ArrayList(Series) = .empty;
    errdefer {
        for (series.items) |*s| s.deinit(gpa);
        series.deinit(gpa);
    }
    var skipped: std.ArrayList(Skipped) = .empty;
    errdefer {
        for (skipped.items) |s| gpa.free(s.description);
        skipped.deinit(gpa);
    }

    // XA: a bucket is split only with >= 2 distinct candidate numbers (a DWI series' first volume
    // also looks like a candidate)
    var xa_merge: std.AutoHashMapUnmanaged(i32, void) = .empty;
    defer xa_merge.deinit(gpa);
    {
        var first_number: std.AutoHashMapUnmanaged(i32, i32) = .empty;
        defer first_number.deinit(gpa);
        for (images) |*img| {
            if (!Key.isXaSplitVolume(img)) continue;
            const bucket = xaBucket(img.series_number);
            const e = try first_number.getOrPut(gpa, bucket);
            if (!e.found_existing) {
                e.value_ptr.* = img.series_number;
            } else if (e.value_ptr.* != img.series_number) try xa_merge.put(gpa, bucket, {});
        }
    }
    // isotropic (trace / ADC) volumes are split off only next to directional b>0 volumes: b=0 +
    // trace alone (Siemens TRACEW) stays one series
    var directional: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer directional.deinit(gpa);
    for (images) |*img| {
        var dir = false;
        if (img.mosaic_n <= 1 and img.frames.len > 0) {
            for (0..@max(img.n_frames, 1)) |k| {
                const f = enhancedFrame(img, @intCast(k)) orelse parse.Frame{};
                if (!f.isotropic and frameB(img, f) > 0) dir = true;
            }
        } else dir = !img.isotropic and img.b_value > 0;
        if (dir) {
            const xa = xa_merge.contains(xaBucket(img.series_number)) and Key.isXaSplitVolume(img);
            try directional.put(gpa, dirKey(img, xa), {});
        }
    }
    var tmp: std.ArrayList(Slice) = .empty;
    defer tmp.deinit(gpa);
    var group_map: std.HashMapUnmanaged(Key, usize, Key.MapContext, std.hash_map.default_max_load_percentage) = .empty;
    defer group_map.deinit(gpa);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty; // a repeated SOP instance is used once
    defer seen.deinit(gpa);
    for (images, 0..) |*img, i| {
        if (img.sop_uid.len > 0) {
            // re-numbered copies stay separate series
            const h_series = std.hash.Wyhash.hash(0, img.series_uid);
            const h_uid = std.hash.Wyhash.hash(h_series, img.sop_uid);
            const h = std.hash.Wyhash.hash(h_uid, std.mem.asBytes(&img.series_number));
            if ((try seen.fetchPut(gpa, h, {})) != null) continue;
        }
        tmp.clearRetainingCapacity();
        appendSlices(gpa, &tmp, img, @intCast(i)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try addSkipped(gpa, &skipped, img, e);
                continue;
            },
        };
        const xa = xa_merge.contains(xaBucket(img.series_number)) and Key.isXaSplitVolume(img);
        const is_dir = directional.contains(dirKey(img, xa));
        for (tmp.items) |sl| {
            const variant = if (is_dir) @intFromBool(sl.isotropic) else 0;
            const key = Key.fromImage(img, variant, sl.class, xa);
            const gop = try group_map.getOrPut(gpa, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = groups.items.len;
                try groups.append(gpa, .{ .key = key });
            }
            try groups.items[gop.value_ptr.*].slices.append(gpa, sl);
        }
    }

    std.mem.sort(Group, groups.items, {}, Group.lessThan);
    for (groups.items) |*g| {
        if (g.slices.items.len == 0) continue;
        if (opt.only_series) |k| {
            // XA: the key holds the bucket
            const merged = g.key.uid.len == 0 and xaBucket(k) == g.key.v.number;
            if (g.key.v.number != k and !merged) continue;
        }
        const first = &images[g.slices.items[0].img_idx];
        if (buildSeries(gpa, images, g.slices.items)) |s| {
            try series.append(gpa, s);
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try addSkipped(gpa, &skipped, first, e),
        }
    }
    return .{ .series = try series.toOwnedSlice(gpa), .skipped = try skipped.toOwnedSlice(gpa) };
}

// patient (LPS) unit vector, checked against dcm2niix
fn gradient(img: *const Image, frame_grad: ?[3]f64, b_val: f64) ?[3]f64 {
    const G = parse.GradSrc;
    var v: [3]f64 = undefined;
    var src: ?G = null;
    if (frame_grad) |g| {
        v = g;
    } else {
        for ([_]G{ .standard, .philips, .ge, .csa, .siemens_private, .uih, .canon }) |g| {
            if (img.grad_present[@backingInt(g)] == 7) {
                src = g;
                v = img.grad_by_src[@backingInt(g)];
                break;
            }
        } else return null;
    }
    // GE, UIH, Canon store it along the image axes; fitted exactly against dcm2niix:
    //   GE: -x*row - y*col + z*normal     UIH: x*row + y*col + z*normal
    //   Canon, phase encoding COL: -x*col - y*row + z*normal;  ROW: x*row - y*col - z*normal
    if (src) |g| if (g == .ge or g == .uih or g == .canon) {
        const r, const c = rowCol(img.iop);
        const n = cross(r, c);
        const x = v[0]; // copy: `v = .{ ... }` overwrites while reading
        const y = v[1];
        const z = v[2];
        var ax: [3]f64 = r; // directions that x, y and z map to
        var ay: [3]f64 = c;
        const az = n;
        var sx: f64 = 1;
        var sy: f64 = 1;
        var sz: f64 = 1;
        switch (g) {
            .ge => {
                sx = -1;
                sy = -1;
            },
            .canon => if (img.pe_along_rows) {
                sy = -1;
                sz = -1;
            } else {
                ax = c;
                ay = r;
                sx = -1;
                sy = -1;
            },
            else => {},
        }
        v = .{
            sx * x * ax[0] + sy * y * ay[0] + sz * z * az[0],
            sx * x * ax[1] + sy * y * ay[1] + sz * z * az[1],
            sx * x * ax[2] + sy * y * ay[2] + sz * z * az[2],
        };
    };
    const len = @sqrt(dot(v, v));
    if (len < 1e-6 or b_val == 0) return .{ 0, 0, 0 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

const SlicePositions = struct { // `nz` positions along the normal, `nt` volumes each
    nz: u32,
    nt: u32,
    pos_t: []f64, // position along the normal of each z
    pos_xyz: [][3]f64, // patient position of each z (first volume)

    fn deinit(l: SlicePositions, gpa: Allocator) void {
        gpa.free(l.pos_t);
        gpa.free(l.pos_xyz);
    }
};

// positions within `eps` are clustered, then sorted by temporal keys only, so IPP jitter never
// scrambles volume order. Sets `z` and `vol`
fn sortIntoGrid(gpa: Allocator, images: []const Image, slices: []Slice) (Error || Allocator.Error)!SlicePositions {
    if (slices.len == 0) return Error.InconsistentSeries;
    const eps = 0.01; // mm: slices closer than this share a position
    const idx = try gpa.alloc(u32, slices.len);
    defer gpa.free(idx);
    for (idx, 0..) |*i, k| i.* = @intCast(k);
    const Ctx = struct { sl: []Slice, images: []const Image };
    const ctx: Ctx = .{ .sl = slices, .images = images };
    std.mem.sort(u32, idx, ctx, struct {
        fn lt(c: Ctx, a: u32, b: u32) bool {
            const sa = c.sl[a];
            const sb = c.sl[b];
            if (sa.normal_pos != sb.normal_pos) return sa.normal_pos < sb.normal_pos;
            return lessTemporal(sa, sb, c.images);
        }
    }.lt);

    var pos_t: std.ArrayList(f64) = .empty;
    errdefer pos_t.deinit(gpa);
    var pos_xyz: std.ArrayList([3]f64) = .empty;
    errdefer pos_xyz.deinit(gpa);
    var nt: ?u32 = null;
    var start: usize = 0;
    while (start < idx.len) {
        const anchor = slices[idx[start]].normal_pos;
        var end = start + 1;
        while (end < idx.len and @abs(slices[idx[end]].normal_pos - anchor) <= eps) : (end += 1) {}
        const count: u32 = @intCast(end - start);
        if (nt) |want| {
            if (count != want) return Error.InconsistentSeries;
        } else nt = count;
        const cluster = idx[start..end];
        if (cluster.len > 1) {
            std.mem.sort(u32, cluster, ctx, struct {
                fn lt(c: Ctx, a: u32, b: u32) bool {
                    return lessTemporal(c.sl[a], c.sl[b], c.images);
                }
            }.lt);
        }
        const z: u32 = @intCast(pos_t.items.len);
        const s0 = slices[cluster[0]];
        try pos_t.append(gpa, s0.normal_pos);
        try pos_xyz.append(gpa, s0.pos);
        for (cluster, 0..) |si, v| {
            slices[si].z = z;
            slices[si].vol = @intCast(v);
        }
        start = end;
    }
    return .{
        .nz = @intCast(pos_t.items.len),
        .nt = nt.?,
        .pos_t = try pos_t.toOwnedSlice(gpa),
        .pos_xyz = try pos_xyz.toOwnedSlice(gpa),
    };
}

const Geometry = struct { affine: [4][4]f64, slice_spacing: f64, uneven: bool };

fn geometry(first: *const Image, iop: [6]f64, lay: SlicePositions) Geometry {
    const r, const c = rowCol(iop);
    const n = norm(cross(r, c));
    var step: [3]f64 = undefined;
    var uneven = false;
    if (lay.nz > 1) { // mean step between the first and last slice; flag irregular spacing
        const inv = 1.0 / @as(f64, @floatFromInt(lay.nz - 1));
        const last = lay.pos_xyz[lay.nz - 1];
        const p0 = lay.pos_xyz[0];
        step = .{ (last[0] - p0[0]) * inv, (last[1] - p0[1]) * inv, (last[2] - p0[2]) * inv };
        const dt = (lay.pos_t[lay.nz - 1] - lay.pos_t[0]) * inv;
        for (lay.pos_t, 0..) |t, k| {
            const expected = lay.pos_t[0] + dt * @as(f64, @floatFromInt(k));
            if (@abs(t - expected) > 0.05 * @abs(dt)) uneven = true;
        }
    } else {
        const th = slicePitch(first);
        step = .{ n[0] * th, n[1] * th, n[2] * th };
    }
    const dx = first.pixel_spacing[1];
    const dy = first.pixel_spacing[0];
    var affine = core.Volume.identity;
    for (0..3) |i| { // LPS -> RAS: flip x and y
        const f: f64 = if (i < 2) -1 else 1;
        affine[i][0] = f * r[i] * dx;
        affine[i][1] = f * c[i] * dy;
        affine[i][2] = f * step[i];
        affine[i][3] = f * lay.pos_xyz[0][i];
    }
    return .{ .affine = affine, .slice_spacing = @sqrt(dot(step, step)), .uneven = uneven };
}

const Scale = struct { slope: f64, intercept: f64 };

fn scaleOf(img: *const Image, frame_idx: u32) Scale {
    const f = enhancedFrame(img, frame_idx) orelse parse.Frame{};
    var sc: Scale = .{ .slope = img.slope, .intercept = img.intercept };
    if (f.has_rescale) sc = .{ .slope = f.slope, .intercept = f.intercept };
    const ss = if (f.philips_scale_slope > 0) f.philips_scale_slope else img.philips_scale_slope;
    if (ss > 0 and sc.slope != 0) {
        // from the old slope, before it is replaced
        const intercept = sc.intercept / (sc.slope * ss);
        sc = .{ .slope = 1 / ss, .intercept = intercept };
    }
    return sc;
}

fn needsBitFix(img: *const Image) bool { // unused bits are undefined, not zero
    return img.samples == 1 and img.bits_stored > 0 and img.bits_stored < img.bits_alloc and
        img.bits_alloc <= 16 and img.high_bit < img.bits_alloc and
        img.high_bit + 1 >= img.bits_stored;
}

inline fn maskSample(img: *const Image, raw: u32) u32 {
    const shift: u4 = @intCast(img.high_bit + 1 - img.bits_stored);
    const bits: u5 = @intCast(img.bits_stored);
    var v: u32 = (raw >> shift) & ((@as(u32, 1) << bits) - 1);
    if (img.pixel_repr == 1 and v & (@as(u32, 1) << (bits - 1)) != 0) v |= ~((@as(u32, 1) << bits) - 1);
    return v;
}

fn fixBits(img: *const Image, row: []u8) void {
    const bps = pixels.bytesPerSample(img);
    var i: usize = 0;
    while (i < row.len) : (i += bps) {
        const raw: u32 = if (bps == 2) std.mem.readInt(u16, row[i..][0..2], .little) else row[i];
        const v = maskSample(img, raw);
        if (bps == 2) {
            std.mem.writeInt(u16, row[i..][0..2], @truncate(v), .little);
        } else row[i] = @truncate(v);
    }
}

fn storedValue(img: *const Image, raw: u16) i64 { // header value (US / SS) in voxel units
    if (needsBitFix(img)) {
        const v = maskSample(img, raw);
        return if (img.pixel_repr == 1) @as(i32, @bitCast(v)) else v;
    }
    return if (img.pixel_repr == 1) @as(i16, @bitCast(raw)) else raw;
}

fn rawDtype(first: *const Image) core.DType {
    if (pixels.isRgb(first)) return .rgb24;
    if (first.float_pixels) return if (first.bits_alloc == 64) .f64 else .f32;
    if (first.bits_alloc == 1) return .u8;
    const signed = first.pixel_repr == 1;
    return switch (first.bits_alloc) {
        8 => if (signed) .i8 else .u8,
        16 => if (signed) .i16 else .u16,
        else => if (signed) .i32 else .u32,
    };
}

fn buildSeries(gpa: Allocator, images: []const Image, slices: []Slice) (Error || Allocator.Error)!Series {
    for (slices) |s| if (images[s.img_idx].modality_lut) return Error.UnsupportedModalityLut;
    const lay = try sortIntoGrid(gpa, images, slices);
    defer lay.deinit(gpa);

    // one representative slice for geometry, dtype, metadata, TR and TE (deterministic)
    var ref_slice = slices[0];
    var ref_instance: i32 = std.math.maxInt(i32);
    var ref_z: u32 = std.math.maxInt(u32);
    var ref_frame: u32 = std.math.maxInt(u32);
    for (slices) |s| {
        if (s.vol != 0) continue;
        const inst = images[s.img_idx].instance_number;
        const better = inst < ref_instance or
            (inst == ref_instance and (s.z < ref_z or (s.z == ref_z and s.frame_idx < ref_frame)));
        if (better) {
            ref_slice = s;
            ref_instance = inst;
            ref_z = s.z;
            ref_frame = s.frame_idx;
        }
    }
    const ref_image = &images[ref_slice.img_idx];
    const iop0 = ref_slice.iop;
    const has_iop0 = iop0[0] != 0 or iop0[1] != 0 or iop0[2] != 0;
    const geo = geometry(ref_image, if (has_iop0) iop0 else ref_image.iop, lay);

    const mosaic = ref_image.mosaic_n > 1;
    const grid: [2]u32 = if (mosaic) (tileGrid(ref_image) orelse
        return Error.InconsistentSeries) else .{ 1, 1 };
    const nx = ref_image.cols / grid[0];
    const ny = ref_image.rows / grid[1];
    if (nx == 0 or ny == 0) return Error.InconsistentSeries;
    const sc0 = scaleOf(ref_image, ref_frame);
    var uniform = true;
    for (slices) |s| {
        const sc = scaleOf(&images[s.img_idx], s.frame_idx);
        if (sc.slope != sc0.slope or sc.intercept != sc0.intercept) uniform = false;
    }
    if (pixels.isRgb(ref_image)) uniform = true; // colour is never rescaled

    var vol: core.Volume = .{
        .dtype = if (uniform) rawDtype(ref_image) else .f32,
        .ndim = if (lay.nt > 1) 4 else 3,
        .data = &.{},
        .affine = geo.affine,
    };
    vol.shape[0] = nx;
    vol.shape[1] = ny;
    vol.shape[2] = lay.nz;
    vol.shape[3] = lay.nt;
    if (uniform) {
        vol.scl_slope = sc0.slope;
        vol.scl_inter = sc0.intercept;
        vol.normalizeScaling();
    }

    const slice_px = nx * ny;
    const n_slices = core.mulAll(usize, .{ lay.nz, lay.nt }) orelse return error.OutOfMemory;
    const total_bytes = core.mulAll(usize, .{ slice_px, n_slices, vol.dtype.size() }) orelse
        return error.OutOfMemory;
    const out = try gpa.alloc(u8, total_bytes);
    errdefer gpa.free(out);
    const b_values = try gpa.alloc(f64, lay.nt);
    errdefer gpa.free(b_values);
    @memset(b_values, -1);
    const b_vectors = try gpa.alloc([3]f64, lay.nt);
    errdefer gpa.free(b_vectors);
    @memset(b_vectors, .{ 0, 0, 0 });

    const slice_times = try gpa.alloc(f64, lay.nz); // Siemens mosaic times, else acquisition times
    defer gpa.free(slice_times);
    @memset(slice_times, -1);
    var times_ok = lay.nt >= 1;
    var inst_first: i32 = 0; // instance numbers at the first / last stored slice of volume 0
    var inst_last: i32 = 0;
    for (slices) |s| {
        if (s.vol != 0) continue;
        const img = &images[s.img_idx];
        if (s.z == 0) inst_first = img.instance_number;
        if (s.z + 1 == lay.nz) inst_last = img.instance_number;
        slice_times[s.z] = if (mosaic and img.csa_ref_times.len == lay.nz and
            s.frame_idx < img.csa_ref_times.len)
            img.csa_ref_times[s.frame_idx] / 1000.0
        else if (mosaic and img.tile_w > 0 and img.frames.len >= lay.nz and
            s.frame_idx < img.frames.len)
            img.frames[s.frame_idx].time_of_day
        else if (!mosaic and img.frames.len == 0)
            singleSliceTime(img.acq_time)
        else if (enhancedFrame(img, s.frame_idx)) |fr|
            if (fr.time_after_start >= 0)
                fr.time_after_start
            else if (img.n_frames == 1)
                singleSliceTime(img.acq_time)
            else
                -1
        else
            -1;
        if (slice_times[s.z] < 0) times_ok = false;
    }
    if (times_ok) { // whole-second acquisition times (e.g. GE) carry no slice timing
        var fractional = false;
        for (slice_times) |t| fractional = fractional or t != @floor(t);
        times_ok = fractional;
    }
    var ref_copy = ref_image.*; // enhanced: TE / echo / PHASE are per frame
    if (enhancedFrame(ref_image, ref_frame)) |f0| {
        if (f0.te > 0) ref_copy.te = f0.te;
        ref_copy.phase = ref_image.phase or f0.phase;
        if (f0.echo > 0) {
            ref_copy.echo = f0.echo;
        } else if (!ref_image.echo_set and f0.te > 0) {
            // no echo number: rank of the TE
            var seen_te: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer seen_te.deinit(gpa);
            for (ref_image.frames) |fr| {
                if (fr.te > 0 and fr.te < f0.te) try seen_te.put(gpa, @bitCast(fr.te), {});
            }
            ref_copy.echo = 1 + @as(i32, @intCast(seen_te.count()));
        }
    }
    var meta = try sidecar.fromImage(gpa, &ref_copy, .{
        .nx = nx,
        .ny = ny,
        .nz = lay.nz,
        .nt = lay.nt,
        .acquired_downwards = inst_first > inst_last,
        .slice_times = if (times_ok) slice_times else null,
    });
    errdefer meta.deinit();
    try seriesPixelFlags(&meta, images, slices);
    if (ref_image.padding) |v| meta.padding = storedValue(ref_image, v);
    if (ref_image.padding_limit) |v| meta.padding_limit = storedValue(ref_image, v);
    try windowOf(&meta, ref_image, ref_frame);

    const tr_s = if (meta.tr > 0) meta.tr else 1;
    const dy, const dx = ref_image.pixel_spacing;
    vol.spacing = .{ dx, dy, geo.slice_spacing, tr_s, 1, 1, 1 };

    var fill: FillJob = .{ // one task per source image, disjoint outputs
        .gpa = gpa,
        .images = images,
        .slices = slices,
        .out = out,
        .b_values = b_values,
        .b_vectors = b_vectors,
        .nz = lay.nz,
        .nx = nx,
        .ny = ny,
        .grid = grid,
        .mosaic = mosaic,
        .uniform = uniform,
        .raw = rawDtype(ref_image),
        .bps = pixels.bytesPerSample(ref_image) * ref_image.samples,
        .slice_px = slice_px,
    };
    var runs: std.ArrayList(u32) = .empty; // start index of each run, plus the end
    defer runs.deinit(gpa);
    for (slices, 0..) |s, i| {
        if (i == 0 or slices[i - 1].img_idx != s.img_idx) try runs.append(gpa, @intCast(i));
    }
    try runs.append(gpa, @intCast(slices.len));
    fill.runs = runs.items;
    if (comptime builtin.os.tag != .freestanding) {
        try threads.forEach(runs.items.len - 1, &fill, FillJob.run);
    } else for (0..runs.items.len - 1) |i| try fill.run(i);
    vol.data = out;
    const overlay = try buildOverlay(gpa, images, slices, nx, ny, lay.nz, lay.nz * lay.nt, mosaic);
    errdefer gpa.free(overlay);
    const src = try sliceSources(gpa, images, slices, lay.nz, n_slices);
    errdefer src.deinit(gpa);
    const name = try charset.decode(gpa, ref_image.charset, seriesName(ref_image));
    var snum = ref_image.series_number; // XA volumes carry own numbers: take the lowest
    for (slices) |s| snum = @min(snum, images[s.img_idx].series_number);
    return .{
        .volume = vol,
        .series_number = snum,
        .description = name,
        .tr_ms = meta.tr * 1000.0,
        .te_ms = meta.te * 1000.0,
        .meta = meta,
        .b_values = b_values,
        .b_vectors = b_vectors,
        .uneven_spacing = geo.uneven,
        .overlay = overlay,
        .src_files = src.files,
        .src_frames = src.frames,
        .sop_uids = src.sop,
        .n_files = src.n_files,
    };
}

// set if any image of the series has them
fn seriesPixelFlags(meta: *sidecar.Meta, images: []const Image, slices: []const Slice) Allocator.Error!void {
    var lossy_header = false;
    var codec: ?[]const u8 = null;
    var last: u32 = std.math.maxInt(u32);
    for (slices) |s| {
        if (s.img_idx == last) continue; // frames of one image arrive together
        last = s.img_idx;
        const img = &images[s.img_idx];
        lossy_header = lossy_header or std.mem.eql(u8, img.lossy, "01");
        meta.voi_lut = meta.voi_lut or img.voi_lut;
        if (codec == null) codec = pixels.lossyMethod(img);
    }
    if (lossy_header or codec != null) meta.lossy = "01";
    if (codec) |c| if (meta.lossy_method.len == 0) {
        meta.lossy_method = try meta.arena.allocator().dupe([]const u8, &.{c});
    };
}

// DICOM windows refer to RescaleSlope / Intercept, voxels to `scaleOf` (Philips precise differs)
fn windowOf(meta: *sidecar.Meta, img: *const Image, frame_idx: u32) Allocator.Error!void {
    const f = enhancedFrame(img, frame_idx) orelse parse.Frame{};
    const a = meta.arena.allocator();
    const centers = try sidecar.numbers(a, if (f.window_center.len > 0) f.window_center else img.window_center);
    const widths = try sidecar.numbers(a, if (f.window_width.len > 0) f.window_width else img.window_width);
    const rs = if (f.has_rescale) f.slope else img.slope;
    const ri = if (f.has_rescale) f.intercept else img.intercept;
    const sc = scaleOf(img, frame_idx);
    for (centers) |*c| c.* = (c.* - ri) / rs * sc.slope + sc.intercept;
    for (widths) |*w| w.* *= @abs(sc.slope / rs);
    // JSON cannot hold inf / nan
    for ([_][]f64{ centers, widths }) |list| for (list) |x| if (!std.math.isFinite(x)) return;
    meta.window_center = centers;
    meta.window_width = widths;
}

const SliceSources = struct {
    files: []u32,
    frames: []u32,
    sop: []u8,
    n_files: u32,

    fn deinit(s: SliceSources, gpa: Allocator) void {
        gpa.free(s.files);
        gpa.free(s.frames);
        gpa.free(s.sop);
    }
};

fn sopOf(img: *const Image) []const u8 {
    return std.mem.trimEnd(u8, img.sop_uid, &.{ 0, ' ' });
}

fn sliceSources( // index = volume * nz + z
    gpa: Allocator,
    images: []const Image,
    slices: []const Slice,
    nz: usize,
    n: usize,
) Allocator.Error!SliceSources {
    const files = try gpa.alloc(u32, n);
    errdefer gpa.free(files);
    const frames = try gpa.alloc(u32, n);
    errdefer gpa.free(frames);
    const none = std.math.maxInt(u32);
    @memset(files, none); // no source (cannot happen for a complete layout)
    @memset(frames, 0);
    const owner = try gpa.alloc(u32, n); // image index per stored slice, for the UID pass
    defer gpa.free(owner);
    @memset(owner, none);
    var distinct: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer distinct.deinit(gpa);
    var len: usize = n; // one NUL per slice
    for (slices) |s| {
        const idx = @as(usize, s.vol) * nz + s.z;
        if (idx >= n) continue;
        files[idx] = images[s.img_idx].file_index;
        frames[idx] = s.frame_idx;
        owner[idx] = s.img_idx;
        try distinct.put(gpa, images[s.img_idx].file_index, {});
    }
    for (owner) |o| {
        if (o != none) len += sopOf(&images[o]).len;
    }
    const sop = try gpa.alloc(u8, len);
    errdefer gpa.free(sop);
    var at: usize = 0;
    for (owner) |o| {
        if (o != none) {
            const u = sopOf(&images[o]);
            @memcpy(sop[at..][0..u.len], u);
            at += u.len;
        }
        sop[at] = 0;
        at += 1;
    }
    std.debug.assert(at == len);
    return .{ .files = files, .frames = frames, .sop = sop, .n_files = distinct.count() };
}

// empty unless every slice has an overlay of its size and any bit is set (dcm2niix `_ROI1`)
fn buildOverlay(
    gpa: Allocator,
    images: []const Image,
    slices: []Slice,
    nx: u32,
    ny: u32,
    nz: u32,
    nslices: u32,
    mosaic: bool,
) Allocator.Error![]u8 {
    if (mosaic) return &.{};
    for (slices) |s| {
        const img = &images[s.img_idx];
        const need = (@as(usize, img.rows) * img.cols + 7) / 8;
        const sized = img.overlay_rows == img.rows and img.overlay_cols == img.cols and
            img.cols == nx and img.rows == ny;
        if (img.n_frames != 1 or img.overlay.len < need or !sized) return &.{};
    }
    const px = @as(usize, nx) * ny;
    const out = try gpa.alloc(u8, px * nslices);
    errdefer gpa.free(out);
    var any = false;
    for (slices) |s| {
        const bits = images[s.img_idx].overlay;
        const dst = out[(@as(usize, s.vol) * nz + s.z) * px ..][0..px];
        for (dst, 0..) |*d, i| {
            d.* = (bits[i >> 3] >> @intCast(i & 7)) & 1;
            any = any or d.* != 0;
        }
    }
    if (!any) {
        gpa.free(out);
        return &.{};
    }
    return out;
}

const FillJob = struct {
    gpa: Allocator,
    images: []const Image,
    slices: []const Slice,
    runs: []const u32 = &.{},
    out: []u8,
    b_values: []f64,
    b_vectors: [][3]f64,
    nz: u32,
    nx: u32,
    ny: u32,
    grid: [2]u32,
    mosaic: bool,
    uniform: bool,
    raw: core.DType,
    bps: usize,
    slice_px: usize,

    fn run(f: *const FillJob, ri: usize) (Error || Allocator.Error)!void {
        const gpa = f.gpa;
        const run_slices = f.slices[f.runs[ri]..f.runs[ri + 1]];
        const img = &f.images[run_slices[0].img_idx];
        const only_run = f.runs.len == 2; // only one image: parallelise over its frames
        const frames = try pixels.decode(gpa, img, only_run);
        defer frames.deinit(gpa);
        const need_fix_row = !f.uniform and needsBitFix(img);
        const fix_row: []u8 = if (need_fix_row) try gpa.alloc(u8, @as(usize, f.nx) * f.bps) else &.{};
        defer if (need_fix_row) gpa.free(fix_row);
        const nx: usize = f.nx;
        const bps = f.bps;
        for (run_slices) |s| {
            const fr = enhancedFrame(img, s.frame_idx);
            if (s.z == 0) { // diffusion parameters, once per volume
                const b_val = frameB(img, fr orelse .{});
                f.b_values[s.vol] = b_val;
                const frame_grad = if (fr != null and fr.?.has_grad) fr.?.grad else null;
                // LPS -> RAS
                if (gradient(img, frame_grad, b_val)) |g| f.b_vectors[s.vol] =
                    .{ -g[0], -g[1], g[2] };
            }
            const sc = scaleOf(img, s.frame_idx);
            const dst_px = (@as(usize, s.vol) * f.nz + s.z) * f.slice_px;
            for (0..f.ny) |yy| {
                const src_off = if (f.mosaic)
                    (((s.frame_idx / f.grid[0]) * f.ny + yy) * img.cols + (s.frame_idx % f.grid[0]) * nx) * bps
                else
                    (@as(usize, s.frame_idx) * img.rows * img.cols + yy * img.cols) * bps;
                var src = frames.bytes[src_off..][0 .. nx * bps];
                const dst_i = dst_px + yy * nx;
                if (f.uniform) {
                    @memcpy(f.out[dst_i * bps ..][0 .. nx * bps], src);
                    if (needsBitFix(img)) fixBits(img, f.out[dst_i * bps ..][0 .. nx * bps]);
                } else {
                    if (need_fix_row) { // fix a copy of the row
                        @memcpy(fix_row[0 .. nx * bps], src);
                        fixBits(img, fix_row[0 .. nx * bps]);
                        src = fix_row[0 .. nx * bps];
                    }
                    const row = std.mem.bytesAsSlice(f32, f.out[dst_i * 4 ..][0 .. nx * 4]);
                    scaleRow(f.raw, row, src, sc.slope, sc.intercept);
                }
            }
        }
    }
};

// never rgb24 or 64-bit integers
fn scaleRow(dtype: core.DType, dst: []align(1) f32, src: []const u8, slope: f64, intercept: f64) void {
    switch (dtype) {
        inline .u8, .i8, .u16, .i16, .u32, .i32, .f32, .f64 => |dt| {
            const T = dt.Type();
            const vals = std.mem.bytesAsSlice(T, src[0 .. dst.len * @sizeOf(T)]);
            for (dst, vals) |*d, v| {
                const x: f64 = if (comptime @typeInfo(T) == .float) v else @floatFromInt(v);
                d.* = @floatCast(x * slope + intercept);
            }
        },
        else => unreachable,
    }
}

fn singleSliceTime(t: f64) f64 { // f32 HHMMSS, dcm2niix's precision
    if (t < 0) return t;
    const h = @floor(t / 3600);
    const m = @floor((t - h * 3600) / 60);
    return parse.hhmmssF32(h * 10000 + m * 100 + (t - h * 3600 - m * 60));
}

// C ABI of bindings/c/niio.h, shared by c_api.zig and wasm.zig. Addresses in the structs are
// u64: same layout on every target.
const std = @import("std");
const builtin = @import("builtin");
const niio = @import("niio");

const native = !builtin.cpu.arch.isWasm();
pub const gpa = if (native) std.heap.c_allocator else std.heap.wasm_allocator;

pub fn io() std.Io { // native only
    return std.Io.Threaded.global_single_threaded.io();
}

// ── structs ──

pub const Info = extern struct { // `niio_info`
    dtype: u32,
    ndim: u32,
    shape: [7]u64,
    data: u64,
    data_len: u64,
    spacing: [7]f64,
    affine: [16]f64,
    scl_slope: f64,
    scl_inter: f64,
    cal_min: f64,
    cal_max: f64,
    qform: [16]f64, // all zeros = the affine
    slice_duration: f64,
    toffset: f64,
    slice_start: i64,
    slice_end: i64,
    sform_code: i32,
    qform_code: i32,
    dim_info: i32,
    slice_code: i32,
    xyzt_units: i32,
    read_only: i32,
    extensions: u64,
    extensions_len: u64,
    descrip: [80]u8,
};

pub const Series = extern struct { // `niio_series`
    info: Info,
    name: u64,
    series_number: i32,
    n_volumes: u32,
    b_values: u64,
    b_vectors: u64,
    tr_ms: f64,
    te_ms: f64,
    uneven_spacing: i32,
    n_files: u32,
    src_files: u64,
    src_frames: u64,
    sop_uids: u64,
    sop_uids_len: u64,
};

pub const Skipped = extern struct { // `niio_skipped`
    series_number: i32,
    name: u64,
    reason: u64,
};

pub const SaveOptions = extern struct { // zeros = defaults
    level: i32,
    nifti_version: i32,
    chunk_bytes: i64,
};

pub fn bytes(address: u64, len: u64) []const u8 {
    if (len == 0) return &.{};
    return @as([*]const u8, @ptrFromInt(@as(usize, @intCast(address))))[0..@intCast(len)];
}

fn addr(p: anytype) u64 {
    return @intFromPtr(p);
}

fn sliceAddr(s: anytype) u64 {
    return if (s.len == 0) 0 else @intFromPtr(s.ptr);
}

pub fn infoOf(v: niio.Volume, read_only: bool) Info {
    const h = v.header;
    return .{
        .dtype = @backingInt(v.dtype),
        .ndim = v.ndim,
        .shape = v.shape,
        .data = addr(v.data.ptr),
        .data_len = v.data.len,
        .spacing = v.spacing,
        .affine = @bitCast(v.affine),
        .scl_slope = v.scl_slope,
        .scl_inter = v.scl_inter,
        .cal_min = v.cal_min,
        .cal_max = v.cal_max,
        .qform = if (h.qform) |q| @bitCast(q) else @splat(0),
        .slice_duration = h.slice_duration,
        .toffset = h.toffset,
        .slice_start = h.slice_start,
        .slice_end = h.slice_end,
        .sform_code = h.sform_code,
        .qform_code = h.qform_code,
        .dim_info = h.dim_info,
        .slice_code = h.slice_code,
        .xyzt_units = h.xyzt_units,
        .read_only = @intFromBool(read_only),
        .extensions = addr(h.extensions.ptr),
        .extensions_len = h.extensions.len,
        .descrip = h.descrip,
    };
}

pub fn volumeOf(info: *const Info) error{ BadInfo, DataSizeMismatch }!niio.Volume {
    if (info.dtype > @backingInt(niio.DType.rgb24) or info.ndim < 1 or info.ndim > 7) {
        return error.BadInfo;
    }
    if (info.data == 0 and info.data_len > 0) return error.BadInfo;
    if (info.extensions == 0 and info.extensions_len > 0) return error.BadInfo;
    if (std.math.cast(usize, info.data) == null or std.math.cast(usize, info.data_len) == null)
        return error.BadInfo;
    if (info.extensions_len > 0 and (std.math.cast(usize, info.extensions) == null or
        std.math.cast(usize, info.extensions_len) == null))
    {
        return error.BadInfo;
    }
    const dtype: niio.DType = @fromBackingInt(@intCast(info.dtype));
    var shape = info.shape;
    for (shape[info.ndim..]) |*d| d.* = 1;
    var n: u64 = dtype.size();
    for (shape) |d| n = std.math.mul(u64, n, d) catch return error.DataSizeMismatch;
    if (n != info.data_len) return error.DataSizeMismatch;
    return .{
        .dtype = dtype,
        .ndim = @intCast(info.ndim),
        .shape = shape,
        .spacing = info.spacing,
        .affine = @bitCast(info.affine),
        .scl_slope = info.scl_slope,
        .scl_inter = info.scl_inter,
        .cal_min = info.cal_min,
        .cal_max = info.cal_max,
        .header = .{
            .sform_code = info.sform_code,
            .qform_code = info.qform_code,
            .qform = if (std.mem.allEqual(f64, &info.qform, 0)) null else @bitCast(info.qform),
            .dim_info = std.math.cast(u8, info.dim_info) orelse return error.BadInfo,
            .slice_code = std.math.cast(u8, info.slice_code) orelse return error.BadInfo,
            .xyzt_units = std.math.cast(u8, info.xyzt_units) orelse return error.BadInfo,
            .slice_start = info.slice_start,
            .slice_end = info.slice_end,
            .slice_duration = info.slice_duration,
            .toffset = info.toffset,
            .extensions = bytes(info.extensions, info.extensions_len),
            .descrip = info.descrip,
        },
        .data = bytes(info.data, info.data_len),
    };
}

pub fn seriesOf(s: niio.dicom.series.Series) Series {
    return .{
        .info = infoOf(s.volume, false),
        .name = addr(s.description.ptr),
        .series_number = s.series_number,
        .n_volumes = @intCast(s.b_values.len),
        .b_values = sliceAddr(s.b_values),
        .b_vectors = sliceAddr(s.b_vectors),
        .tr_ms = s.tr_ms,
        .te_ms = s.te_ms,
        .uneven_spacing = @intFromBool(s.uneven_spacing),
        .n_files = s.n_files,
        .src_files = sliceAddr(s.src_files),
        .src_frames = sliceAddr(s.src_frames),
        .sop_uids = sliceAddr(s.sop_uids),
        .sop_uids_len = s.sop_uids.len,
    };
}

// ── errors, layout ──

threadlocal var last_error: [:0]const u8 = "";

pub fn setError(e: anyerror) void {
    last_error = @errorName(e);
}

pub export fn niio_error() [*:0]const u8 {
    return last_error.ptr;
}

pub export fn niio_abi_layout() [*:0]const u8 {
    return abi_layout;
}

fn layoutOf(comptime name: []const u8, comptime T: type) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var text: []const u8 = std.fmt.comptimePrint("{s} {d}:", .{ name, @sizeOf(T) });
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        text = text ++ std.fmt.comptimePrint(" {s}@{d}", .{ field, @offsetOf(T, field) });
    }
    return text;
}

const abi_layout = std.fmt.comptimePrint("{s}; {s}; {s}", .{
    layoutOf("Info", Info), layoutOf("Series", Series), layoutOf("Skipped", Skipped),
});

// ── buffers handed to the caller (niio_save_memory) ──
// a 16-byte header holds the size so `niio_free` needs only the pointer; wasm exports the same pair
// as `malloc` / `free`

pub fn malloc(n: usize) ?[*]u8 {
    const total = std.math.add(usize, n, 16) catch return null;
    const raw = gpa.alignedAlloc(u8, .@"16", total) catch return null;
    std.mem.writeInt(usize, raw[0..@sizeOf(usize)], n, .little);
    return raw.ptr + 16;
}

fn rawOf(p: [*]u8) []align(16) u8 {
    const raw: [*]align(16) u8 = @alignCast(p - 16);
    return raw[0 .. std.mem.readInt(usize, raw[0..@sizeOf(usize)], .little) + 16];
}

pub fn free(p: ?[*]u8) void {
    gpa.free(rawOf(p orelse return));
}

pub export fn niio_free(p: ?*anyopaque) void {
    free(@ptrCast(p));
}

// `niio_free` releases these
const caller_owned: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = struct {
        fn f(_: *anyopaque, n: usize, a: std.mem.Alignment, _: usize) ?[*]u8 {
            std.debug.assert(a.toByteUnits() <= 16);
            return malloc(n);
        }
    }.f,
    .resize = struct {
        fn f(_: *anyopaque, m: []u8, _: std.mem.Alignment, n: usize, _: usize) bool {
            const raw = rawOf(m.ptr);
            if (!gpa.rawResize(raw, .@"16", n + 16, @returnAddress())) return false;
            std.mem.writeInt(usize, raw[0..@sizeOf(usize)], n, .little);
            return true;
        }
    }.f,
    .remap = std.mem.Allocator.noRemap,
    .free = struct {
        fn f(_: *anyopaque, m: []u8, _: std.mem.Alignment, _: usize) void {
            free(m.ptr);
        }
    }.f,
} };

// ── NIfTI ──

pub export fn niio_info_init(info: *Info) void {
    info.* = infoOf(.{ .dtype = .u8, .ndim = 1, .data = &.{} }, false);
    info.ndim = 0;
    info.data = 0;
    info.extensions = 0;
}

pub const Image = struct { // `info` points into `loaded`
    info: Info,
    loaded: niio.Loaded,
    file: if (native) ?niio.LoadedFile else void = if (native) null else {},

    pub fn create(loaded: niio.Loaded) !*Image {
        const img = try gpa.create(Image);
        img.* = .{ .info = infoOf(loaded.volume, loaded.owned == null), .loaded = loaded };
        return img;
    }
};

pub export fn niio_open_memory(p: [*]const u8, n: u64, hdr: ?[*]const u8, hdr_len: u64, flags: u32) ?*Image {
    return openMemory(p, n, hdr, hdr_len, flags) catch |e| {
        setError(e);
        return null;
    };
}

fn openMemory(p: [*]const u8, n: u64, hdr: ?[*]const u8, hdr_len: u64, flags: u32) !*Image {
    const header: ?[]const u8 = if (hdr) |h| h[0..try usz(hdr_len)] else null;
    const opt: niio.LoadOptions = .{ .first_volume = flags & 1 != 0, .hdr = header };
    const loaded = try niio.loadWith(gpa, p[0..try usz(n)], opt);
    errdefer loaded.deinit(gpa);
    return Image.create(loaded);
}

fn usz(n: u64) error{OutOfMemory}!usize {
    return std.math.cast(usize, n) orelse error.OutOfMemory;
}

pub export fn niio_get_info(img: *const Image) *const Info {
    return &img.info;
}

pub export fn niio_close(img: ?*Image) void {
    const p = img orelse return;
    if (native) {
        if (p.file) |*f| f.close(io(), gpa) else p.loaded.deinit(gpa);
    } else p.loaded.deinit(gpa);
    gpa.destroy(p);
}

pub fn encodeOptions(opt: ?*const SaveOptions) !niio.encode.Options {
    const o: SaveOptions = if (opt) |q| q.* else .{ .level = 0, .nifti_version = 0, .chunk_bytes = 0 };
    return .{
        .level = if (o.level == 0) null else std.math.cast(u8, o.level) orelse
            return error.BadOptions,
        .version = switch (o.nifti_version) {
            0, 1 => .v1,
            2 => .v2,
            else => return error.BadOptions,
        },
        .chunk_bytes = if (o.chunk_bytes == 0) null else if (o.chunk_bytes < 0) 0 else try usz(@intCast(o.chunk_bytes)),
    };
}

pub export fn niio_save_memory(info: *const Info, container: u32, opt: ?*const SaveOptions, len: *u64) ?[*]u8 {
    const out = saveMemory(info, container, opt) catch |e| {
        setError(e);
        return null;
    };
    len.* = out.len;
    return out.ptr;
}

fn saveMemory(info: *const Info, container: u32, opt: ?*const SaveOptions) ![]u8 {
    const format: niio.encode.Format = switch (container) {
        0 => .nii,
        1 => if (native) .gz else return error.UnsupportedFormat,
        2 => if (native) .zst else return error.UnsupportedFormat,
        else => return error.UnsupportedFormat,
    };
    const v = try volumeOf(info);
    const o = try encodeOptions(opt);
    return if (native)
        niio.encode.encodeWith(caller_owned, v, format, o)
    else
        niio.nifti.serializeWith(caller_owned, v, .{ .version = o.version });
}

// ── orientation ──

pub export fn niio_orient_plan( // new affine = affine * t
    affine: *const [16]f64,
    shape: *const [3]u64,
    codes: [*:0]const u8,
    perm: *[3]i32,
    flip: *[3]i32,
    t: *[16]f64,
) c_int {
    const axes = niio.reorient.Axes.parse(std.mem.span(codes)) orelse {
        setError(error.BadAxisCodes);
        return -1;
    };
    const r = niio.reorient.orientPlan(@bitCast(affine.*), shape.*, axes);
    for (0..3) |w| {
        perm[w] = r.perm[w];
        flip[w] = @intFromBool(r.flip[w]);
    }
    t.* = @bitCast(r.t);
    return 0;
}

const flag_inverse = 1;
const flag_f32 = 2;
const flag_scaled = 4;

pub export fn niio_transform(
    in: *const Info,
    perm: *const [3]i32,
    flip: *const [3]i32,
    flags: u32,
    out: ?[*]u8,
    out_len: u64,
) c_int {
    transform(in, perm, flip, flags, out, out_len) catch |e| {
        setError(e);
        return -1;
    };
    return 0;
}

fn transform(in: *const Info, perm: *const [3]i32, flip: *const [3]i32, flags: u32, out: ?[*]u8, out_len: u64) !void {
    if (flags & ~@as(u32, 7) != 0 or (flags & flag_scaled != 0 and flags & flag_f32 == 0)) {
        return error.BadFlags;
    }
    const v = try volumeOf(in);
    var plan: niio.reorient.Plan = .{};
    for (0..3) |w| {
        plan.perm[w] = std.math.cast(u8, perm[w]) orelse return error.BadPlan;
        plan.flip[w] = flip[w] != 0;
    }
    if (flags & flag_inverse != 0) plan = try niio.reorient.inversePlan(plan);
    plan.to_f32 = flags & flag_f32 != 0;
    // already normalised by the readers
    if (flags & flag_scaled != 0 and (v.scl_slope != 1 or v.scl_inter != 0)) {
        plan.scale = .{ .slope = @floatCast(v.scl_slope), .intercept = @floatCast(v.scl_inter) };
    }
    const buf = out orelse return error.OutputTooSmall;
    try niio.reorient.transform(v, plan, buf[0..try usz(out_len)]);
}

pub export fn niio_bvecs_fsl(affine: *const [16]f64, dirs: [*]const f64, n: u64, out: [*]f64) void {
    const count = std.math.cast(usize, n) orelse {
        setError(error.BadInfo);
        return;
    };
    if (count > std.math.maxInt(usize) / (3 * @sizeOf(f64))) {
        setError(error.BadInfo);
        return;
    }
    const frame = niio.dicom.series.FslFrame.init(@bitCast(affine.*));
    for (0..count) |k| {
        out[3 * k ..][0..3].* = frame.apply(.{ dirs[3 * k], dirs[3 * k + 1], dirs[3 * k + 2] });
    }
}

// ── DICOM ──

pub const Dicom = struct { // owns voxels and strings: inputs can be freed
    result: niio.dicom.Result,
    series: []Series,
    skipped: []Skipped,
    paths: []const [:0]const u8 = &.{}, // owned; niio_dicom_open only

    pub fn create(result: niio.dicom.Result) !*Dicom { // takes `result`, also on error
        errdefer result.deinit(gpa);
        const d = try gpa.create(Dicom);
        errdefer gpa.destroy(d);
        const series = try gpa.alloc(Series, result.series.len);
        errdefer gpa.free(series);
        for (result.series, series) |s, *o| o.* = seriesOf(s);
        const skipped = try gpa.alloc(Skipped, result.skipped.len);
        for (result.skipped, skipped) |s, *o| o.* = .{
            .series_number = s.series_number,
            .name = addr(s.description.ptr),
            .reason = addr(@errorName(s.reason).ptr),
        };
        d.* = .{ .result = result, .series = series, .skipped = skipped };
        return d;
    }
};

pub const all_series = std.math.minInt(i32);

pub fn dicomOptions(series: i32) niio.dicom.Options {
    return .{ .only_series = if (series == all_series) null else series };
}

pub export fn niio_dicom_open_memory(files: [*]const [*]const u8, sizes: [*]const u64, n: u32, series: i32) ?*Dicom {
    return dicomOpenMemory(files[0..n], sizes[0..n], series) catch |e| {
        setError(e);
        return null;
    };
}

fn dicomOpenMemory(files: []const [*]const u8, sizes: []const u64, series: i32) !*Dicom {
    const list = try gpa.alloc([]const u8, files.len);
    defer gpa.free(list);
    for (list, files, sizes) |*f, p, n| f.* = p[0..try usz(n)];
    return Dicom.create(try niio.dicom.convert(gpa, list, dicomOptions(series)));
}

pub export fn niio_dicom_count(d: *const Dicom) u32 {
    return @intCast(d.series.len);
}

pub export fn niio_dicom_get(d: *const Dicom, i: u32) ?*const Series {
    if (i >= d.series.len) {
        setError(error.BadIndex);
        return null;
    }
    return &d.series[i];
}

pub export fn niio_dicom_skipped_count(d: *const Dicom) u32 {
    return @intCast(d.skipped.len);
}

pub export fn niio_dicom_get_skipped(d: *const Dicom, i: u32) ?*const Skipped {
    if (i >= d.skipped.len) {
        setError(error.BadIndex);
        return null;
    }
    return &d.skipped[i];
}

pub export fn niio_dicom_file(d: *const Dicom, i: u32) ?[*:0]const u8 {
    if (i >= d.paths.len) {
        setError(error.BadIndex);
        return null;
    }
    return d.paths[i].ptr;
}

pub export fn niio_dicom_close(d: ?*Dicom) void {
    const p = d orelse return;
    p.result.deinit(gpa);
    gpa.free(p.series);
    gpa.free(p.skipped);
    for (p.paths) |s| gpa.free(s);
    gpa.free(p.paths);
    gpa.destroy(p);
}

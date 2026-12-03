// DICOM parsing without a dictionary: one streaming walk keeps only what volumes need. Explicit /
// implicit VR little endian and deflated (not big endian). `Image` borrows from the input bytes.
const std = @import("std");
const core = @import("../core.zig");
const inflate = @import("../inflate.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ NotDicom, Truncated, UnsupportedTransferSyntax } || Allocator.Error;

pub const TransferSyntax = enum {
    implicit_le,
    explicit_le,
    deflated,
    explicit_be,
    rle,
    jpeg_baseline,
    jpeg_lossless,
    jpeg_ls,
    jpeg2000,
    other_encapsulated,
};

pub const Frame = struct {
    ipp: [3]f64 = .{ 0, 0, 0 },
    has_ipp: bool = false,
    iop: [6]f64 = .{ 0, 0, 0, 0, 0, 0 }, // per-frame ImageOrientationPatient (all zero: absent)
    time_index: i32 = 0,
    acq_datetime: f64 = 0, // s, arbitrary monotone scale, 0 absent
    volume_index: u32 = 0, // last DimensionIndexValues component: volume index in 4D enhanced files
    slope: f64 = 1,
    intercept: f64 = 0,
    has_rescale: bool = false,
    b_value: f64 = -1,
    isotropic: bool = false, // isotropic diffusion image (trace/ADC)
    philips_scale_slope: f64 = 0, // Philips private scale slope
    te: f64 = 0, // per-frame effective echo time (ms), 0 absent
    echo: i32 = 0, // per-frame echo number (e.g. Siemens XA 0021,xx06), 0 absent
    phase: bool = false, // per-frame ComplexImageComponent / ImageType says PHASE
    class: u64 = 0, // hash of image type / echo: frames of different class never share a volume
    grad: [3]f64 = .{ 0, 0, 0 },
    has_grad: bool = false,
    time_after_start: f64 = -1, // s, Siemens XA (0021,1004), -1 absent
    window_center: []const u8 = "", // Frame VOI LUT (0028,9132) (0028,1050), DS, multi-valued
    window_width: []const u8 = "",
    time_of_day: f64 = -1, // time of day in s (f32, as dcm2niix), -1 absent
};

pub const GradSrc = enum(u8) { standard, philips, ge, siemens_private, csa, uih, canon };

pub const Image = struct {
    transfer_syntax: TransferSyntax = .explicit_le,
    transfer_syntax_uid: []const u8 = "", // (0002,0010), trimmed
    series_uid: []const u8 = "",
    sop_uid: []const u8 = "",
    sop_class: []const u8 = "", // (0008,0016)
    series_number: i32 = 0,
    series_desc: []const u8 = "",
    protocol: []const u8 = "",
    image_type: []const u8 = "",
    instance_number: i32 = 0,
    acq_number: i32 = 0,
    temporal_pos: i32 = 0,
    acq_time: f64 = -1, // seconds since midnight, -1 absent
    study_date: u64 = 0, // YYYYMMDD, 0 if absent or not numeric
    study_time: f64 = 0, // HHMMSS.frac as a number, 0 if absent
    file_name: []const u8 = "", // set by the caller (borrowed), for the `%b` template code
    file_index: u32 = 0, // position in the list given to `convert` (set by the caller)
    comments: []const u8 = "", // ImageComments (0020,4000)
    echo: i32 = 1,
    echo_set: bool = false, // echo came from a tag (not the default)
    phase: bool = false, // enhanced Complex Image Component == PHASE
    rows: u32 = 0,
    cols: u32 = 0,
    bits_alloc: u16 = 16,
    bits_stored: u16 = 0, // 0 = not given
    high_bit: u16 = 0,
    pixel_repr: u16 = 0,
    overlay: []const u8 = "", // overlay plane (6000,3000): 1 bit per pixel, little-endian bit order
    overlay_rows: u32 = 0,
    overlay_cols: u32 = 0,
    samples: u16 = 1,
    planar: u16 = 0, // PlanarConfiguration: 0 = interleaved RGB
    n_frames: u32 = 1,
    photometric: []const u8 = "",
    iop: [6]f64 = .{ 1, 0, 0, 0, 1, 0 },
    pixel_spacing: [2]f64 = .{ 1, 1 }, // [row spacing, column spacing]
    has_pixel_spacing: bool = false,
    thickness: f64 = 0,
    slice_spacing: f64 = 0, // SpacingBetweenSlices
    ipp: [3]f64 = .{ 0, 0, 0 },
    has_ipp: bool = false,
    slope: f64 = 1,
    intercept: f64 = 0,
    tr: f64 = 0,
    te: f64 = 0,
    b_value: f64 = -1,
    philips_scale_slope: f64 = 0, // (2005,100E): value = pixel / ss + RI / (RS * ss)
    isotropic: bool = false, // Philips diffusion direction 'I' (isotropic)
    pe_axis_known: bool = false, // (0018,1312) present
    pe_along_rows: bool = false, // phase encoding along rows (ROW) rather than columns (COL)
    shared_class: u64 = 0,
    // per source (`GradSrc`) candidates; bit i of `grad_present[s]`: component i read (7 = complete)
    grad_by_src: [7][3]f64 = @splat(.{ 0, 0, 0 }),
    grad_present: [7]u8 = @splat(0),
    mosaic_n: u32 = 0, // slices tiled into this image (Siemens CSA, UIH private tags)
    tile_w: u32 = 0, // UIH tile size in pixels (Siemens tiles are square: ceil(sqrt(mosaic_n)))
    tile_h: u32 = 0,
    slice_normal: [3]f64 = .{ 0, 0, 0 }, // Siemens CSA SliceNormalVector (mosaic)
    // sidecar metadata: strings borrow from the file, text is in `charset` until copied out
    charset: []const u8 = "", // Specific Character Set (0008,0005)
    modality: []const u8 = "",
    manufacturer: []const u8 = "",
    model: []const u8 = "",
    software: []const u8 = "",
    seq_name: []const u8 = "",
    coil: []const u8 = "",
    scanning_seq: []const u8 = "", // (0018,0020), e.g. "EP", "GR"
    seq_variant: []const u8 = "", // (0018,0021)
    scan_options: []const u8 = "", // (0018,0022)
    field_strength: f64 = 0,
    flip_angle: f64 = 0,
    inversion_time: f64 = 0, // ms
    frequency: f64 = 0, // MHz
    bandwidth: f64 = 0, // Hz/pixel (0018,0095)
    averages: f64 = 0,
    etl: i32 = 0,
    is_3d: bool = false, // MRAcquisitionType (0018,0023) is "3D"
    pe_steps: i32 = 0,
    acq_matrix: [4]u16 = .{ 0, 0, 0, 0 }, // freq rows, freq cols, phase rows, cols (0018,1310)
    percent_sampling: f64 = 0,
    percent_phase_fov: f64 = 0,
    csa_pe_positive: i8 = -1, // Siemens CSA PhaseEncodingDirectionPositive, -1 unknown
    csa_bw_pe: f64 = 0, // Siemens CSA BandwidthPerPixelPhaseEncode (Hz/pixel)
    ge_echo_spacing_us: f64 = 0, // GE (0043,102C)
    ge_asset: f64 = 0, // GE (0043,1083)[0]: 1 / phase-encode acceleration (0 = tag absent)
    ge_protocol: []const u8 = "", // GE (0025,101B) gzip-compressed protocol block
    ge_pulse_name: []const u8 = "", // GE (0019,109C) 'epi' / 'epiRT' / 'epi2'
    ge_internal_name: []const u8 = "", // GE (0019,109E) 'EPI' / 'EPI2'
    ge_group_delay_ms: f64 = 0, // GE (0043,107C) epiRT group delay
    ge_has_group_delay: bool = false,
    mb_factor: u32 = 0, // multiband factor from the Siemens protocol text, 0 unknown
    asc_coil: []const u8 = "", // first coil element name in the Siemens protocol text
    siemens_dwell_ns: f64 = 0, // Siemens (0019,1018) RealDwellTime
    acq_duration: f64 = 0, // ms, first non-zero; UIH tiles: last (readout)
    csa_ref_times: []f64 = &.{}, // Siemens CSA MosaicRefAcqTimes / slice timing, ms, owned
    frames: []Frame = &.{}, // enhanced multi-frame: one entry per frame
    pixel: []const u8 = "", // PixelData value (native) or the raw encapsulated item stream
    pixel_encapsulated: bool = false,
    float_pixels: bool = false, // Float Pixel Data (7FE0,0008): parametric maps, IEEE float32
    lossy: []const u8 = "", // "01" if any level says so
    lossy_ratio: []const u8 = "", // (0028,2112), DS, multi-valued
    lossy_method: []const u8 = "", // (0028,2114), CS, multi-valued
    padding: ?u16 = null, // stored bit pattern (US or SS)
    padding_limit: ?u16 = null,
    window_center: []const u8 = "", // DS, in rescaled units
    window_width: []const u8 = "",
    modality_lut: bool = false, // sequence with at least one item
    voi_lut: bool = false,
    owned: ?[]u8 = null, // if the dataset had to be inflated

    fn setGrad(img: *Image, src: GradSrc, g: [3]f64) void {
        img.grad_by_src[@backingInt(src)] = g;
        img.grad_present[@backingInt(src)] = 7;
    }

    pub fn deinit(img: *Image, gpa: Allocator) void {
        if (img.frames.len > 0) gpa.free(img.frames);
        if (img.csa_ref_times.len > 0) gpa.free(img.csa_ref_times);
        if (img.owned) |o| gpa.free(o);
    }
};

// ── helpers ──

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \x00");
}
fn parseNum(s: []const u8) f64 {
    const x = std.fmt.parseFloat(f64, trim(s)) catch return 0;
    return if (std.math.isFinite(x)) x else 0;
}

fn finiteOrZero(x: f64) f64 {
    return if (std.math.isFinite(x)) x else 0;
}

fn hasUidBranch(uid: []const u8, branch: []const u8) bool {
    return std.mem.startsWith(u8, uid, branch) and
        (uid.len == branch.len or uid[branch.len] == '.');
}

// not images of the series even with its UID; 1.1.66 raw / registration, .88 structured reports,
// .104 encapsulated documents, .7 secondary capture without position
pub fn isNonImage(img: *const Image) bool {
    const c = img.sop_class;
    if (img.pixel.len == 0) return true; // e.g. Philips private series objects
    const storage = "1.2.840.10008.5.1.4.1.1.";
    const raw_or_registration = hasUidBranch(c, storage ++ "66") and
        !std.mem.eql(u8, c, storage ++ "66.4"); // 66.4 = Segmentation
    const structured_report = hasUidBranch(c, storage ++ "88");
    const encapsulated_document = hasUidBranch(c, storage ++ "104");
    if (raw_or_registration or structured_report or encapsulated_document) return true;
    return hasUidBranch(c, storage ++ "7") and !img.has_ipp and img.n_frames <= 1;
}

fn parseInt(comptime T: type, s: []const u8) T {
    return std.math.cast(T, std.fmt.parseInt(i64, trim(s), 10) catch 0) orelse 0;
}
fn ascValue(v: []const u8, key: []const u8) ?[]const u8 { // "key = 2" or `key = ""name""`
    const at = std.mem.indexOf(u8, v, key) orelse return null;
    var p = at + key.len;
    while (p < v.len and (v[p] == ' ' or v[p] == '\t' or v[p] == '=')) p += 1;
    var e = p;
    while (e < v.len and v[e] != '\n' and v[e] != '\r' and v[e] != 0) e += 1;
    return std.mem.trim(u8, v[p..e], " \t\"");
}

fn ascHeader(img: *Image, v: []const u8) void { // multiband factor and coil name
    if (ascValue(v, "sSliceAcceleration.lMultiBandFactor")) |x| img.mb_factor = parseInt(u32, x);
    if (img.mb_factor == 0 and std.mem.indexOf(u8, v, "cmrr_mbep2d") != null) {
        if (ascValue(v, "sWiPMemBlock.alFree[13]")) |x| img.mb_factor = parseInt(u32, x);
    }
    if (ascValue(v, "sCoilElementID.tCoilID")) |x| img.asc_coil = x;
}

fn parseNums(s: []const u8, out: []f64) usize {
    var it = std.mem.splitScalar(u8, trim(s), '\\');
    var n: usize = 0;
    while (it.next()) |t| : (n += 1) {
        if (n == out.len) break;
        out[n] = parseNum(t);
    }
    return n;
}
fn firstNum(s: []const u8) f64 {
    var it = std.mem.splitScalar(u8, trim(s), '\\');
    return parseNum(it.next() orelse "");
}
fn dateTimeSec(s0: []const u8) f64 { // monotone, not calendar-exact, timezone dropped
    const raw = trim(s0);
    const s = raw[0 .. std.mem.indexOfAny(u8, raw, "+-") orelse raw.len];
    if (s.len < 8) return 0;
    const day = parseInt(u32, s[0..4]) * 372 + parseInt(u32, s[4..6]) * 31 + parseInt(u32, s[6..8]);
    return @as(f64, @floatFromInt(day)) * 86400 + (if (s.len > 8) timeSec(s[8..]) else 0);
}

fn digits(v: []const u8, max: usize) u64 { // 0 if none ("***" etc.)
    const t = trim(v);
    var n: u64 = 0;
    for (t[0..@min(t.len, max)]) |ch| {
        if (!std.ascii.isDigit(ch)) break;
        n = n * 10 + (ch - '0');
    }
    return n;
}

fn timeSec(s0: []const u8) f64 {
    const s = trim(s0);
    if (s.len < 2) return 0;
    const h = parseInt(u32, s[0..2]);
    const m = if (s.len >= 4) parseInt(u32, s[2..4]) else 0;
    const sec = if (s.len > 4) parseNum(s[4..]) else 0;
    return @as(f64, @floatFromInt(h)) * 3600 + @as(f64, @floatFromInt(m)) * 60 + sec;
}
pub fn hhmmssF32(hhmmss: f64) f64 { // rounded to f32 as dcm2niix keeps it
    const x: f64 = @as(f32, @floatCast(hhmmss));
    const h = @floor(x / 10000);
    const m = @floor((x - h * 10000) / 100);
    return h * 3600 + m * 60 + (x - h * 10000 - m * 100);
}
fn isGE(m: []const u8) bool {
    return m.len >= 2 and std.ascii.eqlIgnoreCase(m[0..2], "ge");
}

// GE binary scan header: bit 2 at 0x30 (EPI only) is the phase-encode polarity, stored as Siemens
// PhaseEncodingDirectionPositive. A bottom-up ky order (0x394, 0x308 from 25.002) inverts it
fn gePolarity(img: *Image, v: []const u8) void {
    if (v.len < 916) return;
    const off: usize = le(u16, v[24..]);
    if (v.len < off + 916) return;
    const version: f64 = le(f32, v[off..]);
    if (!(version >= 5.0 and version <= 40.0)) return;
    const h = off + (if (version >= 25.002) @as(usize, 0x4c) else 0);
    const ky_off: usize = if (version >= 25.002) 0x394 - 0x8c else 0x394;
    if (h + @max(ky_off + 2, 0x3a + 2) > v.len) return;
    if (le(u16, v[h + 0x3a ..]) & 0x800 == 0) return; // not EPI
    var positive = le(u16, v[h + 0x30 ..]) & 4 == 0;
    if (le(u16, v[h + ky_off ..]) == 2) positive = !positive;
    img.csa_pe_positive = if (positive) 1 else 0;
}

fn le(comptime T: type, b: []const u8) T { // caller checks the length
    const U = @Int(.unsigned, @bitSizeOf(T));
    return @bitCast(std.mem.readInt(U, b[0..@sizeOf(T)], .little));
}
fn tagAt(b: []const u8) u32 { // group << 16 | element
    return @as(u32, le(u16, b)) << 16 | le(u16, b[2..]);
}
fn u16OrZero(v: []const u8) u16 {
    return if (v.len >= 2) le(u16, v) else 0;
}
fn looksAsciiDs(v: []const u8) bool {
    var has_digit = false;
    for (v) |c| {
        if (c >= '0' and c <= '9') {
            has_digit = true;
        } else switch (c) {
            ' ', '+', '-', '.', 'e', 'E', '\\', 0 => {},
            else => return false,
        }
    }
    return has_digit;
}

fn readFloatOrDs(v: []const u8, vr: [2]u8) f64 {
    if (vr[0] != 0) {
        if (std.mem.eql(u8, &vr, "FD")) return if (v.len >= 8) finiteOrZero(le(f64, v)) else 0;
        if (std.mem.eql(u8, &vr, "FL")) return if (v.len >= 4) finiteOrZero(le(f32, v)) else 0;
        return parseNum(v);
    }
    if (v.len == 8 and !looksAsciiDs(v)) return finiteOrZero(le(f64, v));
    return parseNum(v);
}
const tag_item: u32 = 0xFFFEE000;
const tag_item_end: u32 = 0xFFFEE00D;
const tag_seq_end: u32 = 0xFFFEE0DD;
const undefined_len: u32 = 0xFFFFFFFF;

pub fn isLongVr(vr: [2]u8) bool { // 2 reserved bytes + 32 bit length
    const long = [_][2]u8{
        "OB".*, "OD".*, "OF".*, "OL".*, "OV".*, "OW".*, "SQ".*,
        "SV".*, "UC".*, "UN".*, "UR".*, "UT".*, "UV".*,
    };
    for (long) |l| if (std.mem.eql(u8, &l, &vr)) return true;
    return false;
}

fn isBinaryNonSeq(tag: u32) bool { // payloads may start like `tag_item`
    return switch (tag) {
        0x7FE00010, 0x7FE00008, 0x7FE00009, 0x60003000, 0x00291010, 0x00291020, 0x0025101B, 0x0043102A => true,
        else => false,
    };
}

// ── walker ──

const Path = struct {
    tags: [6]u32 = undefined,
    idx: [6]u32 = undefined,
    len: u8 = 0,

    fn push(p: Path, tag: u32, i: u32) Path {
        var q = p;
        if (q.len < q.tags.len) {
            q.tags[q.len] = tag;
            q.idx[q.len] = i;
            q.len += 1;
        }
        return q;
    }
};

const sq_shared: u32 = 0x52009229;
const sq_perframe: u32 = 0x52009230;

const max_seq_depth = 32;

const Walker = struct {
    gpa: Allocator,
    img: *Image,

    fn frame(w: *Walker, i: u32) Allocator.Error!?*Frame {
        const n = @max(w.img.n_frames, w.img.mosaic_n); // UIH tile positions go in `frames`
        if (i >= n) return null;
        if (w.img.frames.len < n) {
            const old = w.img.frames.len;
            w.img.frames = try w.gpa.realloc(w.img.frames, n);
            @memset(w.img.frames[old..], .{});
        }
        return &w.img.frames[i];
    }

    // returns bytes consumed
    fn dataset(w: *Walker, b: []const u8, explicit: bool, path: Path, depth: usize) Error!usize {
        if (depth >= max_seq_depth) return Error.Truncated;
        var p: usize = 0;
        while (b.len - p >= 8) {
            const group = le(u16, b[p..]);
            const tag = tagAt(b[p..]);
            if (tag == tag_item_end) return p + 8;
            if (tag == tag_seq_end) return p;
            var vr: [2]u8 = .{ 0, 0 };
            var len: u32 = undefined;
            var hdr: usize = 8;
            if (explicit and group != 0xFFFE) {
                vr = b[p + 4 ..][0..2].*;
                if (isLongVr(vr)) {
                    if (b.len - p < 12) return Error.Truncated;
                    len = le(u32, b[p + 8 ..]);
                    hdr = 12;
                } else len = le(u16, b[p + 6 ..]);
            } else len = le(u32, b[p + 4 ..]);
            const undef = len == undefined_len;
            const start = p + hdr;
            const implicit_seq = !explicit and group != 0xFFFE and !isBinaryNonSeq(tag) and
                (undef or (len >= 8 and b.len - start >= 4 and tagAt(b[start..]) == tag_item));
            const explicit_un_seq = explicit and std.mem.eql(u8, &vr, "UN") and undef and
                tag != 0x7FE00010;
            const is_seq = (vr[0] == 'S' and vr[1] == 'Q') or implicit_seq or explicit_un_seq;
            if (is_seq) {
                const seq_len: ?u32 = if (undef) null else len;
                // PS3.5: undefined UN holds implicit VR LE
                const seq_explicit = if (explicit_un_seq) false else explicit;
                p = start + try w.sequence(b[start..], seq_len, seq_explicit, tag, path, depth + 1);
                continue;
            }
            if (tag == 0x7FE00010 and undef) { // encapsulated: keep the item stream
                var q = start;
                while (b.len - q >= 8 and tagAt(b[q..]) != tag_seq_end) {
                    const item_len: usize = le(u32, b[q + 4 ..]);
                    if (item_len > b.len - (q + 8)) {
                        q = b.len;
                        break;
                    }
                    q += 8 + item_len;
                }
                w.img.pixel = b[start..q];
                w.img.pixel_encapsulated = true;
                p = q + @min(@as(usize, 8), b.len - q);
                continue;
            }
            if (undef) return Error.Truncated;
            const ulen: usize = len;
            if (ulen > b.len - start) {
                if (tag == 0x7FE00010) { // tolerate truncated pixel data
                    w.img.pixel = b[start..];
                    return b.len;
                }
                return Error.Truncated;
            }
            try w.handleElement(path, tag, vr, b[start..][0..ulen]);
            p = start + ulen;
        }
        return b.len;
    }

    // `len` null = undefined
    fn sequence(w: *Walker, b: []const u8, len: ?u32, explicit: bool, tag: u32, path: Path, depth: usize) Error!usize {
        if (depth >= max_seq_depth) return Error.Truncated;
        const end = if (len) |l| @min(@as(usize, l), b.len) else b.len;
        var p: usize = 0;
        var idx: u32 = 0;
        while (end - p >= 8) {
            const t = tagAt(b[p..]);
            const l = le(u32, b[p + 4 ..]);
            p += 8;
            if (t == tag_seq_end) break;
            if (t != tag_item) return Error.Truncated;
            const sub = path.push(tag, idx);
            if (l == undefined_len) {
                p += try w.dataset(b[p..end], explicit, sub, depth + 1);
            } else {
                const ie = p + @min(@as(usize, l), end - p);
                _ = try w.dataset(b[p..ie], explicit, sub, depth + 1);
                p = ie;
            }
            idx += 1;
        }
        if (idx > 0 and (tag == 0x00283000 or tag == 0x00283010)) {
            const in_groups = path.len > 0 and path.len <= 2 and
                (path.tags[0] == sq_shared or path.tags[0] == sq_perframe);
            if (path.len == 0 or in_groups) {
                if (tag == 0x00283000) w.img.modality_lut = true else w.img.voi_lut = true;
            }
        }
        return if (len != null) end else p;
    }

    fn phaseEncode(w: *Walker, v: []const u8) void {
        w.img.pe_along_rows = std.mem.startsWith(u8, trim(v), "ROW");
        w.img.pe_axis_known = trim(v).len > 0;
    }

    fn setGradient(w: *Walker, src: GradSrc, v: []const u8, vr: [2]u8) void {
        var g: [3]f64 = undefined;
        if (vr[0] != 0) {
            if (std.mem.eql(u8, &vr, "FD")) {
                if (v.len < 24) return;
                for (0..3) |i| g[i] = finiteOrZero(le(f64, v[i * 8 ..]));
            } else if (std.mem.eql(u8, &vr, "FL")) {
                if (v.len < 12) return;
                for (0..3) |i| g[i] = finiteOrZero(le(f32, v[i * 4 ..]));
            } else if (parseNums(v, &g) != 3) return;
        } else if (v.len == 24 and src != .ge and !looksAsciiDs(v)) {
            for (0..3) |i| g[i] = finiteOrZero(le(f64, v[i * 8 ..]));
        } else if (parseNums(v, &g) != 3) return;
        w.img.setGrad(src, g);
    }

    fn setPixelSpacing(w: *Walker, v: []const u8) void {
        _ = parseNums(v, &w.img.pixel_spacing);
        w.img.has_pixel_spacing = true;
    }
    fn setGradientComp(w: *Walker, src: GradSrc, i: u32, x: f64) void {
        w.img.grad_by_src[@backingInt(src)][i] = x;
        w.img.grad_present[@backingInt(src)] |= @as(u8, 1) << @intCast(i);
    }

    fn setLossy(w: *Walker, v: []const u8) void { // once "01", it stays
        if (!std.mem.eql(u8, w.img.lossy, "01")) w.img.lossy = trim(v);
    }

    fn handleElement(w: *Walker, path: Path, tag: u32, vr: [2]u8, v: []const u8) Error!void {
        const img = w.img;
        switch (path.len) {
            0 => switch (tag) {
                0x00080005 => img.charset = trim(v),
                0x00080008 => img.image_type = trim(v),
                0x00080060 => img.modality = trim(v),
                0x00080070 => img.manufacturer = trim(v),
                0x00081090 => img.model = trim(v),
                0x00180087 => img.field_strength = parseNum(v),
                0x00181020 => img.software = trim(v),
                0x00180024 => img.seq_name = trim(v),
                0x00180020 => img.scanning_seq = trim(v),
                0x00180021 => img.seq_variant = trim(v),
                0x00180022 => img.scan_options = trim(v),
                0x00181250 => img.coil = trim(v),
                0x00181314 => img.flip_angle = parseNum(v),
                0x00180082 => img.inversion_time = parseNum(v),
                0x00180084 => img.frequency = parseNum(v),
                0x00180095 => img.bandwidth = parseNum(v),
                0x00180083 => img.averages = parseNum(v),
                0x00180091 => img.etl = parseInt(i32, v),
                0x00180023 => {
                    img.is_3d = v.len >= 2 and v[0] == '3' and std.ascii.toUpper(v[1]) == 'D';
                },
                0x00180089 => img.pe_steps = parseInt(i32, v),
                0x00180093 => img.percent_sampling = parseNum(v),
                0x00180094 => img.percent_phase_fov = parseNum(v),
                0x00181310 => if (v.len >= 8) for (0..4) |i| {
                    img.acq_matrix[i] = le(u16, v[i * 2 ..]);
                },
                0x00191018 => img.siemens_dwell_ns = parseNum(v),
                // GE RX27+: LINEAR = flipped
                0x00189034 => if (isGE(img.manufacturer) and v.len >= 1) {
                    if (std.ascii.toUpper(v[0]) == 'L') img.csa_pe_positive = 0;
                    if (std.ascii.toUpper(v[0]) == 'R') img.csa_pe_positive = 1;
                },
                0x0043102A => {
                    if (isGE(img.manufacturer) and img.csa_pe_positive < 0) gePolarity(img, v);
                },
                0x0025101B => if (isGE(img.manufacturer) and v.len > 4) { // u32 length, then gzip
                    const glen: usize = le(u32, v);
                    img.ge_protocol = v[4 .. 4 + @min(v.len - 4, glen)];
                },
                0x0019109C => img.ge_pulse_name = trim(v),
                0x0019109E => img.ge_internal_name = trim(v),
                0x0043107C => if (v.len >= 4) {
                    img.ge_group_delay_ms = @as(f64, le(f32, v)) * 1000;
                    img.ge_has_group_delay = true;
                },
                0x0043102C => if (v.len >= 2) {
                    img.ge_echo_spacing_us = @floatFromInt(std.mem.readInt(i16, v[0..2], .little));
                },
                0x00431083 => { // e.g. "0.5\\1"
                    const f = firstNum(v);
                    if (f > 0) img.ge_asset = f;
                },
                0x004310B6 => { // GE: first value is the hyperband (multiband) factor
                    const f: u32 = core.satInt(u32, @min(firstNum(v), 1e6));
                    if (f > 1 and img.mb_factor == 0) img.mb_factor = f;
                },
                0x00080032 => if (trim(v).len >= 2) {
                    img.acq_time = timeSec(v);
                },
                0x00080020 => img.study_date = digits(v, 8),
                0x00080030 => img.study_time = parseNum(v),
                0x00189073 => if (img.acq_duration == 0) {
                    img.acq_duration = readFloatOrDs(v, vr);
                },
                0x0008103E => img.series_desc = trim(v),
                0x00181030 => img.protocol = trim(v),
                0x00180050 => img.thickness = parseNum(v),
                0x00180080 => img.tr = parseNum(v),
                0x00180081 => img.te = parseNum(v),
                0x00181312 => w.phaseEncode(v),
                0x00180086 => {
                    img.echo = parseInt(i32, v);
                    img.echo_set = true;
                },
                0x00180088 => img.slice_spacing = parseNum(v),
                0x00181164 => if (!img.has_pixel_spacing) {
                    _ = parseNums(v, &img.pixel_spacing); // ImagerPixelSpacing: fallback only
                },
                0x00189087 => img.b_value = readFloatOrDs(v, vr),
                0x00189089 => w.setGradient(.standard, v, vr),
                0x2005_10B0, 0x2005_10B1, 0x2005_10B2 => if (v.len == 4) {
                    w.setGradientComp(.philips, tag - 0x2005_10B0, le(f32, v));
                },
                0x0019_10BB, 0x0019_10BC, 0x0019_10BD => w.setGradientComp(.ge, tag - 0x0019_10BB, parseNum(v)),
                0x0019_100E => w.setGradient(.siemens_private, v, vr),
                0x0065_1037 => w.setGradient(.uih, v, vr),
                0x0065_1009 => if (img.b_value < 0 and v.len == 8) {
                    img.b_value = le(f64, v);
                },
                0x0020_4000 => { // Canon: "b=1500(0.895,0.000,0.445)" in ImageComments
                    const t = trim(v);
                    img.comments = t;
                    const open = std.mem.indexOfScalar(u8, t, '(');
                    if (std.mem.startsWith(u8, t, "b=")) if (open) |open_at| {
                        const close = std.mem.indexOfScalarPos(u8, t, open_at, ')') orelse t.len;
                        var g: [3]f64 = undefined;
                        var it = std.mem.splitScalar(u8, t[open_at + 1 .. close], ',');
                        var k: usize = 0;
                        while (it.next()) |tok| : (k += 1) {
                            if (k < 3) g[k] = parseNum(tok);
                        }
                        if (k == 3) img.setGrad(.canon, g);
                    };
                },
                0x0043_1039 => if (img.b_value < 0) { // GE: b-value (+ shell offset)
                    img.b_value = @mod(firstNum(v), 100000);
                },
                0x00080016 => img.sop_class = trim(v),
                0x00080018 => img.sop_uid = trim(v),
                0x0020000E => img.series_uid = trim(v),
                0x00200011 => img.series_number = parseInt(i32, v),
                0x00200012 => img.acq_number = parseInt(i32, v),
                0x00200013 => img.instance_number = parseInt(i32, v),
                0x00200100 => img.temporal_pos = parseInt(i32, v),
                0x00200032 => img.has_ipp = parseNums(v, &img.ipp) == 3,
                0x00200037 => _ = parseNums(v, &img.iop),
                0x00280002 => img.samples = u16OrZero(v),
                0x00280006 => img.planar = u16OrZero(v),
                0x00280004 => img.photometric = trim(v),
                0x00280008 => img.n_frames = @max(1, parseInt(u32, v)),
                0x00280010 => img.rows = u16OrZero(v),
                0x00280011 => img.cols = u16OrZero(v),
                0x00280030 => w.setPixelSpacing(v),
                0x00280100 => img.bits_alloc = u16OrZero(v),
                0x00280101 => img.bits_stored = u16OrZero(v),
                0x00280102 => img.high_bit = u16OrZero(v),
                0x00280103 => img.pixel_repr = u16OrZero(v),
                0x00281052 => img.intercept = parseNum(v),
                0x00281053 => img.slope = parseNum(v),
                0x00282110 => w.setLossy(v),
                0x00282112 => img.lossy_ratio = trim(v),
                0x00282114 => img.lossy_method = trim(v),
                0x00281050 => img.window_center = trim(v),
                0x00281051 => img.window_width = trim(v),
                0x00280120 => if (v.len >= 2) {
                    img.padding = le(u16, v);
                },
                0x00280121 => if (v.len >= 2) {
                    img.padding_limit = le(u16, v);
                },
                0x0019100A => if (img.mosaic_n == 0) {
                    img.mosaic_n = u16OrZero(v);
                },
                0x0019100C => if (img.b_value < 0) {
                    img.b_value = parseNum(v);
                },
                0x20011003 => if (img.b_value < 0 and v.len == 4) {
                    img.b_value = le(f32, v);
                },
                0x20011004 => img.isotropic = trim(v).len > 0 and trim(v)[0] == 'I',
                0x2005100E => if (v.len == 4) {
                    img.philips_scale_slope = le(f32, v);
                },
                0x00651004 => { // UIH tile size "64*64"
                    var it = std.mem.splitScalar(u8, trim(v), '*');
                    img.tile_w = parseInt(u32, it.next() orelse "");
                    img.tile_h = parseInt(u32, it.next() orelse "");
                },
                0x00651050 => if (img.mosaic_n == 0) {
                    img.mosaic_n = core.satInt(@TypeOf(img.mosaic_n), parseNum(v));
                },
                0x00291010 => try w.parseCsa(v),
                0x00291020 => ascHeader(img, v),
                0x60000010 => img.overlay_rows = u16OrZero(v),
                0x60000011 => img.overlay_cols = u16OrZero(v),
                0x60003000 => img.overlay = v,
                0x7FE00010 => img.pixel = v,
                0x7FE00008, 0x7FE00009 => { // Float / Double Float Pixel Data
                    img.pixel = v;
                    img.float_pixels = true;
                    img.bits_alloc = if (tag == 0x7FE00008) 32 else 64;
                },
                else => {},
            },
            1 => if (path.tags[0] == 0x00651051) {
                const f = (try w.frame(path.idx[0])) orelse return;
                switch (tag) {
                    0x00200032 => f.has_ipp = parseNums(v, &f.ipp) == 3,
                    0x00080032 => {
                        f.time_of_day = hhmmssF32(parseNum(v));
                        img.acq_time = timeSec(v); // as dcm2niix
                    },
                    // last wins, as dcm2niix on dcm_qa_uih
                    0x00189073 => img.acq_duration = readFloatOrDs(v, vr),
                    else => {},
                }
            },
            3 => if (path.tags[0] == sq_perframe and path.tags[1] == 0x00189117 and
                path.tags[2] == 0x00189076 and tag == 0x00189089 and v.len >= 24)
            {
                const f = (try w.frame(path.idx[0])) orelse return;
                for (0..3) |i| f.grad[i] = le(f64, v[i * 8 ..]);
                f.has_grad = true;
            },
            2 => {
                const a = path.tags[0];
                const b2 = path.tags[1];
                // not per standard, but writers do it
                if ((a == sq_shared or a == sq_perframe) and tag == 0x00282110) w.setLossy(v);
                const frame_type = b2 == 0x00189226 and tag == 0x00089007;
                if (frame_type or b2 == 0x00189114 and tag == 0x00189082) {
                    const h = std.hash.Wyhash.hash(tag, v);
                    if (a == sq_shared) img.shared_class ^= h else if (a == sq_perframe) {
                        const f = (try w.frame(path.idx[0])) orelse return;
                        f.class ^= h;
                    }
                }
                if (b2 == 0x00189226 and tag == 0x00089208 and std.mem.eql(u8, trim(v), "PHASE")) {
                    if (a == sq_perframe) {
                        const f = (try w.frame(path.idx[0])) orelse return;
                        f.phase = true;
                    } else img.phase = true;
                }
                const xa_item = b2 == 0x002110FE or b2 == 0x002111FE;
                if (xa_item and (a == sq_shared or a == sq_perframe) and tag >> 16 == 0x0021) {
                    // Siemens XA keeps old CSA values in a private item whose creator slot differs
                    // between releases, so only the low byte is matched (as dcm2niix)
                    const lo = tag & 0xFF;
                    if (a == sq_shared) switch (lo) {
                        0x5A => img.scanning_seq = trim(v),
                        0x5B => img.seq_variant = trim(v),
                        0x5C => img.scan_options = trim(v),
                        0x09 => if (img.mb_factor == 0) { // "p2s3": in-plane 2, multiband 3
                            const t = trim(v);
                            if (std.mem.indexOfScalar(u8, t, 's')) |i| {
                                const f = parseInt(u32, t[i + 1 ..]);
                                if (f > 1) img.mb_factor = f;
                            }
                        },
                        else => {},
                    } else switch (lo) {
                        // "X_<echo>_...": XA has no (0018,0086)
                        0x06 => if (v.len > 2 and v[0] == 'X' and v[1] == '_') {
                            const e_end = std.mem.indexOfScalarPos(u8, v, 2, '_') orelse v.len;
                            const e = parseInt(i32, v[2..e_end]);
                            if (e > 0) {
                                if (try w.frame(path.idx[0])) |f| f.echo = e;
                                if (!img.echo_set and path.idx[0] == 0 and img.n_frames <= 1) {
                                    img.echo = e;
                                    img.echo_set = true;
                                }
                            }
                        },
                        0x04 => if ((try w.frame(path.idx[0]))) |f| {
                            f.time_after_start = parseNum(v);
                        },
                        0x1C => switch (parseInt(i32, v)) { // PhaseEncodingDirectionPositive
                            0 => img.csa_pe_positive = 0,
                            1 => img.csa_pe_positive = 1,
                            else => {},
                        },
                        0x42 => img.siemens_dwell_ns = parseNum(v),
                        0x53 => img.csa_bw_pe = readFloatOrDs(v, vr),
                        else => {},
                    }
                } else if (a == sq_shared) {
                    switch (b2) {
                        0x00209116 => if (tag == 0x00200037) {
                            _ = parseNums(v, &img.iop);
                        },
                        0x00289110 => switch (tag) {
                            0x00280030 => w.setPixelSpacing(v),
                            0x00180050 => img.thickness = parseNum(v),
                            0x00180088 => img.slice_spacing = parseNum(v),
                            else => {},
                        },
                        0x00289145 => switch (tag) {
                            0x00281052 => img.intercept = parseNum(v),
                            0x00281053 => img.slope = parseNum(v),
                            else => {},
                        },
                        0x00289132 => switch (tag) { // Frame VOI LUT
                            0x00281050 => img.window_center = trim(v),
                            0x00281051 => img.window_width = trim(v),
                            else => {},
                        },
                        0x00189112 => switch (tag) { // MR timing
                            0x00180080 => img.tr = parseNum(v),
                            0x00181314 => img.flip_angle = parseNum(v),
                            0x00180091 => img.etl = parseInt(i32, v),
                            else => {},
                        },
                        0x00189006 => switch (tag) { // MR imaging modifier
                            0x00180095 => img.bandwidth = readFloatOrDs(v, vr),
                            0x00189098 => img.frequency = readFloatOrDs(v, vr),
                            else => {},
                        },
                        0x00189115 => if (tag == 0x00189079 and v.len >= 8 and
                            img.inversion_time == 0)
                        {
                            img.inversion_time = finiteOrZero(le(f64, v));
                        },
                        0x00189042 => if (tag == 0x00181250) {
                            img.coil = trim(v);
                        },
                        0x00189125 => switch (tag) { // MR FOV geometry
                            0x00180093 => img.percent_sampling = readFloatOrDs(v, vr),
                            0x00180094 => img.percent_phase_fov = readFloatOrDs(v, vr),
                            0x00189231 => {
                                img.pe_steps =
                                    if (v.len == 2) @intCast(u16OrZero(v)) else parseInt(i32, v);
                            },
                            0x00181312 => w.phaseEncode(v),
                            else => {},
                        },
                        else => {},
                    }
                } else if (a == sq_perframe) {
                    const f = (try w.frame(path.idx[0])) orelse return;
                    switch (b2) {
                        0x00209113 => if (tag == 0x00200032) {
                            f.has_ipp = parseNums(v, &f.ipp) == 3;
                        },
                        0x00209111 => switch (tag) {
                            0x00189074 => f.acq_datetime = dateTimeSec(v),
                            0x00209128 => {
                                const index = if (v.len >= 4) le(u32, v) else 0;
                                f.time_index = @intCast(@min(std.math.maxInt(i32), index));
                            },
                            0x00209157 => if (v.len >= 4) {
                                f.volume_index = le(u32, v[v.len - 4 ..]);
                            },
                            else => {},
                        },
                        0x00209116 => if (tag == 0x00200037) {
                            _ = parseNums(v, &f.iop);
                            if (path.idx[0] == 0) _ = parseNums(v, &img.iop);
                        },
                        0x00289110 => if (tag == 0x00280030 and !img.has_pixel_spacing) {
                            w.setPixelSpacing(v);
                        } else if (tag == 0x00180050 and img.thickness == 0) {
                            img.thickness = parseNum(v);
                        },
                        0x00289145 => switch (tag) {
                            0x00281052 => {
                                f.intercept = parseNum(v);
                                f.has_rescale = true;
                            },
                            0x00281053 => {
                                f.slope = parseNum(v);
                                f.has_rescale = true;
                            },
                            else => {},
                        },
                        0x00289132 => switch (tag) { // Frame VOI LUT
                            0x00281050 => f.window_center = trim(v),
                            0x00281051 => f.window_width = trim(v),
                            else => {},
                        },
                        0x00189117 => switch (tag) {
                            0x00189087 => f.b_value = readFloatOrDs(v, vr),
                            0x00189075 => f.isotropic =
                                std.mem.startsWith(u8, trim(v), "ISOTROPIC"),
                            else => {},
                        },
                        0x00189114 => if (tag == 0x00189082) {
                            f.te = readFloatOrDs(v, vr);
                            if (path.idx[0] == 0 and img.te == 0) img.te = f.te;
                        },
                        0x2005140F => if (tag == 0x2005100E and v.len == 4) {
                            f.philips_scale_slope = le(f32, v);
                        } else if (path.idx[0] == 0) switch (tag) {
                            0x00180020 => img.scanning_seq = trim(v),
                            0x00180021 => img.seq_variant = trim(v),
                            else => {},
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    const CsaField = enum { // "SV10": named tags with string items
        NumberOfImagesInMosaic,
        B_value,
        DiffusionGradientDirection,
        SliceNormalVector,
        PhaseEncodingDirectionPositive,
        BandwidthPerPixelPhaseEncode,
        MosaicRefAcqTimes,
    };

    fn parseCsa(w: *Walker, b: []const u8) Allocator.Error!void {
        if (b.len < 16 or !std.mem.eql(u8, b[0..4], "SV10")) return;
        const n_tags = le(u32, b[8..]);
        var p: usize = 16;
        for (0..n_tags) |_| {
            if (b.len - p < 84) return;
            const name = std.mem.sliceTo(b[p..][0..64], 0);
            const n_items = le(u32, b[p + 76 ..]);
            p += 84;
            const img = w.img;
            const field = std.meta.stringToEnum(CsaField, name);
            var vals: [3]f64 = .{ 0, 0, 0 };
            var nv: usize = 0;
            var times: std.ArrayList(f64) = .empty;
            defer times.deinit(w.gpa);
            const want_times = field != null and field.? == .MosaicRefAcqTimes;
            for (0..n_items) |_| {
                if (b.len - p < 16) return;
                const l: usize = le(u32, b[p..]);
                p += 16;
                if (l > b.len - p) return;
                if (field != null and l > 0) {
                    const x = parseNum(std.mem.sliceTo(b[p..][0..l], 0));
                    if (nv < 3) vals[nv] = x;
                    if (want_times) try times.append(w.gpa, x);
                    nv += 1;
                }
                const padded = std.math.add(usize, l, 3) catch return;
                const step = padded & ~@as(usize, 3);
                p += @min(step, b.len - p);
            }
            if (nv == 0) continue;
            switch (field orelse continue) {
                .NumberOfImagesInMosaic => img.mosaic_n = core.satInt(u32, vals[0]),
                .B_value => img.b_value = vals[0],
                .DiffusionGradientDirection => if (nv == 3) img.setGrad(.csa, vals),
                .PhaseEncodingDirectionPositive => img.csa_pe_positive = if (vals[0] != 0) 1 else 0,
                .BandwidthPerPixelPhaseEncode => img.csa_bw_pe = vals[0],
                .MosaicRefAcqTimes => if (img.csa_ref_times.len == 0) {
                    img.csa_ref_times = try times.toOwnedSlice(w.gpa);
                },
                .SliceNormalVector => img.slice_normal = vals,
            }
        }
    }
};

fn transferSyntaxFromUid(uid0: []const u8) TransferSyntax {
    const uid = trim(uid0);
    const eql = std.mem.eql;
    if (eql(u8, uid, "1.2.840.10008.1.2")) return .implicit_le;
    if (eql(u8, uid, "1.2.840.10008.1.2.1")) return .explicit_le;
    if (eql(u8, uid, "1.2.840.10008.1.2.1.99")) return .deflated;
    if (eql(u8, uid, "1.2.840.10008.1.2.2")) return .explicit_be;
    if (eql(u8, uid, "1.2.840.10008.1.2.5")) return .rle;
    if (std.mem.startsWith(u8, uid, "1.2.840.10008.1.2.4.")) {
        const n = std.fmt.parseInt(u32, uid["1.2.840.10008.1.2.4.".len..], 10) catch 0;
        return switch (n) {
            50, 51 => .jpeg_baseline,
            57, 70 => .jpeg_lossless,
            80, 81 => .jpeg_ls,
            90, 91 => .jpeg2000,
            else => .other_encapsulated,
        };
    }
    return .explicit_le; // unknown: assume plain
}

pub fn parse(gpa: Allocator, bytes: []const u8) Error!Image { // borrows from `bytes` (and `owned`)
    var img: Image = .{};
    errdefer img.deinit(gpa);
    var p: usize = 0;
    if (bytes.len >= 132 and std.mem.eql(u8, bytes[128..132], "DICM")) {
        p = 132;
    } else if (bytes.len < 8) return Error.NotDicom;

    var have_meta = false; // file meta is always explicit VR LE
    while (p + 8 <= bytes.len and le(u16, bytes[p..]) == 0x0002) {
        have_meta = true;
        const tag: u32 = @as(u32, 2) << 16 | le(u16, bytes[p + 2 ..]);
        const vr = bytes[p + 4 ..][0..2].*;
        var len: usize = le(u16, bytes[p + 6 ..]);
        var hdr: usize = 8;
        if (isLongVr(vr)) {
            if (p + 12 > bytes.len) return Error.Truncated;
            len = le(u32, bytes[p + 8 ..]);
            hdr = 12;
        }
        if (len > bytes.len - (p + hdr)) return Error.Truncated;
        if (tag == 0x00020010) {
            img.transfer_syntax_uid = trim(bytes[p + hdr ..][0..len]);
            img.transfer_syntax = transferSyntaxFromUid(img.transfer_syntax_uid);
        }
        p += hdr + len;
    }
    if (!have_meta) { // no preamble/meta: sniff explicit vs implicit from the first VR bytes
        const explicit = bytes.len - p >= 6 and
            std.ascii.isUpper(bytes[p + 4]) and std.ascii.isUpper(bytes[p + 5]);
        img.transfer_syntax = if (explicit) .explicit_le else .implicit_le;
        if (p == 0 and !explicit and le(u16, bytes) > 0x0100) return Error.NotDicom;
    }

    var body = bytes[p..];
    switch (img.transfer_syntax) {
        // retired; dropped like a non-DICOM file
        .explicit_be => return Error.UnsupportedTransferSyntax,
        .deflated => {
            img.owned = inflate.inflateAlloc(gpa, body, body.len *| 4) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return Error.Truncated,
            };
            body = img.owned.?;
        },
        else => {},
    }
    var w: Walker = .{ .gpa = gpa, .img = &img };
    _ = try w.dataset(body, img.transfer_syntax != .implicit_le, .{}, 0);
    if (img.rows == 0 or img.cols == 0) return Error.NotDicom;
    return img;
}

fn expectNonImage(want: bool, suffix: []const u8, pixel: []const u8, has_ipp: bool) !void {
    var buf: [64]u8 = undefined;
    const class = try std.fmt.bufPrint(&buf, "1.2.840.10008.5.1.4.1.1.{s}", .{suffix});
    const img: Image = .{ .sop_class = class, .pixel = pixel, .has_ipp = has_ipp };
    try std.testing.expectEqual(want, isNonImage(&img));
}

test "isNonImage: raw data, reports and documents are not images; segmentations are" {
    const px = "\x00\x00";
    try expectNonImage(true, "4", "", false); // no pixel data
    try expectNonImage(true, "66", px, false); // raw data
    try expectNonImage(true, "88.11", px, false); // structured report
    try expectNonImage(true, "104.1", px, false); // encapsulated PDF
    try expectNonImage(true, "7", px, false); // secondary capture without position
    try expectNonImage(false, "7", px, true);
    try expectNonImage(false, "66.4", px, false); // segmentation
    try expectNonImage(false, "4", px, false); // MR image
}

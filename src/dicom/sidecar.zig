// BIDS sidecar metadata of a series' first image plus derived fields; no patient or institution
// fields (as dcm2niix `-ba y`)
const std = @import("std");
const core = @import("../core.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const parse = @import("parse.zig");
const ge_timing = @import("ge_timing.zig");
const charset = @import("charset.zig");
const Image = parse.Image;

pub const Meta = struct {
    arena: std.heap.ArenaAllocator,
    modality: []const u8 = "",
    manufacturer: []const u8 = "",
    model: []const u8 = "",
    software: []const u8 = "",
    series_desc: []const u8 = "",
    protocol: []const u8 = "",
    seq_name: []const u8 = "",
    scanning_seq: []const u8 = "",
    seq_variant: []const u8 = "",
    scan_options: []const u8 = "",
    coil: []const u8 = "",
    image_type: []const []const u8 = &.{},
    mb_factor: u32 = 0,
    series_number: i32 = 0,
    acq_number: i32 = 0,
    acq_time: f64 = -1, // seconds since midnight, -1 unknown
    study_dt: f64 = 0, // as a number, like dcm2niix %t; 0 if missing
    comments: []const u8 = "", // ImageComments
    input_name: []const u8 = "", // first input file without extension (`%b`)
    instance_number: i32 = 0, // instance number of the first image
    field_strength: f64 = 0,
    frequency: f64 = 0,
    thickness: f64 = 0,
    slice_spacing: f64 = 0,
    tr: f64 = 0, // seconds
    te: f64 = 0, // seconds
    ti: f64 = 0, // seconds
    flip_angle: f64 = 0,
    echo_number: i32 = 0,
    percent_phase_fov: f64 = 0,
    percent_sampling: f64 = 0,
    pe_steps: i32 = 0,
    bw_pe: f64 = 0, // BandwidthPerPixelPhaseEncode, Hz
    pixel_bw: f64 = 0, // Hz
    dwell: f64 = 0, // seconds
    echo_spacing: f64 = 0, // EffectiveEchoSpacing, seconds
    readout: f64 = 0, // TotalReadoutTime, seconds
    pe_dir: []const u8 = "", // stored voxel axes, "" unknown
    pe_axis: []const u8 = "", // axis only (no polarity: Philips, Canon, ...)
    slice_timing: []const f64 = &.{}, // seconds, one per stored slice (index z)
    photometric: []const u8 = "", // MONOCHROME1 stays as stored, not inverted
    lossy: []const u8 = "", // "01" also if any image is lossy (series.zig)
    lossy_ratio: []const f64 = &.{}, // LossyImageCompressionRatio
    lossy_method: []const []const u8 = &.{}, // LossyImageCompressionMethod
    padding: ?i64 = null, // stored units (series.zig)
    padding_limit: ?i64 = null,
    window_center: []const f64 = &.{}, // output voxel units (series.zig)
    window_width: []const f64 = &.{},
    voi_lut: bool = false, // a VOI LUT Sequence (display only) exists in some image (series.zig)

    pub fn deinit(m: *Meta) void {
        m.arena.deinit();
    }
};

pub const Shape = struct {
    nx: u32, // voxels along columns (after mosaic untiling)
    ny: u32,
    nz: u32,
    nt: u32 = 1, // volumes
    acquired_downwards: bool = false, // acquisition slice order runs against the stored z axis
    slice_times: ?[]const f64 = null, // s, per stored slice
};

fn vendorName(s: []const u8) []const u8 { // as dcm2niix writes it
    const names = [_]struct { key: []const u8, name: []const u8 }{
        .{ .key = "siemens", .name = "Siemens" },    .{ .key = "philips", .name = "Philips" },
        .{ .key = "ge medical", .name = "GE" },      .{ .key = "ge healthcare", .name = "GE" },
        .{ .key = "toshiba", .name = "Toshiba" },    .{ .key = "canon", .name = "Canon" },
        .{ .key = "hitachi", .name = "Hitachi" },    .{ .key = "uih", .name = "UIH" },
        .{ .key = "united imaging", .name = "UIH" },
    };
    for (names) |n| if (std.ascii.findIgnoreCase(s, n.key) != null) return n.name;
    if (std.ascii.eqlIgnoreCase(s, "ge")) return "GE";
    return s;
}

fn dupeOrEmpty(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return if (s.len == 0) "" else try a.dupe(u8, s);
}

fn text(a: Allocator, img: *const Image, s: []const u8) Allocator.Error![]const u8 {
    return if (s.len == 0) "" else try charset.decode(a, img.charset, s);
}

fn splitType(a: Allocator, s: []const u8) Allocator.Error![]const []const u8 {
    if (s.len == 0) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, "\\_"); // dcm2niix also splits "M_FFE" into "M", "FFE"
    while (it.next()) |t| try out.append(a, try a.dupe(u8, t));
    return out.items;
}

pub fn numbers(a: Allocator, s: []const u8) Allocator.Error![]f64 { // unparsable values are dropped
    var out: std.ArrayList(f64) = .empty;
    var it = std.mem.tokenizeScalar(u8, s, '\\');
    while (it.next()) |t| {
        const x = std.fmt.parseFloat(f64, std.mem.trim(u8, t, " ")) catch continue;
        if (std.math.isFinite(x)) try out.append(a, x);
    }
    return out.items;
}

fn splitValues(a: Allocator, s: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, s, '\\');
    while (it.next()) |t| {
        const v = std.mem.trim(u8, t, " ");
        if (v.len > 0) try out.append(a, try charset.decode(a, "", v));
    }
    return out.items;
}

pub fn fromImage(gpa: Allocator, img: *const Image, lay: Shape) Allocator.Error!Meta {
    var m: Meta = .{ .arena = .init(gpa) };
    errdefer m.arena.deinit();
    const a = m.arena.allocator();
    m.modality = try text(a, img, img.modality);
    m.manufacturer = try text(a, img, vendorName(img.manufacturer));
    m.model = try text(a, img, img.model);
    m.software = try text(a, img, img.software);
    m.series_desc = try text(a, img, img.series_desc);
    m.protocol = try text(a, img, img.protocol);
    m.seq_name = try text(a, img, img.seq_name);
    m.scanning_seq = try text(a, img, img.scanning_seq);
    m.seq_variant = try text(a, img, img.seq_variant);
    m.scan_options = try text(a, img, img.scan_options);
    m.coil = try text(a, img, if (img.coil.len > 0) img.coil else img.asc_coil);
    m.mb_factor = img.mb_factor;
    m.image_type = try splitType(a, try text(a, img, img.image_type));
    const types = m.image_type;
    if (img.phase and !(types.len > 0 and std.mem.eql(u8, types[types.len - 1], "PHASE"))) {
        m.image_type = try std.mem.concat(a, []const u8, &.{ types, &.{"PHASE"} });
    }
    m.series_number = img.series_number;
    m.acq_number = img.acq_number;
    m.acq_time = if (img.acq_time >= 0)
        img.acq_time
    else if (img.frames.len > 0 and img.frames[0].acq_datetime > 0)
        @mod(img.frames[0].acq_datetime, 86400)
    else
        -1;
    m.study_dt = @as(f64, @floatFromInt(img.study_date)) * 1e6 + img.study_time;
    m.comments = try text(a, img, img.comments);
    m.photometric = try text(a, img, img.photometric);
    m.lossy = try text(a, img, img.lossy);
    m.lossy_ratio = try numbers(a, img.lossy_ratio);
    m.lossy_method = try splitValues(a, img.lossy_method);
    {
        var n = img.file_name;
        if (std.mem.endsWith(u8, n, ".gz") or std.mem.endsWith(u8, n, ".zst")) {
            n = n[0..std.mem.lastIndexOfScalar(u8, n, '.').?];
        }
        if (std.mem.lastIndexOfScalar(u8, n, '.')) |i| if (i > 0) {
            n = n[0..i];
        };
        m.input_name = try dupeOrEmpty(a, n);
    }
    m.instance_number = img.instance_number;
    m.field_strength = img.field_strength;
    m.frequency = img.frequency;
    m.thickness = img.thickness;
    m.slice_spacing = img.slice_spacing;
    m.tr = img.tr / 1000;
    m.te = img.te / 1000;
    m.ti = img.inversion_time / 1000;
    m.flip_angle = img.flip_angle;
    m.echo_number = img.echo;
    m.percent_phase_fov = img.percent_phase_fov;
    m.percent_sampling = img.percent_sampling;
    m.pe_steps = img.pe_steps;
    m.bw_pe = img.csa_bw_pe;
    m.pixel_bw = img.bandwidth;
    m.dwell = img.siemens_dwell_ns * 1e-9;

    // sign only if the header stores polarity (Siemens CSA). As dcm2niix v1.0.20240202: 3D only
    // with echo train > 1 (3D EPI); newer releases also drop spin echo (issue 849), not followed
    // here. UIH 3D T1 (gre_fsp) fakes a long echo train, dcm2niix zeroes it
    const is_uih = std.mem.eql(u8, m.manufacturer, "UIH");
    const gre_fsp = std.mem.indexOf(u8, img.seq_name, "gre_fsp") != null;
    const etl: i32 = if (is_uih and gre_fsp) 0 else img.etl;
    if (img.pe_axis_known and !(img.is_3d and etl <= 1)) {
        const along_i = img.pe_along_rows;
        if (img.csa_pe_positive >= 0) {
            const positive = img.csa_pe_positive == 1;
            m.pe_dir = if (along_i)
                (if (positive) "i" else "i-")
            else
                (if (positive) "j" else "j-");
        } else m.pe_axis = if (along_i) "i" else "j";
    }
    if (m.bw_pe > 0 and img.pe_axis_known) { // 1 / (bandwidth per pixel PE * PE matrix)
        const recon: f64 = @floatFromInt(if (img.pe_along_rows) lay.nx else lay.ny);
        m.echo_spacing = 1.0 / (m.bw_pe * recon);
        m.readout = m.echo_spacing * (recon - 1);
    }
    // as dcm2niix: ASSET and rounded line count
    if (m.echo_spacing == 0 and img.ge_echo_spacing_us > 0 and img.ge_asset > 0 and
        img.pe_axis_known)
    {
        const am = img.acq_matrix;
        const lines: f64 = @floatFromInt(if (am[2] > 0) am[2] else am[3]);
        if (lines > 1) {
            const round: f64 = if (std.mem.indexOf(u8, img.scan_options, "PFF") != null) 4 else 2;
            const n: f64 = @floatFromInt(if (img.pe_along_rows) lay.nx else lay.ny);
            const eff_lines = @ceil(lines / round * img.ge_asset) * round - 1;
            m.echo_spacing = eff_lines * img.ge_echo_spacing_us * 1e-6 / (lines - 1);
            m.readout = m.echo_spacing * (n - 1);
        }
    }
    // UIH: no bandwidth, (0018,9073) is the readout
    if (m.readout == 0 and is_uih and img.acq_duration > 0) m.readout = img.acq_duration / 1000;
    if (img.ge_protocol.len > 0) {
        const g = try ge_timing.compute(a, img, lay.nz, lay.nt, lay.acquired_downwards);
        m.tr = g.tr_ms / 1000;
        if (g.slices) |t| m.slice_timing = t;
    } else {
        if (img.ge_group_delay_ms > 0) m.tr = (img.tr + img.ge_group_delay_ms) / 1000;
        if (lay.slice_times) |t| {
            const mb = m.mb_factor; // times run on past the last multiband band
            const period = if (mb > 1 and t.len % mb == 0) t.len / mb else t.len;
            var lo = std.math.inf(f64);
            var hi = -std.math.inf(f64);
            var finite = true;
            for (t[0..period]) |x| {
                if (!std.math.isFinite(x)) {
                    finite = false;
                    break;
                }
                lo = @min(lo, x);
                hi = @max(hi, x);
            }
            if (finite and t.len > 1 and hi > lo) {
                const out = try a.alloc(f64, t.len);
                // corrupt (negative / wrapped) times are dropped, not guessed
                var plausible = lo >= 0;
                for (out, 0..) |*o, z| {
                    o.* = @round((t[z % period] - lo) * 1e7) / 1e7; // 7 digits
                    if (!std.math.isFinite(o.*) or (m.tr > 0 and o.* >= m.tr)) plausible = false;
                }
                if (plausible) m.slice_timing = out;
            }
        }
    }
    return m;
}

fn putKey(w: *Io.Writer, first: *bool, name: []const u8) Io.Writer.Error!void {
    try w.writeAll(if (first.*) "\n" else ",\n");
    first.* = false;
    try w.print("\t\"{s}\": ", .{name});
}
fn putStr(w: *Io.Writer, first: *bool, name: []const u8, v: []const u8) Io.Writer.Error!void {
    if (v.len == 0) return;
    try putKey(w, first, name);
    try w.print("{f}", .{std.json.fmt(v, .{})});
}
fn putNum(w: *Io.Writer, first: *bool, name: []const u8, v: f64) Io.Writer.Error!void {
    if (!(v > 0) or !std.math.isFinite(v)) return;
    try putKey(w, first, name);
    try w.print("{d}", .{v});
}
fn putInt(w: *Io.Writer, first: *bool, name: []const u8, v: i64) Io.Writer.Error!void {
    try putKey(w, first, name);
    try w.print("{d}", .{v});
}

fn putOneOrMany(w: *Io.Writer, first: *bool, name: []const u8, comptime T: type, v: []const T) Io.Writer.Error!void {
    if (v.len == 0) return;
    try putKey(w, first, name);
    if (v.len == 1) try w.print("{f}", .{std.json.fmt(v[0], .{})}) else try w.print("{f}", .{std.json.fmt(v, .{})});
}

pub fn writeJson(m: *const Meta, w: *Io.Writer) Io.Writer.Error!void { // BIDS times are seconds
    var first = true;
    try w.writeAll("{");
    try putStr(w, &first, "Modality", m.modality);
    try putNum(w, &first, "MagneticFieldStrength", m.field_strength);
    try putNum(w, &first, "ImagingFrequency", m.frequency);
    try putStr(w, &first, "Manufacturer", m.manufacturer);
    try putStr(w, &first, "ManufacturersModelName", m.model);
    try putStr(w, &first, "SoftwareVersions", m.software);
    try putStr(w, &first, "SeriesDescription", m.series_desc);
    try putStr(w, &first, "ProtocolName", m.protocol);
    try putStr(w, &first, "ScanningSequence", m.scanning_seq);
    try putStr(w, &first, "SequenceVariant", m.seq_variant);
    try putStr(w, &first, "ScanOptions", m.scan_options);
    try putStr(w, &first, "SequenceName", m.seq_name);
    if (m.image_type.len > 0) {
        try putKey(w, &first, "ImageType");
        try w.print("{f}", .{std.json.fmt(m.image_type, .{})});
    }
    try putInt(w, &first, "SeriesNumber", m.series_number);
    if (m.acq_time >= 0 and std.math.isFinite(m.acq_time)) {
        const us: u64 = core.satInt(u64, @round(m.acq_time * 1e6));
        const total_sec = us / 1_000_000;
        const frac_us = us % 1_000_000;
        const h = total_sec / 3600;
        const mi = (total_sec % 3600) / 60;
        const s = total_sec % 60;
        try putKey(w, &first, "AcquisitionTime");
        try w.print("\"{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}\"", .{ h, mi, s, frac_us });
    }
    try putNum(w, &first, "SliceThickness", m.thickness);
    try putNum(w, &first, "SpacingBetweenSlices", m.slice_spacing);
    try putNum(w, &first, "EchoTime", m.te);
    try putNum(w, &first, "RepetitionTime", m.tr);
    try putNum(w, &first, "InversionTime", m.ti);
    try putNum(w, &first, "FlipAngle", m.flip_angle);
    if (m.echo_number > 0) try putInt(w, &first, "EchoNumber", m.echo_number);
    try putStr(w, &first, "ReceiveCoilName", m.coil);
    if (m.mb_factor > 1) try putInt(w, &first, "MultibandAccelerationFactor", m.mb_factor);
    try putNum(w, &first, "PercentPhaseFOV", m.percent_phase_fov);
    try putNum(w, &first, "PercentSampling", m.percent_sampling);
    if (m.pe_steps > 0) try putInt(w, &first, "PhaseEncodingSteps", m.pe_steps);
    try putNum(w, &first, "BandwidthPerPixelPhaseEncode", m.bw_pe);
    try putNum(w, &first, "EffectiveEchoSpacing", m.echo_spacing);
    try putNum(w, &first, "TotalReadoutTime", m.readout);
    try putNum(w, &first, "PixelBandwidth", m.pixel_bw);
    try putNum(w, &first, "DwellTime", m.dwell);
    try putStr(w, &first, "PhaseEncodingDirection", m.pe_dir);
    try putStr(w, &first, "PhaseEncodingAxis", m.pe_axis);
    if (m.slice_timing.len > 0) {
        try putKey(w, &first, "SliceTiming");
        try w.print("{f}", .{std.json.fmt(m.slice_timing, .{})});
    }
    try putStr(w, &first, "PhotometricInterpretation", m.photometric);
    try putStr(w, &first, "LossyImageCompression", m.lossy);
    try putOneOrMany(w, &first, "LossyImageCompressionRatio", f64, m.lossy_ratio);
    try putOneOrMany(w, &first, "LossyImageCompressionMethod", []const u8, m.lossy_method);
    try putOneOrMany(w, &first, "WindowCenter", f64, m.window_center);
    try putOneOrMany(w, &first, "WindowWidth", f64, m.window_width);
    if (m.voi_lut) {
        try putKey(w, &first, "VOILUTSequencePresent");
        try w.writeAll("true");
    }
    if (m.padding) |v| try putInt(w, &first, "PixelPaddingValue", v);
    if (m.padding_limit) |v| try putInt(w, &first, "PixelPaddingRangeLimit", v);
    try putStr(w, &first, "ConversionSoftware", "niio");
    try w.writeAll("\n}\n");
}

test "json sidecar is valid json" {
    const gpa = std.testing.allocator;
    var img: Image = .{
        .manufacturer = "Siemens",
        .series_desc = "a \"b\"",
        .tr = 2000,
        .te = 30,
        .image_type = "ORIGINAL\\PRIMARY",
        .pe_axis_known = true,
        .csa_bw_pe = 50,
    };
    const lay: Shape = .{ .nx = 64, .ny = 64, .nz = 2, .slice_times = &.{ 0, 0.1 } };
    var m = try fromImage(gpa, &img, lay);
    defer m.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeJson(&m, &out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 2), obj.get("RepetitionTime").?.integer);
    try std.testing.expectEqual(@as(usize, 2), obj.get("SliceTiming").?.array.items.len);
}

test "3D acquisitions carry no phase-encoding direction unless the echo train is longer than 1" {
    const gpa = std.testing.allocator;
    const geo: Shape = .{ .nx = 64, .ny = 64, .nz = 2 };
    var mp: Image = .{
        .manufacturer = "Siemens",
        .pe_axis_known = true,
        .pe_along_rows = true,
        .csa_pe_positive = 1,
        .is_3d = true,
        .etl = 1,
    };
    var m1 = try fromImage(gpa, &mp, geo);
    defer m1.deinit();
    try std.testing.expectEqualStrings("", m1.pe_dir);
    try std.testing.expectEqualStrings("", m1.pe_axis);
    var epi = mp;
    epi.etl = 160;
    var m2 = try fromImage(gpa, &epi, geo);
    defer m2.deinit();
    try std.testing.expectEqualStrings("i", m2.pe_dir);
    var flat = mp;
    flat.is_3d = false;
    var m3 = try fromImage(gpa, &flat, geo);
    defer m3.deinit();
    try std.testing.expectEqualStrings("i", m3.pe_dir);
}

test "UIH gre_fsp ETL does not count as 3D EPI" {
    const gpa = std.testing.allocator;
    var img: Image = .{
        .manufacturer = "UIH",
        .seq_name = "t1_gre_fsp_3d_sag",
        .pe_axis_known = true,
        .pe_along_rows = true,
        .is_3d = true,
        .etl = 160,
    };
    var m = try fromImage(gpa, &img, .{ .nx = 64, .ny = 64, .nz = 2 });
    defer m.deinit();
    try std.testing.expectEqualStrings("", m.pe_axis);
}

test "sidecar strings with non-ASCII bytes stay valid UTF-8 JSON" {
    const gpa = std.testing.allocator;
    // Latin-1 in the default repertoire
    var img: Image = .{ .series_desc = "M\xfcller", .protocol = "bad\xff\xfe x" };
    var m = try fromImage(gpa, &img, .{ .nx = 1, .ny = 1, .nz = 1 });
    defer m.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeJson(&m, &out.writer);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Müller", parsed.value.object.get("SeriesDescription").?.string);
    img.charset = "ISO_IR 192";
    var m2 = try fromImage(gpa, &img, .{ .nx = 1, .ny = 1, .nz = 1 });
    defer m2.deinit();
    try std.testing.expectEqualStrings("bad\u{FFFD} x", m2.protocol);
    try std.testing.expectEqualStrings("M\u{FFFD}ller", m2.series_desc);
}

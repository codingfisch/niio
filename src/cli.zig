const std = @import("std"); // results to stdout; progress, warnings, errors to stderr
const Io = std.Io;
const niio = @import("niio");

const usage =
    \\usage: niio <command> ...
    \\  info    <file>                       print dtype, shape, spacing and affine
    \\  convert <in> <out> [level]           write .nii / .nii.gz / .nii.zst (chosen by <out>'s extension);
    \\                                       --nifti2 writes NIfTI-2 instead of NIfTI-1
    \\  raw     <file> <out>                 write the voxels (little-endian, x fastest)
    \\  dicom   [options] <dir> <outdir> [ext]   convert every series below <dir>; ext: nii.zst (default), nii.gz, nii.
    \\                                       Each series also gets a BIDS .json sidecar; diffusion series .bval/.bvec
    \\      -f <template>   file names, e.g. "sub-01_%s_%d" (codes: %s series %d description %p protocol %e echo
    \\                      %u acquisition %m vendor code %v vendor %z sequence %a coil %t date+time
    \\                      %c comments %r instance %f folder %b input file); default "<series>_<description>_<n>"
    \\      -b n            no .json sidecar            -i   skip derived, localizer and single-slice series
    \\      -n <series>     convert only this series number (repeatable)     -1 ... -9   compression level
    \\      -c <text>       comment stored in the NIfTI aux_file field (23 characters)
    \\      -s y            <dir> is a single DICOM file; only that file is converted
    \\      -d <depth>      sub-folder levels to search (0..9, default 5)
    \\      -t y            tilted stacks (CT gantry tilt): also write <name>_Tilt, resampled to a shear-free grid
    \\      --nifti2        write NIfTI-2 instead of NIfTI-1 (also for `convert`)
    \\
    \\debugging (used by the test scripts):
    \\  dicom-info <files...>                one JSON line of parsed header fields per DICOM file
    \\  jpeg <ls|baseline> <in> <rows> <cols> <out> <bytes-per-sample>    decode one JPEG-LS / baseline JPEG stream
    \\  j2k  <in> <out>                      decode a JPEG 2000 codestream to planar samples (u8, or u16 little-endian)
    \\
;

const Env = struct {
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,

    fn openVolume(c: Env, path: []const u8) !niio.LoadedFile {
        return niio.LoadedFile.open(c.io, c.gpa, path, .{});
    }

    fn writeFile(c: Env, path: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = data });
    }

    fn writeVolume(
        c: Env,
        path: []const u8,
        vol: niio.Volume,
        format: niio.encode.Format,
        opt: niio.encode.Options,
    ) !void {
        const bytes = try niio.encode.encodeWith(c.gpa, vol, format, opt);
        defer c.gpa.free(bytes);
        try c.writeFile(path, bytes);
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const env: Env = .{ .gpa = init.gpa, .io = init.io, .out = &stdout.interface };
    defer env.out.flush() catch {};

    if (args.len < 3) return fail("{s}", .{usage});
    const cmd = args[1];
    const rest = args[2..];
    if (eql(cmd, "info")) return printInfo(env, rest[0]);
    if (eql(cmd, "convert")) return convert(env, rest);
    if (eql(cmd, "raw") and rest.len >= 2) {
        var o = try env.openVolume(rest[0]);
        defer o.close(env.io, env.gpa);
        return env.writeFile(rest[1], o.loaded.volume.data);
    }
    if (eql(cmd, "dicom")) return dicom(env, rest);
    if (eql(cmd, "dicom-info")) return dicomInfo(env, rest);
    if (eql(cmd, "jpeg") and rest.len >= 6) return decodeJpeg(env, rest);
    if (eql(cmd, "j2k") and rest.len >= 2) {
        if (!niio.full_codecs) {
            return fail("JPEG 2000 is not in this build (-Dcodecs=all)\n", .{});
        }
        return decodeJ2k(env, rest[0], rest[1]);
    }
    return fail("{s}", .{usage});
}

// ── argument parsing (no printing or files, for unit tests) ──

const nifti = niio.nifti;

pub const Error = error{
    Usage, // print the usage text
    MissingValue, // `Diag.arg` = option
    BadBool, // `-b` / `-s` / `-t` not y or n
    BadDepth, // `-d` not 0..9
    BadSeriesNumber, // `-n` not an integer
    TooManySeries, // more than `max_only`
    UnknownOption, // `Diag.arg` = option
    UnexpectedArgument, // fourth positional argument of `dicom`
};

fn parseBool(v: []const u8) Error!bool {
    if (eql(v, "y")) return true;
    if (eql(v, "n")) return false;
    return error.BadBool;
}

pub const Diag = struct { arg: []const u8 = "" }; // offending argument of the last error

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const max_only = 16;

pub const DicomOptions = struct {
    template: ?[]const u8 = null,
    sidecar: bool = true,
    ignore_derived: bool = false,
    only: [max_only]i32 = undefined,
    n_only: usize = 0,
    level: ?u8 = null,
    comment: []const u8 = "",
    single_file: bool = false,
    untilt: bool = false,
    depth: usize = 5, // dcm2niix default
    version: nifti.Version = .v1,
    dir: []const u8 = "",
    outdir: []const u8 = "",
    ext: []const u8 = "nii.zst",
};

pub fn parseDicom(args: []const []const u8, diag: *Diag) Error!DicomOptions {
    var o: DicomOptions = .{};
    var pos: usize = 0;
    var i: usize = 0;
    var end_opts = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        diag.arg = a;
        if (!end_opts and eql(a, "--")) {
            end_opts = true;
            continue;
        }
        if (!end_opts and a.len == 2 and a[0] == '-' and
            std.mem.indexOfScalar(u8, "fbcstdn", a[1]) != null)
        {
            i += 1; // options that take a value
            if (i == args.len) return error.MissingValue;
            const v = args[i];
            if (a[1] == 'f' and v.len == 0) return error.MissingValue;
            switch (a[1]) {
                'f' => o.template = v,
                'b' => o.sidecar = try parseBool(v),
                'c' => o.comment = v,
                's' => o.single_file = try parseBool(v),
                't' => o.untilt = try parseBool(v),
                'd' => {
                    o.depth = std.fmt.parseInt(usize, v, 10) catch return error.BadDepth;
                    if (o.depth > 9) return error.BadDepth;
                },
                'n' => {
                    if (o.n_only == o.only.len) return error.TooManySeries;
                    o.only[o.n_only] = std.fmt.parseInt(i32, v, 10) catch return error.BadSeriesNumber;
                    o.n_only += 1;
                },
                else => unreachable,
            }
        } else if (!end_opts and eql(a, "--nifti2")) {
            o.version = .v2;
        } else if (!end_opts and eql(a, "-i")) {
            // `-i` or dcm2niix-style `-i y`
            if (i + 1 < args.len and (eql(args[i + 1], "y") or eql(args[i + 1], "n"))) {
                i += 1;
                o.ignore_derived = eql(args[i], "y");
            } else {
                o.ignore_derived = true;
            }
        } else if (!end_opts and a.len == 2 and a[0] == '-' and std.ascii.isDigit(a[1]) and
            a[1] != '0')
        {
            o.level = a[1] - '0';
        } else if (!end_opts and a.len > 1 and a[0] == '-') {
            return error.UnknownOption;
        } else {
            switch (pos) {
                0 => o.dir = a,
                1 => o.outdir = a,
                2 => o.ext = a,
                else => return error.UnexpectedArgument,
            }
            pos += 1;
        }
    }
    if (pos < 2) return error.Usage;
    return o;
}

pub const ConvertOptions = struct {
    in: []const u8,
    out: []const u8,
    level: ?u8 = null,
    version: nifti.Version = .v1,
};

// `--nifti2` anywhere, `--` before paths starting with `-`
pub fn parseConvert(args: []const []const u8) Error!ConvertOptions {
    var pos: [3][]const u8 = undefined;
    var n: usize = 0;
    var version: nifti.Version = .v1;
    var end_opts = false;
    for (args) |a| {
        if (!end_opts and eql(a, "--")) {
            end_opts = true;
        } else if (!end_opts and eql(a, "--nifti2")) {
            version = .v2;
        } else if (!end_opts and a.len > 1 and a[0] == '-') {
            return error.UnknownOption;
        } else if (n < pos.len) {
            pos[n] = a;
            n += 1;
        } else return error.Usage;
    }
    if (n < 2) return error.Usage;
    var level: ?u8 = null;
    if (n > 2) level = std.fmt.parseInt(u8, pos[2], 10) catch return error.Usage;
    return .{ .in = pos[0], .out = pos[1], .level = level, .version = version };
}

fn fail(comptime fmt: []const u8, args: anytype) error{Usage} {
    std.debug.print(fmt, args);
    return error.Usage;
}

fn printInfo(env: Env, path: []const u8) !void {
    var o = try env.openVolume(path);
    defer o.close(env.io, env.gpa);
    const v = o.loaded.volume;
    try env.out.print("dtype    {s}\nshape   ", .{@tagName(v.dtype)});
    for (v.shape[0..v.ndim]) |d| try env.out.print(" {d}", .{d});
    try env.out.writeAll("\nspacing ");
    for (v.spacing[0..v.ndim]) |d| try env.out.print(" {d}", .{d});
    try env.out.writeAll("\naffine\n");
    for (v.affine) |r| try env.out.print("  {d} {d} {d} {d}\n", .{ r[0], r[1], r[2], r[3] });
}

fn convert(env: Env, args: []const []const u8) !void {
    const a = parseConvert(args) catch return fail("{s}", .{usage});
    const format = niio.encode.Format.fromPath(a.out) orelse {
        return fail("unknown output extension: {s}\n", .{a.out});
    };
    var o = try env.openVolume(a.in);
    defer o.close(env.io, env.gpa);
    try env.writeVolume(a.out, o.loaded.volume, format, .{ .level = a.level, .version = a.version });
}

// ── DICOM ──

fn parseDicomArgs(args: []const []const u8) error{Usage}!DicomOptions {
    var diag: Diag = .{};
    return parseDicom(args, &diag) catch |e| switch (e) {
        error.Usage => fail("{s}", .{usage}),
        error.MissingValue => fail("option {s} needs a value\n", .{diag.arg}),
        error.BadBool => fail("option {s} needs y or n\n", .{diag.arg}),
        error.BadDepth => fail("-d needs a depth 0..9\n", .{}),
        error.BadSeriesNumber => fail("-n needs a series number\n", .{}),
        error.TooManySeries => fail("at most {d} -n options\n", .{max_only}),
        error.UnknownOption => fail("unknown option {s}\n{s}", .{ diag.arg, usage }),
        error.UnexpectedArgument => fail("unexpected argument {s}\n", .{diag.arg}),
    };
}

fn dicom(env: Env, args: []const []const u8) !void {
    const opt = try parseDicomArgs(args);
    const gpa = env.gpa;
    const format: niio.encode.Format = if (eql(opt.ext, "nii"))
        .nii
    else if (eql(opt.ext, "nii.gz"))
        .gz
    else if (eql(opt.ext, "nii.zst"))
        .zst
    else
        return fail("unknown output extension: .{s}\n", .{opt.ext});
    var arena: std.heap.ArenaAllocator = .init(gpa); // output paths
    defer arena.deinit();
    const a = arena.allocator();
    const MappedDir = niio.MappedDir;
    var md = if (opt.single_file)
        try MappedDir.openSingle(env.io, gpa, opt.dir)
    else
        try MappedDir.open(env.io, gpa, opt.dir, opt.depth);
    defer md.close(env.io, gpa);
    var ignored: usize = 0;
    const res = try niio.dicom.convert(gpa, md.list.items(.bytes), .{
        .names = md.list.items(.name),
        .n_not_dicom = &ignored,
        .only_series = if (opt.n_only == 1) opt.only[0] else null,
    });
    defer res.deinit(gpa);
    try Io.Dir.cwd().createDirPath(env.io, opt.outdir);
    const dir = if (opt.single_file) (std.fs.path.dirname(opt.dir) orelse ".") else opt.dir;
    const folder = std.fs.path.basename(std.mem.trimEnd(u8, dir, "/"));
    const eopt: niio.encode.Options = .{
        .level = opt.level,
        .comment = opt.comment,
        .version = opt.version,
    };
    const wanted = opt.only[0..opt.n_only];
    var used: std.StringHashMapUnmanaged(void) = .empty; // template names already taken
    defer used.deinit(gpa);
    var written: usize = 0;
    for (res.series, 0..) |*s, i| {
        if (wanted.len > 0 and std.mem.indexOfScalar(i32, wanted, s.series_number) == null) {
            continue;
        }
        if (opt.ignore_derived) { // as dcm2niix `-i y`
            const derived = for (s.meta.image_type) |t| {
                if (eql(t, "DERIVED") or eql(t, "LOCALIZER")) break true;
            } else false;
            if (derived or (s.volume.ndim == 3 and s.volume.shape[2] == 1)) continue;
        }
        const base = try outputBase(a, gpa, &used, opt, s, i, folder);
        const path = try std.fmt.allocPrint(a, "{s}.{s}", .{ base, opt.ext });
        try env.writeVolume(path, s.volume, format, eopt);
        if (opt.sidecar) try writeSidecar(env, base, s);
        if (s.overlay.len > 0) { // as dcm2niix's <name>_ROI1
            var ov = s.volume;
            ov.dtype = .u8;
            ov.data = s.overlay;
            ov.scl_slope = 1;
            ov.scl_inter = 0;
            const opath = try std.fmt.allocPrint(a, "{s}_ROI1.{s}", .{ base, opt.ext });
            try env.writeVolume(opath, ov, format, eopt);
            try env.out.print("{s}  shape={any}  (overlay)\n", .{ opath, ov.shape[0..ov.ndim] });
        }
        // gantry tilt: also a shear-free copy
        if (opt.untilt and !s.uneven_spacing) if (try niio.dicom.untilt.untilt(gpa, s.volume, 0.1)) |tv| {
            defer gpa.free(tv.data);
            const tpath = try std.fmt.allocPrint(a, "{s}_Tilt.{s}", .{ base, opt.ext });
            try env.writeVolume(tpath, tv, format, eopt);
            const fmt = "{s}  shape={any}  (gantry tilt corrected)\n";
            try env.out.print(fmt, .{ tpath, tv.shape[0..tv.ndim] });
        };
        if (eql(s.meta.photometric, "MONOCHROME1")) {
            const fmt = "warning: series {d} \"{s}\" is MONOCHROME1 (minimum = white): " ++
                "voxel values are kept as stored; invert the display\n";
            std.debug.print(fmt, .{ s.series_number, s.description });
        }
        const n_volumes = if (s.volume.ndim == 4) s.volume.shape[3] else 1;
        if (s.isDiffusion() and s.b_values.len == n_volumes) try writeDiffusion(env, base, s);
        const note = if (s.uneven_spacing) "  (uneven slice spacing)" else "";
        const shape = s.volume.shape[0..s.volume.ndim];
        try env.out.print("{s}  shape={any}{s}\n", .{ path, shape, note });
        written += 1;
    }
    for (res.skipped) |k| {
        const fmt = "skipped series {d} \"{s}\": {s}\n";
        std.debug.print(fmt, .{ k.series_number, k.description, @errorName(k.reason) });
    }
    const summary = "{d} series written, {d} skipped, {d} non-DICOM/unsupported files ignored\n";
    std.debug.print(summary, .{ written, res.skipped.len, ignored });
}

fn outputBase( // clashes get a, b, c ... (as dcm2niix)
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    used: *std.StringHashMapUnmanaged(void),
    opt: DicomOptions,
    s: *const niio.dicom.series.Series,
    i: usize,
    folder: []const u8,
) ![]const u8 {
    const t = opt.template orelse {
        const fmt = "{s}/{d}_{s}_{d}";
        return std.fmt.allocPrint(
            a,
            fmt,
            .{ opt.outdir, s.series_number, try safeName(a, s.description), i },
        );
    };
    const stem = niio.dicom.naming.expand(a, t, &s.meta, folder) catch |e| {
        return fail("bad file name template \"{s}\": {s}\n", .{ t, @errorName(e) });
    };
    var name = try std.fmt.allocPrint(a, "{s}/{s}", .{ opt.outdir, stem });
    var k: usize = 0;
    while (used.contains(name)) : (k += 1) {
        if (k < 26) {
            name = try std.fmt.allocPrint(a, "{s}/{s}{c}", .{ opt.outdir, stem, @as(u8, 'a') + @as(u8, @intCast(k)) });
        } else {
            name = try std.fmt.allocPrint(a, "{s}/{s}_{d}", .{ opt.outdir, stem, k - 24 });
        }
    }
    try used.put(gpa, name, {});
    return name;
}

fn safeName(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try niio.dicom.naming.appendSafe(&out, gpa, s, "");
    out.shrinkRetainingCapacity(@min(out.items.len, 100));
    return out.toOwnedSlice(gpa);
}

fn writeSidecar(env: Env, base: []const u8, s: *const niio.dicom.series.Series) !void {
    var txt: Io.Writer.Allocating = .init(env.gpa);
    defer txt.deinit();
    try niio.dicom.sidecar.writeJson(&s.meta, &txt.writer);
    const path = try std.fmt.allocPrint(env.gpa, "{s}.json", .{base});
    defer env.gpa.free(path);
    try env.writeFile(path, txt.written());
}

fn writeDiffusion(env: Env, base: []const u8, s: *const niio.dicom.series.Series) !void {
    const gpa = env.gpa;
    const vecs = try s.bvecsFsl(gpa);
    defer gpa.free(vecs);
    var txt: Io.Writer.Allocating = .init(gpa);
    defer txt.deinit();

    for (s.b_values, 0..) |b, k| {
        try txt.writer.print("{s}{d}", .{ if (k > 0) " " else "", @max(b, 0) });
    }
    try txt.writer.writeAll("\n");
    const bval_path = try std.fmt.allocPrint(gpa, "{s}.bval", .{base});
    defer gpa.free(bval_path);
    try env.writeFile(bval_path, txt.written());

    txt.clearRetainingCapacity();
    for (0..3) |axis| {
        for (vecs, 0..) |v, k| {
            try txt.writer.print("{s}{d:.6}", .{ if (k > 0) " " else "", v[axis] });
        }
        try txt.writer.writeAll("\n");
    }
    const bvec_path = try std.fmt.allocPrint(gpa, "{s}.bvec", .{base});
    defer gpa.free(bvec_path);
    try env.writeFile(bvec_path, txt.written());
}

// ── debugging helpers ──

fn finiteOrZero(v: f64) f64 {
    return if (std.math.isFinite(v)) v else 0;
}

fn finiteArray(comptime N: usize, arr: [N]f64) [N]f64 {
    var out: [N]f64 = undefined;
    for (arr, 0..) |v, i| out[i] = finiteOrZero(v);
    return out;
}

fn dicomInfo(env: Env, paths: []const []const u8) !void {
    for (paths) |path| {
        var m = niio.Mapped.open(env.io, path) catch continue;
        defer m.close(env.io);
        var img = niio.dicom.parse.parse(env.gpa, m.bytes) catch |e| {
            try env.out.print("{{\"path\":{f},\"error\":{f}}}\n", .{
                std.json.fmt(path, .{}),
                std.json.fmt(@errorName(e), .{}),
            });
            continue;
        };
        defer img.deinit(env.gpa);
        try env.out.print(
            "{{\"path\":{f},\"rows\":{d},\"cols\":{d},\"frames\":{d},\"ts\":{f}," ++
                "\"series\":{f},\"snum\":{d},\"inst\":{d},\"ipp\":{f},\"iop\":{f}," ++
                "\"ps\":{f}," ++
                "\"thick\":{d},\"gap\":{d},\"slope\":{d},\"icpt\":{d},\"bits\":{d},\"repr\":{d}," ++
                "\"mosaic\":{d},\"b\":{d},\"te\":{d},\"tr\":{d}}}\n",
            .{
                std.json.fmt(path, .{}),
                img.rows,
                img.cols,
                img.n_frames,
                std.json.fmt(@tagName(img.transfer_syntax), .{}),
                std.json.fmt(img.series_uid, .{}),
                img.series_number,
                img.instance_number,
                std.json.fmt(finiteArray(3, img.ipp), .{}),
                std.json.fmt(finiteArray(6, img.iop), .{}),
                std.json.fmt(finiteArray(2, img.pixel_spacing), .{}),
                finiteOrZero(img.thickness),
                finiteOrZero(img.slice_spacing),
                finiteOrZero(img.slope),
                finiteOrZero(img.intercept),
                img.bits_alloc,
                img.pixel_repr,
                img.mosaic_n,
                finiteOrZero(img.b_value),
                finiteOrZero(img.te),
                finiteOrZero(img.tr),
            },
        );
    }
}

fn decodeJpeg(env: Env, a: []const []const u8) !void {
    const is_ls = eql(a[0], "ls");
    const is_baseline = eql(a[0], "baseline");
    if (!is_ls and !is_baseline) {
        return fail("unknown jpeg mode: {s} (use ls or baseline)\n", .{a[0]});
    }
    var m = try niio.Mapped.open(env.io, a[1]);
    defer m.close(env.io);
    const rows = try std.fmt.parseInt(u32, a[2], 10);
    const cols = try std.fmt.parseInt(u32, a[3], 10);
    const bps = try std.fmt.parseInt(usize, a[5], 10);
    const nbytes = niio.core.mulAll(usize, .{ rows, cols, bps }) orelse return error.Overflow;
    const out = try env.gpa.alloc(u8, nbytes);
    defer env.gpa.free(out);
    if (is_ls) {
        if (!niio.full_codecs) return fail("JPEG-LS is not in this build (-Dcodecs=all)\n", .{});
        try niio.dicom.jpeg_ls.decode(env.gpa, m.bytes, rows, cols, bps, 1, out);
    } else try niio.dicom.jpeg.baseline.decode(env.gpa, m.bytes, rows, cols, bps, 1, out);
    try env.writeFile(a[4], out);
}

fn decodeJ2k(env: Env, path: []const u8, out_path: []const u8) !void {
    var m = try niio.Mapped.open(env.io, path);
    defer m.close(env.io);
    const im = try niio.dicom.jpeg2000.decodeAlloc(env.gpa, m.bytes, .{});
    defer im.deinit(env.gpa);
    try env.writeFile(out_path, im.data);
    const fmt = "{d}x{d} x{d} depth={d} signed={}\n";
    try env.out.print(fmt, .{ im.width, im.height, im.ncomp, im.depth, im.signed });
}

// ── tests ──

fn parse(args: []const []const u8) Error!DicomOptions {
    var d: Diag = .{};
    return parseDicom(args, &d);
}

test "dicom: defaults and positionals" {
    const o = try parse(&.{ "in", "out" });
    try std.testing.expectEqualStrings("in", o.dir);
    try std.testing.expectEqualStrings("out", o.outdir);
    try std.testing.expectEqualStrings("nii.zst", o.ext);
    try std.testing.expect(o.sidecar and !o.ignore_derived and !o.single_file and !o.untilt);
    try std.testing.expect(o.template == null and o.level == null and o.n_only == 0);
    try std.testing.expectEqual(@as(usize, 5), o.depth);
    try std.testing.expectEqual(nifti.Version.v1, o.version);
    try std.testing.expectEqualStrings("nii.gz", (try parse(&.{ "in", "out", "nii.gz" })).ext);
}

test "dicom: options in any position" {
    const o = try parse(&.{
        "-f", "sub-%s_%d", "in",  "-b", "n", "-i", "-c", "hello", "out", "-s", "y", "-d", "0", "-t",
        "y",  "--nifti2",  "nii",
    });
    try std.testing.expectEqualStrings("sub-%s_%d", o.template.?);
    try std.testing.expect(!o.sidecar and o.ignore_derived and o.single_file and o.untilt);
    try std.testing.expectEqualStrings("hello", o.comment);
    try std.testing.expectEqual(@as(usize, 0), o.depth);
    try std.testing.expectEqual(nifti.Version.v2, o.version);
    try std.testing.expectEqualStrings("in", o.dir);
    try std.testing.expectEqualStrings("out", o.outdir);
    try std.testing.expectEqualStrings("nii", o.ext);
}

test "dicom: boolean value options and -i" {
    const o = try parse(&.{ "-b", "y", "-s", "n", "-t", "n", "-i", "n", "in", "out" });
    try std.testing.expect(o.sidecar and !o.single_file and !o.untilt and !o.ignore_derived);
    const p = try parse(&.{ "-i", "y", "in", "out" });
    try std.testing.expect(p.ignore_derived);
    for ([_][]const u8{ "-b", "-s", "-t" }) |flag| {
        try std.testing.expectError(error.BadBool, parse(&.{ flag, "x", "in", "out" }));
    }
}

test "dicom: -- ends option parsing" {
    const o = try parse(&.{ "-b", "n", "--", "-in", "-out" });
    try std.testing.expect(!o.sidecar);
    try std.testing.expectEqualStrings("-in", o.dir);
    try std.testing.expectEqualStrings("-out", o.outdir);
}

test "dicom: -n is repeatable and limited" {
    const o = try parse(&.{ "-n", "3", "-n", "-7", "in", "out" });
    try std.testing.expectEqualSlices(i32, &.{ 3, -7 }, o.only[0..o.n_only]);
    var args: [2 * 17 + 2][]const u8 = undefined;
    for (0..17) |k| {
        args[2 * k] = "-n";
        args[2 * k + 1] = "1";
    }
    args[34] = "in";
    args[35] = "out";
    try std.testing.expectError(error.TooManySeries, parse(&args));
    try std.testing.expectEqual(@as(usize, 16), (try parse(args[2..])).n_only);
    try std.testing.expectError(error.BadSeriesNumber, parse(&.{ "-n", "x", "in", "out" }));
}

test "dicom: compression level flags -1 ... -9" {
    for (1..10) |k| {
        const flag = [2]u8{ '-', @intCast('0' + k) };
        const o = try parse(&.{ &flag, "in", "out" });
        try std.testing.expectEqual(@as(?u8, @intCast(k)), o.level);
    }
    const last = try parse(&.{ "-1", "-9", "in", "out" });
    try std.testing.expectEqual(@as(?u8, 9), last.level); // last wins
    try std.testing.expectError(error.UnknownOption, parse(&.{ "-0", "in", "out" }));
    try std.testing.expectError(error.UnknownOption, parse(&.{ "-10", "in", "out" }));
}

test "dicom: errors" {
    var d: Diag = .{};
    try std.testing.expectError(error.UnknownOption, parseDicom(&.{ "-z", "in", "out" }, &d));
    try std.testing.expectEqualStrings("-z", d.arg);
    try std.testing.expectError(error.MissingValue, parseDicom(&.{ "in", "out", "-f" }, &d));
    try std.testing.expectEqualStrings("-f", d.arg);
    for ([_][]const u8{ "-b", "-n", "-c", "-s", "-d", "-t" }) |opt| {
        try std.testing.expectError(error.MissingValue, parse(&.{ "in", "out", opt }));
    }
    try std.testing.expectError(error.BadDepth, parse(&.{ "-d", "deep", "in", "out" }));
    try std.testing.expectError(error.BadDepth, parse(&.{ "-d", "-1", "in", "out" }));
    try std.testing.expectError(error.BadDepth, parse(&.{ "-d", "10", "in", "out" }));
    const extra = parseDicom(&.{ "in", "out", "nii", "extra" }, &d);
    try std.testing.expectError(error.UnexpectedArgument, extra);
    try std.testing.expectEqualStrings("extra", d.arg);
    try std.testing.expectError(error.Usage, parse(&.{}));
    try std.testing.expectError(error.Usage, parse(&.{"in"}));
    try std.testing.expectError(error.Usage, parse(&.{ "-i", "in" }));
}

test "dicom: a lone dash is a positional argument" {
    try std.testing.expectEqualStrings("-", (try parse(&.{ "-", "out" })).dir);
}

test "convert" {
    const o = try parseConvert(&.{ "a.nii", "b.nii.gz" });
    try std.testing.expectEqualStrings("a.nii", o.in);
    try std.testing.expectEqualStrings("b.nii.gz", o.out);
    try std.testing.expect(o.level == null and o.version == .v1);
    const p = try parseConvert(&.{ "--nifti2", "a", "b", "7" });
    try std.testing.expectEqual(@as(?u8, 7), p.level);
    try std.testing.expectEqual(nifti.Version.v2, p.version);
    const q = try parseConvert(&.{ "a", "b", "--nifti2" });
    try std.testing.expectEqual(nifti.Version.v2, q.version);
    try std.testing.expectError(error.Usage, parseConvert(&.{"a"}));
    try std.testing.expectError(error.Usage, parseConvert(&.{ "a", "b", "x" }));
    try std.testing.expectError(error.UnknownOption, parseConvert(&.{ "--bogus", "a", "b" }));
    try std.testing.expectError(error.UnknownOption, parseConvert(&.{ "a", "b", "-300" }));
    try std.testing.expectError(error.Usage, parseConvert(&.{ "a", "b", "256" }));
    try std.testing.expectError(error.Usage, parseConvert(&.{ "a", "b", "3", "4" }));
    const dash = try parseConvert(&.{ "--", "-a.nii", "-b.nii" });
    try std.testing.expectEqualStrings("-a.nii", dash.in);
    try std.testing.expectEqualStrings("-b.nii", dash.out);
}

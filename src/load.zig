const std = @import("std");
const Io = std.Io;
const core = @import("core.zig");
const nifti = @import("nifti.zig");
const decompress = @import("decompress.zig");

// `owned` backs `volume.data`; null if it aliases the input
pub const Loaded = struct {
    volume: core.Volume,
    owned: ?[]u8,

    pub fn deinit(l: Loaded, gpa: std.mem.Allocator) void {
        if (l.owned) |b| gpa.free(b);
    }
};

pub const Options = struct {
    // returns ndim 3; compressed input is decoded only as far as the first volume reaches
    first_volume: bool = false,
    // .hdr of a NIfTI pair / Analyze 7.5 image (`bytes` is the .img); its extensions are not read
    hdr: ?[]const u8 = null,
};

// `bytes` is never modified: raw little-endian input is returned as a view (may be a read-only mmap)
pub fn load(gpa: std.mem.Allocator, bytes: []const u8) !Loaded {
    return loadWith(gpa, bytes, .{});
}

pub fn loadWith(gpa: std.mem.Allocator, bytes: []const u8, opt: Options) !Loaded {
    const hkind = if (opt.hdr) |h| decompress.detect(h) else .raw;
    const hdr = if (hkind == .raw) opt.hdr else try decompress.all(gpa, hkind, opt.hdr.?);
    defer if (hkind != .raw) gpa.free(hdr.?);
    const kind = decompress.detect(bytes);
    var owned: ?[]u8 = null;
    errdefer if (owned) |b| gpa.free(b);
    if (kind != .raw) {
        if (opt.first_volume) {
            // 540 bytes cover NIfTI-1 and -2
            const head = hdr orelse try decompress.prefix(gpa, kind, bytes, 540);
            defer if (hdr == null) gpa.free(head);
            const hopt: nifti.ParseOptions = .{
                .first_volume = true,
                .header_only = true,
                .img = if (hdr != null) &[_]u8{} else null,
            };
            const end = std.math.cast(usize, (try nifti.parseWith(head, hopt)).end) orelse
                return error.Truncated;
            owned = try decompress.prefix(gpa, kind, bytes, end);
        } else owned = try decompress.all(gpa, kind, bytes);
    }
    var p = try parse(hdr, owned orelse bytes, opt);
    if (p.needs_swap) {
        if (owned == null) { // the input may be read-only and file-backed
            const dlen = p.volume.data.len;
            const elen = p.volume.header.extensions.len;
            const buf = try gpa.alloc(u8, dlen + elen);
            @memcpy(buf[0..dlen], p.volume.data);
            @memcpy(buf[dlen..], p.volume.header.extensions);
            owned = buf;
            p.volume.data = buf[0..dlen];
            p.volume.header.extensions = buf[dlen..];
        }
        const o = owned.?;
        nifti.swapData(p.volume.dtype, mutable(o, p.volume.data));
        nifti.swapExtensions(mutable(o, p.volume.header.extensions));
    }
    return .{ .volume = p.volume, .owned = owned };
}

fn parse(hdr: ?[]const u8, data: []const u8, opt: Options) !nifti.Parsed { // `hdr` null: a .nii
    const popt: nifti.ParseOptions = .{ .first_volume = opt.first_volume, .img = if (hdr != null) data else null };
    return nifti.parseWith(hdr orelse data, popt);
}

fn mutable(buf: []u8, view: []const u8) []u8 { // `view` is a slice of `buf`
    if (view.len == 0) return buf[0..0];
    return buf[@intFromPtr(view.ptr) - @intFromPtr(buf.ptr) ..][0..view.len];
}

// ── files (native only) ──

pub const Mapped = struct { // pages fault in on first touch
    bytes: []const u8,
    mm: Io.File.MemoryMap,

    pub fn open(io: Io, path: []const u8) !Mapped {
        return openAt(io, Io.Dir.cwd(), path);
    }

    pub fn openAt(io: Io, dir: Io.Dir, path: []const u8) !Mapped {
        const file = try dir.openFile(io, path, .{});
        // the mapping (or in-memory copy) outlives the descriptor; closing allows thousands of DICOMs
        defer file.close(io);
        const st = try file.stat(io);
        // macOS opens folders as files; mmap then fails with INVAL, which Zig panics on in debug
        if (st.kind != .file) return error.NotAFile;
        const size = st.size;
        if (size == 0) return error.EmptyFile;
        var mm = try Io.File.MemoryMap.create(io, file, .{
            .len = size,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        return .{ .bytes = mm.memory[0..size], .mm = mm };
    }

    pub fn close(m: *Mapped, io: Io) void {
        m.mm.destroy(io);
    }
};

// for a NIfTI pair / Analyze image (x.hdr or x.img, also .gz / .zst): data = .img, `hdr` = .hdr
pub const VolumeFiles = struct {
    data: Mapped,
    hdr: ?Mapped = null,

    pub fn open(io: Io, gpa: std.mem.Allocator, path: []const u8) !VolumeFiles {
        const base = for ([_][]const u8{ ".gz", ".zst", "" }) |z| {
            if (std.mem.endsWith(u8, path, z)) break path[0 .. path.len - z.len];
        } else unreachable;
        const is_hdr = std.mem.endsWith(u8, base, ".hdr");
        if (!is_hdr and !std.mem.endsWith(u8, base, ".img")) return .{ .data = try Mapped.open(io, path) };
        const other = try gpa.dupe(u8, path);
        defer gpa.free(other);
        @memcpy(other[base.len - 3 .. base.len], if (is_hdr) "img" else "hdr");
        var a = try Mapped.open(io, path);
        errdefer a.close(io);
        const b = try Mapped.open(io, other);
        return if (is_hdr) .{ .data = b, .hdr = a } else .{ .data = a, .hdr = b };
    }

    pub fn close(f: *VolumeFiles, io: Io) void {
        f.data.close(io);
        if (f.hdr) |*m| m.close(io);
    }
};

// the mapping is released right away if the data does not alias it (gz / zst / big-endian)
pub const LoadedFile = struct {
    files: ?VolumeFiles,
    loaded: Loaded,

    pub fn open(io: Io, gpa: std.mem.Allocator, path: []const u8, opt: Options) !LoadedFile {
        var files = try VolumeFiles.open(io, gpa, path);
        errdefer files.close(io);
        var o = opt;
        o.hdr = if (files.hdr) |m| m.bytes else null;
        const loaded = try loadWith(gpa, files.data.bytes, o);
        if (loaded.owned == null) return .{ .files = files, .loaded = loaded };
        files.close(io);
        return .{ .files = null, .loaded = loaded };
    }

    pub fn close(f: *LoadedFile, io: Io, gpa: std.mem.Allocator) void {
        f.loaded.deinit(gpa);
        if (f.files) |*m| m.close(io);
    }
};

pub const MappedDir = struct {
    // `path` is owned, relative to the folder and ends in `name`
    list: std.MultiArrayList(struct { map: Mapped, bytes: []const u8, name: []const u8, path: [:0]const u8 }) = .empty,

    // max_depth 0 = only the folder itself
    pub fn open(io: Io, gpa: std.mem.Allocator, dir_path: []const u8, max_depth: usize) !MappedDir {
        var md: MappedDir = .{};
        errdefer md.close(io, gpa);
        var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            // git-annex / datalad; folder links fail to map
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (std.mem.count(u8, entry.path, std.fs.path.sep_str) > max_depth) continue;
            // unreadable / empty
            var m = Mapped.openAt(io, entry.dir, entry.basename) catch continue;
            md.add(gpa, m, entry.path) catch |e| {
                m.close(io);
                return e;
            };
        }
        return md;
    }

    // dcm2niix `-s y`
    pub fn openSingle(io: Io, gpa: std.mem.Allocator, path: []const u8) !MappedDir {
        var md: MappedDir = .{};
        errdefer md.close(io, gpa);
        var m = try Mapped.open(io, path);
        md.add(gpa, m, path) catch |e| {
            m.close(io);
            return e;
        };
        return md;
    }

    // takes ownership of `m` only if nothing fails
    fn add(md: *MappedDir, gpa: std.mem.Allocator, m: Mapped, path: []const u8) !void {
        const owned = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(owned);
        const name = std.fs.path.basename(owned);
        try md.list.append(gpa, .{ .map = m, .bytes = m.bytes, .name = name, .path = owned });
    }

    pub fn close(md: *MappedDir, io: Io, gpa: std.mem.Allocator) void {
        for (md.list.items(.map)) |*m| m.close(io);
        for (md.list.items(.path)) |p| gpa.free(p);
        md.list.deinit(gpa);
    }
};

// ── tests ──

fn testVolume(gpa: std.mem.Allocator) ![]u8 {
    const v: core.Volume = .{
        .affine = .{ .{ 2, 0, 0, 0 }, .{ 0, 2, 0, 0 }, .{ 0, 0, 3, 0 }, .{ 0, 0, 0, 1 } },
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ 4, 3, 2, 1, 1, 1, 1 },
        .spacing = .{ 2, 2, 3, 1, 1, 1, 1 },
        .data = &.{},
    };
    var hdr: [352]u8 = undefined;
    nifti.writeHeaderV1(v, &hdr);
    const buf = try gpa.alloc(u8, 352 + 4 * 3 * 2 * 2);
    @memcpy(buf[0..352], &hdr);
    for (std.mem.bytesAsSlice(i16, buf[352..]), 0..) |*x, i| x.* = @intCast(i);
    return buf;
}

test "raw nifti roundtrip" {
    const gpa = std.testing.allocator;
    const buf = try testVolume(gpa);
    defer gpa.free(buf);
    const l = try load(gpa, buf);
    defer l.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 24), l.volume.voxels());
    try std.testing.expectEqual(@as(f64, 3), l.volume.spacing[2]);
    try std.testing.expectEqual(@as(f64, 3), l.volume.affine[2][2]);
    try std.testing.expectEqual(@as(i16, 23), std.mem.bytesAsSlice(i16, l.volume.data)[23]);
}

test "gzip stored block" {
    const gpa = std.testing.allocator;
    const raw = try testVolume(gpa);
    defer gpa.free(raw);
    var gz: std.ArrayList(u8) = .empty; // std does not check the crc of this stored block
    defer gz.deinit(gpa);
    try gz.appendSlice(gpa, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 1 });
    var l2: [4]u8 = undefined;
    std.mem.writeInt(u16, l2[0..2], @intCast(raw.len), .little);
    std.mem.writeInt(u16, l2[2..4], ~@as(u16, @intCast(raw.len)), .little);
    try gz.appendSlice(gpa, &l2);
    try gz.appendSlice(gpa, raw);
    var tail: [8]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], std.hash.Crc32.hash(raw), .little);
    std.mem.writeInt(u32, tail[4..8], @intCast(raw.len), .little);
    try gz.appendSlice(gpa, &tail);
    const l = try load(gpa, gz.items);
    defer l.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 24), l.volume.voxels());
}

test "first_volume: 4D plain / gzip / zstd, single stream and chunked, stops decoding early" {
    const gpa = std.testing.allocator;
    const encode = @import("encode.zig");
    const nx = 40;
    const ny = 30;
    const nz = 20;
    const nt = 5;
    const vol_vox = nx * ny * nz;
    const data = try gpa.alloc(i16, vol_vox * nt);
    defer gpa.free(data);
    for (data, 0..) |*x, i| {
        x.* = @intCast(@as(i64, @intCast((i * 2654435761) >> 9 & 0x7fff)) - 16000);
    }
    const v: core.Volume = .{
        .dtype = .i16,
        .ndim = 4,
        .shape = .{ nx, ny, nz, nt, 1, 1, 1 },
        .data = std.mem.sliceAsBytes(data),
    };
    const first = std.mem.sliceAsBytes(data[0..vol_vox]);
    for ([_]encode.Format{ .nii, .gz, .zst }) |f| for ([_]?usize{ 0, 16 * 1024 }) |chunk| {
        const enc = try encode.encodeWith(gpa, v, f, .{ .chunk_bytes = chunk });
        defer gpa.free(enc);
        const l = try loadWith(gpa, enc, .{ .first_volume = true });
        defer l.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 3), l.volume.ndim);
        try std.testing.expectEqual([7]u64{ nx, ny, nz, 1, 1, 1, 1 }, l.volume.shape);
        try std.testing.expectEqualSlices(u8, first, l.volume.data);
        if (f != .nii) try std.testing.expect(l.owned.?.len < 2 * l.volume.data.len + 1024);
        const all = try load(gpa, enc);
        defer all.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 4), all.volume.ndim);
        try std.testing.expectEqualSlices(u8, first, all.volume.data[0..first.len]);
    };
    const v3: core.Volume = .{
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ nx, ny, nz, 1, 1, 1, 1 },
        .data = first,
    };
    const enc3 = try encode.encodeWith(gpa, v3, .gz, .{});
    defer gpa.free(enc3);
    const l3 = try loadWith(gpa, enc3, .{ .first_volume = true });
    defer l3.deinit(gpa);
    try std.testing.expectEqualSlices(u8, first, l3.volume.data);
    if (loadWith(gpa, enc3[0 .. enc3.len / 2], .{ .first_volume = true })) |bad| {
        bad.deinit(gpa);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "NIfTI pair / Analyze 7.5: .hdr + .img, plain / big-endian / compressed" {
    const gpa = std.testing.allocator;
    const buf = try testVolume(gpa);
    defer gpa.free(buf);
    var hdr = buf[0..348].*;
    const img = buf[352..];
    @memset(hdr[108..112], 0); // vox_offset 0
    for ([_]*const [4]u8{ "ni1\x00", "\x00\x00\x00\x00" }) |magic| {
        hdr[344..348].* = magic.*;
        const l = try loadWith(gpa, img, .{ .hdr = &hdr });
        defer l.deinit(gpa);
        try std.testing.expect(l.owned == null); // zero-copy view of the .img
        try std.testing.expectEqual(@as(i16, 23), std.mem.bytesAsSlice(i16, l.volume.data)[23]);
        try std.testing.expectEqual(@as(f64, 3), l.volume.affine[2][2]);
        // Analyze, as nibabel: x flipped, origin at the centre or SPM's originator
        if (magic[0] == 0) {
            const a = l.volume.affine;
            try std.testing.expectEqual([3]f64{ 3, -2, -1.5 }, [3]f64{ a[0][3], a[1][3], a[2][3] });
            var spm = hdr;
            for ([_]i16{ 2, 1, 1 }, 0..) |o, i| std.mem.writeInt(i16, spm[253 + 2 * i ..][0..2], o, .little);
            const ls = try loadWith(gpa, img, .{ .hdr = &spm });
            try std.testing.expectEqual([4]f64{ -2, 0, 0, 2 }, ls.volume.affine[0]);
        }
        try std.testing.expectError(error.NotNifti, load(gpa, &hdr));
        try std.testing.expectError(error.NotNifti, loadWith(gpa, img, .{ .hdr = buf }));
        const deflate = @import("vendor.zig").libdeflate;
        const hdr_gz = try deflate.compress(gpa, &hdr, 6, .gzip);
        defer gpa.free(hdr_gz);
        const img_gz = try deflate.compress(gpa, img, 6, .gzip);
        defer gpa.free(img_gz);
        for ([_]bool{ false, true }) |first| {
            const lz = try loadWith(gpa, img_gz, .{ .hdr = hdr_gz, .first_volume = first });
            defer lz.deinit(gpa);
            try std.testing.expectEqualSlices(u8, img, lz.volume.data);
        }
    }
    var be = hdr;
    for ([_]usize{ 0, 108 }) |o| std.mem.reverse(u8, be[o..][0..4]);
    for (0..8) |i| std.mem.reverse(u8, be[40 + 2 * i ..][0..2]);
    for (0..8) |i| std.mem.reverse(u8, be[76 + 4 * i ..][0..4]);
    std.mem.reverse(u8, be[70..72]);
    std.mem.reverse(u8, be[112..116]);
    const img_be = try gpa.dupe(u8, img);
    defer gpa.free(img_be);
    nifti.swapData(.i16, img_be);
    const l = try loadWith(gpa, img_be, .{ .hdr = &be });
    defer l.deinit(gpa);
    try std.testing.expectEqual(@as(i16, 23), std.mem.bytesAsSlice(i16, l.volume.data)[23]);
}

test "Mapped: a folder is an error, not a panic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try std.testing.expectError(error.NotAFile, Mapped.openAt(std.testing.io, tmp.dir, "sub"));
}

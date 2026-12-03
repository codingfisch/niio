// Fuzzes everything that parses untrusted bytes. One mutator, driven by a seeded PRNG
// (`zig build test`, reproducible) or `std.testing.Smith` (`--fuzz`, coverage-guided).
// Findings: panic / out-of-bounds / overflow / leak / allocation beyond `mem_cap`.
const std = @import("std");
const niio = @import("root.zig");
const streams = @import("dicom/codec_tests.zig").streams;
const dicom = niio.dicom;
const Allocator = std.mem.Allocator;

const mem_cap = 1 << 30; // headers claiming 4G x 4G must fail
const CapAllocator = struct {
    parent: Allocator,
    live: usize = 0,

    fn allocator(c: *CapAllocator) Allocator {
        return .{
            .ptr = c,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }
    fn alloc(p: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *CapAllocator = @ptrCast(@alignCast(p));
        if (len > mem_cap - c.live) return null;
        const r = c.parent.rawAlloc(len, a, ra) orelse return null;
        c.live += len;
        return r;
    }
    fn resize(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *CapAllocator = @ptrCast(@alignCast(p));
        if (n > m.len and n - m.len > mem_cap - c.live) return false;
        if (!c.parent.rawResize(m, a, n, ra)) return false;
        c.live = c.live - m.len + n;
        return true;
    }
    fn remap(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *CapAllocator = @ptrCast(@alignCast(p));
        if (n > m.len and n - m.len > mem_cap - c.live) return null;
        const r = c.parent.rawRemap(m, a, n, ra) orelse return null;
        c.live = c.live - m.len + n;
        return r;
    }
    fn free(p: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const c: *CapAllocator = @ptrCast(@alignCast(p));
        c.parent.rawFree(m, a, ra);
        c.live -= m.len;
    }
};

// ── targets: any error is fine, panics, leaks and hangs are findings ──

const TargetId = enum {
    nifti,
    dicom,
    series,
    lossless,
    baseline,
    jls,
    j2k,
    rle,
    gzip,
};

fn touch(data: []const u8) void { // catches views pointing outside the input
    var x: u8 = 0;
    for (data) |b| x ^= b;
    std.mem.doNotOptimizeAway(x);
}

// header values are untrusted: NaN / huge affines
fn useVolume(gpa: Allocator, v: niio.Volume) void {
    touch(v.data);
    if (v.ndim >= 3) {
        const ras = niio.reorient.orientPlan(v.affine, v.shape[0..3].*, .ras);
        var plan: niio.reorient.Plan = .{ .perm = ras.perm, .flip = ras.flip };
        if (v.dtype != .rgb24) {
            plan.to_f32 = true;
            plan.scale = .{ .slope = @floatCast(v.scl_slope), .intercept = @floatCast(v.scl_inter) };
        }
        const n = v.voxels() * (if (plan.to_f32) 4 else v.dtype.size());
        if (gpa.alloc(u8, n)) |out| {
            defer gpa.free(out);
            niio.reorient.transform(v, plan, out) catch {};
        } else |_| {}
    }
    if (niio.encode.encodeWith(gpa, v, .nii, .{})) |b| gpa.free(b) else |_| {}
}

fn niftiTarget(gpa: Allocator, in: []const u8) void {
    const l = niio.load(gpa, in) catch return;
    defer l.deinit(gpa);
    useVolume(gpa, l.volume);
    const nifti = niio.nifti; // write + read back: data and extensions stay
    const b = nifti.serializeWith(gpa, l.volume, .{ .version = .v2 }) catch return;
    defer gpa.free(b);
    const p = nifti.parseWith(b, .{}) catch @panic("a written NIfTI does not parse");
    const same = std.mem.eql(u8, p.volume.data, l.volume.data) and
        std.mem.eql(u8, p.volume.header.extensions, l.volume.header.extensions);
    if (!same) @panic("a NIfTI write / read round trip changed the volume");
}

fn useResult(gpa: Allocator, res: dicom.Result) void {
    for (res.series) |s| {
        useVolume(gpa, s.volume);
        touch(s.overlay);
        var json: std.Io.Writer.Allocating = .init(gpa);
        defer json.deinit();
        dicom.sidecar.writeJson(&s.meta, &json.writer) catch {};
        const template = "%s_%e_%u_%d_%p_%m_%v_%c_%r_%z_%a_%f_%b_%t_%%";
        if (dicom.naming.expand(gpa, template, &s.meta, "folder")) |name| gpa.free(name) else |_| {}
        if (!s.uneven_spacing) {
            if (dicom.untilt.untilt(gpa, s.volume, 0.1)) |tv| {
                if (tv) |t| gpa.free(t.data);
            } else |_| {}
        }
        if (s.isDiffusion()) if (s.bvecsFsl(gpa)) |b| gpa.free(b) else |_| {};
    }
}

fn dicomTarget(gpa: Allocator, in: []const u8) void {
    var skipped_files: usize = 0;
    const res = dicom.convert(gpa, &.{in}, .{ .n_not_dicom = &skipped_files }) catch return;
    defer res.deinit(gpa);
    useResult(gpa, res);
}

// grouping and ordering see inconsistent headers
fn dicomSeriesTarget(gpa: Allocator, in: []const u8) void {
    const q = in.len / 4;
    const files = [_][]const u8{ in[0..q], in[q .. in.len / 2], in[in.len / 2 ..] };
    const res = dicom.convert(gpa, &files, .{}) catch return;
    defer res.deinit(gpa);
    useResult(gpa, res);
}

const TargetFn = *const fn (Allocator, []const u8) void;

// a mutated component count reaches colour paths
fn imageTarget(comptime decodeFn: anytype, comptime bps: usize) TargetFn {
    return struct {
        fn run(gpa: Allocator, in: []const u8) void {
            var out: [streams.w * streams.h * 2 * 3]u8 = undefined;
            const n = streams.w * streams.h * bps;
            decodeFn(gpa, in, streams.h, streams.w, bps, 1, out[0..n]) catch {
                decodeFn(gpa, in, streams.h, streams.w, bps, 3, out[0 .. 3 * n]) catch {};
            };
        }
    }.run;
}

fn rleTarget(_: Allocator, in: []const u8) void { // the segment count picks the layout
    if (in.len < 4) return;
    const bps: usize, const samples: usize = switch (std.mem.readInt(u32, in[0..4], .little)) {
        2 => .{ 2, 1 },
        3 => .{ 1, 3 },
        6 => .{ 2, 3 },
        else => .{ 1, 1 },
    };
    var out: [streams.w * streams.h * 2 * 3]u8 = undefined;
    const px = streams.w * streams.h;
    dicom.pixels.rleDecode(in, px, bps, samples, out[0 .. px * bps * samples]) catch {};
}

fn rleStream(a: Allocator, bps: usize, samples: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const n_seg = bps * samples;
    try out.appendNTimes(a, 0, 64);
    std.mem.writeInt(u32, out.items[0..4], @intCast(n_seg), .little);
    const px = streams.w * streams.h;
    for (0..n_seg) |seg| {
        std.mem.writeInt(u32, out.items[4 + 4 * seg ..][0..4], @intCast(out.items.len), .little);
        var plane: [px]u8 = undefined;
        for (&plane, 0..) |*v, i| v.* = if (i % 32 < 12) @intCast(seg) else @truncate(i * 13 + seg);
        var i: usize = 0;
        while (i < px) {
            const n = @min(16, px - i);
            const piece = plane[i..][0..n];
            if (std.mem.allEqual(u8, piece, piece[0])) {
                try out.appendSlice(a, &.{ @bitCast(@as(i8, @intCast(1 - @as(isize, @intCast(n))))), piece[0] });
            } else {
                try out.append(a, @intCast(n - 1));
                try out.appendSlice(a, piece);
            }
            i += n;
        }
    }
    return out.items;
}

// else a mutated SIZ builds huge images (slow, not a bug)
fn j2kTarget(gpa: Allocator, in: []const u8) void {
    var out: [64 * 64]u8 = undefined;
    dicom.jpeg2000.decode(gpa, in, 64, 64, 1, 1, &out) catch {};
}

fn targetFn(id: TargetId) TargetFn {
    return switch (id) {
        .nifti => niftiTarget,
        .dicom => dicomTarget,
        .series => dicomSeriesTarget,
        .lossless => imageTarget(dicom.jpeg.lossless.decode, 2),
        .baseline => imageTarget(dicom.jpeg.baseline.decode, 1),
        .jls => if (niio.full_codecs) imageTarget(dicom.jpeg_ls.decode, 2) else noop,
        .j2k => if (niio.full_codecs) j2kTarget else noop,
        .rle => rleTarget,
        .gzip => gzipTarget,
    };
}

// parallel_gunzip must return exactly what libdeflate does or nothing; the Zig inflate and `gunzipAlloc`
// must decode all libdeflate accepts
fn gzipTarget(gpa: Allocator, in: []const u8) void {
    const saved = niio.threads.override.swap(1, .monotonic);
    defer niio.threads.override.store(saved, .monotonic);
    const ref = niio.decompress.all(gpa, .gzip, in) catch null; // threads = 1: libdeflate
    defer if (ref) |r| gpa.free(r);
    if (ref) |r| if (niio.inflate.gzipHeaderLen(in)) |h| {
        if (gpa.alloc(u8, r.len)) |buf| {
            defer gpa.free(buf);
            var d: niio.inflate.Decoder = .{};
            const res = d.inflate(in[h..], 0, buf, 0) catch |e|
                std.debug.panic("inflate: {s} on a stream libdeflate decodes", .{@errorName(e)});
            const same = std.mem.eql(u8, r[0..res.out_end], buf[0..res.out_end]);
            if (!same) @panic("inflate output differs from libdeflate");
        } else |_| {}
    } else |_| {};
    if (ref) |r| {
        const all = std.math.maxInt(usize);
        if (niio.inflate.gunzipAlloc(gpa, in, all, 0)) |p| {
            defer gpa.free(p);
            if (!std.mem.eql(u8, r, p)) @panic("gunzipAlloc output differs from libdeflate");
        } else |e| switch (e) {
            error.OutOfMemory => {},
            else => std.debug.panic("gunzipAlloc: {s} on a stream libdeflate decodes", .{@errorName(e)}),
        }
    }
    niio.threads.override.store(3, .monotonic);
    var locked: niio.threads.LockedAllocator = .{ .parent = gpa };
    const par = niio.parallel_gunzip.gunzip(locked.allocator(), in, .{ .span = 2048, .min_input = 0 });
    const got = (par catch return) orelse return;
    defer locked.allocator().free(got);
    const r = ref orelse @panic("parallel_gunzip decoded a stream libdeflate rejects");
    if (!std.mem.eql(u8, r, got)) @panic("parallel_gunzip output differs from libdeflate");
}

fn noop(_: Allocator, _: []const u8) void {}

const Seed = struct { bytes: []const u8, targets: []const TargetId };

// ── mutator: `rand` is a `Prng` or a `std.testing.Smith` ──

const Prng = struct {
    s: std.Random.DefaultPrng,
    fn below(p: *Prng, n: usize) usize {
        return p.s.random().uintLessThan(usize, n);
    }
    fn byte(p: *Prng) u8 {
        return p.s.random().int(u8);
    }
};

const SmithRand = struct {
    smith: *std.testing.Smith,
    fn below(r: SmithRand, n: usize) usize {
        return r.smith.index(n);
    }
    fn byte(r: SmithRand) u8 {
        return r.smith.value(u8);
    }
};

const interesting_ints = [_]u32{
    0,    1,    2,     3,      4,      7,      8,       15,         16,         0x7F,
    0x80, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFF, 0x10000, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF,
};

fn randomPos(rand: anytype, len: usize) usize { // biased to the start: headers decide
    if (len == 0) return 0;
    return if (rand.below(2) == 0) rand.below(@min(len, 512)) else rand.below(len);
}

fn mutate(
    gpa: Allocator,
    buf: *std.ArrayList(u8),
    seed: []const u8,
    rand: anytype,
) Allocator.Error![]u8 {
    buf.clearRetainingCapacity();
    try buf.appendSlice(gpa, seed);
    for (0..1 + rand.below(4)) |_| {
        const b = buf.items;
        switch (rand.below(9)) {
            0 => if (b.len > 0) { // flip a bit
                b[randomPos(rand, b.len)] ^= @as(u8, 1) << @intCast(rand.below(8));
            },
            1 => if (b.len > 0) { // random byte
                b[randomPos(rand, b.len)] = rand.byte();
            },
            2, 3 => if (b.len >= 2) { // boundary value as u16 / u32, either endianness
                const v = interesting_ints[rand.below(interesting_ints.len)];
                const endian: std.builtin.Endian = if (rand.below(2) == 0) .little else .big;
                if (b.len < 4 or rand.below(2) == 0) {
                    const at = randomPos(rand, b.len - 1);
                    std.mem.writeInt(u16, b[at..][0..2], @truncate(v), endian);
                } else {
                    const at = randomPos(rand, b.len - 3);
                    std.mem.writeInt(u32, b[at..][0..4], v, endian);
                }
            },
            4 => if (b.len > 0) { // truncate
                buf.shrinkRetainingCapacity(randomPos(rand, b.len));
            },
            5 => if (b.len > 1) { // delete a range
                const at = randomPos(rand, b.len);
                const n = @min(1 + rand.below(16), b.len - at);
                buf.replaceRangeAssumeCapacity(at, n, &.{});
            },
            6 => if (b.len > 1 and b.len < 1 << 20) { // duplicate a range in place
                const at = randomPos(rand, b.len);
                const n = @min(1 + rand.below(64), b.len - at);
                const copy = try gpa.dupe(u8, b[at..][0..n]);
                defer gpa.free(copy);
                try buf.insertSlice(gpa, at, copy);
            },
            7 => if (b.len < 1 << 20) { // insert random bytes
                var junk: [8]u8 = undefined;
                const n = 1 + rand.below(junk.len);
                for (junk[0..n]) |*j| j.* = rand.byte();
                try buf.insertSlice(gpa, randomPos(rand, b.len), junk[0..n]);
            },
            else => if (b.len > 0) { // overwrite a run with one value (zero or 0xFF most often)
                const at = randomPos(rand, b.len);
                const n = @min(1 + rand.below(32), b.len - at);
                const v: u8 = switch (rand.below(3)) {
                    0 => 0,
                    1 => 0xFF,
                    else => rand.byte(),
                };
                @memset(b[at..][0..n], v);
            },
        }
    }
    return buf.items;
}

// ── driver ──

fn runOne(gpa: Allocator, id: TargetId, input: []const u8) !void {
    const saved = niio.threads.override.swap(1, .monotonic);
    defer niio.threads.override.store(saved, .monotonic);
    var cap: CapAllocator = .{ .parent = gpa };
    targetFn(id)(cap.allocator(), input);
    if (cap.live != 0) return error.Leak;
}

fn builtinSeeds(a: Allocator, list: *std.ArrayList(Seed)) !void {
    const add = struct {
        fn f(
            g: Allocator,
            l: *std.ArrayList(Seed),
            b: []const u8,
            t: []const TargetId,
        ) !void {
            try l.append(g, .{ .bytes = b, .targets = t });
        }
    }.f;
    var data: [24 * 2]u8 = undefined; // our encoder: multi-member / multi-frame too
    for (&data, 0..) |*d, i| d.* = @truncate(i * 7);
    const vol: niio.Volume = .{
        .dtype = .i16,
        .ndim = 3,
        .shape = .{ 4, 3, 2, 1, 1, 1, 1 },
        .spacing = .{ 2, 2, 3, 1, 1, 1, 1 },
        .data = &data,
    };
    for ([_]niio.encode.Format{ .nii, .gz, .zst }) |f| {
        const out = try niio.encode.encodeWith(a, vol, f, .{ .chunk_bytes = 16 });
        try add(a, list, out, &.{.nifti});
    }
    const big = try niio.encode.encodeWith(a, vol, .nii, .{ .version = .v2 });
    try add(a, list, big, &.{.nifti});
    for (0..3) |i| {
        const z: f64 = @floatFromInt(i * 3);
        const s = try dicom.testSlice(a, z, @intCast(i + 1), @intCast(100 * (i + 1)));
        try add(a, list, s, &.{ .dicom, .series });
    }
    const deflated = try dicom.testSliceDeflated(a, 0, 1, 100);
    try add(a, list, deflated, &.{ .dicom, .series });
    const gz_data = try a.alloc(u8, 256 << 10); // many dynamic blocks
    defer a.free(gz_data);
    var gz_rng: std.Random.DefaultPrng = .init(3);
    for (gz_data, 0..) |*x, i| x.* = switch ((i >> 13) % 4) {
        0 => @truncate(i / 3),
        1 => gz_rng.random().int(u8),
        2 => 0,
        else => "niio"[i % 4],
    };
    const gz_shape = .{ 512, 512, 1, 1, 1, 1, 1 }; // NIfTI-1 dims <= 32767
    const gz_vol: niio.Volume = .{ .dtype = .u8, .ndim = 2, .shape = gz_shape, .data = gz_data };
    const gz_file = try niio.encode.encodeWith(a, gz_vol, .gz, .{ .chunk_bytes = 0 });
    try add(a, list, gz_file, &.{.gzip});
    const lossless = try streams.bytes(a, streams.jpeg_lossless);
    try add(a, list, lossless, &.{.lossless});
    try add(a, list, try streams.bytes(a, streams.baseline), &.{.baseline});
    try add(a, list, try streams.bytes(a, streams.jls_lossless), &.{.jls});
    try add(a, list, try streams.bytes(a, streams.jls_near2), &.{.jls});
    try add(a, list, @embedFile("dicom/testdata/gradient64_5-3.j2k"), &.{.j2k});
    for ([_][2]usize{ .{ 1, 1 }, .{ 2, 1 }, .{ 1, 3 }, .{ 2, 3 } }) |l| {
        try add(a, list, try rleStream(a, l[0], l[1]), &.{.rle});
    }
}

var seed_cache: ?[]const Seed = null;

fn cachedSeeds() ![]const Seed {
    return seed_cache orelse blk: {
        var list: std.ArrayList(Seed) = .empty;
        try builtinSeeds(std.heap.page_allocator, &list);
        seed_cache = list.items;
        break :blk list.items;
    };
}

test "fuzz: mutated seeds do not crash or leak" {
    const gpa = std.testing.allocator;
    const seeds = try cachedSeeds();
    var prng: Prng = .{ .s = .init(1) };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (seeds) |s| for (s.targets) |ti| {
        try runOne(gpa, ti, s.bytes); // the unmodified seed first
        for (0..200) |_| try runOne(gpa, ti, try mutate(gpa, &buf, s.bytes, &prng));
    };
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    const gpa = std.testing.allocator;
    const seeds = try cachedSeeds();
    const s = seeds[smith.index(seeds.len)];
    const ti = s.targets[smith.index(s.targets.len)];
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try runOne(gpa, ti, try mutate(gpa, &buf, s.bytes, SmithRand{ .smith = smith }));
}

test "fuzz: coverage-guided entry point" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

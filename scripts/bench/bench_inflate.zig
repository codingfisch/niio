// libdeflate vs the Zig inflate (one thread, raw deflate of the first member, CRC32 timed apart)
// and parallel_gunzip (CRC32 included), best of 3; outputs must be identical
//   zig build bench-inflate -Doptimize=ReleaseFast -- test/data/openneuro/*/*/*/*.nii.gz
const std = @import("std");
const Io = std.Io;
const niio = @import("niio");

const ld = niio.libdeflate;

fn now(io: Io) Io.Timestamp {
    return Io.Clock.awake.now(io);
}

fn secs(io: Io, t0: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(t0.durationTo(now(io)).toNanoseconds())) / 1e9;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const ldd = ld.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer ld.libdeflate_free_decompressor(ldd);
    const dec = try gpa.create(niio.inflate.Decoder);
    defer gpa.destroy(dec);
    dec.* = .{};

    var tot_mb: f64 = 0;
    var tot_ld: f64 = 0;
    var tot_zig: f64 = 0;
    var tot_crc: f64 = 0;
    var tot_par: f64 = 0;
    const head = .{ "MB out", "libdefl", "zig", "ratio", "parallel", "speedup" };
    try out.print("{s:>9} {s:>9} {s:>9} {s:>7} {s:>9} {s:>7}  file\n", head);
    for (args[1..]) |path| {
        var m = try niio.Mapped.open(io, path);
        defer m.close(io);
        const src = m.bytes;
        const hdr = niio.inflate.gzipHeaderLen(src) catch {
            try out.print("skip (not gzip): {s}\n", .{path});
            continue;
        };
        const size = std.mem.readInt(u32, src[src.len - 4 ..][0..4], .little);
        var a: []u8 = &.{}; // libdeflate's output (the last run's)
        defer std.heap.c_allocator.free(a);
        const b = try gpa.alloc(u8, size);
        defer gpa.free(b);
        const body = src[hdr..];

        var best_ld: f64 = 1e9;
        var best_zig: f64 = 1e9;
        var best_crc: f64 = 1e9;
        var best_par: f64 = 1e9;
        var n_ld: usize = 0;
        var n_zig: usize = 0;
        var ok = true;
        for (0..3) |_| {
            std.heap.c_allocator.free(a);
            a = &.{};
            var t = now(io);
            // fresh buffer as decompress.zig: page faults count
            a = try std.heap.c_allocator.alloc(u8, size);
            if (ld.libdeflate_deflate_decompress(ldd, body.ptr, body.len, a.ptr, a.len, &n_ld) != .success) {
                try out.print("skip (libdeflate fails: multi-member or > 4 GiB?): {s}\n", .{path});
                ok = false;
                break;
            }
            best_ld = @min(best_ld, secs(io, t));
            t = now(io);
            const r = dec.inflate(body, 0, b, 0) catch |e| {
                try out.print("FAIL {s}: {s}\n", .{ path, @errorName(e) });
                return e;
            };
            n_zig = r.out_end;
            best_zig = @min(best_zig, secs(io, t));
            t = now(io);
            std.mem.doNotOptimizeAway(ld.libdeflate_crc32(0, b.ptr, n_zig));
            best_crc = @min(best_crc, secs(io, t));
            t = now(io);
            // declined (too small): decompress.zig uses libdeflate
            const p = (try niio.parallel_gunzip.gunzip(std.heap.c_allocator, src, .{})) orelse {
                best_par = best_ld;
                continue;
            };
            best_par = @min(best_par, secs(io, t));
            if (!std.mem.eql(u8, p, a[0..n_ld])) return error.ParallelMismatch;
            std.heap.c_allocator.free(p);
        }
        if (ok) {
            if (n_ld != n_zig or !std.mem.eql(u8, a[0..n_ld], b[0..n_zig])) {
                try out.print("MISMATCH {s}\n", .{path});
                return error.Mismatch;
            }
            const mb = @as(f64, @floatFromInt(n_ld)) / 1e6;
            tot_mb += mb;
            tot_ld += best_ld;
            tot_zig += best_zig;
            tot_crc += best_crc;
            tot_par += best_par;
            const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0..];
            const ratios = .{ best_ld / best_zig, mb / best_par, best_ld / best_par };
            const row = .{ mb, mb / best_ld, mb / best_zig, ratios[0], ratios[1], ratios[2], name };
            try out.print("{d:>9.1} {d:>8.0}M {d:>8.0}M {d:>7.2} {d:>8.0}M {d:>7.2}  {s}\n", row);
            try out.flush();
        }
    }
    const total_fmt = "\ntotal {d:.0} MB: libdeflate {d:.2} s ({d:.0} MB/s), zig {d:.2} s ({d:.0} MB/s), " ++
        "zig/libdeflate speed {d:.2}; crc32 {d:.2} s ({d:.0} MB/s)\n" ++
        "parallel (with crc) {d:.2} s ({d:.0} MB/s), {d:.2}x libdeflate\n";
    try out.print(total_fmt, .{
        tot_mb,  tot_ld,           tot_mb / tot_ld, tot_zig,          tot_mb / tot_zig, tot_ld / tot_zig,
        tot_crc, tot_mb / tot_crc, tot_par,         tot_mb / tot_par, tot_ld / tot_par,
    });
}

// GE slice timing and effective TR. GE writes no usable per-slice times, so the order is rebuilt
// from the gzipped protocol block (0025,101B), multiband factor and TR. Unsupported cases give null.
//
// Derived from dcm2niix (`sliceTimingGE`), Copyright (c) 2014-2025 Chris Rorden.
// BSD license: DCM2NIIX-LICENSE.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("parse.zig").Image;

const Pulse = enum { other, epi, epi_rt, epi2, pepolar };

fn pulseKind(img: *const Image) Pulse {
    const n = img.ge_pulse_name;
    var k: Pulse = .other;
    if (std.mem.indexOf(u8, n, "epi_pepolar") != null) {
        k = .pepolar;
    } else if (std.mem.indexOf(u8, n, "epi2") != null) {
        k = .epi2;
    } else if (std.mem.indexOf(u8, n, "epiRT") != null) {
        k = .epi_rt;
    } else if (std.mem.indexOf(u8, n, "epi") != null) {
        k = .epi;
    }
    if (img.ge_group_delay_ms > 0 or img.ge_has_group_delay) k = .epi_rt; // (0043,107C): epiRT
    if (std.mem.eql(u8, img.ge_internal_name, "EPI") and k != .epi_rt and k != .pepolar) k = .epi;
    return k;
}

const Version = struct { major: f32, is27r3: bool };

fn version(s: []const u8) ?Version { // "..._R02..." -> release 2; "28\LX\MR29.1_EA_2039.g" -> 29.1
    var rest = s;
    if (std.mem.indexOf(u8, s, "SIGNA_LX1")) |i| {
        if (i + 10 > s.len) return null;
        rest = s[i + 10 ..];
    } else if (std.mem.indexOf(u8, s, "MR Software release")) |i| {
        if (i + 20 > s.len) return null;
        rest = s[i + 20 ..];
    } else if (std.mem.lastIndexOfScalar(u8, s, '\\')) |i| {
        rest = s[i + 1 ..];
    }
    if (rest.len < 10) return null;
    const major = std.fmt.parseInt(u32, rest[2..4], 10) catch return null;
    if (rest[4] != '.' or rest[5] < '0' or rest[5] > '9' or rest[6] != '_') return null;
    const minor: u32 = rest[5] - '0';
    var release: u32 = 0;
    if (rest[7] == 'R') release = std.fmt.parseInt(u32, rest[8..10], 10) catch 0; // "EA" -> 0
    const v: f32 = @as(f32, @floatFromInt(major)) + 0.1 * @as(f32, @floatFromInt(minor));
    return .{ .major = v, .is27r3 = v >= 27.1 or (major == 27 and release >= 3) };
}

const Protocol = struct {
    raw: []u8,
    slice_order: i32 = -1,
    mb: u32 = 0,
    group_delay_ms: f64 = 0,
    iopt: []const u8 = "",
    delacq: []const u8 = "",
};

// `key` must not prefix a longer one (DELACQNOAV)
fn keyLine(buf: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, buf, pos, key)) |p| {
        pos = p + 1;
        const at_start = p == 0 or !std.ascii.isAlphanumeric(buf[p - 1]);
        const after = p + key.len;
        const at_end = after == buf.len or !std.ascii.isAlphanumeric(buf[after]);
        if (!at_start or !at_end) continue;
        const rest = buf[after..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    }
    return null;
}
fn keyInt(buf: []const u8, key: []const u8) ?i32 {
    const line = keyLine(buf, key) orelse return null;
    var n: i32 = 0;
    for (line) |c| if (c >= '0' and c <= '9') {
        n = n *% 10 +% (c - '0');
    };
    return n;
}
fn keyFloat(buf: []const u8, key: []const u8) f64 {
    const line = keyLine(buf, key) orelse return 0;
    var tmp: [64]u8 = undefined;
    var n: usize = 0;
    for (line) |c| if ((c >= '0' and c <= '9') or c == '.' or c == '-') {
        if (n < tmp.len) {
            tmp[n] = c;
            n += 1;
        }
    };
    return std.fmt.parseFloat(f64, tmp[0..n]) catch 0;
}
fn keyStr(buf: []const u8, key: []const u8) []const u8 {
    const line = keyLine(buf, key) orelse return "";
    return std.mem.trim(u8, line, " \t\r\"");
}

fn readProtocol(a: Allocator, blob: []const u8) Allocator.Error!?Protocol {
    const t = @import("../inflate.zig").gunzipAlloc(a, blob, std.math.maxInt(usize), 0) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (std.mem.startsWith(u8, t, "<?")) {
        a.free(t);
        return null; // XML blocks: unsupported, as in dcm2niix
    }
    var p: Protocol = .{ .raw = t };
    p.slice_order = keyInt(t, "SLICEORDER") orelse -1;
    p.mb = @intCast(@max(keyInt(t, "MBACCEL") orelse 0, 0));
    p.group_delay_ms = keyFloat(t, "DELACQNOAV") * 1000;
    p.iopt = keyStr(t, "IOPT");
    p.delacq = keyStr(t, "DELACQ");
    if (std.mem.indexOf(u8, p.iopt, "MPh") != null) {
        if (std.mem.eql(u8, p.delacq, "Minimum")) p.group_delay_ms = 0;
        if (std.mem.indexOf(u8, p.iopt, "MPhVar") != null) p.group_delay_ms = -1000;
    }
    return p;
}

pub const Timing = struct {
    tr_ms: f64,
    slices: ?[]const f64 = null, // seconds per stored slice
};

pub fn compute(a: Allocator, img: *const Image, nz: u32, nt: u32, descending: bool) Allocator.Error!Timing {
    // epiRT group delay (0043,107C) is outside TR
    const plain: Timing = .{ .tr_ms = img.tr + @max(img.ge_group_delay_ms, 0) };
    if (nt < 2 or nz < 2 or nz > 1024 or img.ge_protocol.len < 10) return plain;
    const ver = version(img.software) orelse return plain;
    var is27r3 = ver.is27r3;
    const proto = (try readProtocol(a, img.ge_protocol)) orelse return plain;
    defer a.free(proto.raw);
    var tr = plain.tr_ms;
    var interleaved = true;
    var group_delay = @max(img.ge_group_delay_ms, 0);
    const kind = pulseKind(img);
    const iopt = proto.iopt;
    const has = struct {
        fn f(h: []const u8, n: []const u8) bool {
            return std.mem.indexOf(u8, h, n) != null;
        }
    }.f;
    if (kind == .pepolar) {} else if (kind == .epi_rt or has(iopt, "FMRI")) {
        interleaved = proto.slice_order != 0;
    } else if (kind == .epi or has(iopt, "MPh")) {
        if (proto.group_delay_ms > 0) {
            tr += proto.group_delay_ms;
            group_delay = proto.group_delay_ms;
        }
        if (proto.group_delay_ms < -0.5) return .{ .tr_ms = tr }; // multi-phase, variable delays
    } else if (kind == .epi2 or has(iopt, "DIFF")) {
        // gradient cycling changes the excitation order
        for ([_][]const u8{ "Premier", "UHP", "7.0T" }) |name| {
            if (has(img.model, name)) return plain;
        }
        is27r3 = false;
    } else return plain;

    const mb_u32 = @max(@max(img.mb_factor, proto.mb), 1);
    if (mb_u32 > nz) return .{ .tr_ms = tr };
    const mb: i32 = @intCast(mb_u32);
    const dim3: i32 = @intCast(nz);
    if (mb > 1 and ver.major < 26.0) return .{ .tr_ms = tr }; // early HyperBand: single-band values
    var n_exc: i32 = @divTrunc(dim3 + mb - 1, mb);
    if (mb > 1 and !is27r3 and @mod(n_exc, 2) == 0) n_exc += 1;
    if (!(tr > group_delay) or !std.math.isFinite(tr - group_delay)) return .{ .tr_ms = tr };
    const sec_per: f32 = @floatCast((tr - group_delay) / 1000.0 / @as(f64, @floatFromInt(n_exc)));
    const exc = try a.alloc(f32, @intCast(n_exc));
    defer a.free(exc);
    for (exc, 0..) |*e, i| {
        const k: i32 = @intCast(i);
        const pos = if (!interleaved) k else if (@mod(k, 2) == 0)
            @divTrunc(k, 2)
        else
            @divTrunc(n_exc - 1, 2) + @divTrunc(k + 1, 2);
        e.* = @as(f32, @floatFromInt(pos)) * sec_per;
    }
    if (interleaved and mb > 1 and is27r3 and n_exc > 2 and @mod(n_exc, 2) == 0) {
        const l: usize = @intCast(n_exc);
        std.mem.swap(f32, &exc[l - 1], &exc[l - 3]);
    }
    const out = try a.alloc(f64, nz);
    for (out, 0..) |*o, i| {
        const e: f64 = exc[(if (descending) nz - 1 - i else i) % exc.len];
        o.* = @round(e * 1e7) / 1e7;
    }
    return .{ .tr_ms = tr, .slices = out };
}

test "version string" {
    const v = version("27\\LX\\MR Software release:RX27.0_R02_1831.a").?;
    try std.testing.expectEqual(@as(f32, 27.0), v.major);
    try std.testing.expect(!v.is27r3);
    try std.testing.expect(version("28\\LX\\MR29.1_EA_2039.g").?.is27r3);
}

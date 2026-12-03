// dcm2niix `-f` style templates, see `expand`; %i %n %x %g %j %k %o (identifiers) are unsupported
// on purpose. Names are plain ASCII: Latin-1 letters lose accents (as dcm2niix), other bytes -> '_'
const std = @import("std");
const Allocator = std.mem.Allocator;
const Meta = @import("sidecar.zig").Meta;

pub const Error = error{UnknownCode} || Allocator.Error;

fn put(out: *std.ArrayList(u8), gpa: Allocator, value: []const u8) Allocator.Error!void {
    try appendSafe(out, gpa, value, ".");
}

// 0: signs, not letters
const latin1_ascii = "AAAAAAACEEEEIIIIDNOOOOOxOUUUUY0saaaaaaaceeeeiiiidnooooo0ouuuuy0y";

pub fn appendSafe(out: *std.ArrayList(u8), gpa: Allocator, value: []const u8, extra: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < value.len) {
        const ch = value[i];
        var n: usize = 1;
        var c: u8 = '_';
        if (ch < 0x80) {
            const keep = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or
                std.mem.indexOfScalar(u8, extra, ch) != null;
            if (keep) c = ch;
        } else if (std.unicode.utf8ByteSequenceLength(ch)) |len| {
            if (i + len <= value.len) if (std.unicode.utf8Decode(value[i..][0..len])) |cp| {
                n = len;
                if (cp >= 0xC0 and cp <= 0xFF and
                    latin1_ascii[cp - 0xC0] != '0') c = latin1_ascii[cp - 0xC0];
            } else |_| {};
        } else |_| {}
        try out.append(gpa, c);
        i += n;
    }
}

fn putInt(out: *std.ArrayList(u8), gpa: Allocator, v: anytype) Allocator.Error!void {
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    try put(out, gpa, text);
}

fn prefixCodepoints(s: []const u8, max_cp: usize) []const u8 { // invalid bytes count as one each
    var i: usize = 0;
    var count: usize = 0;
    while (i < s.len and count < max_cp) : (count += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(len, s.len - i);
    }
    return s[0..i];
}

pub fn expand(gpa: Allocator, template: []const u8, m: *const Meta, folder: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < template.len) {
        const next_pct = std.mem.indexOfScalarPos(u8, template, i, '%') orelse template.len;
        if (next_pct > i) {
            try put(&out, gpa, template[i..next_pct]);
            i = next_pct;
            continue;
        }
        i += 1;
        if (i >= template.len) return error.UnknownCode;
        const code = template[i];
        i += 1;
        switch (code) {
            '%' => try out.append(gpa, '%'),
            's' => try putInt(&out, gpa, m.series_number),
            'e' => try putInt(&out, gpa, @max(m.echo_number, 1)),
            'u' => try putInt(&out, gpa, m.acq_number),
            'd' => try put(&out, gpa, m.series_desc),
            'p' => try put(&out, gpa, m.protocol),
            // dcm2niix: "Siemens" -> "Si"
            'm' => try put(&out, gpa, prefixCodepoints(m.manufacturer, 2)),
            'v' => try put(&out, gpa, m.manufacturer),
            'c' => try put(&out, gpa, m.comments),
            'r' => try putInt(&out, gpa, m.instance_number),
            'z' => try put(&out, gpa, m.seq_name),
            'a' => try put(&out, gpa, m.coil),
            'f' => try put(&out, gpa, folder),
            'b' => try put(&out, gpa, m.input_name),
            't' => {
                // truncate: 59.7 must not become 60
                const dt: u64 = if (m.study_dt > 0 and std.math.isFinite(m.study_dt))
                    @import("../core.zig").satInt(u64, @floor(m.study_dt))
                else
                    0;
                try putInt(&out, gpa, dt);
            },
            else => return error.UnknownCode,
        }
    }
    if (std.mem.eql(u8, out.items, ".") or std.mem.eql(u8, out.items, "..")) {
        @memset(out.items, '_');
    }
    return out.toOwnedSlice(gpa);
}

test "template expansion" {
    const gpa = std.testing.allocator;
    var m: Meta = .{
        .arena = .init(gpa),
        .series_number = 7,
        .series_desc = "T1 mprage/3D",
        .echo_number = 2,
        .study_dt = 20200102130509,
        .manufacturer = "Siemens",
        .instance_number = 4,
        .input_name = "IM_0001",
    };
    defer m.deinit();
    const a = try expand(gpa, "sub_%s_%d_e%e_%t_%m_%v_%r_%b_100%%", &m, "x");
    defer gpa.free(a);
    const want = "sub_7_T1_mprage_3D_e2_20200102130509_Si_Siemens_4_IM_0001_100%";
    try std.testing.expectEqualStrings(want, a);
    try std.testing.expectError(error.UnknownCode, expand(gpa, "%q", &m, ""));
    try std.testing.expectError(error.UnknownCode, expand(gpa, "%n", &m, ""));
}

test "non-ASCII values: Latin-1 letters lose their accents, other characters become one '_'" {
    const gpa = std.testing.allocator;
    var m: Meta = .{ .arena = .init(gpa), .series_desc = "Müller été 東京 ÆØß×", .input_name = "IM\xff1" };
    defer m.deinit();
    const a = try expand(gpa, "%d_%b", &m, "");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("Muller_ete____AOsx_IM_1", a);
}

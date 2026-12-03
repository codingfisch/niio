// DICOM text -> always valid UTF-8, by Specific Character Set (0008,0005). Latin-1 and the default
// repertoire are converted (as dcm2niix); other sets keep ASCII, other byte runs become U+FFFD
const std = @import("std");
const Allocator = std.mem.Allocator;

const Encoding = enum { latin1, utf8, other };

fn encoding(charset: []const u8) Encoding {
    var it = std.mem.splitScalar(u8, charset, '\\');
    var result: Encoding = .latin1;
    var first = true;
    while (it.next()) |raw| : (first = false) {
        const v = std.mem.trim(u8, raw, " \x00");
        if (first and std.mem.eql(u8, v, "ISO_IR 192")) return .utf8;
        if (!(v.len == 0 or std.mem.eql(u8, v, "ISO_IR 6") or
            std.mem.eql(u8, v, "ISO_IR 100"))) result = .other;
    }
    return result;
}

pub fn decode(gpa: Allocator, charset: []const u8, s: []const u8) Allocator.Error![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const enc = encoding(charset);
    var in_bad = false; // inside a run of undecodable bytes
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == 0) {
            i += 1;
            continue;
        }
        var n: usize = 1;
        var ok = ch < 0x80 and !(enc == .other and ch == 0x1B);
        if (!ok and enc == .latin1) {
            var buf: [2]u8 = undefined;
            try out.appendSlice(gpa, buf[0 .. std.unicode.utf8Encode(ch, &buf) catch unreachable]);
            i += 1;
            continue;
        }
        if (!ok and enc == .utf8) {
            n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
            ok = i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n]);
            if (!ok) n = 1;
        }
        if (ok) try out.appendSlice(gpa, s[i..][0..n]) else if (!in_bad) try out.appendSlice(gpa, "\u{FFFD}");
        in_bad = !ok;
        i += n;
    }
    return out.toOwnedSliceSentinel(gpa, 0);
}

fn expectDecoded(charset: []const u8, in: []const u8, want: []const u8) !void {
    const got = try decode(std.testing.allocator, charset, in);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "character sets: Latin-1, UTF-8 and other sets all give valid UTF-8" {
    try expectDecoded("", "M\xfcller", "Müller"); // default repertoire: read as Latin-1
    try expectDecoded("ISO_IR 100", "M\xfcller \xe9t\xe9", "Müller été");
    try expectDecoded("ISO_IR 192", "M\xc3\xbcller \xe6\x9d\xb1", "Müller 東");
    try expectDecoded("ISO_IR 192", "bad\xff\xfe x\xc3", "bad\u{FFFD} x\u{FFFD}");
    try expectDecoded("ISO_IR 192", "\xed\xa0\x80", "\u{FFFD}"); // surrogate: invalid
    try expectDecoded("ISO_IR 144", "\xbc\xd8\xdb x", "\u{FFFD} x"); // Cyrillic: not decoded
    // escapes are not interpreted
    try expectDecoded("\\ISO 2022 IR 87", "a\x1b(Bb", "a\u{FFFD}(Bb");
}

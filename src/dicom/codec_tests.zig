// comparisons against OpenJPEG / CharLS / libjpeg-turbo live in test/*.py
const std = @import("std");
const jpeg = @import("jpeg.zig");
const jpeg2000 = @import("jpeg2000.zig");
const jpeg_ls = @import("jpeg_ls.zig");
const full_codecs = @import("build_options").full_codecs;

// tiny streams made with imagecodecs (CharLS, libjpeg-turbo) from the patterns below; also used by
// fuzz.zig and dicom.zig
pub const streams = struct {
    pub const w = 16;
    pub const h = 12;

    pub fn pattern16(x: usize, y: usize) u16 { // behind the lossless streams
        return @intCast((x * 37 + y * 91 + ((x * y) % 7) * 13) & 0xFFF);
    }

    pub fn bytes(gpa: std.mem.Allocator, hex: []const u8) ![]u8 {
        const out = try gpa.alloc(u8, hex.len / 2);
        errdefer gpa.free(out);
        _ = try std.fmt.hexToBytes(out, hex);
        return out;
    }

    pub const jpeg_lossless = // 12 bit
        "ffd8ffc4001b0001010100030101000000000000000000060703040508000cffc3000b0c000c001001001100ffda00080100000600" ++
        "00fcff00e952a54a952a54a952a54a952a5adbba0d229d55adeeee8348a7556b7bbbadbba0d23849d7347741a47093ae68eeb6ee83" ++
        "d65f315cd1dd07acbe62b9a3badbbe96ebc2f417cd1df4b75e17a0be68eeb6ee83d65f315cd1dd07acbe62b9a3badbba0d23849d73" ++
        "47741a47093ae68eeb67fb4ee90a75cd0ff69dd214eb9a1fadbba0d229d55adeeee8348a7556b7bbbadbba0d23849d7347741a4709" ++
        "3ae68eeb6ee83d65f315cd1dd07acbe62b9a3badbbe96ebc2f417cd1df4b75e17a0be68ec0ffd9";
    pub const jls_lossless =
        "ffd8fff7000b10000c001001011100fff8000d01ffff0012004301140040ffda0008010100000000a24c4989311e4590e833f89311" ++
        "e4590e833f9ecb68c918a6097ab95aaed6ab156aa696873c6496dd5d1cda31fa3ec1ae6e4e2d58f91ee0c47c969f9f507a685ed270" ++
        "b7d7c41c99d7f48c294a4b69610126840299d0041aaba00b3201654020c4b2ac39f0b45ec8958330a3262523c68f82f10995574d08" ++
        "610c21743085d0bacc85d164551645515599ac85a1a48d2250a8112a148653e9e4ea7112214d76261605f5e5d7edd5d5c5b5a5a20e" ++
        "5ed667676675f54eb12cc4a486de8b9c42edaa646286acc55c5c39898218b295f130cc76ab4919c48ae14543b4515c088df44432aa" ++
        "ffd9";
    pub const jls_near2 = // NEAR=2
        "ffd8fff7000b10000c001001011100fff8000d01ffff0018004d01220040ffda0008010100020000a1b0f8d86c7c6cb9b0d8f8d973" ++
        "65cd924525252952a546965865861ac5249b69b631a8cc134d34c66a5e1a6293ae20d2cb676138e212aadbb127a4d450094402aa02" ++
        "0df414a202aa020924a4a882424a2241c2678689510a0b09a28a5508854542a2215551115222a44466a4850c8e9910874421454847" ++
        "474c90854965dce734cf39ad6b4cd2c4879056b578887bcad6af0ac6251486a8fdb8944a254236625ec98205540a681098a05445a2" ++
        "088800ffd9";
    pub const jls_near2_decoded = // CharLS output, little-endian u16
        "000023004b006f009200bb00e000010128014b0174019901ba01e10104022d025a008c00bf00f3002301540186015f019101c401f3" ++
        "01280259028b025f029102b400f5003201750155019601d701ba01f8013702770259029b02d802bc02f9020f015e01a9019a01e801" ++
        "d501240213025e02aa029f02eb02d9022703180365036e01c501c5011a021a02710271026f02ca02c5021e031d03760376037103cb" ++
        "03c9012e0238024402a802b502c102ca022e0339034703ab03b503c403cb03350420029702ab02c402de02f7020c0325039903ae03" ++
        "c803df03fa03110427049b047d02a002c902ee020f0337035a038203a303c803f10315043a045c048504a804da0209033e036f03a1" ++
        "03d4030304d9030d0441047104a204d3040505de040e0533037403b003f203d6031104510435047704b504f304d804140555053805" ++
        "78058d03da032804170461045604a2049104df0429051c0568055905a1059205e205eb03400441049a049904ef04ee04ea04450544" ++
        "059e059805f105ef05ed054606";
    pub const baseline = // quality 90, 8 bit
        "ffd8ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706080c0a" ++
        "0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffc0000b08000c001001011100ffc4001f" ++
        "0000010501010101010100000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d010203" ++
        "00041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a343536373839" ++
        "3a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4" ++
        "a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9fa" ++
        "ffda0008010100003f00f9cfe0afc3988dbe9406985958ae4ec52d236d6c719c904e7b81803bf5fbafe0ff00c3b4f2a765d3007c70" ++
        "76c7b517cb04720e338cb70339c7b8af15f82da1c2da66973ef7dde6ac4176a6d00a1078dbc9c00326bebc3a8cde00f0c0bdb0db71" ++
        "2c9ae689a7b8ba5dc1a3bdd46ced6624ae0e424ec579c06552410083ffd9";
    pub const baseline_decoded = // libjpeg-turbo output
        "000b151e3235444a56616e77869398a707182e42593d52697b90798697b1c2ad102854345044627e728876a0ba9fccae113f355557" ++
        "566f69928981a5a4c3bac0224546514e498484858c8ebbb5c8bdbe222941484c64676d7c7b929aaaacbec9303a56627d59778898ba" ++
        "98afbfcdecce2f53665f756a84a493af9bc0d7cde7d4395c557d766f968eb6afa6cac4efe2de426e73796f7aa3a7a9a4afe0dedbe3" ++
        "e242505a64757989929fabb3bfd0cee1ed545d748aa08a92adbed0bbcedffb0af4";
};

fn pattern16Bytes(gpa: std.mem.Allocator) ![]u8 {
    const out = try gpa.alloc(u8, streams.w * streams.h * 2);
    for (0..streams.h) |y| for (0..streams.w) |x| {
        const at = (y * streams.w + x) * 2;
        std.mem.writeInt(u16, out[at..][0..2], streams.pattern16(x, y), .little);
    };
    return out;
}

test "JPEG Lossless (12 bit) decodes to the source pixels" {
    const gpa = std.testing.allocator;
    const src = try streams.bytes(gpa, streams.jpeg_lossless);
    defer gpa.free(src);
    const want = try pattern16Bytes(gpa);
    defer gpa.free(want);
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    try jpeg.lossless.decode(gpa, src, streams.h, streams.w, 2, 1, out);
    try std.testing.expectEqualSlices(u8, want, out);
}

test "JPEG-LS lossless and near-lossless match CharLS" {
    if (!full_codecs) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const want = try pattern16Bytes(gpa);
    defer gpa.free(want);
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    const lossless = try streams.bytes(gpa, streams.jls_lossless);
    defer gpa.free(lossless);
    try jpeg_ls.decode(gpa, lossless, streams.h, streams.w, 2, 1, out);
    try std.testing.expectEqualSlices(u8, want, out);
    const near = try streams.bytes(gpa, streams.jls_near2);
    defer gpa.free(near);
    const near_want = try streams.bytes(gpa, streams.jls_near2_decoded);
    defer gpa.free(near_want);
    try jpeg_ls.decode(gpa, near, streams.h, streams.w, 2, 1, out);
    try std.testing.expectEqualSlices(u8, near_want, out);
}

test "baseline JPEG matches libjpeg-turbo bit for bit" {
    const gpa = std.testing.allocator;
    const src = try streams.bytes(gpa, streams.baseline);
    defer gpa.free(src);
    const want = try streams.bytes(gpa, streams.baseline_decoded);
    defer gpa.free(want);
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    try jpeg.baseline.decode(gpa, src, streams.h, streams.w, 1, 1, out);
    try std.testing.expectEqualSlices(u8, want, out);
}

fn survivesDamage( // truncations may need an error, damage never traps
    gpa: std.mem.Allocator,
    decode: anytype,
    src: []const u8,
    rows: u32,
    cols: u32,
    bps: usize,
    require_trunc_err: bool,
) !void {
    const out = try gpa.alloc(u8, @as(usize, rows) * cols * bps);
    defer gpa.free(out);
    var n: usize = 0;
    while (n < src.len) : (n += 7) {
        const res = decode(gpa, src[0..n], rows, cols, bps, 1, out);
        if (require_trunc_err and n + 2 < src.len) { // cutting only EOI/EOC can keep all scan bits
            try std.testing.expect(std.meta.isError(res));
        } else if (res) {} else |_| {}
    }
    const copy = try gpa.dupe(u8, src);
    defer gpa.free(copy);
    for (0..src.len) |k| {
        for ([_]u8{ 0xA5, 0xFF, 0x01 }) |mask| {
            @memcpy(copy, src);
            copy[k] ^= mask;
            decode(gpa, copy, rows, cols, bps, 1, out) catch {};
        }
    }
}

test "JPEG-LS: out-of-range preset parameters and a runaway Golomb parameter are errors" {
    if (!full_codecs) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var out: [streams.w * streams.h * 2]u8 = undefined;
    // jls_lossless LSE: maxval 20, t1 22, t2 24, t3 26, reset 28
    const Patch = struct { at: usize, v: u16 };
    for ([_]Patch{
        .{ .at = 22, .v = 0x50 }, // t1 > t2
        .{ .at = 26, .v = 0x30 }, // t3 < t2
        .{ .at = 28, .v = 2 }, // reset < 3
    }) |patch| {
        const s = try streams.bytes(gpa, streams.jls_lossless);
        defer gpa.free(s);
        // LSE type 1
        try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xF8, 0x00, 0x0D, 0x01 }, s[15..20]);
        std.mem.writeInt(u16, s[patch.at..][0..2], patch.v, .big);
        const r = jpeg_ls.decode(gpa, s, streams.h, streams.w, 2, 1, &out);
        try std.testing.expectError(error.BadJpeg, r);
    }
    // fuzz finding: k passed 31, shift overflowed
    try std.testing.expectEqual(@as(u6, 16), try jpeg_ls.golombK(1, 1 << 16));
    try std.testing.expectError(error.BadJpeg, jpeg_ls.golombK(1, (1 << 16) + 1));
    try std.testing.expectError(error.BadJpeg, jpeg_ls.golombK(64, 1 << 40));
}

test "JPEG 2000: a codestream of another size than expected is rejected before decoding" {
    if (!full_codecs) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src = @embedFile("testdata/gradient64_5-3.j2k"); // 64 x 64, one component
    const ok = try jpeg2000.decodeAlloc(gpa, src, .{ .expect = .{ .width = 64, .height = 64, .ncomp = 1 } });
    ok.deinit(gpa);
    for ([_]jpeg2000.Size{
        .{ .width = 63, .height = 64, .ncomp = 1 },
        .{ .width = 64, .height = 65, .ncomp = 1 },
        .{ .width = 64, .height = 64, .ncomp = 3 },
    }) |e| try std.testing.expectError(error.BadCodestream, jpeg2000.decodeAlloc(gpa, src, .{ .expect = e }));
}

test "JPEG 2000: precinct exponent 0 above resolution 0 is an error" {
    if (!full_codecs) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src = @embedFile("testdata/gradient64_5-3.j2k");
    // declare precinct sizes in COD at 45 (Scod bit 0, length + 2) and insert one byte per resolution
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0x52, 0x00, 0x0C, 0x00 }, src[45..50]);
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    try s.appendSlice(gpa, src);
    s.items[48] = 0x0E;
    s.items[49] |= 1;
    try s.insertSlice(gpa, 59, &.{ 0xFF, 0x00 });
    try std.testing.expectError(error.BadCodestream, jpeg2000.decodeAlloc(gpa, s.items, .{}));
    s.items[60] = 0x11; // a valid 1/1 for resolution 1 decodes
    const im = try jpeg2000.decodeAlloc(gpa, s.items, .{});
    im.deinit(gpa);
}

test "truncated and corrupted streams are errors, not crashes" {
    const gpa = std.testing.allocator;
    const jl = try streams.bytes(gpa, streams.jpeg_lossless);
    defer gpa.free(jl);
    try survivesDamage(gpa, jpeg.lossless.decode, jl, streams.h, streams.w, 2, true);
    const jb = try streams.bytes(gpa, streams.baseline);
    defer gpa.free(jb);
    try survivesDamage(gpa, jpeg.baseline.decode, jb, streams.h, streams.w, 1, true);
    if (full_codecs) {
        const jls0 = try streams.bytes(gpa, streams.jls_lossless);
        defer gpa.free(jls0);
        try survivesDamage(gpa, jpeg_ls.decode, jls0, streams.h, streams.w, 2, false);
        const jls2 = try streams.bytes(gpa, streams.jls_near2);
        defer gpa.free(jls2);
        try survivesDamage(gpa, jpeg_ls.decode, jls2, streams.h, streams.w, 2, false);
        const j2k = @embedFile("testdata/gradient64_5-3.j2k");
        try survivesDamage(gpa, jpeg2000.decode, j2k, 64, 64, 1, false);
    }
}

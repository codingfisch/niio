// c_api_common.zig without the path functions (niio_save_memory: NIIO_NII only), no imports. `malloc` / `free`
// (16-byte aligned) are for the bundled zstd decoder and for callers' input buffers.
const std = @import("std");
const abi = @import("c_api_common.zig");

comptime {
    _ = abi;
}

export fn malloc(n: usize) ?[*]u8 {
    return abi.malloc(n);
}

export fn calloc(a: usize, b: usize) ?[*]u8 {
    const n = std.math.mul(usize, a, b) catch return null;
    const p = abi.malloc(n) orelse return null;
    @memset(p[0..n], 0);
    return p;
}

export fn free(p: ?[*]u8) void {
    abi.free(p);
}

const std = @import("std");

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const max_workers = 16;
pub const max_threads = max_workers + 1;

pub var override: std.atomic.Value(u32) = .init(0); // set by niio_set_threads, 0 = auto

// `override`, else $NIIO_THREADS, else CPUs (at most 16), capped at `max_threads`. 1 = none
pub fn threadCount() usize {
    const ov = override.load(.monotonic);
    if (ov != 0) return @min(ov, max_threads);
    if (getenv("NIIO_THREADS")) |s| {
        if (std.fmt.parseInt(u32, std.mem.span(s), 10)) |v| {
            if (v != 0) return @min(v, max_threads);
        } else |_| {}
    }
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(1, @min(cpus, 16));
}

// std's 16 MiB stacks make spawning slow; the inflate decoder needs 12 KiB. No thread pool: it
// would break in processes forked by Python (DataLoader workers).
const worker_stack = 2 << 20;

const WorkQueue = struct {
    next: std.atomic.Value(usize) = .init(0),
    err: std.atomic.Value(u16) = .init(0), // 0 = no failure
};

// The caller takes part. The first error abandons the remaining tasks. If threads cannot be spawned
// the work still gets done.
pub fn forEach(n: usize, ctx: anytype, comptime f: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const e = runAll(n, ctx, f);
    if (e != 0) return @errorCast(@errorFromInt(e));
}

pub fn forEachInfallible(n: usize, ctx: anytype, comptime f: anytype) void {
    const W = struct {
        fn run(c: @TypeOf(ctx), i: usize) error{}!void {
            f(c, i);
        }
    };
    _ = runAll(n, ctx, W.run);
}

fn runAll(n: usize, ctx: anytype, comptime f: anytype) u16 { // returns @intFromError, 0 = ok
    if (n == 0) return 0;
    const W = struct {
        fn run(sh: *WorkQueue, total: usize, c: @TypeOf(ctx)) void {
            while (true) {
                if (sh.err.load(.monotonic) != 0) return;
                const i = sh.next.fetchAdd(1, .monotonic);
                if (i >= total) return;
                f(c, i) catch |e| {
                    _ = sh.err.cmpxchgStrong(0, @intFromError(e), .monotonic, .monotonic);
                    return;
                };
            }
        }
    };
    var sh: WorkQueue = .{};
    const want = @min(n, threadCount());
    var handles: [max_workers]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned + 1 < want and spawned < handles.len) : (spawned += 1) {
        handles[spawned] = std.Thread.spawn(.{ .stack_size = worker_stack }, W.run, .{ &sh, n, ctx }) catch break;
    }
    W.run(&sh, n, ctx);
    for (handles[0..spawned]) |t| t.join();
    return sh.err.load(.monotonic);
}

pub const SpinLock = struct { // needs no `Io`
    locked: std.atomic.Value(bool) = .init(false),

    pub fn lock(s: *SpinLock) void {
        while (true) {
            while (s.locked.load(.monotonic)) std.atomic.spinLoopHint();
            if (s.locked.cmpxchgWeak(false, true, .acquire, .monotonic) == null) return;
        }
    }

    pub fn unlock(s: *SpinLock) void {
        s.locked.store(false, .release);
    }
};

// locks instead of bypassing the caller's allocator: leak checks, OOM tests and arenas stay valid
pub const LockedAllocator = struct {
    parent: std.mem.Allocator,
    mu: SpinLock = .{},

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn alloc(p: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(p));
        self.mu.lock();
        defer self.mu.unlock();
        return self.parent.rawAlloc(len, a, ra);
    }

    fn resize(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(p));
        self.mu.lock();
        defer self.mu.unlock();
        return self.parent.rawResize(m, a, n, ra);
    }

    fn remap(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(p));
        self.mu.lock();
        defer self.mu.unlock();
        return self.parent.rawRemap(m, a, n, ra);
    }

    fn free(p: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(p));
        self.mu.lock();
        defer self.mu.unlock();
        self.parent.rawFree(m, a, ra);
    }
};

test "forEach visits every index once, with one thread and with several" {
    const Ctx = struct {
        hits: []std.atomic.Value(u8),
        fn run(c: @This(), i: usize) void {
            _ = c.hits[i].fetchAdd(1, .monotonic);
        }
    };
    const gpa = std.testing.allocator;
    const hits = try gpa.alloc(std.atomic.Value(u8), 1000);
    defer gpa.free(hits);
    for ([_]u32{ 1, 3, 16 }) |n_threads| {
        override.store(n_threads, .monotonic);
        defer override.store(0, .monotonic);
        for (hits) |*h| h.* = .init(0);
        forEachInfallible(hits.len, Ctx{ .hits = hits }, Ctx.run);
        for (hits) |h| try std.testing.expectEqual(@as(u8, 1), h.load(.monotonic));
    }
    forEachInfallible(0, Ctx{ .hits = hits }, Ctx.run); // nothing to do
}

test "forEach returns the failure of a task and stops early" {
    const Ctx = struct {
        done: *std.atomic.Value(usize),
        fn run(c: @This(), i: usize) error{Boom}!void {
            if (i == 5) return error.Boom;
            _ = c.done.fetchAdd(1, .monotonic);
        }
    };
    for ([_]u32{ 1, 4 }) |n_threads| {
        override.store(n_threads, .monotonic);
        defer override.store(0, .monotonic);
        var done: std.atomic.Value(usize) = .init(0);
        const res: error{Boom}!void = forEach(100_000, Ctx{ .done = &done }, Ctx.run);
        try std.testing.expectError(error.Boom, res);
        try std.testing.expect(done.load(.monotonic) < 100_000); // abandoned, not run to the end
    }
}

test "threadCount caps override at max_threads" {
    const saved = override.swap(100, .monotonic);
    defer override.store(saved, .monotonic);
    try std.testing.expectEqual(@as(usize, max_threads), threadCount());
}

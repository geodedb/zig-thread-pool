//! F-005 regression: releaseSubmitter must be idempotent, bounds-check idx,
//! and only clear TLS if the calling thread actually owned the slot.

const std = @import("std");
const thread_pool = @import("thread_pool");
const common = @import("../common.zig");

test "F-005: releaseSubmitter is idempotent" {
    try common.skipIfBlockingWorkerRequired();
    const gpa = std.testing.allocator;
    var pool = try thread_pool.ThreadPool.init(gpa, .{
        .max_threads = 2,
        .queue_capacity = 128,
        .max_submitter_queues = 4,
        .submitter_queue_capacity = 64,
    });
    defer pool.deinit();

    const idx = try pool.registerSubmitter();
    pool.releaseSubmitter(idx);
    // Second release must not panic or OOB into a potentially-reused slot.
    pool.releaseSubmitter(idx);
}

test "F-005: releaseSubmitter bounds-checks idx" {
    try common.skipIfBlockingWorkerRequired();
    const gpa = std.testing.allocator;
    var pool = try thread_pool.ThreadPool.init(gpa, .{
        .max_threads = 2,
        .queue_capacity = 128,
    });
    defer pool.deinit();

    // Out-of-range idx must not OOB or panic.
    pool.releaseSubmitter(9999);
    pool.releaseSubmitter(std.math.maxInt(usize));
}

// Regression: BUG_2026-04-25_submitter_free_mask_shift_ub.md
//
// `Core.init` initialised `submitter_free_mask` with `(1 << n) - 1`, which is
// UB on `u64` when `n == 64` (the documented maximum the clamp produces).
// Pre-fix: panics in safe modes; silently zero-mask in fast modes (every
// `registerSubmitter` returns `error.NoSubmitterSlots`).
test "registerSubmitter: max_submitter_queues = 64 yields 64 distinct slots" {
    try common.skipIfBlockingWorkerRequired();
    const gpa = std.testing.allocator;
    var pool = try thread_pool.ThreadPool.init(gpa, .{
        .max_threads = 4,
        .queue_capacity = 128,
        .max_submitter_queues = 64,
        .submitter_queue_capacity = 64,
    });
    defer pool.deinit();

    var seen: u64 = 0;
    for (0..64) |_| {
        const slot = try pool.registerSubmitter();
        try std.testing.expect(slot < 64);
        const bit: u64 = @as(u64, 1) << @intCast(slot);
        try std.testing.expectEqual(@as(u64, 0), seen & bit);
        seen |= bit;
    }
    try std.testing.expectEqual(~@as(u64, 0), seen);

    // 65th must fail with NoSubmitterSlots, not crash.
    try std.testing.expectError(error.NoSubmitterSlots, pool.registerSubmitter());
}

// Boundary at n = 1 — the smallest non-zero clamp output. Validates that the
// fix's if/else didn't break the common single-submitter path.
test "registerSubmitter: max_submitter_queues = 1 yields exactly one slot" {
    try common.skipIfBlockingWorkerRequired();
    const gpa = std.testing.allocator;
    var pool = try thread_pool.ThreadPool.init(gpa, .{
        .max_threads = 2,
        .queue_capacity = 128,
        .max_submitter_queues = 1,
        .submitter_queue_capacity = 64,
    });
    defer pool.deinit();

    const slot = try pool.registerSubmitter();
    try std.testing.expectEqual(@as(usize, 0), slot);
    try std.testing.expectError(error.NoSubmitterSlots, pool.registerSubmitter());
}

// PERF-NEW-03 (#117) regression: releaseSubmitter's drain must not silently
// drop pending submitter-queue entries. A dropped entry strands its
// descriptor in `.queued` forever and leaves queued_tasks unbalanced, so
// shutdown(.drain) hangs and `submitted == completed + cancelled` breaks.
// Post-fix, every drained entry is either re-injected or properly cancelled.
test "PERF-NEW-03: releaseSubmitter drain loses no tasks (drain shutdown + stats balance)" {
    const gpa = std.testing.allocator;
    var pool = try thread_pool.ThreadPool.init(gpa, .{
        .max_threads = 2,
        .queue_capacity = 128,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .max_submitter_queues = 2,
        .submitter_queue_capacity = 64,
    });
    defer pool.deinit();

    var hit = std.atomic.Value(u32).init(0);

    const Worker = struct {
        fn bump(raw: *anyopaque, _: *thread_pool.TaskContext) void {
            const counter: *std.atomic.Value(u32) = @ptrCast(@alignCast(raw));
            _ = counter.fetchAdd(1, .release);
        }

        fn run(p: *thread_pool.ThreadPool, counter: *std.atomic.Value(u32)) !void {
            const slot = try p.registerSubmitter();
            for (0..32) |_| {
                _ = try p.submit(bump, @ptrCast(counter), .{});
            }
            // Release on the registering thread so the TLS-guarded
            // desc_cache drain runs and the pending-entry drain executes.
            p.releaseSubmitter(slot);
        }
    };

    const t = try std.Thread.spawn(.{}, Worker.run, .{ &pool, &hit });
    t.join();

    // Pre-fix, a dropped entry left queued_tasks unbalanced and this
    // timed out; post-fix every entry is dispatched or cancelled.
    try pool.shutdown(.drain, 5 * std.time.ns_per_s);

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(stats.submitted, stats.completed + stats.cancelled);
    try std.testing.expectEqual(@as(u64, 32), stats.submitted);
}

// GAP-0038 / AP-03 (#94): cross-thread releaseSubmitter must not strand the
// slot's per-submitter DescCache. Thread A registers a submitter and submits
// a few tasks through it (the first descriptor acquire on the slot refills
// the per-submitter cache with a batch, so the cache is warm with reserved
// indices), then joins WITHOUT releasing — the coordinator (main thread)
// releases the slot cross-thread. Pre-fix, the TLS-guarded drain was skipped
// for non-owner callers, leaving the cached descriptors counted in
// task_desc_live forever (deinitOwned drains worker caches but not
// per-submitter caches). Post-fix, the cross-thread fallback drain returns
// them to the global freelist.
test "GAP-0038: cross-thread releaseSubmitter drains the per-submitter desc cache" {
    const gpa = std.testing.allocator;
    var pool = try thread_pool.ThreadPool.init(gpa, .{
        .max_threads = 2,
        .queue_capacity = 128,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .max_submitter_queues = 2,
        .submitter_queue_capacity = 64,
    });
    defer pool.deinit();

    var hit = std.atomic.Value(u32).init(0);
    // registerSubmitter returns the slot index to the registering thread;
    // hand it to the coordinator through a shared atomic.
    var slot_out = std.atomic.Value(usize).init(std.math.maxInt(usize));

    const Submitter = struct {
        fn bump(raw: *anyopaque, _: *thread_pool.TaskContext) void {
            const counter: *std.atomic.Value(u32) = @ptrCast(@alignCast(raw));
            _ = counter.fetchAdd(1, .release);
        }

        fn run(
            p: *thread_pool.ThreadPool,
            counter: *std.atomic.Value(u32),
            slot: *std.atomic.Value(usize),
        ) !void {
            const idx = try p.registerSubmitter();
            slot.store(idx, .release);
            // 8 submits: the first acquire pulls a batch into the
            // per-submitter DescCache, the next 7 pop from it — the cache
            // stays warm (non-empty) when this thread parks.
            for (0..8) |_| {
                _ = try p.submit(bump, @ptrCast(counter), .{});
            }
            // Intentionally NO releaseSubmitter here: the coordinator
            // releases the slot cross-thread after join (quiescent slot).
        }
    };

    const t = try std.Thread.spawn(.{}, Submitter.run, .{ &pool, &hit, &slot_out });
    t.join();

    const idx = slot_out.load(.acquire);
    try std.testing.expect(idx != std.math.maxInt(usize));

    // Cross-thread release: main never registered, so the TLS guard does not
    // match and the #94 fallback drain must run.
    pool.releaseSubmitter(idx);

    try pool.shutdown(.drain, 5 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 8), hit.load(.acquire));

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(stats.submitted, stats.completed + stats.cancelled);
    try std.testing.expectEqual(@as(u64, 8), stats.submitted);

    // Drain per-WORKER caches (test accessor mirrors the deinit-time drain)
    // so the only thing that could keep task_desc_live nonzero is the
    // per-SUBMITTER cache — which the cross-thread fallback must have
    // drained. Pre-fix this assertion fails with task_desc_live > 0.
    pool.drainWorkerDescCachesForTesting();
    const stats_after = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u64, 0), stats_after.task_desc_live);
}

const Bump = struct {
    fn task(raw: *anyopaque, _: *thread_pool.TaskContext) void {
        const counter: *std.atomic.Value(u32) = @ptrCast(@alignCast(raw));
        _ = counter.fetchAdd(1, .release);
    }
};

/// Registers for the slot a release has just freed, and submits through it
/// once the release has returned.
const NextOwner = struct {
    pool: *thread_pool.ThreadPool,
    hit: std.atomic.Value(u32) = .init(0),
    registered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    submitted: std.atomic.Value(bool) = .init(false),
    leave: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn isSet(flag: *std.atomic.Value(bool)) bool {
        return flag.load(.acquire);
    }

    fn run(self: *NextOwner) void {
        const slot = self.pool.registerSubmitter() catch |err| std.debug.panic("no slot: {}", .{err});
        self.registered.store(true, .release);
        common.waitUntil(&self.released, isSet) catch {};
        for (0..8) |_| _ = self.pool.submit(Bump.task, @ptrCast(&self.hit), .{}) catch {};
        self.submitted.store(true, .release);
        // Keeps the slot: releasing it would move the tasks to another queue.
        common.waitUntil(&self.leave, isSet) catch {};
        self.pool.releaseSubmitter(slot);
    }

    fn hook(raw: *anyopaque, step: thread_pool.ThreadPool.StepHookForTesting.Step) void {
        const self: *NextOwner = @ptrCast(@alignCast(raw));
        if (step != .slot_freed) return;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch @panic("cannot spawn a thread");
        common.waitUntil(&self.registered, isSet) catch {};
    }
};

// releaseSubmitter freed the slot and then hid its queue from the workers,
// also when another thread owned it by then: they never took its tasks.
test "ENG-8294: a slot that is registered again during its release works" {
    var config = common.oneWorkerConfig();
    config.max_submitter_queues = 1;
    config.submitter_queue_capacity = 64;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();
    const slot = try pool.registerSubmitter();
    var next = NextOwner{ .pool = &pool };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&next), .run = NextOwner.hook });
    pool.releaseSubmitter(slot);
    pool.setStepHookForTesting(null);
    next.released.store(true, .release);
    const all_ran = common.waitUntil(&next.hit, struct {
        fn all(hit: *std.atomic.Value(u32)) bool {
            return hit.load(.acquire) == 8;
        }
    }.all);
    next.leave.store(true, .release);
    if (next.thread) |thread| thread.join();
    try all_ran;
}

// A steal that loses a race returns nothing, also from a queue that is not
// empty. releaseSubmitter took that for empty and left the rest behind.
test "ENG-8294: releaseSubmitter empties the queue while workers take from it" {
    for ([_]thread_pool.QueueKind{ .ring, .chase_lev }) |kind| {
        var config = common.oneWorkerConfig();
        config.max_threads += 3;
        config.min_threads = config.max_threads;
        config.queue_capacity = 256;
        config.queue_kind = kind;
        config.max_submitter_queues = 1;
        config.submitter_queue_capacity = 64;
        var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
        defer pool.deinit();
        var hit = std.atomic.Value(u32).init(0);
        for (0..2_000) |_| {
            var wg: thread_pool.WaitGroup = .{};
            const slot = try pool.registerSubmitter();
            for (0..48) |_| _ = try pool.submit(Bump.task, @ptrCast(&hit), .{ .wait_group = &wg, .backpressure = .block });
            pool.releaseSubmitter(slot);
            common.waitPendingZero(&wg, common.wait_limit_ns) catch |err| {
                // Registering shows the workers the queue again, so that
                // the tasks end before `wg` does.
                _ = try pool.registerSubmitter();
                wg.wait();
                return err;
            };
        }
    }
}

// Defense-in-depth (paired with the validate() ceiling added alongside the
// init fix): values above the bitmap cap surface as a typed error rather than
// being silently clamped. `normalized()` still clamps for the public init
// path, so this only affects callers that invoke `Config.validate` directly.
test "Config.validate rejects max_submitter_queues > 64" {
    try common.skipIfBlockingWorkerRequired();
    const cfg: thread_pool.Config = .{
        .max_threads = 4,
        .min_threads = 4,
        .queue_capacity = 128,
        .max_submitter_queues = 65,
        .submitter_queue_capacity = 64,
    };
    try std.testing.expectError(error.SubmitterCapExceedsBitmap, cfg.validate());
}

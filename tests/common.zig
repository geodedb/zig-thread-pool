const std = @import("std");
const thread_pool = @import("thread_pool");

pub const Counter = struct {
    value: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

/// COMPTIME-ELISION: returns the build-pinned timestamp mode, or `.full`
/// (the ambient default) when the build is unpinned.  Tests that exercise
/// `.disabled`-specific behavior must check this and skip when it returns
/// `.full`; tests that call this function pick up the pinned value so
/// `Core.init` does not reject the runtime config.
pub const default_timestamp_mode: thread_pool.types.TimestampMode = blk: {
    const build_options = @import("thread_pool").build_options;
    break :blk switch (build_options.timestamp_mode) {
        .any => .full,
        .full => .full,
        .disabled => .disabled,
    };
};

/// The build-pinned scheduler variant, or `.work_stealing` when unpinned.
pub const default_scheduler_variant: thread_pool.SchedulerVariant =
    switch (thread_pool.build_options.scheduler_variant) {
        .any, .work_stealing => .work_stealing,
        .global_queue => .global_queue,
        .lane_extension => .lane_extension,
    };

/// COMPTIME-ELISION: returns `true` iff the current build pinned the
/// scheduler variant to something other than `variant`.  Tests that
/// explicitly exercise one variant via `defaultConfig(variant)` should
/// call `try skipIfSchedulerVariantIncompatible(variant)` at the top so
/// pinned-variant builds cleanly skip incompatible scenarios rather than
/// fail with `error.BuildOptionMismatch`.
pub fn skipIfSchedulerVariantIncompatible(variant: thread_pool.SchedulerVariant) !void {
    const build_options = @import("thread_pool").build_options;
    const incompatible = switch (build_options.scheduler_variant) {
        .any => false,
        .global_queue => variant != .global_queue,
        .work_stealing => variant != .work_stealing,
        .lane_extension => variant != .lane_extension,
    };
    if (incompatible) return error.SkipZigTest;
}

/// The scheduler variant for a test that is about something else than the
/// scheduler: the build-pinned one, or `preferred` when unpinned. Skips the
/// test if the pinned variant needs a blocking worker the test does not have.
pub fn variantOr(preferred: thread_pool.SchedulerVariant, blocking_workers: u32) !thread_pool.SchedulerVariant {
    if (thread_pool.build_options.scheduler_variant == .any) return preferred;
    if (blocking_workers == 0) try skipIfBlockingWorkerRequired();
    return default_scheduler_variant;
}

/// For tests whose pool has no blocking worker: a build pinned to
/// `lane_extension` rejects such a config.
pub fn skipIfBlockingWorkerRequired() !void {
    if (default_scheduler_variant == .lane_extension) return error.SkipZigTest;
}

/// One worker for the default lane; a blocking worker comes on top in builds
/// pinned to `lane_extension`, and helps that lane.
pub fn oneWorkerConfig() thread_pool.Config {
    var config = defaultConfig(default_scheduler_variant);
    config.max_threads = 1;
    if (config.scheduler_variant == .lane_extension) {
        config.max_threads = 2;
        config.allow_blocking_lane = true;
        config.blocking_workers = 1;
    }
    config.min_threads = config.max_threads;
    return config;
}

/// How long a test waits for something that has to happen. Only a failing
/// test takes that long, so it is far above what a busy machine needs.
pub const wait_limit_ns: u64 = 30 * std.time.ns_per_s;

/// Polls until `done(context)`; fails with `error.Timeout` after
/// `wait_limit_ns`.
pub fn waitUntil(context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
    const start_ns = thread_pool.clock.nanoTimestamp();
    while (!done(context)) {
        if (thread_pool.clock.nanoTimestamp() - start_ns > wait_limit_ns) return error.Timeout;
        thread_pool.clock.sleep(50 * std.time.ns_per_us);
    }
}

pub fn defaultConfig(variant: thread_pool.SchedulerVariant) thread_pool.Config {
    return .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 512,
        .local_queue_capacity = 64,
        .inject_batch_size = 8,
        .worker_scratch_cap_bytes = 4096,
        .idle_park_after_ns = 100_000,
        .idle_purge_after_ns = 500_000,
        .scheduler_variant = variant,
        .timestamp_mode = default_timestamp_mode,
    };
}

pub fn counterTask(raw_ctx: *anyopaque, runtime: *thread_pool.TaskContext) void {
    _ = runtime;
    const counter: *Counter = @ptrCast(@alignCast(raw_ctx));
    _ = counter.value.fetchAdd(1, .monotonic);
}

pub const ScratchTaskContext = struct {
    counter: *Counter,
    bytes: usize,
};

pub fn scratchTask(raw_ctx: *anyopaque, runtime: *thread_pool.TaskContext) void {
    const ctx: *ScratchTaskContext = @ptrCast(@alignCast(raw_ctx));
    _ = runtime.allocScratch(u8, ctx.bytes) catch {};
    _ = ctx.counter.value.fetchAdd(1, .monotonic);
}

pub const SleepTaskContext = struct {
    counter: *Counter,
    sleep_ns: u64,
};

pub fn sleepTask(raw_ctx: *anyopaque, runtime: *thread_pool.TaskContext) void {
    _ = runtime;
    const ctx: *SleepTaskContext = @ptrCast(@alignCast(raw_ctx));
    thread_pool.clock.sleep(ctx.sleep_ns);
    _ = ctx.counter.value.fetchAdd(1, .monotonic);
}

/// A task that keeps its worker busy until `release` is set. A test sets it
/// in a `defer` right after the declaration: if the test fails first,
/// `ThreadPool.deinit` would wait for the task for ever.
pub const GateTaskContext = struct {
    counter: *Counter,
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

pub fn gateTask(raw_ctx: *anyopaque, runtime: *thread_pool.TaskContext) void {
    _ = runtime;
    const ctx: *GateTaskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.started.store(true, .release);
    while (!ctx.release.load(.acquire)) {
        thread_pool.clock.sleep(100_000);
    }
    _ = ctx.counter.value.fetchAdd(1, .monotonic);
}

pub fn waitGateStarted(gate: *const GateTaskContext) !void {
    try waitUntil(gate, struct {
        fn started(g: *const GateTaskContext) bool {
            return g.started.load(.acquire);
        }
    }.started);
}

/// Submit a gate task and wait until it occupies a worker.
pub fn startGate(
    pool: *thread_pool.ThreadPool,
    gate: *GateTaskContext,
    options: thread_pool.SubmitOptions,
) !void {
    _ = try pool.submit(gateTask, @ptrCast(gate), options);
    try waitGateStarted(gate);
}

/// Waits until `wg` has no pending tasks by polling `pendingCount()`, and
/// fails with `error.WaitGroupDeadline` after `timeout_ns`. Unlike
/// `wg.wait()`, a task the pool loses fails the test fast instead of
/// hanging it. The poll sleeps rather than spins so it never competes for
/// CPU with the workers it waits on.
///
/// It ends with `wg.wait()`: at `pendingCount() == 0` a worker can still be
/// inside `WaitGroup.done()`, and only `wait` takes the mutex and so waits
/// for it. After a success the caller may reuse the memory of `wg`; after
/// an error only once the pool's workers are joined.
pub fn waitPendingZero(wg: *thread_pool.WaitGroup, timeout_ns: i96) !void {
    const start_ns = thread_pool.clock.nanoTimestamp();
    while (wg.pendingCount() != 0) {
        if (thread_pool.clock.nanoTimestamp() - start_ns > timeout_ns) {
            std.debug.print("wait group still has {d} pending task(s) after {d} ms\n", .{
                wg.pendingCount(),
                @divTrunc(timeout_ns, std.time.ns_per_ms),
            });
            return error.WaitGroupDeadline;
        }
        thread_pool.clock.sleep(50 * std.time.ns_per_us);
    }
    wg.wait();
}

pub const RecursiveContext = struct {
    pool: *thread_pool.ThreadPool,
    counter: *Counter,
    wait_group: *thread_pool.WaitGroup,
    child_count: usize,
};

pub fn recursiveTask(raw_ctx: *anyopaque, runtime: *thread_pool.TaskContext) void {
    _ = runtime;
    const ctx: *RecursiveContext = @ptrCast(@alignCast(raw_ctx));
    _ = ctx.counter.value.fetchAdd(1, .monotonic);
    for (0..ctx.child_count) |_| {
        _ = ctx.pool.submit(counterTask, @ptrCast(ctx.counter), .{ .wait_group = ctx.wait_group }) catch {};
    }
}

pub const ProducerContext = struct {
    pool: *thread_pool.ThreadPool,
    counter: *Counter,
    wait_group: *thread_pool.WaitGroup,
    task_count: usize,
};

pub fn producerMain(ctx: *ProducerContext) void {
    var i: usize = 0;
    while (i < ctx.task_count) : (i += 1) {
        _ = ctx.pool.submit(counterTask, @ptrCast(ctx.counter), .{ .wait_group = ctx.wait_group }) catch |err| switch (err) {
            error.ShutdownInProgress => return,
            else => return,
        };
    }
}

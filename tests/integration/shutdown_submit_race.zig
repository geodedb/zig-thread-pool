//! ENG-8279 regression: a task accepted while another thread shuts the pool
//! down must still run or be cancelled, so its wait group reaches zero.
//!
//! `submit` and `submitBatch` checked the pool state, pushed, and only then
//! counted the tasks as queued. A `shutdown` between the check and the count
//! saw nothing queued and nothing active, and stopped the workers. The tasks
//! stayed in a queue nobody reads, the submit reported success, and
//! `WaitGroup.wait` never returned.
//!
//! The deterministic tests run `shutdown` inside that window through
//! `setStepHookForTesting`, on the submitting thread itself: it is the
//! interleaving "submitter preempted, shutdown runs". A correct shutdown
//! cannot finish there, because it has to wait for the submit in progress,
//! so it returns `error.Timeout`. Every wait is bounded: a stranded task
//! fails the test instead of hanging it.

const std = @import("std");
const thread_pool = @import("thread_pool");
const common = @import("../common.zig");

const Step = thread_pool.ThreadPool.StepHookForTesting.Step;

const wait_limit_ns: u64 = 10 * std.time.ns_per_s;
const hook_shutdown_limit_ns: u64 = 30 * std.time.ns_per_ms;

fn nowNs() u64 {
    return @intCast(thread_pool.clock.nanoTimestamp());
}

/// Shuts `pool` down when the submitting thread is about to push task
/// number `at` (0-based).
const ShutdownBeforePush = struct {
    pool: *thread_pool.ThreadPool,
    mode: thread_pool.ShutdownMode,
    at: usize,
    pushes: usize = 0,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        if (step != .before_push) return;
        const self: *ShutdownBeforePush = @ptrCast(@alignCast(raw_ctx));
        defer self.pushes += 1;
        if (self.pushes != self.at) return;
        self.pool.shutdown(self.mode, hook_shutdown_limit_ns) catch |err| switch (err) {
            error.Timeout => {}, // it waits for this thread's submit
        };
    }
};

const Submitter = enum { submit, submit_batch };

fn expectNoStrandedTask(
    variant: thread_pool.SchedulerVariant,
    lane: thread_pool.TaskLane,
    mode: thread_pool.ShutdownMode,
    submitter: Submitter,
) !void {
    try common.skipIfSchedulerVariantIncompatible(variant);
    var config = common.defaultConfig(variant);
    if (lane == .blocking) {
        config.allow_blocking_lane = true;
        config.blocking_workers = 1;
    }
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var tasks: [16]thread_pool.BatchTask = undefined;
    for (&tasks) |*task| task.* = .{ .task_fn = common.counterTask, .ctx = @ptrCast(&counter) };
    const options: thread_pool.SubmitOptions = .{ .wait_group = &wg, .lane = lane };

    var hook = ShutdownBeforePush{
        .pool = &pool,
        .mode = mode,
        .at = if (submitter == .submit) 0 else 4,
    };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = ShutdownBeforePush.run });
    defer pool.setStepHookForTesting(null);

    const accepted: u64 = switch (submitter) {
        .submit => blk: {
            _ = try pool.submit(common.counterTask, @ptrCast(&counter), options);
            break :blk 1;
        },
        .submit_batch => (try pool.submitBatch(&tasks, options)).submitted,
    };
    try std.testing.expectEqual(@as(u64, hook.at + 1), accepted);

    // Joins the workers; they leave only once nothing is queued.
    try pool.shutdown(.drain, wait_limit_ns);

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u32, 0), wg.pendingCount());
    try std.testing.expectEqual(@as(u64, 0), stats.queue_depth_current);
    try std.testing.expectEqual(accepted, stats.submitted);
    try std.testing.expectEqual(accepted, counter.value.load(.acquire) + stats.cancelled);
    if (mode == .drain) try std.testing.expectEqual(accepted, counter.value.load(.acquire));
}

test "ENG-8279: shutdown during submit strands no task" {
    for ([_]thread_pool.ShutdownMode{ .drain, .cancel_pending }) |mode| {
        try expectNoStrandedTask(.work_stealing, .default, mode, .submit);
        try expectNoStrandedTask(.lane_extension, .blocking, mode, .submit);
    }
}

test "ENG-8279: shutdown during submit strands no task (global_queue)" {
    for ([_]thread_pool.ShutdownMode{ .drain, .cancel_pending }) |mode| {
        try expectNoStrandedTask(.global_queue, .default, mode, .submit);
    }
}

test "ENG-8279: shutdown during submitBatch strands no task" {
    for ([_]thread_pool.ShutdownMode{ .drain, .cancel_pending }) |mode| {
        try expectNoStrandedTask(.work_stealing, .default, mode, .submit_batch);
        try expectNoStrandedTask(.lane_extension, .blocking, mode, .submit_batch);
    }
}

test "ENG-8279: shutdown during submitBatch strands no task (global_queue)" {
    for ([_]thread_pool.ShutdownMode{ .drain, .cancel_pending }) |mode| {
        try expectNoStrandedTask(.global_queue, .default, mode, .submit_batch);
    }
}

/// Wait until every worker is inside its park section (`parks` counts
/// entries, `wakeups` exits).
fn waitAllParked(pool: *thread_pool.ThreadPool, workers: usize) !void {
    const deadline = nowNs() + wait_limit_ns;
    while (true) {
        const stats = pool.statsSnapshot();
        var parked: usize = 0;
        for (stats.worker_stats[0..workers]) |ws| {
            if (ws.parks == ws.wakeups + 1) parked += 1;
        }
        if (parked == workers) return;
        if (nowNs() >= deadline) return error.Timeout;
        thread_pool.clock.sleep(100 * std.time.ns_per_us);
    }
}

const BatchThread = struct {
    pool: *thread_pool.ThreadPool,
    tasks: []const thread_pool.BatchTask,
    wg: *thread_pool.WaitGroup,
    accepted: usize = 0,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *BatchThread) void {
        defer self.returned.store(true, .release);
        const result = self.pool.submitBatch(self.tasks, .{ .wait_group = self.wg }) catch return;
        self.accepted = result.submitted;
    }
};

// No hook: a second thread shuts the pool down as soon as the wait group
// shows that the batch has begun. Depends on timing; without the fix it
// failed in most runs, not in all.
test "ENG-8279: shutdown from another thread while a batch is pushed" {
    try common.skipIfBlockingWorkerRequired();
    const batch_len = 8192;
    const tasks = try std.testing.allocator.alloc(thread_pool.BatchTask, batch_len);
    defer std.testing.allocator.free(tasks);

    for (0..20) |round| {
        var config = common.defaultConfig(common.default_scheduler_variant);
        config.queue_capacity = batch_len;
        // Parked workers, so that none takes a task before the shutdown: a
        // task claimed before it was counted wrapped the counter below zero,
        // and that kept `shutdown` waiting by accident.
        config.idle_park_after_ns = std.time.ns_per_s;
        var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
        defer pool.deinit();

        var counter = common.Counter{};
        for (tasks) |*task| task.* = .{ .task_fn = common.counterTask, .ctx = @ptrCast(&counter) };
        var wg = pool.waitGroup();
        try waitAllParked(&pool, config.max_threads);
        var submitter = BatchThread{ .pool = &pool, .tasks = tasks, .wg = &wg };
        const thread = try std.Thread.spawn(.{}, BatchThread.run, .{&submitter});

        const deadline = nowNs() + wait_limit_ns;
        while (wg.pendingCount() == 0 and !submitter.returned.load(.acquire) and nowNs() < deadline)
            std.atomic.spinLoopHint();
        const mode: thread_pool.ShutdownMode = if (round % 2 == 0) .drain else .cancel_pending;
        const shutdown_result = pool.shutdown(mode, wait_limit_ns);
        thread.join();
        try shutdown_result;

        const stats = pool.statsSnapshot();
        try std.testing.expectEqual(@as(u32, 0), wg.pendingCount());
        try std.testing.expectEqual(@as(u64, submitter.accepted), stats.submitted);
        try std.testing.expectEqual(@as(u64, submitter.accepted), counter.value.load(.acquire) + stats.cancelled);
    }
}

/// Reads the statistics once a worker ran the first task of a batch that
/// has not counted its tasks yet.
const SnapshotMidBatch = struct {
    pool: *thread_pool.ThreadPool,
    counter: *common.Counter,
    pushes: usize = 0,
    ran: bool = false,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        if (step != .before_push) return;
        const self: *SnapshotMidBatch = @ptrCast(@alignCast(raw_ctx));
        defer self.pushes += 1;
        if (self.pushes != 1) return;
        const deadline = nowNs() + wait_limit_ns;
        while (self.counter.value.load(.acquire) == 0) {
            if (nowNs() >= deadline) return;
            thread_pool.clock.sleep(50 * std.time.ns_per_us);
        }
        _ = self.pool.statsSnapshot();
        self.ran = true;
    }
};

// The default lane's counter is below zero then. Adding the blocking lane's
// overflowed, a panic in Debug and ReleaseSafe.
test "ENG-8279: statistics during a batch with a queued blocking task" {
    try common.skipIfSchedulerVariantIncompatible(.lane_extension);
    var config = common.defaultConfig(.lane_extension);
    config.allow_blocking_lane = true;
    config.blocking_workers = 1;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();

    var gate_counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &gate_counter };
    defer gate.release.store(true, .release);
    try common.startGate(&pool, &gate, .{ .lane = .blocking });
    // Stays queued: the only blocking worker holds the gate.
    _ = try pool.submit(common.counterTask, @ptrCast(&gate_counter), .{ .lane = .blocking });

    var counter = common.Counter{};
    var hook = SnapshotMidBatch{ .pool = &pool, .counter = &counter };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = SnapshotMidBatch.run });
    defer pool.setStepHookForTesting(null);
    const tasks = [_]thread_pool.BatchTask{.{ .task_fn = common.counterTask, .ctx = @ptrCast(&counter) }} ** 2;
    const result = try pool.submitBatch(&tasks, .{});
    try std.testing.expectEqual(@as(usize, 2), result.submitted);
    try std.testing.expect(hook.ran);
}

/// `shutdown` on a thread of its own, for the hooks of a submit it has to
/// wait for. `start` returns once the pool refuses submits.
const Stopper = struct {
    pool: *thread_pool.ThreadPool,
    mode: thread_pool.ShutdownMode = .drain,
    timed_out: bool = false,
    thread: ?std.Thread = null,

    fn run(self: *Stopper) void {
        self.pool.shutdown(self.mode, wait_limit_ns) catch {
            self.timed_out = true;
        };
    }

    fn start(self: *Stopper) void {
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch @panic("cannot spawn a thread");
        while (self.pool.core.state.load(.acquire) == .running) std.Thread.yield() catch {};
    }

    /// False if `shutdown` was never started or did not finish in time.
    fn join(self: *Stopper) bool {
        const thread = self.thread orelse return false;
        thread.join();
        self.thread = null;
        return !self.timed_out;
    }
};

fn expectNothingLeft(pool: *thread_pool.ThreadPool, wg: *thread_pool.WaitGroup) !void {
    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u32, 0), wg.pendingCount());
    // The statistics show a counter below zero as zero.
    const counters = &pool.core.counters;
    try std.testing.expectEqual(@as(u64, 0), counters.queued_tasks.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), counters.queued_tasks_blocking.load(.acquire));
    try std.testing.expectEqual(stats.submitted, stats.completed + stats.cancelled);
}

/// A complete `shutdown` between a submit's state check and its count.
const ShutdownBeforeCount = struct {
    pool: *thread_pool.ThreadPool,
    mode: thread_pool.ShutdownMode,
    limit_ns: u64 = wait_limit_ns,
    result: ?thread_pool.ShutdownError!void = null,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        const self: *ShutdownBeforeCount = @ptrCast(@alignCast(raw_ctx));
        if (step != .before_count or self.result != null) return;
        self.result = self.pool.shutdown(self.mode, self.limit_ns);
    }
};

fn expectRefused(
    mode: thread_pool.ShutdownMode,
    lane: thread_pool.TaskLane,
    waitable: bool,
    registered: bool,
) !void {
    const variant: thread_pool.SchedulerVariant =
        if (lane == .blocking) .lane_extension else common.default_scheduler_variant;
    var config = common.defaultConfig(variant);
    config.max_submitter_queues = 1;
    if (variant == .lane_extension) {
        config.allow_blocking_lane = true;
        config.blocking_workers = 1;
    }
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();
    const slot = if (registered) try pool.registerSubmitter() else null;
    defer if (slot) |s| pool.releaseSubmitter(s);

    var hook = ShutdownBeforeCount{ .pool = &pool, .mode = mode };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = ShutdownBeforeCount.run });
    defer pool.setStepHookForTesting(null);
    var wg: thread_pool.WaitGroup = .{};
    var counter = common.Counter{};
    try std.testing.expectError(error.ShutdownInProgress, pool.submit(common.counterTask, @ptrCast(&counter), .{
        .wait_group = &wg,
        .waitable = waitable,
        .lane = lane,
    }));
    try hook.result.?;
    try std.testing.expectEqual(@as(u64, 0), counter.value.load(.acquire));
    try expectNothingLeft(&pool, &wg);
}

// The workers are gone when `submit` counts its task, so it has to take the
// task back itself.
test "ENG-8279: submit refuses a task after a shutdown it did not see" {
    const blocking_lane = switch (thread_pool.build_options.scheduler_variant) {
        .any, .lane_extension => true,
        .global_queue, .work_stealing => false,
    };
    for ([_]thread_pool.ShutdownMode{ .drain, .cancel_pending }) |mode| {
        for ([_]thread_pool.TaskLane{ .default, .blocking }) |lane| {
            if (lane == .blocking and !blocking_lane) continue;
            for ([_]bool{ false, true }) |waitable| {
                for ([_]bool{ false, true }) |registered| {
                    try expectRefused(mode, lane, waitable, registered);
                }
            }
        }
    }
}

test "ENG-8279: submit refuses a task after a shutdown that timed out" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var gate_counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &gate_counter };
    defer gate.release.store(true, .release);
    try common.startGate(&pool, &gate, .{});

    var hook = ShutdownBeforeCount{ .pool = &pool, .mode = .drain, .limit_ns = std.time.ns_per_ms };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = ShutdownBeforeCount.run });
    defer pool.setStepHookForTesting(null);
    var wg: thread_pool.WaitGroup = .{};
    var counter = common.Counter{};
    try std.testing.expectError(
        error.ShutdownInProgress,
        pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg }),
    );
    try std.testing.expectError(error.Timeout, hook.result.?);
    try std.testing.expectEqual(@as(u32, 0), wg.pendingCount());
}

/// Before a batch counts its tasks: queues and counts another task behind
/// them, starts a shutdown, and lets the workers take everything.
const HideCountedTask = struct {
    pool: *thread_pool.ThreadPool,
    stopper: Stopper,
    gate: *common.GateTaskContext,
    counter: *common.Counter,
    wg: *thread_pool.WaitGroup,
    entered: bool = false,
    submit_failed: bool = false,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        const self: *HideCountedTask = @ptrCast(@alignCast(raw_ctx));
        if (step != .before_count or self.entered) return;
        self.entered = true;
        _ = self.pool.submit(common.counterTask, @ptrCast(self.counter), .{ .wait_group = self.wg }) catch {
            self.submit_failed = true;
        };
        self.stopper.start();
        self.gate.release.store(true, .release);
        const deadline = nowNs() + wait_limit_ns;
        while (self.wg.pendingCount() != 0 and nowNs() < deadline) thread_pool.clock.sleep(50 * std.time.ns_per_us);
    }
};

// The batch's task takes the counter below zero, and the counted task
// behind it brings it back to 0, while that task is still queued.
test "ENG-8279: shutdown sees a task that an uncounted batch hides" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var gate_counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &gate_counter };
    defer gate.release.store(true, .release);
    try common.startGate(&pool, &gate, .{});

    var wg: thread_pool.WaitGroup = .{};
    var counter = common.Counter{};
    var hook = HideCountedTask{
        .pool = &pool,
        .stopper = .{ .pool = &pool },
        .gate = &gate,
        .counter = &counter,
        .wg = &wg,
    };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = HideCountedTask.run });
    defer pool.setStepHookForTesting(null);
    const tasks = [_]thread_pool.BatchTask{.{ .task_fn = common.counterTask, .ctx = @ptrCast(&counter) }};
    const result = try pool.submitBatch(&tasks, .{ .wait_group = &wg });

    try std.testing.expect(hook.stopper.join());
    try std.testing.expect(!hook.submit_failed);
    try std.testing.expectEqual(@as(usize, 1), result.submitted);
    try std.testing.expectEqual(@as(u64, 2), counter.value.load(.acquire));
    try expectNothingLeft(&pool, &wg);
}

/// A task that submits another one, and is overtaken by a shutdown at `at`.
const SubmittingTask = struct {
    pool: *thread_pool.ThreadPool,
    stopper: Stopper,
    at: Step,
    lane: thread_pool.TaskLane,
    counter: common.Counter = .{},
    wg: thread_pool.WaitGroup = .{},
    err: ?anyerror = null,

    fn hook(raw_ctx: *anyopaque, step: Step) void {
        const self: *SubmittingTask = @ptrCast(@alignCast(raw_ctx));
        if (step == self.at and self.stopper.thread == null) self.stopper.start();
    }

    fn task(raw_ctx: *anyopaque, _: *thread_pool.TaskContext) void {
        const self: *SubmittingTask = @ptrCast(@alignCast(raw_ctx));
        self.pool.setStepHookForTesting(.{ .ctx = raw_ctx, .run = hook });
        defer self.pool.setStepHookForTesting(null);
        _ = self.pool.submit(common.counterTask, @ptrCast(&self.counter), .{
            .wait_group = &self.wg,
            .lane = self.lane,
        }) catch |err| {
            self.err = err;
        };
    }
};

test "ENG-8279: a task that submits during a shutdown has its task run or refused" {
    for ([_]Step{ .before_count, .before_push }) |at| {
        for ([_]thread_pool.TaskLane{ .default, .blocking }) |lane| {
            const config = common.oneWorkerConfig();
            if (lane == .blocking and !config.allow_blocking_lane) continue;
            var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
            defer pool.deinit();
            var parent = SubmittingTask{ .pool = &pool, .stopper = .{ .pool = &pool }, .at = at, .lane = lane };
            const handle = try pool.submit(SubmittingTask.task, @ptrCast(&parent), .{ .waitable = true });
            try pool.wait(handle);
            try std.testing.expect(parent.stopper.join());

            const ran = parent.counter.value.load(.acquire);
            switch (at) {
                .before_count => try std.testing.expectEqual(@as(?anyerror, error.ShutdownInProgress), parent.err),
                else => try std.testing.expectEqual(@as(?anyerror, null), parent.err),
            }
            try std.testing.expectEqual(@as(u64, if (at == .before_count) 0 else 1), ran);
            try expectNothingLeft(&pool, &parent.wg);
        }
    }
}

test "ENG-8279: cancel_pending cancels the queued tasks of a registered submitter" {
    var config = common.oneWorkerConfig();
    config.max_submitter_queues = 1;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();
    const slot = try pool.registerSubmitter();
    defer pool.releaseSubmitter(slot);

    // One gate per worker, so that every other task stays queued.
    var gate_counter = common.Counter{};
    var gates: [2]common.GateTaskContext = @splat(.{ .counter = &gate_counter });
    defer for (&gates) |*gate| gate.release.store(true, .release);
    for (gates[0..config.max_threads]) |*gate| try common.startGate(&pool, gate, .{});

    var counter = common.Counter{};
    var wg: thread_pool.WaitGroup = .{};
    for (0..8) |_| _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    try std.testing.expectError(error.Timeout, pool.shutdown(.cancel_pending, hook_shutdown_limit_ns));
    for (&gates) |*gate| gate.release.store(true, .release);
    try common.waitPendingZero(&wg, wait_limit_ns);

    try std.testing.expectEqual(@as(u64, 0), counter.value.load(.acquire));
    try std.testing.expectEqual(@as(u32, 8), wg.cancelledCount());
}

/// Installs a hook on its worker, which holds the worker right after it
/// claimed the next task.
const ClaimWindow = struct {
    pool: *thread_pool.ThreadPool,
    claimed: std.atomic.Value(bool) = .init(false),
    leave: std.atomic.Value(bool) = .init(false),

    fn install(raw_ctx: *anyopaque, _: *thread_pool.TaskContext) void {
        const self: *ClaimWindow = @ptrCast(@alignCast(raw_ctx));
        self.pool.setStepHookForTesting(.{ .ctx = raw_ctx, .run = hook });
    }

    fn hook(raw_ctx: *anyopaque, step: Step) void {
        const self: *ClaimWindow = @ptrCast(@alignCast(raw_ctx));
        if (step != .after_claim) return;
        self.pool.setStepHookForTesting(null);
        self.claimed.store(true, .release);
        // Bounded: a shutdown that joins this worker cannot set `leave`.
        const deadline = nowNs() + std.time.ns_per_s;
        while (!self.leave.load(.acquire) and nowNs() < deadline) thread_pool.clock.sleep(50 * std.time.ns_per_us);
    }
};

// Between its queue and its start a task was in neither counter. `shutdown`
// took the pool for empty and joined the worker, however long the task ran.
test "ENG-8279: shutdown keeps its timeout while a worker starts a task" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var window = ClaimWindow{ .pool = &pool };
    defer window.leave.store(true, .release);
    var counter = common.Counter{};
    _ = try pool.submit(ClaimWindow.install, @ptrCast(&window), .{});
    const deadline = nowNs() + wait_limit_ns;
    // With a second (blocking) worker the task may miss the hooked one.
    while (!window.claimed.load(.acquire)) {
        if (nowNs() >= deadline) return error.Timeout;
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .backpressure = .block });
        thread_pool.clock.sleep(std.time.ns_per_ms);
    }
    try std.testing.expectError(error.Timeout, pool.shutdown(.cancel_pending, hook_shutdown_limit_ns));
}

test "ENG-8279: a wait group tells cancelled tasks from completed ones" {
    try common.skipIfBlockingWorkerRequired();
    var config = common.defaultConfig(common.default_scheduler_variant);
    config.min_threads = 1;
    config.max_threads = 1;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();

    var gate_counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &gate_counter };
    defer gate.release.store(true, .release); // on failure too, before deinit
    var wg = pool.waitGroup();
    try common.startGate(&pool, &gate, .{ .wait_group = &wg });

    // The only worker is busy, so these stay queued until the shutdown.
    var counter = common.Counter{};
    for (0..8) |_| _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    try std.testing.expectError(error.Timeout, pool.shutdown(.cancel_pending, hook_shutdown_limit_ns));
    gate.release.store(true, .release);
    wg.wait();

    try std.testing.expectEqual(@as(u64, 0), counter.value.load(.acquire));
    try std.testing.expectEqual(@as(u32, 8), wg.cancelledCount());
}

test "ENG-8279: a wait group counts a task cancelled by its token" {
    try common.skipIfBlockingWorkerRequired();
    var pool = try thread_pool.ThreadPool.init(
        std.testing.allocator,
        common.defaultConfig(common.default_scheduler_variant),
    );
    defer pool.deinit();

    var counter = common.Counter{};
    var token = thread_pool.CancellationToken{};
    token.cancel();
    var wg = pool.waitGroup();
    _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg, .cancellation_token = &token });
    wg.wait();

    try std.testing.expectEqual(@as(u64, 1), counter.value.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), wg.cancelledCount());
}

// The submitted counter was raised only after the push, so a shutdown that
// overtook the submit there returned with fewer tasks submitted than run.
const ShutdownAfterPush = struct {
    pool: *thread_pool.ThreadPool,
    result: ?thread_pool.ShutdownError!void = null,
    submitted: u64 = 0,
    finished: u64 = 0,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        const self: *ShutdownAfterPush = @ptrCast(@alignCast(raw_ctx));
        if (step != .after_push or self.result != null) return;
        self.result = self.pool.shutdown(.drain, wait_limit_ns);
        const stats = self.pool.statsSnapshot();
        self.submitted = stats.submitted;
        self.finished = stats.completed + stats.cancelled;
    }
};

test "ENG-8279: a task is counted as submitted before it can run" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var hook = ShutdownAfterPush{ .pool = &pool };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = ShutdownAfterPush.run });
    defer pool.setStepHookForTesting(null);
    var counter = common.Counter{};
    _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{});
    try hook.result.?;
    try std.testing.expectEqual(@as(u64, 1), hook.finished);
    try std.testing.expectEqual(@as(u64, 1), hook.submitted);
}

fn expectFullQueueUncounted(lane: thread_pool.TaskLane) !void {
    var config = common.oneWorkerConfig();
    if (lane == .blocking and !config.allow_blocking_lane) {
        config.scheduler_variant = .lane_extension;
        config.max_threads = 2;
        config.min_threads = 2;
        config.allow_blocking_lane = true;
        config.blocking_workers = 1;
    }
    config.queue_capacity = 64;
    if (lane == .blocking) config.blocking_queue_capacity = 2;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();
    var gate_counter = common.Counter{};
    var gates: [2]common.GateTaskContext = @splat(.{ .counter = &gate_counter });
    defer for (&gates) |*gate| gate.release.store(true, .release);
    // The blocking lane's only worker, or every worker.
    const held: usize = if (lane == .blocking) 1 else config.max_threads;
    for (gates[0..held]) |*gate| try common.startGate(&pool, gate, .{ .lane = lane });

    var counter = common.Counter{};
    var wg: thread_pool.WaitGroup = .{};
    const options: thread_pool.SubmitOptions = .{ .wait_group = &wg, .lane = lane, .backpressure = .return_error };
    var accepted: u64 = 0;
    while (accepted <= config.queue_capacity) : (accepted += 1) {
        _ = pool.submit(common.counterTask, @ptrCast(&counter), options) catch break;
    }
    for (0..3) |_| if (pool.submit(common.counterTask, @ptrCast(&counter), options)) |_|
        return error.QueueNotFull
    else |_| {};
    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(accepted, stats.queue_depth_current);
    try std.testing.expectEqual(accepted + held, stats.submitted);
    try std.testing.expectEqual(accepted, wg.pendingCount());

    for (&gates) |*gate| gate.release.store(true, .release);
    try pool.shutdown(.drain, wait_limit_ns);
    try std.testing.expectEqual(accepted, counter.value.load(.acquire));
    try expectNothingLeft(&pool, &wg);
}

test "ENG-8279: a submit that finds the queue full takes its count back" {
    try expectFullQueueUncounted(.default);
    switch (thread_pool.build_options.scheduler_variant) {
        .any, .lane_extension => try expectFullQueueUncounted(.blocking),
        .global_queue, .work_stealing => {},
    }
}

/// A complete `shutdown` just before a batch announces itself.
const ShutdownBeforeBatch = struct {
    pool: *thread_pool.ThreadPool,
    result: ?thread_pool.ShutdownError!void = null,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        const self: *ShutdownBeforeBatch = @ptrCast(@alignCast(raw_ctx));
        if (step == .before_batch) self.result = self.pool.shutdown(.drain, wait_limit_ns);
    }
};

test "ENG-8279: submitBatch refuses its tasks after a shutdown it did not see" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var hook = ShutdownBeforeBatch{ .pool = &pool };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = ShutdownBeforeBatch.run });
    defer pool.setStepHookForTesting(null);
    var counter = common.Counter{};
    var wg: thread_pool.WaitGroup = .{};
    const tasks: [4]thread_pool.BatchTask = @splat(.{ .task_fn = common.counterTask, .ctx = @ptrCast(&counter) });
    try std.testing.expectError(error.ShutdownInProgress, pool.submitBatch(&tasks, .{ .wait_group = &wg }));
    try hook.result.?;
    try expectNothingLeft(&pool, &wg);
}

/// Lets a whole batch pass between a worker's two reads in
/// `hasQueuedOrPushing`.
const BatchBetweenReads = struct {
    pool: *thread_pool.ThreadPool,
    counter: common.Counter = .{},
    wg: thread_pool.WaitGroup = .{},
    announced: std.atomic.Value(bool) = .init(false),
    go: std.atomic.Value(bool) = .init(false),
    returned: std.atomic.Value(bool) = .init(false),
    submitted: usize = 0,

    /// On the only worker.
    fn install(raw_ctx: *anyopaque, _: *thread_pool.TaskContext) void {
        const self: *BatchBetweenReads = @ptrCast(@alignCast(raw_ctx));
        self.pool.setStepHookForTesting(.{ .ctx = raw_ctx, .run = onWorker });
    }

    fn onWorker(raw_ctx: *anyopaque, step: Step) void {
        const self: *BatchBetweenReads = @ptrCast(@alignCast(raw_ctx));
        if (step != .between_queue_reads or self.returned.load(.acquire)) return;
        self.go.store(true, .release);
        common.waitUntil(&self.returned, isSet) catch {};
    }

    fn onSubmitter(raw_ctx: *anyopaque, step: Step) void {
        const self: *BatchBetweenReads = @ptrCast(@alignCast(raw_ctx));
        if (step != .before_push or self.go.load(.acquire)) return;
        self.announced.store(true, .release);
        common.waitUntil(&self.go, isSet) catch {};
    }

    fn isSet(flag: *std.atomic.Value(bool)) bool {
        return flag.load(.acquire);
    }

    fn submit(self: *BatchBetweenReads) void {
        defer self.returned.store(true, .release);
        self.pool.setStepHookForTesting(.{ .ctx = @ptrCast(self), .run = onSubmitter });
        const tasks: [4]thread_pool.BatchTask = @splat(.{ .task_fn = common.counterTask, .ctx = @ptrCast(&self.counter) });
        // One task is pushed before the shutdown is seen.
        self.submitted = (self.pool.submitBatch(&tasks, .{ .wait_group = &self.wg }) catch return).submitted;
    }
};

// A worker that read the counters first and `batches_in_progress` second
// found both empty and left, with the tasks of the batch queued.
test "ENG-8279: a worker does not miss a batch that ends while it looks" {
    try common.skipIfBlockingWorkerRequired();
    var config = common.oneWorkerConfig();
    config.idle_park_after_ns = std.time.ns_per_ms; // looks at the state soon
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();
    var batch = BatchBetweenReads{ .pool = &pool };
    const handle = try pool.submit(BatchBetweenReads.install, @ptrCast(&batch), .{ .waitable = true });
    try pool.wait(handle);
    const thread = try std.Thread.spawn(.{}, BatchBetweenReads.submit, .{&batch});
    common.waitUntil(&batch.announced, BatchBetweenReads.isSet) catch {};
    const result = pool.shutdown(.drain, wait_limit_ns);
    thread.join();
    try result;
    try std.testing.expectEqual(@as(usize, 1), batch.submitted);
    try std.testing.expectEqual(@as(u64, 1), batch.counter.value.load(.acquire));
    try expectNothingLeft(&pool, &batch.wg);
}

test "ENG-8279: a cancelled task is counted before its wait group is done" {
    const Canceller = struct {
        fn run(wg: *thread_pool.WaitGroup, round: *std.atomic.Value(u32), rounds: u32) void {
            for (1..rounds + 1) |i| {
                while (round.load(.acquire) != i) std.atomic.spinLoopHint();
                wg.doneCancelled();
            }
        }
    };
    const rounds = 20_000;
    var wg: thread_pool.WaitGroup = .{};
    var round: std.atomic.Value(u32) = .init(0);
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{ &wg, &round, rounds });
    var late: u32 = 0;
    for (1..rounds + 1) |i| {
        wg.add(1);
        round.store(@intCast(i), .release);
        while (wg.pendingCount() != 0) std.atomic.spinLoopHint();
        if (wg.cancelledCount() != i) late += 1;
    }
    thread.join();
    try std.testing.expectEqual(@as(u32, 0), late);
}

/// Holds a submit between its count and its push, while the workers find a
/// count but no task.
const StalledSubmit = struct {
    pool: *thread_pool.ThreadPool,
    parks: u64 = 0,
    stalled_ns: u64 = 0,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        const self: *StalledSubmit = @ptrCast(@alignCast(raw_ctx));
        if (step != .before_push or self.stalled_ns != 0) return;
        const before = self.pool.statsSnapshot().parks;
        const start = nowNs();
        // Until the workers wait instead of searching all the time.
        while (nowNs() - start < 50 * std.time.ns_per_ms or
            (self.pool.statsSnapshot().parks == before and nowNs() - start < wait_limit_ns))
        {
            thread_pool.clock.sleep(std.time.ns_per_ms);
        }
        self.parks = self.pool.statsSnapshot().parks - before;
        self.stalled_ns = nowNs() - start;
    }
};

test "ENG-8279: workers wait while a submit is held up before its push" {
    var config = common.oneWorkerConfig();
    config.idle_park_after_ns = 100 * std.time.ns_per_us;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();
    var hook = StalledSubmit{ .pool = &pool };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = StalledSubmit.run });
    defer pool.setStepHookForTesting(null);
    var counter = common.Counter{};
    var wg: thread_pool.WaitGroup = .{};
    _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    try common.waitPendingZero(&wg, wait_limit_ns);
    // Every park lasts at least 50 us, so there cannot be more than this.
    try std.testing.expect(hook.parks > 0);
    const most = config.max_threads * (hook.stalled_ns / (50 * std.time.ns_per_us) + 1);
    if (hook.parks > most) {
        std.debug.print("{d} parks in {d} us\n", .{ hook.parks, hook.stalled_ns / std.time.ns_per_us });
        return error.WorkersSpin;
    }
}

/// Counts a task while the workers already ran the uncounted tasks of a
/// batch, so that the lane's counter is below zero.
const CountBelowZero = struct {
    pool: *thread_pool.ThreadPool,
    counter: *common.Counter,
    depth: ?u64 = null,

    fn run(raw_ctx: *anyopaque, step: Step) void {
        const self: *CountBelowZero = @ptrCast(@alignCast(raw_ctx));
        if (step != .before_count or self.depth != null) return;
        common.waitUntil(self.counter, struct {
            fn ran(c: *common.Counter) bool {
                return c.value.load(.acquire) == 4;
            }
        }.ran) catch {};
        self.depth = self.pool.statsSnapshot().queue_depth_current;
        _ = self.pool.submit(common.counterTask, @ptrCast(self.counter), .{}) catch {};
    }
};

test "ENG-8295: the queue depth stays right while a batch is uncounted" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var counter = common.Counter{};
    var hook = CountBelowZero{ .pool = &pool, .counter = &counter };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = CountBelowZero.run });
    defer pool.setStepHookForTesting(null);
    const tasks: [4]thread_pool.BatchTask = @splat(.{ .task_fn = common.counterTask, .ctx = @ptrCast(&counter) });
    _ = try pool.submitBatch(&tasks, .{});
    try pool.shutdown(.drain, wait_limit_ns);
    try std.testing.expectEqual(@as(?u64, 0), hook.depth);
    try std.testing.expect(pool.statsSnapshot().queue_depth_peak <= 5);
}

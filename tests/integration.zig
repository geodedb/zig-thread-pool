const std = @import("std");
const thread_pool = @import("thread_pool");
const common = @import("common.zig");

// F-001 regression test: cross-pool TLS index scoping
comptime {
    _ = @import("integration/two_pool_cross_submit.zig");
}

// F-002 regression test: spawn-aware errdefer in Core.init
comptime {
    _ = @import("integration/spawn_failure.zig");
}

// F-005 regression test: idempotent and bounds-checked releaseSubmitter
comptime {
    _ = @import("integration/submitter_lifecycle.zig");
}

// SONNY-6479 regression test: queued work wakes a parked worker
comptime {
    _ = @import("integration/parked_worker_wake.zig");
}

// SONNY-6593 regression test: an allocation failure in init leaks nothing
comptime {
    _ = @import("integration/allocate_storage_failure.zig");
}

// ENG-8279 regression test: shutdown racing a submit strands no task
comptime {
    _ = @import("integration/shutdown_submit_race.zig");
}

// ENG-8279 regression test: a batch larger than the local queue loses no task
comptime {
    _ = @import("integration/small_local_queue.zig");
}

// ENG-8295 regression test: several shutdowns of one pool
comptime {
    _ = @import("integration/repeated_shutdown.zig");
}

fn overflowSpawned(pool: *thread_pool.ThreadPool) bool {
    return pool.statsSnapshot().overflow_spawns >= 1;
}

test "multi-producer contention completes all tasks on work stealing scheduler" {
    try common.skipIfSchedulerVariantIncompatible(.work_stealing);
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 1024,
        .local_queue_capacity = 128,
        .inject_batch_size = 16,
        .scheduler_variant = .work_stealing,
        .worker_scratch_cap_bytes = 4096,
        .idle_park_after_ns = 100_000,
        .idle_purge_after_ns = 500_000,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    const producers = [_]common.ProducerContext{
        .{ .pool = &pool, .counter = &counter, .wait_group = &wg, .task_count = 128 },
        .{ .pool = &pool, .counter = &counter, .wait_group = &wg, .task_count = 128 },
        .{ .pool = &pool, .counter = &counter, .wait_group = &wg, .task_count = 128 },
        .{ .pool = &pool, .counter = &counter, .wait_group = &wg, .task_count = 128 },
    };
    var producer_state = producers;
    var threads: [producer_state.len]std.Thread = undefined;
    for (&threads, &producer_state) |*thread, *producer| {
        thread.* = try std.Thread.spawn(.{}, common.producerMain, .{producer});
    }
    for (threads) |thread| thread.join();
    wg.wait();

    try std.testing.expectEqual(@as(u64, 512), counter.value.load(.acquire));
}

test "batch submission with wait group completes" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, common.defaultConfig(try common.variantOr(.global_queue, 0)));
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var tasks: [32]thread_pool.BatchTask = undefined;
    for (&tasks) |*task| {
        task.* = .{
            .task_fn = common.counterTask,
            .ctx = @ptrCast(&counter),
        };
    }
    const result = try pool.submitBatch(&tasks, .{ .wait_group = &wg });
    try std.testing.expectEqual(@as(usize, 32), result.submitted);
    wg.wait();

    try std.testing.expectEqual(@as(u64, 32), counter.value.load(.acquire));
}

test "blocking tasks do not wedge the pool" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 128,
        .local_queue_capacity = 32,
        .scheduler_variant = try common.variantOr(.work_stealing, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .worker_scratch_cap_bytes = 1024,
        .idle_park_after_ns = 100_000,
        .idle_purge_after_ns = 500_000,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 200_000 };
    for (0..6) |_| {
        _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{ .wait_group = &wg, .lane = .blocking });
    }
    for (0..32) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }
    wg.wait();

    try std.testing.expectEqual(@as(u64, 38), counter.value.load(.acquire));
}

test "blocking lane rejected when allow_blocking_lane is false" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 16,
        .local_queue_capacity = 8,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var counter = common.Counter{};
    const result = pool.submit(common.counterTask, @ptrCast(&counter), .{ .lane = .blocking });
    try std.testing.expectError(error.BlockingLaneDisabled, result);
}

test "default-lane submissions unaffected by blocking_workers = 0" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 128,
        .local_queue_capacity = 32,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    for (0..64) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }
    wg.wait();
    try std.testing.expectEqual(@as(u64, 64), counter.value.load(.acquire));
}

test "blocking worker isolates CPU pool from stalled blocking task" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 128,
        .local_queue_capacity = 32,
        .scheduler_variant = try common.variantOr(.work_stealing, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};

    // One blocking task that sleeps 200ms — would hog a worker if no isolation.
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 200 * std.time.ns_per_ms };
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{ .wait_group = &wg, .lane = .blocking });

    // 100 CPU tasks that should all complete well before the blocking task.
    for (0..100) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }

    wg.wait();
    try std.testing.expectEqual(@as(u64, 101), counter.value.load(.acquire));
}

test "lane_extension variant accepted with blocking_workers > 0" {
    try common.skipIfSchedulerVariantIncompatible(.lane_extension);
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = .lane_extension,
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 100_000 };
    for (0..4) |_| {
        _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{ .wait_group = &wg, .lane = .blocking });
    }
    for (0..16) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }
    wg.wait();
    try std.testing.expectEqual(@as(u64, 20), counter.value.load(.acquire));
}

test "blocking_backpressure config forces return_error on full blocking queue" {
    // Slice L2: Config.blocking_backpressure overrides caller's SubmitOptions.backpressure.
    // One blocking worker sleeps, filling the tiny blocking queue; the next
    // blocking submit is asked to .block but must see return_error per config.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .blocking_queue_capacity = 2,
        .blocking_backpressure = .return_error,
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &counter };
    defer gate.release.store(true, .release);
    // Long sleep so the blocking worker stays occupied while we fill the queue.
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 100 * std.time.ns_per_ms };

    // Deterministically occupy the blocking worker, then fill the queue.
    _ = try pool.submit(common.gateTask, @ptrCast(&gate), .{ .wait_group = &wg, .lane = .blocking });
    try common.waitGateStarted(&gate);
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{
        .wait_group = &wg,
        .lane = .blocking,
        .backpressure = .return_error,
    });
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{
        .wait_group = &wg,
        .lane = .blocking,
        .backpressure = .return_error,
    });

    // The caller asks to .block, but blocking_backpressure = .return_error
    // forces QueueFull.
    const result = pool.submit(
        common.sleepTask,
        @ptrCast(&sleeper),
        .{ .wait_group = &wg, .lane = .blocking, .backpressure = .block },
    );
    try std.testing.expectError(error.QueueFull, result);

    gate.release.store(true, .release);
    wg.wait();
}

test "full blocking queue does not block default-lane submitters" {
    // Slice L2 cross-lane isolation: a full blocking queue with .block policy
    // must not serialize default-lane submitters on shared mutex/cond.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 128,
        .local_queue_capacity = 32,
        .scheduler_variant = try common.variantOr(.work_stealing, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .blocking_queue_capacity = 2,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &counter };
    defer gate.release.store(true, .release);
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 50 * std.time.ns_per_ms };

    // Saturate the blocking lane deterministically: 1 gated task in flight +
    // 2 queued.
    _ = try pool.submit(common.gateTask, @ptrCast(&gate), .{ .wait_group = &wg, .lane = .blocking });
    try common.waitGateStarted(&gate);
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{
        .wait_group = &wg,
        .lane = .blocking,
        .backpressure = .return_error,
    });
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{
        .wait_group = &wg,
        .lane = .blocking,
        .backpressure = .return_error,
    });

    // Default-lane submits get through and their tasks finish while the gate
    // keeps the blocking lane full. The timeout only turns a hang into a
    // failure.
    var default_wg = pool.waitGroup();
    for (0..64) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{
            .wait_group = &default_wg,
            .backpressure = .block_with_timeout,
            .timeout_ns = common.wait_limit_ns,
        });
    }
    try common.waitPendingZero(&default_wg, common.wait_limit_ns);

    gate.release.store(true, .release);
    wg.wait();
    // 3 blocking + 64 default = 67 tasks.
    try std.testing.expectEqual(@as(u64, 67), counter.value.load(.acquire));
}

test "blocking_queue_capacity sized independently of queue_capacity" {
    // Slice L2: blocking_queue_capacity is honored; default-queue capacity
    // stays large enough to absorb many default-lane submits.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 4,
        .max_threads = 4,
        .queue_capacity = 512,
        .local_queue_capacity = 64,
        .scheduler_variant = try common.variantOr(.work_stealing, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .blocking_queue_capacity = 4,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &counter };
    defer gate.release.store(true, .release);
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 100 * std.time.ns_per_ms };

    // 1 gated task in flight + 4 queued = 5 accepted. The 6th must fail.
    _ = try pool.submit(common.gateTask, @ptrCast(&gate), .{ .wait_group = &wg, .lane = .blocking });
    try common.waitGateStarted(&gate);
    for (0..4) |_| {
        _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{
            .wait_group = &wg,
            .lane = .blocking,
            .backpressure = .return_error,
        });
    }
    const overflow = pool.submit(
        common.sleepTask,
        @ptrCast(&sleeper),
        .{ .wait_group = &wg, .lane = .blocking, .backpressure = .return_error },
    );
    try std.testing.expectError(error.QueueFull, overflow);

    // Default lane (capacity 512) still accepts plenty.
    for (0..256) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }
    gate.release.store(true, .release);
    wg.wait();
    // 5 blocking sleepers + 256 default counters = 261.
    try std.testing.expectEqual(@as(u64, 261), counter.value.load(.acquire));
}
test "blocking worker rebalances to default lane when blocking_inject is empty" {
    // Slice L3: the blocking worker always helps the default lane when its own
    // lane is idle. With a single default worker swamped by many default tasks,
    // an idle blocking worker must pick up and execute default work.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 1024,
        .local_queue_capacity = 64,
        .scheduler_variant = try common.variantOr(.lane_extension, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    // Submit only default-lane work. No blocking submissions — the blocking
    // worker has no own-lane work and must rebalance to the default lane to
    // finish the batch.
    for (0..512) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }
    wg.wait();
    try std.testing.expectEqual(@as(u64, 512), counter.value.load(.acquire));
}

test "cpu_helps_blocking opt-in lets default workers drain blocking lane" {
    // Slice L3: with cpu_helps_blocking = true, a default worker will fall back
    // to the blocking lane after finding its own lane empty. A gate keeps the
    // only blocking worker busy, so fast blocking tasks can finish only on
    // default workers.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 3,
        .max_threads = 3,
        .queue_capacity = 1024,
        .blocking_queue_capacity = 256,
        .local_queue_capacity = 64,
        .scheduler_variant = try common.variantOr(.lane_extension, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        .cpu_helps_blocking = true,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};

    // Occupy the blocking worker. A default worker may take the gate instead;
    // then the blocking worker and the other default worker drain the lane.
    var gate = common.GateTaskContext{ .counter = &counter };
    defer gate.release.store(true, .release);
    _ = try pool.submit(common.gateTask, @ptrCast(&gate), .{ .wait_group = &wg, .lane = .blocking });
    try common.waitGateStarted(&gate);

    var fast_wg = pool.waitGroup();
    for (0..128) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &fast_wg, .lane = .blocking });
    }
    try common.waitPendingZero(&fast_wg, common.wait_limit_ns);

    gate.release.store(true, .release);
    wg.wait();
    try std.testing.expectEqual(@as(u64, 129), counter.value.load(.acquire));
}

test "watchdog detects stalled default-lane task" {
    // Slice L4a: with watchdog_interval_ns > 0 and blocking_promotion_timeout_ns
    // shorter than a deliberately-wedged task, the watchdog must observe the
    // stall and increment counters.watchdog_stalls_detected at least once.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .watchdog_interval_ns = 5 * std.time.ns_per_ms,
        .blocking_promotion_timeout_ns = 10 * std.time.ns_per_ms,
        .max_overflow_workers = 1,
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    // The task runs until the watchdog has seen it stall.
    var gate = common.GateTaskContext{ .counter = &counter };
    defer gate.release.store(true, .release);
    _ = try pool.submit(common.gateTask, @ptrCast(&gate), .{ .wait_group = &wg });
    try common.waitUntil(&pool, struct {
        fn stallSeen(p: *thread_pool.ThreadPool) bool {
            return p.statsSnapshot().watchdog_stalls_detected >= 1;
        }
    }.stallSeen);

    gate.release.store(true, .release);
    wg.wait();
}

test "watchdog disabled produces zero stall counts" {
    // Slice L4a: with watchdog_interval_ns = 0 (default), no watchdog thread
    // is spawned and the stall counter stays at zero regardless of task
    // duration. Guards the no-effect invariant.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 50 * std.time.ns_per_ms };
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{ .wait_group = &wg });
    wg.wait();

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u64, 0), stats.watchdog_stalls_detected);
}

test "default workers ignore blocking lane without cpu_helps_blocking" {
    // Slice L3: with cpu_helps_blocking = false (default), default workers must
    // NOT touch the blocking lane. Verify that with the blocking worker wedged
    // on a long task, queued blocking tasks wait for the blocking worker to
    // free up rather than being picked up by default workers.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 3,
        .max_threads = 3,
        .queue_capacity = 1024,
        .blocking_queue_capacity = 64,
        .local_queue_capacity = 64,
        .scheduler_variant = try common.variantOr(.lane_extension, 1),
        .allow_blocking_lane = true,
        .blocking_workers = 1,
        // cpu_helps_blocking defaults to false
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};

    // Short sleeper (50ms) to wedge the blocking worker briefly.
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 50 * std.time.ns_per_ms };
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{ .wait_group = &wg, .lane = .blocking });

    // A handful of fast blocking tasks queued behind the sleeper.
    for (0..8) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg, .lane = .blocking });
    }

    // Default-lane work in parallel, should finish quickly.
    for (0..256) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }

    wg.wait();
    // 1 sleeper + 8 blocking counters + 256 default counters = 265.
    try std.testing.expectEqual(@as(u64, 265), counter.value.load(.acquire));
}

test "overflow worker spawned when default workers stall" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .watchdog_interval_ns = 5 * std.time.ns_per_ms,
        .blocking_promotion_timeout_ns = 10 * std.time.ns_per_ms,
        .max_overflow_workers = 1,
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};

    var gate1 = common.GateTaskContext{ .counter = &counter };
    defer gate1.release.store(true, .release);
    var gate2 = common.GateTaskContext{ .counter = &counter };
    defer gate2.release.store(true, .release);
    _ = try pool.submit(common.gateTask, @ptrCast(&gate1), .{ .wait_group = &wg });
    _ = try pool.submit(common.gateTask, @ptrCast(&gate2), .{ .wait_group = &wg });
    try common.waitGateStarted(&gate1);
    try common.waitGateStarted(&gate2);

    for (0..16) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }

    try common.waitUntil(&pool, overflowSpawned);

    gate1.release.store(true, .release);
    gate2.release.store(true, .release);
    wg.wait();

    try std.testing.expectEqual(@as(u64, 18), counter.value.load(.acquire));
}

test "overflow worker self-retires after idle period" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .watchdog_interval_ns = 5 * std.time.ns_per_ms,
        .blocking_promotion_timeout_ns = 10 * std.time.ns_per_ms,
        .max_overflow_workers = 1,
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};

    var gate1 = common.GateTaskContext{ .counter = &counter };
    defer gate1.release.store(true, .release);
    var gate2 = common.GateTaskContext{ .counter = &counter };
    defer gate2.release.store(true, .release);
    _ = try pool.submit(common.gateTask, @ptrCast(&gate1), .{ .wait_group = &wg });
    _ = try pool.submit(common.gateTask, @ptrCast(&gate2), .{ .wait_group = &wg });
    try common.waitGateStarted(&gate1);
    try common.waitGateStarted(&gate2);

    for (0..4) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }

    try common.waitUntil(&pool, overflowSpawned);

    gate1.release.store(true, .release);
    gate2.release.store(true, .release);
    wg.wait();

    try common.waitUntil(&pool, struct {
        fn allRetired(p: *thread_pool.ThreadPool) bool {
            const stats = p.statsSnapshot();
            return stats.overflow_retires >= 1 and stats.overflow_active == 0;
        }
    }.allRetired);
}

test "Q-NEW-10: shutdown retires overflow workers in the accounting" {
    // joinAllWorkers joins live overflow workers directly (the watchdog is
    // stopped first), so it must apply the same accounting updates as
    // reapRetiredOverflow. Pre-fix, an overflow worker still alive at
    // shutdown left overflow_active nonzero and overflow_retires <
    // overflow_spawns, breaking the documented Stats invariant
    // (overflow_active = spawns - retires; retires == spawns after
    // shutdown).
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .watchdog_interval_ns = 5 * std.time.ns_per_ms,
        .blocking_promotion_timeout_ns = 10 * std.time.ns_per_ms,
        .max_overflow_workers = 2,
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};

    var gate1 = common.GateTaskContext{ .counter = &counter };
    defer gate1.release.store(true, .release);
    var gate2 = common.GateTaskContext{ .counter = &counter };
    defer gate2.release.store(true, .release);
    _ = try pool.submit(common.gateTask, @ptrCast(&gate1), .{ .wait_group = &wg });
    _ = try pool.submit(common.gateTask, @ptrCast(&gate2), .{ .wait_group = &wg });
    try common.waitGateStarted(&gate1);
    try common.waitGateStarted(&gate2);

    for (0..8) |_| {
        _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });
    }

    try common.waitUntil(&pool, overflowSpawned);

    gate1.release.store(true, .release);
    gate2.release.store(true, .release);
    wg.wait();

    // Shut down promptly — typically before the overflow worker self-retires
    // (idle_retire = 2 watchdog ticks) and gets reaped, so joinAllWorkers
    // joins a live overflow thread and must retire it in the accounting.
    try pool.shutdown(.drain, 5 * std.time.ns_per_s);

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(stats.overflow_spawns, stats.overflow_retires);
    try std.testing.expectEqual(@as(u64, 0), stats.overflow_active);
}

test "max_overflow_workers = 0 produces no overflow activity" {
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 64,
        .local_queue_capacity = 16,
        .scheduler_variant = try common.variantOr(.work_stealing, 0),
        .worker_scratch_cap_bytes = 512,
    });
    defer pool.deinit();

    var wg = pool.waitGroup();
    var counter = common.Counter{};
    var sleeper = common.SleepTaskContext{ .counter = &counter, .sleep_ns = 50 * std.time.ns_per_ms };
    _ = try pool.submit(common.sleepTask, @ptrCast(&sleeper), .{ .wait_group = &wg });
    wg.wait();

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u64, 0), stats.overflow_spawns);
    try std.testing.expectEqual(@as(u64, 0), stats.overflow_retires);
    try std.testing.expectEqual(@as(u64, 0), stats.overflow_active);
}

// GAP-0056 (#105): the fuzz harness (tests/fuzz/pool_fuzz.zig) historically
// documented "global_queue + registerSubmitter + submit" as a drain-hang
// foot-gun: tasks pushed into submitter_queues[] were never consumed by the
// global_queue worker loop, so shutdown(.drain, null) spun forever. Commit
// 141d979 gated the submit-side submitter-queue push on `uses_local` (the
// same signal the drain side uses), making registerSubmitter a functional
// no-op under global_queue: submits fall through to the inject queue exactly
// as for an unregistered caller. The two tests below pin that behavior with
// a bounded timeout so any regression fails fast instead of hanging CI.
const Gap0056Submitter = struct {
    pool: *thread_pool.ThreadPool,
    counter: *common.Counter,
    release_slot: bool,
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *@This()) void {
        self.runInner() catch {
            self.failed.store(true, .release);
        };
    }

    fn runInner(self: *@This()) !void {
        const slot = try self.pool.registerSubmitter();
        var i: usize = 0;
        while (i < 100) : (i += 1) {
            _ = try self.pool.submit(
                common.counterTask,
                @ptrCast(self.counter),
                .{ .backpressure = .block },
            );
        }
        // Owner-thread contract (GAP-0038, #94): release from the thread
        // that registered, while the slot is quiescent.
        if (self.release_slot) self.pool.releaseSubmitter(slot);
    }
};

test "global_queue + registered submitter drains on shutdown (GAP-0056, #105)" {
    try common.skipIfSchedulerVariantIncompatible(.global_queue);

    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 256,
        .scheduler_variant = .global_queue,
        .max_submitter_queues = 1,
        .submitter_queue_capacity = 64,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var counter = common.Counter{};
    var submitter = Gap0056Submitter{
        .pool = &pool,
        .counter = &counter,
        .release_slot = true,
    };
    const t = try std.Thread.spawn(.{}, Gap0056Submitter.run, .{&submitter});
    t.join();
    try std.testing.expect(!submitter.failed.load(.acquire));

    // Pre-141d979 this hung forever; the bounded timeout converts any
    // regression into a deterministic error.Timeout test failure.
    try pool.shutdown(.drain, 5 * std.time.ns_per_s);

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u64, 100), stats.submitted);
    try std.testing.expectEqual(stats.submitted, stats.completed + stats.cancelled);
    try std.testing.expectEqual(stats.completed, counter.value.load(.acquire));
    // releaseSubmitter drained the slot's DescCache, so no descriptors
    // may be live after a full drain.
    try std.testing.expectEqual(@as(u64, 0), stats.task_desc_live);
}

test "global_queue + unreleased submitter drains on shutdown (GAP-0056, #105)" {
    try common.skipIfSchedulerVariantIncompatible(.global_queue);

    // Harsher variant: the submitter thread exits WITHOUT releasing its
    // slot before shutdown(.drain). Under global_queue no task entry ever
    // lands in submitter_queues[] (submit-side push is gated on uses_local),
    // so the drain must still complete. The slot's DescCache still holds
    // `.reserved` descriptor indices at shutdown time (the per-submitter
    // descriptor acquire path is NOT gated on uses_local), so task_desc_live
    // is intentionally not asserted here — deinit's drainSubmitterDescCaches
    // (GAP-0040, #96) reclaims them, and std.testing.allocator verifies no
    // memory leaks.
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, .{
        .min_threads = 2,
        .max_threads = 2,
        .queue_capacity = 256,
        .scheduler_variant = .global_queue,
        .max_submitter_queues = 1,
        .submitter_queue_capacity = 64,
        .worker_scratch_cap_bytes = 1024,
    });
    defer pool.deinit();

    var counter = common.Counter{};
    var submitter = Gap0056Submitter{
        .pool = &pool,
        .counter = &counter,
        .release_slot = false,
    };
    const t = try std.Thread.spawn(.{}, Gap0056Submitter.run, .{&submitter});
    t.join();
    try std.testing.expect(!submitter.failed.load(.acquire));

    try pool.shutdown(.drain, 5 * std.time.ns_per_s);

    const stats = pool.statsSnapshot();
    try std.testing.expectEqual(@as(u64, 100), stats.submitted);
    try std.testing.expectEqual(stats.submitted, stats.completed + stats.cancelled);
    try std.testing.expectEqual(stats.completed, counter.value.load(.acquire));
}

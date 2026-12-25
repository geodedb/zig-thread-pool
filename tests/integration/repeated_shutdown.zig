//! ENG-8295 regression: more than one `shutdown` of a pool, at the same time
//! or after one that timed out.
//!
//! Every `shutdown` after the first joined the threads at once. Two at the
//! same time joined the same threads twice, which hung or crashed. After a
//! timeout the second one ignored its mode and its limit, and `deinit` its
//! `deinit_timeout_ns`: they waited for the running tasks without a limit.

const std = @import("std");
const thread_pool = @import("thread_pool");
const common = @import("../common.zig");

const ThreadPool = thread_pool.ThreadPool;
const Step = ThreadPool.StepHookForTesting.Step;

const short_ns: u64 = 5 * std.time.ns_per_ms;

fn isSet(flag: *std.atomic.Value(bool)) bool {
    return flag.load(.acquire);
}

/// Opens a gate that is still closed after `common.wait_limit_ns`, so that a
/// call which waits for the gate without a limit fails the test.
const Rescue = struct {
    gate: *common.GateTaskContext,
    needed: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Rescue) void {
        common.waitUntil(&self.done, isSet) catch {
            self.needed = true;
            self.gate.release.store(true, .release);
        };
    }

    /// Whether every call since the start returned while the gate was shut.
    fn finish(self: *Rescue, thread: std.Thread) bool {
        self.done.store(true, .release);
        thread.join();
        return !self.needed;
    }
};

test "ENG-8295: two shutdowns at once" {
    const Stopper = struct {
        fn run(pool: *ThreadPool, mode: thread_pool.ShutdownMode, go: *std.atomic.Value(bool), ok: *bool) void {
            while (!go.load(.acquire)) std.atomic.spinLoopHint();
            pool.shutdown(mode, common.wait_limit_ns) catch return;
            ok.* = pool.core.state.load(.acquire) == .stopped;
        }
    };
    for (0..200) |round| {
        var config = common.oneWorkerConfig();
        config.max_threads += 3;
        config.min_threads = config.max_threads;
        var pool = try ThreadPool.init(std.testing.allocator, config);
        defer pool.deinit();
        var counter = common.Counter{};
        var wg: thread_pool.WaitGroup = .{};
        for (0..32) |_| _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });

        var go: std.atomic.Value(bool) = .init(false);
        var ok: [3]bool = @splat(false);
        var threads: [3]std.Thread = undefined;
        const other: thread_pool.ShutdownMode = if (round % 2 == 0) .drain else .cancel_pending;
        for (&threads, &ok, 0..) |*thread, *o, i| {
            thread.* = try std.Thread.spawn(.{}, Stopper.run, .{ &pool, if (i == 0) .drain else other, &go, o });
        }
        go.store(true, .release);
        for (threads) |thread| thread.join();
        // Each returned only after the threads of the pool had ended.
        for (ok) |o| try std.testing.expect(o);
        try std.testing.expectEqual(@as(u64, 32), counter.value.load(.acquire) + wg.cancelledCount());
    }
}

/// Holds the `shutdown` that joins the threads, while another one waits.
const HeldJoin = struct {
    pool: *ThreadPool,
    joining: std.atomic.Value(bool) = .init(false),
    leave: std.atomic.Value(bool) = .init(false),
    result: thread_pool.ShutdownError!void = {},

    fn hook(raw: *anyopaque, step: Step) void {
        const self: *HeldJoin = @ptrCast(@alignCast(raw));
        if (step != .before_join) return;
        self.joining.store(true, .release);
        common.waitUntil(&self.leave, isSet) catch {};
    }

    fn run(self: *HeldJoin) void {
        self.pool.setStepHookForTesting(.{ .ctx = @ptrCast(self), .run = hook });
        self.result = self.pool.shutdown(.drain, null);
    }
};

test "ENG-8295: a shutdown keeps its limit while another one joins the threads" {
    var pool = try ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var held = HeldJoin{ .pool = &pool };
    const thread = try std.Thread.spawn(.{}, HeldJoin.run, .{&held});
    common.waitUntil(&held.joining, isSet) catch {};
    const second = pool.shutdown(.drain, short_ns);
    held.leave.store(true, .release);
    const third = pool.shutdown(.drain, null);
    thread.join();
    try std.testing.expectError(error.Timeout, second);
    try third;
    try held.result;
}

test "ENG-8295: a shutdown after one that timed out keeps its mode and its limit" {
    var pool = try ThreadPool.init(std.testing.allocator, common.oneWorkerConfig());
    defer pool.deinit();
    var gate_counter = common.Counter{};
    var gates: [2]common.GateTaskContext = @splat(.{ .counter = &gate_counter });
    defer for (&gates) |*gate| gate.release.store(true, .release);
    for (gates[0..pool.core.config.max_threads]) |*gate| try common.startGate(&pool, gate, .{});
    var counter = common.Counter{};
    var wg: thread_pool.WaitGroup = .{};
    for (0..8) |_| _ = try pool.submit(common.counterTask, @ptrCast(&counter), .{ .wait_group = &wg });

    try std.testing.expectError(error.Timeout, pool.shutdown(.drain, short_ns));
    try std.testing.expectEqual(@as(u32, 0), wg.cancelledCount());

    var rescue = Rescue{ .gate = &gates[0] };
    const thread = try std.Thread.spawn(.{}, Rescue.run, .{&rescue});
    const second = pool.shutdown(.cancel_pending, short_ns);
    const cancelled = wg.cancelledCount();
    // A later drain takes no cancellation back, and waits for the rest.
    const third = pool.shutdown(.drain, short_ns);
    try std.testing.expect(rescue.finish(thread));
    try std.testing.expectError(error.Timeout, second);
    try std.testing.expectEqual(@as(u32, 8), cancelled);
    try std.testing.expectError(error.Timeout, third);

    for (&gates) |*gate| gate.release.store(true, .release);
    try pool.shutdown(.drain, common.wait_limit_ns);
    try std.testing.expectEqual(@as(u64, 0), counter.value.load(.acquire));
}

/// Opens the gate when `deinit` gives up waiting for it.
const OpenOnWarning = struct {
    gate: *common.GateTaskContext,
    warned: bool = false,

    fn hook(raw: *anyopaque, step: Step) void {
        const self: *OpenOnWarning = @ptrCast(@alignCast(raw));
        if (step != .deinit_timed_out) return;
        self.warned = true;
        self.gate.release.store(true, .release);
    }
};

test "ENG-8295: deinit keeps deinit_timeout_ns after a shutdown that timed out" {
    var config = common.oneWorkerConfig();
    config.deinit_timeout_ns = short_ns;
    var gate_counter = common.Counter{};
    var gate = common.GateTaskContext{ .counter = &gate_counter };
    var pool = try ThreadPool.init(std.testing.allocator, config);
    {
        errdefer pool.deinit();
        errdefer gate.release.store(true, .release);
        try common.startGate(&pool, &gate, .{});
        try std.testing.expectError(error.Timeout, pool.shutdown(.drain, short_ns));
    }
    var hook = OpenOnWarning{ .gate = &gate };
    pool.setStepHookForTesting(.{ .ctx = @ptrCast(&hook), .run = OpenOnWarning.hook });
    var rescue = Rescue{ .gate = &gate };
    const thread = try std.Thread.spawn(.{}, Rescue.run, .{&rescue});
    pool.deinit();
    pool.setStepHookForTesting(null);
    const gate_shut = rescue.finish(thread);
    // deinit still waits for the task before it frees anything.
    try std.testing.expectEqual(@as(u64, 1), gate_counter.value.load(.acquire));
    try std.testing.expect(gate_shut);
    try std.testing.expect(hook.warned);
}

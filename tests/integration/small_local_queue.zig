//! ENG-8279: a worker that takes a batch of tasks must keep all of them.
//!
//! It runs the first task and puts the rest into its local queue. What did
//! not fit went back to the lane's inject queue, and the result of that push
//! was ignored: if submitters had filled the queue meanwhile, the task was
//! gone. It never ran, its wait group never reached zero, and `shutdown`
//! waited for it. That took a local queue smaller than the batch size and,
//! for a queue that fills up, the blocking lane.

const std = @import("std");
const thread_pool = @import("thread_pool");
const common = @import("../common.zig");

const wait_limit_ns: u64 = 10 * std.time.ns_per_s;

const Producer = struct {
    pool: *thread_pool.ThreadPool,
    counter: *common.Counter,
    wg: *thread_pool.WaitGroup,
    accepted: u64 = 0,

    fn run(self: *Producer) void {
        for (0..20_000) |_| {
            _ = self.pool.submit(common.counterTask, @ptrCast(self.counter), .{
                .lane = .blocking,
                .wait_group = self.wg,
            }) catch continue; // the full queue is the point
            self.accepted += 1;
        }
    }
};

fn expectAllRun(kind: thread_pool.QueueKind) !void {
    try common.skipIfSchedulerVariantIncompatible(.lane_extension);
    var config = common.defaultConfig(.lane_extension);
    config.queue_kind = kind;
    config.allow_blocking_lane = true;
    config.blocking_workers = 1;
    config.local_queue_capacity = 1;
    config.inject_batch_size = 32;
    config.steal_batch_size = 32;
    config.blocking_queue_capacity = 8;
    var pool = try thread_pool.ThreadPool.init(std.testing.allocator, config);
    defer pool.deinit();

    var counter = common.Counter{};
    var wg: thread_pool.WaitGroup = .{};
    var producers: [3]Producer = @splat(.{ .pool = &pool, .counter = &counter, .wg = &wg });
    var threads: [producers.len]std.Thread = undefined;
    for (&threads, &producers) |*thread, *producer| thread.* = try std.Thread.spawn(.{}, Producer.run, .{producer});
    for (threads) |thread| thread.join();

    var accepted: u64 = 0;
    for (producers) |producer| accepted += producer.accepted;
    // With a task lost `deinit` would wait for ever.
    pool.shutdown(.drain, wait_limit_ns) catch
        std.debug.panic("{d} of {d} tasks lost", .{ wg.pendingCount(), accepted });
    try std.testing.expectEqual(accepted, counter.value.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), wg.pendingCount());
}

test "ENG-8279: a small local queue loses no task (ring)" {
    try expectAllRun(.ring);
}

test "ENG-8279: a small local queue loses no task (chase_lev)" {
    try expectAllRun(.chase_lev);
}

# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `WaitGroup.cancelledCount()`: the number of tasks in the group that were
  cancelled before they ran, by `shutdown(.cancel_pending)` or a
  `CancellationToken` (ENG-8279). Cancelled tasks have always completed
  their wait group, so `wait()` returned the same way whether results were
  written or not. The documentation of `WaitGroup`, `ThreadPool.wait`,
  `ThreadPool.waitGroup` and `ShutdownMode` now says so.

### Changed

- `Stats.parks` and `Stats.wakeups` count only real waits (ENG-8279).
  `parks` used to count attempts too: a worker that found a task counted but
  not pushed yet raised it on every search, thousands of times in a row.
- A worker that sees a queued task but finds none to take for 64 searches in
  a row now waits for 50 to 800 us between searches instead of using a full
  core (ENG-8279). This happens when a submitting thread loses its CPU right
  before its push. The push can still wake the worker.

### Fixed

- A `shutdown` racing a `submit` or `submitBatch` on another thread could
  strand accepted tasks: they neither ran nor were cancelled, and
  `WaitGroup.wait` never returned (ENG-8279). Tasks were counted as queued
  only after their push (for a batch, after all pushes), so `shutdown`
  could find nothing queued and stop the workers; if the count arrived
  while it still waited, `shutdown(.drain, null)` never returned either.
  `submit` now counts its task before the push, and refuses with
  `error.ShutdownInProgress` if the pool is shutting down by then.
  `shutdown` waits for a `submitBatch` in progress.
  Regression: `tests/integration/shutdown_submit_race.zig`
  (`zig build test-integration`).
- `ThreadPool.statsSnapshot` could panic with an integer overflow in Debug
  and ReleaseSafe while a batch was pushed and a blocking-lane task was
  queued: the default lane's counter is briefly below zero then
  (ENG-8279).
- `shutdown(.cancel_pending)` ran the queued tasks of registered submitters
  instead of cancelling them (ENG-8279).
- A worker could lose tasks when it took a batch larger than its local
  queue: the rest went back to the inject queue, and if that had filled up
  meanwhile the tasks were dropped. They never ran, and `WaitGroup.wait` and
  `shutdown` waited for them (ENG-8279). It took a `local_queue_capacity`
  smaller than `inject_batch_size` or `steal_batch_size`; both are now
  limited to what the local queue holds.
  Regression: `tests/integration/small_local_queue.zig`.
- `shutdown` could exceed its `timeout_ns` by the running time of a task: a
  task that a worker had just taken from its queue was briefly counted
  neither as queued nor as active, so `shutdown` took the pool for empty and
  joined the worker (ENG-8279).
- After `shutdown` returned, `Stats.submitted` could be lower than
  `completed + cancelled`: a submit raised it only after the push, when a
  worker could already have run the task (ENG-8279). It is now raised before
  the push.
- Tasks of a registered submitter could stay in its queue for ever
  (ENG-8294). `releaseSubmitter` freed the slot and then hid its queue from
  the workers, also if another thread had registered for the slot meanwhile.
  It also stopped emptying the queue when it lost a race for a task to a
  worker, with `queue_kind = .chase_lev`. Regression:
  `tests/integration/submitter_lifecycle.zig`.
- Two `shutdown` calls at the same time joined the same threads twice, which
  hung or crashed the process (ENG-8295). One of them joins now, and the
  others wait until it has.
- A `shutdown` after another one ignored its mode and its `timeout_ns` and
  waited for the running tasks without a limit; so did `deinit` with
  `deinit_timeout_ns`, for example after a `shutdown` that timed out, and it
  never logged its warning (ENG-8295). Every `shutdown` now waits with its
  own limit, so a later one can return `error.Timeout` too, and
  `.cancel_pending` cancels what is queued also after a `.drain` that timed
  out. `deinit` logs its warning after `deinit_timeout_ns` and then, as
  before, waits for the workers before it frees anything. Regression:
  `tests/integration/repeated_shutdown.zig`.
- `Stats.queue_depth_peak` could become a number close to 2^64 for good, and
  `queue_depth_current` for a moment, when workers ran tasks of a batch
  before the batch had counted them (ENG-8295).

## [0.2.12] - 2026-11-15

### Fixed

- `ThreadPool.init` leaked the storage it had already allocated when a
  later allocation in `Core.allocateStorage` failed (SONNY-6593): the
  workers, local queues, descriptors, free-index list and inject rings
  were `try` expressions in one struct literal with no `errdefer`, and
  `Core.init` installs its `deinitOwned` cleanup only after
  `allocateStorage` returns. Each allocation is now freed if a later one
  fails. Regression: `tests/integration/allocate_storage_failure.zig`
  (`zig build test-integration`), an allocation-failure sweep over every
  allocation init makes, for the default lane and a blocking lane.
- `make cross-check` (and so `make ci`) called `zig build cross-check`, a
  step `build.zig` no longer has; it now builds the targets the CI
  cross-check job builds (`x86_64-linux`, `aarch64-macos`,
  `x86_64-windows-gnu`; override with `CROSS_TARGETS`).

## [0.2.11] - 2026-11-13

### Fixed

- Work queued while a worker was parked waited for that worker's
  `idle_park_after_ns` timer instead of waking it (SONNY-6479). A worker
  that is already parked cannot see queued work, but:
  - `submit` looked for a parked worker only on every
    `wake_coalesce_batch`-th call (default 32). It now also looks whenever
    a worker is parked and no worker is already being woken
    (`Counters.parked_workers`, `Counters.waking_workers`). A woken worker
    wakes the next parked one when it claims a task and work is still
    queued (`finishWaking`), so a burst pays for one wake at a time. A
    task submitted to an idle pool with a 500 ms park started 495 ms
    late; it now starts within 0.1 ms.
  - the wake scan signalled the first worker that still read as parked,
    including one already signalled that had not run yet. The waker now
    claims the worker it signals.
  - a default-lane submit never woke the parked blocking-lane worker,
    which helps the default lane, and a parking blocking worker checked
    only the blocking lane's queue. With every default worker busy, a
    further default-lane task waited for the blocking worker's timer. The
    scan now falls back to a parked worker of the helping lane, and a
    helper checks the lane it helps before parking.
  - `submitBatch` woke one worker per batch and nothing woke more, so the
    rest of a batch of long tasks waited for timers. The wake chain now
    reaches as many workers as the batch needs.
- A worker helping another lane (`rebalanceLane`) pulled a batch of that
  lane's tasks into its own local queue, where the lane's workers never
  steal (SONNY-6479). The rest of the batch waited for the helper's
  current task even after the lane's own workers went idle. A helper now
  takes one task at a time from the helped lane.

### Changed

- `Config.wake_coalesce_batch` keeps its meaning (scan once per that many
  submits) but no longer decides whether a parked worker is woken. Its doc
  comment described backpressure signalling in `releaseDescriptor`, which
  it has not controlled; it now describes the submit-side scan. With the
  wake chain, 0 or 1 (scan on every submit) is no longer needed for
  latency and wakes a separate worker per submit.

## [0.2.10] - 2026-11-12

### Fixed

- `LocalQueue` dispatch copied the whole per-worker queue, atomic
  head/tail (ring) or top/bottom (chase_lev) included, with a plain memcpy
  on every push, pop and steal, racing the CAS of concurrent stealers
  (SONNY-6375). The queue kind now lives in its own field and the payload
  is reached by pointer.
- `finalizeTask` read `options.wait_group` / `options.waitable` and cleared
  the claim sentinel after publishing `.completed`, by which point `wait()`
  could already have released and recycled a waitable descriptor; the
  cancelled path could store `.completed` over a freed slot (SONNY-6375).
- `statsSnapshot` read worker scratch byte counters non-atomically while
  the owning worker wrote them (SONNY-6375).

### Tests

- `-Dtsan` now builds with the LLVM backend. The self-hosted x86_64
  backend used for Debug builds ignores `sanitize_thread`, so every TSan
  run before this produced an uninstrumented binary (SONNY-6375).
- New `zig build test-tsan` step, always TSan-instrumented, with
  regression tests for the three races above.

## [0.2.8] - 2026-09-24

### Fixed

- `RingQueue` race between the owner's pop and a batched `stealHalf`
  (SONNY-2448). The owner popped LIFO from `tail` while a stealer's batch
  claim, a CAS on `head` alone, could still land after the owner had taken
  or re-pushed items inside the batch: `head` moved past `tail` (pops of
  consumed and never-written slots, the `index 2863311530` panics), tasks
  were stranded below `head` (hangs), and tasks were handed out twice.
  Affects `work_stealing` and `lane_extension` pools with the default
  `queue_kind = .ring`.
- `sync.Condition.timedWait` could orphan a signal that raced its timeout
  (SONNY-2427).

### Changed

- `RingQueue.pop` is now FIFO: the owner takes the oldest item from `head`
  with the same CAS stealers use (Go `runqget`, Tokio `pop`). This changes
  fork-join locality from v0.2.7: `Worker.lifo_slot` only holds the FIRST
  worker-context submit while it is occupied, so a task spawning N
  children now runs child 1 from the slot and children 2..N oldest-first
  out of the ring, not LIFO over the whole fan-out.

### Tests

- Deterministic replays of the three `RingQueue` interleavings and a
  bounded owner-vs-stealers stress counter (SONNY-2448).
- Five timing-dependent tests rewritten to be deterministic (phase g2,
  desc_cache drain, releaseSubmitter drain, per-lane histograms,
  wake-latency histogram); `lane_extension` waits are deadline-bounded
  (SONNY-2427).

## [0.2.1] - 2026-04-25

### Fixed

- Critical UB in `Core.init` when `max_submitter_queues == 64` (the documented
  maximum the `Config.normalized` clamp produces). The
  `(1 << n) - 1` mask-construction idiom evaluated `1 << 64` on a `u64`,
  which panics in `Debug`/`ReleaseSafe` and silently produces a zero free-mask
  in `ReleaseFast`/`ReleaseSmall` (every `registerSubmitter` call returns
  `error.NoSubmitterSlots`). Fixed by special-casing `n == 64` to
  `std.math.maxInt(u64)` in `src/pool.zig`. See
  [`docs/BUG_2026-04-25_submitter_free_mask_shift_ub.md`](docs/BUG_2026-04-25_submitter_free_mask_shift_ub.md).

### Added

- `Config.validate` now rejects `max_submitter_queues > 64` with
  `error.SubmitterCapExceedsBitmap` (defense-in-depth paired with the
  existing `OverflowCapExceedsBitmap` check). The `normalized()` clamp at
  64 is unchanged, so the public `ThreadPool.init` path is unaffected.
- Three regression tests in `tests/integration/submitter_lifecycle.zig`:
  64-slot success, 1-slot boundary, and `validate()` rejection above the
  bitmap cap. Exercise the full optimisation matrix.

## [0.1.0] - 2026-04-11

### Added

- Initial release
- Basic functionality
- Documentation and examples

Versions 0.2.2 through 0.2.7 are not documented as entries in this file;
see the project's git history and tags for those releases.

[Unreleased]: https://gitlab.com/devnw/zig/thread_pool/-/compare/v0.2.12...HEAD
[0.2.12]: https://gitlab.com/devnw/zig/thread_pool/-/compare/v0.2.11...v0.2.12
[0.2.11]: https://gitlab.com/devnw/zig/thread_pool/-/compare/v0.2.10...v0.2.11
[0.2.10]: https://gitlab.com/devnw/zig/thread_pool/-/compare/v0.2.9...v0.2.10
[0.2.8]: https://gitlab.com/devnw/zig/thread_pool/-/compare/v0.2.7...v0.2.8
[0.2.1]: https://gitlab.com/devnw/zig/thread_pool/-/releases/v0.2.1
[0.1.0]: https://gitlab.com/devnw/zig/thread_pool/-/releases/v0.1.0

# Per-thread resource setup with a custom thread pool and activity executor

Opens one resource per worker thread, reuses it across every activity that runs on that thread, and
releases it when the thread exits.

## Why this exists

An interceptor runs per *activity*, so it cannot hold a resource across activities. A thread context
wraps a pool thread's entire lifetime, so a resource acquired before the `yield` can be released from
an `ensure`.

## Layout

| File | Purpose |
|---|---|
| `lib/thread_context_thread_pool.rb` | The SDK's `Temporalio::Worker::ThreadPool`, with a thread context hook added |
| `lib/thread_context_activity_executor.rb` | An `ActivityExecutor` that runs activities on that pool |
| `lib/database_thread_context.rb` | Opens a connection per thread, closes it on exit |
| `lib/fake_database_connection.rb` | Stand-in resource, plus a registry so the demo can observe it |
| `demo.rb` | Runs activities against a live server and checks what happened |

## What was changed in the pool

`thread_context_thread_pool.rb` is a copy of the SDK's thread pool so it can be diffed against the
original. Compare with `temporalio/lib/temporalio/worker/thread_pool.rb` using `diff -w`. The
differences:

1. The class is renamed, so `ThreadPool._monotonic_time` self-references change with it.
2. A `ThreadContext` base class is added, with a `NoOp` default so the pool still works without one.
3. `initialize` takes a `thread_context:` keyword.
4. A `_thread_context` reader, so the worker thread can reach it.
5. The thread body is wrapped in `_thread_context.call do ... end` — two lines.
6. `ThreadPool.default` is removed. A shared process-wide pool holding someone's connections would
   be wrong, so a pool must be constructed explicitly.

Nothing else from the SDK's pool was removed: idle-timeout pruning, `max_threads`, the overflow
queue, worker reuse, the counters, `shutdown` and `kill` all behave as they do upstream.

## Reliability

The thread context runs on the pool thread, not on the caller of `execute`. The comment above the
thread body in `Worker#initialize` spells out what a slow or raising context costs. In short: a slow
context delays only the task handed to that thread; **a raising context strands that thread's task
and eventually wedges the worker**, so a context must not raise.

## Running

With the `temporal` CLI on your PATH, `./run-demo.sh` starts a dev server, runs the demo against
it, and stops the server afterwards. It uses port 7233 unless you set `TEMPORAL_PORT`.

Or, run the server and demo separately:

```bash
temporal server start-dev          # in another terminal
bundle install
bundle exec ruby demo.rb
```

Override the target with `TEMPORAL_ADDRESS` and `TEMPORAL_NAMESPACE`.

The demo runs 6 activities over 3 activity slots, so three threads are created and reused, then
checks that multiple connections were open at once and that all of them were closed on shutdown.

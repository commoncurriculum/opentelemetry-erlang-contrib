# Changelog

## Unreleased

### Features

* Initial release, from open-telemetry/opentelemetry-erlang-contrib#299: atom, ETS, DETS, port
  and process counts and limits, scheduler counts and run queues, `erlang:memory/0`, allocator,
  garbage collection, port I/O, context switch and reduction metrics, and opt-in microstate
  accounting and CPU time.
* `beam.node.count`: nodes in the cluster, this one included.
* `beam.cpu.scheduler.utilization`: share of time the normal and dirty CPU schedulers were busy
  since the previous observation. The application supervises the process that keeps
  `scheduler_wall_time` on and holds the previous sample.
* Depends on `runtime_tools`, which provides the `scheduler` and `msacc` modules.
* `beam.process.context_switches` is a counter read from `erlang:statistics(context_switches)`.
  It read `erlang:system_info(context_switches)`, which does not exist, so it was never reported.
* With the `msacc` opt-in set up, the library keeps microstate accounting on: `setup/1` and
  every collection turn it on, and it never turns it off. The `beam.cpu.*.time` counters are
  totals kept with the registered callback: they never go backwards when something resets the
  VM's counters (`msacc:start/1`, `msacc:reset/0`) or the application restarts. A collection that
  sees some threads reset and others not yet counts each thread on its own.
* `max_heap_size_bytes` sets the VM's default `max_heap_size` only over the unlimited default, so
  a host's `+hmax` and its `kill => true` stay, and their reports become spans too. On stop the
  previous default is put back only if the default is still the application's, and the host's
  default is read before the monitor process starts, so a restarted process does not take its
  own default for the host's. `beam.process.max_heap_size` is the limit in the VM's report.
* The application installs its system monitor only when none is installed, and never replaces or
  restores the host's. The VM clears the application's monitor when its process exits, so a
  restart or a stop leaves a monitor the host installed meanwhile in place.
* System monitor settings out of range (up to the largest signed machine word), of the wrong type
  or unsupported by the VM are ignored with a warning instead of stopping the application.
  `long_message_queue` and `max_heap_size_bytes` are taken from OTP 27, by version.
* `beam.process.max_heap_size` adds `beam.process.heap.memory` and
  `beam.process.heap.binary.memory`: the heap and the off-heap binaries the VM counted against the
  limit, from the report's garbage collection info. Before, the span carried only the limit.
* `large_heap` and `max_heap_size` are reported again inside the minute each time the heap
  more than doubles, so a process that keeps growing is reported near its peak, not only where it
  first crossed the limit.
* `beam.dets.count` no longer starts the `dets` server under `kernel_safe_sup`; it is 0 while the
  server is not running.
* `beam.process.large_heap` adds `beam.process.heap.memory`: the heap the garbage collection left
  (heap, old heap and heap fragments), from the event. `beam.process.memory` stays the process's
  whole memory, its message queue included, when the span is made.
* Memory attributes use `beam.memory.type` (`system`, `processes`, `atom`, `binary`, `code`,
  `ets`, `other`) and `beam.memory.state` (`used`, `free`) instead of the bare `kind` and
  `usage` keys.
* Names follow the semantic conventions and the `beam.cpu.*` namespace:
  * `beam.port.io` uses `network.io.direction` (`transmit`, `receive`), not `port.io.direction`.
  * `beam.dirty_io_scheduler.count` is `beam.cpu.dirty_io_scheduler.count`.
  * The opt-in `beam.process.cpu.time` is `beam.cpu.time`, opted in with `'beam.cpu.time'`. It
    reports one value, the runtime system's CPU time, with no attribute. The wall-clock datapoint
    and its `beam.process.cpu.state` attribute are gone.
  * The system monitor's `beam.process.message_queue_len` is `beam.process.message_queue.length`.
  * `beam.process.gc.duration` and `beam.process.schedule.duration` are in seconds.

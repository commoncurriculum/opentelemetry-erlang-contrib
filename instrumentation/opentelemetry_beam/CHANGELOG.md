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
* A `max_heap_size_bytes` the VM rejects as a maximum heap size is ignored with a warning instead
  of stopping the application. So is one under one word, which the VM would take as no limit and
  lift a `+hmax`.
* `max_heap_size_bytes` alone no longer installs an empty system monitor, which cleared the
  host's. With other events configured, the host's system monitor is put back when the
  application stops. The host's system monitor and `max_heap_size` are read once, so they are
  put back also after the monitor process was killed and restarted.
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

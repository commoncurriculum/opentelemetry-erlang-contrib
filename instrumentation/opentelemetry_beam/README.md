# opentelemetry_beam

Metrics collector to export statistics from the BEAM VM.

The metrics and their names are heavily borrowed from [prometheus.erl](https://github.com/deadtrickster/prometheus.erl).

It also reports `beam.node.count`, `beam.persistent_term.count`, `beam.persistent_term.memory`
and `beam.cpu.scheduler.utilization`. No metric visits every process; the system monitor below names
the processes that cross a threshold.

## System monitor spans

The application can install the VM's system monitor (`erlang:system_monitor/2`), which costs
nothing until an event fires. Each event becomes a span named `beam.process.<event>` with the
process's `beam.process.pid`, `beam.process.registered_name`, `beam.process.initial_call`,
`beam.process.memory`, `beam.process.binary.memory` (off-heap binaries it references),
`beam.process.message_queue.length` and `code.stacktrace`, linked to the span the process was in.
The same process and event are reported at most once a minute. Enable each event in the
`opentelemetry_beam` application environment:

| Setting | Span | Fires when | Extra attributes |
|---|---|---|---|
| `large_heap_bytes` | `beam.process.large_heap` | a garbage collection leaves a process's heap over this many bytes (off-heap binaries are not counted) | |
| `long_gc_ms` | `beam.process.long_gc` | a garbage collection takes at least this many milliseconds | `beam.process.gc.duration` (seconds) |
| `long_schedule_ms` | `beam.process.long_schedule` | a process or port runs this many milliseconds without yielding | `beam.process.schedule.duration` (seconds), `beam.process.schedule.in`, `beam.process.schedule.out` |
| `busy_port => true` | `beam.process.busy_port` | a process is suspended sending to a busy port | `beam.port.id`, `beam.port.name` |
| `busy_dist_port => true` | `beam.process.busy_dist_port` | a process is suspended sending to another node | `beam.port.id`, `beam.port.name` |
| `long_message_queue => {Disable, Enable}` | `beam.process.long_message_queue` | a process's message queue reaches `Enable` messages (again only after it drops to `Disable`) | |
| `max_heap_size_bytes` | `beam.process.max_heap_size` | a garbage collection finds a process's heap plus off-heap binaries over this many bytes | `beam.process.max_heap_size` |

`long_message_queue` and `max_heap_size_bytes` need a VM that supports them (OTP 27 does, OTP 25
does not) and are skipped on one that doesn't. `max_heap_size_bytes` sets the VM's default
`max_heap_size` (with `kill => false` and `include_shared_binaries => true`), which applies to
processes spawned after the application starts; set `+hmax` (the same size, in words),
`+hmaxk false` and `+hmaxib true` in `vm.args` to cover every process. The VM reports that limit as an error log line on each
garbage collection over it; a primary logger filter adds the span and leaves the line in the log.
A `max_heap_size_bytes` the VM rejects as a maximum heap size (below its minimum heap size, or too
large) is ignored with a warning; the other options still apply.

```erlang
{opentelemetry_beam, [{large_heap_bytes, 800000000}, {long_gc_ms, 200}, {long_schedule_ms, 200},
                      {busy_port, true}, {busy_dist_port, true},
                      {long_message_queue, {1000, 10000}}, {max_heap_size_bytes, 800000000}]}
```

The VM allows one system monitor per node. With any of the events above but `max_heap_size_bytes`
configured, the application replaces a monitor installed with `erlang:system_monitor/2` while it
runs and puts it back when it stops. `max_heap_size_bytes` alone leaves the system monitor
untouched. The system monitor and `max_heap_size` the application puts back are the ones it found
when it started, also after its monitor process was killed and restarted.

After installing, setup the desired metrics in your application behaviour before your
top-level supervisor starts. Make sure the API and SDK applications are started before
your application.

```erlang
opentelemetry_beam_metrics:setup(),
...
```

Metrics that are based on microstate accounting need to be enabled explicitly with the `msacc` setting in the `opt_in` option:

```erlang
opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
...
```

Once the opt-in is set up, the library keeps microstate accounting on: `setup/1` and every
collection turn it on, and the library never turns it off, also not when the
application stops. Something else can still use `msacc:start/1`, `msacc:stop/0` or `msacc:reset/0`;
after it turns accounting off, the next collection turns it back on. The `beam.cpu.*.time`
counters never go backwards, also across a reset (`msacc:start/1` resets the VM's counters) or a
restart of the application. Nothing is reported while the application is stopped.

`beam.cpu.time`, the CPU time of every thread in the runtime system (`erlang:statistics(runtime)`), is opt-in too:

```erlang
opentelemetry_beam_metrics:setup(#{opt_in => #{'beam.cpu.time' => true}}),
...
```

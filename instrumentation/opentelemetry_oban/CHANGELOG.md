# Changelog

## Unreleased

### Features

* Job spans carry `messaging.message.body.size`, the size in bytes of the job's args encoded as
  JSON. Requires Oban 2.19 or later.
* Job spans carry `beam.process.heap.memory` (heap, old heap and heap fragments) and
  `beam.process.heap.binary.memory` (off-heap binaries the process references), in bytes, read
  from the job's process when the job ends.
* Job spans carry `beam.process.reductions`, the work the job's process did while the job ran.

### Changed

* The `insert: []` worker hook writes the current context into a job's meta, which a `Task`
  inherits by the rule in [Context propagation](../../docs/reference/context-propagation.md), and
  no longer walks `$callers` itself. Needs `opentelemetry_api` `1.5.2-cc.1` from
  commoncurriculum/opentelemetry-erlang.
* The `insert/3` wrappers replace any propagator field already in a job's meta (`traceparent`,
  `tracestate`, `baggage`, in any letter case, under string or atom keys) with the current
  context's, so meta copied from an old job does not keep the old trace. The worker hook leaves
  meta that already carries a span context untouched, since Oban Pro re-inserts jobs from
  processes with no trace context; it cannot tell those from meta copied from an old job, which
  therefore keeps the old trace through the hook. Otherwise the hook adds the current context's
  fields, keeping meta's own value for any it already has, under one key each.
* The job handler reads a propagated context from meta with atom keys as well as string keys.
  An atom key used to make the propagator fail, log an error and drop the context.
* Job and insert spans are named after the worker instead of the queue: `process <worker>` and
  `send <worker>`, such as `process MyApp.Workers.SendEmail`. A queue name says nothing about the job
  when one queue runs many workers; the queue stays in `messaging.destination.name`. An `insert_all`
  batch is `send <worker>` when every job has the same worker, and `send` otherwise.
* Plugin spans are `internal` and carry `messaging.system.name: oban`, like the engine, notifier and
  peer spans, so every span of Oban's own machinery shares one kind and system.
* Spans use `messaging.system.name` instead of `messaging.system`, which semantic conventions
  deprecate in its favor. The queue metrics and `messaging.process.duration` already did.
* `messaging.message.id` is the job id as a string, as semantic conventions type it, on both the
  `send` and `process` spans. It was an integer.
* `send` spans record a failed insert the same way through the wrappers and `insert: []`: error
  status and `error.type`, which is `Ecto.InvalidChangesetError` for an invalid changeset,
  `_OTHER` for any other rejection, or the module of a raised exception, which also gets an
  exception event.
* `OpentelemetryOban.insert!` raises after its span ends, as `Oban.insert!` does, so a rejected
  insert records no exception event.
* `OpentelemetryOban.insert_all` names its span and sets `messaging.batch.message_count` from the
  jobs inserted.
* The wrappers take what Oban's functions take: `insert/2` and `insert!/2` take
  `(changeset, opts)`, and `insert_all` takes streams, functions and `%{changesets: ...}`. A stream
  is evaluated once, by Oban.
* Emit plugin module names in their short form, without the BEAM-internal
  `Elixir.` prefix. Both the `oban.plugin` attribute and the plugin span name
  carried the module in a form the exporter renders as `"Elixir.Oban.Plugins.Cron"`.
  The [Configuration Options](../../docs/reference/configuration-options.md)
  reference requires the short form, and Oban itself already stores `worker` that
  way, so the attribute is now `"Oban.Plugins.Cron"` and the span name is now
  `"Oban.Plugins.Cron process"`. Consumers filtering on the prefixed attribute or
  grouping on the prefixed span name must be updated.

### Added

* Internal engine and notifier spans carry `messaging.operation.name`, the Oban operation
  (`fetch_jobs`, `check_meta`, `notify`, ...), so a sampler can tell polling apart from job work.
* Added the `insert: []` option (off by default). Plain `Oban.insert/2` and `Oban.insert_all/2`
  calls record the same producer span `OpentelemetryOban.insert` does (`send <worker>`, or `send`
  with `messaging.batch.message_count` for `insert_all`), from Oban's
  `[:oban, :engine, :insert_job | :insert_all_jobs]` telemetry. With Oban Pro loaded, a global worker
  hook writes the trace context into each job's meta, so jobs link to the trace that enqueued them
  without the `OpentelemetryOban.insert` wrapper. Needs Oban 2.17 or later: on older versions
  `setup/1` raises `ArgumentError`.
* Trace Oban's engine, notifier and peer work (`oban.engine.fetch_jobs`, `oban.engine.complete_job`,
  `oban.peer.election`, ...) as internal spans, so the queries Oban makes have a parent span instead
  of each starting its own trace. Off by default, since Oban polls every queue on every node; turn it on with `internal: []`.
  Inserts are left to `insert: []`, which records them as `send` spans.
* Record the `messaging.process.duration` histogram (seconds) for every job the job handler sees,
  with `messaging.system.name`, `messaging.operation.name`, `messaging.operation.type`,
  `messaging.destination.name` (the queue) and, for failed jobs, `error.type` (the exception module).
  Adds a dependency on `opentelemetry_api_experimental`; recording is a no-op unless the
  `opentelemetry_experimental` SDK is running.
* Added the `queue_metrics: [name: oban_name]` option (off by default). It reports `oban.job.count`
  (jobs by `messaging.destination.name` and `oban.job.state`, from `Oban.Met`) and `oban.queue.lag`
  (seconds since each queue's oldest available job became ready; 0 for a queue any node runs with
  none waiting; `oban.queue.paused` when every node running it has it paused). Only the
  instance's leader reports. A failed read reports nothing for that export instead of crashing
  the metric reader. Needs the optional `:oban_met` dependency.

### Known limitations

* The wrappers and the `insert: []` Oban Pro hook write `traceparent` into each job's `meta`, so a
  unique job with `:meta` in `unique: [fields: ...]` never conflicts with an earlier traced insert.
  Leave `:meta` out of `fields`, as Oban does by default, or narrow it with `keys`.
* A job's `process` span links to a different span depending on how it was inserted: the `send`
  span with the wrappers, but the span current when the job was built with `new/2` with the
  `insert: []` Oban Pro hook, which runs before the insert. Without Oban Pro, `insert: []`
  records `send` spans but propagates no trace context.
* A rejected insert is classified from the changeset passed in, since Oban's insert telemetry
  doesn't carry the one it returns: a valid changeset the database rejects, such as on a check
  constraint, is `_OTHER`.
* An insert that fails before Oban's engine runs, such as one naming an Oban instance that isn't
  running, gets a `send` span only through the wrappers. `Ecto.Multi` inserts get one only
  through `insert: []`.

### Fixed

* With `span_relationship: :link` (the default) or `:none`, the `process` span is a root even when
  the job's process context already holds a span, such as an unsampled `oban.engine.fetch_jobs`
  inherited from the queue producer, which used to drop the job span and everything under it.
  The rest of the context, such as baggage, stays current in the job.
* With `span_relationship: :child`, a job with no propagated trace context starts a root `process`
  span, as with `:none`, instead of a child of whatever span was current, which could be an
  unsampled one that dropped the job span.
* `:stop` and `:exception` events in a process that never saw the job's `:start` are ignored. Oban
  emits them from a fresh task when a job times out or crashes; under a context implementation that
  inherits from `$callers`, that task holds the queue producer's span, which got the job's
  `error.type` and `oban.job.duration_us`.
* A job that leaves another context attached when it returns still records
  `oban.job.duration_us` and `oban.job.queue_time_us` on its `process` span.
* A job run in the caller's process, such as by `Oban.Testing.perform_job/3` or
  `Oban.drain_queue/2`, leaves the caller's context, current span and baggage included, as it was,
  whether the job succeeds or raises, in every `span_relationship`. With `:child`, the job's
  propagated context no longer stays current in the caller after the job.
* The `insert: []` handler never raises, so `:telemetry` never detaches it: a span it can't name
  or record is logged as a warning, and the insert goes on as it would without the handler.
* The wrappers return or raise exactly what `Oban` does, such as for a job whose `meta` is `nil`
  or whose worker isn't a string, and log a failure to record their span as a warning.
* A job id that isn't an integer no longer raises from `send` or `process` spans; a string id is
  recorded as `messaging.message.id`.
* Stop crashing and detaching the job handler for jobs run with `testing: :inline`.
  Such jobs are never persisted, so their `inserted_at`, `scheduled_at` and
  `attempted_at` timestamps are `nil`; the matching `oban.job.*_at` attributes
  are now omitted instead.
* A job whose `meta` is `nil` no longer crashes the job start handler, which `:telemetry` then
  detached, leaving every later job on the node without a `process` span. The `insert: []`
  worker hook writes the trace context into such a job's `meta` too, where it used to log a
  warning and propagate nothing.
* Report the `oban.plugins.*_count` attributes again on Oban 2.24 and later.
  Oban 2.24 renamed `Oban.Plugins.Cron`, `Oban.Plugins.Lifeline`,
  `Oban.Plugins.Pruner` and `Oban.Plugins.Reindexer` to the top level and made
  the old names deprecated delegates. Because Oban runs the renamed module even
  when a legacy name is configured, plugin telemetry metadata reports the new
  name, which no longer matched the pattern `OpentelemetryOban.PluginHandler`
  matched on. The `oban.plugins.*_count` attributes were silently dropped for
  every plugin on Oban 2.24+, regardless of which module name was configured.

* Fix `OpentelemetryOban.PluginHandler` crashing with `:badarg` when an
  `Oban.Plugins.Cron` (or `Oban.Pro.Plugins.DynamicCron`) `[:oban, :plugin, :stop]`
  event carries no `:jobs` in its metadata. Oban omits `:jobs` when the scheduled
  insert fails (e.g. a transient DB error), so `length(metadata[:jobs])` raised on
  `nil` and `:telemetry` detached the handler, silently disabling plugin tracing
  until the next restart. `jobs_count` now defaults to `0`.

* Report the real discarded and rescued counts for `Oban.Plugins.Lifeline` and
  `Oban.Pro.Plugins.DynamicLifeline`. Both read `:discarded_count` and
  `:rescued_count`, which Oban does not emit; the plugins report the
  `:discarded_jobs` and `:rescued_jobs` lists instead. The attributes were
  therefore always `nil`, which the exporter shipped as the string `"nil"` rather
  than as a count.

* Record `exception.message` on the `exception` event of plugin spans.
  `OpentelemetryOban.PluginHandler` recorded exceptions through
  `:otel_span.record_exception/5`, whose Erlang API cannot read an Elixir exception
  struct: it recorded no `exception.message` and an `exception.type` holding an
  inspected Erlang map rather than the exception module. Reasons are now normalised
  with `Exception.normalize/3` and recorded through
  `OpenTelemetry.Span.record_exception/4`. Reasons that cannot be normalised
  (`:throw` and `:exit` kinds) still fall back to the Erlang API.

* Mark plugin spans as errored when a `[:oban, :plugin, :stop]` event carries an
  `:error`. Plugins report failure through the `{:error, meta}` return value of
  `:telemetry.span/3`, which emits a `:stop` event rather than an `:exception`
  event, so a failed plugin run produced a span with an `:unset` status that was
  indistinguishable from success. Every plugin except `Oban.Stager` reports its
  whole `{:error, reason}` return value, so the reason is unwrapped before the
  status description and `error.type` are derived from it. A `nil` reason, which
  `Oban.Plugins.Reindexer` reports on every non-leader node because it has no
  `else` branch, is a no-op rather than a failure and is left unset.

* Read job failure metadata from the documented `:reason` key in
  `OpentelemetryOban.JobHandler`. It matched on `:error`, an undocumented alias
  that Oban emits alongside `:reason`, so the handler would stop matching and
  crash if Oban ever dropped it.

## 1.1.1

### Fixed

* Fixes broken handling and recording of Oban Plugin exceptions

## 1.1.0

### Changed

* Improve `OpentelemetryOban.PluginHandler` Tracer span attributes.
  The Plugin's span introduce a set of attributes prefixed with `oban.`.
  Previously, no attributes were added to the span. The new attributes are:

  * All Plugin:
    * `oban.plugin`
  * `Oban.Plugins.Cron` Plugin:
    * `oban.jobs_count`
  * `Oban.Plugins.Gossip` Plugin:
    * `oban.gossip_count`
  * `Oban.Plugins.Lifeline` Plugin:
    * `oban.discarded_count`
    * `oban.rescued_count`
  * `Oban.Plugins.Pruner` Plugin:
    * `oban.pruned_count`
  * `Oban.Pro.Plugins.DynamicCron` Plugin:
    * `oban.jobs_count`
  * `Oban.Pro.Plugins.DynamicLifeline` Plugin:
    * `oban.discarded_count`
    * `oban.rescued_count`
  * `Oban.Pro.Plugins.DynamicPrioritizer` Plugin:
    * `oban.reprioritized_count`
  * `Oban.Pro.Plugins.DynamicPruner` Plugin:
    * `oban.pruned_count`
  * `Oban.Pro.Plugins.DynamicScaler` Plugin:
    * `oban.scaler.last_scaled_to`
    * `oban.scaler.last_scaled_at`

## 1.0.0

### Changed

* Publish 1.0

### Fixes

* Fix issue with insert_all

## 0.2.0-rc.5

### Changed

* Opentelemetry 1.0 support

## 0.2.0-rc.4

### Changed

* Opentelemetry 1.0.0-rc.4 support

## 0.1.0

* Initial release

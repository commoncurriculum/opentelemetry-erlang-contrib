# Changelog

## Unreleased

### Changed

* Job and insert spans are named after the worker instead of the queue: `process <worker>` and
  `send <worker>`, such as `process MyApp.Workers.SendEmail`. A queue name says nothing about the job
  when one queue runs many workers; the queue stays in `messaging.destination.name`. An `insert_all`
  batch is `send <worker>` when every job has the same worker, and `send` otherwise.
* Plugin spans are `internal` and carry `messaging.system.name: oban`, like the engine, notifier and
  peer spans, so every span of Oban's own machinery shares one kind and system.

### Added

* Internal engine and notifier spans carry `messaging.operation.name`, the Oban operation
  (`fetch_jobs`, `check_meta`, `notify`, ...), so a sampler can tell polling apart from job work.
* Added the `insert: []` option (off by default). Plain `Oban.insert/2` and `Oban.insert_all/2`
  calls record the same producer span `OpentelemetryOban.insert` does (`send <worker>`, or `send`
  with `messaging.batch.message_count` for `insert_all`), from Oban's
  `[:oban, :engine, :insert_job | :insert_all_jobs]` telemetry. With Oban Pro loaded, a global worker
  hook writes the trace context into each job's meta, so jobs link to the trace that enqueued them
  without the `OpentelemetryOban.insert` wrapper. Needs Oban 2.17 or later: on older versions
  `setup/1` raises `ArgumentError`. Adds a dependency on `opentelemetry_process_propagator`.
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

### Changed

* Spans use `messaging.system.name` instead of `messaging.system`, which semantic conventions
  deprecate in its favor. The queue metrics and `messaging.process.duration` already did.
* `messaging.message.id` is the job id as a string, as semantic conventions type it, on both the
  `send` and `process` spans. It was an integer.
* `send` spans record a failed insert the same way through `insert`, `insert!` and `insert_all`,
  whether made with the `OpentelemetryOban` wrappers or plain `Oban` calls under `insert: []`. The
  span gets an error status with no description, as `process` spans do, and `error.type`:
  * An insert the engine rejects is `Ecto.InvalidChangesetError` when the job's changeset is invalid,
    and `_OTHER` otherwise, such as an engine returning `{:error, reason}`. It records no exception
    event, since nothing was raised inside the span. The changeset classified is the one passed
    in, not the one Oban returns, because Oban's insert stop telemetry doesn't carry the result:
    a valid changeset the database rejects, such as on a check constraint, is `_OTHER` on both
    paths, even though `insert!` then raises `Ecto.InvalidChangesetError`.
  * An exception raised during the insert, such as a `Postgrex.Error`, is recorded as an exception
    event (`exception.type`, `exception.message` and `exception.stacktrace`) and its module is the
    `error.type`.

  For the wrappers this changes:
  * `OpentelemetryOban.insert` returning `{:error, reason}` marks the span as an error; it left
    the status unset.
  * `OpentelemetryOban.insert!` raises after its span ends, as `Oban.insert!` does, so a rejected
    insert records the same as `OpentelemetryOban.insert` and no exception event.
  * `OpentelemetryOban.insert` and `OpentelemetryOban.insert_all` record an exception they raise;
    they recorded nothing.
  * `OpentelemetryOban.insert_all` sets `messaging.batch.message_count` to the number of jobs
    inserted, and updates the span name to match them, as the `insert: []` handler does.
  * A failure while recording a wrapper's span is logged as a warning instead of raising after
    the job was inserted, as the `insert: []` handler already did.
  * `OpentelemetryOban.insert/2` and `OpentelemetryOban.insert!/2` take `(changeset, opts)`, and
    `OpentelemetryOban.insert_all` takes a stream, a function, or a `%{changesets: ...}` wrapper of
    either, as the `Oban` functions do. They raised `FunctionClauseError`. A stream is evaluated
    once, by Oban. `OpentelemetryOban.insert!` given something other than a changeset raises
    `FunctionClauseError`, as `Oban.insert!` does.
  * An `insert_all` given `%{changesets: list}` is named and counted before the insert on both
    paths, so one that raises records the same span either way.

### Known limitations

* The wrappers, and the `insert: []` Oban Pro hook, write `traceparent` into each job's `meta`,
  so every traced insert has different `meta`. A unique job whose `unique: [fields: ...]` includes
  `:meta` therefore never conflicts with an earlier traced insert. This was already true of the
  wrapper before this release. Leave `:meta` out of `fields`, as Oban's default does, or name
  the `meta` keys to compare in `keys` (`unique: [fields: [:args, :meta], keys: [:id, :slug]]`);
  `keys` narrows both `args` and `meta`, and `meta` is then matched by containment, so
  `traceparent` no longer counts. A `keys` list naming none of the job's `meta` keys still never
  conflicts.

### Fixed

* `OpentelemetryOban.insert`, `insert!` and `insert_all` (lists, streams, functions and
  `%{changesets: ...}` wrappers) insert a job whose `meta` is `nil`, as `Oban` does, writing the
  trace context into an empty map. They raised `Protocol.UndefinedError`. A `meta` that is
  neither `nil` nor a map, or a changeset trace context can't be written into, is passed to Oban
  untouched instead of raising, and so is an improper list.
* The `insert: []` handler doesn't raise when it starts a span, so odd input, such as
  `Oban.insert_all([job | :improper])`, can't make `:telemetry` detach it for the rest of the
  node's life. The insert raises as it would without the handler, and its `send` span records
  the exception.
* Stop crashing and detaching the job handler for jobs run with `testing: :inline`.
  Such jobs are never persisted, so their `inserted_at`, `scheduled_at` and
  `attempted_at` timestamps are `nil`; the matching `oban.job.*_at` attributes
  are now omitted instead.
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

### Changed

* Emit plugin module names in their short form, without the BEAM-internal
  `Elixir.` prefix. Both the `oban.plugin` attribute and the plugin span name
  carried the module in a form the exporter renders as `"Elixir.Oban.Plugins.Cron"`.
  The [Configuration Options](../../docs/reference/configuration-options.md)
  reference requires the short form, and Oban itself already stores `worker` that
  way, so the attribute is now `"Oban.Plugins.Cron"` and the span name is now
  `"Oban.Plugins.Cron process"`. Consumers filtering on the prefixed attribute or
  grouping on the prefixed span name must be updated.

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

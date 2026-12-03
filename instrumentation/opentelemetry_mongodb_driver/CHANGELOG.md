# Changelog

## Unreleased

### Breaking Changes

* Spans come from the driver's `[:mongodb_driver, :execution]` event, in the process that ran
  the command, so they are children of that process's span (or, in a task, of its caller's
  span). The `EventMonitor` process and the application module are gone.
* A command run for a caller that has not used its context yet, such as a fresh `Task`, is a
  child of the span that caller inherits from its `$callers`, not a root span. Needs
  `opentelemetry_api` `1.5.1-cc.1` from commoncurriculum/opentelemetry-erlang (its
  `otel_ctx:get_current/1`) and this repository's `opentelemetry_telemetry`. Drops the
  `opentelemetry_process_propagator` dependency.
* Attributes follow the stable database semantic conventions: `db.system.name`,
  `db.namespace`, `db.collection.name`, `db.operation.name`, `db.response.status_code` and
  `error.type`. Spans are named `{db.operation.name} {db.collection.name}`.
* The `:db_statement` option is replaced by `query_sanitization` and `opt_out_attrs`, the names
  OpenTelemetry Java and upstream `opentelemetry_ecto` use. `db.query.text` records the whole
  command with every value replaced by `?` by default, the whole command with
  `query_sanitization: false`, and nothing with `opt_out_attrs: [DBAttributes.db_query_text()]`.
* A failed span's status description is its error code, not the error message, which can
  hold the command's values.

### Features

* Record the `db.client.operation.duration` histogram.

## 0.1.1

### Bug fixes

* Report errors via OpenTelemetry SetStatus API instead of custom
  attributes

## 0.1.0

* Initial release

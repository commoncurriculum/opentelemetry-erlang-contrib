# Changelog

## Unreleased

### Breaking Changes

* Spans come from the driver's `[:mongodb_driver, :execution]` event, in the process that ran
  the command, so they are children of that process's current context. The `EventMonitor`
  process and the application module are gone.
* A command run for a fresh `Task` is a child of the span the `Task` inherits by the rule in
  [Context propagation](../../docs/reference/context-propagation.md), not a root span. Needs
  `opentelemetry_api` `1.5.2-cc.1` from commoncurriculum/opentelemetry-erlang and this
  repository's `opentelemetry_telemetry`; drops `opentelemetry_process_propagator`.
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
* Spans carry `mongodb.response.size`, the size on the wire of the last reply message, from the driver's
  command stop event.
* Spans carry `db.response.returned_rows`, the documents a cursor batch or a `findAndModify`
  returned, from the driver's command stop event.

## 0.1.1

### Bug fixes

* Report errors via OpenTelemetry SetStatus API instead of custom
  attributes

## 0.1.0

* Initial release

# Changelog

## Unreleased

  * A query in a `Task` is a child of the span the `Task` inherits by the rule in [Context propagation](../../docs/reference/context-propagation.md). Needs `opentelemetry_api` `1.5.2-cc.1` from commoncurriculum/opentelemetry-erlang; drops the unused `opentelemetry_process_propagator` dependency.

## v0.2.0

  * Rename `OpenTelemetryXandra` to `OpentelemetryXandra` (notice the case change) to be in line with other libraries in this collection.
  * Rename `OpenTelemetryXandra.setup/1` to `OpentelemetryXandra.attach/1`.
  * Rename the `query_parser_fun` type to `operation_parser_fun`.
  * Rename the `:query_parser` option to `:operation_parser`.

## v0.1.0

First release.

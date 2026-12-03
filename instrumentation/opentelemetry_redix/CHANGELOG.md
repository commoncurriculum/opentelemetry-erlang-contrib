# Changelog

## Unreleased

### Changed

* A command span's parent is the current context, which a `Task` inherits by the rule in
  [Context propagation](../../docs/reference/context-propagation.md). The handler no longer
  attaches its first `$callers`' context, needs `opentelemetry_api` `1.5.2-cc.1` from
  commoncurriculum/opentelemetry-erlang, and drops `opentelemetry_process_propagator`.

## 0.2.0

### Changed

* Update OpenTelemetry API and Semantic Conventions

## 0.1.1

### Bug fixes

* Report errors via OpenTelemetry SetStatus API instead of custom
  attributes

## 0.1.0

* Initial release

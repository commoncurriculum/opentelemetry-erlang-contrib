# Changelog

## Unreleased

### Changed

* A command span's parent is the current context. The handler no longer reads its first
  `$callers`' context and attaches it; it needs an `opentelemetry_api` whose current context
  inherits a `$callers` ancestor's (commoncurriculum/opentelemetry-erlang). Drops the
  `opentelemetry_process_propagator` dependency.

## 0.2.0

### Changed

* Update OpenTelemetry API and Semantic Conventions

## 0.1.1

### Bug fixes

* Report errors via OpenTelemetry SetStatus API instead of custom
  attributes

## 0.1.0

* Initial release

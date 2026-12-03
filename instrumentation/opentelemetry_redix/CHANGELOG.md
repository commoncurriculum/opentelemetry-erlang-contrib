# Changelog

## Unreleased

### Changed

* A command span's parent is the current context. The handler no longer reads its first
  `$callers`' context and attaches it, and drops the `opentelemetry_process_propagator`
  dependency. It needs `opentelemetry_api` `1.5.1-cc.1` from commoncurriculum/opentelemetry-erlang.
  In that API a process inherits its context once, at its first context read or write, from the
  first of its `$callers` that has used its own context. The walk skips callers that have never
  used theirs and stops at a caller that has exited or is on another node, so a fire-and-forget
  `Task` whose caller exited before the task's first context operation starts a new trace.

## 0.2.0

### Changed

* Update OpenTelemetry API and Semantic Conventions

## 0.1.1

### Bug fixes

* Report errors via OpenTelemetry SetStatus API instead of custom
  attributes

## 0.1.0

* Initial release

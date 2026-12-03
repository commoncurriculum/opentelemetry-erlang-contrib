# Changelog

## Unreleased

### Changed

- `dataloader.run` and `dataloader.batch` spans are children of the current context. The handlers
  no longer look up a `$callers` context and attach it (they never detached it), and they drop the
  `opentelemetry_process_propagator` dependency. They need `opentelemetry_api` `1.5.1-cc.1` from
  commoncurriculum/opentelemetry-erlang. In that API a process inherits its context once, at its
  first context read or write, from the first of its `$callers` that has used its own context.
  The walk skips callers that have never used theirs and stops at a caller that has exited or is
  on another node, so a fire-and-forget `Task` whose caller exited before the task's first
  context operation starts a new trace.

## 0.1.0

### Features

- Initial release

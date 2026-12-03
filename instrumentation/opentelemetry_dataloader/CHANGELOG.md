# Changelog

## Unreleased

### Changed

- `dataloader.run` and `dataloader.batch` spans are children of the current context, which a
  `Task` inherits by the rule in [Context propagation](../../docs/reference/context-propagation.md).
  The handlers no longer attach a `$callers` context (they never detached it), need
  `opentelemetry_api` `1.5.2-cc.1` from commoncurriculum/opentelemetry-erlang, and drop
  `opentelemetry_process_propagator`.

## 0.1.0

### Features

- Initial release

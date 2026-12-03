# Changelog

## Unreleased

### Changed

- `dataloader.run` and `dataloader.batch` spans are children of the current context. The handlers
  no longer look up a `$callers` context and attach it, which they never detached; they need an
  `opentelemetry_api` whose current context inherits a `$callers` ancestor's
  (commoncurriculum/opentelemetry-erlang). Drops the `opentelemetry_process_propagator` dependency.

## 0.1.0

### Features

- Initial release

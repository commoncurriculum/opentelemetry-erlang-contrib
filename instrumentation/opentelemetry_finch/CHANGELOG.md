# Changelog

## Unreleased

### Added

* Added the `opt_in_attrs` setup option: opt-in attributes recorded on every request, in addition
  to a request's own `opt_in_attrs`.
* `http.request.body.size` and `http.response.body.size` are measured from the body Finch holds,
  so they are recorded without a `content-length` header. A streamed request body still reads
  `content-length`.
* A Req request without `into:` records response headers and `http.response.body.size`, like a
  `Finch.request/3` response. A Req request with `into:` a collectable records its status.
* Added the `pool_metrics: [name: finch_name, pools: [:default | url]]` setup option. It reports
  `http.client.open_connections` (`http.connection.state` `active`) for each HTTP/1 pool started
  with `start_pool_metrics?: true`, by `server.address`, `server.port` and `url.scheme`. A Unix socket
  pool reports its socket path as `server.address`, without `server.port`. Adds a dependency on
  `opentelemetry_api_experimental`.
  `pool_metrics` requires finch 0.22 or later: on older finch, `setup/1` raises `ArgumentError`.
  `setup/1` also raises `ArgumentError` when a pool is neither `:default` nor a URL with a scheme.
  Spans don't depend on pool metrics support and work with finch 0.15 or later.

### Changed

* Open the request span at `[:finch, :request, :start]` and end it at `:stop` or `:exception`,
  so its parent is the context current when the request starts. Open spans are kept in
  `opentelemetry_telemetry`'s span store under the event's `telemetry_span_context`, so requests
  that overlap in one process stay apart, and a span whose process exits before the request
  ends is ended with `error.type` `_OTHER`. A request that raises now gets a span, with the
  exception recorded and `error.type` set. Adds a dependency on `opentelemetry_telemetry`, whose
  application must be started before `setup/1`, and requires telemetry 1.1 or later. The
  telemetry handler id is now `{OpentelemetryFinch, :request}`.
* Takes `opentelemetry_telemetry` (for its span store) from this repository at the same ref as the
  database instrumentations, and needs `opentelemetry_api` `1.5.2-cc.1` from
  commoncurriculum/opentelemetry-erlang; see
  [Context propagation](../../docs/reference/context-propagation.md).
* Declare finch as an optional dependency, `>= 0.15.0`
* Require Elixir 1.12, which `opentelemetry_semantic_conventions` 1.27 already requires
* Replace deprecated `OpenTelemetry.SemanticConventions.Trace` attributes with `opentelemetry_semantic_conventions` >= v1.27.0 modules (`HTTPAttributes`, `ServerAttributes`, `URLAttributes`)

### Fixed

* Leave the span status description unset for 4xx and 5xx responses, since the reason is inferable from `http.response.status_code`

## 0.3.0

### Changed

* Update OpenTelemetry API and Semantic Conventions

## 0.2.0

* Span attributes update

## 0.1.0

* Initial release

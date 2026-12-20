# Changelog

## Unreleased

### Added

* An HTTP/1.1 request that upgraded to another protocol, such as a WebSocket, records `http.response.status_code` 101.
* `redact_query_values` option. Set it to `true` to replace every value in `url.query` with `REDACTED`, keeping the keys, so credentials in query strings stay out of stored telemetry. Default: `false`.
* The `http.server.active_requests` UpDownCounter, with `http.request.method` and `url.scheme`. It depends on `opentelemetry_api_experimental`, and records nothing unless the `opentelemetry_experimental` SDK is running.
* `client_address` option. Set it to `false` to leave `client.address` off server spans, for example to keep IP addresses out of stored telemetry. Default: `true`.

### Fixed

* Record `http.server.active_requests` from its own telemetry handler. It was recorded inside the span handler, so a metrics failure (such as the metrics SDK having stopped) made `telemetry` detach the span handler and tracing stopped until the next `setup/1`.

* Set the span status to error when the client closes the socket or the connection fails before a response is sent, and for early errors. Cowboy gives the reason as an atom, so `opentelemetry:status/2` returned `undefined` and the status stayed unset.

# v1.0.0

NOTE: This release includes numerous breaking changes with implementation
of Semantic Conventions introduced in v1.20. The full list of changes
are enumerated in the [HTTP Stability Migration Guide](https://opentelemetry.io/docs/specs/semconv/non-normative/http-migration/).

### Changed

* Semantic Conventions v1.26.0 compliance
* Added public endpoint settings for determining whether to continue a trace or create a link

## v0.3.0

### Changed

* Dependency maintenance release

## v0.2.1

### Fixes

* Set span kind as server

## v0.2.0

### Fixes

* Handle binary resp_status from Cowboy
* Fix status code attribute naming to match spec
* Only mark 5xx level status codes as errored

## v0.2.0-beta.1

### Changed

* Opentelemetry 1.0 support

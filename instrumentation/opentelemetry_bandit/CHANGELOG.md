# Changelog

## Unreleased
### Added
- `client_address` option. Set it to `false` to leave `client.address` off server spans, for example to keep IP addresses out of stored telemetry. Default: `true`.
- `redact_query_values` option. Set it to `true` to replace every value in `url.query` with `REDACTED`, keeping the keys, and every parameter that has no value, so credentials in query strings stay out of stored telemetry. Default: `false`.
### Changed
- `error.type` of a malformed request is only the kind of error, such as `Request line HTTP error`. It no longer quotes the request, which can hold credentials.

## [0.1.4] - 2023-12-14
### Changed
- Prepare to the public release

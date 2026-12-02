# Changelog

## Unreleased

### Features

* `otel_telemetry_spans` keeps spans whose start and stop events fire in different processes,
  and ends the spans of callers that exit before their stop.
* `otel_db_client` writes the operation in a span name in SCREAMING_SNAKE_CASE (`FIND_AND_MODIFY users`,
  `CREATE_TABLE users`); `db.operation.name` keeps the database's own spelling.

### Fixes

* `otel_db_query_text` takes the statement's dialect (`postgresql` or `clickhouse`) and reads it
  with a lexer transcribed from that database's own (Postgres `scan.l`, ClickHouse `Lexer.cpp`),
  for both `db.query.text` and `db.query.summary`. Only comments, identifiers, keywords,
  operators, punctuation and bind parameters are kept; text the database's lexer rejects, an
  unterminated literal, or a Postgres string whose end depends on `standard_conforming_strings`
  hides the rest of the statement. Nested comments, ClickHouse `#` and `//` comments, heredocs,
  `x'…'` strings and backslash-escaped identifiers, Postgres dollar quotes and identifiers with
  non-ASCII bytes, and numbers with `_`, `0b`, `0o` or `0x` (such as `0x1e--'`) no longer expose
  a literal, and a statement that is not valid UTF-8 no longer loses its attributes. Postgres
  `E'a\nb'`, `B'…'`, `X'…'` and `U&'…'` are now a single `?`, and ClickHouse `t.1` is `t.?`.
  A ClickHouse `INSERT`'s data after `VALUES` or `FORMAT <name>`, which the format's reader reads
  rather than `Lexer.cpp`, is one `?` and is left out of the summary; `INSERT INTO FUNCTION f(…)`
  names `f`. A Postgres escape string with a backslash right after a byte of 0x80 or above, which
  in a client encoding such as SJIS may be half of a character, hides the rest of the statement.

* `otel_db_client` parents a query on the nearest of `$callers` with a context, not only the first.
  A process that only relays work, such as the server Cachex 4.1 runs a fetch fallback under, no
  longer turns the query into a root span.

* Do not attempt to end a span with if the ctx is undefined.

## 1.0.0-beta.7

### Changes

* OpenTelemetry 1.0 support

## 1.0.0-beta.6

### Changes

* OpenTelemetry 1.0.0-rc.4 support

## 1.0.0-beta.4

### Changes

* OpenTelemetry 1.0.0-rc.3 support

## 1.0.0-beta.3

### Changes

* telemetry v1.0.0 required

## 1.0.0-beta.2

### Breaking Changes

* The internal ctx handling mechanisms have been removed from the public API and replaced with more meaningful span operation functions to provide better abstractions

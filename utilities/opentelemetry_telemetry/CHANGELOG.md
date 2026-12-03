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
  A ClickHouse INSERT stops being read where its data starts, so `values(…)` and `format(…)` in
  an `INSERT … SELECT` stay SQL, and a heredoc before the data hides the rest, since the server
  looks for its closing tag only within `max_query_size`. A Postgres `SET` of a configuration
  parameter hides everything after the parameter's name, which may be followed by a bare name
  such as `SET app.key = hunter2` or `ALTER ROLE r SET ROLE hunter2`, also after a name `update`
  (`ALTER FUNCTION update SET …`): only an UPDATE that starts a statement or clause has
  assignments. Every argument of a ClickHouse call whose arguments the server's
  `FunctionSecretArgumentsFinder` may hide is a `?`, wherever the call is, since the server reads
  a name there as a string, so a password may be written as one:
  `FROM t, postgresql('host:5432', db, t, user, hunter2)`, `SOURCE(CLICKHOUSE(… PASSWORD hunter2))`,
  `SETTINGS base_backup = S3(…)`, `SETTINGS disk = disk(…, secret_access_key = hunter2)`. Other
  calls, such as `CAST(x AS Tuple(…))`, keep their names. A ClickHouse query parameter such as
  `{$1:Decimal(18, 4)}` is kept whole, its type's arguments included.
* `db.query.summary` names operations uppercased and targets with each part of a name unquoted,
  as before (`select * from "oban_jobs"` gives `SELECT oban_jobs`), and is cut at whole parts. `FOR UPDATE`, `ON CONFLICT DO UPDATE` and a `MERGE`'s actions are no longer
  operations, an operation inside a statement counts only where a query starts, `FROM` inside
  `extract(…)`, `trim(…)` or `IS DISTINCT FROM` and ClickHouse `ARRAY JOIN` name no table, and
  `TRUNCATE a, b`, `DROP TABLE a, b`, `CREATE INDEX … ON t`, `DELETE … USING` and `CALL p` name
  their targets.
* `db.collection.name` is the statement's target when it names exactly one, as before
  (`SELECT dummy FROM system.one` gives `system.one`, whatever the source); otherwise it is the
  caller's source, so a statement naming several tables now gets one too. The lexer is `otel_db_lexer` with `otel_db_lexer_pg` and
  `otel_db_lexer_ch`, and the summary is `otel_db_summary`; `otel_db_query_text:sql/3` and
  `summary/2` are gone.

* `otel_db_client` parents a query on `otel_ctx:get_current(Caller)`, its own process's current
  context or, for a query a driver runs on behalf of another process, that process's. It no longer
  walks `$callers` or reads another process's dictionary itself, and drops the
  `opentelemetry_process_propagator` dependency. It needs `opentelemetry_api` `1.5.1-cc.1` from
  commoncurriculum/opentelemetry-erlang, which `rebar.config` now names. In that API a process
  inherits its context once, at its first context read or write, from the first of its
  `$callers` that has used its own context. The walk skips callers that have never used theirs,
  such as a process that only relays work, and stops at a caller that has used its context and
  holds none, or that has exited or is on another node. So a fire-and-forget `Task` whose caller
  exited before the task's first context operation starts a new trace. `get_current(Caller)`
  applies the same rule to a `Caller` that has not used its context yet, without writing into it,
  so a MongoDB command sent from a fresh `Task` is a child of the span that `Task` inherits.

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

# Context propagation

How a `:telemetry` handler finds the parent of the span it starts, in the
packages built on `opentelemetry_api` `1.5.2-cc.1` from
[commoncurriculum/opentelemetry-erlang](https://github.com/commoncurriculum/opentelemetry-erlang).

## The rule

A process inherits its context once, at its first context read or write
(`attach/1` included):

- It takes the current context of the first process in its `$callers` that
  has used its own context.
- Callers that have never used their context are skipped.
- A caller that has exited, or is not a pid on the local node, stops the
  walk: the process starts with an empty context.
- A caller that has used its context and holds none, such as one that called
  `OpenTelemetry.Ctx.clear/0`, also gives an empty context.

After that first operation the process holds its own context, and later
changes in its callers do not reach it.

So a `Task` started under a span is a child of that span without any wrapper.
A fire-and-forget `Task` whose direct caller exited before the task first used
its context starts a new trace; such code should capture the context with
`OpenTelemetry.Ctx.get_current/0` and attach it in the task.

## Another process's context

`OpenTelemetry.Ctx.get_current(pid)` (`otel_ctx:get_current/1`) returns
another process's current context: its own, or, if it has not used one yet,
the one it would inherit by the rule above, read without writing into it. An
exited or remote process, or a term that is not a pid, gives an empty context;
it never raises.

## What handlers do

A handler that runs in the process that emitted the event starts its span
under the current context. It does not walk `$callers` or attach a context it
found there: the API has already done that, by the rule above.

A handler that runs in a driver's process on behalf of a caller, such as a
MongoDB command, starts its span under `get_current(Caller)`.
`otel_db_client` in `opentelemetry_telemetry` does both.

## Dependencies in a consuming app

Each library here declares the fork's `opentelemetry_api` with `override: true`
because its other dependencies, such as the SDK, the exporter and Hex's
`opentelemetry_telemetry`, declare the Hex package, and Mix refuses one
dependency from two sources unless one overrides the other. An app that
combines these libraries with its own Hex packages meets the same conflict, so
it declares the override too.

These packages require `opentelemetry_api` `== 1.5.2-cc.1` from the fork, but
the SDK, the exporter and other Hex packages require the Hex
`opentelemetry_api`, so the app's own `mix.exs` must override it:

```elixir
{:opentelemetry_api, "== 1.5.2-cc.1",
 github: "commoncurriculum/opentelemetry-erlang",
 ref: "<the ref these packages pin>",
 sparse: "apps/opentelemetry_api",
 override: true},
```

`otel_db_client` and the span store `otel_telemetry_spans` exist only in this
repository's `opentelemetry_telemetry`. Postgrex, ch, MongoDB and Finch, which
use them, take it from here; packages that need only what Hex has, such as
Oban, Dataloader, Xandra and Phoenix, take it from Hex. An app that combines
the two must override it with this repository's:

```elixir
{:opentelemetry_telemetry,
 github: "commoncurriculum/opentelemetry-erlang-contrib",
 ref: "<the ref these packages pin>",
 sparse: "utilities/opentelemetry_telemetry",
 override: true},
```

Use the same refs the packages' own `mix.exs` files pin; CI checks that they
agree across this repository.

## Packages

| Package | Parent of its spans |
| ------- | ------------------- |
| `opentelemetry_ecto` | current context |
| `opentelemetry_redix` | current context |
| `opentelemetry_dataloader` | current context |
| `opentelemetry_oban` | `send` spans: current context, which the `insert` worker hook also writes into the job's meta |
| `opentelemetry_xandra` | current context |
| `opentelemetry_finch` | current context |
| `opentelemetry_telemetry` (`otel_db_client`) | `get_current(Caller)` |
| `opentelemetry_postgrex`, `opentelemetry_ch`, `opentelemetry_mongodb_driver` | through `otel_db_client` |

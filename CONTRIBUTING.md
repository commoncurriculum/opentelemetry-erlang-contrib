## Contributing

### Library Inclusion in the Erlang Contrib Repository Policy

Maintaining libraries can be a demanding task. Due to the limited number of maintainers, any library added to the
contrib repository must have an OpenTelemetry CNCF Erlang Contrib Approver or Maintainer as a sponsor. [Becoming a member](https://github.com/open-telemetry/community/blob/main/guides/contributor/membership.md) and approver is a simple
process. Following approval, the library can be merged and you will be added as a codeowner for it.

This policy has been enacted to be respectful of the maintainers' time and to ensure users get timely responses
and regular updates. We want as many libraries to be under the official umbrella but need your commitment to
make that happen.

### CI

Every package directory under `instrumentation/`, `utilities/` and `propagators/` is tested by the `test` job
in `.github/workflows/elixir.yml` (if it has a `mix.exs`) and `.github/workflows/erlang.yml` (if it has a
`src/*.app.src`), on every OTP/Elixir version in `.github/elixir-test-matrix.json` or
`.github/erlang-test-matrix.json`. A pull request or push to `main` runs only the packages it changes; the weekly
schedule and manual runs test every package. A job fails if its tests report no test run.

A new package needs no CI change unless it needs something other than `package_defaults`: service containers
(`services`, as in a workflow's `services:`), an environment (`env`), variants (`variants`, each with a
`variant` name and its own `env`), other compile flags, or no tests (`tests: false`). Add those under `packages`
in the matrix JSON.

### Test Matrix Updates

As new OTP and Elixir versions are released, update `otp_version`, `elixir_version`, `include` and `exclude` in
`.github/elixir-test-matrix.json` and `.github/erlang-test-matrix.json`.

## Checklist

Use the following checklists as templates when opening a pull request.

### General

- [ ] All tests pass (`mix test`)
- [ ] Code compiles without warnings (`mix compile --warnings-as-errors`)
- [ ] Dialyzer passes (`mix dialyzer`)
- [ ] Includes a `CHANGELOG.md` entry describing the change

### Instrumentation Packages

- [ ] Follows the [Trace Semantic Conventions](https://opentelemetry.io/docs/specs/semconv/general/trace/)
- [ ] Follows the [Configuration Options](./docs/reference/configuration-options.md) reference for standard option naming and behavior
- [ ] Uses `opentelemetry_semantic_conventions` for attribute keys
- [ ] Options are validated with [NimbleOptions](https://hexdocs.pm/nimble_options)

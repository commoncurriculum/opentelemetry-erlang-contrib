defmodule OpentelemetryFinch.MixProject do
  use Mix.Project

  @version "0.3.0"

  def project do
    [
      app: :opentelemetry_finch,
      description: description(),
      version: @version,
      elixir: "~> 1.12",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),
      package: package(),
      source_url:
        "https://github.com/open-telemetry/opentelemetry-erlang-contrib/tree/main/instrumentation/opentelemetry_finch",
      docs: [
        source_url_pattern:
          "https://github.com/open-telemetry/opentelemetry-erlang-contrib/blob/main/instrumentation/opentelemetry_finch/%{path}#L%{line}",
        main: "OpentelemetryFinch",
        extras: ["README.md"]
      ]
    ]
  end

  defp description do
    "Trace Finch request with OpenTelemetry."
  end

  defp package do
    [
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" =>
          "https://github.com/open-telemetry/opentelemetry-erlang-contrib/tree/main/instrumentation/opentelemetry_finch",
        "OpenTelemetry Erlang" => "https://github.com/open-telemetry/opentelemetry-erlang",
        "OpenTelemetry Erlang Contrib" =>
          "https://github.com/open-telemetry/opentelemetry-erlang-contrib",
        "OpenTelemetry.io" => "https://opentelemetry.io"
      }
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:telemetry, "~> 1.1"},
      {:opentelemetry_api, "== 1.5.2-cc.1",
       github: "commoncurriculum/opentelemetry-erlang",
       ref: "7388ff836770a0e53f084d3b4ff09ba707317883",
       sparse: "apps/opentelemetry_api",
       override: true},
      {:opentelemetry_api_experimental, "~> 0.6.0"},
      {:opentelemetry_semantic_conventions, "~> 1.27"},
      {:opentelemetry_telemetry,
       github: "commoncurriculum/opentelemetry-erlang-contrib",
       ref: "3bd71487959b01da3f267d156a4f903c80d4c502",
       sparse: "utilities/opentelemetry_telemetry"},
      {:opentelemetry, "== 1.7.0", only: [:dev, :test]},
      {:opentelemetry_exporter, "== 1.11.0", only: [:dev, :test]},
      {:opentelemetry_experimental, "== 0.6.0", only: [:dev, :test]},
      {:otel_http, "~> 0.2"},
      {:nimble_options, "~> 1.1"},
      {:ex_doc, "== 0.40.5", only: [:dev], runtime: false},
      {:finch, finch_requirement(Mix.env()), optional: true},
      {:dialyxir, "== 1.4.9", only: [:dev, :test], runtime: false},
      {:bypass, "== 2.1.0", only: :test},
      {:req, "== 0.7.5", only: :test}
    ]
  end

  # FINCH_VERSION pins the finch the test suite runs against; mix.lock pins it otherwise. Hex builds the
  # package from the dev deps, so the pin stays out of dev to keep the published requirement.
  defp finch_requirement(:test) do
    case System.get_env("FINCH_VERSION", "locked") do
      "locked" -> ">= 0.15.0"
      version -> "== #{version}"
    end
  end

  defp finch_requirement(_env), do: ">= 0.15.0"
end

defmodule OpentelemetryXandra.MixProject do
  use Mix.Project

  @version "0.2.0"
  @description "Trace Xandra queries with OpenTelemetry."
  @repo_url "https://github.com/open-telemetry/opentelemetry-erlang-contrib"
  @folder_url "https://github.com/open-telemetry/opentelemetry-erlang-contrib/tree/main/instrumentation/opentelemetry_xandra"

  def project do
    [
      app: :opentelemetry_xandra,
      description: @description,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      deps: deps(),

      # Docs
      source_url: @folder_url,
      docs: [
        source_url_pattern: "#{@folder_url}/%{path}#L%{line}",
        main: "OpentelemetryXandra",
        extras: ["README.md"]
      ],

      # Hex
      package: [
        licenses: ["Apache-2.0"],
        links: %{
          "GitHub" => @folder_url,
          "OpenTelemetry Erlang" => "https://github.com/open-telemetry/opentelemetry-erlang",
          "OpenTelemetry Erlang Contrib" => @repo_url,
          "OpenTelemetry.io" => "https://opentelemetry.io"
        }
      ]
    ]
  end

  def application do
    [
      extra_applications: []
    ]
  end

  defp deps do
    [
      # Dev and test dependencies
      # override until a Xandra release allows decimal ~> 3.0 (already relaxed on main)
      {:decimal, "== 3.2.0", only: [:dev, :test], override: true},
      {:ex_doc, "== 0.40.5", only: :dev},
      {:opentelemetry, "== 1.7.0", only: [:dev, :test]},
      {:opentelemetry_exporter, "== 1.11.0", only: [:dev, :test]},
      {:xandra, "== 0.20.0", only: [:dev, :test]},

      # Library dependencies
      {:opentelemetry_api, "== 1.5.1-cc.1",
       github: "commoncurriculum/opentelemetry-erlang",
       ref: "6dac254d251616b69212fa5d206cd8faa7979697",
       sparse: "apps/opentelemetry_api",
       override: true},
      {:opentelemetry_telemetry,
       github: "commoncurriculum/opentelemetry-erlang-contrib",
       ref: "3bd71487959b01da3f267d156a4f903c80d4c502",
       sparse: "utilities/opentelemetry_telemetry"},
      {:telemetry, "~> 0.4 or ~> 1.0"}
    ]
  end
end

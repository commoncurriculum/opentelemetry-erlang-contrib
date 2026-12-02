defmodule OpentelemetryFinch.PoolMetricsPoolUrlTest do
  use ExUnit.Case, async: false

  require Record

  Record.defrecord(
    :metric,
    Record.extract(:metric, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
  )

  @moduletag :pool_metrics

  setup do
    OpentelemetryFinch.MeterProvider.restart()
    Process.register(self(), :opentelemetry_finch_metrics)
    :ok
  end

  test "setup with a pool that isn't a URL raises, and registers nothing" do
    :telemetry.detach({OpentelemetryFinch, :request_stop})

    error =
      assert_raise ArgumentError, fn ->
        OpentelemetryFinch.setup(
          pool_metrics: [name: MetricsFinch, pools: [:default, "localhost:4000"]]
        )
      end

    assert Exception.message(error) =~
             ~s(OpentelemetryFinch pool_metrics pools must be :default or the URL of a configured ) <>
               ~s(Finch pool, like "https://example.com". Got "localhost:4000": )

    assert :telemetry.list_handlers([:finch, :request, :stop]) == []

    :otel_meter_server.force_flush()
    refute_receive {:otel_metric, metric(name: :"http.client.open_connections")}, 500
  end
end

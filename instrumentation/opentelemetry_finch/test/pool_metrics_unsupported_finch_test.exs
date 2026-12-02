defmodule OpentelemetryFinch.PoolMetricsUnsupportedFinchTest do
  use ExUnit.Case, async: false

  require Record

  Record.defrecord(
    :metric,
    Record.extract(:metric, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
  )

  @moduletag :finch_without_pool_metrics

  test "setup with pool_metrics raises naming the finch version, and registers nothing" do
    :telemetry.detach({OpentelemetryFinch, :request_stop})
    Process.register(self(), :opentelemetry_finch_metrics)
    version = :finch |> Application.spec(:vsn) |> to_string()

    error =
      assert_raise ArgumentError, fn ->
        OpentelemetryFinch.setup(pool_metrics: [name: MetricsFinch, pools: [:default]])
      end

    assert error.message ==
             "OpentelemetryFinch pool_metrics requires finch >= 0.22.0, found #{version}. " <>
               "Upgrade finch or remove the pool_metrics option."

    assert :telemetry.list_handlers([:finch, :request, :stop]) == []

    :otel_meter_server.force_flush()
    refute_receive {:otel_metric, metric(name: :"http.client.open_connections")}, 500
  end
end

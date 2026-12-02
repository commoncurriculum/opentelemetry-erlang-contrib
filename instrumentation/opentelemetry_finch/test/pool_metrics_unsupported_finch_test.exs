defmodule OpentelemetryFinch.PoolMetricsUnsupportedFinchTest do
  use ExUnit.Case, async: false

  require Record

  Record.defrecord(
    :metric,
    Record.extract(:metric, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
  )

  @moduletag :finch_without_pool_metrics

  test "setup with pool_metrics raises, and registers nothing" do
    :telemetry.detach({OpentelemetryFinch, :request_stop})
    Process.register(self(), :opentelemetry_finch_metrics)

    assert_raise ArgumentError,
                 "OpentelemetryFinch pool_metrics requires finch 0.22 or later. " <>
                   "Depend on finch 0.22 or later, or remove the pool_metrics option.",
                 fn ->
                   OpentelemetryFinch.setup(pool_metrics: [name: MetricsFinch, pools: [:default]])
                 end

    assert :telemetry.list_handlers([:finch, :request, :stop]) == []

    :otel_meter_server.force_flush()
    refute_receive {:otel_metric, metric(name: :"http.client.open_connections")}, 500
  end
end

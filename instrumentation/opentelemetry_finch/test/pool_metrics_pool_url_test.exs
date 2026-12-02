defmodule OpentelemetryFinch.PoolMetricsPoolUrlTest do
  use ExUnit.Case, async: false

  @moduletag :pool_metrics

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
  end
end

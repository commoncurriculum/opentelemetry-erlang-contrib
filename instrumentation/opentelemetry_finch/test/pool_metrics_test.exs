defmodule OpentelemetryFinch.PoolMetricsTest do
  use ExUnit.Case, async: false

  require Record

  @moduletag :pool_metrics

  for name <- [:metric, :sum, :datapoint] do
    Record.defrecord(
      name,
      Record.extract(name, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
    )
  end

  setup do
    bypass = Bypass.open()

    # The instrument and its pools outlive the test that first creates them, so the configured pool's
    # URL has to be the same in every test.
    configured = Bypass.open(port: 47_513)
    configured_url = "http://localhost:#{configured.port}"

    start_supervised!(
      {Finch,
       name: MetricsFinch,
       pools: %{
         :default => [start_pool_metrics?: true],
         configured_url => [start_pool_metrics?: true, size: 2]
       }}
    )

    OpentelemetryFinch.setup(
      pool_metrics: [name: MetricsFinch, pools: [:default, configured_url]]
    )

    Process.register(self(), :opentelemetry_finch_metrics)

    {:ok, bypass: bypass, configured: configured}
  end

  test "counts connections in use per pool until their requests finish", %{
    bypass: bypass,
    configured: configured
  } do
    test = self()

    for server <- [bypass, configured] do
      Bypass.expect_once(server, fn conn ->
        send(test, {:held, self()})

        receive do
          :release -> Plug.Conn.resp(conn, 200, "")
        end
      end)
    end

    requests =
      for server <- [bypass, configured] do
        Task.async(fn ->
          Finch.build(:get, "http://localhost:#{server.port}/") |> Finch.request(MetricsFinch)
        end)
      end

    handlers =
      for _ <- 1..2 do
        assert_receive {:held, handler}, 5_000
        handler
      end

    assert open_connections() == %{bypass.port => 1, configured.port => 1}

    Enum.each(handlers, &send(&1, :release))
    Enum.each(requests, &({:ok, %{status: 200}} = Task.await(&1)))

    assert_open_connections_reach(%{bypass.port => 0, configured.port => 0})
  end

  test "observes nothing, and logs no error, while the Finch instance isn't running" do
    stop_supervised!(MetricsFinch)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :otel_meter_server.force_flush()

        assert_receive {:otel_metric,
                        metric(name: :"http.client.open_connections", data: sum(datapoints: []))},
                       1_000
      end)

    refute log =~ "unknown registry"
  end

  # NimblePool checks a connection back in asynchronously, after the request has returned.
  defp assert_open_connections_reach(expected, attempts \\ 100) do
    case open_connections() do
      ^expected ->
        :ok

      _actual when attempts > 1 ->
        Process.sleep(10)
        assert_open_connections_reach(expected, attempts - 1)

      actual ->
        assert actual == expected
    end
  end

  defp open_connections do
    :otel_meter_server.force_flush()

    assert_receive {:otel_metric,
                    metric(
                      name: :"http.client.open_connections",
                      unit: :"{connection}",
                      data: sum(datapoints: datapoints)
                    )},
                   1_000

    Map.new(datapoints, fn point ->
      attributes = datapoint(point, :attributes)

      assert Map.delete(attributes, :"server.port") == %{
               "http.connection.state": :active,
               "server.address": "localhost",
               "url.scheme": :http
             }

      {attributes[:"server.port"], datapoint(point, :value)}
    end)
  end
end

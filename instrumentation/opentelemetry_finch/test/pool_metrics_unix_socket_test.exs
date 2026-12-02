defmodule OpentelemetryFinch.PoolMetricsUnixSocketTest do
  use ExUnit.Case, async: false

  require Record

  @moduletag :pool_metrics

  for name <- [:metric, :sum, :datapoint] do
    Record.defrecord(
      name,
      Record.extract(name, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
    )
  end

  defmodule HoldPlug do
    def init(test), do: test

    def call(conn, test) do
      send(test, {:held, self()})

      receive do
        :release -> Plug.Conn.send_resp(conn, 200, "")
      end
    end
  end

  setup do
    OpentelemetryFinch.MeterProvider.restart()
    on_exit(&OpentelemetryFinch.MeterProvider.restart/0)
    Process.register(self(), :opentelemetry_finch_metrics)

    socket = Path.join(System.tmp_dir!(), "otel_finch_#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(socket) end)

    start_supervised!(
      {Plug.Cowboy,
       scheme: :http,
       plug: {HoldPlug, self()},
       options: [ip: {:local, socket}, port: 0, ref: __MODULE__]}
    )

    pool_url = "http+unix://#{socket}"

    start_supervised!(
      {Finch, name: UnixSocketFinch, pools: %{pool_url => [start_pool_metrics?: true]}}
    )

    OpentelemetryFinch.setup(pool_metrics: [name: UnixSocketFinch, pools: [pool_url]])

    {:ok, socket: socket}
  end

  test "reports a Unix socket pool by its socket path, without a port", %{socket: socket} do
    # Mint sends "host: localhost:0" over a Unix socket, which Cowboy rejects with a 400.
    request =
      Task.async(fn ->
        Finch.build(:get, "http://localhost/", [{"host", "localhost"}], nil, unix_socket: socket)
        |> Finch.request(UnixSocketFinch)
      end)

    assert_receive {:held, handler}, 5_000

    :otel_meter_server.force_flush()

    assert_receive {:otel_metric,
                    metric(
                      name: :"http.client.open_connections",
                      data: sum(datapoints: [point])
                    )},
                   1_000

    assert datapoint(point, :attributes) == %{
             "http.connection.state": :active,
             "server.address": socket,
             "url.scheme": :http
           }

    assert datapoint(point, :value) == 1

    send(handler, :release)
    assert {:ok, %{status: 200}} = Task.await(request)
  end
end

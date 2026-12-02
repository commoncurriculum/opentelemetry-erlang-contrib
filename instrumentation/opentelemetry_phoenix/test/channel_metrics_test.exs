defmodule OpentelemetryPhoenix.ChannelMetricsTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  require Record

  alias OpentelemetryPhoenix.ChannelMetrics
  alias OpentelemetryPhoenix.JoinedChannels

  for name <- [:metric, :sum, :datapoint, :histogram, :histogram_datapoint] do
    Record.defrecord(
      name,
      Record.extract(name, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
    )
  end

  defmodule RoomChannel do
    use Phoenix.Channel

    def join("room:" <> _id, _params, socket), do: {:ok, socket}
    def join(_topic, _params, _socket), do: {:error, %{reason: "unauthorized"}}

    def handle_in(_event, _params, socket), do: {:reply, :ok, socket}
  end

  defmodule UserSocket do
    use Phoenix.Socket

    channel("room:*", RoomChannel)
    channel("private:*", RoomChannel)

    def connect(_params, socket), do: {:ok, socket}
    def id(_socket), do: nil
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :opentelemetry_phoenix

    socket("/socket", UserSocket)
  end

  import Phoenix.ChannelTest

  @endpoint Endpoint

  setup do
    readers = Application.get_env(:opentelemetry_experimental, :readers)
    :ok = Application.stop(:opentelemetry_experimental)

    Application.put_env(:opentelemetry_experimental, :readers, [
      %{
        module: :otel_metric_reader,
        config: %{
          exporter: {:otel_metric_exporter_pid, self()},
          default_temporality_mapping: %{histogram: :temporality_cumulative}
        }
      }
    ])

    {:ok, _} = Application.ensure_all_started(:opentelemetry_experimental)
    await_reader()

    on_exit(fn ->
      :ok = Application.stop(:opentelemetry_experimental)
      Application.put_env(:opentelemetry_experimental, :readers, readers)
      {:ok, _} = Application.ensure_all_started(:opentelemetry_experimental)
      :telemetry.list_handlers([]) |> Enum.each(&:telemetry.detach(&1.id))
    end)

    start_supervised!({Phoenix.PubSub, name: __MODULE__.PubSub})
    start_supervised!({Endpoint, pubsub_server: __MODULE__.PubSub, server: false})

    OpentelemetryPhoenix.setup(adapter: :cowboy2, channel_events: ["heartbeat"])

    :ok
  end

  test "counts joined channels and the sockets they ride on, until they leave" do
    OpentelemetryPhoenix.setup(adapter: :cowboy2, endpoint_prefix: [:second, :endpoint])

    socket = socket(UserSocket, nil, %{})
    {:ok, _reply, first} = subscribe_and_join(socket, RoomChannel, "room:1")
    {:ok, _reply, _second} = subscribe_and_join(socket, RoomChannel, "room:2")
    {:error, _reply} = subscribe_and_join(socket, RoomChannel, "private:1")

    assert counts() == expected_counts(2)

    Process.unlink(first.channel_pid)
    monitor = Process.monitor(first.channel_pid)
    ref = leave(first)
    assert_reply(ref, :ok)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

    assert await_counts(expected_counts(1)) == expected_counts(1)
  end

  test "records phoenix.channel.handle_in.duration by a listed event's name and every other event as _OTHER" do
    {:ok, _reply, socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    for event <- ["heartbeat", "heartbeat" | Enum.map(1..1_000, &"event:#{&1}")] do
      ref = push(socket, event, %{})
      assert_reply(ref, :ok)
    end

    assert handle_in_counts() == %{"heartbeat" => 2, "_OTHER" => 1_000}
  end

  test "a later setup/1 keeps the channel events of the first" do
    OpentelemetryPhoenix.setup(
      adapter: :cowboy2,
      endpoint_prefix: [:second, :endpoint],
      channel_events: ["event:1"]
    )

    {:ok, _reply, socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    for event <- ["heartbeat", "event:1"] do
      ref = push(socket, event, %{})
      assert_reply(ref, :ok)
    end

    assert handle_in_counts() == %{"heartbeat" => 1, "_OTHER" => 1}
  end

  test "a restart of the JoinedChannels server keeps counting the channels still joined" do
    {:ok, _reply, socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    Process.unlink(socket.channel_pid)
    monitor = Process.monitor(socket.channel_pid)

    restart_server(fn -> :ok end)

    refute_receive {:DOWN, ^monitor, :process, _pid, _reason}, 200
    assert counts() == expected_counts(1)

    ref = leave(socket)
    assert_reply(ref, :ok)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

    assert await_counts(%{}) == %{}
  end

  test "a channel that joins while the JoinedChannels server restarts is counted" do
    socket =
      restart_server(fn ->
        {:ok, _reply, socket} =
          UserSocket
          |> socket(nil, %{})
          |> subscribe_and_join(RoomChannel, "room:1")

        socket
      end)

    assert counts() == expected_counts(1)

    Process.unlink(socket.channel_pid)
    monitor = Process.monitor(socket.channel_pid)
    ref = leave(socket)
    assert_reply(ref, :ok)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

    assert await_counts(%{}) == %{}
  end

  test "stray calls, casts and messages in quick succession leave the JoinedChannels server running and counting" do
    {:ok, _reply, _socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    server = Process.whereis(JoinedChannels)

    for _ <- 1..20 do
      catch_exit(GenServer.call(JoinedChannels, :stray, 0))
      GenServer.cast(JoinedChannels, :stray)
      GenServer.cast(JoinedChannels, {:joined, :not_a_pid})
      send(server, :stray)
    end

    :sys.get_state(JoinedChannels)

    assert Process.whereis(JoinedChannels) == server
    assert counts() == expected_counts(1)
  end

  test "a code change of the application's supervisor, as a relup runs it, keeps the table and keeps counting" do
    {:ok, _reply, _socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    supervisor = Process.whereis(OpentelemetryPhoenix.Application)

    for _ <- 1..2 do
      :ok = :sys.suspend(supervisor)
      assert :sys.change_code(supervisor, OpentelemetryPhoenix.Application, nil, nil) == :ok
      :ok = :sys.resume(supervisor)
    end

    assert Process.whereis(OpentelemetryPhoenix.Application) == supervisor
    assert counts() == expected_counts(1)
  end

  test "a channel_joined event without the socket fields it needs is ignored and the handler stays attached" do
    :telemetry.execute([:phoenix, :channel_joined], %{}, %{result: :ok, socket: %{}})
    :telemetry.execute([:phoenix, :channel_joined], %{}, %{result: :ok})
    :telemetry.execute([:phoenix, :channel_handled_in], %{duration: 1}, %{event: "ping", socket: %{}})
    :telemetry.execute([:phoenix, :channel_handled_in], %{}, %{})

    assert {ChannelMetrics, :channel_joined} in handler_ids([:phoenix, :channel_joined])
    assert {ChannelMetrics, :channel_handled_in} in handler_ids([:phoenix, :channel_handled_in])

    {:ok, _reply, _socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    assert counts() == expected_counts(1)
  end

  test "a channel that joins and leaves while the JoinedChannels server is down leaves no row once it restarts" do
    channel_pid =
      restart_server(fn ->
        {:ok, _reply, socket} =
          UserSocket
          |> socket(nil, %{})
          |> subscribe_and_join(RoomChannel, "room:1")

        Process.unlink(socket.channel_pid)
        monitor = Process.monitor(socket.channel_pid)
        ref = leave(socket)
        assert_reply(ref, :ok)
        assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
        assert :ets.member(JoinedChannels, socket.channel_pid)
        socket.channel_pid
      end)

    :sys.get_state(JoinedChannels)

    refute :ets.member(JoinedChannels, channel_pid)
    assert JoinedChannels.list() == []
  end

  test "once the table is gone, joins are ignored, the handler stays attached and observe reports nothing" do
    restart_application_on_exit()
    :ok = Application.stop(:opentelemetry_phoenix)
    assert :ets.info(JoinedChannels) == :undefined

    {:ok, _reply, socket} =
      UserSocket
      |> socket(nil, %{})
      |> subscribe_and_join(RoomChannel, "room:1")

    assert Process.alive?(socket.channel_pid)
    assert {ChannelMetrics, :channel_joined} in handler_ids([:phoenix, :channel_joined])

    assert ChannelMetrics.observe([]) == [
             {:"phoenix.channel.count", []},
             {:"phoenix.socket.connection.count", []}
           ]
  end

  # otel_metric_reader registers with the meter server in handle_continue, and callbacks registered
  # before it does are never attached to it.
  defp await_reader(attempts \\ 500) do
    cond do
      :otel_meter_server.get_readers() != [] ->
        :ok

      attempts == 0 ->
        flunk("the metric reader never registered with the meter server")

      true ->
        Process.sleep(10)
        await_reader(attempts - 1)
    end
  end

  defp handler_ids(event), do: event |> :telemetry.list_handlers() |> Enum.map(& &1.id)

  defp restart_application_on_exit do
    on_exit({__MODULE__, :restart_application}, fn ->
      Application.stop(:opentelemetry_phoenix)
      {:ok, _} = Application.ensure_all_started(:opentelemetry_phoenix)
    end)
  end

  defp restart_server(while_down) do
    restart_application_on_exit()
    supervisor = Process.whereis(OpentelemetryPhoenix.Application)
    server = Process.whereis(JoinedChannels)
    server_monitor = Process.monitor(server)

    :sys.suspend(supervisor)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^server_monitor, :process, _pid, :killed}
    result = while_down.()
    :sys.resume(supervisor)

    assert %{active: 1} = Supervisor.count_children(supervisor)
    refute Process.whereis(JoinedChannels) in [nil, server]
    result
  end

  defp expected_counts(channels) do
    %{
      {:"phoenix.channel.count", %{"phoenix.socket": inspect(UserSocket), "phoenix.channel": inspect(RoomChannel)}} =>
        channels,
      {:"phoenix.socket.connection.count", %{"phoenix.socket": inspect(UserSocket)}} => 1
    }
  end

  defp handle_in_counts do
    :otel_meter_server.force_flush()

    assert_receive {:otel_metric,
                    metric(
                      name: :"phoenix.channel.handle_in.duration",
                      unit: :s,
                      data: histogram(datapoints: datapoints)
                    )}

    Map.new(datapoints, fn point ->
      assert %{"phoenix.socket": socket, "phoenix.channel": channel, "phoenix.channel.event": event} =
               attributes = histogram_datapoint(point, :attributes)

      assert {map_size(attributes), socket, channel} == {3, inspect(UserSocket), inspect(RoomChannel)}
      {event, histogram_datapoint(point, :count)}
    end)
  end

  defp counts do
    :otel_meter_server.force_flush()
    Map.merge(receive_counts(:"phoenix.channel.count"), receive_counts(:"phoenix.socket.connection.count"))
  end

  # A channel leaves the count once the JoinedChannels server handles its DOWN.
  defp await_counts(expected, attempts \\ 250) do
    counts = counts()

    if counts == expected or attempts == 0 do
      counts
    else
      Process.sleep(20)
      await_counts(expected, attempts - 1)
    end
  end

  defp receive_counts(name) do
    receive do
      {:otel_metric, metric(name: ^name, data: sum(datapoints: datapoints))} ->
        datapoints
        |> Enum.reject(&(datapoint(&1, :value) == 0))
        |> Map.new(&{{name, datapoint(&1, :attributes)}, datapoint(&1, :value)})
    after
      5_000 -> flunk("no #{name}")
    end
  end
end

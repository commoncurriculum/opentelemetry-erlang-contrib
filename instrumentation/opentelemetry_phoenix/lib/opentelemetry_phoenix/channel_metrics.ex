defmodule OpentelemetryPhoenix.ChannelMetrics do
  @moduledoc false

  require OpenTelemetryAPIExperimental.Histogram
  require OpenTelemetryAPIExperimental.ObservableUpDownCounter

  alias OpenTelemetryAPIExperimental.Histogram
  alias OpenTelemetryAPIExperimental.ObservableUpDownCounter
  alias OpentelemetryPhoenix.JoinedChannels

  @channel_count :"phoenix.channel.count"
  @socket_count :"phoenix.socket.connection.count"
  @handle_in_duration :"phoenix.channel.handle_in.duration"

  @handle_in_duration_boundaries [
    0.001,
    0.0025,
    0.005,
    0.01,
    0.025,
    0.05,
    0.075,
    0.1,
    0.25,
    0.5,
    0.75,
    1,
    2.5,
    5,
    7.5,
    10
  ]

  def setup(events) do
    channel_count =
      ObservableUpDownCounter.create(@channel_count, %{
        unit: :"{channel}",
        description: "Channels joined and still running."
      })

    socket_count =
      ObservableUpDownCounter.create(@socket_count, %{
        unit: :"{connection}",
        description: "Socket connections with at least one joined channel."
      })

    :otel_meter.register_callback(
      :opentelemetry_experimental.get_meter(:opentelemetry.get_application_scope(__MODULE__)),
      [channel_count, socket_count],
      &__MODULE__.observe/1,
      []
    )

    Histogram.create(@handle_in_duration, %{
      unit: :s,
      description: "Duration of a channel's handle_in/3.",
      advisory_params: %{explicit_bucket_boundaries: @handle_in_duration_boundaries}
    })

    :telemetry.attach(
      {__MODULE__, :channel_joined},
      [:phoenix, :channel_joined],
      &__MODULE__.handle_channel_joined/4,
      %{}
    )

    :telemetry.attach(
      {__MODULE__, :channel_handled_in},
      [:phoenix, :channel_handled_in],
      &__MODULE__.handle_channel_handled_in/4,
      MapSet.new(events)
    )
  end

  def handle_channel_joined(
        _event,
        _measurements,
        %{result: :ok, socket: %{handler: handler, channel: channel, transport_pid: transport_pid}},
        _config
      ) do
    JoinedChannels.track(handler, channel, transport_pid)
  end

  def handle_channel_joined(_event, _measurements, _meta, _config), do: :ok

  def handle_channel_handled_in(
        _event,
        %{duration: duration},
        %{event: event, socket: %{handler: handler, channel: channel}},
        events
      )
      when is_integer(duration) do
    Histogram.record(
      @handle_in_duration,
      System.convert_time_unit(duration, :native, :nanosecond) / 1_000_000_000,
      %{
        "phoenix.socket": inspect(handler),
        "phoenix.channel": inspect(channel),
        "phoenix.channel.event": if(MapSet.member?(events, event), do: event, else: "_OTHER")
      }
    )
  end

  def handle_channel_handled_in(_event, _measurements, _meta, _config), do: :ok

  def observe(_args) do
    channels = JoinedChannels.list()

    channel_counts =
      channels
      |> Enum.frequencies_by(fn {socket, channel, _transport} -> {socket, channel} end)
      |> Enum.map(fn {{socket, channel}, count} ->
        {count, %{"phoenix.socket": inspect(socket), "phoenix.channel": inspect(channel)}}
      end)

    socket_counts =
      channels
      |> Enum.uniq_by(fn {_socket, _channel, transport} -> transport end)
      |> Enum.frequencies_by(fn {socket, _channel, _transport} -> socket end)
      |> Enum.map(fn {socket, count} -> {count, %{"phoenix.socket": inspect(socket)}} end)

    [{@channel_count, channel_counts}, {@socket_count, socket_counts}]
  end
end

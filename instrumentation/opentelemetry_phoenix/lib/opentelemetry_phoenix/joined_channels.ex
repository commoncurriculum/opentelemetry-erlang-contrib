defmodule OpentelemetryPhoenix.JoinedChannels do
  @moduledoc false
  use GenServer

  def create do
    :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true, write_concurrency: true])
  end

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # The row goes in before the cast: a cast sent while the server restarts is dropped, and its init/1
  # then finds the row instead.
  def track(handler, channel, transport_pid) do
    :ets.insert(__MODULE__, {self(), {handler, channel, transport_pid}})
  rescue
    ArgumentError -> :ok
  else
    true -> GenServer.cast(__MODULE__, {:joined, self()})
  end

  def list do
    :ets.select(__MODULE__, [{{:_, :"$1"}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @impl GenServer
  def init(nil) do
    __MODULE__
    |> :ets.select([{{:"$1", :_}, [], [:"$1"]}])
    |> Enum.each(&Process.monitor/1)

    {:ok, nil}
  end

  @impl GenServer
  def handle_call(_request, _from, state), do: {:noreply, state}

  @impl GenServer
  def handle_cast({:joined, channel_pid}, state) when is_pid(channel_pid) do
    Process.monitor(channel_pid)
    {:noreply, state}
  end

  def handle_cast(_request, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, channel_pid, _reason}, state) do
    :ets.delete(__MODULE__, channel_pid)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end

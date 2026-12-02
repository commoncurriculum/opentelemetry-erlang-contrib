defmodule OpentelemetryPhoenix.Application do
  @moduledoc false
  use Application
  @behaviour Supervisor

  @impl Application
  def start(_type, _args), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  # The supervisor owns the table so that it outlives a restart of the server that monitors its rows.
  @impl Supervisor
  def init(nil) do
    OpentelemetryPhoenix.ChannelMetrics.create_table()
    Supervisor.init([OpentelemetryPhoenix.ChannelMetrics], strategy: :one_for_one)
  end
end

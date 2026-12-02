defmodule OpentelemetryPhoenix.Application do
  @moduledoc false
  use Application

  @impl Application
  # The process that runs start/2 owns the table until the application stops, so it outlives restarts of
  # the server. A supervisor's init/1 would be wrong: a relup's code change runs it again.
  def start(_type, _args) do
    OpentelemetryPhoenix.JoinedChannels.create()
    Supervisor.start_link([OpentelemetryPhoenix.JoinedChannels], strategy: :one_for_one, name: __MODULE__)
  end
end

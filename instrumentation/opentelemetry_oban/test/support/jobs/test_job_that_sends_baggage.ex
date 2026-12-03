defmodule TestJobThatSendsBaggage do
  use Oban.Worker, queue: :events, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    send(self(), {:job_baggage, OpenTelemetry.Baggage.get_all()})
    :ok
  end
end

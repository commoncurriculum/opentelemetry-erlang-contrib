defmodule TestJobThatLeavesCtxAttached do
  use Oban.Worker, queue: :events, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    OpenTelemetry.Ctx.attach(OpenTelemetry.Ctx.new())
    :ok
  end
end

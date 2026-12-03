defmodule TestJobThatPerformsJob do
  use Oban.Worker, queue: :events, max_attempts: 1
  require OpenTelemetry.Tracer

  @impl Oban.Worker
  def perform(_job) do
    :ok = Oban.Testing.perform_job(TestJobWithInnerSpan, %{}, repo: TestRepo)

    OpenTelemetry.Tracer.with_span "span after the inner job" do
      :ok
    end
  end
end

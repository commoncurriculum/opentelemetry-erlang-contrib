defmodule TestJobThatReturnsALargeBinary do
  use Oban.Worker, queue: :events, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    {:ok, :binary.copy("a", 16_000_000)}
  end
end

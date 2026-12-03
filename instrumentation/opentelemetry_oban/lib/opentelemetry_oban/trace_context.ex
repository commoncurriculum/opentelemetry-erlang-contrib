defmodule OpentelemetryOban.TraceContext do
  @moduledoc false

  # A key already in the job's meta wins, so a caller can enqueue a job under a context it chose.
  def put(meta) when is_nil(meta) or (is_map(meta) and not is_struct(meta)) do
    Map.merge(Map.new(:otel_propagator_text_map.inject([])), meta || %{})
  end

  def put(meta), do: meta
end

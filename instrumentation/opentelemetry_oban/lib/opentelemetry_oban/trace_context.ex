defmodule OpentelemetryOban.TraceContext do
  @moduledoc false

  # Meta holding any propagator field carries a context the caller chose; adding the current
  # context's other fields would mix two contexts, such as its tracestate under their traceparent.
  def put(meta) when is_nil(meta) or (is_map(meta) and not is_struct(meta)) do
    meta = meta || %{}
    propagator = :opentelemetry.get_text_map_injector()

    if Enum.any?(:otel_propagator_text_map.fields(propagator), &Map.has_key?(meta, &1)) do
      meta
    else
      Map.merge(meta, Map.new(:otel_propagator_text_map.inject(propagator, [])))
    end
  end

  def put(meta), do: meta
end

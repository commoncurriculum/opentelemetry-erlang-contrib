defmodule OpentelemetryOban.TraceContext do
  @moduledoc false

  # The insert wrappers run inside the send span, so their context replaces any in meta. The Pro
  # worker hook keeps a span context already in meta, because Oban Pro re-inserts jobs from
  # processes with no trace context, which would otherwise cut the job off from its trace.

  alias OpenTelemetry.Ctx
  alias OpenTelemetry.Tracer

  defguardp is_meta(meta) when is_nil(meta) or (is_map(meta) and not is_struct(meta))

  def carrier, do: Map.new(:otel_propagator_text_map.inject([]))

  def replace(meta, carrier) when is_meta(meta) do
    fields = :otel_propagator_text_map.fields(:opentelemetry.get_text_map_injector())

    (meta || %{})
    |> Map.reject(fn {key, _value} -> String.downcase(header_key(key) || "") in fields end)
    |> Map.merge(carrier)
  end

  def replace(meta, _carrier), do: meta

  def put_unless_present(meta) when is_meta(meta) do
    meta = meta || %{}

    case Tracer.current_span_ctx(extract(meta)) do
      :undefined -> Map.merge(meta, carrier())
      _span_ctx -> meta
    end
  end

  def put_unless_present(meta), do: meta

  def extract(meta) do
    :otel_propagator_text_map.extract_to(Ctx.new(), headers(meta))
  end

  def headers(meta) when is_map(meta) and not is_struct(meta) do
    for {key, value} <- meta,
        is_binary(value),
        header <- List.wrap(header_key(key)),
        do: {header, value}
  end

  def headers(_meta), do: []

  defp header_key(key) when is_binary(key), do: key
  defp header_key(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp header_key(_key), do: nil
end

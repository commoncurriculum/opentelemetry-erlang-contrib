defmodule OpentelemetryOban.TraceContext do
  @moduledoc false

  # The insert wrappers run inside the send span, so their context replaces any in meta. The Pro
  # worker hook keeps a span context already in meta, because Oban Pro re-inserts jobs from
  # processes with no trace context; it cannot tell those from meta copied from an old job.

  alias OpenTelemetry.Ctx
  alias OpenTelemetry.Tracer

  defguardp is_meta(meta) when is_nil(meta) or (is_map(meta) and not is_struct(meta))

  def replacer do
    propagator = :opentelemetry.get_text_map_injector()
    fields = propagator |> :otel_propagator_text_map.fields() |> Enum.map(&String.downcase/1)
    carrier = carrier(propagator)

    fn
      meta when is_meta(meta) -> meta |> strip(fields) |> Map.merge(carrier)
      meta -> meta
    end
  end

  def put_unless_present(meta) when is_meta(meta) do
    meta = meta || %{}

    case Tracer.current_span_ctx(extract(meta)) do
      :undefined -> put_carrier_under(meta)
      _span_ctx -> meta
    end
  end

  def put_unless_present(meta), do: meta

  def extract(meta) do
    :otel_propagator_text_map.extract_to(Ctx.new(), headers(meta))
  end

  defp put_carrier_under(meta) do
    carrier = carrier(:opentelemetry.get_text_map_injector())
    fields = carrier |> Map.keys() |> Enum.map(&String.downcase/1)
    own = for {header, value} <- headers(meta), into: %{}, do: {String.downcase(header), value}

    carrier =
      Map.new(carrier, fn {key, value} -> {key, Map.get(own, String.downcase(key), value)} end)

    meta |> strip(fields) |> Map.merge(carrier)
  end

  defp strip(meta, fields) do
    Map.reject(meta || %{}, fn {key, _value} -> lowercase_header(key) in fields end)
  end

  defp carrier(propagator), do: Map.new(:otel_propagator_text_map.inject(propagator, []))

  defp headers(meta) when is_map(meta) and not is_struct(meta) do
    for {key, value} <- meta,
        is_binary(value),
        header <- List.wrap(header_key(key)),
        do: {header, value}
  end

  defp headers(_meta), do: []

  defp lowercase_header(key) do
    case header_key(key) do
      nil -> nil
      header -> String.downcase(header)
    end
  end

  defp header_key(key) when is_binary(key), do: key
  defp header_key(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp header_key(_key), do: nil
end

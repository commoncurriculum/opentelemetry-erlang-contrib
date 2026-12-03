defmodule OpentelemetryOban.TraceContext do
  @moduledoc false

  # Meta passed through Jason or jsonb loses the distinction between atom and string keys, so a
  # propagator field counts under either.

  def replace(meta) when is_nil(meta) or (is_map(meta) and not is_struct(meta)) do
    {propagator, fields} = propagator_fields()

    (meta || %{})
    |> Map.reject(fn {key, _value} -> field?(key, fields) end)
    |> Map.merge(inject(propagator))
  end

  def replace(meta), do: meta

  def put_unless_present(meta) when is_nil(meta) or (is_map(meta) and not is_struct(meta)) do
    meta = meta || %{}
    {propagator, fields} = propagator_fields()

    if Enum.any?(Map.keys(meta), &field?(&1, fields)) do
      meta
    else
      Map.merge(meta, inject(propagator))
    end
  end

  def put_unless_present(meta), do: meta

  defp propagator_fields do
    propagator = :opentelemetry.get_text_map_injector()
    {propagator, :otel_propagator_text_map.fields(propagator)}
  end

  defp field?(key, fields) when is_atom(key) or is_binary(key), do: to_string(key) in fields
  defp field?(_key, _fields), do: false

  defp inject(propagator), do: Map.new(:otel_propagator_text_map.inject(propagator, []))
end

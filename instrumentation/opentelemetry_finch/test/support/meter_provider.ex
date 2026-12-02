defmodule OpentelemetryFinch.MeterProvider do
  def restart do
    :ok = Application.stop(:opentelemetry_experimental)
    {:ok, _} = Application.ensure_all_started(:opentelemetry_experimental)
    :ok
  end
end

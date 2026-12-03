defmodule OpentelemetryOban.InsertHandler do
  @moduledoc false

  alias OpentelemetryOban.SendSpan

  require Logger

  @tracer_id __MODULE__

  # Oban 2.17 added the changeset to the insert_job start metadata.
  @oban_requirement ">= 2.17.0"

  def attach() do
    ensure_supported_oban!()

    :telemetry.attach_many(
      {__MODULE__, :insert},
      [
        [:oban, :engine, :insert_job, :start],
        [:oban, :engine, :insert_job, :stop],
        [:oban, :engine, :insert_job, :exception],
        [:oban, :engine, :insert_all_jobs, :start],
        [:oban, :engine, :insert_all_jobs, :stop],
        [:oban, :engine, :insert_all_jobs, :exception]
      ],
      &__MODULE__.handle_event/4,
      []
    )

    if Code.ensure_loaded?(Oban.Pro.Worker) do
      apply(Oban.Pro.Worker, :attach_hook, [__MODULE__])
    end

    :ok
  end

  def handle_event([:oban, :engine, :insert_job, :start], _measurements, metadata, _config) do
    start_span(metadata, fn -> SendSpan.start(metadata.changeset) end)
  end

  def handle_event([:oban, :engine, :insert_all_jobs, :start], _measurements, metadata, _config) do
    start_span(metadata, fn -> SendSpan.start_batch(metadata.changesets) end)
  end

  # Oban's stop metadata has the job only when the insert succeeded.
  def handle_event([:oban, :engine, :insert_job, :stop], _measurements, metadata, _config) do
    end_span(metadata, &SendSpan.record_insert(&1, metadata.changeset, metadata[:job]))
  end

  def handle_event([:oban, :engine, :insert_all_jobs, :stop], _measurements, metadata, _config) do
    end_span(metadata, &SendSpan.record_insert_all(&1, metadata.jobs))
  end

  def handle_event([:oban, :engine, _event, :exception], _measurements, metadata, _config) do
    end_span(
      metadata,
      &SendSpan.record_exception(&1, metadata.kind, metadata.reason, metadata.stacktrace)
    )
  end

  def before_new(args, opts) do
    traced_opts =
      guard(fn ->
        ctx =
          case OpenTelemetry.Tracer.current_span_ctx() do
            :undefined ->
              OpentelemetryProcessPropagator.fetch_parent_ctx(
                length(Process.get(:"$callers", [])),
                :"$callers"
              ) || OpenTelemetry.Ctx.get_current()

            _span_ctx ->
              OpenTelemetry.Ctx.get_current()
          end

        carrier = Map.new(:otel_propagator_text_map.inject_from(ctx, []))
        Keyword.update(opts, :meta, carrier, &Map.merge(carrier, &1 || %{}))
      end)

    {:ok, args, traced_opts || opts}
  end

  defp ensure_supported_oban! do
    vsn = Application.spec(:oban, :vsn)

    unless supported_oban?(vsn) do
      raise ArgumentError,
            "OpentelemetryOban's insert option requires oban #{@oban_requirement}, " <>
              "found #{vsn || "none"}. Upgrade oban or use OpentelemetryOban.insert/3."
    end
  end

  defp supported_oban?(nil), do: false

  defp supported_oban?(vsn) do
    case Version.parse(to_string(vsn)) do
      {:ok, version} -> Version.match?(version, @oban_requirement)
      :error -> false
    end
  end

  defp start_span(metadata, describe) do
    guard(fn ->
      {name, attributes} = describe.()

      OpentelemetryTelemetry.start_telemetry_span(@tracer_id, name, metadata, %{
        kind: :producer,
        attributes: attributes
      })
    end)
  end

  defp end_span(metadata, record) do
    guard(fn ->
      try do
        case OpentelemetryTelemetry.set_current_telemetry_span(@tracer_id, metadata) do
          :undefined -> :ok
          ctx -> record.(ctx)
        end
      after
        OpentelemetryTelemetry.end_telemetry_span(@tracer_id, metadata)
      end
    end)
  end

  # Oban calls these callbacks inside the host's insert, and :telemetry detaches a handler that
  # raises, so a failure here is logged and the insert goes on as it would untraced.
  defp guard(fun) do
    fun.()
  catch
    kind, reason ->
      Logger.warning(
        "OpentelemetryOban insert tracing failed: " <>
          Exception.format_banner(kind, reason, __STACKTRACE__)
      )

      nil
  end
end

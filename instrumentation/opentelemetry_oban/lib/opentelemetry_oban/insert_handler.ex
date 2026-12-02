defmodule OpentelemetryOban.InsertHandler do
  @moduledoc false

  alias OpentelemetryOban.SendSpan

  require Logger

  @tracer_id __MODULE__

  # Oban 2.17 added the changeset to the insert_job start metadata.
  @oban_requirement ">= 2.17.0"

  def ensure_supported_oban!(vsn) do
    unless vsn && Version.match?(to_string(vsn), @oban_requirement) do
      raise ArgumentError,
            "OpentelemetryOban's insert option requires oban #{@oban_requirement}, " <>
              "found #{vsn || "none"}. Upgrade oban or use OpentelemetryOban.insert/3."
    end

    :ok
  end

  def attach() do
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
    OpentelemetryTelemetry.start_telemetry_span(
      @tracer_id,
      SendSpan.name(metadata.changeset),
      metadata,
      %{kind: :producer, attributes: SendSpan.attributes(metadata.changeset)}
    )
  rescue
    exception -> warn(exception)
  end

  def handle_event([:oban, :engine, :insert_all_jobs, :start], _measurements, metadata, _config) do
    {name, attributes} = SendSpan.batch(metadata.changesets)

    OpentelemetryTelemetry.start_telemetry_span(@tracer_id, name, metadata, %{
      kind: :producer,
      attributes: attributes
    })
  rescue
    exception -> warn(exception)
  end

  def handle_event([:oban, :engine, :insert_job, :stop], _measurements, metadata, _config) do
    end_span_after(metadata, &SendSpan.record_result(&1, insert_result(metadata)))
  end

  def handle_event([:oban, :engine, :insert_all_jobs, :stop], _measurements, metadata, _config) do
    end_span_after(metadata, &SendSpan.record_result(&1, metadata.jobs))
  end

  def handle_event(
        [:oban, :engine, _event, :exception],
        _measurements,
        %{kind: kind, reason: reason, stacktrace: stacktrace} = metadata,
        _config
      ) do
    end_span_after(metadata, &SendSpan.record_exception(&1, kind, reason, stacktrace))
  end

  def before_new(args, opts) do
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
    {:ok, args, Keyword.update(opts, :meta, carrier, &Map.merge(carrier, &1))}
  rescue
    exception ->
      Logger.warning(
        "OpentelemetryOban trace propagation failed: #{Exception.message(exception)}"
      )

      {:ok, args, opts}
  end

  # Oban's stop metadata has the job only when the insert succeeded. Oban's engines reject an
  # insert with an error changeset, which the metadata doesn't carry.
  defp insert_result(%{job: job}), do: {:ok, job}
  defp insert_result(%{changeset: changeset}), do: {:error, changeset}

  defp end_span_after(metadata, fun) do
    case OpentelemetryTelemetry.set_current_telemetry_span(@tracer_id, metadata) do
      :undefined -> :ok
      ctx -> fun.(ctx)
    end
  rescue
    exception -> warn(exception)
  after
    OpentelemetryTelemetry.end_telemetry_span(@tracer_id, metadata)
  end

  defp warn(exception) do
    Logger.warning("OpentelemetryOban insert span failed: #{Exception.message(exception)}")
  end
end

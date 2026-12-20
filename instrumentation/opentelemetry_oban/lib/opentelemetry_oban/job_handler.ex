defmodule OpentelemetryOban.JobHandler do
  @moduledoc false

  require OpenTelemetryAPIExperimental.Histogram

  alias OpenTelemetry.Ctx
  alias OpenTelemetry.Span
  alias OpenTelemetry.Tracer
  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes
  alias OpenTelemetry.SemConv.Incubating.Metrics.MessagingMetrics
  alias OpenTelemetryAPIExperimental.Histogram
  alias OpentelemetryOban.Errors
  alias OpentelemetryOban.TraceContext

  @tracer_id __MODULE__
  @jobs_key {__MODULE__, :jobs}

  @process_duration_boundaries [
    0.005,
    0.01,
    0.025,
    0.05,
    0.075,
    0.1,
    0.25,
    0.5,
    0.75,
    1,
    2.5,
    5,
    7.5,
    10
  ]

  @options_schema [
    span_relationship: [
      type: {:in, [:child, :link, :none]},
      type_spec: quote(do: :child | :link | :none),
      default: :link,
      doc: """
      How spans relate to propagated parent context:
      * `:child` - Extract context and create parent-child relationships
      * `:link` - Extract context and create span links for loose coupling (default)
      * `:none` - Disable context propagation entirely
      """
    ]
  ]

  @nimble_options_schema NimbleOptions.new!(@options_schema)

  @doc false
  def options_schema do
    @options_schema
  end

  def attach(opts \\ []) do
    config =
      opts
      |> NimbleOptions.validate!(@nimble_options_schema)
      |> Enum.into(%{})

    Histogram.create(MessagingMetrics.messaging_process_duration(), %{
      unit: :s,
      description: "Duration of processing operation.",
      advisory_params: %{explicit_bucket_boundaries: @process_duration_boundaries}
    })

    attach_job_start_handler(config)
    attach_job_stop_handler()
    attach_job_exception_handler()
    attach_process_duration_handler()
  end

  # Metrics get their own handler: telemetry detaches a handler that raises, and a
  # metrics failure must not take the spans down with it.
  defp attach_process_duration_handler do
    :telemetry.attach_many(
      "#{__MODULE__}.process_duration",
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      &__MODULE__.handle_process_duration/4,
      %{}
    )
  end

  defp attach_job_start_handler(config) do
    :telemetry.attach(
      "#{__MODULE__}.job_start",
      [:oban, :job, :start],
      &__MODULE__.handle_job_start/4,
      config
    )
  end

  defp attach_job_stop_handler do
    :telemetry.attach(
      "#{__MODULE__}.job_stop",
      [:oban, :job, :stop],
      &__MODULE__.handle_job_stop/4,
      %{}
    )
  end

  defp attach_job_exception_handler do
    :telemetry.attach(
      "#{__MODULE__}.job_exception",
      [:oban, :job, :exception],
      &__MODULE__.handle_job_exception/4,
      %{}
    )
  end

  def handle_job_start(_event, _measurements, metadata, config) do
    %{
      job: %{
        id: id,
        args: args,
        queue: queue,
        worker: worker,
        priority: priority,
        inserted_at: inserted_at,
        scheduled_at: scheduled_at,
        attempt: attempt,
        max_attempts: max_attempts,
        meta: job_meta,
        attempted_at: attempted_at
      }
    } = metadata

    attributes =
      %{
        :"messaging.system.name" => :oban,
        MessagingAttributes.messaging_operation_name() => "process",
        MessagingAttributes.messaging_client_id() => worker,
        MessagingAttributes.messaging_destination_name() => queue,
        MessagingAttributes.messaging_operation_type() =>
          MessagingAttributes.messaging_operation_type_values().process,
        MessagingAttributes.messaging_message_body_size() =>
          args |> Oban.JSON.encode_to_iodata!() |> IO.iodata_length(),
        :"oban.job.job_id" => id,
        :"oban.job.worker" => worker,
        :"oban.job.queue" => queue,
        :"oban.job.priority" => priority,
        :"oban.job.attempt" => attempt,
        :"oban.job.max_attempts" => max_attempts
      }
      |> OpentelemetryOban.Attributes.put_message_id(id)
      |> put_timestamp(:"oban.job.inserted_at", inserted_at)
      |> put_timestamp(:"oban.job.scheduled_at", scheduled_at)
      |> put_timestamp(:"oban.job.attempted_at", attempted_at)
      |> put_workflow_id(job_meta)

    span_name = "process #{worker}"

    span_opts = %{kind: :consumer, attributes: attributes}
    span_opts = put_links(span_opts, job_links(job_meta, config.span_relationship))

    token = Ctx.attach(job_ctx(job_meta, config.span_relationship))
    tracer = :opentelemetry.get_application_tracer(@tracer_id)
    span_ctx = :otel_tracer.start_span(tracer, span_name, span_opts)
    Tracer.set_current_span(span_ctx)
    push_job(token, span_ctx)
  end

  # Oban emits `:stop` and `:exception` for a timed-out or crashed job from a fresh task that
  # never saw `:start`, so an empty stack means the span belongs to another process.
  def handle_job_stop(_event, measurements, _metadata, _config) do
    case pop_job() do
      {:ok, token, span_ctx, start_reductions} ->
        set_measurements_attributes(span_ctx, measurements)
        end_job_span(token, span_ctx, start_reductions)

      :error ->
        :ok
    end
  end

  def handle_job_exception(
        _event,
        measurements,
        %{stacktrace: stacktrace, reason: reason},
        _config
      ) do
    case pop_job() do
      {:ok, token, span_ctx, start_reductions} ->
        Span.record_exception(span_ctx, reason, stacktrace)
        Span.set_status(span_ctx, OpenTelemetry.status(:error, ""))
        Errors.set_error_type(span_ctx, reason)
        set_measurements_attributes(span_ctx, measurements)
        end_job_span(token, span_ctx, start_reductions)

      :error ->
        :ok
    end
  end

  # The job's own process ends its span. BEAM keeps no peak, but a heap only shrinks at a garbage
  # collection, so the heap here is near the job's.
  defp end_job_span(token, span_ctx, start_reductions) do
    [reductions: reductions, garbage_collection_info: gc] =
      Process.info(self(), [:reductions, :garbage_collection_info])

    word_size = :erlang.system_info(:wordsize)

    Span.set_attributes(span_ctx, %{
      "beam.process.reductions": reductions - start_reductions,
      "beam.process.heap.memory":
        (gc[:heap_block_size] + gc[:old_heap_block_size] + gc[:mbuf_size]) * word_size,
      "beam.process.heap.binary.memory":
        (gc[:bin_vheap_size] + gc[:bin_old_vheap_size]) * word_size
    })

    Span.end_span(span_ctx)
    Ctx.detach(token)
  end

  defp push_job(token, span_ctx) do
    {:reductions, reductions} = Process.info(self(), :reductions)
    Process.put(@jobs_key, [{token, span_ctx, reductions} | Process.get(@jobs_key, [])])
  end

  defp pop_job do
    case Process.get(@jobs_key, []) do
      [{token, span_ctx, start_reductions} | rest] ->
        Process.put(@jobs_key, rest)
        {:ok, token, span_ctx, start_reductions}

      _ ->
        :error
    end
  end

  def handle_process_duration([:oban, :job, event], %{duration: duration}, metadata, _config) do
    attributes =
      case event do
        :stop -> %{}
        :exception -> %{ErrorAttributes.error_type() => process_error_type(metadata.reason)}
      end

    Histogram.record(
      MessagingMetrics.messaging_process_duration(),
      System.convert_time_unit(duration, :native, :nanosecond) / 1_000_000_000,
      Map.merge(
        %{
          :"messaging.system.name" => :oban,
          MessagingAttributes.messaging_operation_name() => "process",
          MessagingAttributes.messaging_operation_type() =>
            MessagingAttributes.messaging_operation_type_values().process,
          MessagingAttributes.messaging_destination_name() => metadata.job.queue
        },
        attributes
      )
    )
  end

  defp process_error_type(%struct_name{} = reason) when is_exception(reason),
    do: inspect(struct_name)

  defp process_error_type(_reason), do: "_OTHER"

  defp set_measurements_attributes(span_ctx, measurements) do
    Span.set_attributes(
      span_ctx,
      %{}
      |> put_microseconds(:"oban.job.duration_us", measurements[:duration], :native)
      |> put_microseconds(:"oban.job.queue_time_us", measurements[:queue_time], :native)
    )
  end

  defp put_microseconds(attributes, _key, nil, _unit), do: attributes

  defp put_microseconds(attributes, key, value, unit),
    do: Map.put(attributes, key, System.convert_time_unit(value, unit, :microsecond))

  defp put_links(span_opts, []), do: span_opts
  defp put_links(span_opts, links), do: Map.put(span_opts, :links, links)

  # Jobs run with `testing: :inline` are never persisted, so their timestamps are nil.
  defp put_timestamp(attributes, _key, nil), do: attributes

  defp put_timestamp(attributes, key, datetime),
    do: Map.put(attributes, key, DateTime.to_iso8601(datetime))

  defp put_workflow_id(attributes, job_meta) do
    case get_in(job_meta, ["workflow_id"]) do
      nil -> attributes
      workflow_id -> Map.put(attributes, :"oban.job.workflow_id", workflow_id)
    end
  end

  # With nothing propagated, `:child` starts a root rather than parenting on whatever span is
  # current, which may be an unrelated or unsampled one (the producer's, for a queued job).
  defp job_ctx(job_meta, :child) do
    case get_propagated_ctx(job_meta) do
      {_, :undefined} -> current_ctx_without_span()
      {_, parent_ctx} -> parent_ctx
    end
  end

  defp job_ctx(_job_meta, _relationship), do: current_ctx_without_span()

  defp job_links(job_meta, :link) do
    {links, _parent_ctx} = get_propagated_ctx(job_meta)
    links
  end

  defp job_links(_job_meta, _relationship), do: []

  defp current_ctx_without_span,
    do: Tracer.set_current_span(Ctx.get_current(), :undefined)

  defp get_propagated_ctx(job_meta) do
    ctx = TraceContext.extract(job_meta)

    case Tracer.current_span_ctx(ctx) do
      :undefined ->
        {[], :undefined}

      span_ctx ->
        {[OpenTelemetry.link(span_ctx)], ctx}
    end
  end
end

defmodule OpentelemetryOban do
  @moduledoc """
  OpentelemetryOban uses [telemetry](https://hexdocs.pm/telemetry/) handlers to
  create `OpenTelemetry` spans from Oban events.

  Supported events include job start/stop and also when an exception is raised.

  ## Usage

  In your application start:

      def start(_type, _args) do
        OpentelemetryOban.setup()

        # ...
      end
  """

  alias Ecto.Changeset
  alias Ecto.Multi
  alias OpentelemetryOban.SendSpan

  require Logger
  require OpenTelemetry.Tracer

  @type job_options() ::
          [unquote(NimbleOptions.option_typespec(OpentelemetryOban.JobHandler.options_schema()))]
          | :disabled

  @type plugin_options() :: [] | :disabled

  @type internal_options() :: [] | :disabled

  @type insert_options() :: [] | :disabled

  @options_schema [
    job: [
      type:
        {:or,
         [
           {:keyword_list, OpentelemetryOban.JobHandler.options_schema()},
           {:in, [:disabled]}
         ]},
      type_spec: quote(do: job_options()),
      default: [],
      doc: """
      Job handler configuration. Set to `:disabled` to skip job handler setup. \n\n#{NimbleOptions.docs(OpentelemetryOban.JobHandler.options_schema(), nest_level: 1)}
      """
    ],
    plugin: [
      type: {:in, [[], :disabled]},
      type_spec: quote(do: plugin_options()),
      default: [],
      doc: "Plugin handler configuration. Set to `:disabled` to skip plugin handler setup."
    ],
    internal: [
      type: {:in, [[], :disabled]},
      type_spec: quote(do: internal_options()),
      default: :disabled,
      doc: """
      Internal handler configuration. Traces Oban's engine, notifier and peer work, such as
      fetching, staging and acknowledging jobs, so the queries it makes have a parent span.
      Off by default, because Oban polls every queue on every node; set to `[]` to turn it on.
      Inserts are the `insert` option's, not this one's.
      """
    ],
    insert: [
      type: {:in, [[], :disabled]},
      type_spec: quote(do: insert_options()),
      default: :disabled,
      doc: """
      Traces inserts made with plain `Oban.insert/2` and `Oban.insert_all/2`, so callers need no
      wrapper. Each insert records the producer span `insert/2` records (`send <worker>`, or `send`
      for `insert_all/2`); use this or the wrapper, not both, or an insert gets two. With Oban Pro
      loaded, a global worker hook also writes the current trace context into the job's meta, so
      the job's `process` span links to the trace that enqueued it; a process with no span of its
      own uses its `$callers`' context. Set to `[]` to turn it on. Needs Oban 2.17 or later;
      on older versions `setup/1` raises `ArgumentError`.
      """
    ],
    queue_metrics: [
      type:
        {:or,
         [
           {:keyword_list,
            [name: [type: :any, required: true, doc: "The Oban instance's name."]]},
           {:in, [:disabled]}
         ]},
      type_spec: quote(do: [name: Oban.name()] | :disabled),
      default: :disabled,
      doc: """
      Reports `oban.job.count` (jobs by queue and `oban.job.state`, from `Oban.Met`) and
      `oban.queue.lag` (seconds since each queue's oldest available job became ready; 0 for a
      queue any node runs with none waiting; `oban.queue.paused` is true when every node running
      the queue has it paused) for one Oban instance, such as `[name: Oban]`. Only the
      instance's leader reports, since every node sees the same jobs table. A failed read, such as
      a database timeout, reports nothing for that export instead of raising. Needs the `:oban_met`
      dependency.
      """
    ]
  ]

  @nimble_options_schema NimbleOptions.new!(@options_schema)

  @doc """
  Initializes and configures telemetry handlers.

  Note that if you don't trace plugins, but inside the plugins, there are spans
  from other instrumentation libraries (e.g. ecto) then these will still be
  traced. This setting controls only the spans that are created by
  opentelemetry_oban.

  ## Options

  #{NimbleOptions.docs(@nimble_options_schema)}
  """
  @spec setup(unquote(NimbleOptions.option_typespec(@options_schema))) :: :ok
  def setup(opts \\ []) do
    opts =
      opts
      |> normalize_legacy_opts()
      |> NimbleOptions.validate!(@nimble_options_schema)
      |> Enum.into(%{})

    if opts.insert != :disabled do
      OpentelemetryOban.InsertHandler.ensure_supported_oban!()
    end

    if opts.job != :disabled do
      OpentelemetryOban.JobHandler.attach(opts.job)
    end

    if opts.plugin != :disabled do
      OpentelemetryOban.PluginHandler.attach()
    end

    if opts.internal != :disabled do
      OpentelemetryOban.InternalHandler.attach()
    end

    if opts.insert != :disabled do
      OpentelemetryOban.InsertHandler.attach()
    end

    if opts.queue_metrics != :disabled do
      OpentelemetryOban.QueueMetrics.setup(opts.queue_metrics)
    end

    :ok
  end

  def insert(name \\ Oban, changeset, opts \\ [])

  def insert(name, %Changeset{} = changeset, opts) do
    with_send_span(
      SendSpan.start(changeset),
      fn -> Oban.insert(name, add_tracing_information_to_meta(changeset), opts) end,
      fn
        ctx, {:ok, job} -> SendSpan.record_inserted(ctx, job)
        ctx, {:error, _reason} -> SendSpan.record_rejected(ctx, changeset)
      end
    )
  end

  def insert(%Multi{} = multi, multi_name, changeset_or_fun) do
    Oban.insert(multi, multi_name, changeset_or_fun)
  end

  def insert(name, multi, multi_name, changeset_or_fun) do
    Oban.insert(name, multi, multi_name, changeset_or_fun)
  end

  def insert(name, multi, multi_name, changeset_or_fun, opts) do
    Oban.insert(name, multi, multi_name, changeset_or_fun, opts)
  end

  # Oban.insert!/3 raises after Oban's insert telemetry span ends. Raising after the send span
  # ends, rather than wrapping Oban.insert!/3, records what the insert handler records.
  def insert!(name \\ Oban, %Changeset{} = changeset, opts \\ []) do
    case insert(name, changeset, opts) do
      {:ok, job} ->
        job

      {:error, %Changeset{} = changeset} ->
        raise Ecto.InvalidChangesetError, action: :insert, changeset: changeset

      {:error, reason} ->
        raise RuntimeError, inspect(reason)
    end
  end

  def insert_all(name \\ Oban, changesets_or_wrapper, opts \\ [])

  def insert_all(name, %{changesets: changesets}, opts) when is_list(changesets) do
    insert_all(name, changesets, opts)
  end

  def insert_all(name, changesets, opts) when is_list(changesets) do
    with_send_span(
      SendSpan.start_batch(changesets),
      fn ->
        Oban.insert_all(name, Enum.map(changesets, &add_tracing_information_to_meta/1), opts)
      end,
      &SendSpan.record_batch_inserted/2
    )
  end

  def insert_all(%Multi{} = multi, multi_name, changesets_or_wrapper) do
    Oban.insert_all(multi, multi_name, changesets_or_wrapper)
  end

  def insert_all(name, multi, multi_name, changesets_or_wrapper) do
    Oban.insert_all(name, multi, multi_name, changesets_or_wrapper)
  end

  def insert_all(name, multi, multi_name, changesets_or_wrapper, opts) do
    Oban.insert_all(name, multi, multi_name, changesets_or_wrapper, opts)
  end

  defp normalize_legacy_opts(opts) do
    case Keyword.pop(opts, :trace) do
      {nil, opts} ->
        opts

      {trace, opts} ->
        Logger.warning(
          "OpentelemetryOban.setup/1 :trace option is deprecated, use :job and :plugin options instead"
        )

        opts
        |> disable_unless_traced(trace, :jobs, :job)
        |> disable_unless_traced(trace, :plugins, :plugin)
    end
  end

  defp disable_unless_traced(opts, trace, legacy_key, new_key) do
    if legacy_key in trace do
      opts
    else
      Keyword.put_new(opts, new_key, :disabled)
    end
  end

  defp add_tracing_information_to_meta(changeset) do
    meta = Changeset.get_field(changeset, :meta, %{})

    new_meta =
      []
      |> :otel_propagator_text_map.inject()
      |> Enum.into(meta)

    Changeset.change(changeset, %{meta: new_meta})
  end

  defp with_send_span({name, attributes}, insert, record) do
    OpenTelemetry.Tracer.with_span name, attributes: attributes, kind: :producer do
      ctx = OpenTelemetry.Tracer.current_span_ctx()

      result =
        try do
          insert.()
        catch
          kind, reason ->
            stacktrace = __STACKTRACE__
            SendSpan.safely(fn -> SendSpan.record_exception(ctx, kind, reason, stacktrace) end)
            :erlang.raise(kind, reason, stacktrace)
        end

      SendSpan.safely(fn -> record.(ctx, result) end)
      result
    end
  end
end

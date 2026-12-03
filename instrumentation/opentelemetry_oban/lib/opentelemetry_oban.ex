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

  To record a `send` span for each insert and link each job's `process` span to the trace that
  enqueued it, insert with `insert/3`, `insert!/3` and `insert_all/3` instead of Oban's, or call
  `setup(insert: [])` to trace plain `Oban` inserts.
  """

  alias Ecto.Changeset
  alias OpentelemetryOban.InsertHandler
  alias OpentelemetryOban.TraceContext

  require Logger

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
      the job's `process` span links to the trace that enqueued it; in a `Task`, that is the
      context the `Task` inherits by the rule in [Context propagation][context-propagation].
      The hook leaves meta that already carries a span context untouched, since Oban Pro
      re-inserts jobs from processes with no trace context. It cannot tell such a re-insert from
      meta copied from an old job (`new(args, meta: job.meta)`), so that job keeps the old job's
      trace; only the `insert/3` wrappers replace it, swapping any trace context field in meta
      (`traceparent`, `tracestate`, `baggage`, in any key case, string or atom) for the current
      context's. Without a span context in meta, the hook adds the current context's fields,
      keeping meta's own value for any of them it already has. Set to `[]` to turn it on. Needs
      Oban 2.17 or later; on older versions `setup/1` raises `ArgumentError`.

      [context-propagation]: https://github.com/commoncurriculum/opentelemetry-erlang-contrib/blob/main/docs/reference/context-propagation.md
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
      OpentelemetryOban.InsertHandler.attach()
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

    if opts.queue_metrics != :disabled do
      OpentelemetryOban.QueueMetrics.setup(opts.queue_metrics)
    end

    :ok
  end

  defguardp is_stream(value) when is_struct(value, Stream) or is_function(value, 2)

  defguardp is_insertable(changesets)
            when is_list(changesets) or is_stream(changesets) or is_function(changesets, 1) or
                   (is_map_key(changesets, :changesets) and is_list(changesets.changesets)) or
                   (is_map_key(changesets, :changesets) and is_stream(changesets.changesets)) or
                   (is_map_key(changesets, :changesets) and is_function(changesets.changesets, 1))

  def insert(%Changeset{} = changeset, opts), do: insert(Oban, changeset, opts)

  def insert(name \\ Oban, changeset, opts \\ [])

  def insert(name, %Changeset{} = changeset, opts) do
    traced(:insert_job, %{changeset: changeset}, fn ->
      result = Oban.insert(name, put_trace_context(changeset, TraceContext.replacer()), opts)
      {result, job_metadata(result)}
    end)
  end

  def insert(multi, multi_name, changeset_or_fun),
    do: Oban.insert(multi, multi_name, changeset_or_fun)

  def insert(name_or_multi, multi_or_name, changeset_or_fun, opts_or_changeset),
    do: Oban.insert(name_or_multi, multi_or_name, changeset_or_fun, opts_or_changeset)

  def insert(name, multi, multi_name, changeset_or_fun, opts),
    do: Oban.insert(name, multi, multi_name, changeset_or_fun, opts)

  def insert!(%Changeset{} = changeset, opts), do: insert!(Oban, changeset, opts)

  def insert!(name \\ Oban, changeset, opts \\ [])

  # Oban.insert!/3 raises after its insert telemetry ends, so wrapping it would record an
  # exception the insert handler never sees. This is Oban.insert!/3's body from 2.17.0 to 2.24.2.
  def insert!(name, %Changeset{} = changeset, opts) do
    case insert(name, changeset, opts) do
      {:ok, job} ->
        job

      {:error, %Changeset{} = changeset} ->
        raise Ecto.InvalidChangesetError, action: :insert, changeset: changeset

      {:error, reason} ->
        raise RuntimeError, inspect(reason)
    end
  end

  def insert_all(changesets, opts) when is_insertable(changesets),
    do: insert_all(Oban, changesets, opts)

  def insert_all(name \\ Oban, changesets, opts \\ [])

  def insert_all(name, changesets, opts) when is_insertable(changesets) and is_list(opts) do
    traced(:insert_all_jobs, %{changesets: changesets}, fn ->
      replace = TraceContext.replacer()

      jobs =
        Oban.insert_all(
          name,
          map_changesets(changesets, &put_trace_context(&1, replace)),
          opts
        )

      {jobs, %{jobs: jobs}}
    end)
  end

  def insert_all(multi_or_name, multi_name_or_changesets, changesets_or_opts),
    do: Oban.insert_all(multi_or_name, multi_name_or_changesets, changesets_or_opts)

  def insert_all(name_or_multi, multi_or_name, changesets, opts_or_changesets),
    do: Oban.insert_all(name_or_multi, multi_or_name, changesets, opts_or_changesets)

  def insert_all(name, multi, multi_name, changesets, opts),
    do: Oban.insert_all(name, multi, multi_name, changesets, opts)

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

  defp map_changesets(%{changesets: changesets} = wrapper, fun),
    do: %{wrapper | changesets: map_changesets(changesets, fun)}

  defp map_changesets([changeset | rest], fun), do: [fun.(changeset) | map_changesets(rest, fun)]

  defp map_changesets(changesets_fun, fun) when is_function(changesets_fun, 1),
    do: fn changes -> map_changesets(changesets_fun.(changes), fun) end

  defp map_changesets(stream, fun) when is_stream(stream), do: Stream.map(stream, fun)

  defp map_changesets(empty_or_improper_tail, _fun), do: empty_or_improper_tail

  defp put_trace_context(%Changeset{} = changeset, replace) do
    Changeset.change(changeset, meta: replace.(Changeset.get_field(changeset, :meta)))
  end

  defp put_trace_context(not_a_changeset, _replace), do: not_a_changeset

  defp job_metadata({:ok, job}), do: %{job: job}
  defp job_metadata(_not_inserted), do: %{}

  # The wrapper reports its insert to the insert handler the way Oban's insert telemetry does, so
  # both record a send span the same way.
  defp traced(event, metadata, insert) do
    metadata = Map.put(metadata, :telemetry_span_context, make_ref())
    report(event, :start, metadata)

    try do
      {result, stop_metadata} = insert.()
      report(event, :stop, Map.merge(metadata, stop_metadata))
      result
    catch
      kind, reason ->
        exception = %{kind: kind, reason: reason, stacktrace: __STACKTRACE__}
        report(event, :exception, Map.merge(metadata, exception))
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp report(event, stage, metadata),
    do: InsertHandler.handle_event([:oban, :engine, event, stage], %{}, metadata, [])
end

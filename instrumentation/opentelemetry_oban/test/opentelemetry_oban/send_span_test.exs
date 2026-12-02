defmodule OpentelemetryOban.SendSpanTest do
  use DataCase

  require OpenTelemetry.Tracer
  require Record

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry_api/include/opentelemetry.hrl") do
    Record.defrecord(name, spec)
  end

  setup do
    :application.stop(:opentelemetry)
    :application.set_env(:opentelemetry, :tracer, :otel_tracer_default)

    :application.set_env(:opentelemetry, :processors, [
      {:otel_batch_processor, %{scheduled_delay_ms: 1, exporter: {:otel_exporter_pid, self()}}}
    ])

    :application.start(:opentelemetry)
    TestHelpers.remove_oban_handlers()

    start_oban(FailingOban, TestEngineThatFails)
    start_oban(UnnumberedOban, TestEngineWithUnnumberedJobs)

    :ok
  end

  @paths %{
    "the OpentelemetryOban wrapper" => {[], OpentelemetryOban},
    "the insert handler" => {[insert: []], Oban}
  }

  @calls [:insert, :insert!, :insert_all]

  @outcomes %{
    ok: {Oban, quote(do: TestJob.new(%{}))},
    rejected: {Oban, quote(do: TestJob.new(%{}, max_attempts: -1))},
    engine_raise: {Oban, quote(do: TestJob.new(%{"text" => "nul \u0000 byte"}))},
    engine_error: {FailingOban, quote(do: TestJob.new(%{}))}
  }

  for {path, {setup_opts, module}} <- @paths,
      call <- @calls,
      {outcome, {oban, changeset}} <- @outcomes do
    test "#{call} through #{path}: #{outcome}" do
      OpentelemetryOban.setup(unquote(setup_opts))
      run(unquote(module), unquote(call), unquote(oban), unquote(changeset))

      assert_receive {:span,
                      span(
                        name: "send TestJob",
                        kind: :producer,
                        status: status,
                        attributes: attributes,
                        events: events
                      )}

      assert_recorded(
        unquote(outcome),
        unquote(call),
        status,
        :otel_attributes.map(attributes),
        :otel_events.list(events)
      )
    end
  end

  for {path, {setup_opts, module}} <- @paths do
    test "a send span through #{path} ends, and the insert returns, even if recording its result raises" do
      OpentelemetryOban.setup(unquote(setup_opts))

      OpenTelemetry.Tracer.with_span "caller" do
        caller = OpenTelemetry.Tracer.current_span_ctx()
        assert {:ok, %Oban.Job{}} = unquote(module).insert(UnnumberedOban, TestJob.new(%{}))
        assert OpenTelemetry.Tracer.current_span_ctx() == caller
      end

      assert_receive {:span, span(name: "caller", span_id: caller_span_id)}
      assert_receive {:span, span(name: "send TestJob", parent_span_id: ^caller_span_id)}

      assert unquote(setup_opts) == [] or
               {OpentelemetryOban.InsertHandler, :insert} in handler_ids()
    end

    test "a database check-constraint rejection through #{path} is classified from the valid input changeset" do
      OpentelemetryOban.setup(unquote(setup_opts))
      changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :attempt, 5)

      assert {:error, %Ecto.Changeset{valid?: false}} = unquote(module).insert(changeset)
      assert_raise Ecto.InvalidChangesetError, fn -> unquote(module).insert!(changeset) end

      for _insert <- 1..2 do
        assert_receive {:span, span(name: "send TestJob", status: status, attributes: attributes)}
        assert status == OpenTelemetry.status(:error, "")
        assert %{"error.type": :_OTHER} = :otel_attributes.map(attributes)
      end
    end
  end

  @scenarios [
    "insert: ok",
    "insert with options: ok",
    "insert: invalid changeset",
    "insert: engine error",
    "insert: Postgrex raise",
    "insert: unique conflict",
    "insert: not a changeset",
    "insert!: ok",
    "insert! with options: ok",
    "insert!: invalid changeset",
    "insert!: engine error",
    "insert!: not a changeset",
    "insert_all: list",
    "insert_all: changesets wrapper",
    "insert_all: stream",
    "insert_all: stream with options",
    "insert_all: changesets wrapper of a stream",
    "insert_all: function",
    "insert_all: empty list",
    "insert_all: mixed workers",
    "insert_all: engine error",
    "insert_all: raising changesets wrapper",
    "insert_all: improper list",
    "insert: nil meta",
    "insert!: nil meta",
    "insert_all: list with nil meta",
    "insert_all: stream with nil meta"
  ]

  @stream_evaluations %{
    "insert_all: stream" => 2,
    "insert_all: stream with options" => 2,
    "insert_all: changesets wrapper of a stream" => 2,
    "insert_all: stream with nil meta" => 2
  }

  for scenario <- @scenarios do
    test "the wrapper and the insert handler record #{scenario} identically" do
      wrapper = through(OpentelemetryOban, [], unquote(scenario))
      handler = through(Oban, [insert: []], unquote(scenario))

      assert wrapper == handler
      assert wrapper.evaluations == Map.get(@stream_evaluations, unquote(scenario), 0)
      assert Enum.empty?(wrapper.spans) == String.ends_with?(unquote(scenario), "not a changeset")
    end
  end

  test "an insert_all of an improper list leaves the insert handler attached" do
    OpentelemetryOban.setup(insert: [])

    assert_raise FunctionClauseError, fn -> Oban.insert_all([TestJob.new(%{}) | :bad]) end
    assert_receive {:span, span(name: "send", status: {:status, :error, ""})}

    assert {:ok, %Oban.Job{}} = Oban.insert(TestJob.new(%{}))
    assert_receive {:span, span(name: "send TestJob")}
    assert {OpentelemetryOban.InsertHandler, :insert} in handler_ids()
  end

  test "an insert start whose metadata the handler cannot read leaves the handler attached" do
    OpentelemetryOban.setup(insert: [])
    ref = make_ref()

    for event <- [:insert_job, :insert_all_jobs] do
      :telemetry.execute([:oban, :engine, event, :start], %{}, %{telemetry_span_context: ref})
      :telemetry.execute([:oban, :engine, event, :stop], %{}, %{telemetry_span_context: ref})
    end

    assert {OpentelemetryOban.InsertHandler, :insert} in handler_ids()
    refute_receive {:span, _span}

    assert {:ok, %Oban.Job{}} = Oban.insert(TestJob.new(%{}))
    assert_receive {:span, span(name: "send TestJob")}
  end

  defp scenario(m, "insert: ok", _phase), do: m.insert(TestJob.new(%{}))

  defp scenario(m, "insert with options: ok", _phase),
    do: m.insert(TestJob.new(%{}), timeout: 5_000)

  defp scenario(m, "insert: invalid changeset", _phase),
    do: m.insert(TestJob.new(%{}, max_attempts: -1))

  defp scenario(m, "insert: engine error", _phase), do: m.insert(FailingOban, TestJob.new(%{}))
  defp scenario(m, "insert: Postgrex raise", _phase), do: m.insert(nul_byte_job())

  defp scenario(m, "insert: unique conflict", phase) do
    changeset = TestJob.new(%{"phase" => phase}, unique: [period: 60])
    {:ok, _job} = m.insert(changeset)
    m.insert(changeset)
  end

  defp scenario(m, "insert: not a changeset", _phase), do: m.insert(Oban, %{})
  defp scenario(m, "insert!: ok", _phase), do: m.insert!(TestJob.new(%{}))

  defp scenario(m, "insert! with options: ok", _phase),
    do: m.insert!(TestJob.new(%{}), timeout: 5_000)

  defp scenario(m, "insert!: invalid changeset", _phase),
    do: m.insert!(TestJob.new(%{}, max_attempts: -1))

  defp scenario(m, "insert!: engine error", _phase), do: m.insert!(FailingOban, TestJob.new(%{}))

  defp scenario(m, "insert_all: list", _phase),
    do: m.insert_all([TestJob.new(%{}), TestJob.new(%{})])

  defp scenario(m, "insert_all: changesets wrapper", _phase),
    do: m.insert_all(%{changesets: [TestJob.new(%{})]})

  defp scenario(m, "insert_all: stream", _phase), do: m.insert_all(job_stream())

  defp scenario(m, "insert_all: stream with options", _phase),
    do: m.insert_all(job_stream(), timeout: 5_000)

  defp scenario(m, "insert_all: changesets wrapper of a stream", _phase),
    do: m.insert_all(%{changesets: job_stream()})

  defp scenario(m, "insert_all: function", _phase),
    do: m.insert_all(fn _changes -> [TestJob.new(%{})] end)

  defp scenario(m, "insert_all: empty list", _phase), do: m.insert_all([])

  defp scenario(m, "insert_all: mixed workers", _phase),
    do: m.insert_all([TestJob.new(%{}), TestJobThatReturnsError.new(%{})])

  defp scenario(m, "insert_all: engine error", _phase),
    do: m.insert_all(FailingOban, [TestJob.new(%{})])

  defp scenario(m, "insert_all: raising changesets wrapper", _phase),
    do: m.insert_all(%{changesets: [nul_byte_job()]})

  defp scenario(m, "insert!: not a changeset", _phase), do: m.insert!(Oban, %{})

  defp scenario(m, "insert_all: improper list", _phase),
    do: m.insert_all([TestJob.new(%{}) | :improper])

  defp scenario(m, "insert: nil meta", _phase), do: m.insert(TestJob.new(%{}, meta: nil))
  defp scenario(m, "insert!: nil meta", _phase), do: m.insert!(TestJob.new(%{}, meta: nil))

  defp scenario(m, "insert_all: list with nil meta", _phase),
    do: m.insert_all([TestJob.new(%{}, meta: nil), TestJob.new(%{}, meta: %{"kept" => 1})])

  defp scenario(m, "insert_all: stream with nil meta", _phase),
    do: m.insert_all(job_stream(meta: nil))

  defp nul_byte_job, do: TestJob.new(%{"text" => "nul \u0000 byte"})

  defp job_stream(opts \\ []) do
    test_pid = self()

    Stream.map(1..2, fn _ ->
      send(test_pid, :evaluated)
      TestJob.new(%{}, opts)
    end)
  end

  defp through(module, setup_opts, scenario) do
    TestHelpers.remove_oban_handlers()
    OpentelemetryOban.setup(setup_opts)

    result =
      OpenTelemetry.Tracer.with_span "caller" do
        caller = OpenTelemetry.Tracer.current_span_ctx()
        result = attempt_result(fn -> scenario(module, scenario, inspect(module)) end)
        assert OpenTelemetry.Tracer.current_span_ctx() == caller
        result
      end

    assert_receive {:span, span(name: "caller", span_id: caller_span_id)}
    spans = collect_spans()
    assert Enum.all?(spans, &match?(span(parent_span_id: ^caller_span_id), &1))

    %{
      result: result,
      evaluations: length(collect_evaluations()),
      spans: spans |> Enum.sort_by(&span(&1, :start_time)) |> Enum.map(&comparable/1)
    }
  end

  defp attempt_result(fun) do
    {:returned, comparable_result(fun.())}
  rescue
    exception -> {:raised, exception.__struct__}
  end

  defp comparable_result(%Oban.Job{} = job) do
    job
    |> Map.take([:worker, :queue, :args, :state, :priority, :max_attempts, :tags, :conflict?])
    |> Map.update!(:args, &Map.delete(&1, "phase"))
    |> Map.put(:meta, Map.drop(job.meta || %{}, ["traceparent", "tracestate"]))
  end

  defp comparable_result(%Ecto.Changeset{} = changeset), do: {:changeset, changeset.valid?}
  defp comparable_result(list) when is_list(list), do: Enum.map(list, &comparable_result/1)

  defp comparable_result(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> comparable_result() |> List.to_tuple()

  defp comparable_result(term), do: term

  defp collect_spans do
    receive do
      {:span, span(name: "caller")} -> collect_spans()
      {:span, span() = span} -> [span | collect_spans()]
    after
      100 -> []
    end
  end

  defp collect_evaluations do
    receive do
      :evaluated -> [:evaluated | collect_evaluations()]
    after
      0 -> []
    end
  end

  @ids [:"oban.job.job_id", :"messaging.message.id"]

  defp comparable(span) do
    %{
      name: span(span, :name),
      kind: span(span, :kind),
      status: span(span, :status),
      attributes:
        span
        |> span(:attributes)
        |> :otel_attributes.map()
        |> Map.new(fn {key, value} -> {key, if(key in @ids, do: :id, else: value)} end),
      events:
        span
        |> span(:events)
        |> :otel_events.list()
        |> Enum.map(fn event(name: name, attributes: attributes) ->
          {name,
           attributes
           |> :otel_attributes.map()
           |> Map.update(:"exception.stacktrace", nil, &is_binary/1)}
        end)
    }
  end

  defp handler_ids, do: Enum.map(:telemetry.list_handlers([:oban, :engine]), & &1.id)

  defp start_oban(name, engine) do
    start_supervised!(
      {Oban,
       name: name,
       engine: engine,
       repo: TestRepo,
       notifier: Oban.Notifiers.PG,
       insert_trigger: false,
       testing: :manual},
      id: name
    )
  end

  defp run(module, :insert_all, oban, changeset),
    do: attempt(fn -> module.insert_all(oban, [changeset]) end)

  defp run(module, call, oban, changeset),
    do: attempt(fn -> apply(module, call, [oban, changeset]) end)

  defp attempt(fun) do
    fun.()
  rescue
    _exception -> :raised
  end

  defp assert_recorded(:ok, :insert_all, status, attributes, events) do
    assert status == :undefined
    assert %{"messaging.batch.message_count": 1} = attributes
    refute Map.has_key?(attributes, :"error.type")
    assert events == []
  end

  defp assert_recorded(:ok, _call, status, attributes, events) do
    assert status == :undefined
    assert %{"oban.job.job_id": id, "messaging.message.id": message_id} = attributes
    assert message_id == Integer.to_string(id)
    refute Map.has_key?(attributes, :"error.type")
    assert events == []
  end

  defp assert_recorded(:rejected, :insert_all, status, attributes, events) do
    assert_exception(status, attributes, events, Ecto.InvalidChangesetError)
  end

  defp assert_recorded(:rejected, _call, status, attributes, events) do
    assert status == OpenTelemetry.status(:error, "")
    assert %{"error.type": "Ecto.InvalidChangesetError"} = attributes
    assert events == []
  end

  defp assert_recorded(:engine_raise, _call, status, attributes, events) do
    assert_exception(status, attributes, events, Postgrex.Error)
  end

  defp assert_recorded(:engine_error, _call, status, attributes, events) do
    assert status == OpenTelemetry.status(:error, "")
    assert %{"error.type": :_OTHER} = attributes
    assert events == []
  end

  defp assert_exception(status, attributes, events, module) do
    assert status == OpenTelemetry.status(:error, "")
    assert attributes[:"error.type"] == inspect(module)
    assert [event(name: :exception, attributes: event_attributes)] = events
    event_attributes = :otel_attributes.map(event_attributes)
    assert event_attributes[:"exception.type"] == Atom.to_string(module)
    assert is_binary(event_attributes[:"exception.message"])
    assert is_binary(event_attributes[:"exception.stacktrace"])
  end

  test "an insert exception with no send span of its own leaves the caller's span alone" do
    OpentelemetryOban.setup(insert: [])

    OpenTelemetry.Tracer.with_span "caller" do
      :telemetry.execute([:oban, :engine, :insert_job, :exception], %{}, %{
        kind: :error,
        reason: %RuntimeError{message: "boom"},
        stacktrace: [],
        telemetry_span_context: make_ref()
      })
    end

    assert_receive {:span, span(name: "caller", status: :undefined, attributes: attributes)}
    assert :otel_attributes.map(attributes) == %{}
  end

  test "the insert option fails at setup on an Oban without the insert telemetry it needs" do
    {:ok, keys} = :application.get_all_key(:oban)

    for vsn <- [~c"2.16.3", nil] do
      {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io})
      :ok = :peer.call(peer, :code, :add_pathsa, [:code.get_path()])

      if vsn do
        :ok =
          :peer.call(peer, :application, :load, [
            {:application, :oban, Keyword.put(keys, :vsn, vsn)}
          ])
      end

      error =
        assert_raise ArgumentError, fn ->
          :peer.call(peer, OpentelemetryOban, :setup, [[insert: []]])
        end

      assert error.message ==
               "OpentelemetryOban's insert option requires oban >= 2.17.0, " <>
                 "found #{vsn || "none"}. Upgrade oban or use OpentelemetryOban.insert/3."

      :peer.stop(peer)
    end

    assert :ok == OpentelemetryOban.setup(insert: [])
  end
end

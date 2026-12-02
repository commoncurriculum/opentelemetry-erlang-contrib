defmodule OpentelemetryOban.SendSpanTest do
  use DataCase

  import ExUnit.CaptureLog

  require OpenTelemetry.Tracer
  require Record

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry_api/include/opentelemetry.hrl") do
    Record.defrecord(name, spec)
  end

  setup do
    TestHelpers.export_spans_to_self()
    TestHelpers.remove_oban_handlers()

    start_oban(FailingOban, TestEngineThatFails)
    start_oban(UnnumberedOban, TestEngineWithUnnumberedJobs)
    start_oban(JoblessOban, TestEngineWithoutJobs)

    :ok
  end

  describe "the wrapper and the insert handler record the same insert" do
    test "ok" do
      recorded = record_both(& &1.insert(TestJob.new(%{})))

      assert {:returned, {:ok, %{worker: "TestJob", state: "available"}}} = recorded.result
      assert [span] = recorded.spans
      assert_inserted(span)
    end

    test "with options" do
      recorded = record_both(& &1.insert(TestJob.new(%{}), timeout: 5_000))

      assert {:returned, {:ok, %{worker: "TestJob"}}} = recorded.result
      assert [span] = recorded.spans
      assert_inserted(span)
    end

    test "of an invalid changeset" do
      recorded = record_both(& &1.insert(TestJob.new(%{}, max_attempts: -1)))

      assert recorded.result == {:returned, {:error, {:changeset, false}}}
      assert [span] = recorded.spans
      assert_rejected(span, "Ecto.InvalidChangesetError")
    end

    test "an engine rejects" do
      recorded = record_both(& &1.insert(FailingOban, TestJob.new(%{})))

      assert recorded.result == {:returned, {:error, :boom}}
      assert [span] = recorded.spans
      assert_rejected(span, :_OTHER)
    end

    test "the database rejects on a check constraint, classified from the valid input changeset" do
      changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :attempt, 5)
      recorded = record_both(& &1.insert(changeset))

      assert recorded.result == {:returned, {:error, {:changeset, false}}}
      assert [span] = recorded.spans
      assert_rejected(span, :_OTHER)
    end

    test "that raises in the database" do
      recorded = record_both(& &1.insert(nul_byte_job()))

      assert recorded.result == {:raised, Postgrex.Error}
      assert [span] = recorded.spans
      assert_exception(span, Postgrex.Error)
    end

    test "that conflicts with a unique job" do
      recorded =
        record_both(fn oban ->
          changeset = TestJob.new(%{"path" => inspect(oban)}, unique: [period: 60])
          {:ok, _job} = oban.insert(changeset)
          oban.insert(changeset)
        end)

      assert {:returned, {:ok, %{conflict?: true}}} = recorded.result
      assert [first, second] = recorded.spans
      assert_inserted(first)
      assert_inserted(second)
    end

    test "of a job whose meta is nil" do
      recorded = record_both(& &1.insert(TestJob.new(%{}, meta: nil)))

      assert {:returned, {:ok, %{meta: %{}}}} = recorded.result
      assert [span] = recorded.spans
      assert_inserted(span)
    end

    test "of something other than a changeset, which records no span" do
      recorded = record_both(& &1.insert(Oban, %{}))

      assert recorded.result == {:raised, FunctionClauseError}
      assert recorded.spans == []
    end

    test "of a job whose worker is not a string, which records no span" do
      changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :worker, {:not, :a, :string})
      recorded = record_both(& &1.insert(changeset))

      assert recorded.result == {:raised, Ecto.ChangeError}
      assert recorded.spans == []
    end

    test "whose job id is not an integer, keeping every job attribute" do
      {recorded, log} =
        with_log(fn -> record_both(& &1.insert(UnnumberedOban, TestJob.new(%{}))) end)

      refute log =~ "OpentelemetryOban"
      assert [%{attributes: attributes}] = recorded.spans

      assert %{
               "oban.job.job_id": "job-" <> _ = id,
               "messaging.message.id": id,
               "oban.job.priority": 0,
               "oban.job.max_attempts": 1
             } = attributes
    end

    test "whose engine returns no job, recording the insert without job attributes" do
      {recorded, log} =
        with_log(fn -> record_both(& &1.insert(JoblessOban, TestJob.new(%{}))) end)

      refute log =~ "OpentelemetryOban"
      assert recorded.result == {:returned, {:ok, :no_job}}

      assert [%{name: "send TestJob", status: :undefined, attributes: attributes}] =
               recorded.spans

      refute Map.has_key?(attributes, :"oban.job.job_id")
      refute Map.has_key?(attributes, :"error.type")
    end
  end

  describe "the wrapper and the insert handler record the same insert!" do
    test "raises what Oban.insert! raises for each rejection" do
      for {oban, changeset} <- [
            {FailingOban, TestJob.new(%{})},
            {Oban, TestJob.new(%{}, max_attempts: -1)}
          ] do
        assert raised(fn -> OpentelemetryOban.insert!(oban, changeset) end) ==
                 raised(fn -> Oban.insert!(oban, changeset) end)
      end
    end

    test "ok" do
      recorded = record_both(& &1.insert!(TestJob.new(%{})))

      assert {:returned, %{worker: "TestJob"}} = recorded.result
      assert [span] = recorded.spans
      assert_inserted(span)
    end

    test "with options" do
      recorded = record_both(& &1.insert!(TestJob.new(%{}), timeout: 5_000))

      assert {:returned, %{worker: "TestJob"}} = recorded.result
      assert [span] = recorded.spans
      assert_inserted(span)
    end

    test "of an invalid changeset" do
      recorded = record_both(& &1.insert!(TestJob.new(%{}, max_attempts: -1)))

      assert recorded.result == {:raised, Ecto.InvalidChangesetError}
      assert [span] = recorded.spans
      assert_rejected(span, "Ecto.InvalidChangesetError")
    end

    test "an engine rejects" do
      recorded = record_both(& &1.insert!(FailingOban, TestJob.new(%{})))

      assert recorded.result == {:raised, RuntimeError}
      assert [span] = recorded.spans
      assert_rejected(span, :_OTHER)
    end

    test "the database rejects on a check constraint, classified from the valid input changeset" do
      changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :attempt, 5)
      recorded = record_both(& &1.insert!(changeset))

      assert recorded.result == {:raised, Ecto.InvalidChangesetError}
      assert [span] = recorded.spans
      assert_rejected(span, :_OTHER)
    end

    test "that raises in the database" do
      recorded = record_both(& &1.insert!(nul_byte_job()))

      assert recorded.result == {:raised, Postgrex.Error}
      assert [span] = recorded.spans
      assert_exception(span, Postgrex.Error)
    end

    test "of a job whose meta is nil" do
      recorded = record_both(& &1.insert!(TestJob.new(%{}, meta: nil)))

      assert {:returned, %{meta: %{}}} = recorded.result
      assert [span] = recorded.spans
      assert_inserted(span)
    end

    test "of something other than a changeset, which records no span" do
      recorded = record_both(& &1.insert!(Oban, %{}))

      assert recorded.result == {:raised, FunctionClauseError}
      assert recorded.spans == []
    end

    test "of a job whose worker is not a string, which records no span" do
      changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :worker, {:not, :a, :string})
      recorded = record_both(& &1.insert!(changeset))

      assert recorded.result == {:raised, Ecto.ChangeError}
      assert recorded.spans == []
    end
  end

  describe "the wrapper and the insert handler record the same insert_all" do
    test "of a list" do
      recorded = record_both(& &1.insert_all([TestJob.new(%{}), TestJob.new(%{})]))

      assert {:returned, [%{worker: "TestJob"}, %{worker: "TestJob"}]} = recorded.result
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 2)
    end

    test "of a changesets wrapper" do
      recorded = record_both(& &1.insert_all(%{changesets: [TestJob.new(%{})]}))

      assert {:returned, [%{worker: "TestJob"}]} = recorded.result
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 1)
    end

    test "of a stream, which Oban alone evaluates" do
      recorded = record_both(& &1.insert_all(job_stream()))

      assert {:returned, [_, _]} = recorded.result
      assert recorded.evaluations == 2
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 2)
    end

    test "of a stream with options" do
      recorded = record_both(& &1.insert_all(job_stream(), timeout: 5_000))

      assert {:returned, [_, _]} = recorded.result
      assert recorded.evaluations == 2
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 2)
    end

    test "of a changesets wrapper of a stream" do
      recorded = record_both(& &1.insert_all(%{changesets: job_stream()}))

      assert {:returned, [_, _]} = recorded.result
      assert recorded.evaluations == 2
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 2)
    end

    test "of a function" do
      recorded = record_both(& &1.insert_all(fn _changes -> [TestJob.new(%{})] end))

      assert {:returned, [%{worker: "TestJob"}]} = recorded.result
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 1)
    end

    test "of an empty list" do
      recorded = record_both(& &1.insert_all([]))

      assert recorded.result == {:returned, []}
      assert [span] = recorded.spans
      assert_batch(span, "send", 0)
    end

    test "of different workers" do
      recorded =
        record_both(& &1.insert_all([TestJob.new(%{}), TestJobThatReturnsError.new(%{})]))

      assert {:returned, [_, _]} = recorded.result
      assert [span] = recorded.spans
      assert_batch(span, "send", 2)
    end

    test "of jobs whose meta is nil" do
      recorded =
        record_both(
          & &1.insert_all([TestJob.new(%{}, meta: nil), TestJob.new(%{}, meta: %{"kept" => 1})])
        )

      assert {:returned, [%{meta: %{}}, %{meta: %{"kept" => 1}}]} = recorded.result
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 2)
    end

    test "of a stream of jobs whose meta is nil" do
      recorded = record_both(& &1.insert_all(job_stream(meta: nil)))

      assert {:returned, [%{meta: %{}}, %{meta: %{}}]} = recorded.result
      assert recorded.evaluations == 2
      assert [span] = recorded.spans
      assert_batch(span, "send TestJob", 2)
    end

    test "an engine rejects" do
      recorded = record_both(& &1.insert_all(FailingOban, [TestJob.new(%{})]))

      assert recorded.result == {:returned, {:error, :boom}}
      assert [span] = recorded.spans
      assert_rejected(span, :_OTHER)
    end

    test "of an invalid changeset" do
      recorded = record_both(& &1.insert_all([TestJob.new(%{}, max_attempts: -1)]))

      assert recorded.result == {:raised, Ecto.InvalidChangesetError}
      assert [span] = recorded.spans
      assert_exception(span, Ecto.InvalidChangesetError)
    end

    test "of a changesets wrapper that raises in the database" do
      recorded = record_both(& &1.insert_all(%{changesets: [nul_byte_job()]}))

      assert recorded.result == {:raised, Postgrex.Error}
      assert [span] = recorded.spans
      assert_exception(span, Postgrex.Error)
    end

    test "of an improper list, which records no span" do
      recorded = record_both(& &1.insert_all([TestJob.new(%{}) | :improper]))

      assert {:raised, _exception} = recorded.result
      assert recorded.spans == []
    end

    test "of jobs whose worker is not a string, which records no span" do
      changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :worker, {:not, :a, :string})
      recorded = record_both(& &1.insert_all([changeset]))

      assert {:raised, _exception} = recorded.result
      assert recorded.spans == []
    end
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

  test "an insert stop or exception whose metadata the handler cannot read ends the span and leaves the handler attached" do
    OpentelemetryOban.setup(insert: [])

    starts = [
      insert_job: %{changeset: TestJob.new(%{})},
      insert_all_jobs: %{changesets: [TestJob.new(%{})]}
    ]

    for {event, start} <- starts, ending <- [:stop, :exception] do
      ref = make_ref()
      start = Map.put(start, :telemetry_span_context, ref)
      :telemetry.execute([:oban, :engine, event, :start], %{}, start)
      :telemetry.execute([:oban, :engine, event, ending], %{}, %{telemetry_span_context: ref})

      assert_receive {:span, span(name: "send TestJob")}
      assert OpenTelemetry.Tracer.current_span_ctx() == :undefined
      assert {OpentelemetryOban.InsertHandler, :insert} in handler_ids()
    end

    assert {:ok, %Oban.Job{}} = Oban.insert(TestJob.new(%{}))
    assert_receive {:span, span(name: "send TestJob", attributes: attributes)}
    assert %{"oban.job.job_id": _id} = :otel_attributes.map(attributes)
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

    for vsn <- [~c"2.16.3", ~c"not-a-version", nil] do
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

  defp record_both(insert) do
    wrapper = record(OpentelemetryOban, [], insert)
    handler = record(Oban, [insert: []], insert)
    assert {OpentelemetryOban.InsertHandler, :insert} in handler_ids()

    assert comparable(wrapper) == comparable(handler)
    wrapper
  end

  defp record(oban, setup_opts, insert) do
    refute_received {:span, _leaked}
    TestHelpers.remove_oban_handlers()
    OpentelemetryOban.setup(setup_opts)

    result =
      OpenTelemetry.Tracer.with_span "caller" do
        caller = OpenTelemetry.Tracer.current_span_ctx()
        result = attempt(fn -> insert.(oban) end)
        assert OpenTelemetry.Tracer.current_span_ctx() == caller
        result
      end

    assert_received {:span, span(name: "caller", span_id: caller_span_id)}
    spans = collect_spans()
    assert Enum.all?(spans, &match?(span(parent_span_id: ^caller_span_id), &1))

    %{
      result: result,
      evaluations: length(collect_evaluations()),
      spans: spans |> Enum.sort_by(&span(&1, :start_time)) |> Enum.map(&readable/1)
    }
  end

  defp raised(insert) do
    insert.()
  rescue
    exception in Ecto.InvalidChangesetError ->
      {Ecto.InvalidChangesetError, exception.action, exception.changeset.errors}

    exception ->
      {exception.__struct__, Exception.message(exception)}
  end

  defp attempt(fun) do
    {:returned, readable_result(fun.())}
  rescue
    exception -> {:raised, exception.__struct__}
  end

  defp readable_result(%Oban.Job{} = job) do
    job
    |> Map.take([:worker, :queue, :args, :state, :priority, :max_attempts, :tags, :conflict?])
    |> Map.update!(:args, &Map.delete(&1, "path"))
    |> Map.put(:meta, Map.drop(job.meta || %{}, ["traceparent", "tracestate"]))
  end

  defp readable_result(%Ecto.Changeset{} = changeset), do: {:changeset, changeset.valid?}
  defp readable_result(list) when is_list(list), do: Enum.map(list, &readable_result/1)

  defp readable_result(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> readable_result() |> List.to_tuple()

  defp readable_result(term), do: term

  defp readable(span) do
    %{
      name: span(span, :name),
      kind: span(span, :kind),
      status: span(span, :status),
      attributes: :otel_attributes.map(span(span, :attributes)),
      events:
        span
        |> span(:events)
        |> :otel_events.list()
        |> Enum.map(fn event(name: name, attributes: attributes) ->
          {name, :otel_attributes.map(attributes)}
        end)
    }
  end

  @ids [:"oban.job.job_id", :"messaging.message.id"]

  defp comparable(recorded) do
    Map.update!(recorded, :spans, fn spans ->
      Enum.map(spans, fn span ->
        span
        |> Map.update!(:attributes, &Map.drop(&1, @ids))
        |> Map.update!(:events, fn events ->
          for {name, attributes} <- events do
            {name,
             attributes
             |> Map.update(:"exception.message", nil, &is_binary/1)
             |> Map.update(:"exception.stacktrace", nil, &is_binary/1)}
          end
        end)
      end)
    end)
  end

  defp assert_inserted(span) do
    assert %{name: "send TestJob", kind: :producer, status: :undefined, events: []} = span

    assert %{
             "oban.job.job_id": id,
             "messaging.message.id": message_id,
             "oban.job.worker": "TestJob",
             "messaging.client.id": "TestJob",
             "messaging.destination.name": "events",
             "oban.job.priority": 0,
             "oban.job.max_attempts": 1
           } = span.attributes

    assert message_id == Integer.to_string(id)
    refute Map.has_key?(span.attributes, :"error.type")
  end

  defp assert_batch(span, name, count) do
    assert %{name: ^name, kind: :producer, status: :undefined, events: []} = span

    assert %{"messaging.batch.message_count": ^count, "messaging.system.name": :oban} =
             span.attributes

    refute Map.has_key?(span.attributes, :"error.type")
  end

  defp assert_rejected(span, error_type) do
    assert span.status == OpenTelemetry.status(:error, "")
    assert span.attributes[:"error.type"] == error_type
    assert span.events == []
  end

  defp assert_exception(span, module) do
    assert span.status == OpenTelemetry.status(:error, "")
    assert span.attributes[:"error.type"] == inspect(module)
    assert [{:exception, attributes}] = span.events
    assert attributes[:"exception.type"] == Atom.to_string(module)
    assert is_binary(attributes[:"exception.message"])
    assert is_binary(attributes[:"exception.stacktrace"])
  end

  defp nul_byte_job, do: TestJob.new(%{"text" => "nul \u0000 byte"})

  defp job_stream(opts \\ []) do
    test_pid = self()

    Stream.map(1..2, fn _ ->
      send(test_pid, :evaluated)
      TestJob.new(%{}, opts)
    end)
  end

  defp collect_spans do
    receive do
      {:span, span(name: "caller")} -> collect_spans()
      {:span, span() = span} -> [span | collect_spans()]
    after
      0 -> []
    end
  end

  defp collect_evaluations do
    receive do
      :evaluated -> [:evaluated | collect_evaluations()]
    after
      0 -> []
    end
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
end

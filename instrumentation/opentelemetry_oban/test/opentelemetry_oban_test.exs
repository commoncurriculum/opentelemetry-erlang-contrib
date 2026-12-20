defmodule OpentelemetryObanTest do
  use DataCase

  doctest OpentelemetryOban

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
    OpentelemetryOban.setup()

    :ok
  end

  test "records span on job insertion" do
    {:ok, %{id: id}} = OpentelemetryOban.insert(TestJob.new(%{}))
    message_id = Integer.to_string(id)
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "send TestJob",
                      attributes: attributes,
                      parent_span_id: :undefined,
                      kind: :producer,
                      status: :undefined
                    )}

    assert %{
             "messaging.destination.name": "events",
             "messaging.operation.name": "send",
             "oban.job.job_id": _job_id,
             "oban.job.max_attempts": 1,
             "oban.job.priority": 0,
             "oban.job.worker": "TestJob",
             "messaging.message.id": ^message_id,
             "messaging.client.id": "TestJob",
             "messaging.operation.type": :create,
             "messaging.system.name": :oban
           } = :otel_attributes.map(attributes)
  end

  test "job creation uses existing trace if present" do
    OpenTelemetry.Tracer.with_span "test span" do
      ctx = OpenTelemetry.Tracer.current_span_ctx()
      root_trace_id = OpenTelemetry.Span.trace_id(ctx)
      root_span_id = OpenTelemetry.Span.span_id(ctx)

      OpentelemetryOban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "send TestJob",
                        attributes: _attributes,
                        trace_id: ^root_trace_id,
                        parent_span_id: ^root_span_id,
                        kind: :producer,
                        status: :undefined
                      )}
    end
  end

  test "keeps existing meta information" do
    OpentelemetryOban.insert(TestJob.new(%{}, meta: %{foo: "bar"}))

    assert [job] = all_enqueued()
    assert job.meta["foo"] == "bar"
  end

  test "with b3multi, meta copied from an old job takes the current trace in any key case" do
    injector = :opentelemetry.get_text_map_injector()
    on_exit(fn -> :opentelemetry.set_text_map_injector(injector) end)
    :opentelemetry.set_text_map_injector(:otel_propagator_b3multi)

    trace_id =
      OpenTelemetry.Tracer.with_span "caller" do
        OpentelemetryOban.insert(
          TestJob.new(%{}, meta: %{"x-b3-traceid" => "0af7651916cd43dd8448eb211c80319c"})
        )

        OpenTelemetry.Span.hex_trace_id(OpenTelemetry.Tracer.current_span_ctx())
      end

    assert [job] = all_enqueued()
    assert job.meta["X-B3-TraceId"] == trace_id
    refute Map.has_key?(job.meta, "x-b3-traceid")
  end

  test "meta copied from an old job takes the current trace, not the old job's" do
    old_meta = %{
      "foo" => "bar",
      "Traceparent" => "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
      tracestate: "vendor=old",
      BAGGAGE: "old=value"
    }

    trace_id =
      OpenTelemetry.Tracer.with_span "caller" do
        OpentelemetryOban.insert(TestJob.new(%{}, meta: old_meta))
        OpenTelemetry.Span.hex_trace_id(OpenTelemetry.Tracer.current_span_ctx())
      end

    assert [job] = all_enqueued()
    assert job.meta["traceparent"] =~ trace_id
    assert Map.keys(job.meta) |> Enum.sort() == ["foo", "traceparent"]
  end

  test "tracing information is propagated between send and process" do
    OpentelemetryOban.insert(TestJob.new(%{}))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "send TestJob",
                      attributes: _attributes,
                      trace_id: send_trace_id,
                      span_id: send_span_id,
                      kind: :producer,
                      status: :undefined
                    )}

    assert_receive {:span,
                    span(
                      name: "process TestJob",
                      attributes: _attributes,
                      kind: :consumer,
                      status: :undefined,
                      trace_id: process_trace_id,
                      links: links
                    )}

    [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(links)

    # Process is ran asynchronously so we create a new trace, but still link
    # the traces together.
    assert send_trace_id != process_trace_id
  end

  test "no link is created on process when tracing info was not propagated" do
    # Using regular Oban, instead of OpentelemetryOban
    Oban.insert(TestJob.new(%{}))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "process TestJob",
                      attributes: _attributes,
                      kind: :consumer,
                      status: :undefined,
                      trace_id: _trace_id,
                      links: links
                    )}

    assert [] == :otel_links.list(links)
  end

  test "records spans for successful Oban jobs" do
    {:ok, %{id: id}} = OpentelemetryOban.insert(TestJob.new(%{}))
    message_id = Integer.to_string(id)
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "process TestJob",
                      attributes: attributes,
                      kind: :consumer,
                      status: :undefined
                    )}

    attrs = :otel_attributes.map(attributes)

    assert %{
             "messaging.destination.name": "events",
             "messaging.operation.name": "process",
             "oban.job.attempt": 1,
             "oban.job.duration_us": _duration,
             "oban.job.inserted_at": _inserted_at,
             "oban.job.job_id": ^id,
             "oban.job.max_attempts": 1,
             "oban.job.priority": 0,
             "oban.job.queue_time_us": _queue_time,
             "oban.job.scheduled_at": _scheduled_at,
             "oban.job.queue": "events",
             "oban.job.attempted_at": _attempted_at,
             "oban.job.worker": "TestJob",
             "messaging.message.id": ^message_id,
             "messaging.client.id": "TestJob",
             "messaging.operation.type": :process,
             "messaging.system.name": :oban
           } = attrs

    refute Map.has_key?(attrs, :"oban.job.workflow_id")
  end

  test "records the size of the job's args as stored" do
    args = %{"lesson_id" => "abc", "ids" => [1, 2, 3]}
    OpentelemetryOban.insert(TestJob.new(args))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span, span(name: "process TestJob", attributes: attributes)}

    assert :otel_attributes.map(attributes)[:"messaging.message.body.size"] ==
             byte_size(Jason.encode!(args))
  end

  test "records the job process's reductions, heap and off-heap binaries when the job ends" do
    OpentelemetryOban.insert(TestJobThatReturnsALargeBinary.new(%{}))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(name: "process TestJobThatReturnsALargeBinary", attributes: attributes)}

    assert %{
             "beam.process.heap.binary.memory": binary,
             "beam.process.heap.memory": heap,
             "beam.process.reductions": reductions
           } = :otel_attributes.map(attributes)

    assert is_integer(reductions) and reductions > 0
    assert is_integer(binary) and binary >= 16_000_000
    assert is_integer(heap) and heap < 16_000_000
  end

  test "records the workflow id when the job belongs to an Oban Pro workflow" do
    OpentelemetryOban.insert(TestJob.new(%{}, meta: %{"workflow_id" => "workflow-123"}))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "process TestJob",
                      attributes: attributes,
                      kind: :consumer,
                      status: :undefined
                    )}

    assert %{"oban.job.workflow_id": "workflow-123"} = :otel_attributes.map(attributes)
  end

  test "records spans for Oban jobs that stop with {:error, :something}" do
    {:ok, %{id: id}} = OpentelemetryOban.insert(TestJobThatReturnsError.new(%{}))
    message_id = Integer.to_string(id)
    assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :events)

    expected_status = OpenTelemetry.status(:error, "")

    assert_receive {:span,
                    span(
                      name: "process TestJobThatReturnsError",
                      attributes: attributes,
                      kind: :consumer,
                      events: events,
                      status: ^expected_status
                    )}

    attrs = :otel_attributes.map(attributes)

    assert %{
             "oban.job.attempt": 1,
             "oban.job.duration_us": _duration,
             "oban.job.inserted_at": _inserted_at,
             "oban.job.job_id": ^id,
             "oban.job.max_attempts": 1,
             "oban.job.priority": 0,
             "oban.job.queue_time_us": _queue_time,
             "oban.job.scheduled_at": _scheduled_at,
             "oban.job.worker": "TestJobThatReturnsError",
             "messaging.destination.name": "events",
             "messaging.operation.name": "process",
             "messaging.operation.type": :process,
             "messaging.system.name": :oban,
             "messaging.message.id": ^message_id,
             "messaging.client.id": "TestJobThatReturnsError",
             "error.type": "Oban.PerformError"
           } = attrs

    [
      event(
        name: :exception,
        attributes: event_attributes
      )
    ] = :otel_events.list(events)

    assert [:"exception.message", :"exception.stacktrace", :"exception.type"] ==
             Enum.sort(Map.keys(:otel_attributes.map(event_attributes)))
  end

  test "records spans for each retry" do
    OpentelemetryOban.insert(TestJobThatReturnsError.new(%{}, max_attempts: 2))

    assert %{success: 0, failure: 1, discard: 1} =
             Oban.drain_queue(queue: :events, with_scheduled: true, with_recursion: true)

    expected_status = OpenTelemetry.status(:error, "")

    assert_receive {:span,
                    span(
                      name: "send TestJobThatReturnsError",
                      trace_id: send_trace_id,
                      span_id: send_span_id
                    )}

    assert_receive {:span,
                    span(
                      name: "process TestJobThatReturnsError",
                      status: ^expected_status,
                      trace_id: first_process_trace_id,
                      links: job_1_links
                    )}

    [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(job_1_links)

    assert_receive {:span,
                    span(
                      name: "process TestJobThatReturnsError",
                      status: ^expected_status,
                      trace_id: second_process_trace_id,
                      links: job_2_links
                    )}

    [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(job_2_links)

    assert first_process_trace_id != second_process_trace_id
  end

  test "records spans for Oban jobs that stop with an exception" do
    {:ok, %{id: id}} = OpentelemetryOban.insert(TestJobThatRaisesException.new(%{}))
    message_id = Integer.to_string(id)
    assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :events)

    expected_status = OpenTelemetry.status(:error, "")

    assert_receive {:span,
                    span(
                      name: "process TestJobThatRaisesException",
                      attributes: attributes,
                      kind: :consumer,
                      events: events,
                      status: ^expected_status
                    )}

    attrs = :otel_attributes.map(attributes)

    assert %{
             "messaging.destination.name": "events",
             "messaging.operation.name": "process",
             "oban.job.attempt": 1,
             "oban.job.inserted_at": _inserted_at,
             "oban.job.job_id": ^id,
             "oban.job.max_attempts": 1,
             "oban.job.priority": 0,
             "oban.job.scheduled_at": _scheduled_at,
             "oban.job.worker": "TestJobThatRaisesException",
             "messaging.operation.type": :process,
             "messaging.message.id": ^message_id,
             "messaging.client.id": "TestJobThatRaisesException",
             "messaging.system.name": :oban,
             "error.type": "UndefinedFunctionError"
           } = attrs

    [
      event(
        name: :exception,
        attributes: event_attributes
      )
    ] = :otel_events.list(events)

    assert [:"exception.message", :"exception.stacktrace", :"exception.type"] ==
             Enum.sort(Map.keys(:otel_attributes.map(event_attributes)))
  end

  test "records spans for Oban jobs that stop with an unhandled throw" do
    {:ok, %{id: id}} = OpentelemetryOban.insert(TestJobThatThrowsValue.new(%{}))
    message_id = Integer.to_string(id)
    assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :events)

    expected_status = OpenTelemetry.status(:error, "")

    assert_receive {:span,
                    span(
                      name: "process TestJobThatThrowsValue",
                      attributes: attributes,
                      kind: :consumer,
                      events: events,
                      status: ^expected_status
                    )}

    attrs = :otel_attributes.map(attributes)

    assert %{
             "messaging.destination.name": "events",
             "messaging.operation.name": "process",
             "oban.job.attempt": 1,
             "oban.job.inserted_at": _inserted_at,
             "oban.job.job_id": ^id,
             "oban.job.max_attempts": 1,
             "oban.job.priority": 0,
             "oban.job.scheduled_at": _scheduled_at,
             "oban.job.worker": "TestJobThatThrowsValue",
             "messaging.operation.type": :process,
             "messaging.message.id": ^message_id,
             "messaging.client.id": "TestJobThatThrowsValue",
             "messaging.system.name": :oban,
             "error.type": "Oban.CrashError"
           } = attrs

    [
      event(
        name: :exception,
        attributes: event_attributes
      )
    ] = :otel_events.list(events)

    assert %{
             :"exception.type" => "Elixir.Oban.CrashError",
             :"exception.message" => "** (throw) \"value\"",
             :"exception.stacktrace" => _
           } = :otel_attributes.map(event_attributes)
  end

  test "records spans for Oban jobs that stop with an abnormal exit" do
    {:ok, %{id: id}} = OpentelemetryOban.insert(TestJobThatExitsAbnormally.new(%{}))
    message_id = Integer.to_string(id)
    assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :events)

    expected_status = OpenTelemetry.status(:error, "")

    assert_receive {:span,
                    span(
                      name: "process TestJobThatExitsAbnormally",
                      attributes: attributes,
                      kind: :consumer,
                      events: events,
                      status: ^expected_status
                    )}

    attrs = :otel_attributes.map(attributes)

    assert %{
             "messaging.destination.name": "events",
             "messaging.operation.name": "process",
             "oban.job.attempt": 1,
             "oban.job.inserted_at": _inserted_at,
             "oban.job.job_id": ^id,
             "oban.job.max_attempts": 1,
             "oban.job.priority": 0,
             "oban.job.scheduled_at": _scheduled_at,
             "oban.job.worker": "TestJobThatExitsAbnormally",
             "messaging.operation.type": :process,
             "messaging.message.id": ^message_id,
             "messaging.client.id": "TestJobThatExitsAbnormally",
             "messaging.system.name": :oban,
             "error.type": "Oban.CrashError"
           } = attrs

    [
      event(
        name: :exception,
        attributes: event_attributes
      )
    ] = :otel_events.list(events)

    assert %{
             :"exception.type" => "Elixir.Oban.CrashError",
             :"exception.message" => "** (exit) :abnormal",
             :"exception.stacktrace" => _
           } = :otel_attributes.map(event_attributes)
  end

  test "spans inside the job are associated with the job trace" do
    OpentelemetryOban.insert(TestJobWithInnerSpan.new(%{}))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "process TestJobWithInnerSpan",
                      kind: :consumer,
                      trace_id: trace_id,
                      span_id: process_span_id
                    )}

    assert_receive {:span,
                    span(
                      name: "span inside the job",
                      kind: :internal,
                      trace_id: ^trace_id,
                      parent_span_id: ^process_span_id
                    )}
  end

  test "OpentelemetryOban.insert!/2 returns job on successful insert" do
    %Oban.Job{} = OpentelemetryOban.insert!(TestJob.new(%{}))
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)
    assert_receive {:span, span(name: "send TestJob")}
    assert_receive {:span, span(name: "process TestJob")}
  end

  test "OpentelemetryOban.insert!/2 raises an error on failed insert" do
    assert_raise(
      Ecto.InvalidChangesetError,
      fn -> OpentelemetryOban.insert!(TestJob.new(%{}, max_attempts: -1)) end
    )

    assert %{success: 0, failure: 0} = Oban.drain_queue(queue: :events)

    expected_status = OpenTelemetry.status(:error, "")

    assert_receive {:span,
                    span(
                      name: "send TestJob",
                      attributes: send_attributes,
                      events: events,
                      status: ^expected_status
                    )}

    assert %{"error.type": "Ecto.InvalidChangesetError"} =
             :otel_attributes.map(send_attributes)

    assert [] == :otel_events.list(events)

    refute_received {:span, span(name: "process TestJob")}
  end

  test "tracing information is propagated when using insert_all/2" do
    OpentelemetryOban.insert_all([
      TestJob.new(%{}),
      TestJob.new(%{})
    ])

    assert %{success: 2, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span,
                    span(
                      name: "send TestJob",
                      attributes: send_attributes,
                      trace_id: send_trace_id,
                      span_id: send_span_id,
                      kind: :producer,
                      status: :undefined
                    )}

    send_attrs = :otel_attributes.map(send_attributes)

    assert %{
             "messaging.system.name": :oban,
             "messaging.operation.name": "send",
             "messaging.operation.type": :create,
             "messaging.batch.message_count": 2
           } = send_attrs

    assert_receive {:span,
                    span(
                      name: "process TestJob",
                      attributes: _attributes,
                      kind: :consumer,
                      status: :undefined,
                      trace_id: first_process_trace_id,
                      links: job_1_links
                    )}

    [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(job_1_links)

    assert_receive {:span,
                    span(
                      name: "process TestJob",
                      attributes: _attributes,
                      kind: :consumer,
                      status: :undefined,
                      trace_id: second_process_trace_id,
                      links: job_2_links
                    )}

    [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(job_2_links)

    # Process is ran asynchronously so we create a new trace, but still link
    # the traces together.
    assert send_trace_id != first_process_trace_id
    assert send_trace_id != second_process_trace_id
    assert first_process_trace_id != second_process_trace_id
  end

  test "a job whose meta is nil is inserted with trace context on every wrapper path" do
    job = fn -> TestJob.new(%{}, meta: nil) end
    stream = Stream.map(1..2, fn _ -> job.() end)

    assert {:ok, inserted} = OpentelemetryOban.insert(job.())
    assert %Oban.Job{} = inserted! = OpentelemetryOban.insert!(job.())
    assert [_, _] = listed = OpentelemetryOban.insert_all([job.(), job.()])
    assert [_, _] = streamed = OpentelemetryOban.insert_all(stream)

    for %Oban.Job{meta: meta} <- [inserted, inserted! | listed ++ streamed] do
      assert [{"traceparent", traceparent}] = Map.to_list(meta)
      assert is_binary(traceparent)
    end

    for _span <- 1..4, do: assert_receive({:span, span(name: "send TestJob")})
  end

  test "a job whose meta is not a map is passed to Oban as it is" do
    changeset = Ecto.Changeset.force_change(TestJob.new(%{}), :meta, [:not, :a, :map])

    raised = fn insert ->
      try do
        insert.(changeset)
      rescue
        exception -> {exception.__struct__, Exception.message(exception)}
      end
    end

    assert {Ecto.ChangeError, _message} = wrapped = raised.(&OpentelemetryOban.insert/1)
    assert wrapped == raised.(&Oban.insert/1)
  end

  test "the wrapper's trace context in meta keeps unique jobs on :meta from conflicting unless keys narrow it" do
    insert = fn args, meta, unique ->
      {:ok, job} = OpentelemetryOban.insert(TestJob.new(args, meta: meta, unique: unique))
      job.conflict?
    end

    on_meta = [period: 60, fields: [:args, :worker, :meta]]
    assert [false, false] = for(_ <- 1..2, do: insert.(%{"id" => 1}, %{}, on_meta))

    on_args_key = Keyword.put(on_meta, :keys, [:id])
    assert [false, false] = for(_ <- 1..2, do: insert.(%{"id" => 2}, %{}, on_args_key))

    on_meta_key = Keyword.put(on_meta, :keys, [:id, :slug])

    assert [false, true] =
             for(_ <- 1..2, do: insert.(%{"id" => 3}, %{"slug" => "a"}, on_meta_key))
  end

  test "OpentelemetryOban.insert/2 and insert!/2 take a changeset and options, as Oban's do" do
    OpenTelemetry.Tracer.with_span "caller" do
      assert {:ok, %Oban.Job{} = job} = OpentelemetryOban.insert(TestJob.new(%{}), timeout: 5_000)
      assert %Oban.Job{} = job! = OpentelemetryOban.insert!(TestJob.new(%{}), timeout: 5_000)
      assert is_binary(job.meta["traceparent"])
      assert is_binary(job!.meta["traceparent"])
    end

    assert_receive {:span, span(name: "send TestJob")}
    assert_receive {:span, span(name: "send TestJob")}
  end

  test "OpentelemetryOban.insert_all/1 inserts a stream, evaluating it once, with trace context" do
    test_pid = self()

    stream =
      Stream.map(1..2, fn _ ->
        send(test_pid, :evaluated)
        TestJob.new(%{})
      end)

    jobs =
      OpenTelemetry.Tracer.with_span "caller" do
        OpentelemetryOban.insert_all(stream)
      end

    assert [%Oban.Job{}, %Oban.Job{}] = jobs
    assert Enum.all?(jobs, &is_binary(&1.meta["traceparent"]))
    assert_received :evaluated
    assert_received :evaluated
    refute_received :evaluated

    assert_receive {:span, span(name: "send TestJob", attributes: attributes)}
    assert %{"messaging.batch.message_count": 2} = :otel_attributes.map(attributes)
  end

  test "works with Oban.Testing.perform_job helper function" do
    Oban.Testing.perform_job(TestJob, %{}, repo: TestRepo)

    assert_receive {:span, span(name: "process TestJob")}
  end
end

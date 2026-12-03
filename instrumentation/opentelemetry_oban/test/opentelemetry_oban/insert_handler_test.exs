defmodule OpentelemetryOban.InsertHandlerTest do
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
    TestHelpers.export_spans_to_self()

    TestHelpers.remove_oban_handlers()
    OpentelemetryOban.setup(insert: [])

    :ok
  end

  test "a plain Oban.insert records a send producer span under the current span" do
    {:ok, job} =
      OpenTelemetry.Tracer.with_span "caller" do
        Oban.insert(TestJob.new(%{}))
      end

    assert_receive {:span, span(name: "caller", span_id: caller_span_id)}

    assert_receive {:span,
                    span(
                      name: "send TestJob",
                      kind: :producer,
                      parent_span_id: ^caller_span_id,
                      attributes: attributes
                    )}

    assert %{
             "messaging.system.name": :oban,
             "messaging.operation.name": "send",
             "messaging.operation.type": :create,
             "messaging.client.id": "TestJob",
             "messaging.destination.name": "events",
             "messaging.message.id": Integer.to_string(job.id),
             "oban.job.worker": "TestJob",
             "oban.job.job_id": job.id,
             "oban.job.priority": 0,
             "oban.job.max_attempts": 1
           } == :otel_attributes.map(attributes)
  end

  test "Oban.insert_all records one send span with the batch's size" do
    OpenTelemetry.Tracer.with_span "caller" do
      Oban.insert_all([TestJob.new(%{}), TestJob.new(%{})])
    end

    assert_receive {:span, span(name: "caller", span_id: caller_span_id)}

    assert_receive {:span,
                    span(
                      name: "send TestJob",
                      kind: :producer,
                      parent_span_id: ^caller_span_id,
                      attributes: attributes
                    )}

    assert %{"messaging.batch.message_count": 2, "messaging.system.name": :oban} =
             :otel_attributes.map(attributes)
  end

  test "an Oban.insert_all batch of different workers is named after the operation alone" do
    Oban.insert_all([TestJob.new(%{}), TestJobThatReturnsError.new(%{})])

    assert_receive {:span, span(name: "send", attributes: attributes)}
    assert %{"messaging.batch.message_count": 2} = :otel_attributes.map(attributes)
  end

  test "Oban.insert_all evaluates a stream of changesets once, and the span counts the jobs" do
    test_pid = self()

    changesets =
      Stream.map(1..2, fn _ ->
        send(test_pid, :evaluated)
        TestJob.new(%{})
      end)

    Oban.insert_all(changesets)

    assert_received :evaluated
    assert_received :evaluated
    refute_received :evaluated

    assert_receive {:span, span(name: "send TestJob", attributes: attributes)}
    assert %{"messaging.batch.message_count": 2} = :otel_attributes.map(attributes)
  end

  test "with the internal handler on too, an insert's work is its send span and the caller stays current" do
    TestHelpers.remove_oban_handlers()
    OpentelemetryOban.setup(insert: [], internal: [])

    OpenTelemetry.Tracer.with_span "caller" do
      caller = OpenTelemetry.Tracer.current_span_ctx()
      Oban.insert(TestJob.new(%{}))
      assert OpenTelemetry.Tracer.current_span_ctx() == caller
      Oban.insert_all([TestJob.new(%{})])
      assert OpenTelemetry.Tracer.current_span_ctx() == caller
    end

    assert_receive {:span, span(name: "caller", span_id: caller_span_id)}
    assert_receive {:span, span(name: "send TestJob", parent_span_id: ^caller_span_id)}
    assert_receive {:span, span(name: "send TestJob", parent_span_id: ^caller_span_id)}
    refute_receive {:span, span(name: "oban.engine.insert_job")}
    refute_receive {:span, span(name: "oban.engine.insert_all_jobs")}
  end

  test "inserts record no span unless insert is turned on" do
    TestHelpers.remove_oban_handlers()
    OpentelemetryOban.setup()

    OpenTelemetry.Tracer.with_span "caller" do
      Oban.insert(TestJob.new(%{}))
    end

    assert_receive {:span, span(name: "caller")}
    refute_receive {:span, span(name: "send TestJob")}
  end

  test "the worker hook writes the current trace into the job's meta, so the job links to it" do
    {caller_trace_id, caller_span_id} =
      OpenTelemetry.Tracer.with_span "caller" do
        {:ok, args, opts} =
          OpentelemetryOban.InsertHandler.before_new(%{}, meta: %{"foo" => "bar"})

        {:ok, job} = Oban.insert(TestJob.new(args, opts))
        assert job.meta["foo"] == "bar"

        span_ctx = OpenTelemetry.Tracer.current_span_ctx()
        {OpenTelemetry.Span.trace_id(span_ctx), OpenTelemetry.Span.span_id(span_ctx)}
      end

    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

    assert_receive {:span, span(name: "process TestJob", links: links)}
    assert [link(trace_id: ^caller_trace_id, span_id: ^caller_span_id)] = :otel_links.list(links)
  end

  test "the worker hook writes the current trace into a job whose meta is nil" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        OpenTelemetry.Tracer.with_span "caller" do
          span_ctx = OpenTelemetry.Tracer.current_span_ctx()

          {:ok, args, opts} = OpentelemetryOban.InsertHandler.before_new(%{}, meta: nil)
          {:ok, job} = Oban.insert(TestJob.new(args, opts))

          assert job.meta["traceparent"] =~ OpenTelemetry.Span.hex_trace_id(span_ctx)
        end
      end)

    refute log =~ "OpentelemetryOban insert tracing failed"
  end

  test "the worker hook in a process with no span uses its caller's trace" do
    OpenTelemetry.Tracer.with_span "caller" do
      span_ctx = OpenTelemetry.Tracer.current_span_ctx()

      {:ok, _args, opts} =
        Task.async(fn -> OpentelemetryOban.InsertHandler.before_new(%{}, []) end) |> Task.await()

      assert opts[:meta]["traceparent"] =~ OpenTelemetry.Span.hex_trace_id(span_ctx)
    end
  end

  test "the worker hook keeps a trace context already in meta" do
    traceparent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

    OpenTelemetry.Tracer.with_span "caller" do
      assert {:ok, %{}, opts} =
               OpentelemetryOban.InsertHandler.before_new(%{},
                 meta: %{"traceparent" => traceparent}
               )

      assert opts[:meta]["traceparent"] == traceparent
    end
  end

  test "the worker hook adds none of the current context's fields to meta holding a traceparent" do
    traceparent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

    :otel_propagator_text_map.extract([
      {"traceparent", "00-1af7651916cd43dd8448eb211c80319c-c7ad6b7169203331-01"},
      {"tracestate", "vendor=value"},
      {"baggage", "key=value"}
    ])

    assert %{"tracestate" => "vendor=value", "baggage" => "key=value"} =
             Map.new(:otel_propagator_text_map.inject([]))

    assert {:ok, %{}, opts} =
             OpentelemetryOban.InsertHandler.before_new(%{},
               meta: %{"traceparent" => traceparent}
             )

    assert opts[:meta] == %{"traceparent" => traceparent}
  end

  test "the worker hook keeps meta's own baggage and adds a traceparent" do
    OpenTelemetry.Baggage.set("current", "value")

    OpenTelemetry.Tracer.with_span "caller" do
      span_ctx = OpenTelemetry.Tracer.current_span_ctx()

      for meta <- [%{"baggage" => "key=value"}, %{BAGGAGE: "key=value"}] do
        assert {:ok, %{}, opts} = OpentelemetryOban.InsertHandler.before_new(%{}, meta: meta)

        assert %{"baggage" => "key=value", "traceparent" => traceparent} = opts[:meta]
        assert traceparent =~ OpenTelemetry.Span.hex_trace_id(span_ctx)
        assert Map.keys(opts[:meta]) |> Enum.sort() == ["baggage", "traceparent"]
      end
    end
  end

  test "the worker hook keeps an atom-keyed traceparent and adds no field to it" do
    traceparent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

    :otel_propagator_text_map.extract([
      {"traceparent", "00-1af7651916cd43dd8448eb211c80319c-c7ad6b7169203331-01"},
      {"tracestate", "vendor=value"},
      {"baggage", "key=value"}
    ])

    assert {:ok, %{}, opts} =
             OpentelemetryOban.InsertHandler.before_new(%{}, meta: %{traceparent: traceparent})

    assert opts[:meta] == %{traceparent: traceparent}
  end

  test "the worker hook with no trace anywhere leaves the job without trace context" do
    assert {:ok, %{}, [meta: %{}]} = OpentelemetryOban.InsertHandler.before_new(%{}, [])
  end

  test "a rejected insert ends its send span and gives the caller its span back" do
    OpenTelemetry.Tracer.with_span "caller" do
      caller = OpenTelemetry.Tracer.current_span_ctx()
      assert {:error, _changeset} = Oban.insert(TestJob.new(%{}, max_attempts: -1))
      assert OpenTelemetry.Tracer.current_span_ctx() == caller
    end

    assert_receive {:span, span(name: "caller", span_id: caller_span_id)}
    assert_receive {:span, span(name: "send TestJob", parent_span_id: ^caller_span_id)}
  end
end

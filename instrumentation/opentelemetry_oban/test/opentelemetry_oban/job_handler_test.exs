defmodule OpentelemetryOban.JobHandlerTest do
  use DataCase

  require OpenTelemetry.Tracer
  require Record

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry_api/include/opentelemetry.hrl") do
    Record.defrecord(name, spec)
  end

  defp setup_otel do
    TestHelpers.export_spans_to_self()
    TestHelpers.remove_oban_handlers()
  end

  describe "inline testing mode" do
    setup do
      setup_otel()
      OpentelemetryOban.setup()

      start_supervised!(
        {Oban, name: InlineOban, repo: TestRepo, testing: :inline, notifier: Oban.Notifiers.PG}
      )

      :ok
    end

    test "records the process span when the job has no persisted timestamps" do
      assert {:ok, %{state: "completed"}} =
               OpentelemetryOban.insert(InlineOban, TestJob.new(%{}))

      assert_receive {:span, span(name: "process TestJob", attributes: attributes)}

      attrs = :otel_attributes.map(attributes)
      assert %{"oban.job.worker": "TestJob", "oban.job.queue": "events"} = attrs
      refute Map.has_key?(attrs, :"oban.job.inserted_at")
    end
  end

  describe "measurements" do
    setup do
      setup_otel()
      OpentelemetryOban.setup()
      :ok
    end

    test "a job event with only a duration still ends the span, and the handler stays attached" do
      job = %Oban.Job{
        id: 1,
        queue: "events",
        worker: "TestJob",
        priority: 0,
        attempt: 1,
        max_attempts: 1,
        meta: %{}
      }

      for event <- [:stop, :exception] do
        metadata = %{
          job: job,
          kind: :error,
          reason: %RuntimeError{message: "boom"},
          stacktrace: []
        }

        :telemetry.execute([:oban, :job, :start], %{system_time: System.system_time()}, metadata)
        :telemetry.execute([:oban, :job, event], %{duration: 1_000}, metadata)

        assert_receive {:span, span(name: "process TestJob", attributes: attributes)}
        attrs = :otel_attributes.map(attributes)
        assert Map.has_key?(attrs, :"oban.job.duration_us")
        refute Map.has_key?(attrs, :"oban.job.queue_time_us")
      end

      handler_ids = Enum.map(:telemetry.list_handlers([:oban, :job]), & &1.id)
      assert "#{OpentelemetryOban.JobHandler}.job_stop" in handler_ids
      assert "#{OpentelemetryOban.JobHandler}.job_exception" in handler_ids
    end

    test "a job whose id is not an integer records it as the message id, and the handler stays attached" do
      job = %Oban.Job{
        id: "job-1",
        queue: "events",
        worker: "TestJob",
        priority: 0,
        attempt: 1,
        max_attempts: 1,
        meta: %{}
      }

      :telemetry.execute([:oban, :job, :start], %{system_time: System.system_time()}, %{job: job})
      :telemetry.execute([:oban, :job, :stop], %{duration: 1_000}, %{job: job})

      assert_receive {:span, span(name: "process TestJob", attributes: attributes)}

      assert %{"oban.job.job_id": "job-1", "messaging.message.id": "job-1"} =
               :otel_attributes.map(attributes)

      handler_ids = Enum.map(:telemetry.list_handlers([:oban, :job]), & &1.id)
      assert "#{OpentelemetryOban.JobHandler}.job_start" in handler_ids
    end

    test "stop and exception in a process that never saw start leave its span and context alone" do
      job = %Oban.Job{
        id: 1,
        queue: "events",
        worker: "TestJob",
        priority: 0,
        attempt: 1,
        max_attempts: 1,
        meta: %{}
      }

      metadata = %{
        job: job,
        kind: :error,
        reason: %Oban.TimeoutError{message: "timed out"},
        stacktrace: []
      }

      OpenTelemetry.Tracer.with_span "producer" do
        ctx = OpenTelemetry.Ctx.get_current()

        for event <- [:exception, :stop] do
          :telemetry.execute([:oban, :job, event], %{duration: 1_000}, metadata)
          assert OpenTelemetry.Ctx.get_current() == ctx
        end
      end

      assert_receive {:span,
                      span(
                        name: "producer",
                        attributes: attributes,
                        events: events,
                        status: status
                      )}

      assert :otel_attributes.map(attributes) == %{}
      assert :otel_events.list(events) == []
      assert status == :undefined
      refute_receive {:span, span(name: "process TestJob")}
    end

    test "duration and queue time arrive in native units and are recorded in microseconds" do
      job = %Oban.Job{
        id: 1,
        queue: "events",
        worker: "TestJob",
        priority: 0,
        attempt: 1,
        max_attempts: 1,
        meta: %{}
      }

      :telemetry.execute([:oban, :job, :start], %{system_time: System.system_time()}, %{job: job})

      :telemetry.execute(
        [:oban, :job, :stop],
        %{
          duration: System.convert_time_unit(3, :millisecond, :native),
          queue_time: System.convert_time_unit(2, :millisecond, :native)
        },
        %{job: job}
      )

      assert_receive {:span, span(name: "process TestJob", attributes: attributes)}

      assert %{"oban.job.duration_us": 3_000, "oban.job.queue_time_us": 2_000} =
               :otel_attributes.map(attributes)
    end
  end

  for relationship <- [:link, :child, :none] do
    @relationship relationship

    describe "span_relationship: #{relationship}, a job whose meta is nil" do
      setup do
        setup_otel()
        OpentelemetryOban.setup(job: [span_relationship: @relationship])
        :ok
      end

      test "gets a process span, and later jobs still get one" do
        {:ok, _} = Oban.insert(TestJob.new(%{}, meta: nil))
        assert %{success: 1} = Oban.drain_queue(queue: :events)
        assert_receive {:span, span(name: "process TestJob")}

        {:ok, _} = Oban.insert(TestJob.new(%{}))
        assert %{success: 1} = Oban.drain_queue(queue: :events)
        assert_receive {:span, span(name: "process TestJob")}
      end
    end
  end

  describe "span_relationship: :child" do
    setup do
      setup_otel()
      OpentelemetryOban.setup(job: [span_relationship: :child])
      :ok
    end

    test "process span continues the propagated trace as a child of the send span" do
      OpenTelemetry.Tracer.with_span "parent operation" do
        parent_ctx = OpenTelemetry.Tracer.current_span_ctx()
        parent_trace_id = OpenTelemetry.Span.trace_id(parent_ctx)

        OpentelemetryOban.insert(TestJob.new(%{}))
        assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

        assert_receive {:span,
                        span(
                          name: "send TestJob",
                          trace_id: ^parent_trace_id,
                          span_id: send_span_id
                        )}

        assert_receive {:span,
                        span(
                          name: "process TestJob",
                          kind: :consumer,
                          trace_id: ^parent_trace_id,
                          parent_span_id: ^send_span_id,
                          links: links
                        )}

        assert [] == :otel_links.list(links)
      end
    end

    test "process span starts a new trace when no parent context was propagated" do
      Oban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "process TestJob",
                        kind: :consumer,
                        parent_span_id: :undefined,
                        links: links
                      )}

      assert [] == :otel_links.list(links)
    end

    test "inner spans inside job are children of the process span" do
      OpenTelemetry.Tracer.with_span "parent operation" do
        OpentelemetryOban.insert(TestJobWithInnerSpan.new(%{}))
        assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

        assert_receive {:span,
                        span(
                          name: "process TestJobWithInnerSpan",
                          kind: :consumer,
                          trace_id: process_trace_id,
                          span_id: process_span_id
                        )}

        assert_receive {:span,
                        span(
                          name: "span inside the job",
                          kind: :internal,
                          trace_id: ^process_trace_id,
                          parent_span_id: ^process_span_id
                        )}
      end
    end

    test "retries share the same propagated trace and are children of the send span" do
      OpenTelemetry.Tracer.with_span "parent operation" do
        parent_ctx = OpenTelemetry.Tracer.current_span_ctx()
        parent_trace_id = OpenTelemetry.Span.trace_id(parent_ctx)

        OpentelemetryOban.insert(TestJobThatReturnsError.new(%{}, max_attempts: 2))

        assert %{success: 0, failure: 1, discard: 1} =
                 Oban.drain_queue(queue: :events, with_scheduled: true, with_recursion: true)

        assert_receive {:span,
                        span(
                          name: "send TestJobThatReturnsError",
                          trace_id: ^parent_trace_id,
                          span_id: send_span_id
                        )}

        assert_receive {:span,
                        span(
                          name: "process TestJobThatReturnsError",
                          trace_id: first_process_trace_id,
                          parent_span_id: first_parent_span_id
                        )}

        assert_receive {:span,
                        span(
                          name: "process TestJobThatReturnsError",
                          trace_id: second_process_trace_id,
                          parent_span_id: second_parent_span_id
                        )}

        assert first_process_trace_id == parent_trace_id
        assert second_process_trace_id == parent_trace_id
        assert first_parent_span_id == send_span_id
        assert second_parent_span_id == send_span_id
      end
    end
  end

  describe "span_relationship: :link (default)" do
    setup do
      setup_otel()
      OpentelemetryOban.setup(job: [span_relationship: :link])
      :ok
    end

    test "process span creates a new trace with a link to the send span" do
      OpentelemetryOban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "send TestJob",
                        trace_id: send_trace_id,
                        span_id: send_span_id
                      )}

      assert_receive {:span,
                      span(
                        name: "process TestJob",
                        kind: :consumer,
                        trace_id: process_trace_id,
                        parent_span_id: :undefined,
                        links: links
                      )}

      [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(links)
      assert send_trace_id != process_trace_id
    end

    test "no link is created when no parent context was propagated" do
      Oban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "process TestJob",
                        kind: :consumer,
                        parent_span_id: :undefined,
                        links: links
                      )}

      assert [] == :otel_links.list(links)
    end

    test "inner spans inside job are children of the process span" do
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

    test "retries each create a new trace with links" do
      OpentelemetryOban.insert(TestJobThatReturnsError.new(%{}, max_attempts: 2))

      assert %{success: 0, failure: 1, discard: 1} =
               Oban.drain_queue(queue: :events, with_scheduled: true, with_recursion: true)

      assert_receive {:span,
                      span(
                        name: "send TestJobThatReturnsError",
                        trace_id: send_trace_id,
                        span_id: send_span_id
                      )}

      assert_receive {:span,
                      span(
                        name: "process TestJobThatReturnsError",
                        trace_id: first_process_trace_id,
                        links: job_1_links
                      )}

      [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(job_1_links)

      assert_receive {:span,
                      span(
                        name: "process TestJobThatReturnsError",
                        trace_id: second_process_trace_id,
                        links: job_2_links
                      )}

      [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(job_2_links)

      assert first_process_trace_id != second_process_trace_id
    end
  end

  describe "span_relationship: :none" do
    setup do
      setup_otel()
      OpentelemetryOban.setup(job: [span_relationship: :none])
      :ok
    end

    test "process span has no links and no parent context when trace was propagated" do
      OpentelemetryOban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "send TestJob",
                        trace_id: send_trace_id
                      )}

      assert_receive {:span,
                      span(
                        name: "process TestJob",
                        kind: :consumer,
                        trace_id: process_trace_id,
                        parent_span_id: :undefined,
                        links: links
                      )}

      assert [] == :otel_links.list(links)
      assert send_trace_id != process_trace_id
    end

    test "process span has no links when no parent context was propagated" do
      Oban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "process TestJob",
                        kind: :consumer,
                        parent_span_id: :undefined,
                        links: links
                      )}

      assert [] == :otel_links.list(links)
    end

    test "inner spans inside job are children of the process span" do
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
  end

  for relationship <- [:child, :link, :none] do
    @relationship relationship

    describe "span_relationship: #{relationship}, a job run in the caller's process" do
      setup do
        setup_otel()
        OpentelemetryOban.setup(job: [span_relationship: @relationship])
        :ok
      end

      test "perform_job of a job that succeeds leaves the caller's context as it was" do
        {meta, sender_span_id} = propagated_meta()
        OpenTelemetry.Baggage.set("caller", "kept")

        OpenTelemetry.Tracer.with_span "outer" do
          outer = OpenTelemetry.Tracer.current_span_ctx()
          caller_ctx = OpenTelemetry.Ctx.get_current()

          assert :ok = perform_job(TestJob, %{}, meta: meta)

          assert OpenTelemetry.Ctx.get_current() == caller_ctx
          assert OpenTelemetry.Tracer.current_span_ctx() == outer
          assert %{"caller" => {"kept", _}} = OpenTelemetry.Baggage.get_all()
        end

        assert_receive {:span, span(name: "process TestJob", parent_span_id: parent_span_id)}
        assert parent_span_id == expected_parent(@relationship, sender_span_id)
      end

      test "perform_job with atom-keyed trace context meta relates the job to that trace" do
        {meta, sender_span_id} = propagated_meta()
        atom_meta = Map.new(meta, fn {key, value} -> {String.to_atom(key), value} end)

        assert :ok = perform_job(TestJob, %{}, meta: atom_meta)

        assert_receive {:span, span(name: "process TestJob", parent_span_id: parent_span_id)}
        assert parent_span_id == expected_parent(@relationship, sender_span_id)
      end

      test "perform_job of a job that raises leaves the caller's context as it was" do
        {meta, sender_span_id} = propagated_meta()
        OpenTelemetry.Baggage.set("caller", "kept")

        OpenTelemetry.Tracer.with_span "outer" do
          caller_ctx = OpenTelemetry.Ctx.get_current()

          assert_raise UndefinedFunctionError, fn ->
            perform_job(TestJobThatRaisesException, %{}, meta: meta)
          end

          assert OpenTelemetry.Ctx.get_current() == caller_ctx
        end

        assert_receive {:span,
                        span(
                          name: "process TestJobThatRaisesException",
                          parent_span_id: parent_span_id,
                          status: {:status, :error, _}
                        )}

        assert parent_span_id == expected_parent(@relationship, sender_span_id)
      end

      test "drain_queue leaves the caller's context as it was after jobs that succeed and raise" do
        {meta, sender_span_id} = propagated_meta()
        Oban.insert(TestJob.new(%{}, meta: meta))
        Oban.insert(TestJobThatRaisesException.new(%{}, meta: meta))
        OpenTelemetry.Baggage.set("caller", "kept")

        OpenTelemetry.Tracer.with_span "outer" do
          caller_ctx = OpenTelemetry.Ctx.get_current()

          assert %{success: 1, discard: 1} = Oban.drain_queue(queue: :events)

          assert OpenTelemetry.Ctx.get_current() == caller_ctx
        end

        expected_parent = expected_parent(@relationship, sender_span_id)
        assert_receive {:span, span(name: "process TestJob", parent_span_id: ^expected_parent)}

        assert_receive {:span,
                        span(
                          name: "process TestJobThatRaisesException",
                          parent_span_id: ^expected_parent
                        )}
      end

      test "a job with nothing propagated, run inside an unsampled span, is an exported root" do
        unsampled_trace_id = 0x1234
        unsampled = :otel_tracer.non_recording_span(unsampled_trace_id, 0x5678, 0)
        OpenTelemetry.Tracer.set_current_span(unsampled)
        caller_ctx = OpenTelemetry.Ctx.get_current()

        assert :ok = perform_job(TestJob, %{})

        assert OpenTelemetry.Ctx.get_current() == caller_ctx

        assert_receive {:span,
                        span(
                          name: "process TestJob",
                          trace_id: trace_id,
                          parent_span_id: :undefined
                        )}

        refute trace_id == unsampled_trace_id
      end

      test "with no span current, the caller has none after the job either" do
        caller_ctx = OpenTelemetry.Ctx.get_current()

        assert :ok = perform_job(TestJob, %{})

        assert OpenTelemetry.Ctx.get_current() == caller_ctx
        assert OpenTelemetry.Tracer.current_span_ctx() == :undefined
      end

      test "the job sees the caller's baggage, and the caller's context is unchanged after" do
        OpenTelemetry.Baggage.set("caller", "kept")

        OpenTelemetry.Tracer.with_span "outer" do
          caller_ctx = OpenTelemetry.Ctx.get_current()

          assert :ok = perform_job(TestJobThatSendsBaggage, %{})

          assert OpenTelemetry.Ctx.get_current() == caller_ctx
        end

        assert_receive {:job_baggage, %{"caller" => {"kept", _}}}

        assert_receive {:span,
                        span(name: "process TestJobThatSendsBaggage", parent_span_id: parent)}

        assert parent == :undefined
      end

      test "a job that leaves another context attached still gets its duration on its span" do
        OpenTelemetry.Tracer.with_span "outer" do
          caller_ctx = OpenTelemetry.Ctx.get_current()

          assert :ok = perform_job(TestJobThatLeavesCtxAttached, %{})

          assert OpenTelemetry.Ctx.get_current() == caller_ctx
        end

        assert_receive {:span,
                        span(name: "process TestJobThatLeavesCtxAttached", attributes: attributes)}

        assert Map.has_key?(:otel_attributes.map(attributes), :"oban.job.duration_us")
      end

      test "a job that performs a job puts back each job's context in turn" do
        OpenTelemetry.Tracer.with_span "outer" do
          caller_ctx = OpenTelemetry.Ctx.get_current()

          assert :ok = perform_job(TestJobThatPerformsJob, %{})

          assert OpenTelemetry.Ctx.get_current() == caller_ctx
        end

        assert_receive {:span,
                        span(name: "process TestJobThatPerformsJob", span_id: outer_job_span_id)}

        assert_receive {:span,
                        span(name: "process TestJobWithInnerSpan", parent_span_id: inner_parent)}

        assert inner_parent == :undefined

        assert_receive {:span,
                        span(name: "span after the inner job", parent_span_id: ^outer_job_span_id)}
      end
    end
  end

  defp propagated_meta do
    OpenTelemetry.Tracer.with_span "sender" do
      sender_span_id = OpenTelemetry.Span.span_id(OpenTelemetry.Tracer.current_span_ctx())
      {Map.new(:otel_propagator_text_map.inject([])), sender_span_id}
    end
  end

  defp expected_parent(:child, propagated_parent_span_id), do: propagated_parent_span_id
  defp expected_parent(_root, _propagated_parent_span_id), do: :undefined

  describe "default span_relationship" do
    setup do
      setup_otel()
      OpentelemetryOban.setup()
      :ok
    end

    test "defaults to :link behavior" do
      OpentelemetryOban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      assert_receive {:span,
                      span(
                        name: "send TestJob",
                        trace_id: send_trace_id,
                        span_id: send_span_id
                      )}

      assert_receive {:span,
                      span(
                        name: "process TestJob",
                        kind: :consumer,
                        trace_id: process_trace_id,
                        parent_span_id: :undefined,
                        links: links
                      )}

      [link(trace_id: ^send_trace_id, span_id: ^send_span_id)] = :otel_links.list(links)
      assert send_trace_id != process_trace_id
    end
  end

  describe "job: :disabled" do
    setup do
      setup_otel()
      OpentelemetryOban.setup(job: :disabled)
      :ok
    end

    test "does not create process spans when job handler is disabled" do
      Oban.insert(TestJob.new(%{}))
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :events)

      refute_receive {:span, span(name: "process TestJob")}, 100
    end
  end

  describe "messaging.process.duration" do
    setup do
      setup_otel()
      OpentelemetryOban.setup()
      Process.register(self(), :opentelemetry_oban_metrics)
      :ok
    end

    test "records one measurement per processed job, with error.type for failures" do
      before = process_duration_counts()

      for worker <- [
            TestJob,
            TestJobThatRaisesException,
            TestJobThatReturnsError,
            TestJobThatThrowsValue
          ] do
        Oban.insert(worker.new(%{}))
      end

      assert %{success: 1, discard: 3} = Oban.drain_queue(queue: :events)

      job = %{
        "messaging.system.name": :oban,
        "messaging.operation.name": "process",
        "messaging.operation.type": :process,
        "messaging.destination.name": "events"
      }

      expected =
        Map.merge(
          before,
          %{
            job => 1,
            Map.put(job, :"error.type", "UndefinedFunctionError") => 1,
            Map.put(job, :"error.type", "Oban.PerformError") => 1,
            Map.put(job, :"error.type", "Oban.CrashError") => 1
          },
          fn _attributes, count, new -> count + new end
        )

      assert process_duration_counts() == expected
    end

    test "a metrics failure leaves the job spans attached" do
      :ok = Application.stop(:opentelemetry_experimental)
      on_exit(fn -> {:ok, _} = Application.ensure_all_started(:opentelemetry_experimental) end)

      Oban.insert(TestJob.new(%{}))
      assert %{success: 1} = Oban.drain_queue(queue: :events)

      assert_receive {:span, span(name: "process TestJob")}

      handler_ids = Enum.map(:telemetry.list_handlers([:oban, :job]), & &1.id)
      assert "#{OpentelemetryOban.JobHandler}.job_stop" in handler_ids
      refute "#{OpentelemetryOban.JobHandler}.process_duration" in handler_ids
    end
  end

  for name <- [:metric, :histogram, :histogram_datapoint] do
    Record.defrecord(
      name,
      Record.extract(name, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
    )
  end

  defp process_duration_counts do
    :otel_meter_server.force_flush()

    receive do
      {:otel_metric,
       metric(
         name: :"messaging.process.duration",
         unit: :s,
         data: histogram(datapoints: datapoints)
       )} ->
        Map.new(datapoints, fn histogram_datapoint(attributes: attributes, count: count) ->
          {attributes, count}
        end)
    after
      100 -> %{}
    end
  end
end

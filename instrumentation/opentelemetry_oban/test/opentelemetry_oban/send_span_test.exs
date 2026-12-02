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

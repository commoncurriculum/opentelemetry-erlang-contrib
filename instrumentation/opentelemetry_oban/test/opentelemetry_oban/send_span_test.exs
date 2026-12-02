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

    :ok
  end

  @paths %{
    "the OpentelemetryOban wrapper" => {[], OpentelemetryOban},
    "the insert handler" => {[insert: []], Oban}
  }

  @calls [:insert, :insert!, :insert_all]

  @changesets %{
    ok: quote(do: TestJob.new(%{})),
    rejected: quote(do: TestJob.new(%{}, max_attempts: -1)),
    engine_raise: quote(do: TestJob.new(%{"text" => "nul \u0000 byte"}))
  }

  for {path, {setup_opts, module}} <- @paths,
      call <- @calls,
      {outcome, changeset} <- @changesets do
    test "#{call} through #{path}: #{outcome}" do
      OpentelemetryOban.setup(unquote(setup_opts))
      changeset = unquote(changeset)
      run(unquote(module), unquote(call), changeset)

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

  defp run(module, :insert_all, changeset), do: attempt(fn -> module.insert_all([changeset]) end)
  defp run(module, call, changeset), do: attempt(fn -> apply(module, call, [changeset]) end)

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

  defp assert_recorded(:rejected, _call, status, attributes, events) do
    assert status == OpenTelemetry.status(:error, "")
    assert %{"error.type": "Ecto.InvalidChangesetError"} = attributes
    assert events == []
  end

  defp assert_recorded(:engine_raise, _call, status, attributes, events) do
    assert status == OpenTelemetry.status(:error, "")
    assert %{"error.type": "Postgrex.Error"} = attributes
    assert [event(name: :exception, attributes: event_attributes)] = events

    assert %{"exception.type": "Elixir.Postgrex.Error"} =
             :otel_attributes.map(event_attributes)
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

  test "a send span ends and gives the caller its span back even if recording its result raises" do
    OpentelemetryOban.setup(insert: [])
    metadata = %{changesets: [], telemetry_span_context: make_ref()}

    OpenTelemetry.Tracer.with_span "caller" do
      caller = OpenTelemetry.Tracer.current_span_ctx()
      :telemetry.execute([:oban, :engine, :insert_all_jobs, :start], %{}, metadata)

      :telemetry.execute(
        [:oban, :engine, :insert_all_jobs, :stop],
        %{},
        Map.put(metadata, :jobs, [:not_a_job])
      )

      assert OpenTelemetry.Tracer.current_span_ctx() == caller
    end

    assert_receive {:span, span(name: "caller", span_id: caller_span_id)}
    assert_receive {:span, span(name: "send", parent_span_id: ^caller_span_id)}
    assert {OpentelemetryOban.InsertHandler, :insert} in handler_ids()
  end

  test "the insert option fails at setup on an Oban without the insert telemetry it needs" do
    for vsn <- [~c"2.16.3", nil] do
      error =
        assert_raise ArgumentError, fn ->
          OpentelemetryOban.InsertHandler.ensure_supported_oban!(vsn)
        end

      assert error.message ==
               "OpentelemetryOban's insert option requires oban >= 2.17.0, " <>
                 "found #{vsn || "none"}. Upgrade oban or use OpentelemetryOban.insert/3."
    end

    assert :ok == OpentelemetryOban.InsertHandler.ensure_supported_oban!(~c"2.17.0")
  end

  defp handler_ids, do: Enum.map(:telemetry.list_handlers([:oban, :engine]), & &1.id)
end

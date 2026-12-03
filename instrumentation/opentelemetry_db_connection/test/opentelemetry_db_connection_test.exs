defmodule OpentelemetryDBConnectionTest do
  use ExUnit.Case

  require Record

  for {name, spec} <-
        Record.extract_all(from_lib: "opentelemetry_experimental/include/otel_metrics.hrl") do
    Record.defrecord(name, spec)
  end

  setup_all do
    OpentelemetryDBConnection.setup()
    on_exit(fn -> :telemetry.detach(OpentelemetryDBConnection) end)
  end

  setup do
    Process.register(self(), :otel_db_connection_metric_test)
    :ok
  end

  defp clickhouse(opts) do
    start_supervised!(
      {Ch,
       [
         hostname: Application.fetch_env!(:opentelemetry_db_connection, :clickhouse_hostname),
         port: Application.fetch_env!(:opentelemetry_db_connection, :clickhouse_port)
       ] ++ opts},
      id: make_ref()
    )
  end

  defp postgres(opts) do
    start_supervised!(
      {Postgrex,
       [
         hostname: Application.fetch_env!(:opentelemetry_db_connection, :postgres_hostname),
         username: "postgres",
         password: "postgres",
         database: "postgres"
       ] ++ opts},
      id: opts[:label] || make_ref()
    )
  end

  defp recorded(metric_name, pool_name) do
    :otel_meter_server.force_flush()
    metrics = Map.merge(Process.get(:metrics, %{}), collect_metrics(), fn _, a, b -> a ++ b end)
    Process.put(:metrics, metrics)

    Enum.find(
      Map.get(metrics, metric_name, []),
      &match?(
        histogram_datapoint(attributes: %{"db.client.connection.pool.name": ^pool_name}),
        &1
      )
    ) || flunk("no #{metric_name} datapoint for #{pool_name}")
  end

  test "a ClickHouse query records its pool's wait and use time, named by the pool's label" do
    pool = clickhouse(label: OtelClickhousePool)
    Ch.query!(pool, "SELECT 1")

    assert histogram_datapoint(count: 1, attributes: attributes) =
             recorded(:"db.client.connection.wait_time", "OtelClickhousePool")

    assert attributes == %{
             "db.client.connection.pool.name": "OtelClickhousePool",
             "db.system.name": :clickhouse
           }

    assert histogram_datapoint(count: 1, sum: sum) =
             recorded(:"db.client.connection.use_time", "OtelClickhousePool")

    assert sum > 0
  end

  test "a pool with no label is named by its driver" do
    pool = postgres([])
    Postgrex.query!(pool, "SELECT 1", [])

    assert histogram_datapoint(attributes: %{"db.system.name": :postgresql}) =
             recorded(:"db.client.connection.use_time", "Postgrex.Protocol")
  end

  test "use time covers everything done with the connection checked out" do
    pool = clickhouse(label: "otel_run_pool")

    DBConnection.run(pool, fn conn ->
      Ch.query!(conn, "SELECT 1")
      Process.sleep(100)
      Ch.query!(conn, "SELECT 2")
    end)

    assert histogram_datapoint(count: 1, sum: sum) =
             recorded(:"db.client.connection.use_time", "otel_run_pool")

    assert sum >= 0.1
  end

  test "wait time covers the time spent queued for a busy connection" do
    pool = clickhouse(label: "otel_queue_pool", pool_size: 1)
    test = self()

    Task.start(fn ->
      DBConnection.run(pool, fn _conn ->
        send(test, :holding)
        Process.sleep(100)
      end)
    end)

    assert_receive :holding
    Ch.query!(pool, "SELECT 1")

    assert histogram_datapoint(count: 2, max: max) =
             recorded(:"db.client.connection.wait_time", "otel_queue_pool")

    assert max >= 0.09
  end

  test "a caller dropped from the queue counts a timeout and records no wait time" do
    pool =
      postgres(label: "otel_dropped_pool", pool_size: 1, queue_target: 10, queue_interval: 10)

    connected? = fn -> match?({:ok, _}, Postgrex.query(pool, "SELECT 1", [])) end
    assert Enum.any?(1..100, fn _ -> connected?.() || (Process.sleep(20) && false) end)
    :otel_meter_server.force_flush()
    collect_metrics()
    test = self()

    Task.start(fn ->
      DBConnection.run(pool, fn _conn ->
        send(test, :holding)
        Process.sleep(300)
      end)
    end)

    assert_receive :holding, 2_000

    assert_raise DBConnection.ConnectionError, fn ->
      Postgrex.query!(pool, "SELECT 1", [], queue_target: 10, queue_interval: 10)
    end

    :otel_meter_server.force_flush()
    metrics = collect_metrics()

    pool_attributes = %{
      "db.client.connection.pool.name": "otel_dropped_pool",
      "db.system.name": :postgresql
    }

    refute Enum.any?(
             metrics[:"db.client.connection.wait_time"],
             &match?(
               histogram_datapoint(attributes: %{"error.type": _}),
               &1
             )
           )

    assert Enum.any?(metrics[:"db.client.connection.timeouts"], &(elem(&1, 1) == pool_attributes))
  end

  test "a caller whose deadline passes while it is queued counts a timeout" do
    pool = postgres(label: "otel_deadline_pool", pool_size: 1, queue_target: 1_000)

    connected? = fn -> match?({:ok, _}, Postgrex.query(pool, "SELECT 1", [])) end
    assert Enum.any?(1..100, fn _ -> connected?.() || (Process.sleep(20) && false) end)
    :otel_meter_server.force_flush()
    collect_metrics()
    test = self()

    Task.start(fn ->
      DBConnection.run(pool, fn _conn ->
        send(test, :holding)
        Process.sleep(200)
      end)
    end)

    assert_receive :holding, 2_000

    assert_raise DBConnection.ConnectionError, ~r/deadline reached while in queue/, fn ->
      Postgrex.query!(pool, "SELECT 1", [], timeout: 50)
    end

    :otel_meter_server.force_flush()

    timeouts = collect_metrics()[:"db.client.connection.timeouts"]

    assert Enum.any?(
             timeouts,
             &(elem(&1, 1) == %{
                 "db.client.connection.pool.name": "otel_deadline_pool",
                 "db.system.name": :postgresql
               })
           )
  end

  test "a running pool reports its connections, size and queued callers until it stops" do
    pool = postgres(label: "otel_gauge_pool", pool_size: 1)

    connected? = fn -> match?({:ok, _}, Postgrex.query(pool, "SELECT 1", [])) end
    assert Enum.any?(1..100, fn _ -> connected?.() || (Process.sleep(20) && false) end)

    attributes = %{
      "db.client.connection.pool.name": "otel_gauge_pool",
      "db.system.name": :postgresql
    }

    assert pool_gauges(attributes) == %{
             "db.client.connection.count": %{idle: 1, used: 0},
             "db.client.connection.max": [1],
             "db.client.connection.pending_requests": [0]
           }

    test = self()

    Task.start(fn ->
      DBConnection.run(pool, fn _conn ->
        send(test, :holding)
        Process.sleep(500)
      end)
    end)

    assert_receive :holding, 2_000
    Task.start(fn -> Postgrex.query(pool, "SELECT 1", []) end)
    Process.sleep(50)

    assert pool_gauges(attributes) == %{
             "db.client.connection.count": %{idle: 0, used: 1},
             "db.client.connection.max": [1],
             "db.client.connection.pending_requests": [1]
           }

    stop_supervised!("otel_gauge_pool")

    assert pool_gauges(attributes) == %{
             "db.client.connection.count": %{},
             "db.client.connection.max": [],
             "db.client.connection.pending_requests": []
           }
  end

  @tag :capture_log
  test "connections that are not connected are not counted as used" do
    pool = postgres(label: "otel_unreachable_pool", port: 1, pool_size: 3)

    tracked? = fn -> :ets.member(OpentelemetryDBConnection.Pools, pool) end
    assert Enum.any?(1..100, fn _ -> tracked?.() || (Process.sleep(20) && false) end)

    attributes = %{
      "db.client.connection.pool.name": "otel_unreachable_pool",
      "db.system.name": :postgresql
    }

    assert pool_gauges(attributes) == %{
             "db.client.connection.count": %{idle: 0, used: 0},
             "db.client.connection.max": [3],
             "db.client.connection.pending_requests": [0]
           }
  end

  test "an ownership pool counts the connection its owner holds as idle until the owner uses it" do
    pool = postgres(label: "otel_ownership_pool", pool: DBConnection.Ownership, pool_size: 2)

    tracked? = fn -> :ets.member(OpentelemetryDBConnection.Pools, pool) end
    assert Enum.any?(1..100, fn _ -> tracked?.() || (Process.sleep(20) && false) end)

    connected? = fn ->
      match?(
        [%{ready_conn_count: 2}],
        DBConnection.get_connection_metrics(pool, pool: DBConnection.Ownership)
      )
    end

    assert Enum.any?(1..100, fn _ -> connected?.() || (Process.sleep(20) && false) end)

    attributes = %{
      "db.client.connection.pool.name": "otel_ownership_pool",
      "db.system.name": :postgresql
    }

    :ok = DBConnection.Ownership.ownership_checkout(pool, queue_target: 1_000)

    assert pool_gauges(attributes) == %{
             "db.client.connection.count": %{idle: 2, used: 0},
             "db.client.connection.max": [2],
             "db.client.connection.pending_requests": [0]
           }

    owner = self()

    sleeping =
      Task.async(fn -> Postgrex.query!(pool, "SELECT pg_sleep(1)", [], caller: owner) end)

    Process.sleep(100)
    queued = Task.async(fn -> Postgrex.query!(pool, "SELECT 1", [], caller: owner) end)
    Process.sleep(100)

    assert pool_gauges(attributes) == %{
             "db.client.connection.count": %{idle: 1, used: 1},
             "db.client.connection.max": [2],
             "db.client.connection.pending_requests": [1]
           }

    assert [%Postgrex.Result{}, %Postgrex.Result{}] = Task.await_many([sleeping, queued])
  end

  test "reading an ownership pool does not stall its manager while owners wait for its connection" do
    pool =
      postgres(
        label: "otel_saturated_ownership_pool",
        pool: DBConnection.Ownership,
        pool_size: 1,
        ownership_mode: :manual,
        queue_target: 30_000,
        queue_interval: 30_000
      )

    connected? = fn ->
      match?(
        [%{ready_conn_count: 1}],
        DBConnection.get_connection_metrics(pool, pool: DBConnection.Ownership)
      )
    end

    assert Enum.any?(1..100, fn _ -> connected?.() || (Process.sleep(20) && false) end)
    :ok = DBConnection.Ownership.ownership_checkout(pool, [])
    owner = self()

    sleeping =
      Task.async(fn -> Postgrex.query!(pool, "SELECT pg_sleep(3)", [], caller: owner) end)

    for _ <- 1..2 do
      spawn(fn -> DBConnection.Ownership.ownership_checkout(pool, timeout: :infinity) end)
    end

    queued? = fn ->
      pool
      |> DBConnection.get_connection_metrics(pool: DBConnection.Ownership)
      |> Enum.map(& &1.checkout_queue_length)
      |> Enum.sum() == 2
    end

    assert Enum.any?(1..100, fn _ -> queued?.() || (Process.sleep(20) && false) end)

    observe = Task.async(fn -> OpentelemetryDBConnection.Pools.observe(nil) end)
    assert {:ok, _measurements} = Task.yield(observe, 1_000)

    assert :ok =
             DBConnection.Ownership.ownership_allow(pool, owner, spawn(fn -> :ok end),
               timeout: 1_000
             )

    assert pool_gauges(%{
             "db.client.connection.pool.name": "otel_saturated_ownership_pool",
             "db.system.name": :postgresql
           }) == %{
             "db.client.connection.count": %{idle: 0, used: 1},
             "db.client.connection.max": [1],
             "db.client.connection.pending_requests": [2]
           }

    assert %Postgrex.Result{} = Task.await(sleeping, 5_000)
  end

  test "a pool whose init event has no :pool_module logs one warning and is not read" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        emitter =
          Task.async(fn ->
            :telemetry.execute(
              [:db_connection, :pool, :init],
              %{pool_size: 1},
              %{pool: self(), label: "otel_old_init_pool", connection_module: Postgrex.Protocol}
            )

            self()
          end)

        send(self(), {:emitter, Task.await(emitter)})
      end)

    assert_received {:emitter, emitter}
    :sys.get_state(OpentelemetryDBConnection.Pools)
    refute :ets.member(OpentelemetryDBConnection.Pools, emitter)

    assert [warning] = String.split(log, "\n") |> Enum.filter(&(&1 =~ "[warning]"))
    assert warning =~ ~s("otel_old_init_pool")
    refute log =~ "[error]"
  end

  defp pool_gauges(attributes) do
    :otel_meter_server.force_flush()
    metrics = collect_metrics()

    values = fn name ->
      for datapoint(value: value, attributes: datapoint_attributes) <- Map.get(metrics, name, []),
          {state, ^attributes} <- [Map.pop(datapoint_attributes, :"db.client.connection.state")],
          do: {state, value}
    end

    %{
      "db.client.connection.count": Map.new(values.(:"db.client.connection.count")),
      "db.client.connection.max": Keyword.values(values.(:"db.client.connection.max")),
      "db.client.connection.pending_requests":
        Keyword.values(values.(:"db.client.connection.pending_requests"))
    }
  end

  defp collect_metrics(acc \\ %{}) do
    receive do
      {:otel_metric, metric(name: name, data: data)} ->
        collect_metrics(Map.update(acc, name, elem(data, 1), &(&1 ++ elem(data, 1))))
    after
      200 -> acc
    end
  end
end

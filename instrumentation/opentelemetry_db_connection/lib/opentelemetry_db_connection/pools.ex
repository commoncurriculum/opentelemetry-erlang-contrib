defmodule OpentelemetryDBConnection.Pools do
  @moduledoc false

  use GenServer

  alias OpenTelemetry.SemConv.Incubating.DBAttributes
  alias OpenTelemetry.SemConv.Incubating.Metrics.DBMetrics

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def track(pool, pool_module, attributes, pool_size),
    do: GenServer.cast(__MODULE__, {:track, pool, pool_module, attributes, pool_size})

  def observe(_args) do
    pools =
      for {pool, pool_module, attributes, pool_size} <- :ets.tab2list(__MODULE__),
          {:ok, idle, used, pending} <- [connection_metrics(pool, pool_module)],
          reduce: %{} do
        acc ->
          Map.update(acc, attributes, {pool_size, idle, used, pending}, fn {max, i, u, p} ->
            {max + pool_size, i + idle, u + used, p + pending}
          end)
      end

    state = DBAttributes.db_client_connection_state()

    [
      {DBMetrics.db_client_connection_count(),
       Enum.flat_map(pools, fn {attributes, {_max, idle, used, _pending}} ->
         [
           {idle, Map.put(attributes, state, :idle)},
           {used, Map.put(attributes, state, :used)}
         ]
       end)},
      {DBMetrics.db_client_connection_max(),
       Enum.map(pools, fn {attributes, {max, _idle, _used, _pending}} -> {max, attributes} end)},
      {DBMetrics.db_client_connection_pending_requests(),
       Enum.map(pools, fn {attributes, {_max, _idle, _used, pending}} -> {pending, attributes} end)}
    ]
  end

  defp connection_metrics(pool, pool_module) do
    pool
    |> DBConnection.get_connection_metrics(pool: pool_module)
    |> sum_rows({:ok, 0, 0, 0})
  catch
    :exit, _reason -> :exit
  end

  defp sum_rows([], sums), do: sums

  defp sum_rows(
         [
           %{
             ready_conn_count: ready,
             checked_out_conn_count: checked_out,
             checkout_queue_length: queued
           }
           | rows
         ],
         {:ok, idle, used, pending}
       ),
       do: sum_rows(rows, {:ok, idle + ready, used + checked_out, pending + queued})

  @impl GenServer
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl GenServer
  def handle_cast({:track, pool, pool_module, attributes, pool_size}, state) do
    Process.monitor(pool)
    :ets.insert(__MODULE__, {pool, pool_module, attributes, pool_size})
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pool, _reason}, state) do
    :ets.delete(__MODULE__, pool)
    {:noreply, state}
  end
end

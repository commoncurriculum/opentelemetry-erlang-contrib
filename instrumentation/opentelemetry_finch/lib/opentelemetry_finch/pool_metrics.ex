defmodule OpentelemetryFinch.PoolMetrics do
  @moduledoc false
  require OpenTelemetryAPIExperimental.ObservableUpDownCounter

  alias OpenTelemetry.SemConv.Incubating.HTTPAttributes
  alias OpenTelemetry.SemConv.Incubating.Metrics.HTTPMetrics
  alias OpenTelemetry.SemConv.ServerAttributes
  alias OpenTelemetry.SemConv.URLAttributes
  alias OpenTelemetryAPIExperimental.ObservableUpDownCounter

  @compile {:no_warn_undefined, [Finch, Finch.Pool]}

  def setup(opts) do
    unless supported_finch?() do
      raise ArgumentError,
            "OpentelemetryFinch pool_metrics requires finch 0.22 or later. " <>
              "Depend on finch 0.22 or later, or remove the pool_metrics option."
    end

    pools = opts |> Keyword.fetch!(:pools) |> Enum.map(&pool!/1)

    ObservableUpDownCounter.create(
      HTTPMetrics.http_client_open_connections(),
      &__MODULE__.observe/1,
      {Keyword.fetch!(opts, :name), pools},
      %{
        unit: :"{connection}",
        description:
          "Connections checked out of a Finch HTTP/1 pool. Finch starts connections lazily, so its available count is free slots, not idle connections."
      }
    )
  end

  def observe({name, pools}) do
    pools
    |> Enum.flat_map(&pool_status(name, &1))
    |> Enum.flat_map(fn
      {pool, [%{__struct__: Finch.HTTP1.PoolMetrics} | _] = shards} ->
        [
          {shards |> Enum.map(& &1.in_use_connections) |> Enum.sum(),
           Map.merge(server_attributes(pool), %{
             HTTPAttributes.http_connection_state() => :active,
             URLAttributes.url_scheme() => pool.scheme
           })}
        ]

      {_pool, _http2_shards} ->
        []
    end)
  end

  defp server_attributes(%{host: {:local, path}}),
    do: %{ServerAttributes.server_address() => path}

  defp server_attributes(%{host: host, port: port}),
    do: %{ServerAttributes.server_address() => host, ServerAttributes.server_port() => port}

  defp supported_finch? do
    Code.ensure_loaded?(Finch.Pool) and function_exported?(Finch.Pool, :new, 2)
  end

  defp pool!(:default), do: :default

  defp pool!(url) do
    Finch.Pool.new(url)
  rescue
    error in ArgumentError ->
      reraise ArgumentError,
              "OpentelemetryFinch pool_metrics pools must be :default or the URL of a configured " <>
                "Finch pool, like \"https://example.com\". Got #{inspect(url)}: " <>
                Exception.message(error),
              __STACKTRACE__
  end

  defp pool_status(name, pool) do
    case {pool, get_pool_status(name, pool)} do
      {:default, {:ok, pools}} -> Enum.to_list(pools)
      {pool, {:ok, shards}} -> [{pool, shards}]
      {_pool, {:error, :not_found}} -> []
    end
  end

  # Collection runs in the metric reader, which outlives the Finch instance: it starts before the
  # application's supervisor starts Finch and keeps collecting while it shuts down. Finch's registry
  # raises ArgumentError while it isn't running.
  defp get_pool_status(name, pool) do
    Finch.get_pool_status(name, pool)
  rescue
    ArgumentError -> {:error, :not_found}
  end
end

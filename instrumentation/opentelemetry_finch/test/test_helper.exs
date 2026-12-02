ExUnit.start(
  exclude:
    if(OpentelemetryFinch.PoolMetrics.supported_finch?(),
      do: [:finch_without_pool_metrics],
      else: [:pool_metrics]
    )
)

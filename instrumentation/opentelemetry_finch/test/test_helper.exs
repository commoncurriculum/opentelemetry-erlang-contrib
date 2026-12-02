finch_has_pool_metrics? =
  :finch |> Application.spec(:vsn) |> to_string() |> Version.match?(">= 0.22.0")

ExUnit.start(
  exclude:
    if(finch_has_pool_metrics?,
      do: [:finch_without_pool_metrics],
      else: [:pool_metrics]
    )
)

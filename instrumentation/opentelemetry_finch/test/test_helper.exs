finch_version = :finch |> Application.spec(:vsn) |> to_string()

ExUnit.start(
  exclude:
    if(Version.match?(finch_version, ">= 0.22.0"),
      do: [:finch_without_pool_metrics],
      else: [:pool_metrics]
    )
)

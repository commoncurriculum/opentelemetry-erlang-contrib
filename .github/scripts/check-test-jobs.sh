#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 elixir|erlang WORKFLOW" >&2
  exit 2
fi
kind=$1
workflow=$2

packages=$("$(dirname "$0")/packages.sh" "$kind" | jq -cRn '[inputs]')
selector="^contains\\(fromJSON\\(needs\\.test-matrix\\.outputs\\.packages\\), '(?<package>[a-z0-9_]+)'\\)$"

problems=$(
  ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))' "$workflow" |
    jq -r --argjson packages "$packages" --arg re "$selector" --arg kind "$kind" '
      [.jobs | to_entries[] | select(.key != "test-matrix") | {
        job: .key,
        if: (.value.if // ""),
        app: (.value.env.app // ""),
        dir: (.value.defaults.run["working-directory"] // ""),
        needs: ([.value.needs] | flatten)
      } | . + {package: (if .if | test($re) then .if | capture($re).package else null end)}] as $jobs
      | ($jobs | map(.package // empty)) as $tested
      | ($jobs[] | select(.package == null)
          | "job \(.job): if: must be exactly contains(fromJSON(needs.test-matrix.outputs.packages), '\''<package>'\''), got: \(.if)"),
        ($jobs[] | select(.package != null) | . as $job
          | ($packages | map(select(endswith("/" + $job.package))) | first) as $path
          | if $path == null then "job \(.job): \(.package) is not a \($kind) package directory"
            else
              (if .app != .package then "job \(.job): env.app is \"\(.app)\", if: selects \(.package)" else empty end),
              (if .dir != ($path | split("/")[0]) + "/${{ env.app }}" then "job \(.job): working-directory is \"\(.dir)\", package lives in \($path)" else empty end)
            end,
            (if (.needs | index("test-matrix")) == null then "job \(.job): does not need test-matrix" else empty end)),
        ($packages[] | select((split("/")[1]) as $p | $tested | index($p) | not)
          | "\(.) has no test job in this workflow")
    '
)

if [ -n "$problems" ]; then
  echo "$problems" | sed "s|^|$workflow: |" >&2
  exit 1
fi
echo "$workflow: every $kind package has a test job: $(jq -r 'map(split("/")[1]) | join(" ")' <<<"$packages")"

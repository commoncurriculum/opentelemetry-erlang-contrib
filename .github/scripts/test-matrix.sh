#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: $0 elixir|erlang [FROM TO]" >&2
  exit 2
}
case "${1:-}" in
  elixir) manifest='mix.exs' ;;
  erlang) manifest='src/*.app.src' ;;
  *) usage ;;
esac
kind=$1
shift
[ $# -eq 0 ] || [ $# -eq 2 ] || usage
workflow=.github/workflows/$kind.yml
config=.github/$kind-test-matrix.json

shopt -s nullglob
packages=$(
  for path in {instrumentation,utilities,propagators}/*/$manifest; do
    cut -d/ -f1,2 <<<"$path"
  done | sort -u | jq -cRn '[inputs | split("/") | {package: .[1], dir: join("/")}]'
)
if [ $# -eq 2 ]; then
  changed=$(git diff --name-only --no-renames "$1" "$2" | jq -cRn '[inputs]')
else
  changed=null
fi
jobs=$(ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0]))["jobs"])' "$workflow")

result=$(
  jq -cn \
    --argjson packages "$packages" \
    --argjson changed "$changed" \
    --arg kind "$kind" \
    --argjson jobs "$jobs" \
    --slurpfile config "$config" \
    --arg config_path "$config" \
    --arg selector "^contains\\(fromJSON\\(needs\\.test-matrix\\.outputs\\.packages\\), '(?<package>[a-z0-9_]+)'\\)$" \
    '
    def combos($v):
      [ $v.otp_version[] as $otp | ($v.elixir_version // [null])[] as $elixir
        | $v.rebar3_version[] as $rebar3 | ($v.os // [null])[] as $os
        | {otp_version: $otp, elixir_version: $elixir, rebar3_version: $rebar3, os: $os}
        | with_entries(select(.value != null)) ]
      | map(. as $c | select(any(($v.exclude // [])[]; all(to_entries[]; $c[.key] == .value)) | not))
      | reduce ($v.include // [])[] as $inc (.;
          map(. as $c | all($inc | to_entries[]; .key as $k | ($c | has($k) | not) or $c[$k] == .value)) as $hits
          | if any($hits[]) then [range(length) as $i | if $hits[$i] then .[$i] + $inc else .[$i] end]
            else . + [$inc] end);

    $config[0] as $config
    | ($config.package_defaults // {}) as $defaults
    | ($config.packages // {}) as $options
    | ($packages | map(.package)) as $names
    | (if $changed == null or any($changed[]; test("^\\.github/(workflows/\($kind)\\.yml|\($kind)-test-matrix\\.json|scripts/)"))
       then $names
       else [$packages[] | . as $p | select(any($changed[]; startswith($p.dir + "/"))) | .package]
       end) as $selected
    | [$jobs | to_entries[] | select(.value.env.app != null) | {
        job: .key,
        package: .value.env.app,
        if: (.value.if // ""),
        dir: (.value.defaults.run["working-directory"] // ""),
        needs: ([.value.needs] | flatten)
      }] as $dedicated
    | ($dedicated | map(.package)) as $dedicated_names
    | {
        problems: [
          ($dedicated[] | . as $job | ($packages | map(select(.package == $job.package)) | first) as $p
            | if $p == null then "job \(.job): env.app \(.package) is not a package directory"
              else
                (if .if != "contains(fromJSON(needs.test-matrix.outputs.packages), '\''\(.package)'\'')"
                 then "job \(.job): if: must be exactly contains(fromJSON(needs.test-matrix.outputs.packages), '\''\(.package)'\''), got: \(.if)" else empty end),
                (if .dir != ($p.dir | split("/")[0]) + "/${{ env.app }}"
                 then "job \(.job): working-directory is \"\(.dir)\", package lives in \($p.dir)" else empty end)
              end,
              (if (.needs | index("test-matrix")) == null then "job \(.job): does not need test-matrix" else empty end)),
          ($options | to_entries[]
            | if (.key | IN($names[]) | not) then "\(.key) in \($config_path) is not a package directory"
              elif (.key | IN($dedicated_names[])) then "\(.key) has its own job in the workflow; set its options there, not in \($config_path)"
              else (.value | keys[] | select(IN(($defaults | keys[]), "variants") | not)) as $k
                | "\(.key) in \($config_path): unknown option \($k)"
              end)
        ],
        packages: $selected,
        versions: ($config | del(.package_defaults, .packages)),
        generic: {include: [
          $packages[] | select(.package | IN($selected[])) | select(.package | IN($dedicated_names[]) | not) | . as $p
          | combos($config)[] as $combo
          | ($options[$p.package] // {}) as $o
          | ($o.variants // [{}])[] as $variant
          | $combo + $defaults + ($o | del(.variants)) + $p + {
              variant: ($variant.name // ""),
              env: ($variant.env // {}),
              env_key: (($variant.env // {}) | to_entries | map("\(.key)-\(.value)") | join("_") | if . == "" then "default" else . end)
            }
        ]}
      }
    '
)

problems=$(jq -r '.problems[]' <<<"$result")
if [ -n "$problems" ]; then
  echo "$problems" | sed "s|^|$workflow: |" >&2
  exit 1
fi

jq -r '"packages=\(.packages | tojson)", "versions=\(.versions | tojson)", "generic=\(.generic | tojson)", "generic_count=\(.generic.include | length)"' <<<"$result"

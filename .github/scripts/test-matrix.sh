#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  elixir) manifest='mix.exs' ;;
  erlang) manifest='src/*.app.src' ;;
  *)
    echo "usage: EVENT=<github.event_name> [BEFORE=<push before sha>] $0 elixir|erlang" >&2
    exit 2
    ;;
esac
kind=$1
config=.github/$kind-test-matrix.json

case "${EVENT:-}" in
  pull_request) range=(HEAD^1 HEAD) ;;
  push)
    if [[ ! "${BEFORE:-}" =~ ^0*$ ]] && { git cat-file -e "$BEFORE^{commit}" 2>/dev/null || git fetch --quiet --no-tags --depth=1 origin "$BEFORE"; }; then
      range=("$BEFORE" HEAD)
    else
      range=()
    fi
    ;;
  *) range=() ;;
esac

if [ ${#range[@]} -eq 0 ]; then
  changed=null
else
  changed=$(git diff -z --name-only --no-renames "${range[@]}" | jq -cRs 'split("\u0000") | map(select(length > 0))')
fi

shopt -s nullglob
mapfile -t dirs < <(for path in {instrumentation,utilities,propagators}/*/$manifest; do cut -d/ -f1,2 <<<"$path"; done | sort -u)

jq -rn \
  --argjson changed "$changed" \
  --arg kind "$kind" \
  --arg config_path "$config" \
  --slurpfile config "$config" \
  --args \
  '
  $config[0] as $config
  | ($config.package_defaults // {}) as $defaults
  | ($config.packages // {}) as $options
  | [$ARGS.positional[] | {name: split("/")[1], dir: .}] as $packages
  | [($options | to_entries[]
      | if (.key | IN($packages[].name) | not) then "\(.key) in \($config_path) is not a package directory"
        else (.value | keys[] | select(IN(($defaults | keys[]), "variants") | not)) as $k
          | "\(.key) in \($config_path): unknown option \($k)"
        end)] as $problems
  | if $problems != [] then error($problems | join("\n")) else . end
  | (if $changed == null or any($changed[]; test("^\\.github/(workflows/\($kind)\\.yml|\($kind)-test-matrix\\.json|scripts/)"))
     then $packages
     else [$packages[] | . as $p | select(any($changed[]; startswith($p.dir + "/")))]
     end) as $selected
  | [$selected[] | . as $p | ($options[$p.name] // {}) as $o
      | ($o.variants // [{}])[] | $defaults + ($o | del(.variants)) + . + $p] as $package
  | "matrix=\($config | del(.package_defaults, .packages) + {package: $package} | tojson)",
    "count=\($package | length)"
  ' "${dirs[@]}"

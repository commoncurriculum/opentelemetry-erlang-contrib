#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "usage: $0 elixir|erlang [BASE HEAD]" >&2
  exit 2
fi
kind=$1
base=${2:-}
head=${3:-}

packages=$("$(dirname "$0")/packages.sh" "$kind" | cut -d/ -f2)

if [ -z "$base" ]; then
  selected=$packages
else
  changed=$(git diff --name-only --no-renames "$base...$head")
  if grep -qxE "\.github/(workflows/$kind\.yml|$kind-test-matrix\.json|scripts/.+)" <<<"$changed"; then
    selected=$packages
  else
    selected=$(
      awk -F/ '$1 ~ /^(instrumentation|utilities|propagators)$/ && NF > 2 {print $2}' <<<"$changed" |
        sort -u | grep -Fx -f <(echo "$packages") || true
    )
  fi
fi

jq -cRn '[inputs | select(length > 0)]' <<<"$selected"

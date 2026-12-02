#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

case "${1:-}" in
  elixir) manifest='mix.exs' ;;
  erlang) manifest='src/*.app.src' ;;
  *)
    echo "usage: $0 elixir|erlang" >&2
    exit 2
    ;;
esac

for path in {instrumentation,utilities,propagators}/*/$manifest; do
  cut -d/ -f1,2 <<<"$path"
done | sort -u

#!/usr/bin/env bash
set -euo pipefail

manifests=$(git ls-files '*/mix.exs' '*/rebar.config')

refs() {
  local pattern=$1
  for file in $manifests; do
    perl -0777 -ne "while (/$pattern/gs) { print \"\$1 $file\\n\" }" "$file"
  done
}

check() {
  local name=$1 found
  found=$(refs "$2" | sort)
  if [ -z "$found" ]; then
    echo "$name: no git refs found"
    return 0
  fi
  echo "$name:"
  echo "$found" | sed 's/^/  /'
  if [ "$(echo "$found" | cut -d' ' -f1 | sort -u | wc -l)" -ne 1 ]; then
    echo "::error::$name is pinned to more than one ref"
    return 1
  fi
}

status=0
check opentelemetry_api \
  '\{:?opentelemetry_api,\s*(?:"[^"]*",\s*)?(?:github:\s*"commoncurriculum\/opentelemetry-erlang"[^}]*?ref:\s*|\{git_subdir,\s*"https:\/\/github\.com\/commoncurriculum\/opentelemetry-erlang\.git",\s*\{ref,\s*)"([0-9a-f]{40})"' ||
  status=1
check opentelemetry_telemetry \
  '\{:?opentelemetry_telemetry,\s*(?:github:\s*"commoncurriculum\/opentelemetry-erlang-contrib"[^}]*?ref:\s*|\{git_subdir,\s*"https:\/\/github\.com\/commoncurriculum\/opentelemetry-erlang-contrib\.git",\s*\{ref,\s*)"([0-9a-f]{40})"' ||
  status=1
exit $status

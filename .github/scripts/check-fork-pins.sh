#!/usr/bin/env bash
set -euo pipefail

locks=$(git ls-files '*mix.lock' '*rebar.lock')

shas() {
  local dep=$1 repo=$2
  for lock in $locks; do
    DEP=$dep REPO=$repo perl -0777 -ne '
      my ($dep, $repo) = ($ENV{DEP}, $ENV{REPO});
      while (/"\Q$dep\E":\s*\{:git,\s*"\Q$repo\E",\s*"([0-9a-f]{40})"/g) { print "$1 $ARGV\n" }
      while (/<<"\Q$dep\E">>,\s*\{git(?:_subdir)?,\s*"\Q$repo\E",\s*\{ref,\s*"([0-9a-f]{40})"/g) { print "$1 $ARGV\n" }
    ' "$lock"
  done
}

check() {
  local dep=$1 found
  found=$(shas "$dep" "$2" | sort)
  if [ -z "$found" ]; then
    echo "::error::no lock pins $dep to $2"
    return 1
  fi
  echo "$dep:"
  echo "$found" | sed 's/^/  /'
  if [ "$(echo "$found" | cut -d' ' -f1 | sort -u | wc -l)" -ne 1 ]; then
    echo "::error::$dep is locked to more than one commit"
    return 1
  fi
}

status=0
check opentelemetry_api https://github.com/commoncurriculum/opentelemetry-erlang.git || status=1
check opentelemetry_telemetry https://github.com/commoncurriculum/opentelemetry-erlang-contrib.git || status=1
exit $status

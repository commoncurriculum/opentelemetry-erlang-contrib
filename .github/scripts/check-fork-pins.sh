#!/usr/bin/env bash
set -euo pipefail

files=$(git ls-files '*mix.lock' '*rebar.lock' '*mix.exs' '*rebar.config')

shas() {
  local dep=$1 github=$2
  for file in $files; do
    DEP=$dep REPO="https://github.com/$github.git" GITHUB=$github perl -0777 -ne '
      my ($dep, $repo, $github) = ($ENV{DEP}, $ENV{REPO}, $ENV{GITHUB});
      my $sha = qr/"([0-9a-f]{40})"/;
      my @patterns = (
        qr/"\Q$dep\E":\s*\{:git,\s*"\Q$repo\E",\s*$sha/,
        qr/<<"\Q$dep\E">>,\s*\{git(?:_subdir)?,\s*"\Q$repo\E",\s*\{ref,\s*$sha/,
        qr/\{:\Q$dep\E,(?:\s*"[^"]*",)?\s*github:\s*"\Q$github\E"[^}]*?ref:\s*$sha/,
        qr/\{\Q$dep\E,\s*\{git(?:_subdir)?,\s*"\Q$repo\E",\s*\{ref,\s*$sha/,
      );
      for my $pattern (@patterns) { while (/$pattern/g) { print "$1 $ARGV\n" } }
    ' "$file"
  done
}

check() {
  local dep=$1 found
  found=$(shas "$dep" "$2" | sort)
  if [ -z "$found" ]; then
    echo "::error::nothing pins $dep to $2"
    return 1
  fi
  echo "$dep:"
  echo "$found" | sed 's/^/  /'
  if [ "$(echo "$found" | cut -d' ' -f1 | sort -u | wc -l)" -ne 1 ]; then
    echo "::error::$dep is pinned to more than one commit"
    return 1
  fi
}

status=0
check opentelemetry_api commoncurriculum/opentelemetry-erlang || status=1
check opentelemetry_telemetry commoncurriculum/opentelemetry-erlang-contrib || status=1
exit $status

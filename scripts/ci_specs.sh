#!/usr/bin/env bash
# Run both halves like "just test". The full mode also checks cross-suite
# state in default and randomized order, using the same compiled binary.
set -euo pipefail

binary=${1:?expected a spec binary}
mode=${2:?expected split or full}
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT

names=()
pids=()
start_specs() {
  local name=$1
  shift
  names+=("$name")
  "$binary" "$@" > "$logs/$name.log" 2>&1 &
  pids+=("$!")
}

case "$mode" in
  full)
    start_specs default
    start_specs random --order random
    ;;
  split) ;;
  *) echo "Unknown spec mode: $mode" >&2; exit 2 ;;
esac
start_specs unit --tag '~functional'
start_specs functional --tag functional

# Wait for and report every run, even when an earlier one failed.
failed=0
for i in "${!pids[@]}"; do
  wait "${pids[i]}" || failed=1
  name=${names[i]}
  echo "::group::$binary ($name)"
  cat "$logs/$name.log"
  echo "::endgroup::"
done
exit "$failed"

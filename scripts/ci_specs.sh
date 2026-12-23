#!/usr/bin/env bash
# Each mode runs every example. Split checks independent groups like
# "just test", order checks shared state, and full does both.
set -euo pipefail

binary=${1:?expected a spec binary}
mode=${2:?expected split, order or full}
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
  order|full)
    start_specs default
    start_specs random --order random
    ;;
  split) ;;
  *) echo "Unknown spec mode: $mode" >&2; exit 2 ;;
esac
if [[ $mode != order ]]; then
  start_specs unit --tag '~functional'
  start_specs functional --tag functional
fi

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
